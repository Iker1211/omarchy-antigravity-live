import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "io.github.iker1211.antigravity-live"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // Live voice, CLI, local desktop gate, external MCP registration, Hyprland, and App state
  property bool popupOpen: false
  property string voicePhase: "idle" // idle | connecting | live | ended | error
  property string voiceElapsed: "00:00"
  property string voiceActivity: ""
  property string cliAction: ""
  property bool voiceMuted: false
  property bool voiceAttached: false
  property string voiceError: ""
  property string voiceNotice: ""
  property string autonomyMode: String(root.setting("autonomyMode", "auto"))
  property bool localGate: false
  property bool mcpReady: false
  property string mcpState: "unchecked" // enabled | disabled | absent | unknown | unavailable | unchecked
  property string mcpError: ""
  property string cuError: ""
  property string cuNotice: ""
  property string optimalModel: "Orchestrator (Neon)"
  property string cuStack: "Hyprland MCP · grim · wtype · /browser"
  property string remoteState: "unchecked" // running | stopped | unknown | unavailable | unchecked
  property string remoteError: ""
  property bool hasAgy: true
  property bool hasGui: true
  property int guiWindows: 0
  property bool guiFocused: false
  property int activeWs: 0
  property string activeWin: ""
  property string lastLayer: ""
  property string lastAction: ""

  readonly property string scriptPath: Qt.resolvedUrl("scripts/antigravity-live.sh").toString().replace(/^file:\/\//, "")
  readonly property string workspaceDir: String(root.setting("workspaceDir", ""))
  readonly property int pollMs: Math.max(500, Math.min(5000, Number(root.setting("pollIntervalMs", 1500)) || 1500))
  readonly property bool isLive: voicePhase === "live"
  readonly property bool isConnecting: voicePhase === "connecting"
  readonly property bool isActiveCall: isLive || isConnecting
  readonly property bool sessionLocked: bar ? !!bar.sessionLocked : false
  readonly property bool hasRegistrationWarning: mcpState === "unknown" || (!localGate && mcpState === "enabled")
  readonly property color barFg: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color barUrgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property string uiFont: bar && bar.fontFamily ? bar.fontFamily : Style.font.family

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  function plainText(value) {
    return String(value || "").replace(/[<>]/g, "").slice(0, 220)
  }

  function parseLastJson(raw) {
    const lines = String(raw || "").split("\n")
    for (let i = lines.length - 1; i >= 0; i--) {
      const line = lines[i].trim()
      if (!line) continue
      try {
        return JSON.parse(line)
      } catch (e) {
        return null
      }
    }
    return null
  }

  function close() { popupOpen = false }

  function openPopup() {
    if (sessionLocked) return
    popupOpen = true
    pollStatus(true)
  }

  function togglePopup() {
    if (popupOpen) close()
    else openPopup()
  }

  function runDetached(args) {
    const argv = ["bash", scriptPath]
    for (let i = 0; i < args.length; i++) argv.push(String(args[i]))
    Quickshell.execDetached(argv)
  }

  function startVoice(resumeExisting) {
    if (sessionLocked) {
      voiceError = strings.t("voice.blockedLocked")
      voicePhase = "error"
      return
    }
    voiceError = ""
    voiceNotice = ""
    voiceElapsed = "00:00"
    voiceActivity = strings.t("status.connecting")
    cliAction = strings.t("status.connecting")
    voiceMuted = false
    voicePhase = "connecting"
    startProcess.command = ["bash", scriptPath, resumeExisting ? "resume" : "start", autonomyMode, workspaceDir]
    startProcess.running = true
    startWatchdog.restart()
  }

  function toggleVoice() {
    if (isActiveCall) hangupVoice("user")
    else startVoice(voicePhase === "ended")
  }

  function muteVoice() {
    if (!isLive) return
    runDetached(["mute"])
    voiceMuted = !voiceMuted
    pollStatus(false)
  }

  function hangupVoice(reason) {
    startWatchdog.stop()
    if (startProcess.running) startProcess.running = false
    const why = String(reason || "user")
    if (hangupProcess.running) hangupProcess.running = false
    hangupProcess.command = ["bash", scriptPath, "hangup", why]
    hangupProcess.running = true
    hangupWatchdog.restart()
  }

  function dismissVoice() {
    runDetached(["dismiss"])
    voicePhase = "idle"
    voiceError = ""
    voiceNotice = ""
    voiceActivity = ""
    cliAction = ""
    voiceMuted = false
    voiceElapsed = "00:00"
  }

  function selectMode(mode) {
    const next = (mode === "full" || mode === "plan") ? mode : "auto"
    if (cuProcess.running) return
    cuError = ""
    cuNotice = ""
    if (next !== "full" && (localGate || mcpReady || mcpState === "unknown" || mcpState === "enabled")) {
      cuProcess.command = ["bash", scriptPath, "set-mode", next]
      cuProcess.running = true
      cuWatchdog.restart()
      return
    }
    autonomyMode = next
    lastLayer = "VOICE+CLI"
    lastAction = strings.t("event.modeChanged").arg(modeBadgeLabel())
    runDetached(["set-mode", next])
  }

  function toggleComputerUse() {
    if (cuProcess.running) return
    cuError = ""
    cuNotice = ""
    cuProcess.command = ["bash", scriptPath, "set-computer-use", "toggle"]
    cuProcess.running = true
    cuWatchdog.restart()
  }

  function openTui() {
    if (sessionLocked) return
    runDetached(["open-tui", workspaceDir])
    close()
  }

  function launchNewCli() {
    if (sessionLocked) return
    runDetached(["new-cli", autonomyMode, workspaceDir])
    close()
  }

  function focusGui() {
    if (sessionLocked) return
    runDetached(["focus-gui", workspaceDir])
    close()
  }

  function toggleRemote() {
    if (remoteProcess.running) return
    remoteError = ""
    remoteProcess.command = ["bash", scriptPath, "remote-toggle"]
    remoteProcess.running = true
    remoteWatchdog.restart()
  }

  function pollStatus(includeFull) {
    if (statusProcess.running) return
    statusProcess.command = includeFull
      ? ["bash", scriptPath, "status", "--full"]
      : ["bash", scriptPath, "status"]
    statusProcess.running = true
    statusWatchdog.restart()
  }

  function barLabelText() {
    if (isLive) {
      const glyph = voiceMuted ? "\u{F036D}" : "\u{F036C}"
      if (root.vertical) return glyph
      return voiceElapsed !== "" ? (glyph + " " + voiceElapsed) : glyph
    }
    return "\u{F036C}"
  }

  function barTooltipText() {
    if (isLive) {
      const stateText = voiceMuted
        ? strings.t("tooltip.muted")
        : (cliAction !== "" ? plainText(cliAction) : (voiceActivity !== "" ? plainText(voiceActivity) : strings.t("tooltip.listening")))
      return strings.t("tooltip.live").arg(plainText(voiceElapsed)).arg(stateText)
    }
    if (isConnecting) return strings.t("tooltip.connecting")
    return strings.t("tooltip.idle")
  }

  function modeBadgeLabel() {
    if (localGate) return strings.t("cu.badgeShort")
    if (autonomyMode === "full") return strings.t("mode.full.short")
    if (autonomyMode === "plan") return strings.t("mode.plan.short")
    return strings.t("mode.auto.short")
  }

  function cliStatusSummary() {
    if (isLive) {
      if (voiceMuted) return strings.t("layer.cli.muted")
      if (cliAction !== "" && cliAction !== voiceActivity) return cliAction
      return voiceActivity !== "" ? voiceActivity : strings.t("tooltip.listening")
    }
    if (isConnecting) return strings.t("status.connecting")
    if (voicePhase === "ended") return strings.t("layer.cli.paused")
    return strings.t("layer.cli.idle")
  }

  function appStatusSummary() {
    if (guiFocused) return strings.t("layer.app.focused").arg(Commons.I18n.formatNumber(Math.max(1, guiWindows)))
    if (guiWindows > 0) return strings.t("layer.app.open").arg(Commons.I18n.formatNumber(guiWindows))
    return strings.t("layer.app.closed")
  }

  function cliRowTooltip() {
    const wsPart = activeWs > 0 ? strings.t("tooltip.wsPart").arg(Commons.I18n.formatNumber(activeWs)) : ""
    return strings.t("tooltip.cliRow").arg(modeBadgeLabel()).arg(wsPart)
  }

  function appRowTooltip() {
    const deskPart = activeWs > 0
      ? strings.t("tooltip.hyprWs").arg(Commons.I18n.formatNumber(activeWs))
      : strings.t("tooltip.hyprReady")
    return strings.t("tooltip.appRow").arg(deskPart)
  }

  function cuStateLine() {
    const gateLabel = localGate ? strings.t("cu.gateOn") : strings.t("cu.gateOff")
    if (mcpState === "unknown") return strings.t("cu.regLine").arg(gateLabel).arg(strings.t("cu.regUnknown"))
    if (mcpState === "unavailable") return strings.t("cu.regLine").arg(gateLabel).arg(strings.t("cu.regUnavailable"))
    if (mcpState === "enabled") return strings.t("cu.regLine").arg(gateLabel).arg(strings.t("cu.regEnabled"))
    if (mcpState === "disabled" || mcpState === "absent") return strings.t("cu.regLine").arg(gateLabel).arg(strings.t("cu.regRevoked"))
    return localGate ? strings.t("cu.modelLine").arg(optimalModel) : strings.t("cu.hintOff")
  }

  // Enforce microphone capture policy on desktop lock: stop live mic capture
  // immediately and close the popup so audio never captures on a locked screen.
  onSessionLockedChanged: {
    if (sessionLocked) {
      close()
      if (isActiveCall) {
        hangupVoice("screen-lock")
      }
    }
  }

  Component.onCompleted: pollStatus(true)

  // Enforce microphone capture policy on widget disable / removal / unload:
  // when the last mounted instance of this widget is destroyed, stop live
  // voice capture so no hidden background mic session survives without UI.
  Component.onDestruction: {
    let otherInstances = 0
    if (bar && typeof bar.moduleWidgets === "function") {
      const peers = bar.moduleWidgets(moduleName) || []
      for (let i = 0; i < peers.length; i++) {
        if (peers[i] && peers[i] !== root) otherInstances++
      }
    }
    if (otherInstances === 0 && isActiveCall) {
      Quickshell.execDetached(["bash", scriptPath, "hangup", "widget-unloaded"])
    }
  }

  Timer {
    id: statusTimer
    interval: root.pollMs
    repeat: true
    running: !root.sessionLocked && (root.popupOpen || root.voicePhase === "live" || root.voicePhase === "ended")
    onTriggered: root.pollStatus(root.popupOpen)
  }

  // Watchdogs ensure no stalled external command can ever lock widget buttons.
  Timer {
    id: cuWatchdog
    interval: 15000
    repeat: false
    onTriggered: {
      if (cuProcess.running) {
        cuProcess.running = false
        root.mcpState = "unknown"
        root.cuError = strings.t("cu.errorTimeout")
      }
    }
  }

  Timer {
    id: remoteWatchdog
    interval: 12000
    repeat: false
    onTriggered: {
      if (remoteProcess.running) {
        remoteProcess.running = false
        root.remoteState = "unknown"
        root.remoteError = strings.t("remote.errorTimeout")
      }
    }
  }

  Timer {
    id: statusWatchdog
    interval: 10000
    repeat: false
    onTriggered: {
      if (statusProcess.running) statusProcess.running = false
    }
  }

  Timer {
    id: startWatchdog
    interval: 25000
    repeat: false
    onTriggered: {
      if (startProcess.running) {
        startProcess.running = false
        root.voiceError = strings.t("error.startTimeout")
        root.voicePhase = "error"
      }
    }
  }

  Timer {
    id: hangupWatchdog
    interval: 8000
    repeat: false
    onTriggered: {
      if (hangupProcess.running) {
        hangupProcess.running = false
        root.voiceError = strings.t("voice.stopUnverified")
        root.pollStatus(false)
      }
    }
  }

  Process {
    id: hangupProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        hangupWatchdog.stop()
        const res = root.parseLastJson(text)
        if (res && res.stopped) {
          root.voicePhase = "idle"
          root.voiceError = ""
          root.voiceActivity = ""
          root.cliAction = ""
          root.voiceMuted = false
          root.voiceElapsed = "00:00"
          root.voiceNotice = (res.reason === "screen-lock") ? strings.t("voice.stoppedLock") : ""
        } else {
          root.voiceError = strings.t("voice.stopUnverified")
          root.pollStatus(false)
        }
      }
    }
  }

  Process {
    id: startProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        startWatchdog.stop()
        if (root.voicePhase !== "connecting") return
        const res = root.parseLastJson(text)
        if (res && res.ok) {
          root.voicePhase = "live"
          root.voiceElapsed = String(res.elapsed || "00:00").slice(0, 16)
          root.voiceActivity = String(res.activity || "listening").slice(0, 48)
          root.cliAction = root.voiceActivity
          root.voiceMuted = !!res.muted
        } else {
          root.voiceError = (res && res.error)
            ? root.plainText(res.error)
            : strings.t("error.startFailed")
          root.voicePhase = "error"
        }
      }
    }
  }

  Process {
    id: cuProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        cuWatchdog.stop()
        const res = root.parseLastJson(text)
        if (res && res.ok) {
          root.cuError = ""
          root.localGate = res.localGate !== undefined ? !!res.localGate : !!res.computerUse
          root.mcpReady = !!res.mcpReady
          if (res.mcpState) root.mcpState = String(res.mcpState).slice(0, 24)
          root.mcpError = ""
          if (res.mode === "full" || res.mode === "auto" || res.mode === "plan") root.autonomyMode = res.mode
          if (res.optimalModel) root.optimalModel = String(res.optimalModel).slice(0, 40)
          if (res.cuStack) root.cuStack = String(res.cuStack).slice(0, 64)
          if (res.runningSession) {
            root.cuNotice = root.localGate
              ? strings.t("cu.noticeEnabledRunning")
              : strings.t("cu.noticeDisabledRunning")
          } else {
            root.cuNotice = ""
          }
          root.pollStatus(true)
        } else {
          if (res && res.localGate !== undefined) root.localGate = !!res.localGate
          else if (res && res.computerUse !== undefined) root.localGate = !!res.computerUse
          if (res && res.mcpReady !== undefined) root.mcpReady = !!res.mcpReady
          if (res && res.mcpState) root.mcpState = String(res.mcpState).slice(0, 24)
          if (res && (res.mode === "full" || res.mode === "auto" || res.mode === "plan")) root.autonomyMode = res.mode
          root.cuNotice = ""
          root.cuError = (res && res.error)
            ? root.plainText(res.error)
            : strings.t("cu.errorToggle")
          root.pollStatus(true)
        }
      }
    }
  }

  Process {
    id: statusProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        statusWatchdog.stop()
        const res = root.parseLastJson(text)
        if (!res) return
        root.hasAgy = res.hasAgy !== false
        root.hasGui = res.hasGui !== false
        root.guiWindows = Math.max(0, Number(res.guiWindows) || 0)
        root.guiFocused = !!res.guiFocused
        root.activeWs = Math.max(0, Number(res.activeWs) || 0)
        root.activeWin = String(res.activeWin || "").slice(0, 32)
        if (res.localGate !== undefined) root.localGate = !!res.localGate
        else if (res.computerUse !== undefined) root.localGate = !!res.computerUse
        if (res.mcpState && res.mcpState !== "unchecked") {
          root.mcpState = String(res.mcpState).slice(0, 24)
          root.mcpReady = res.mcpState === "enabled"
          root.mcpError = res.mcpError ? root.plainText(res.mcpError) : ""
        }
        if (res.optimalModel) root.optimalModel = String(res.optimalModel).slice(0, 40)
        if (res.cuStack) root.cuStack = String(res.cuStack).slice(0, 64)
        if (res.lastLayer !== undefined) root.lastLayer = String(res.lastLayer || "").slice(0, 16)
        if (res.lastAction !== undefined) root.lastAction = String(res.lastAction || "").slice(0, 56)
        if (res.remote && res.remote !== "unchecked") {
          root.remoteState = String(res.remote).slice(0, 24)
          if (res.remote !== "unknown") root.remoteError = ""
          else if (res.remoteError) root.remoteError = root.plainText(res.remoteError)
        }
        if (res.mode === "full" || res.mode === "auto" || res.mode === "plan") root.autonomyMode = res.mode
        if (!res.alive) {
          if (root.voicePhase === "live" || root.voicePhase === "ended") {
            root.voicePhase = "idle"
            root.voiceMuted = false
            root.voiceAttached = false
            root.voiceElapsed = "00:00"
            root.voiceActivity = ""
            root.cliAction = ""
          }
          return
        }
        root.voiceAttached = !!res.attached
        if (res.phase === "live") {
          root.voicePhase = "live"
          root.voiceElapsed = String(res.elapsed || root.voiceElapsed).slice(0, 16)
          root.voiceActivity = String(res.activity || "listening").slice(0, 48)
          root.cliAction = String(res.cliAction || root.voiceActivity).slice(0, 52)
          root.voiceMuted = !!res.muted
        } else if (res.phase === "ended" && root.voicePhase === "live") {
          root.voicePhase = "ended"
          root.voiceMuted = false
          root.voiceActivity = "ended"
          root.cliAction = ""
        }
      }
    }
  }

  Process {
    id: remoteProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        remoteWatchdog.stop()
        const res = root.parseLastJson(text)
        if (res && res.ok && res.remote) {
          root.remoteError = ""
          root.remoteState = String(res.remote).slice(0, 24)
          root.pollStatus(false)
        } else {
          if (res && res.remote) root.remoteState = String(res.remote).slice(0, 24)
          root.remoteError = (res && res.error)
            ? root.plainText(res.error)
            : strings.t("remote.errorToggle")
        }
      }
    }
  }

  IpcHandler {
    target: root.moduleName

    function toggle(): string {
      if (root.sessionLocked) return "locked"
      root.togglePopup()
      return "ok"
    }
    function open(): string {
      if (root.sessionLocked) return "locked"
      root.openPopup()
      return "ok"
    }
    function toggleVoice(): string {
      if (root.sessionLocked) return "locked"
      root.toggleVoice()
      return "ok"
    }
    function mute(): string { root.muteVoice(); return "ok" }
    function toggleComputerUse(): string {
      if (root.sessionLocked) return "locked"
      root.toggleComputerUse()
      return "ok"
    }
    function focusGui(): string {
      if (root.sessionLocked) return "locked"
      root.focusGui()
      return "ok"
    }
    function newCli(): string {
      if (root.sessionLocked) return "locked"
      root.launchNewCli()
      return "ok"
    }
    function toggleRemote(): string {
      if (root.sessionLocked) return "locked"
      root.toggleRemote()
      return "ok"
    }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.barLabelText()
    foreground: root.barFg
    activeColor: root.voiceMuted ? Commons.Color.accent : root.barUrgent
    active: root.isActiveCall
    dimmed: root.voiceMuted
    centerFigures: !root.isLive || root.vertical
    tooltipText: root.barTooltipText()

    onPressed: function(mouseButton) {
      if (root.sessionLocked) return
      if (mouseButton === Qt.RightButton) {
        root.toggleVoice()
      } else if (mouseButton === Qt.MiddleButton) {
        if (root.isLive) root.muteVoice()
        else root.focusGui()
      } else {
        root.togglePopup()
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(356))
    contentHeight: popup.fittedContentHeight(deckCol.implicitHeight)

    Column {
      id: deckCol
      width: parent.width
      spacing: Style.space(10)

      // ── Header ────────────────────────────────────────────────────────
      Item {
        width: parent.width
        implicitHeight: Math.max(headerCol.implicitHeight, statusPill.implicitHeight)

        Column {
          id: headerCol
          anchors.left: parent.left
          anchors.right: statusPill.left
          anchors.rightMargin: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(2)

          Text {
            textFormat: Text.PlainText
            width: parent.width
            elide: Text.ElideRight
            text: strings.t("title")
            color: Commons.Color.popups.text
            font.family: root.uiFont
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }

          Text {
            textFormat: Text.PlainText
            width: parent.width
            elide: Text.ElideRight
            text: strings.t("subtitle")
            color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.65)
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }
        }

        BorderSurface {
          id: statusPill
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          radius: Style.cornerRadius
          implicitWidth: statusPillRow.implicitWidth + Style.space(14)
          implicitHeight: statusPillRow.implicitHeight + Style.space(8)
          color: root.isLive
            ? Qt.rgba(Commons.Color.urgent.r, Commons.Color.urgent.g, Commons.Color.urgent.b, 0.16)
            : Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.14)
          borderSpec: Border.flat(root.isLive ? Commons.Color.urgent : Commons.Color.accent, 1)

          Row {
            id: statusPillRow
            anchors.centerIn: parent
            spacing: Style.space(6)

            Rectangle {
              width: Style.space(6)
              height: Style.space(6)
              radius: width / 2
              anchors.verticalCenter: parent.verticalCenter
              color: root.isLive
                ? (root.voiceMuted ? Commons.Color.accent : Commons.Color.urgent)
                : (root.isConnecting ? Commons.Color.accent : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.45))

              Behavior on color {
                ColorAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic }
              }
            }

            Text {
              textFormat: Text.PlainText
              text: root.isLive
                ? (root.voiceMuted ? strings.t("badge.muted") : strings.t("badge.live") + " " + root.voiceElapsed)
                : (root.isConnecting ? strings.t("badge.connecting") : root.modeBadgeLabel())
              color: Commons.Color.popups.text
              font.family: root.uiFont
              font.pixelSize: Style.font.caption
              font.bold: true
            }
          }
        }
      }

      // ── Live 2-Row Activity Monitor (Voice+CLI · App + Hyprland hover) ─
      BorderSurface {
        width: parent.width
        implicitHeight: monitorCol.implicitHeight + Style.space(16)
        radius: Style.cornerRadius
        color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.05)
        borderSpec: Border.flat(
          root.isLive ? Commons.Color.urgent : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.18),
          1
        )

        Column {
          id: monitorCol
          anchors.fill: parent
          anchors.margins: Style.space(8)
          spacing: Style.space(5)

          Item {
            id: cliRow
            width: parent.width
            implicitHeight: Math.max(cliTag.implicitHeight, cliVal.implicitHeight) + Style.space(2)

            Row {
              id: cliTag
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)

              Rectangle {
                width: Style.space(6)
                height: Style.space(6)
                radius: width / 2
                anchors.verticalCenter: parent.verticalCenter
                color: root.isLive
                  ? (root.voiceMuted ? Commons.Color.accent : Commons.Color.urgent)
                  : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.35)
              }

              Text {
                textFormat: Text.PlainText
                text: strings.t("layer.cli.label")
                color: Commons.Color.popups.text
                font.family: root.uiFont
                font.pixelSize: Style.font.caption
                font.bold: true
              }
            }

            Text {
              id: cliVal
              textFormat: Text.PlainText
              anchors.right: parent.right
              anchors.left: cliTag.right
              anchors.leftMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              horizontalAlignment: Text.AlignRight
              elide: Text.ElideRight
              text: root.cliStatusSummary()
              color: root.isLive ? Commons.Color.popups.text : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.65)
              font.family: root.uiFont
              font.pixelSize: Style.font.caption
            }

            MouseArea {
              id: cliRowMouse
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.openTui()
            }

            PanelToolTip {
              delay: 250
              visible: cliRowMouse.containsMouse
              text: root.cliRowTooltip()
            }
          }

          Item {
            id: appRow
            width: parent.width
            implicitHeight: Math.max(appTag.implicitHeight, appVal.implicitHeight) + Style.space(2)

            Row {
              id: appTag
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)

              Rectangle {
                width: Style.space(6)
                height: Style.space(6)
                radius: width / 2
                anchors.verticalCenter: parent.verticalCenter
                color: root.guiWindows > 0 ? Commons.Color.accent : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.35)
              }

              Text {
                textFormat: Text.PlainText
                text: strings.t("layer.app.label")
                color: Commons.Color.popups.text
                font.family: root.uiFont
                font.pixelSize: Style.font.caption
                font.bold: true
              }
            }

            Text {
              id: appVal
              textFormat: Text.PlainText
              anchors.right: parent.right
              anchors.left: appTag.right
              anchors.leftMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              horizontalAlignment: Text.AlignRight
              elide: Text.ElideRight
              text: root.appStatusSummary()
              color: root.guiWindows > 0 ? Commons.Color.accent : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.65)
              font.family: root.uiFont
              font.pixelSize: Style.font.caption
            }

            MouseArea {
              id: appRowMouse
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.focusGui()
            }

            PanelToolTip {
              delay: 250
              visible: appRowMouse.containsMouse
              text: root.appRowTooltip()
            }
          }

          Text {
            visible: root.isLive
            textFormat: Text.PlainText
            width: parent.width
            wrapMode: Text.Wrap
            text: root.voiceMuted ? strings.t("voice.micMutedHint") : strings.t("voice.micActiveHint")
            color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.58)
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }

          Text {
            visible: root.voiceNotice !== ""
            textFormat: Text.PlainText
            width: parent.width
            wrapMode: Text.Wrap
            text: root.voiceNotice
            color: Commons.Color.accent
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }

          Text {
            visible: root.voiceError !== ""
            textFormat: Text.PlainText
            width: parent.width
            wrapMode: Text.Wrap
            text: root.voiceError
            color: Commons.Color.urgent
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }
        }
      }

      // ── 1. Voice Controls ─────────────────────────────────────────────
      Row {
        width: parent.width
        spacing: Style.space(6)

        Button {
          width: root.isLive ? (parent.width - Style.space(12)) / 3 : (root.voicePhase === "ended" || root.voicePhase === "error" ? (parent.width - Style.space(6)) / 2 : parent.width)
          bordered: true
          selected: !root.isActiveCall
          active: root.isLive
          foreground: Commons.Color.popups.text
          accent: root.isLive ? Commons.Color.urgent : Commons.Color.accent
          iconText: root.isActiveCall ? "\u{F04DB}" : "\u{F036C}"
          text: root.isLive
            ? strings.t("action.end")
            : (root.isConnecting
                ? strings.t("action.cancel")
                : (root.voicePhase === "ended" ? strings.t("action.resume") : strings.t("action.talk")))
          onClicked: root.toggleVoice()
        }

        Button {
          visible: root.isLive
          width: (parent.width - Style.space(12)) / 3
          bordered: true
          selected: root.voiceMuted
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          iconText: root.voiceMuted ? "\u{F036C}" : "\u{F036D}"
          text: root.voiceMuted ? strings.t("action.unmute") : strings.t("action.mute")
          onClicked: root.muteVoice()
        }

        Button {
          visible: root.isLive
          width: (parent.width - Style.space(12)) / 3
          bordered: true
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          iconText: "\u{F018D}"
          text: strings.t("action.viewCli")
          tooltipText: strings.t("tooltip.attachTui")
          onClicked: root.openTui()
        }

        Button {
          visible: root.voicePhase === "ended" || root.voicePhase === "error"
          width: (parent.width - Style.space(6)) / 2
          bordered: true
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          text: strings.t("action.dismiss")
          onClicked: root.dismissVoice()
        }
      }

      // ── 2. Optimal Computer Use Mode Card ─────────────────────────────
      BorderSurface {
        id: cuCard
        width: parent.width
        implicitHeight: cuCol.implicitHeight + Style.space(18)
        radius: Style.cornerRadius
        color: root.localGate
          ? Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.12)
          : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.04)
        borderSpec: Border.flat(
          root.cuError !== "" || root.hasRegistrationWarning
            ? Commons.Color.urgent
            : (root.localGate
                ? Commons.Color.accent
                : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.16)),
          1
        )

        Column {
          id: cuCol
          anchors.fill: parent
          anchors.margins: Style.space(9)
          spacing: Style.space(6)

          Item {
            width: parent.width
            implicitHeight: Math.max(cuTitleCol.implicitHeight, cuToggleBtn.implicitHeight)

            Column {
              id: cuTitleCol
              anchors.left: parent.left
              anchors.right: cuToggleBtn.left
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                textFormat: Text.PlainText
                width: parent.width
                elide: Text.ElideRight
                text: root.hasRegistrationWarning
                  ? (root.localGate ? strings.t("cu.titleOn") : strings.t("cu.titleGateOffWarn"))
                  : (root.localGate ? strings.t("cu.titleOn") : strings.t("cu.titleOff"))
                color: root.hasRegistrationWarning
                  ? Commons.Color.urgent
                  : (root.localGate ? Commons.Color.accent : Commons.Color.popups.text)
                font.family: root.uiFont
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              Text {
                textFormat: Text.PlainText
                width: parent.width
                elide: Text.ElideRight
                text: root.cuStateLine()
                color: root.hasRegistrationWarning
                  ? Commons.Color.urgent
                  : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.72)
                font.family: root.uiFont
                font.pixelSize: Style.font.caption
              }
            }

            Button {
              id: cuToggleBtn
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              bordered: true
              selected: root.localGate
              foreground: Commons.Color.popups.text
              accent: root.localGate ? Commons.Color.accent : Commons.Color.urgent
              iconText: "\u{F140B}"
              text: root.localGate ? strings.t("cu.btnOn") : strings.t("cu.btnOff")
              tooltipText: strings.t("cu.tooltip")
              onClicked: root.toggleComputerUse()
            }
          }

          Text {
            visible: root.localGate
            textFormat: Text.PlainText
            width: parent.width
            wrapMode: Text.Wrap
            text: strings.t("cu.stackLine").arg(root.cuStack)
            color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.78)
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }

          Text {
            visible: root.cuNotice !== ""
            textFormat: Text.PlainText
            width: parent.width
            wrapMode: Text.Wrap
            text: root.cuNotice
            color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.72)
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }

          Text {
            visible: root.cuError !== "" || (root.mcpState === "unknown" && root.mcpError !== "")
            textFormat: Text.PlainText
            width: parent.width
            wrapMode: Text.Wrap
            text: root.cuError !== "" ? root.cuError : root.mcpError
            color: Commons.Color.urgent
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }
        }
      }

      // ── 3. CLI Autonomy Pills ─────────────────────────────────────────
      Row {
        width: parent.width
        spacing: Style.space(6)

        Button {
          width: (parent.width - Style.space(12)) / 3
          bordered: true
          selected: root.autonomyMode === "auto"
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          iconText: "\u{F0498}"
          text: strings.t("mode.auto.short")
          tooltipText: strings.t("mode.auto.tip")
          onClicked: root.selectMode("auto")
        }

        Button {
          width: (parent.width - Style.space(12)) / 3
          bordered: true
          selected: root.autonomyMode === "full"
          foreground: Commons.Color.popups.text
          accent: Commons.Color.urgent
          iconText: "\u{F140B}"
          text: strings.t("mode.full.short")
          tooltipText: strings.t("mode.full.tip")
          onClicked: root.selectMode("full")
        }

        Button {
          width: (parent.width - Style.space(12)) / 3
          bordered: true
          selected: root.autonomyMode === "plan"
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          iconText: "\u{F018B}"
          text: strings.t("mode.plan.short")
          tooltipText: strings.t("mode.plan.tip")
          onClicked: root.selectMode("plan")
        }
      }

      PanelSeparator {
        foreground: Commons.Color.popups.text
      }

      // ── 4. Surfaces & Remote Control ──────────────────────────────────
      Row {
        width: parent.width
        spacing: Style.space(6)

        Button {
          width: (parent.width - Style.space(6)) / 2
          bordered: true
          leftAlign: true
          selected: root.guiWindows > 0
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          iconText: "\u{F0379}"
          text: root.guiWindows > 0
            ? strings.t("surface.focusGuiCount").arg(Commons.I18n.formatNumber(root.guiWindows))
            : strings.t("surface.openGui")
          tooltipText: strings.t("tooltip.focusGui")
          onClicked: root.focusGui()
        }

        Button {
          width: (parent.width - Style.space(6)) / 2
          bordered: true
          leftAlign: true
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          iconText: "\u{F0415}"
          text: strings.t("surface.newCli")
          tooltipText: strings.t("tooltip.newCli")
          onClicked: root.launchNewCli()
        }
      }

      Column {
        width: parent.width
        spacing: Style.space(4)

        Item {
          width: parent.width
          implicitHeight: Math.max(remoteLabelCol.implicitHeight, remoteToggleBtn.implicitHeight)

          Column {
            id: remoteLabelCol
            anchors.left: parent.left
            anchors.right: remoteToggleBtn.left
            anchors.rightMargin: Style.space(8)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(1)

            Text {
              textFormat: Text.PlainText
              width: parent.width
              elide: Text.ElideRight
              text: strings.t("remote.title")
              color: Commons.Color.popups.text
              font.family: root.uiFont
              font.pixelSize: Style.font.caption
              font.bold: true
            }

            Text {
              textFormat: Text.PlainText
              width: parent.width
              elide: Text.ElideRight
              text: root.remoteState === "running"
                ? strings.t("remote.descOn")
                : (root.remoteState === "unknown"
                    ? strings.t("remote.descUnknown")
                    : strings.t("remote.descOff"))
              color: root.remoteState === "unknown"
                ? Commons.Color.urgent
                : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.58)
              font.family: root.uiFont
              font.pixelSize: Style.font.caption
            }
          }

          Button {
            id: remoteToggleBtn
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            bordered: true
            selected: root.remoteState === "running"
            foreground: Commons.Color.popups.text
            accent: Commons.Color.accent
            iconText: "\u{F011C}"
            text: root.remoteState === "running"
              ? strings.t("remote.btnOn")
              : strings.t("remote.btnOff")
            tooltipText: strings.t("tooltip.remote")
            onClicked: root.toggleRemote()
          }
        }

        Text {
          visible: root.remoteError !== ""
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.Wrap
          text: root.remoteError
          color: Commons.Color.urgent
          font.family: root.uiFont
          font.pixelSize: Style.font.caption
        }
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        wrapMode: Text.Wrap
        text: strings.t("footer.hint")
        color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.52)
        font.family: root.uiFont
        font.pixelSize: Style.font.caption
      }
    }
  }
}
