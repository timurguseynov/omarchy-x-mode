import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import QtQuick
import qs.Commons
import "logic.js" as Logic

// Vertical app dock on the right edge. Shows pinned + running apps (one icon
// per app class) and focuses the app's group on click.
Item {
  id: root

  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property var shell: null
  property var manifest: null

  // Overlays (own files, same plugin). The switcher reuses the dock's icon
  // resolution so its row shows real app icons (it has no index of its own).
  SnapPreview {}
  Switcher { dock: root }

  property var clients: []
  // Events land here first. `clients` is what the column reads, and assigning
  // it resizes the layer. That commit waits on a frame callback; if it happens
  // inside the event handler the nest blocks writing the rest of the burst and
  // the callback never arrives, so the card stays one icon tall.
  property var clientBuf: []
  property var pinned: []
  // The running column's launch order, oldest first, so a new app joins the
  // bottom of the column (logic.js buildDockApps, kept by reconcileDockOrder).
  // Persisted next to the pin list, so a shell restart keeps the column instead
  // of re-sorting it alphabetically.
  property var classOrder: []
  property bool classOrderLoaded: false
  property var apps: []
  property string appsSig: ""
  // Apps we just launched (via the dock) that have not appeared yet, so repeated
  // clicks do not spawn several instances.
  property var launching: ({})
  // Icons, display names, the "New Window" command and the single-instance
  // flag all come from one shared resolver (Panel.qml uses the same one).
  IconResolver { id: icons }
  property bool menuOpen: false
  property var menuApp: null
  // Screen Y of the icon the menu was opened from, so the popup lines up with
  // the button instead of sitting in the middle of the dock.
  property real menuY: 0
  // Screen Y of the dock panel's top edge (its layer-shell top margin), needed
  // to turn an icon's window-local Y into a screen Y for the menu.
  property real dockPanelTop: 0
  property bool xModeOn: true
  // The mode of the workspace on screen, as the pack publishes it
  // ($XDG_RUNTIME_DIR/omarchy-x-mode.workspace, written whenever the active
  // workspace changes). The dock is a layer surface, so it belongs to the monitor
  // and not to a workspace: "only on xmode desktops" means the dock hides itself,
  // and this is the one piece of the pack's state it cannot get from Hyprland.
  property string workspaceMode: ""
  // The panel's "Show dock" option. The dock's own half of it: the layer is
  // hidden while it is off, and the card stops counting for the snap inset
  // because no layer is there to be read. Default on, so a file written before
  // the option existed keeps its dock.
  property bool dockOn: true
  // Pinned-icon drag reorder (Mac dock style). Track by class so Repeater
  // reshuffles do not flash the icon back to its old slot on drop.
  property string dragCls: ""
  property int dragFromIndex: -1
  property int dragHoverIndex: -1
  property real dragGhostY: 0
  property real dragHotY: 0
  readonly property bool dragActive: dragCls !== ""

  readonly property var pinnedApps: apps.filter(function(a) { return a.pinned })
  readonly property var runningApps: apps.filter(function(a) { return !a.pinned })
  // Depends on appsSig as well as menuOpen: menuApp is a snapshot taken when
  // the menu opened, so a window whose title changes afterwards (a file
  // manager navigating to another folder) would keep showing the old title
  // until the menu was closed. appsSig changes whenever rebuildApps() runs.
  readonly property var menuActionsModel: (menuOpen && appsSig) ? menuActions() : []
  readonly property bool emptyDock: pinnedApps.length === 0 && runningApps.length === 0

  readonly property string pinnedPath: Quickshell.env("HOME") + "/.config/omarchy/x-mode-dock.json"
  readonly property string classOrderPath: Quickshell.env("HOME") + "/.config/omarchy/x-mode-dock-order.json"
  // What the card is actually showing, one class per line, next to the other
  // files the pack keeps in the runtime directory. The card's box says how many
  // icons there are but not which, and the order is what the click helpers
  // depend on -- a test cannot tell a stale order from a missed click without
  // it. Written only when the published list changes, the same moment the
  // icons move.
  readonly property string orderPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-x-mode.dock-order"
  // What the dock believes is focused, next to the column. A click on the app the
  // user is already looking at is a no-op only when the dock *knows* it is active
  // (`runMenuAction`/`activateApp` compare `app.cls === activeClass`), and that
  // knowledge arrives with the client snapshot, not with the click. A scenario
  // that clicked before the snapshot landed was clicking blind, and a fixed pause
  // was the barrier that hid it: one full run then read "clicking the focused
  // app's icon switched tabs" while the click log said `active=` (nothing).
  readonly property string focusPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-x-mode.dock-focus"
  // What the dock saw and what it did with it, one line per event, for the runs
  // where a click does nothing. A click that never reaches a handler and one the
  // handler throws away look identical from outside -- the app does not change --
  // and this is the difference. Off unless X_MODE_DOCK_DEBUG=1, so a normal
  // session writes nothing.
  readonly property bool debugClicks: Quickshell.env("X_MODE_DOCK_DEBUG") === "1"
  readonly property string clickLogPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-x-mode.dock-clicks"
  property var clickLog: []
  readonly property string launchPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-x-mode-launch.cmd"
  property int lastLaunchSeq: -1
  property bool launchFileReady: false
  readonly property int iconSize: 26
  readonly property int pad: 7
  readonly property int iconSpacing: 6
  // Visible card. Style.gapsOut is already half of Hyprland's general:gaps_out
  // (see Style.qml), so it is the screen margin the snap zones also use. Not
  // readonly: the inset test overrides it, and x-mode.lua reads the result off
  // the layer rather than keeping its own copy of this sum.
  property int cardWidth: iconSize + pad * 2
  property bool noGaps: false
  // No gaps is an xmode setting. The dock only shows there, so its screen
  // margin goes away with the option instead of following general:gaps_out,
  // which the other modes still use.
  readonly property int dockGap: noGaps ? 0 : (Style.gapsOut || 0)
  // Empty dock still paints a one-icon card so it does not collapse to a pill.
  readonly property int minIconsHeight: iconSize
  // Dock corner radius, following the window rounding (decoration:rounding via
  // Style.cornerRadius). A theme with square corners (0) keeps the dock square.
  readonly property int dockRadius: Math.round(Style.cornerRadius || 0)

  readonly property var focusedClient: {
    for (var i = 0; i < clients.length; i++) {
      if (clients[i].focusHistoryID === 0)
        return clients[i]
    }
    return null
  }
  readonly property string activeClass: focusedClient ? String(focusedClient.class || "") : ""
  readonly property int viewedWorkspace: {
    var fw = Hyprland.focusedWorkspace
    if (fw && typeof fw.id === "number")
      return fw.id
    var ws = focusedClient && focusedClient.workspace
    if (ws && typeof ws.id === "number")
      return ws.id
    return -1
  }

  // Thin wrapper: the model itself (grouping, order, sig) is pure in
  // logic.js so it is unit tested without a compositor. Only the side
  // effects stay here: clearing "launching" and publishing apps/sig.
  function rebuildApps() {
    var out = Logic.buildDockApps(clients, pinned, classOrder)
    // Remember today's running column. A class that quit drops out below and a
    // class that just appeared is appended at the end, which is what keeps a
    // new app at the bottom; the model placed it there already, so what is
    // remembered is the order the card is showing.
    var running = []
    for (var r = 0; r < out.length; r++) {
      if (!out[r].pinned && out[r].running)
        running.push(out[r].cls)
    }
    var next = Logic.reconcileDockOrder(classOrder, running)
    if (!Logic.samePins(next, classOrder)) {
      classOrder = next
      // Only once the state file has been read: the first rebuild runs before
      // the FileView has loaded, and writing here would replace the remembered
      // order with the alphabetical fallback on every start.
      if (classOrderLoaded)
        classOrderFile.setText(JSON.stringify(next) + "\n")
    }
    for (var i = 0; i < out.length; i++) {
      // The app appeared: it is no longer "launching".
      if (out[i].running && root.launching[out[i].cls] !== undefined)
        delete root.launching[out[i].cls]
    }
    var sig = Logic.dockAppsSig(out)
    if (sig !== root.appsSig) {
      root.appsSig = sig
      root.apps = out
      var order = []
      for (var j = 0; j < out.length; j++)
        order.push(out[j].cls)
      orderFile.setText(order.join("\n") + "\n")
    }
  }

  function samePins(a, b) {
    return Logic.samePins(a, b)
  }

  function noteClick(line) {
    if (!root.debugClicks)
      return
    var log = root.clickLog.slice(-40)
    log.push(Number(Date.now() % 100000).toFixed(3) + " " + line)
    root.clickLog = log
    clickFile.setText(log.join("\n") + "\n")
  }

  function focusAddr(addr) {
    if (!addr)
      return
    // On the dock's own Hyprland socket, not a fresh hyprctl. Spawning one
    // loses the race to whatever else is already talking to the nest, and the
    // click then does nothing until that queue drains.
    // hl.dsp.focus, not hyprbars.raise: raise is a plain plugin call, and
    // hl.dispatch only accepts a dispatcher, so the raise string comes back
    // as an error after the call. focus is the dispatcher that also moves
    // to the window's workspace. The pack raises a floating window from
    // window.active, which this focus emits.
    Hyprland.dispatch("hl.dsp.focus({ window = 'address:" + addr + "' })")
  }

  function focusGroup(app) {
    // Already focused on the workspace we are looking at. Raising this same
    // window keeps the current tab: choosing another member of the group is
    // what switched tabs. A bare return dropped the click when the cached
    // workspace was stale, so a window that had actually moved never got raised.
    if (app.cls === root.activeClass && root.focusedClient) {
      var fws = root.focusedClient.workspace
      var fid = fws && fws.id
      if (fid !== undefined && String(fid) === String(root.viewedWorkspace)) {
        focusAddr(root.focusedClient.address)
        return
      }
    }
    var addr = app.bestAddr
    if (app.ws && root.viewedWorkspace >= 0 && app.ws[String(root.viewedWorkspace)]) {
      var here = app.ws[String(root.viewedWorkspace)]
      addr = here && typeof here === "object" ? here.addr : here
    }
    focusAddr(addr)
  }

  function iconFor(cls) { return icons.iconFor(cls) }
  function appEntryFor(cls) { return icons.appEntryFor(cls) }
  function appDisplayName(cls) { return icons.appDisplayName(cls) }
  function isSingleInstance(cls) { return icons.isSingleInstance(cls) }

  // A click decides from `apps`, and `apps` is a publish behind: a client event
  // that has arrived but whose timer has not fired yet leaves the click looking
  // at the column as it was before that window appeared or changed focus. The
  // click then picks the window it knew about -- the other tab of the group, the
  // other workspace -- and the run that clicked right after focusing sees a tab
  // switch nobody asked for. Publish first, then decide.
  function flushClients() {
    if (!clientPublish.running)
      return
    clientPublish.stop()
    root.clients = root.clientBuf
    root.rebuildApps()
  }

  // The delegate hands over the app object it was built with, which the flush
  // above may have just replaced. Same class, current data.
  function freshApp(app) {
    if (!app)
      return app
    for (var i = 0; i < root.apps.length; i++) {
      if (root.apps[i].cls === app.cls)
        return root.apps[i]
    }
    return app
  }

  function activate(app) {
    // A left-click on the dock (now reachable while the menu is open, since
    // the overlay no longer covers it) dismisses any open menu.
    root.flushClients()
    app = root.freshApp(app)
    root.noteClick("activate " + app.cls + " running=" + app.running + " best=" + app.bestAddr + " active=" + root.activeClass)
    root.closeMenu()
    if (app.running) {
      focusGroup(app)
      return
    }
    root.launchApp(app)
  }

  // Launch a new instance of an app. Shared by the dock icon, the "New …"
  // menu item, and the tabbar + (command file / xmodelaunch). Debounce so a
  // double-click does not spawn two while the app is still starting. Spawn is
  // Hyprland's exec, so the app is not a child of the shell (uwsm-app hangs in
  // the nest and is not needed).
  function launchApp(app) {
    if (!app)
      return
    if (root.launching[app.cls])
      return
    root.launching[app.cls] = true
    launchClearTimer.restart()
    var line = Logic.launchExecLine(root.appEntryFor(app.cls), app.cls)
    if (line === "")
      return
    Hyprland.dispatch("hl.dsp.exec_cmd([=[" + line + "]=])")
  }

  function applyLaunchCmd(raw) {
    var m = Logic.parseLaunchCmd(raw)
    if (!m || m.seq === root.lastLaunchSeq)
      return
    root.lastLaunchSeq = m.seq
    root.launchApp({ cls: m.cls })
  }

  function togglePin(cls) {
    pinned = Logic.togglePinInList(pinned, cls)
    pinnedFile.setText(JSON.stringify(pinned, null, 2) + "\n")
    // Same as a drag reorder: the card reads `apps`, not `pinned`, so without
    // this the icon stays in the running section until a client event or the
    // 3s reconcile. The file watch cannot do it either: we already assigned
    // `pinned`, so onLoaded sees the same list and skips.
    rebuildApps()
  }

  function movePinTo(from, to) {
    var next = Logic.movePinInList(pinned, from, to)
    if (!next)
      return false
    pinned = next
    pinnedFile.setText(JSON.stringify(pinned, null, 2) + "\n")
    // Rebuild immediately so the dock order matches before we clear the ghost.
    rebuildApps()
    return true
  }

  function clearDrag() {
    dragCls = ""
    dragFromIndex = -1
    dragHoverIndex = -1
    dragGhostY = 0
    dragHotY = 0
  }

  function pinSlotAt(y, fromIndex) {
    // Center-based target with a little hysteresis so the slot does not flap
    // when the cursor sits on a boundary (that was the jitter).
    return Logic.pinSlotIndex(y, fromIndex, dragHoverIndex, iconSize + iconSpacing, iconSize, pinned.length)
  }

  function closeApp(app) {
    if (!app || !app.addrs)
      return
    for (var i = 0; i < app.addrs.length; i++)
      Hyprland.dispatch(Logic.windowCloseCommand(app.addrs[i]))
  }

  // Force Quit: SIGKILL, for the window whose app stopped reading its close
  // request. Hyprland's kill dispatcher is the one that does that, so this is
  // the same round trip closeApp makes, with the other dispatcher.
  function killApp(app) {
    if (!app || !app.addrs)
      return
    for (var i = 0; i < app.addrs.length; i++)
      Hyprland.dispatch(Logic.windowKillCommand(app.addrs[i]))
  }

  function openMenu(app, screenY) {
    root.flushClients()
    app = root.freshApp(app)
    // One gesture asks twice: the icon opens the menu from onReleased and again
    // from onClicked, two milliseconds apart in the dock's own click log. The
    // second request used to restart the deferred open, which closed and
    // re-created the menu layer in the middle of the click that was already
    // aimed at a row -- the row's press then landed on a layer that no longer
    // existed, and the log showed `openMenu` twice with no `rowpress` between.
    // A pending open for the same menu only gets its anchor moved.
    // ...and a request for the menu that is *already open* is the same thing one
    // step later: restarting the defer re-created the layer under the click that
    // was already aimed at a row (the log showed two `openMenu` lines, then a
    // closed snapshot and no row press at all).
    const SAME = app && String(app.cls)
    if (SAME && ((menuOpenDefer.running && menuOpenDefer.app && String(menuOpenDefer.app.cls) === SAME)
                 || (root.menuOpen && root.menuApp && String(root.menuApp.cls) === SAME))) {
      root.noteClick("openMenu repeat " + app.cls)
      menuOpenDefer.screenY = screenY
      root.menuY = screenY
      return
    }
    root.noteClick("openMenu " + (app ? app.cls : "null"))
    // The overlay is a new layer. Creating it inside the click handler waits
    // on a frame callback before the handler returns, and the nest then cannot
    // deliver that frame. Open it on the next turn, after the click is done.
    menuOpenDefer.app = app
    menuOpenDefer.screenY = screenY
    menuOpenDefer.start()
  }

  Timer {
    id: menuOpenDefer
    interval: 0
    repeat: false
    property var app: null
    property real screenY: 0
    onTriggered: {
      root.menuApp = app
      if (typeof screenY === "number")
        root.menuY = screenY
      root.menuOpen = true
    }
  }

  function closeMenu() {
    menuOpen = false
    menuApp = null
  }

  function menuActions() {
    // menuApp is the snapshot taken at open time. Rows are built from the
    // current `apps` entry for that class (titles update on windowtitle).
    // Do not assign menuApp here: this function is the menuActionsModel
    // binding, and writing a property it reads is a binding loop that freezes
    // the dock the moment the menu is open (Pin, a title change, anything
    // that retriggers the binding).
    var r = Logic.buildMenuActions(menuApp, apps, menuApp ? root.appDisplayName(menuApp.cls) : "", menuApp ? root.isSingleInstance(menuApp.cls) : false)
    return r.actions
  }

  function runMenuAction(id) {
    // Fresh entry for the class, same swap the rows use. menuApp stays the
    // open-time snapshot so the binding above never has to write it.
    var app = Logic.buildMenuActions(menuApp, apps, "", false).app
    // What the dock decides to *do* is the one thing a scenario cannot infer
    // from the pixels: a click meant for Pin that lands on Force Quit kills the
    // app, and the test then reads "the fixture vanished" instead of "the wrong
    // row was hit". One line, next to the press and the activate.
    root.noteClick("action " + id + " " + (app ? app.cls : "null"))
    if (typeof id === "string" && id.indexOf("win:") === 0) {
      focusAddr(id.slice(4))
    } else if (typeof id === "string" && id.indexOf("ws:") === 0) {
      var wid = id.slice(3)
      var entry = app && app.ws ? app.ws[wid] : null
      var addr = entry && typeof entry === "object" ? entry.addr : entry
      focusAddr(addr)
    } else if (id === "new")
      launchApp(app)
    else if (id === "pin" || id === "unpin") {
      // Pin rebuilds `apps` and resizes the card. Doing that (or destroying
      // the overlay) inside this click waits on a frame that cannot arrive
      // until the handler returns, and the dock never commits again.
      menuCloseDefer.pinCls = app ? app.cls : ""
    } else if (id === "close")
      closeApp(app)
    else if (id === "forcequit") {
      root.noteClick("forcequit " + (app ? app.cls : "null") + " addr=" + (app && app.bestAddr ? app.bestAddr : "none"))
      killApp(app)
    }
    // The menu layer goes away on the next turn. Destroying it in this click
    // waits on a frame callback before the close or focus dispatch is written,
    // and the nest then never delivers that frame.
    menuCloseDefer.start()
  }

  Timer {
    id: menuCloseDefer
    interval: 0
    repeat: false
    property string pinCls: ""
    onTriggered: {
      var cls = pinCls
      pinCls = ""
      root.closeMenu()
      if (cls)
        root.togglePin(cls)
    }
  }

  Process {
    id: clientsProc
    command: ["hyprctl", "-j", "clients"]
    stdout: StdioCollector {
      onStreamFinished: root.absorbClientSnapshot(text)
    }
  }

  // The event socket is the client list. hyprctl on every event piled up
  // behind the tests' own queries when several nests ran, and the query that
  // finally returned was the list from before the event, which the dock then
  // kept. Events update the list immediately. hyprctl runs once at startup
  // and again every few seconds for fields the events do not carry (mapped,
  // hidden). A window an event touched while that query was in flight keeps
  // the event's version, so a late snapshot cannot put it back.
  // Addresses an event changed while a hyprctl snapshot was in flight.
  // The snapshot must not put those windows back to the older values, and
  // it must not drop a window the snapshot was taken too early to contain.
  property var touchedDuringQuery: ({})

  function normAddr(addr) {
    return Logic.addressKey(addr)
  }

  function splitEvent(data, n) {
    var rest = String(data || "")
    var out = []
    var i
    for (i = 0; i < n - 1; i++) {
      var c = rest.indexOf(",")
      if (c < 0) {
        out.push(rest)
        rest = ""
        break
      }
      out.push(rest.slice(0, c))
      rest = rest.slice(c + 1)
    }
    out.push(rest)
    while (out.length < n)
      out.push("")
    return out
  }

  function workspaceIdOf(name) {
    var values = (Hyprland.workspaces && Hyprland.workspaces.values) || []
    for (var i = 0; i < values.length; i++) {
      if (String(values[i].name) === String(name))
        return values[i].id
    }
    var n = parseInt(name, 10)
    return isNaN(n) ? -1 : n
  }

  function clientIndex(list, id) {
    for (var i = 0; i < list.length; i++) {
      if (normAddr(list[i].address) === id)
        return i
    }
    return -1
  }

  function scheduleClientPublish() {
    if (!clientPublish.running)
      clientPublish.start()
  }

  function applyClientEvent(name, data) {
    var list = root.clientBuf.slice()
    var changed = false
    if (name === "openwindow") {
      var o = splitEvent(data, 4)
      var id = normAddr(o[0])
      if (id === "")
        return false
      // A window that just opened is the focused one. activewindowv2 usually
      // follows and says so again; if it arrived first the window was not in
      // the list yet, so the open has to record the focus itself.
      for (var n = 0; n < list.length; n++) {
        var prev = list[n].focusHistoryID
        list[n].focusHistoryID = (typeof prev === "number" ? prev : 1) + 1
      }
      var entry = {
        address: id,
        class: o[2],
        title: o[3],
        mapped: true,
        hidden: false,
        focusHistoryID: 0,
        workspace: { id: workspaceIdOf(o[1]) }
      }
      var at = clientIndex(list, id)
      if (at >= 0)
        list[at] = entry
      else
        list.push(entry)
      var touched = root.touchedDuringQuery
      touched[id] = true
      root.touchedDuringQuery = touched
      changed = true
    } else if (name === "closewindow") {
      var cid = normAddr(data)
      var next = []
      for (var i = 0; i < list.length; i++) {
        if (normAddr(list[i].address) === cid)
          changed = true
        else
          next.push(list[i])
      }
      list = next
      var ctouched = root.touchedDuringQuery
      ctouched[cid] = true
      root.touchedDuringQuery = ctouched
    } else if (name === "movewindowv2" || name === "movewindow") {
      var m = splitEvent(data, name === "movewindowv2" ? 3 : 2)
      var mid = normAddr(m[0])
      var mi = clientIndex(list, mid)
      if (mi >= 0) {
        var wid = name === "movewindowv2" ? parseInt(m[1], 10) : NaN
        list[mi].workspace = { id: isNaN(wid) ? workspaceIdOf(m[m.length - 1]) : wid }
        var mtouched = root.touchedDuringQuery
        mtouched[mid] = true
        root.touchedDuringQuery = mtouched
        changed = true
      }
    } else if (name === "windowtitlev2") {
      var t = splitEvent(data, 2)
      var tid = normAddr(t[0])
      var ti = clientIndex(list, tid)
      if (ti >= 0) {
        list[ti].title = t[1]
        var ttouched = root.touchedDuringQuery
        ttouched[tid] = true
        root.touchedDuringQuery = ttouched
        changed = true
      }
    } else if (name === "activewindowv2") {
      var aid = normAddr(data)
      if (aid === "")
        return false
      for (var f = 0; f < list.length; f++) {
        var h = list[f].focusHistoryID
        list[f].focusHistoryID = (typeof h === "number" ? h : 1) + 1
      }
      var ai = clientIndex(list, aid)
      if (ai >= 0)
        list[ai].focusHistoryID = 0
      var atouched = root.touchedDuringQuery
      atouched[aid] = true
      root.touchedDuringQuery = atouched
      changed = true
    } else {
      return false
    }
    if (changed) {
      root.clientBuf = list
      root.scheduleClientPublish()
    }
    return changed
  }

  // The merge itself is logic.js mergeClientSnapshot (unit tested): events say
  // what changed, the snapshot says what exists. Both halves are needed -- a
  // window it no longer lists is gone, even if the close event never arrived.
  function absorbClientSnapshot(raw) {
    var snap = []
    try {
      var d = JSON.parse(raw)
      if (Array.isArray(d))
        snap = d
    } catch (e) {
      // A query killed part-way leaves half a document. Keep what the dock has
      // rather than treating a truncated list as "every window closed".
      return
    }
    root.clientBuf = Logic.mergeClientSnapshot(root.clientBuf, snap, root.touchedDuringQuery)
    root.touchedDuringQuery = ({})
    root.scheduleClientPublish()
  }

  function noteClientEvent(event) {
    if (!event || !event.name)
      return
    root.applyClientEvent(String(event.name), String(event.data || ""))
  }

  // interval 0 fires once the events already read have been handled, so the
  // resize is one commit after the burst instead of one commit per event.
  Timer {
    id: clientPublish
    interval: 0
    repeat: false
    onTriggered: {
      root.clients = root.clientBuf
      root.rebuildApps()
    }
  }

  function refreshClients() {
    if (clientsProc.running)
      return
    root.touchedDuringQuery = ({})
    clientsProc.running = true
  }

  FileView {
    id: orderFile
    path: root.orderPath
    printErrors: false
  }

  FileView {
    id: focusFile
    path: root.focusPath
    printErrors: false
  }

  // Published on every change, one class per line. Empty means "no client is
  // focused as far as the dock knows" -- which is a state a scenario has to be
  // able to see, because that is exactly when a click stops being a no-op.
  onActiveClassChanged: focusFile.setText(root.activeClass + "\n")

  FileView {
    id: clickFile
    path: root.clickLogPath
    printErrors: false
  }

  // The remembered launch order. The report above says what the card shows now,
  // this is what it should show next time: a shell restart (a theme switch, a
  // logout) reads it back instead of re-sorting the column alphabetically.
  FileView {
    id: classOrderFile
    path: root.classOrderPath
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      root.classOrderLoaded = true
      var next = []
      try {
        var d = JSON.parse(text())
        if (Array.isArray(d))
          next = d
      } catch (e) {}
      if (root.samePins(root.classOrder, next))
        return
      root.classOrder = next
      root.rebuildApps()
    }
    // No file yet, or a read that raced our own write: remember the column as
    // it stands. Without this the flag would stay false and the state file
    // would never be written on a machine that has none.
    onLoadFailed: {
      root.classOrderLoaded = true
      root.rebuildApps()
    }
  }

  // Tabbar +. Ignore the leftover on first load so a previous session's file
  // does not spawn a window when the dock starts; seq then dedupes the IPC.
  //
  // A missing file primes too. Without that the first + of a session -- the one
  // whose write is the first thing this FileView ever loads -- was taken for
  // that leftover and dropped, and the click's own IPC event was then deduped
  // by the seq it had just adopted: the click did nothing at all. That is the
  // tabbar_plus_opens_window_test flake.
  FileView {
    path: root.launchPath
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      if (!root.launchFileReady) {
        var m = Logic.parseLaunchCmd(text())
        if (m)
          root.lastLaunchSeq = m.seq
        root.launchFileReady = true
        return
      }
      root.applyLaunchCmd(text())
    }
    onLoadFailed: root.launchFileReady = true
  }

  FileView {
    id: pinnedFile
    path: root.pinnedPath
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      var next = []
      var parsed = false
      try {
        var d = JSON.parse(text())
        if (Array.isArray(d)) {
          next = d
          parsed = true
        }
      } catch (e) {}
      // Same list: do not assign. A new array resizes the card, and that
      // commit is what we are trying not to repeat on the re-read below.
      if (root.samePins(root.pinned, next))
        return
      // Atomic writes replace the file. A read that races the rename is
      // empty or invalid, and treating that as "unpinned everything" emptied
      // the card the moment someone pinned. A real `[]` still parses and
      // clears. Keep the in-memory list until the next reload catches up.
      if (!parsed && root.pinned.length > 0)
        return
      root.pinned = next
      root.rebuildApps()
    }
    // No onLoadFailed wipe: an atomic write can miss the file for a moment,
    // and treating that as "unpinned everything" emptied the card on Pin.
  }

  // inotify does not see a pin file that is created after the dock has
  // already started, so the card stays on the running icons only. Reading
  // again once a second is the watch's own reload; an unchanged list returns
  // before the card is touched.
  Timer {
    interval: 1000
    running: true
    repeat: true
    onTriggered: pinnedFile.reload()
  }

  // Slow reconcile for what the events do not carry: mapped, hidden, and which
  // windows exist at all (a close event the dock never saw does not keep a
  // window alive -- the query is the authority). Events cover open, close, move,
  // title and focus, so this does not have to run on every event.
  Timer {
    interval: 3000
    running: true
    repeat: true
    onTriggered: root.refreshClients()
  }

  // One hung query used to switch the periodic refresh off for good: the
  // refresh returns while the process still counts as running, and nothing else
  // ever asks again. A `hyprctl -j clients` that takes this long is dead, not
  // slow; kill it and let the next tick ask again.
  Timer {
    interval: 5000
    running: clientsProc.running
    onTriggered: {
      clientsProc.running = false
      root.touchedDuringQuery = ({})
    }
  }

  Connections {
    target: Hyprland

    function onRawEvent(event) {
      root.noteClientEvent(event)
    }
  }

  // Clear "launching" flags that never appeared (e.g. the launch failed) so the
  // app can be launched again.
  Timer {
    id: launchClearTimer
    interval: 5000
    repeat: false
    onTriggered: root.launching = ({})
  }

  Component.onCompleted: root.refreshClients()

  function applyXModeLine(raw) {
    var on = Logic.readEnabledLine(raw)
    if (on !== null)
      root.xModeOn = on
  }

  // The panel's settings file, for the two options the dock reads itself: the
  // dock's own switch and No gaps, in one parse of one file. Same torn-read rule
  // as everything else here: a read that is not an answer keeps what the dock is
  // showing.
  function applySettingsLine(raw) {
    var d = Logic.readJsonAnswer(raw)
    if (d === null)
      return
    var o = (d && d.options) || {}
    root.noGaps = o.noGaps === true
    var next = !(o.dock === false)
    if (next === root.dockOn)
      return
    root.dockOn = next
    if (!next && root.menuOpen)
      root.closeMenu()
  }

  FileView {
    id: settingsFile
    path: (Quickshell.env("HOME") || "") + "/.config/hypr/x-mode.json"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.applySettingsLine(text())
    // No file is the default: the dock shows, the gaps are the desktop's own.
    onLoadFailed: root.noGaps = false
  }

  FileView {
    path: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-x-mode.workspace"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      // The pack publishes "<id> <mode>", and the mode is what this needs: read the
      // last field, so an id that came out as something odd (a Lua table printed as
      // "table: 0x55a2...") cannot hide the dock for the whole session.
      var parts = String(text()).trim().split(/\s+/)
      root.workspaceMode = parts.length > 0 ? parts[parts.length - 1] : ""
    }
    // No file: an install that has not loaded the config yet, or a pack without the
    // publication. Show the dock rather than take it away.
    onLoadFailed: root.workspaceMode = ""
  }

  FileView {
    path: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-x-mode.state"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.applyXModeLine(text())
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (!event)
        return
      if (event.name === "xmode")
        root.applyXModeLine(event.data)
      else if (event.name === "xmodelaunch")
        root.applyLaunchCmd(event.data)
      // Style.gapsOut (the dock's screen margin) is only re-read on shell
      // startup and on a theme switch, so editing general:gaps_out left the
      // dock at the old distance until the shell restarted. Hyprland emits
      // configreloaded once per reload. scheduleRefresh reads the option
      // 200ms later, which is before x-mode has finished applying "No gaps"
      // when the reload is busy, and that early read is the one the margin
      // would keep. A few more reads cover a reload that is still applying.
      else if (event.name === "configreloaded") {
        Style.scheduleRefresh()
        gapRecheck.kick()
      }
    }
  }

  // The 200ms Style read can land before "No gaps" has been applied, and one
  // follow-up is not enough when the reload is busy. Keep reading for about
  // six seconds; the offset test waits longer than that for the margin to move.
  Timer {
    id: gapRecheck
    interval: 400
    repeat: true
    property int left: 0
    function kick() {
      // A busy reload still has the old gaps a couple of seconds in.
      left = 15
      restart()
    }
    onTriggered: {
      Style.scheduleRefresh()
      left -= 1
      if (left <= 0)
        stop()
    }
  }

  Variants {
    model: Quickshell.screens

    delegate: Component {
      Item {
        required property var modelData

        // The dock overlays windows; it does not reserve screen space, so the
        // top bar keeps its full width. Snap zones are inset by the dock width
        // in the Hyprland config (x-mode.lua) instead.

        // The visible dock. The layer surface is sized exactly to the dock and
        // vertically centered, so pointer input lines up with the icons (no
        // mask needed).
        PanelWindow {
          id: panel
          screen: modelData
          visible: root.xModeOn && root.dockOn
            && (root.workspaceMode === "" || root.workspaceMode === "xmode")
          anchors {

            top: true
            right: true
          }
          implicitWidth: root.cardWidth
          implicitHeight: Math.max(col.implicitHeight, root.minIconsHeight) + root.pad * 2
          margins {
            top: Math.max(0, Math.round((modelData.height - implicitHeight) / 2))
            right: root.dockGap
          }
          color: "transparent"
          WlrLayershell.namespace: "x-mode-dock"
          WlrLayershell.layer: WlrLayer.Top
          WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
          exclusionMode: ExclusionMode.Ignore

          Rectangle {
            id: dockBg
            // The layer is exactly the card; its right margin is the screen gap.
            anchors.fill: parent
            radius: root.dockRadius
            color: Util.alpha(Color.background, 0.85)
            border.color: Util.alpha(Color.foreground, 0.15)
            border.width: 1

            // `panel` is only in scope here (a direct child), not in the nested
            // icon delegate Component, so publish its top edge for menuScreenY.
            Binding {
              target: root
              property: "dockPanelTop"
              value: panel.margins.top
            }

            Component {
              id: appIconDelegate

              Item {
                id: item
                required property var modelData
                required property int index
                property bool pinnedItem: !!item.modelData.pinned
                property bool isDragSource: item.pinnedItem && root.dragCls === String(item.modelData.cls)
                // Screen Y of this icon, for aligning the context menu.
                function menuScreenY() {
                  return root.dockPanelTop + item.mapToItem(null, 0, 0).y
                }
                width: root.iconSize
                height: root.iconSize
                // Neighbors slide aside while a pinned icon is dragged.
                // No Behavior: an in-flight NumberAnimation freezes its value at
                // the drop, so the reordered icon could settle on a stale offset.
                transform: Translate {
                  y: {
                    if (!item.pinnedItem || !root.dragActive || item.isDragSource)
                      return 0
                    var from = root.dragFromIndex
                    var to = root.dragHoverIndex
                    if (from < 0 || to < 0 || from === to)
                      return 0
                    var stride = root.iconSize + root.iconSpacing
                    if (from < to && item.index > from && item.index <= to)
                      return -stride
                    if (from > to && item.index >= to && item.index < from)
                      return stride
                    return 0
                  }
                }

                // Hide the source icon while the ghost is shown.
                AppIcon {
                  anchors.fill: parent
                  cls: String(item.modelData.cls)
                  source: icons.iconFor(item.modelData.cls)
                  iconVisible: !item.isDragSource
                }

                Rectangle {
                  visible: !item.isDragSource && item.modelData.running
                  width: 5
                  height: 5
                  radius: 2.5
                  color: Color.accent
                  anchors.right: parent.right
                  anchors.rightMargin: -4
                  anchors.verticalCenter: parent.verticalCenter
                }

                MouseArea {
                  id: iconMouse
                  anchors.fill: parent
                  acceptedButtons: Qt.LeftButton | Qt.RightButton
                  preventStealing: item.pinnedItem
                  property real pressLocalY: 0
                  property bool dragArmed: false

                  onPressed: function(mouse) {
                    root.noteClick("press " + (mouse.button === Qt.RightButton ? "right" : "left") + " " + item.modelData.cls)
                    if (mouse.button !== Qt.LeftButton || !item.pinnedItem)
                      return
                    pressLocalY = mouse.y
                    dragArmed = false
                  }
                  onPositionChanged: function(mouse) {
                    if (!(mouse.buttons & Qt.LeftButton) || !item.pinnedItem)
                      return
                    var dy = mouse.y - pressLocalY
                    if (!dragArmed && Math.abs(dy) < 4)
                      return
                    // Pointer Y in the pinned column (col-local).
                    var colY = item.y + mouse.y
                    if (!dragArmed) {
                      dragArmed = true
                      root.dragCls = String(item.modelData.cls)
                      root.dragFromIndex = item.index
                      root.dragHoverIndex = item.index
                      root.dragHotY = pressLocalY
                      root.dragGhostY = colY - root.dragHotY
                      root.closeMenu()
                    } else {
                      root.dragGhostY = colY - root.dragHotY
                      root.dragHoverIndex = root.pinSlotAt(colY, root.dragFromIndex)
                    }
                  }
                  onReleased: function(mouse) {
                    if (dragArmed && root.dragActive) {
                      var from = root.dragFromIndex
                      var to = root.dragHoverIndex
                      dragArmed = false
                      // Clear the drag state FIRST (hide ghost, reveal source,
                      // zero neighbour Translates), THEN reorder.
                      // movePinTo rebuilds `apps`, so the Repeater destroys and
                      // recreates delegates synchronously -- including the very
                      // delegate running this handler. Doing clearDrag after the
                      // reorder let the rebuild swallow it, leaving dragCls set:
                      // the ghost stayed at the release point and the recreated
                      // source icon stayed hidden (looked like the icon stuck
                      // where it was dropped instead of snapping to its slot).
                      root.clearDrag()
                      root.movePinTo(from, to)
                      return
                    }
                    dragArmed = false
                    root.noteClick("release " + (mouse.button === Qt.RightButton ? "right" : "left") + " " + item.modelData.cls)
                    if (mouse.button === Qt.RightButton)
                      root.openMenu(item.modelData, item.menuScreenY())
                    else if (mouse.button === Qt.LeftButton)
                      root.activate(item.modelData)
                  }
                  onCanceled: {
                    root.clearDrag()
                    dragArmed = false
                  }
                  onClicked: function(mouse) {
                    root.noteClick("clicked " + (mouse.button === Qt.RightButton ? "right" : "left") + " " + item.modelData.cls)
                    if (mouse.button === Qt.RightButton && !dragArmed)
                      root.openMenu(item.modelData, item.menuScreenY())
                  }
                }
              }
            }

            Column {
              id: col
              anchors.centerIn: parent
              spacing: root.iconSpacing

              // Keep a one-icon footprint when nothing is pinned/running yet.
              Item {
                visible: root.emptyDock
                width: root.iconSize
                height: root.minIconsHeight
              }

              Item {
                id: pinnedBox
                width: root.iconSize
                height: pinnedCol.implicitHeight
                visible: root.pinnedApps.length > 0 || root.dragActive

                Column {
                  id: pinnedCol
                  anchors.top: parent.top
                  spacing: root.iconSpacing

                  Repeater {
                    model: root.pinnedApps
                    delegate: appIconDelegate
                  }
                }

                // Floating ghost follows the cursor; source icon is hidden.
                Item {
                  id: dragGhost
                  visible: root.dragActive
                  width: root.iconSize
                  height: root.iconSize
                  x: 0
                  y: root.dragGhostY
                  z: 100
                  opacity: 0.95

                  AppIcon {
                    anchors.fill: parent
                    cls: String(root.dragCls || "")
                    source: root.dragActive ? icons.iconFor(root.dragCls) : ""
                  }
                }
              }

              Item {
                visible: root.pinnedApps.length > 0 && root.runningApps.length > 0
                width: root.iconSize
                height: 1

                Rectangle {
                  width: 18
                  height: 1
                  anchors.centerIn: parent
                  color: Util.alpha(Color.foreground, 0.25)
                }
              }

              Repeater {
                model: root.runningApps
                delegate: appIconDelegate
              }
            }
          }
        }

        // Right-click context menu. The overlay UI lives in DockMenu.qml;
        // state (open/app/rows) and the pick handling stay here.
        DockMenu {
          screen: modelData
          cls: root.menuApp ? String(root.menuApp.cls || "") : ""
          open: root.menuOpen
          actions: root.menuActionsModel
          menuY: root.menuY
          pad: root.pad
          cardWidth: root.cardWidth
          dockGap: root.dockGap
          dockRadius: root.dockRadius
          onPick: function(id) {
            root.noteClick("pick " + id + " " + (root.menuApp ? String(root.menuApp.cls || "") : "null"))
            root.runMenuAction(id)
          }
          onOverlayPressed: function(x, y) {
            root.noteClick("overlaypress " + Math.round(x) + "," + Math.round(y))
          }
          onRowPressed: function(row, id) {
            root.noteClick("rowpress " + row + " " + id + " " + (root.menuApp ? String(root.menuApp.cls || "") : "null"))
          }
          onClose: function() { root.closeMenu() }
        }
      }
    }
  }
}
