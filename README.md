# Disks

A "This PC"-style disk usage popup for the [Omarchy](https://omarchy.org/) bar.
Click the drive icon to see how full every drive is at a glance, browse into
any drive, and calculate folder sizes when you want to find out what's taking
up the space. Disks and network shares that aren't mounted are listed too, and
a click mounts them.

<p>
  <img src="preview.png" alt="Every drive and network share with its fill level, and two that aren't mounted" width="270">
  <img src="preview-browse.png" alt="A drive's folders listed by name, one being measured, with the right-click menu open" width="270">
  <img src="preview-folders.png" alt="A measured folder listing its contents biggest first" width="270">
</p>

It never changes what's on a drive: there is nothing to format, delete or
move. The only things it changes are which drives are mounted, through
`udisksctl` and systemd, so polkit decides what you're allowed to do.

## Install

```bash
omarchy plugin add https://github.com/Athesias/omarchy-disks-plugin.git --enable
```

Omarchy clones the repo, validates it, and only then installs and enables it.
To place it somewhere specific on the bar:

```bash
omarchy bar move athesias.disks --section right --before omarchy.network
```

## Remove

```bash
omarchy plugin remove athesias.disks
```

This takes the widget off the bar and deletes its folder from
`~/.config/omarchy/plugins/`. To keep it installed but hidden, use
`omarchy plugin disable athesias.disks` instead.

## Using it

- **Click the icon** to open the popup. Each mounted drive gets a card with its
  label, disk model, used percentage, a usage bar and "X free of Y". Mounted
  network shares (CIFS, NFS, SSHFS) show the server's free space the same way.
- **Click a drive that isn't mounted** ("Mount" on the right) to mount it. A
  second click doesn't unmount it.
- **Click a mounted drive** to list its folders, alphabetically with hidden
  ones last, and a count of the files beside them. **Click a folder** to go
  into it. The breadcrumb above the list (`G › SteamLibrary › steamapps`)
  jumps back up to any level. Browsing never measures anything, so it's quick
  on a network share too.
- **Right-click** a drive, a folder, or a breadcrumb segment for a menu:
  - **Open in File Manager** opens it in your default folder app
    (`xdg-mime query default inode/directory`).
  - **Calculate Size** measures it with `du`. A folder's total appears in its
    row, and once a folder is measured, opening it lists its contents biggest
    first, with a faint bar behind each row showing its share. Measuring a
    drive or a breadcrumb segment sizes every row at that level at once.
    Calculations run one at a time; while one runs or waits, the entry reads
    **Stop Calculating**, and once it's done, **Recalculate Size**.
  - **Unmount**, on a mounted drive. The system drive, and anything holding
    `/home`, `/var` or `/usr`, never offers it.
- `Esc` closes the right-click menu, then the popup; `Tab` moves to the
  neighbouring bar panel.

Colors, fonts, corner rounding and spacing all come from the shell's theme
tokens, so it follows whatever Omarchy theme you switch to.

## Settings

Set these on the widget's entry with `omarchy bar set`:

| Key           | Default | What it does                                          |
|---------------|---------|-------------------------------------------------------|
| `folderRows`  | `10`    | Rows a measured folder lists before the rest fold into "+ N smaller items" |
| `warnPercent` | `90`    | Fill level at which a drive's bar and percentage turn the theme's urgent color |

```bash
omarchy bar set athesias.disks folderRows 15 --json
omarchy bar set athesias.disks warnPercent 85 --json
```

## How it works

`disk-usage.py` is a small helper with five commands:

- `drives` lists mounted block-device filesystems and network shares from
  `findmnt`, groups mounts that share a device into one drive, and adds the
  label, model and transport from `lsblk`. Pseudo filesystems and the `/boot` /
  `/efi` partitions are left out. Disks with nothing mounted from them, and
  network shares in `/etc/fstab` that aren't mounted (an automount that hasn't
  fired), are listed as not mounted; the helper doesn't touch them, since
  asking an automount for its size would mount it.
- `mount <device>` and `unmount <device>` look the drive up in a fresh `drives`
  listing and act only on what it offers. A local disk is mounted with
  `udisksctl mount` on its largest filesystem (the data partition rather than
  an EFI or recovery one) and lands under `/run/media/$USER`. A network share
  is mounted the way its fstab entry allows: by opening the folder of an
  `x-systemd.automount` entry, with `mount` for a `user` entry, or with
  `systemctl start` on its mount unit; it is unmounted with `umount` or
  `systemctl stop`.
- `list <path>` reads the folder once: its subfolders (symlinks aren't
  followed), and how many files it holds and their total size. It runs on
  every click, so the list is always current.
- `scan <path>` runs `du -x -a -d1` on the folder. It runs only when you pick
  Calculate Size, and the result stays until you recalculate or the shell
  restarts. Stopping a calculation stops `du` with it.

Drives are only re-read while the popup is open, and nothing is measured
unless you ask, so the widget does no work in the background.

### btrfs

On btrfs installs (Omarchy's default) `/home`, `/var/log` and the package cache
are separate subvolumes mounted on the same drive. The helper recognizes those
nested mounts, measures them separately and credits them to the right parent
folder, so the system drive's breakdown includes your home folder.

Because btrfs compresses files, folder totals can add up to more than the
drive's "used" figure: `du` counts files at their uncompressed size.

### Permissions

The helper runs as your user and never asks for elevated rights itself.
Mounting and unmounting go through polkit: with Omarchy's defaults a USB drive
mounts without a prompt, while an internal disk or a systemd mount unit asks
for your password in Omarchy's polkit prompt. If polkit refuses, or you cancel
the prompt, the drive's card says so in the urgent color.

Browsing and size calculations run as your user too. A folder you can't read
(for example `/root`) says so when you open it. Some system folders (parts of
`/var/lib`) can't be measured that way, so their sizes are undercounted; when
that happens the popup says so under the folder list.

## Requirements

`python3`, `util-linux` (`findmnt`, `lsblk`, `mount`), `coreutils` (`du`),
`udisks2` (`udisksctl`) and systemd, all present on a stock Omarchy install.

## License

MIT
