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
  readonly property bool opened: popupOpen
  property string voicePhase: "idle" // idle | connecting | live | ended | error
  property string voiceElapsed: "00:00"
  property string voiceActivity: ""
  property string cliAction: ""
  property bool voiceMuted: false
  property bool voiceAttached: false
  property bool voiceStopping: false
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

  // Monotonic tokens & state guards to eliminate stale/aborted process races
  property int startToken: 0
  property int hangupToken: 0
  property int cuToken: 0
  property int remoteToken: 0
  property int muteToken: 0
  property int dismissToken: 0
  property int statusEpoch: 0
  property int statusInFlightEpoch: 0
  property bool pendingStatusRefresh: false
  property bool pendingStatusFull: false
  property bool initialPollDone: false
  property bool wasHostedOnLiveBar: false
  property string lastHangupReason: ""

  readonly property string scriptPath: decodeURIComponent(Qt.resolvedUrl("scripts/antigravity-live.sh").toString().replace(/^file:\/\//, ""))
  readonly property string workspaceDir: String(root.setting("workspaceDir", ""))
  readonly property int pollMs: Math.max(500, Math.min(5000, Number(root.setting("pollIntervalMs", 1500)) || 1500))
  readonly property bool isLive: voicePhase === "live"
  readonly property bool isConnecting: voicePhase === "connecting"
  readonly property bool isActiveCall: isLive || isConnecting
  readonly property bool hostedOnLiveBar: !!bar && typeof bar.moduleWidgets === "function" && moduleName !== "preview"
  readonly property bool sessionLocked: bar ? !!bar.sessionLocked : false
  readonly property bool hasRegistrationWarning: mcpState === "unknown"
    || (!localGate && mcpState === "enabled")
    || (localGate && mcpState !== "enabled" && mcpState !== "unchecked")
  readonly property color barFg: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color barUrgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property string uiFont: bar && bar.fontFamily ? bar.fontFamily : Style.font.family

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  function plainText(value) {
    return String(value || "").replace(/[\u0000-\u001f\u007f<>]/g, " ").replace(/\s+/g, " ").trim().slice(0, 220)
  }

  function parseLastJson(raw) {
    const lines = String(raw || "").split("\n")
    for (let i = lines.length - 1; i >= 0; i--) {
      const line = lines[i].trim()
      if (!line) continue
      try {
        const parsed = JSON.parse(line)
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) return parsed
      } catch (e) {
        continue
      }
    }
    return null
  }

  function isLeaderInstance() {
    if (!bar || typeof bar.moduleWidgets !== "function") return true
    const peers = bar.moduleWidgets(moduleName) || []
    for (let i = 0; i < peers.length; i++) {
      if (peers[i]) return peers[i] === root
    }
    return true
  }

  function refreshState() {
    pollStatus(popupOpen)
  }

  function notifyPeers() {
    if (bar && typeof bar.moduleWidgets === "function") {
      const peers = bar.moduleWidgets(moduleName) || []
      for (let i = 0; i < peers.length; i++) {
        if (peers[i] && peers[i] !== root && typeof peers[i].refreshState === "function") {
          peers[i].refreshState()
        }
      }
    }
  }

  function bumpMutationEpoch() {
    statusEpoch += 1
  }

  function open() {
    if (sessionLocked) return
    popupOpen = true
    pollStatus(true)
  }

  function close() {
    popupOpen = false
  }

  function openPopup() { open() }

  function togglePopup() {
    if (popupOpen) close()
    else open()
  }

  function runDetached(args) {
    const argv = ["bash", scriptPath]
    for (let i = 0; i < args.length; i++) argv.push(String(args[i]))
    Quickshell.execDetached(argv)
  }

  function abortInFlightStart() {
    startToken += 1
    startWatchdog.stop()
    if (startProcess.running) startProcess.running = false
  }

  function startVoice(resumeExisting) {
    if (sessionLocked) {
      voiceError = strings.t("voice.blockedLocked")
      voicePhase = "error"
      return
    }
    if (startProcess.running || hangupProcess.running || voiceStopping) return
    bumpMutationEpoch()
    voiceError = ""
    voiceNotice = ""
    voiceElapsed = "00:00"
    voiceActivity = strings.t("status.connecting")
    cliAction = strings.t("status.connecting")
    voiceMuted = false
    voicePhase = "connecting"
    startToken += 1
    startProcess.token = startToken
    startProcess.command = ["bash", scriptPath, resumeExisting ? "resume" : "start", autonomyMode, workspaceDir]
    startProcess.running = true
    startWatchdog.restart()
  }

  function toggleVoice() {
    if (sessionLocked) return
    if (voiceStopping || hangupProcess.running) return
    if (isConnecting) {
      hangupVoice("start-cancelled")
    } else if (isLive) {
      hangupVoice("user")
    } else {
      startVoice(voicePhase === "ended")
    }
  }

  function muteVoice() {
    if (sessionLocked || !isLive || voiceStopping || muteProcess.running) return
    bumpMutationEpoch()
    muteToken += 1
    muteProcess.token = muteToken
    muteProcess.command = ["bash", scriptPath, "mute"]
    muteProcess.running = true
    muteWatchdog.restart()
  }

  // Always queries/cleans the actual managed tmux session (never skips based
  // on cached voicePhase). Safety reasons preempt an active hangup only if
  // needed, and normal double-clicks are debounced via voiceStopping.
  function hangupVoice(reason) {
    const why = String(reason || "user")
    const isSafety = (why === "screen-lock" || why === "start-timeout" || why === "start-cancelled" || why === "widget-unloaded")
    abortInFlightStart()
    if (hangupProcess.running && !isSafety) return
    bumpMutationEpoch()
    voiceStopping = true
    lastHangupReason = why
    hangupToken += 1
    hangupProcess.token = hangupToken
    if (hangupProcess.running) hangupProcess.running = false
    hangupProcess.command = ["bash", scriptPath, "hangup", why]
    hangupProcess.running = true
    hangupWatchdog.restart()
  }

  function dismissVoice() {
    if (sessionLocked || dismissProcess.running || hangupProcess.running || voiceStopping) return
    bumpMutationEpoch()
    dismissToken += 1
    dismissProcess.token = dismissToken
    dismissProcess.command = ["bash", scriptPath, "dismiss"]
    dismissProcess.running = true
    dismissWatchdog.restart()
  }

  function selectMode(mode) {
    if (sessionLocked || cuProcess.running) return
    const next = (mode === "full" || mode === "plan") ? mode : "auto"
    bumpMutationEpoch()
    cuError = ""
    cuNotice = ""
    cuToken += 1
    cuProcess.token = cuToken
    cuProcess.command = ["bash", scriptPath, "set-mode", next]
    cuProcess.running = true
    cuWatchdog.restart()
  }

  function toggleComputerUse() {
    if (sessionLocked || cuProcess.running) return
    bumpMutationEpoch()
    cuError = ""
    cuNotice = ""
    cuToken += 1
    cuProcess.token = cuToken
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
    if (sessionLocked || remoteProcess.running) return
    bumpMutationEpoch()
    remoteError = ""
    remoteToken += 1
    remoteProcess.token = remoteToken
    remoteProcess.command = ["bash", scriptPath, "remote-toggle"]
    remoteProcess.running = true
    remoteWatchdog.restart()
  }

  function pollStatus(includeFull) {
    if (statusProcess.running) {
      pendingStatusRefresh = true
      if (includeFull) pendingStatusFull = true
      return
    }
    statusInFlightEpoch = statusEpoch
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
    if (voiceStopping) return strings.t("tooltip.stopping")
    if (isLive) {
      const stateText = voiceMuted
        ? strings.t("tooltip.muted")
        : (cliAction !== "" ? plainText(cliAction) : (voiceActivity !== "" ? plainText(voiceActivity) : strings.t("tooltip.listening")))
      return strings.t("tooltip.live").arg(plainText(voiceElapsed)).arg(stateText)
    }
    if (isConnecting) return strings.t("tooltip.connecting")
    if (voiceError !== "") return strings.t("tooltip.error").arg(plainText(voiceError))
    if (hasRegistrationWarning) return strings.t("tooltip.cuWarn")
    return strings.t("tooltip.idle")
  }

  function modeBadgeLabel() {
    if (localGate) return strings.t("cu.badgeShort")
    if (autonomyMode === "full") return strings.t("mode.full.short")
    if (autonomyMode === "plan") return strings.t("mode.plan.short")
    return strings.t("mode.auto.short")
  }

  function cliStatusSummary() {
    if (voiceStopping) return strings.t("layer.cli.stopping")
    if (isLive) {
      if (voiceMuted) return strings.t("layer.cli.muted")
      if (cliAction !== "" && cliAction !== voiceActivity) return cliAction
      return voiceActivity !== "" ? voiceActivity : strings.t("tooltip.listening")
    }
    if (isConnecting) return strings.t("status.connecting")
    if (voicePhase === "error") return strings.t("layer.cli.error")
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

  // Defer initial poll until bar/settings are injected so sessionLocked and
  // shell.json autonomyMode defaults are already populated.
  onBarChanged: {
    if (hostedOnLiveBar) wasHostedOnLiveBar = true
    if (bar && !initialPollDone) {
      initialPollDone = true
      if (sessionLocked) {
        if (isLeaderInstance()) hangupVoice("screen-lock")
      } else {
        pollStatus(true)
      }
    }
  }

  // Safety-triggered cleanup on desktop lock: always check and clean the actual
  // managed session (regardless of cached voicePhase), coordinated via leader.
  onSessionLockedChanged: {
    if (sessionLocked) {
      close()
      abortInFlightStart()
      if (isLeaderInstance()) {
        hangupVoice("screen-lock")
      }
    }
  }

  Component.onCompleted: {
    if (hostedOnLiveBar) wasHostedOnLiveBar = true
    if (bar && !initialPollDone) {
      initialPollDone = true
      if (sessionLocked) {
        if (isLeaderInstance()) hangupVoice("screen-lock")
      } else {
        pollStatus(true)
      }
    }
  }

  // Safety-triggered cleanup on widget disable / removal / unload: when the
  // last mounted live-bar instance is destroyed, unconditionally ask the
  // controller to check and stop any actual managed session (never gated on
  // cached phase, and skipped for offscreen preview harnesses where bar is null).
  Component.onDestruction: {
    abortInFlightStart()
    if (!wasHostedOnLiveBar) return
    let otherInstances = 0
    if (bar && typeof bar.moduleWidgets === "function") {
      const peers = bar.moduleWidgets(moduleName) || []
      for (let i = 0; i < peers.length; i++) {
        if (peers[i] && peers[i] !== root) otherInstances++
      }
    }
    if (otherInstances === 0) {
      Quickshell.execDetached(["bash", scriptPath, "hangup", "widget-unloaded"])
    }
  }

  // Lightweight status polling only while popup is open, call is active, or
  // an error/stopping state requires verification. Heavy --full checks run on
  // popup open and explicit mutations, not every fast tick.
  Timer {
    id: statusTimer
    interval: root.pollMs
    repeat: true
    running: !root.sessionLocked && (root.popupOpen || root.voicePhase === "live" || root.voicePhase === "connecting" || root.voiceStopping || root.voiceError !== "")
    onTriggered: root.pollStatus(false)
  }

  // Watchdogs sized strictly above antigravity-live.sh bounded worst-case runs.
  Timer {
    id: cuWatchdog
    interval: 24000
    repeat: false
    onTriggered: {
      if (cuProcess.running) {
        root.cuToken += 1
        cuProcess.running = false
        root.mcpState = "unknown"
        root.cuError = strings.t("cu.errorTimeout")
        root.pollStatus(false)
      }
    }
  }

  Timer {
    id: remoteWatchdog
    interval: 20000
    repeat: false
    onTriggered: {
      if (remoteProcess.running) {
        root.remoteToken += 1
        remoteProcess.running = false
        root.remoteState = "unknown"
        root.remoteError = strings.t("remote.errorTimeout")
      }
    }
  }

  Timer {
    id: statusWatchdog
    interval: 16000
    repeat: false
    onTriggered: {
      if (statusProcess.running) {
        root.statusEpoch += 1
        statusProcess.running = false
      }
    }
  }

  // Startup timeout triggers verified cleanup of any detached session before
  // leaving connecting state.
  Timer {
    id: startWatchdog
    interval: 24000
    repeat: false
    onTriggered: {
      if (startProcess.running) {
        root.hangupVoice("start-timeout")
      }
    }
  }

  Timer {
    id: hangupWatchdog
    interval: 14000
    repeat: false
    onTriggered: {
      if (hangupProcess.running) {
        root.hangupToken += 1
        hangupProcess.running = false
        root.voiceStopping = false
        root.voiceError = strings.t("voice.stopUnverified")
        root.pollStatus(false)
      }
    }
  }

  Timer {
    id: muteWatchdog
    interval: 8000
    repeat: false
    onTriggered: {
      if (muteProcess.running) {
        root.muteToken += 1
        muteProcess.running = false
        root.pollStatus(false)
      }
    }
  }

  Timer {
    id: dismissWatchdog
    interval: 8000
    repeat: false
    onTriggered: {
      if (dismissProcess.running) {
        root.dismissToken += 1
        dismissProcess.running = false
        root.pollStatus(false)
      }
    }
  }

  Process {
    id: startProcess
    property int token: 0
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        startWatchdog.stop()
        if (startProcess.token !== root.startToken) return
        if (root.sessionLocked) {
          root.hangupVoice("screen-lock")
          return
        }
        const res = root.parseLastJson(text)
        if (res && res.ok) {
          root.voicePhase = "live"
          root.voiceError = ""
          root.voiceNotice = ""
          root.voiceElapsed = root.plainText(res.elapsed || "00:00").slice(0, 16)
          root.voiceActivity = root.plainText(res.activity || "listening").slice(0, 48)
          root.cliAction = root.voiceActivity
          root.voiceMuted = !!res.muted
          root.notifyPeers()
        } else {
          root.voiceError = (res && res.error)
            ? root.plainText(res.error)
            : strings.t("error.startFailed")
          root.voicePhase = "error"
          root.pollStatus(false)
          root.notifyPeers()
        }
      }
    }
    onExited: function(exitCode) {
      if (startProcess.token === root.startToken && root.voicePhase === "connecting" && exitCode !== 0 && !root.voiceStopping) {
        startWatchdog.stop()
        root.hangupVoice("start-cancelled")
      }
    }
  }

  Process {
    id: hangupProcess
    property int token: 0
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        hangupWatchdog.stop()
        if (hangupProcess.token !== root.hangupToken) return
        root.voiceStopping = false
        const res = root.parseLastJson(text)
        if (res && res.stopped) {
          const alive = !!res.sessionAlive
          root.voiceAttached = !!res.attached
          root.voiceActivity = ""
          root.cliAction = ""
          root.voiceMuted = false
          root.voiceElapsed = "00:00"
          if (res.reason === "start-timeout") {
            root.voicePhase = "error"
            root.voiceError = strings.t("error.startTimeout")
            root.voiceNotice = ""
          } else {
            root.voicePhase = alive ? "ended" : "idle"
            root.voiceError = ""
            root.voiceNotice = (res.reason === "screen-lock") ? strings.t("voice.stoppedLock") : ""
          }
          root.pollStatus(false)
          root.notifyPeers()
        } else {
          root.voiceError = (res && res.error)
            ? root.plainText(res.error)
            : strings.t("voice.stopUnverified")
          root.pollStatus(false)
          root.notifyPeers()
        }
      }
    }
    onExited: function(exitCode) {
      if (hangupProcess.token === root.hangupToken && root.voiceStopping && exitCode !== 0) {
        hangupWatchdog.stop()
        root.voiceStopping = false
        root.voiceError = strings.t("voice.stopUnverified")
        root.pollStatus(false)
      }
    }
  }

  Process {
    id: muteProcess
    property int token: 0
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        muteWatchdog.stop()
        if (muteProcess.token !== root.muteToken) return
        const res = root.parseLastJson(text)
        if (res && res.ok) {
          root.voiceMuted = !!res.muted
          root.notifyPeers()
        } else {
          if (res && res.error) root.voiceError = root.plainText(res.error)
          root.pollStatus(false)
        }
      }
    }
  }

  Process {
    id: dismissProcess
    property int token: 0
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        dismissWatchdog.stop()
        if (dismissProcess.token !== root.dismissToken) return
        const res = root.parseLastJson(text)
        if (res && res.ok && res.dismissed) {
          root.voicePhase = "idle"
          root.voiceError = ""
          root.voiceNotice = ""
          root.voiceActivity = ""
          root.cliAction = ""
          root.voiceMuted = false
          root.voiceElapsed = "00:00"
          root.voiceAttached = !!res.attached
          root.notifyPeers()
        } else {
          root.voiceError = (res && res.error)
            ? root.plainText(res.error)
            : strings.t("voice.stopUnverified")
          root.pollStatus(false)
        }
      }
    }
  }

  Process {
    id: cuProcess
    property int token: 0
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        cuWatchdog.stop()
        if (cuProcess.token !== root.cuToken) return
        const res = root.parseLastJson(text)
        if (res && res.ok) {
          root.cuError = ""
          if (res.localGate !== undefined) root.localGate = !!res.localGate
          else if (res.computerUse !== undefined) root.localGate = !!res.computerUse
          if (res.mcpReady !== undefined) root.mcpReady = !!res.mcpReady
          if (res.mcpState) root.mcpState = String(res.mcpState).slice(0, 24)
          root.mcpError = ""
          if (res.mode === "full" || res.mode === "auto" || res.mode === "plan") root.autonomyMode = res.mode
          if (res.optimalModel) root.optimalModel = root.plainText(res.optimalModel).slice(0, 40)
          if (res.cuStack) root.cuStack = root.plainText(res.cuStack).slice(0, 64)
          if (res.runningSession) {
            root.cuNotice = root.localGate
              ? strings.t("cu.noticeEnabledRunning")
              : strings.t("cu.noticeDisabledRunning")
          } else {
            root.cuNotice = ""
          }
          root.pollStatus(true)
          root.notifyPeers()
        } else {
          if (res && res.localGate !== undefined) root.localGate = !!res.localGate
          else if (res && res.computerUse !== undefined) root.localGate = !!res.computerUse
          if (res && res.mcpReady !== undefined) root.mcpReady = !!res.mcpReady
          if (res && res.mcpState) root.mcpState = String(res.mcpState).slice(0, 24)
          if (res && (res.mode === "full" || res.mode === "auto" || res.mode === "plan")) root.autonomyMode = res.mode
          if (res && !root.localGate && res.runningSession) {
            root.cuNotice = strings.t("cu.noticeDisabledRunning")
          } else {
            root.cuNotice = ""
          }
          root.cuError = (res && res.error)
            ? root.plainText(res.error)
            : strings.t("cu.errorToggle")
          root.pollStatus(true)
          root.notifyPeers()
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
        const stale = (root.statusInFlightEpoch !== root.statusEpoch)
        const needFollowUp = root.pendingStatusRefresh
        const followUpFull = root.pendingStatusFull
        root.pendingStatusRefresh = false
        root.pendingStatusFull = false
        if (stale) {
          if (needFollowUp) root.pollStatus(followUpFull)
          return
        }
        const res = root.parseLastJson(text)
        if (!res) {
          if (needFollowUp) root.pollStatus(followUpFull)
          return
        }
        root.hasAgy = res.hasAgy !== false
        root.hasGui = res.hasGui !== false
        root.guiWindows = Math.max(0, Number(res.guiWindows) || 0)
        root.guiFocused = !!res.guiFocused
        root.activeWs = Math.max(0, Number(res.activeWs) || 0)
        root.activeWin = root.plainText(res.activeWin || "").slice(0, 32)
        if (res.localGate !== undefined) root.localGate = !!res.localGate
        else if (res.computerUse !== undefined) root.localGate = !!res.computerUse
        if (res.mcpState && res.mcpState !== "unchecked") {
          root.mcpState = String(res.mcpState).slice(0, 24)
          root.mcpReady = res.mcpState === "enabled"
          root.mcpError = res.mcpError ? root.plainText(res.mcpError) : ""
          if (!root.hasRegistrationWarning && root.mcpError === "") root.cuError = ""
        }
        if (res.optimalModel) root.optimalModel = root.plainText(res.optimalModel).slice(0, 40)
        if (res.cuStack) root.cuStack = root.plainText(res.cuStack).slice(0, 64)
        if (res.remote && res.remote !== "unchecked") {
          const prevRemote = root.remoteState
          root.remoteState = String(res.remote).slice(0, 24)
          if (root.remoteState === "unknown" && res.remoteError) {
            root.remoteError = root.plainText(res.remoteError)
          } else if (root.remoteState !== prevRemote && (root.remoteState === "running" || root.remoteState === "stopped")) {
            root.remoteError = ""
          }
        }
        if (res.modeExplicit && (res.mode === "full" || res.mode === "auto" || res.mode === "plan")) {
          root.autonomyMode = res.mode
        }

        // Enforce lock policy even if a live/connecting session is discovered on poll
        if (root.sessionLocked && res.alive && (res.phase === "live" || res.phase === "connecting")) {
          if (root.isLeaderInstance() && !root.voiceStopping) {
            root.hangupVoice("screen-lock")
          }
          return
        }

        if (!res.alive) {
          root.voiceAttached = false
          if (root.voicePhase !== "error" && !startProcess.running) {
            root.voicePhase = "idle"
            root.voiceMuted = false
            root.voiceElapsed = "00:00"
            root.voiceActivity = ""
            root.cliAction = ""
          }
        } else {
          root.voiceAttached = !!res.attached
          if (res.phase === "live") {
            root.voicePhase = "live"
            if (!root.voiceStopping) root.voiceError = ""
            root.voiceElapsed = root.plainText(res.elapsed || root.voiceElapsed).slice(0, 16)
            root.voiceActivity = root.plainText(res.activity || "listening").slice(0, 48)
            root.cliAction = root.plainText(res.cliAction || root.voiceActivity).slice(0, 52)
            root.voiceMuted = !!res.muted
          } else if (res.phase === "connecting") {
            root.voicePhase = "connecting"
            root.voiceActivity = strings.t("status.connecting")
            root.cliAction = strings.t("status.connecting")
          } else if (res.phase === "ended") {
            if (root.voicePhase !== "error") {
              root.voicePhase = "ended"
              root.voiceMuted = false
              root.voiceActivity = "ended"
              root.cliAction = ""
            }
          } else if (res.phase === "error") {
            root.voicePhase = "error"
            if (root.voiceError === "") root.voiceError = root.plainText(res.cliAction || strings.t("error.startFailed"))
          }
        }

        if (needFollowUp) root.pollStatus(followUpFull)
      }
    }
  }

  Process {
    id: remoteProcess
    property int token: 0
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        remoteWatchdog.stop()
        if (remoteProcess.token !== root.remoteToken) return
        const res = root.parseLastJson(text)
        if (res && res.ok && res.remote) {
          root.remoteError = ""
          root.remoteState = String(res.remote).slice(0, 24)
          root.pollStatus(false)
          root.notifyPeers()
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
      root.open()
      return "ok"
    }
    function toggleVoice(): string {
      if (root.sessionLocked) return "locked"
      root.toggleVoice()
      return "ok"
    }
    function mute(): string {
      if (root.sessionLocked) return "locked"
      root.muteVoice()
      return "ok"
    }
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
    active: root.isActiveCall || root.voiceError !== "" || root.hasRegistrationWarning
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
              text: root.voiceStopping
                ? strings.t("badge.stopping")
                : (root.isLive
                    ? (root.voiceMuted ? strings.t("badge.muted") : strings.t("badge.live") + " " + root.voiceElapsed)
                    : (root.isConnecting ? strings.t("badge.connecting") : root.modeBadgeLabel()))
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
          root.isLive || root.voiceError !== "" ? Commons.Color.urgent : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.18),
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
                color: root.isLive || root.voiceError !== ""
                  ? (root.voiceMuted && root.voiceError === "" ? Commons.Color.accent : Commons.Color.urgent)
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
              color: root.voicePhase === "error"
                ? Commons.Color.urgent
                : (root.isLive ? Commons.Color.popups.text : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.65))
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
          width: root.isLive
            ? (parent.width - Style.space(12)) / 3
            : (root.voicePhase === "ended" || (root.voicePhase === "error" && !root.voiceStopping) ? (parent.width - Style.space(6)) / 2 : parent.width)
          bordered: true
          selected: !root.isActiveCall && !root.voiceStopping
          active: root.isLive
          foreground: Commons.Color.popups.text
          accent: root.isLive ? Commons.Color.urgent : Commons.Color.accent
          iconText: root.isActiveCall || root.voiceStopping ? "\u{F04DB}" : "\u{F036C}"
          text: root.voiceStopping
            ? strings.t("action.stopping")
            : (root.isLive
                ? strings.t("action.end")
                : (root.isConnecting
                    ? strings.t("action.cancel")
                    : (root.voicePhase === "ended" ? strings.t("action.resume") : strings.t("action.talk"))))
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
          visible: root.voicePhase === "ended" || (root.voicePhase === "error" && !root.voiceStopping)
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
        color: root.localGate && !root.hasRegistrationWarning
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
                  ? (root.localGate ? strings.t("cu.titleGateOnWarn") : strings.t("cu.titleGateOffWarn"))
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
              text: cuProcess.running
                ? strings.t("action.working")
                : (root.localGate ? strings.t("cu.btnOn") : strings.t("cu.btnOff"))
              tooltipText: strings.t("cu.tooltip")
              onClicked: root.toggleComputerUse()
            }
          }

          Text {
            visible: root.localGate && !root.hasRegistrationWarning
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
            visible: root.cuError !== "" || ((root.mcpState === "unknown" || root.mcpState === "unavailable") && root.mcpError !== "")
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
                    : (root.remoteState === "unavailable"
                        ? strings.t("remote.descUnavailable")
                        : (root.remoteState === "unchecked"
                            ? strings.t("remote.descUnchecked")
                            : strings.t("remote.descOff"))))
              color: root.remoteState === "unknown" || root.remoteState === "unavailable"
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
            text: remoteProcess.running
              ? strings.t("action.working")
              : (root.remoteState === "running"
                  ? strings.t("remote.btnOn")
                  : (root.remoteState === "unknown" ? strings.t("remote.btnRetry") : strings.t("remote.btnOff")))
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
