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

  // Live voice & surface state (never collide with Item built-in properties)
  property bool popupOpen: false
  property string voicePhase: "idle" // idle | connecting | live | ended | error
  property string voiceElapsed: "00:00"
  property string voiceActivity: ""
  property bool voiceMuted: false
  property bool voiceAttached: false
  property string voiceError: ""
  property string autonomyMode: String(root.setting("autonomyMode", "auto"))
  property string remoteState: "unknown" // running | stopped | unavailable | unknown
  property bool hasAgy: true
  property bool hasGui: true
  property int guiWindows: 0

  readonly property string scriptPath: Qt.resolvedUrl("scripts/antigravity-live.sh").toString().replace(/^file:\/\//, "")
  readonly property string workspaceDir: String(root.setting("workspaceDir", ""))
  readonly property int pollMs: Math.max(500, Math.min(5000, Number(root.setting("pollIntervalMs", 1500)) || 1500))
  readonly property bool isLive: voicePhase === "live"
  readonly property bool isConnecting: voicePhase === "connecting"
  readonly property bool isActiveCall: isLive || isConnecting
  readonly property color barFg: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color barUrgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property string uiFont: bar && bar.fontFamily ? bar.fontFamily : Style.font.family

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // Strip markup characters before passing any dynamic text to shared tooltips.
  function plainText(value) {
    return String(value || "").replace(/[<>]/g, "").slice(0, 220)
  }

  function parseLastJson(raw) {
    var lines = String(raw || "").split("\n")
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

  function close() {
    popupOpen = false
  }

  function openPopup() {
    popupOpen = true
    pollStatus(true)
  }

  function togglePopup() {
    if (popupOpen) {
      close()
    } else {
      openPopup()
    }
  }

  function runDetached(args) {
    var argv = ["bash", scriptPath]
    for (let i = 0; i < args.length; i++) argv.push(String(args[i]))
    Quickshell.execDetached(argv)
  }

  function startVoice(resumeExisting) {
    voiceError = ""
    voiceElapsed = "00:00"
    voiceActivity = strings.t("status.connecting")
    voiceMuted = false
    voicePhase = "connecting"
    startProcess.command = ["bash", scriptPath, resumeExisting ? "resume" : "start", autonomyMode, workspaceDir]
    startProcess.running = true
  }

  function toggleVoice() {
    if (isActiveCall) {
      hangupVoice()
    } else {
      startVoice(voicePhase === "ended")
    }
  }

  function muteVoice() {
    if (!isLive) return
    runDetached(["mute"])
    voiceMuted = !voiceMuted
    pollStatus(false)
  }

  function hangupVoice() {
    if (startProcess.running) startProcess.running = false
    runDetached(["hangup"])
    voicePhase = "idle"
    voiceError = ""
    voiceActivity = ""
    voiceMuted = false
    voiceElapsed = "00:00"
  }

  function dismissVoice() {
    runDetached(["dismiss"])
    voicePhase = "idle"
    voiceError = ""
    voiceActivity = ""
    voiceMuted = false
    voiceElapsed = "00:00"
  }

  function selectMode(mode) {
    var next = (mode === "full" || mode === "plan") ? mode : "auto"
    autonomyMode = next
    runDetached(["set-mode", next])
  }

  function openTui() {
    runDetached(["open-tui", workspaceDir])
    close()
  }

  function launchNewCli() {
    runDetached(["new-cli", autonomyMode, workspaceDir])
    close()
  }

  function focusGui() {
    runDetached(["focus-gui", workspaceDir])
    close()
  }

  function launchNewGui() {
    runDetached(["launch-gui", workspaceDir])
    close()
  }

  function toggleRemote() {
    if (remoteProcess.running) return
    remoteProcess.command = ["bash", scriptPath, "remote-toggle"]
    remoteProcess.running = true
  }

  function pollStatus(includeFull) {
    if (statusProcess.running) return
    statusProcess.command = includeFull
      ? ["bash", scriptPath, "status", "--full"]
      : ["bash", scriptPath, "status"]
    statusProcess.running = true
  }

  function barLabelText() {
    if (isLive) {
      const glyph = voiceMuted ? "\u{F036D}" : "\u{F036C}"
      if (root.vertical) return glyph
      return voiceElapsed !== "" ? (glyph + " " + voiceElapsed) : glyph
    }
    if (isConnecting) return "\u{F036C}"
    return "\u{F036C}"
  }

  function barTooltipText() {
    if (isLive) {
      const stateText = voiceMuted
        ? strings.t("tooltip.muted")
        : (voiceActivity !== "" ? plainText(voiceActivity) : strings.t("tooltip.listening"))
      return strings.t("tooltip.live").arg(plainText(voiceElapsed)).arg(stateText)
    }
    if (isConnecting) return strings.t("tooltip.connecting")
    return strings.t("tooltip.idle")
  }

  function modeBadgeLabel() {
    if (autonomyMode === "full") return strings.t("mode.full.short")
    if (autonomyMode === "plan") return strings.t("mode.plan.short")
    return strings.t("mode.auto.short")
  }

  Component.onCompleted: pollStatus(false)

  // Poll only while a session is active/ended or the control deck is open.
  Timer {
    id: statusTimer
    interval: root.pollMs
    repeat: true
    running: !root.underFullscreen && (root.popupOpen || root.voicePhase === "live" || root.voicePhase === "ended")
    onTriggered: root.pollStatus(root.popupOpen)
  }

  Process {
    id: startProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.voicePhase !== "connecting") return
        var res = root.parseLastJson(text)
        if (res && res.ok) {
          root.voicePhase = "live"
          root.voiceElapsed = String(res.elapsed || "00:00").slice(0, 16)
          root.voiceActivity = String(res.activity || "listening").slice(0, 48)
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
    id: statusProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var res = root.parseLastJson(text)
        if (!res) return
        root.hasAgy = res.hasAgy !== false
        root.hasGui = res.hasGui !== false
        root.guiWindows = Math.max(0, Number(res.guiWindows) || 0)
        if (res.remote && res.remote !== "unknown") {
          root.remoteState = String(res.remote).slice(0, 24)
        }
        if (res.mode === "full" || res.mode === "auto" || res.mode === "plan") {
          root.autonomyMode = res.mode
        }
        if (!res.alive) {
          if (root.voicePhase === "live" || root.voicePhase === "ended") {
            root.voicePhase = "idle"
            root.voiceMuted = false
            root.voiceAttached = false
            root.voiceElapsed = "00:00"
            root.voiceActivity = ""
          }
          return
        }
        root.voiceAttached = !!res.attached
        if (res.phase === "live") {
          root.voicePhase = "live"
          root.voiceElapsed = String(res.elapsed || root.voiceElapsed).slice(0, 16)
          root.voiceActivity = String(res.activity || "listening").slice(0, 48)
          root.voiceMuted = !!res.muted
        } else if (res.phase === "ended" && root.voicePhase === "live") {
          root.voicePhase = "ended"
          root.voiceMuted = false
          root.voiceActivity = "ended"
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
        var res = root.parseLastJson(text)
        if (res && res.ok && res.remote) {
          root.remoteState = String(res.remote).slice(0, 24)
        } else if (res && res.error) {
          root.voiceError = root.plainText(res.error)
          root.voicePhase = "error"
        }
      }
    }
  }

  IpcHandler {
    target: root.moduleName

    function toggle(): string {
      root.togglePopup()
      return "ok"
    }

    function open(): string {
      root.openPopup()
      return "ok"
    }

    function toggleVoice(): string {
      root.toggleVoice()
      return "ok"
    }

    function mute(): string {
      root.muteVoice()
      return "ok"
    }

    function focusGui(): string {
      root.focusGui()
      return "ok"
    }

    function newCli(): string {
      root.launchNewCli()
      return "ok"
    }

    function toggleRemote(): string {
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
    contentWidth: popup.fittedContentWidth(Style.space(340))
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
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(2)

          Text {
            textFormat: Text.PlainText
            text: strings.t("title")
            color: Commons.Color.popups.text
            font.family: root.uiFont
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }

          Text {
            textFormat: Text.PlainText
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
                ? (root.voiceMuted ? strings.t("badge.muted") : strings.t("badge.live"))
                : (root.isConnecting ? strings.t("badge.connecting") : root.modeBadgeLabel())
              color: Commons.Color.popups.text
              font.family: root.uiFont
              font.pixelSize: Style.font.caption
              font.bold: true
            }
          }
        }
      }

      PanelSeparator {
        foreground: Commons.Color.popups.text
      }

      // ── Live Voice Card ───────────────────────────────────────────────
      BorderSurface {
        width: parent.width
        implicitHeight: voiceCardCol.implicitHeight + Style.space(20)
        radius: Style.cornerRadius
        color: root.isLive
          ? Qt.rgba(Commons.Color.urgent.r, Commons.Color.urgent.g, Commons.Color.urgent.b, 0.10)
          : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.05)
        borderSpec: Border.flat(
          root.voicePhase === "live" || root.voicePhase === "error"
            ? Commons.Color.urgent
            : (root.isConnecting ? Commons.Color.accent : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.18)),
          1
        )

        Column {
          id: voiceCardCol
          anchors.fill: parent
          anchors.margins: Style.space(10)
          spacing: Style.space(8)

          Item {
            width: parent.width
            implicitHeight: Math.max(voiceTitle.implicitHeight, voiceTimerText.implicitHeight)

            Text {
              id: voiceTitle
              textFormat: Text.PlainText
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: root.isLive
                ? strings.t("voice.liveStatus").arg(root.voiceMuted ? strings.t("tooltip.muted") : (root.voiceActivity !== "" ? root.voiceActivity : strings.t("tooltip.listening")))
                : (root.isConnecting
                    ? strings.t("voice.connecting")
                    : (root.voicePhase === "ended"
                        ? strings.t("voice.ended")
                        : (root.voicePhase === "error"
                            ? strings.t("voice.errorTitle")
                            : strings.t("voice.ready"))))
              color: root.voicePhase === "error" ? Commons.Color.urgent : Commons.Color.popups.text
              font.family: root.uiFont
              font.pixelSize: Style.font.body
              font.bold: true
            }

            Text {
              id: voiceTimerText
              textFormat: Text.PlainText
              visible: root.isLive
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              text: root.voiceElapsed
              color: root.voiceMuted ? Commons.Color.accent : Commons.Color.urgent
              font.family: root.uiFont
              font.pixelSize: Style.font.caption
              font.bold: true
            }
          }

          Text {
            visible: root.voicePhase === "error" && root.voiceError !== ""
            textFormat: Text.PlainText
            width: parent.width
            wrapMode: Text.Wrap
            text: root.voiceError
            color: Commons.Color.urgent
            font.family: root.uiFont
            font.pixelSize: Style.font.caption
          }

          // Primary voice action buttons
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
              text: strings.t("action.tui")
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
        }
      }

      // ── Autonomy Mode Selector ────────────────────────────────────────
      Column {
        width: parent.width
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          text: strings.t("section.autonomy")
          color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.7)
          font.family: root.uiFont
          font.pixelSize: Style.font.caption
          font.bold: true
        }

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

        Text {
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.Wrap
          text: root.autonomyMode === "full"
            ? strings.t("mode.full.desc")
            : (root.autonomyMode === "plan" ? strings.t("mode.plan.desc") : strings.t("mode.auto.desc"))
          color: root.autonomyMode === "full"
            ? Commons.Color.urgent
            : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.65)
          font.family: root.uiFont
          font.pixelSize: Style.font.caption
        }
      }

      PanelSeparator {
        foreground: Commons.Color.popups.text
      }

      // ── Unified Surfaces (CLI · Desktop App · Remote Control) ─────────
      Column {
        width: parent.width
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          text: strings.t("section.surfaces")
          color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.7)
          font.family: root.uiFont
          font.pixelSize: Style.font.caption
          font.bold: true
        }

        Row {
          width: parent.width
          spacing: Style.space(6)

          Button {
            width: (parent.width - Style.space(6)) / 2
            bordered: true
            leftAlign: true
            foreground: Commons.Color.popups.text
            accent: Commons.Color.accent
            iconText: "\u{F018D}"
            text: strings.t("surface.attachCli")
            tooltipText: strings.t("tooltip.attachCli")
            onClicked: root.openTui()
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
            selected: root.remoteState === "running"
            foreground: Commons.Color.popups.text
            accent: Commons.Color.accent
            iconText: "\u{F011C}"
            text: root.remoteState === "running"
              ? strings.t("surface.remoteOn")
              : strings.t("surface.remoteOff")
            tooltipText: strings.t("tooltip.remote")
            onClicked: root.toggleRemote()
          }
        }
      }

      // ── Footer Hint ───────────────────────────────────────────────────
      Text {
        textFormat: Text.PlainText
        width: parent.width
        wrapMode: Text.Wrap
        text: strings.t("footer.hint")
        color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.55)
        font.family: root.uiFont
        font.pixelSize: Style.font.caption
      }
    }
  }
}
