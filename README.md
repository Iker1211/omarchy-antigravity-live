<div align="center">

# Antigravity Live

**Talk to your entire Linux desktop from the Omarchy bar.**

Real-time **Gemini Live** voice conversations + a unified command deck for **Google Antigravity CLI**, **Antigravity Desktop App**, **Remote Control**, and **Hyprland computer use** — natively inside `omarchy-shell`.

[![Omarchy 4.6+](https://img.shields.io/badge/Omarchy-4.6%2B%20Quattro-111827?style=flat-square)](https://plugins.omarchy.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-2563eb?style=flat-square)](LICENSE)
[![Zero Extra Models](https://img.shields.io/badge/Local%20Speech%20Models-0%20MB-059669?style=flat-square)](#why-antigravity-live)
[![i18n](https://img.shields.io/badge/i18n-EN%20%7C%20ES-7c3aed?style=flat-square)](#languages)

<p>
  <img src="preview.png" alt="Antigravity Live Omarchy bar widget and control deck" width="880">
</p>

</div>

---

## Why Antigravity Live?

Most desktop voice plugins bolt local Whisper + Piper pipelines onto a prompt wrapper. **Antigravity Live** taps straight into **Google Antigravity CLI's native Gemini Live two-way voice mode** (`F6`) and pairs it with a native Omarchy 4.6+ control deck:

| Feature | Traditional Voice Wrappers | **Antigravity Live** |
|---|---|---|
| Speech pipeline | Local Whisper + Piper (~750 MB+ models) | **Native Gemini Live (`agy` F6)** — 0 MB extra models |
| Conversation style | Turn-based transcribe → wait → TTS | **Real-time two-way streaming voice** with instant mute/barge-in |
| Antigravity surfaces | Single CLI text pipe | **Unified deck:** Live Voice TUI, fresh CLI, Desktop App focus/launch, Remote Control |
| Autonomy control | Fixed flags | **1-click switcher:** `Auto` (safe), `Full PC` (computer use), `Plan` (read-only) |
| Shell integration | External overlay / second process | **Pure `omarchy-shell` Quickshell widget** — horizontal, vertical & transparent bars |

---

## Features

- **1-Click Optimal Computer Use** — Toggle **Optimal Computer Use** in the popup to automatically wire the highest-performance Antigravity desktop-control stack:
  - **Optimal Model (`Orchestrator (Neon)`):** Pairs Gemini 4 Neon (planner) with Gemini 4 Hydrogen (fast executor) via `--model gemini-pro-orchestrator-neon` for fast, accurate multi-step computer use.
  - **Built-In Hyprland & Wayland MCP Server (`scripts/desktop-mcp.py`):** Zero-dependency Python 3 stdio MCP server automatically registered via `agy mcp add` when enabled (shared across Antigravity CLI, App, and IDE), exposing 9 instant tools: `desktop_active_state`, `desktop_list_windows`, `desktop_switch_workspace`, `desktop_focus_window`, `desktop_move_window`, `desktop_launch_app`, `desktop_screenshot` (`grim`), `desktop_type_text` (`wtype`), and `desktop_clipboard` (`wl-copy`/`wl-paste`).
  - **Native Browser Automation (`/browser`):** Works cleanly alongside Antigravity's built-in Chrome DevTools `/browser` subagent (and optional AT-SPI2 MCP drivers like `trycua/cua` `cua-driver` or `agent-sh/computer-use-linux`).
- **Live Activity Monitor** — Always know which surface is acting right now (with hover tooltips for Hyprland desktop readiness and workspace details):
  - **VOICE + CLI (`agy`)** — Real-time voice & CLI status (`listening`, `Running command…`, `Editing file…`, `Thinking…`); click to attach the live terminal.
  - **APP (`Antigravity`)** — Open Antigravity Desktop App window count and focus state; hover for Hyprland desktop readiness, click to focus or launch.
- **One-Click Real-Time Voice from the Bar** — Right-click the bar icon to start or hang up a live Gemini voice session immediately. While live, the bar shows a compact elapsed timer (`02:14`) and mute indicator.
- **Three Explicit Autonomy Modes** — Switch how much freedom your voice agent gets before starting a call:
  - **Auto** (`--mode auto`, default) — Balanced mode that follows your normal Antigravity approval rules.
  - **Full PC** (`--dangerously-skip-permissions`) — Full hands-free computer-use mode for steering terminal workflows, Hyprland windows, apps, and files without stopping for every prompt.
  - **Plan** (`--mode plan`) — Read-only research, architecture, and code review mode.
- **Unified Antigravity Surface Deck** — Jump cleanly across every Antigravity surface from one popup:
  - **Attach CLI** — Pop open a floating Omarchy TUI attached to the running live `tmux` session (or continue your latest CLI conversation).
  - **New CLI** — Launch a fresh Antigravity CLI terminal in your configured workspace.
  - **Launch / Focus App** — Detects open Antigravity Desktop App windows in Hyprland (showing count) and focuses them immediately, or launches `/usr/bin/antigravity`.
  - **Remote Control** — Toggle `agy remote-control` on or off to steer this machine from web or mobile.
- **Native Omarchy 4.6+ Engineering** — Uses `PluginBarApi`, Qt 6.12-qualified `qs.Commons as Commons`, `Text.PlainText` everywhere, `Style.duration()` motion, zero background timers while idle, and live horizontal/vertical/transparent bar support.
- **Hyprland Keybinding IPC** — Drive every action from any shortcut via `omarchy-shell` IPC.

---

## Mouse & Bar Controls

| Action | Behavior |
|---|---|
| **Left-click** | Open or close the Antigravity Live control deck |
| **Right-click** | Instant toggle: start a Live Voice call or hang up |
| **Middle-click** | Mute / unmute microphone during a live call, or focus/launch Antigravity App when idle |

---

## Installation

Install directly with Omarchy's plugin CLI:

```bash
omarchy plugin add https://github.com/Iker1211/omarchy-antigravity-live --enable
omarchy bar put io.github.iker1211.antigravity-live --section right
```

Reload plugins if you want it to appear immediately without restarting the shell:

```bash
omarchy-shell shell rescanPlugins
```

### Dependencies

- **Omarchy 4.6+** (`omarchy-shell` / Quickshell)
- **[Google Antigravity CLI](https://antigravity.google/)** (`agy`, signed in with Voice Mode enabled)
- `tmux` (holds the persistent live voice session so you can attach/detach freely)
- `jq` (JSON status parsing)
- **Optional:** Antigravity Desktop App (`antigravity`) and `hyprctl` (Hyprland) for smart GUI window focusing and desktop state inspection

---

## Hyprland Keybindings (Optional)

Add any of these IPC bindings to `~/.config/hypr/bindings.conf`:

```ini
# Toggle live voice call hands-free
bindd = SUPER ALT, V, Antigravity Live Voice, exec, omarchy-shell io.github.iker1211.antigravity-live toggleVoice

# Mute / unmute active voice call
bindd = SUPER ALT, M, Antigravity Mute Voice, exec, omarchy-shell io.github.iker1211.antigravity-live mute

# Open the Antigravity Live control deck
bindd = SUPER ALT, A, Antigravity Control Deck, exec, omarchy-shell io.github.iker1211.antigravity-live toggle

# Focus or launch the Antigravity Desktop App
bindd = SUPER ALT, G, Focus Antigravity App, exec, omarchy-shell io.github.iker1211.antigravity-live focusGui
```

---

## Configuration

Configure defaults in your widget entry inside `~/.config/omarchy/shell.json`:

```json
{
  "id": "io.github.iker1211.antigravity-live",
  "autonomyMode": "auto",
  "workspaceDir": "~/Work",
  "pollIntervalMs": 1500
}
```

| Setting | Type | Default | Description |
|---|---|---|---|
| `autonomyMode` | `"auto" \| "full" \| "plan"` | `"auto"` | Default autonomy mode for new voice and CLI sessions |
| `workspaceDir` | path string | `""` (`~/Work` or `$HOME`) | Starting directory for new CLI and App launches |
| `pollIntervalMs` | integer (`500`–`5000`) | `1500` | Status poll interval while a call is active or the popup is open |

---

## Languages

Follows your Omarchy system language live via `Commons.Translations`:

- English (`i18n/en.json`)
- Español (`i18n/es.json`)

Contributions for additional locales are welcome!

---

## Security & Privacy

- **Zero background network calls or telemetry** — the plugin only talks to your local `agy` CLI, `tmux`, and `hyprctl`.
- **No elevated privileges required** — runs strictly as your user inside `omarchy-shell`, storing only the selected autonomy mode (`auto` / `full` / `plan`) in an owner-only `$XDG_RUNTIME_DIR/antigravity-live` folder.
- **Explicit autonomy opt-in & fail-closed verification** — defaults to `auto` mode. Enabling or disabling **Optimal Computer Use** verifies `agy mcp enable` / `agy mcp disable` against `agy mcp list` before updating UI state. If `agy mcp list` fails or returns unrecognized output, the plugin reports an **`unknown`** registration state (never treating a failed query as absent or disabled) and surfaces the error directly in the panel.
- **Effect of disabling on already-running sessions:**
  - **Desktop MCP tools (`scripts/desktop-mcp.py`):** Once `agy mcp disable` succeeds and `agy mcp list` confirms the registration is `disabled` or `absent`, the runtime state file is switched to `off`. In **sessions running the updated `scripts/desktop-mcp.py` helper**, any **new desktop tool request that has not yet started** is rejected immediately by the per-call runtime check. Already-in-flight tool calls and sessions started with an older helper binary are not interrupted mid-call; restart existing sessions to ensure full isolation.
  - **CLI process flags (`--dangerously-skip-permissions` / `--model`):** Process-level CLI flags persist for the lifetime of an already-started `agy` process; the panel notifies you to end and restart any active live call to drop CLI auto-approve flags.
- **Safe QML rendering** — all dynamic text uses `Text.PlainText` and tooltip sanitization.

---

## Removal

Uninstall the plugin (which also removes its widget from the bar):

```bash
omarchy plugin remove io.github.iker1211.antigravity-live --yes
```

---

## License

[MIT](LICENSE) © 2026 Iker ([@Iker1211](https://github.com/Iker1211))
