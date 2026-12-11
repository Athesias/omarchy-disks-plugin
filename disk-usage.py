#!/usr/bin/env python3
"""Disk usage helper for the athesias.disks bar widget.

  disk-usage.py drives          -> JSON list of drives: mounted ones with totals,
                                   network shares, and disks with nothing mounted
  disk-usage.py list <path>     -> JSON list of <path>'s subfolders, from one readdir
  disk-usage.py scan <path>     -> JSON breakdown of <path>'s immediate children, via du
  disk-usage.py mount <device>  -> mount a listed drive, JSON {ok, message}
  disk-usage.py unmount <device>-> unmount a listed drive, JSON {ok, message}

Nothing here writes to a disk's contents. Listing and scanning only run
findmnt, lsblk and du. Mounting goes through udisksctl, systemd or mount, so
polkit and fstab decide what the user may do; the helper never elevates.
"""

import json
import os
import re
import signal
import subprocess
import sys

# Pseudo and system filesystems that are not "drives" to the user.
SKIP_FSTYPES = {
    "autofs", "binfmt_misc", "bpf", "cgroup", "cgroup2", "configfs", "debugfs",
    "devpts", "devtmpfs", "efivarfs", "fusectl", "hugetlbfs", "mqueue", "nsfs",
    "overlay", "proc", "pstore", "ramfs", "securityfs", "squashfs", "sysfs",
    "tmpfs", "tracefs", "zram",
}
# Small firmware/boot partitions that live on the system drive.
SKIP_TARGETS = {"/boot", "/efi", "/boot/efi"}
# Network filesystems shown as shares. Their size comes from the server.
NETWORK_FSTYPES = {"cifs", "smb3", "nfs", "nfs4", "fuse.sshfs", "sshfs", "9p"}
# Block devices that are never a drive to the user.
SKIP_DEVICE_PREFIXES = ("zram", "loop", "ram")
# Partition contents that can't be mounted as a filesystem.
UNMOUNTABLE_FSTYPES = {"", "swap", "crypto_LUKS", "LVM2_member", "linux_raid_member",
                       "BitLocker", "zfs_member", "iso9660_empty"}
# Mount points the OS lives on; a drive using any of them is never offered
# for unmounting.
PROTECTED_TARGETS = {"/", "/home", "/usr", "/var", "/opt", "/srv", "/boot", "/efi", "/boot/efi"}
# fstab options that let an ordinary user run mount/umount on an entry.
USER_MOUNT_OPTIONS = {"user", "users", "owner", "group"}
# Mounting may wait on a polkit password prompt or a slow server.
ACTION_TIMEOUT = 120


# The command running right now, so stopping the helper stops it too. The
# panel stops a size calculation by killing the helper, and a du left
# behind would keep walking the disk.
_child = None


def _stop(signum, _frame):
    if _child and _child.poll() is None:
        _child.kill()
    sys.exit(128 + signum)


signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGINT, _stop)


def run(cmd, timeout=15):
    # findmnt -D asks every filesystem for its size, and a NAS that has gone
    # away can stall that; give up rather than hang the widget.
    global _child
    try:
        _child = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    except OSError as err:
        return subprocess.CompletedProcess(cmd, 127, "", err.strerror or "couldn't run " + cmd[0])
    try:
        out, err = _child.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        _child.kill()
        _child.communicate()
        return subprocess.CompletedProcess(cmd, 1, "", "timed out")
    finally:
        returncode = _child.returncode
        _child = None
    return subprocess.CompletedProcess(cmd, returncode, out, err)


def base_source(source):
    # btrfs subvolume mounts report "/dev/mapper/root[/@home]".
    return re.sub(r"\[.*\]$", "", source or "")


def real_mounts():
    out = run(["findmnt", "-D", "-b", "-J", "-o", "SOURCE,FSTYPE,SIZE,USED,AVAIL,TARGET"])
    try:
        filesystems = json.loads(out.stdout).get("filesystems", [])
    except ValueError:
        return []
    mounts = []
    for fs in filesystems:
        source = fs.get("source") or ""
        fstype = fs.get("fstype") or ""
        network = fstype in NETWORK_FSTYPES
        if fstype in SKIP_FSTYPES or not (network or source.startswith("/dev/")):
            continue
        mounts.append({
            "network": network,
            "device": base_source(source),
            "fstype": fs.get("fstype") or "",
            "size": int(fs.get("size") or 0),
            "used": int(fs.get("used") or 0),
            "avail": int(fs.get("avail") or 0),
            "target": fs.get("target") or "",
        })
    return mounts


def device_info(device):
    """Filesystem label plus the physical disk's model and transport."""
    out = run(["lsblk", "-J", "-s", "-o", "LABEL,MODEL,TRAN,ROTA,RM,TYPE", device])
    try:
        nodes = json.loads(out.stdout).get("blockdevices", [])
    except ValueError:
        return {}
    info = {}
    stack = list(nodes)
    while stack:
        node = stack.pop()
        if node.get("label") and "label" not in info:
            info["label"] = node["label"]
        if node.get("type") == "disk":
            info["model"] = (node.get("model") or "").strip()
            info["transport"] = node.get("tran") or ""
            info["rotational"] = bool(node.get("rota"))
            info["removable"] = bool(node.get("rm"))
        stack.extend(node.get("children") or [])
    return info


def drive(device, label, **fields):
    """One entry of the drives list, with every field the panel reads."""
    entry = {
        "device": device,
        "label": label,
        "system": False,
        # "disk", "network", "optical" or "card": picks the icon.
        "kind": "disk",
        "network": False,
        "mounted": True,
        "model": "",
        "transport": "",
        "rotational": False,
        "removable": False,
        "fstype": "",
        "mount": "",
        "mounts": [],
        "size": 0,
        "used": 0,
        "avail": 0,
        # Whether the panel offers mounting (click) or unmounting (right-click).
        # Offering it doesn't mean polkit will allow it.
        "mountable": False,
        "unmountable": False,
        # The partition a click mounts, for a disk that isn't mounted.
        "partition": "",
    }
    entry.update(fields)
    return entry


def have(command):
    return any(os.access(os.path.join(d, command), os.X_OK)
               for d in os.environ.get("PATH", "/usr/bin").split(os.pathsep) if d)


def fstab_entries():
    """Network shares and other entries from fstab, keyed by mount point."""
    out = run(["findmnt", "-s", "-J", "-o", "SOURCE,TARGET,FSTYPE,OPTIONS"])
    try:
        entries = json.loads(out.stdout).get("filesystems", [])
    except ValueError:
        return {}
    return {e.get("target") or "": e for e in entries if e.get("target")}


def fstab_options(entry):
    return set((entry or {}).get("options", "").split(",")) - {""}


def share_parts(source):
    """("NAS", "192.168.68.102") from //192.168.68.102/NAS or host:/export/NAS."""
    source = source.rstrip("/")
    if source.startswith("//"):
        host, _, share = source[2:].partition("/")
    else:
        host, _, share = source.partition(":")
        host = host.rsplit("@", 1)[-1]
    return (os.path.basename(share) or source), host


def network_share(source, mounted, **fields):
    name, host = share_parts(source)
    return drive(source, name, kind="network", network=True, mounted=mounted,
                 model=host, transport="network", **fields)


def idle_shares(fstab, mounted_targets):
    """Network shares in fstab that aren't mounted, such as an automount that
    hasn't fired.

    Asking such a share for its size would mount it, so it is listed as not
    mounted and left alone until the user clicks it.
    """
    result = []
    for target, e in fstab.items():
        if e.get("fstype") not in NETWORK_FSTYPES or target in mounted_targets:
            continue
        result.append(network_share(e.get("source") or target, False,
                                    fstype=e.get("fstype") or "", mount=target,
                                    mountable=True))
    return result


def block_tree():
    out = run(["lsblk", "-J", "-b", "-o",
               "NAME,PATH,TYPE,SIZE,FSTYPE,LABEL,MODEL,VENDOR,TRAN,ROTA,RM,MOUNTPOINTS"])
    try:
        return json.loads(out.stdout).get("blockdevices", [])
    except ValueError:
        return []


def subtree(node):
    stack = [node]
    while stack:
        current = stack.pop()
        yield current
        stack.extend(current.get("children") or [])


def unmounted_disks():
    """Physical disks with nothing mounted from them, as GNOME Disks lists them."""
    result = []
    for disk in block_tree():
        name = disk.get("name") or ""
        if disk.get("type") not in ("disk", "rom") or name.startswith(SKIP_DEVICE_PREFIXES):
            continue
        nodes = list(subtree(disk))
        # Anything in use, a mounted partition or active swap, means the disk
        # is already shown (or is the system disk).
        if any(m for n in nodes for m in (n.get("mountpoints") or []) if m):
            continue
        size = int(disk.get("size") or 0)
        removable = bool(disk.get("rm"))
        if disk.get("type") == "rom":
            kind, fallback = "optical", "Optical Drive"
        elif removable and size == 0:
            kind, fallback = "card", "Card Reader"
        else:
            kind, fallback = "disk", "Disk"
        # Name it after its biggest labelled filesystem, if it has one.
        labelled = sorted((n for n in nodes if n.get("label")),
                          key=lambda n: int(n.get("size") or 0), reverse=True)
        model = (disk.get("model") or "").strip()
        vendor = (disk.get("vendor") or "").strip()
        # SATA disks report the bus ("ATA") as their vendor, and some models
        # already start with the vendor's name.
        if vendor and vendor != "ATA" and not model.startswith(vendor):
            model = (vendor + " " + model).strip()
        # A click mounts the biggest filesystem on it: the data partition
        # rather than an EFI or recovery one.
        filesystems = sorted((n for n in nodes if (n.get("fstype") or "") not in UNMOUNTABLE_FSTYPES),
                             key=lambda n: int(n.get("size") or 0), reverse=True)
        partition = (filesystems[0].get("path") or "") if filesystems else ""
        result.append(drive(
            disk.get("path") or "/dev/" + name,
            labelled[0]["label"] if labelled else fallback,
            kind=kind,
            mounted=False,
            model=model,
            transport=disk.get("tran") or "",
            rotational=bool(disk.get("rota")),
            removable=removable,
            size=size,
            partition=partition,
            mountable=bool(partition) and have("udisksctl"),
        ))
    return result


def drives():
    all_mounts = real_mounts()
    fstab = fstab_entries()
    by_device = {}
    for m in all_mounts:
        if m["target"] in SKIP_TARGETS:
            continue
        by_device.setdefault(m["device"], []).append(m)

    result = []
    for device, mounts in by_device.items():
        mounts.sort(key=lambda m: (len(m["target"]), m["target"]))
        primary = mounts[0]
        usage = {
            "fstype": primary["fstype"],
            "mount": primary["target"],
            "mounts": [m["target"] for m in mounts],
            "size": primary["size"],
            "used": primary["used"],
            "avail": primary["avail"],
        }
        targets = [m["target"] for m in mounts]
        if primary["network"]:
            # fstab says how to take it down: systemd's mount unit, or umount
            # when the entry lets users do that.
            result.append(network_share(device, True,
                                        unmountable=primary["target"] in fstab,
                                        **usage))
            continue
        info = device_info(device)
        is_system = primary["target"] == "/"
        label = info.get("label") or ("System" if is_system else os.path.basename(primary["target"]) or device)
        protected = is_system or any(t in PROTECTED_TARGETS or t.startswith("/var/") or t.startswith("/usr/")
                                     for t in targets)
        result.append(drive(
            device,
            label,
            system=is_system,
            model=info.get("model", ""),
            transport=info.get("transport", ""),
            rotational=info.get("rotational", False),
            removable=info.get("removable", False),
            unmountable=not protected and have("udisksctl"),
            **usage,
        ))
    result += idle_shares(fstab, {m["target"] for m in all_mounts})
    result += unmounted_disks()
    # System drive first, then mounted local drives, mounted shares, and
    # whatever isn't mounted; by label within each.
    result.sort(key=lambda d: (not d["system"], not d["mounted"], d["network"], d["label"].lower()))
    return result


def du(args):
    # A big drive takes a while; the panel kills a scan it no longer wants.
    out = run(["du", "-x", "-B1"] + args, timeout=None)
    sizes = {}
    for line in out.stdout.splitlines():
        size, _, path = line.partition("\t")
        if path:
            sizes[path] = int(size)
    denied = sum(1 for line in out.stderr.splitlines() if "ermission denied" in line)
    return sizes, denied


LIST_LIMIT = 500


def listing(path):
    """A folder's subfolders and a count of its files, from one readdir.

    Cheap enough to run on every click, unlike scan(), which walks the whole
    tree with du.
    """
    path = os.path.realpath(path)
    result = {"path": path, "folders": [], "more": 0, "files": 0, "filesSize": 0, "error": ""}
    if not os.path.isdir(path):
        result["error"] = "Not a folder"
        return result
    folders = []
    try:
        with os.scandir(path) as entries:
            for e in entries:
                try:
                    # Symlinks aren't followed, as du -x doesn't follow them.
                    if e.is_dir(follow_symlinks=False):
                        folders.append({"name": e.name, "path": e.path, "dir": True})
                    else:
                        result["files"] += 1
                        if e.is_file(follow_symlinks=False):
                            result["filesSize"] += e.stat(follow_symlinks=False).st_size
                except OSError:
                    continue
    except PermissionError:
        result["error"] = "You don't have permission to open this folder"
        return result
    except OSError as err:
        result["error"] = err.strerror or "Couldn't open this folder"
        return result
    # Like a file manager: alphabetical, with hidden folders after the rest.
    folders.sort(key=lambda f: (f["name"].startswith("."), f["name"].lower()))
    result["folders"] = folders[:LIST_LIMIT]
    result["more"] = max(0, len(folders) - LIST_LIMIT)
    return result


def scan(path):
    path = os.path.realpath(path)
    if not os.path.isdir(path):
        return {"path": path, "error": "Not a folder", "entries": [], "total": 0, "denied": 0}

    sizes, denied = du(["-a", "-d1", "--", path])
    total = sizes.pop(path, 0)
    entries = {p: s for p, s in sizes.items() if os.path.dirname(p) == path}

    # Other mounts of the same device nested below this path (btrfs subvolumes
    # like /home and /var/log under /) are skipped by du -x, so measure them
    # separately and credit them to the child folder they live under.
    device = None
    mounts = real_mounts()
    for m in sorted(mounts, key=lambda m: len(m["target"]), reverse=True):
        if path == m["target"] or path.startswith(m["target"].rstrip("/") + "/"):
            device = m["device"]
            break
    prefix = path.rstrip("/") + "/"
    for m in mounts:
        target = m["target"]
        if m["device"] != device or not target.startswith(prefix) or target == path:
            continue
        nested, nested_denied = du(["-s", "--", target])
        size = nested.get(target, 0)
        denied += nested_denied
        child = prefix + target[len(prefix):].split("/", 1)[0]
        entries[child] = entries.get(child, 0) + size
        total += size

    items = []
    for p, size in entries.items():
        items.append({
            "name": os.path.basename(p),
            "path": p,
            "size": size,
            "dir": os.path.isdir(p) and not os.path.islink(p),
        })
    items.sort(key=lambda e: e["size"], reverse=True)
    return {"path": path, "total": total, "entries": items, "denied": denied}


def mount_unit(target):
    out = run(["systemd-escape", "--path", "--suffix=mount", "--", target])
    return out.stdout.strip()


def failure(verb, out):
    """A short, plain reason from a failed command's output."""
    text = (out.stderr or out.stdout or "").strip()
    if "NotAuthorizedDismissed" in text:
        return "Cancelled"
    if any(s in text for s in ("NotAuthorized", "Access denied", "authentication required",
                               "Interactive authentication", "only root", "must be superuser",
                               "Operation not permitted")):
        return "You don't have permission to %s this drive" % verb
    if "busy" in text:
        return "The drive is in use"
    if text == "timed out":
        return "Timed out"
    lines = [line for line in text.splitlines() if line.strip()]
    reason = lines[-1] if lines else "Couldn't %s it" % verb
    # "Error mounting /dev/sdb3: GDBus.Error:org.freedesktop.UDisks2.Error.Failed: ..."
    reason = re.sub(r"^.*GDBus\.Error:[\w.]+:\s*", "", reason)
    return reason[:200]


def network_mounted(target):
    out = run(["findmnt", "-rn", "-o", "FSTYPE", "-M", target])
    return any(line.strip() in NETWORK_FSTYPES for line in out.stdout.splitlines())


def mount(device):
    entry = next((d for d in drives() if d["device"] == device), None)
    if not entry:
        return {"ok": False, "message": "That drive is no longer listed"}
    if entry["mounted"]:
        return {"ok": True, "message": ""}
    if not entry["mountable"]:
        return {"ok": False, "message": "This drive can't be mounted from here"}

    if not entry["network"]:
        # udisks mounts it under /run/media/$USER; polkit decides, and asks
        # for a password when the rules want one.
        out = run(["udisksctl", "mount", "-b", entry["partition"]], timeout=ACTION_TIMEOUT)
        return {"ok": out.returncode == 0, "message": "" if out.returncode == 0 else failure("mount", out)}

    target = entry["mount"]
    options = fstab_options(fstab_entries().get(target))
    if "x-systemd.automount" in options:
        # Looking inside an automount point is what mounts it.
        out = run(["ls", "-A", "--", target], timeout=ACTION_TIMEOUT)
    elif options & USER_MOUNT_OPTIONS:
        out = run(["mount", "--", target], timeout=ACTION_TIMEOUT)
    else:
        out = run(["systemctl", "start", mount_unit(target)], timeout=ACTION_TIMEOUT)
    if network_mounted(target):
        return {"ok": True, "message": ""}
    return {"ok": False, "message": failure("mount", out) if out.returncode != 0 else "The share didn't mount"}


def unmount(device):
    entry = next((d for d in drives() if d["device"] == device), None)
    if not entry:
        return {"ok": False, "message": "That drive is no longer listed"}
    if not entry["mounted"]:
        return {"ok": True, "message": ""}
    if not entry["unmountable"]:
        return {"ok": False, "message": "This drive can't be unmounted from here"}

    if not entry["network"]:
        out = run(["udisksctl", "unmount", "-b", entry["device"]], timeout=ACTION_TIMEOUT)
        return {"ok": out.returncode == 0, "message": "" if out.returncode == 0 else failure("unmount", out)}

    target = entry["mount"]
    options = fstab_options(fstab_entries().get(target))
    if options & USER_MOUNT_OPTIONS:
        out = run(["umount", "--", target], timeout=ACTION_TIMEOUT)
    else:
        # Stopping the mount unit leaves an automount armed, so the share comes
        # back the next time something opens it.
        out = run(["systemctl", "stop", mount_unit(target)], timeout=ACTION_TIMEOUT)
    if not network_mounted(target):
        return {"ok": True, "message": ""}
    return {"ok": False, "message": failure("unmount", out) if out.returncode != 0 else "The share is still mounted"}


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "drives":
        print(json.dumps(drives()))
    elif len(sys.argv) >= 3 and sys.argv[1] == "list":
        print(json.dumps(listing(sys.argv[2])))
    elif len(sys.argv) >= 3 and sys.argv[1] == "scan":
        print(json.dumps(scan(sys.argv[2])))
    elif len(sys.argv) >= 3 and sys.argv[1] == "mount":
        print(json.dumps(mount(sys.argv[2])))
    elif len(sys.argv) >= 3 and sys.argv[1] == "unmount":
        print(json.dumps(unmount(sys.argv[2])))
    else:
        print("usage: disk-usage.py drives | list <path> | scan <path> | mount <device> | unmount <device>", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
