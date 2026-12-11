import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// "This PC"-style disk overview: one card per drive or network share, with a
// usage bar for the mounted ones. Clicking a drive that isn't mounted mounts
// it; clicking a mounted one lists its folders, and clicking a folder goes
// into it. Sizes are only calculated when asked for from the right-click
// menu, which also opens folders and unmounts drives. Nothing on a drive is
// ever changed: the helper runs findmnt, lsblk and du, and mounts through
// udisksctl or systemd, which polkit governs.
Panel {
  id: root
  moduleName: "athesias.disks"
  ipcTarget: "athesias.disks"

  readonly property string helperPath: decodeURIComponent(String(Qt.resolvedUrl("disk-usage.py")).replace(/^file:\/\//, ""))
  readonly property int folderRows: setting("folderRows", 10)
  readonly property real warnAt: setting("warnPercent", 90) / 100

  readonly property string glyphFolder: String.fromCodePoint(0xF024B)
  readonly property string glyphFile: String.fromCodePoint(0xF0214)
  readonly property string glyphExpand: String.fromCodePoint(0xF0142)
  readonly property string glyphCollapse: String.fromCodePoint(0xF0140)

  property var drives: []
  property string expandedDevice: ""
  property string currentPath: ""
  property bool drivesQueued: false

  // Browsing: each folder's subfolders, read with one readdir per click.
  property var folderLists: ({})
  property string listingPath: ""
  property string queuedListPath: ""

  // Sizes: du runs only when asked (Calculate Size), one folder at a time,
  // and a result stays until it's recalculated.
  property var scanCache: ({})
  property string activeScanPath: ""
  property var scanQueue: []

  // Mounting and unmounting: one at a time, with the drive it's working on
  // and the last failure for each drive (plain text from the helper).
  property string actionDevice: ""
  property string actionVerb: ""
  readonly property string busyDevice: actionProc.running ? actionDevice : ""
  property var driveErrors: ({})
  // The right-click menu's entries ({ text, action, drive, path }), and
  // where it sits. Empty when it's closed.
  property var menuItems: []
  property real menuX: 0
  property real menuY: 0

  readonly property var currentScan: scanCache[currentPath] || null
  readonly property var currentFolders: folderLists[currentPath] || null
  readonly property bool currentCalculating: calculating(currentPath)
  readonly property bool currentListing: listProc.running && listingPath === currentPath
  // A folder whose size has been calculated shows its breakdown, biggest
  // first; any other folder shows its subfolders by name.
  readonly property var listing: Model.visibleEntries(currentScan, folderRows)
  readonly property color fg: root.bar ? root.bar.foreground : Commons.Color.foreground

  function usageColor(drive) {
    return Model.usedFraction(drive) >= root.warnAt ? Commons.Color.urgent : root.fg
  }

  function refreshDrives() {
    // A refresh asked for mid-read (right after a mount) runs once it ends,
    // so the list doesn't keep the old state.
    if (drivesProc.running) drivesQueued = true
    else drivesProc.running = true
  }

  function setDriveError(device, message) {
    var next = Object.assign({}, driveErrors)
    if (message) next[device] = message
    else delete next[device]
    driveErrors = next
  }

  // Mount or unmount through the helper, which looks the drive up again and
  // lets udisks, systemd and polkit decide. Arguments go to the process
  // as-is, never through a shell.
  function runDriveAction(verb, drive) {
    if (actionProc.running || !drive) return
    setDriveError(drive.device, "")
    actionDevice = drive.device
    actionVerb = verb
    actionProc.command = ["python3", root.helperPath, verb, drive.device]
    actionProc.running = true
  }

  function finishDriveAction(raw) {
    var result
    try { result = JSON.parse(raw) } catch (e) { result = null }
    if (!result || !result.ok)
      setDriveError(actionDevice, result && result.message ? String(result.message) : "Something went wrong")
    if (actionVerb === "unmount" && expandedDevice === actionDevice) expandedDevice = ""
    refreshDrives()
  }

  // Right-click on a mounted drive: open its root, and unmount it when that's
  // allowed. Right-click on a folder: open that folder.
  function sizeMenuItem(path) {
    if (calculating(path)) return { text: "Stop Calculating", action: "stop", path: path }
    return { text: scanCache[path] ? "Recalculate Size" : "Calculate Size", action: "calculate", path: path }
  }

  function folderMenu(path) {
    return [{ text: "Open in File Manager", action: "open", path: path }, sizeMenuItem(path)]
  }

  function driveMenuItems(drive) {
    if (!Model.isMounted(drive) || !drive.mount) return []
    var items = folderMenu(drive.mount)
    if (drive.unmountable) items.push({ text: "Unmount", action: "unmount", drive: drive })
    return items
  }

  function folderMenuItems(entry) {
    if (!entry || entry.dir !== true || !entry.path) return []
    return folderMenu(entry.path)
  }

  function openMenu(items, item, x, y) {
    if (!items || items.length === 0) return
    var spot = item.mapToItem(keyCatcher, x, y)
    menuX = spot.x
    menuY = spot.y
    menuColumn.widestRow = 0
    menuItems = items
  }

  function closeMenu() {
    menuItems = []
  }

  function runMenuItem(entry) {
    closeMenu()
    if (entry.action === "unmount") {
      runDriveAction("unmount", entry.drive)
    } else if (entry.action === "open") {
      openInFileManager(entry.path)
    } else if (entry.action === "calculate") {
      calculate(entry.path)
    } else if (entry.action === "stop") {
      stopCalculating(entry.path)
    }
  }

  // The user's default folder app (xdg-mime inode/directory) opens it. The
  // path goes in as an argument, never through a shell, and it's always
  // absolute, so xdg-open can't mistake it for an option.
  function openInFileManager(path) {
    var target = String(path || "")
    if (target.charAt(0) !== "/") return
    Commons.Util.execArgv(["uwsm-app", "--", "xdg-open", target])
    root.close()
  }

  function toggleDrive(drive) {
    // A click mounts a drive that isn't mounted; it never unmounts one.
    if (!Model.isMounted(drive)) {
      if (drive.mountable) runDriveAction("mount", drive)
      return
    }
    if (!Model.browsable(drive)) return
    if (expandedDevice === drive.device) {
      expandedDevice = ""
      return
    }
    expandedDevice = drive.device
    browse(drive.mount)
  }

  function browse(path) {
    currentPath = path
    // Always reread: it's one readdir, and the folder may have changed.
    if (listProc.running) {
      queuedListPath = path
      return
    }
    listingPath = path
    listProc.command = ["python3", root.helperPath, "list", path]
    listProc.running = true
  }

  function storeList(raw) {
    var data
    try { data = JSON.parse(raw) } catch (e) { return }
    if (!data || typeof data.path !== "string") return
    var next = Object.assign({}, folderLists)
    next[data.path] = data
    // The helper resolves symlinks; keep the name it was asked for too.
    if (listingPath !== data.path) next[listingPath] = data
    folderLists = next
  }

  function calculating(path) {
    return (scanProc.running && activeScanPath === path) || scanQueue.indexOf(path) !== -1
  }

  function calculate(path) {
    if (!path || calculating(path)) return
    scanQueue = scanQueue.concat([path])
    nextScan()
  }

  function stopCalculating(path) {
    if (scanQueue.indexOf(path) !== -1) {
      scanQueue = scanQueue.filter(function(p) { return p !== path })
      return
    }
    // Killing du leaves half its output, which doesn't parse, so nothing is
    // stored; onExited moves on to the next folder.
    if (scanProc.running && activeScanPath === path) scanProc.running = false
  }

  function nextScan() {
    if (scanProc.running || scanQueue.length === 0) return
    activeScanPath = scanQueue[0]
    scanQueue = scanQueue.slice(1)
    scanProc.command = ["python3", root.helperPath, "scan", activeScanPath]
    scanProc.running = true
  }

  function storeScan(raw) {
    var data
    try { data = JSON.parse(raw) } catch (e) { return }
    if (!data || typeof data.path !== "string") return
    data.scannedAt = Date.now()
    var next = Object.assign({}, scanCache)
    next[data.path] = data
    if (activeScanPath !== data.path) next[activeScanPath] = data
    scanCache = next
  }

  // What a folder row shows on the right: its size once calculated.
  function sizeLabel(entry) {
    if (!entry) return ""
    if (entry.size !== undefined) return Model.formatBytes(entry.size)
    if (scanProc.running && activeScanPath === entry.path) return "Calculating…"
    if (scanQueue.indexOf(entry.path) !== -1) return "Waiting…"
    var scanned = scanCache[entry.path]
    return scanned ? Model.formatBytes(scanned.total) : ""
  }

  onOpenedChanged: {
    if (opened) refreshDrives()
    else closeMenu()
  }

  // Panel doesn't carry the bar geometry BarWidget does, so lift it here. On a
  // left/right bar the slot is the bar's width and one icon tall; on a
  // top/bottom bar it is one icon wide and the bar's height.
  readonly property bool vertical: bar ? bar.vertical : false
  readonly property int barSize: bar ? bar.barSize : Style.bar.sizeHorizontal

  implicitWidth: vertical ? barSize : button.implicitWidth
  implicitHeight: vertical ? button.implicitHeight : barSize

  Process {
    id: drivesProc
    command: ["python3", root.helperPath, "drives"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          var list = JSON.parse(text)
          if (Array.isArray(list) && list.length > 0) root.drives = list
        } catch (e) {}
      }
    }
    onExited: {
      if (!root.drivesQueued) return
      root.drivesQueued = false
      Qt.callLater(root.refreshDrives)
    }
  }

  Process {
    id: actionProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.finishDriveAction(text)
    }
  }

  Process {
    id: listProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.storeList(text)
    }
    onExited: {
      if (root.queuedListPath === "") return
      var next = root.queuedListPath
      root.queuedListPath = ""
      Qt.callLater(function() { root.browse(next) })
    }
  }

  Process {
    id: scanProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.storeScan(text)
    }
    onExited: Qt.callLater(root.nextScan)
  }

  Timer {
    interval: 15000
    running: root.opened
    repeat: true
    onTriggered: root.refreshDrives()
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: Model.driveGlyph(null)
    tooltipText: ""
    onPressed: function(b) { root.toggle() }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(420))
    contentHeight: panel.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      // Esc closes the right-click menu first, then the panel.
      onCloseRequested: root.menuItems.length > 0 ? root.closeMenu() : root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Flickable {
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        interactive: contentHeight > height
        boundsBehavior: Flickable.StopAtBounds
        clip: true

        Column {
          id: column
          width: parent.width
          spacing: Style.space(12)

          PanelHero {
            foreground: root.fg
            fontFamily: root.bar.fontFamily
            title: "Disks"
            meta: root.drives.length === 1 ? "1 drive" : root.drives.length + " drives"
            iconComponent: Component {
              Text {
                textFormat: Text.PlainText
                text: Model.driveGlyph(null)
                color: root.fg
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          Repeater {
            model: root.drives

            Column {
              id: driveBlock
              required property var modelData
              readonly property bool expanded: root.expandedDevice === modelData.device
              readonly property bool mounted: Model.isMounted(modelData)
              readonly property bool browsable: Model.browsable(modelData)
              readonly property bool mountable: !mounted && modelData.mountable === true
              readonly property bool unmountable: mounted && modelData.unmountable === true
              readonly property bool busy: root.busyDevice === modelData.device
              readonly property string error: root.driveErrors[modelData.device] || ""
              readonly property bool clickable: !busy && (browsable || mountable)

              width: column.width
              spacing: Style.space(8)

              PanelSeparator { foreground: root.fg }

              // ---------- Drive card ----------
              Item {
                width: parent.width
                implicitHeight: driveCard.implicitHeight + Style.space(12)

                Rectangle {
                  anchors.fill: parent
                  radius: Style.cornerRadius
                  color: driveMouse.containsMouse && driveBlock.clickable ? Style.hoverFillFor(root.fg, Commons.Color.accent, Commons.Color.urgent) : "transparent"
                  Behavior on color { ColorAnimation { duration: 120 } }
                }

                Column {
                  id: driveCard
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.leftMargin: Style.space(6)
                  anchors.rightMargin: Style.space(6)
                  spacing: Style.space(6)

                  Item {
                    width: parent.width
                    implicitHeight: Math.max(driveIcon.implicitHeight, driveNames.implicitHeight)

                    Text {
                      id: driveIcon
                      textFormat: Text.PlainText
                      text: Model.driveGlyph(driveBlock.modelData)
                      color: root.fg
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.iconLarge
                      anchors.left: parent.left
                      anchors.verticalCenter: parent.verticalCenter
                    }

                    Column {
                      id: driveNames
                      anchors.left: driveIcon.right
                      anchors.leftMargin: Style.space(10)
                      anchors.right: drivePercent.left
                      anchors.rightMargin: Style.space(8)
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: Style.space(1)

                      Text {
                        width: parent.width
                        textFormat: Text.PlainText
                        text: driveBlock.modelData.label
                        color: root.fg
                        font.family: root.bar.fontFamily
                        font.pixelSize: Style.font.subtitle
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Text {
                        width: parent.width
                        textFormat: Text.PlainText
                        text: Model.driveSubtitle(driveBlock.modelData)
                        visible: text !== ""
                        color: Qt.darker(root.fg, 1.4)
                        font.family: root.bar.fontFamily
                        font.pixelSize: Style.font.caption
                        elide: Text.ElideRight
                      }
                    }

                    Text {
                      id: drivePercent
                      textFormat: Text.PlainText
                      // A drive that can be mounted says so where its fill level would be.
                      text: driveBlock.mounted ? Model.percent(driveBlock.modelData) + "%"
                        : driveBlock.mountable && !driveBlock.busy ? "Mount" : ""
                      color: driveBlock.mounted ? root.usageColor(driveBlock.modelData) : Qt.darker(root.fg, 1.4)
                      font.family: root.bar.fontFamily
                      font.pixelSize: driveBlock.mounted ? Style.font.heading : Style.font.bodySmall
                      font.bold: driveBlock.mounted
                      anchors.right: chevron.left
                      anchors.rightMargin: Style.space(8)
                      anchors.verticalCenter: parent.verticalCenter
                    }

                    Text {
                      id: chevron
                      textFormat: Text.PlainText
                      text: !driveBlock.browsable ? "" : driveBlock.expanded ? root.glyphCollapse : root.glyphExpand
                      color: Qt.darker(root.fg, 1.4)
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.icon
                      anchors.right: parent.right
                      anchors.verticalCenter: parent.verticalCenter
                    }
                  }

                  UsageBar {
                    visible: driveBlock.mounted
                    width: parent.width
                    fraction: Model.usedFraction(driveBlock.modelData)
                    fillColor: root.usageColor(driveBlock.modelData)
                  }

                  Text {
                    width: parent.width
                    textFormat: Text.PlainText
                    text: driveBlock.busy ? (root.actionVerb === "mount" ? "Mounting…" : "Unmounting…")
                      : Model.usageLine(driveBlock.modelData)
                    color: Qt.darker(root.fg, 1.4)
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    elide: Text.ElideRight
                  }

                  // Why the last mount or unmount failed, from the helper.
                  Text {
                    width: parent.width
                    visible: driveBlock.error !== "" && !driveBlock.busy
                    textFormat: Text.PlainText
                    text: driveBlock.error
                    color: Commons.Color.urgent
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    wrapMode: Text.Wrap
                    maximumLineCount: 3
                    elide: Text.ElideRight
                  }
                }

                MouseArea {
                  id: driveMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  acceptedButtons: Qt.LeftButton | Qt.RightButton
                  cursorShape: driveBlock.clickable ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: function(mouse) {
                    if (driveBlock.busy) return
                    if (mouse.button === Qt.RightButton) {
                      root.openMenu(root.driveMenuItems(driveBlock.modelData), driveMouse, mouse.x, mouse.y)
                      return
                    }
                    root.toggleDrive(driveBlock.modelData)
                  }
                }
              }

              // ---------- Folder breakdown ----------
              Column {
                visible: driveBlock.expanded
                width: parent.width
                spacing: Style.space(4)

                // Breadcrumb: each segment jumps back up to that folder.
                Flow {
                  width: parent.width
                  spacing: Style.space(2)

                  Repeater {
                    model: driveBlock.expanded ? Model.crumbs(driveBlock.modelData, root.currentPath) : []

                    Row {
                      required property var modelData
                      required property int index
                      spacing: Style.space(2)

                      Text {
                        visible: index > 0
                        textFormat: Text.PlainText
                        text: "›"
                        color: Qt.darker(root.fg, 1.6)
                        font.family: root.bar.fontFamily
                        font.pixelSize: Style.font.bodySmall
                      }

                      Text {
                        readonly property bool isCurrent: modelData.path === root.currentPath
                        textFormat: Text.PlainText
                        text: modelData.name
                        color: isCurrent ? root.fg : Qt.darker(root.fg, crumbMouse.containsMouse ? 1.1 : 1.4)
                        font.family: root.bar.fontFamily
                        font.pixelSize: Style.font.bodySmall
                        font.bold: isCurrent
                        font.underline: !isCurrent && crumbMouse.containsMouse

                        MouseArea {
                          id: crumbMouse
                          anchors.fill: parent
                          hoverEnabled: true
                          acceptedButtons: Qt.LeftButton | Qt.RightButton
                          cursorShape: parent.isCurrent ? Qt.ArrowCursor : Qt.PointingHandCursor
                          onClicked: function(mouse) {
                            if (mouse.button === Qt.RightButton)
                              root.openMenu(root.folderMenu(modelData.path), crumbMouse, mouse.x, mouse.y)
                            else if (!parent.isCurrent)
                              root.browse(modelData.path)
                          }
                        }
                      }
                    }
                  }

                  Text {
                    visible: root.currentCalculating && root.currentScan !== null
                    textFormat: Text.PlainText
                    text: "  recalculating…"
                    color: Qt.darker(root.fg, 1.6)
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.caption
                  }
                }

                Text {
                  id: measuringText
                  visible: driveBlock.expanded && root.currentCalculating && root.currentScan === null
                  width: parent.width
                  topPadding: Style.space(6)
                  bottomPadding: Style.space(6)
                  textFormat: Text.PlainText
                  text: "Calculating sizes…"
                  color: Qt.darker(root.fg, 1.4)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.bodySmall

                  SequentialAnimation on opacity {
                    running: measuringText.visible
                    loops: Animation.Infinite
                    NumberAnimation { from: 1.0; to: 0.4; duration: 700; easing.type: Easing.InOutSine }
                    NumberAnimation { from: 0.4; to: 1.0; duration: 700; easing.type: Easing.InOutSine }
                  }
                }

                // ---- Sized: the calculated breakdown, biggest first ----

                Text {
                  visible: driveBlock.expanded && root.currentScan !== null && root.listing.rows.length === 0
                  width: parent.width
                  topPadding: Style.space(6)
                  bottomPadding: Style.space(6)
                  textFormat: Text.PlainText
                  text: root.currentScan && root.currentScan.error ? root.currentScan.error : "Empty"
                  color: Qt.darker(root.fg, 1.4)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.bodySmall
                }

                Repeater {
                  model: driveBlock.expanded && root.currentScan ? root.listing.rows : []

                  FolderRow {
                    required property var modelData
                    width: parent.width
                    entry: modelData
                    total: root.currentScan ? root.currentScan.total : 0
                  }
                }

                Text {
                  visible: driveBlock.expanded && root.currentScan !== null && root.listing.restCount > 0
                  width: parent.width
                  leftPadding: Style.space(8)
                  textFormat: Text.PlainText
                  text: "+ " + root.listing.restCount + " smaller item" + (root.listing.restCount === 1 ? "" : "s")
                    + (root.listing.restSize > 0 ? " · " + Model.formatBytes(root.listing.restSize) : "")
                  color: Qt.darker(root.fg, 1.6)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                }

                // ---- Not sized: subfolders by name ----

                Text {
                  readonly property bool waiting: root.currentFolders === null && root.currentListing
                  readonly property string problem: root.currentFolders ? root.currentFolders.error || "" : ""
                  readonly property bool empty: root.currentFolders !== null && problem === ""
                    && root.currentFolders.folders.length === 0 && root.currentFolders.files === 0
                  visible: driveBlock.expanded && root.currentScan === null && !root.currentCalculating
                    && (waiting || problem !== "" || empty)
                  width: parent.width
                  topPadding: Style.space(6)
                  bottomPadding: Style.space(6)
                  textFormat: Text.PlainText
                  text: waiting ? "Opening…" : problem !== "" ? problem : "Empty"
                  color: Qt.darker(root.fg, 1.4)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  wrapMode: Text.Wrap
                }

                Repeater {
                  model: driveBlock.expanded && !root.currentScan && root.currentFolders ? root.currentFolders.folders : []

                  FolderRow {
                    required property var modelData
                    width: parent.width
                    entry: modelData
                  }
                }

                Text {
                  readonly property var info: root.currentFolders
                  visible: driveBlock.expanded && root.currentScan === null && info !== null
                    && (info.files > 0 || info.more > 0)
                  width: parent.width
                  leftPadding: Style.space(8)
                  textFormat: Text.PlainText
                  text: {
                    if (!info) return ""
                    var parts = []
                    if (info.more > 0) parts.push("+ " + info.more + " more folder" + (info.more === 1 ? "" : "s"))
                    if (info.files > 0) parts.push(info.files + " file" + (info.files === 1 ? "" : "s")
                      + " · " + Model.formatBytes(info.filesSize))
                    return parts.join("   ")
                  }
                  color: Qt.darker(root.fg, 1.6)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                }

                Text {
                  visible: driveBlock.expanded && root.currentScan === null && !root.currentCalculating
                    && root.currentFolders !== null && root.currentFolders.error === ""
                    && root.currentFolders.folders.length > 0
                  width: parent.width
                  leftPadding: Style.space(8)
                  wrapMode: Text.WordWrap
                  textFormat: Text.PlainText
                  text: "Right-click a folder to calculate its size."
                  color: Qt.darker(root.fg, 1.6)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                }

                Text {
                  visible: driveBlock.expanded && root.currentScan !== null && root.currentScan.denied > 0
                  width: parent.width
                  leftPadding: Style.space(8)
                  wrapMode: Text.WordWrap
                  textFormat: Text.PlainText
                  text: "Some system folders need admin access to measure, so totals here may be a little low."
                  color: Qt.darker(root.fg, 1.6)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                }
              }
            }
          }
        }
      }

      // The right-click menu sits over the scrolling list, so the panel's
      // edge doesn't clip it. A click anywhere else closes it.
      MouseArea {
        anchors.fill: parent
        visible: root.menuItems.length > 0
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onPressed: root.closeMenu()
      }

      BorderSurface {
        id: driveMenu
        visible: root.menuItems.length > 0
        width: Math.max(Style.space(140), menuColumn.widestRow) + padding * 2
        height: menuColumn.implicitHeight + padding * 2
        x: Math.max(0, Math.min(root.menuX, parent.width - width))
        y: Math.max(0, Math.min(root.menuY, parent.height - height))
        radius: Style.cornerRadius
        color: Commons.Color.popups.background
        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Style.normalBorderWidth)
        padding: Style.spacing.sm

        Column {
          id: menuColumn
          x: driveMenu.contentLeftInset
          y: driveMenu.contentTopInset
          width: driveMenu.width - driveMenu.contentLeftInset - driveMenu.contentRightInset
          property real widestRow: 0

          Repeater {
            id: menuRepeater
            model: root.menuItems

            delegate: PopupMenuRow {
              required property var modelData
              text: modelData.text
              onTriggered: root.runMenuItem(modelData)
              Component.onCompleted: menuColumn.widestRow = Math.max(menuColumn.widestRow, contentWidth)
            }
          }
        }
      }
    }
  }

  component UsageBar: Item {
    property real fraction: 0
    property color fillColor: root.fg
    property real thickness: Style.space(8)

    implicitHeight: thickness

    Rectangle {
      id: track
      anchors.fill: parent
      radius: height / 2
      color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.12)
    }

    Rectangle {
      anchors.left: track.left
      anchors.verticalCenter: track.verticalCenter
      height: track.height
      radius: track.radius
      color: parent.fillColor
      width: parent.fraction > 0 ? Math.max(track.height, track.width * parent.fraction) : 0

      Behavior on width { NumberAnimation { duration: 320; easing.type: Easing.OutCubic } }
      Behavior on color { ColorAnimation { duration: 220 } }
    }
  }

  // One folder/file line: a faint proportional bar behind the name shows its
  // share of the current folder at a glance.
  component FolderRow: Item {
    id: row
    property var entry: ({})
    property real total: 0
    readonly property real share: total > 0 ? Math.min(1, entry.size / total) : 0
    readonly property bool browsable: entry.dir === true

    implicitHeight: Style.spacing.popupRowHeight

    Rectangle {
      anchors.fill: parent
      radius: Style.cornerRadius
      color: rowMouse.containsMouse && row.browsable ? Style.hoverFillFor(root.fg, Commons.Color.accent, Commons.Color.urgent) : "transparent"
    }

    Rectangle {
      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      width: parent.width * row.share
      radius: Style.cornerRadius
      color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.10)
      Behavior on width { NumberAnimation { duration: 260; easing.type: Easing.OutCubic } }
    }

    Text {
      id: rowIcon
      textFormat: Text.PlainText
      text: row.browsable ? root.glyphFolder : root.glyphFile
      color: Qt.darker(root.fg, 1.3)
      font.family: root.bar.fontFamily
      font.pixelSize: Style.font.icon
      anchors.left: parent.left
      anchors.leftMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      textFormat: Text.PlainText
      text: Model.displayName(row.entry)
      color: root.fg
      font.family: root.bar.fontFamily
      font.pixelSize: Style.font.body
      elide: Text.ElideMiddle
      anchors.left: rowIcon.right
      anchors.leftMargin: Style.space(8)
      anchors.right: rowSize.left
      anchors.rightMargin: Style.space(10)
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      id: rowSize
      textFormat: Text.PlainText
      text: root.sizeLabel(row.entry)
      color: row.entry.size === undefined && !root.scanCache[row.entry.path] ? Qt.darker(root.fg, 1.5) : root.fg
      font.family: root.bar.fontFamily
      font.pixelSize: row.entry.size === undefined && !root.scanCache[row.entry.path] ? Style.font.caption : Style.font.body
      font.bold: row.entry.size !== undefined || !!root.scanCache[row.entry.path]
      anchors.right: rowChevron.left
      anchors.rightMargin: Style.space(6)
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      id: rowChevron
      textFormat: Text.PlainText
      text: root.glyphExpand
      opacity: row.browsable ? 1 : 0
      color: Qt.darker(root.fg, 1.5)
      font.family: root.bar.fontFamily
      font.pixelSize: Style.font.bodySmall
      anchors.right: parent.right
      anchors.rightMargin: Style.space(6)
      anchors.verticalCenter: parent.verticalCenter
    }

    MouseArea {
      id: rowMouse
      anchors.fill: parent
      hoverEnabled: true
      enabled: row.browsable
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      cursorShape: row.browsable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: function(mouse) {
        if (mouse.button === Qt.RightButton) root.openMenu(root.folderMenuItems(row.entry), rowMouse, mouse.x, mouse.y)
        else root.browse(row.entry.path)
      }
    }
  }
}
