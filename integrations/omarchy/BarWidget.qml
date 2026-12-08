import QtQuick
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import qs.Commons as Commons

// Roost on the Omarchy bar: every Roost window's agent state and what its
// agent is working on, and a click to jump to one. Left click lists the
// windows; right click jumps to the one that wants you most. It also lists
// the projects whose panes run on without a window (Keep Running in Roost's
// Quit dialog, or a crash), with what their agent is doing, and a click
// opens one again. Their agents count in the bar's totals, so one that
// needs you while no window shows it still turns the bar urgent. The list also
// closes every window at once and reopens them
// (`roost close --all`, `roost reopen`), so the widget stays on the bar while
// there are windows to bring back.
//
// The data comes from `roost status --all --watch`, which prints one line of
// JSON now and again whenever any window changes. One long-running process,
// rather than one per poll. Lives in the Roost repo (integrations/omarchy);
// scripts/install-omarchy-widget.sh copies it into the shell's plugins.
BarWidget {
  id: root
  moduleName: "dev.scottzirkel.roost"

  // [{ pid, project, name, branch, state, task }], sorted by name, from
  // `roost`. `task` is the agent's own name for its work, or "" (or missing,
  // from an older build) when it hasn't named one.
  property var windows: []
  // How many windows `roost close --all` saved for `roost reopen`.
  property int closed: 0
  // [{ project, name, state, task }]: projects whose panes run on without
  // a window, and what their agent is doing. `state` is missing from an
  // older build, and "unknown" when the server didn't say.
  property var kept: []
  property bool popupOpen: false
  // Close all takes two clicks: the first turns this on and asks again.
  property bool confirmClose: false

  onPopupOpenChanged: if (!popupOpen) confirmClose = false

  readonly property string command: String(setting("command", "roost"))
  readonly property int waiting: count("needs-input")
  readonly property int working: count("working")
  readonly property int finished: count("done")

  readonly property string label: "󱗆"
    + (waiting > 0 ? "  󰂚 " + waiting : "")
    + (working > 0 ? "  ● " + working : "")
    + (finished > 0 ? "  ✓ " + finished : "")
    + (closed + kept.length > 0 ? "  ↺ " + (closed + kept.length) : "")

  readonly property string tooltip: {
    var lines = []
    for (var i = 0; i < windows.length; i++) {
      var w = windows[i]
      var said = [stateWords(w.state), w.task || ""].filter(function(s) { return s !== "" }).join(": ")
      lines.push(title(w) + (w.branch ? " · " + w.branch : "") + (said ? " — " + said : ""))
    }
    for (var k = 0; k < kept.length; k++) {
      var kSaid = [stateWords(kept[k].state), kept[k].task || ""].filter(function(s) { return s !== "" }).join(": ")
      lines.push(kept[k].name + " — " + (kSaid ? kSaid + ", " : "") + "running without a window")
    }
    if (closed > 0) lines.push(closed + " closed " + (closed === 1 ? "window" : "windows") + " to reopen")
    return lines.join("\n")
  }

  function count(state) {
    var n = 0
    for (var i = 0; i < windows.length; i++) if (windows[i].state === state) n++
    for (var k = 0; k < kept.length; k++) if (kept[k].state === state) n++
    return n
  }

  function update(line) {
    try {
      var parsed = JSON.parse(line)
      windows = Array.isArray(parsed.windows) ? parsed.windows : []
      closed = Number(parsed.closed) > 0 ? Number(parsed.closed) : 0
      kept = Array.isArray(parsed.kept) ? parsed.kept : []
    } catch (e) {
      // A line we can't read changes nothing; the next one will say.
    }
  }

  function glyph(state) {
    if (state === "needs-input") return "󰂚"
    if (state === "working") return "●"
    if (state === "done") return "✓"
    return ""
  }

  function stateWords(state) {
    if (state === "needs-input") return "needs you"
    if (state === "working") return "working"
    if (state === "done") return "done"
    if (state === "idle") return "idle"
    return ""
  }

  // A window on an older Roost build doesn't answer, so all we have is its pid.
  function title(w) { return w.name ? w.name : "Roost window " + w.pid }

  function detail(w) {
    if (!w.name) return "Reload it to show its project"
    var words = stateWords(w.state)
    if (w.branch && words) return w.branch + " · " + words
    return w.branch || words
  }

  // What a kept project's row says under its name.
  function keptDetail(k) {
    var said = [stateWords(k.state), k.task || ""].filter(function(s) { return s !== "" }).join(": ")
    if (!said) return "Running without a window · click to open"
    return said.charAt(0).toUpperCase() + said.slice(1) + " · no window, click to open"
  }

  // The window that wants you most: one that needs you, then one that's done.
  // A project running without a window counts too, and opening it is how to
  // get to it.
  function mostUrgent() {
    var order = ["needs-input", "done"]
    for (var s = 0; s < order.length; s++) {
      for (var i = 0; i < windows.length; i++) if (windows[i].state === order[s]) return windows[i]
      for (var k = 0; k < kept.length; k++) if (kept[k].state === order[s]) return kept[k]
    }
    return null
  }

  function goTo(w) {
    if (w && !w.pid && w.project) openKept(w)
    else focusWindow(w)
  }

  function focusWindow(w) {
    popupOpen = false
    if (!w) return
    var pid = Number(w.pid)
    if (!(pid > 0)) return
    Util.execArgv(["hyprctl", "dispatch", 'hl.dsp.focus({ window = "pid:' + pid + '" })'])
  }

  function close() { popupOpen = false }

  // Close every window, after a second click. Each saves its layout and
  // conversations, so `roost reopen` brings them all back.
  function closeAll() {
    if (!confirmClose) {
      confirmClose = true
      return
    }
    popupOpen = false
    Util.execArgv([root.command, "close", "--all", "--yes"])
  }

  function reopenAll() {
    popupOpen = false
    Util.execArgv([root.command, "reopen"])
  }

  // A window for a project whose panes run on without one: it picks them up
  // where they are. Through `roost reopen`, never a bare `roost`, whose
  // launcher hangs up the process that started it.
  function openKept(k) {
    popupOpen = false
    if (!k || !k.project) return
    Util.execArgv([root.command, "reopen", k.project])
  }

  readonly property int toReopen: closed + kept.length

  visible: windows.length > 0 || toReopen > 0
  implicitWidth: visible ? button.implicitWidth : 0
  implicitHeight: barSize

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    // A vertical bar has room for one glyph.
    text: root.vertical ? (root.waiting > 0 ? "󰂚" : "󱗆") : root.label
    active: root.waiting > 0
    tooltipText: root.popupOpen ? "" : root.tooltip
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) root.goTo(root.mostUrgent())
      else root.popupOpen = !root.popupOpen
    }
  }

  Process {
    id: watcher
    // pdeathsig: the watcher goes when the shell does.
    command: ["setpriv", "--pdeathsig", "TERM", root.command, "status", "--all", "--watch"]
    running: true
    stdout: SplitParser {
      onRead: function(line) { root.update(line) }
    }
    onExited: {
      root.windows = []
      root.closed = 0
      root.kept = []
      restartTimer.restart()
    }
  }

  // `roost` missing, or killed: try again rather than stay blank until the
  // next shell reload.
  Timer {
    id: restartTimer
    interval: 5000
    repeat: false
    onTriggered: if (!watcher.running) watcher.running = true
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(300))
    contentHeight: popup.fittedContentHeight(list.implicitHeight)

    Column {
      id: list
      anchors.fill: parent
      spacing: Style.space(4)

      PanelSectionHeader {
        text: "Roost windows"
        foreground: root.bar ? root.bar.foreground : Commons.Color.foreground
        fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
      }

      Repeater {
        model: root.windows

        BorderSurface {
          id: row
          required property var modelData

          readonly property bool hovered: rowMouse.containsMouse
          readonly property color fg: root.bar ? root.bar.foreground : Commons.Color.foreground

          width: list.width
          height: rowInner.implicitHeight + Style.space(10)
          radius: Style.spacing.labelGap
          color: hovered ? Style.selectedFillFor(fg, Commons.Color.accent) : "transparent"
          borderSpec: hovered ? Border.controlSpec("normal", fg, Commons.Color.accent) : Border.none()

          Row {
            id: rowInner
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: row.borderLeft + Style.space(8)
            anchors.rightMargin: row.borderRight + Style.space(8)
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: root.glyph(row.modelData.state)
              color: row.modelData.state === "needs-input" && root.bar ? root.bar.urgent : row.fg
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.body
              width: Style.space(18)
              horizontalAlignment: Text.AlignHCenter
              anchors.verticalCenter: parent.verticalCenter
            }

            Column {
              width: parent.width - Style.space(26)
              spacing: Style.space(1)
              anchors.verticalCenter: parent.verticalCenter

              Text {
                textFormat: Text.PlainText
                text: root.title(row.modelData)
                color: row.fg
                font.family: root.bar ? root.bar.fontFamily : Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: true
                elide: Text.ElideRight
                width: parent.width
              }

              Text {
                textFormat: Text.PlainText
                text: row.modelData.task || ""
                color: row.fg
                font.family: root.bar ? root.bar.fontFamily : Style.font.family
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
                width: parent.width
                visible: text !== ""
              }

              Text {
                textFormat: Text.PlainText
                text: root.detail(row.modelData)
                color: Qt.darker(row.fg, 1.5)
                font.family: root.bar ? root.bar.fontFamily : Style.font.family
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
                width: parent.width
                visible: text !== ""
              }
            }
          }

          MouseArea {
            id: rowMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.focusWindow(row.modelData)
          }
        }
      }

      // Projects whose panes run on without a window. A click opens one.
      Repeater {
        model: root.kept

        BorderSurface {
          id: keptRow
          required property var modelData

          readonly property bool hovered: keptMouse.containsMouse
          readonly property color fg: root.bar ? root.bar.foreground : Commons.Color.foreground

          width: list.width
          height: keptInner.implicitHeight + Style.space(10)
          radius: Style.spacing.labelGap
          color: hovered ? Style.selectedFillFor(fg, Commons.Color.accent) : "transparent"
          borderSpec: hovered ? Border.controlSpec("normal", fg, Commons.Color.accent) : Border.none()

          Row {
            id: keptInner
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: keptRow.borderLeft + Style.space(8)
            anchors.rightMargin: keptRow.borderRight + Style.space(8)
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: root.glyph(keptRow.modelData.state) || "↺"
              color: keptRow.modelData.state === "needs-input" && root.bar ? root.bar.urgent : keptRow.fg
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.body
              width: Style.space(18)
              horizontalAlignment: Text.AlignHCenter
              anchors.verticalCenter: parent.verticalCenter
            }

            Column {
              width: parent.width - Style.space(26)
              spacing: Style.space(1)
              anchors.verticalCenter: parent.verticalCenter

              Text {
                textFormat: Text.PlainText
                text: keptRow.modelData.name || keptRow.modelData.project
                color: keptRow.fg
                font.family: root.bar ? root.bar.fontFamily : Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: true
                elide: Text.ElideRight
                width: parent.width
              }

              Text {
                textFormat: Text.PlainText
                text: root.keptDetail(keptRow.modelData)
                color: Qt.darker(keptRow.fg, 1.5)
                font.family: root.bar ? root.bar.fontFamily : Style.font.family
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
                width: parent.width
              }
            }
          }

          MouseArea {
            id: keptMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.openKept(keptRow.modelData)
          }
        }
      }

      // Close every window, or bring back the ones closed that way.
      Repeater {
        model: [
          { key: "close", shown: root.windows.length > 0 },
          { key: "reopen", shown: root.toReopen > 0 }
        ]

        BorderSurface {
          id: act
          required property var modelData

          readonly property bool hovered: actMouse.containsMouse
          readonly property color fg: root.bar ? root.bar.foreground : Commons.Color.foreground
          readonly property string text: modelData.key === "close"
            ? (root.confirmClose
              ? "Click again to close " + root.windows.length + (root.windows.length === 1 ? " window" : " windows")
              : "Close all windows")
            : "Reopen " + root.toReopen + " closed " + (root.toReopen === 1 ? "window" : "windows")

          visible: modelData.shown
          width: list.width
          height: actText.implicitHeight + Style.space(10)
          radius: Style.spacing.labelGap
          color: hovered ? Style.selectedFillFor(fg, Commons.Color.accent) : "transparent"
          borderSpec: hovered ? Border.controlSpec("normal", fg, Commons.Color.accent) : Border.none()

          Text {
            id: actText
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: act.borderLeft + Style.space(34)
            anchors.rightMargin: act.borderRight + Style.space(8)
            textFormat: Text.PlainText
            text: act.text
            color: act.modelData.key === "close" && root.confirmClose && root.bar ? root.bar.urgent : act.fg
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.bodySmall
            elide: Text.ElideRight
          }

          MouseArea {
            id: actMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: act.modelData.key === "close" ? root.closeAll() : root.reopenAll()
          }
        }
      }
    }
  }
}
