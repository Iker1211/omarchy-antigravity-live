#!/usr/bin/env bash
set -uo pipefail

# Antigravity Live — Omarchy shell controller for Antigravity CLI (Gemini Live),
# Optimal Computer Use (Orchestrator + built-in Hyprland/Wayland MCP),
# Antigravity Desktop App, and Remote Control.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MCP_SCRIPT="$SCRIPT_DIR/desktop-mcp.py"
MCP_NAME="antigravity-live-desktop"
OPTIMAL_MODEL_ID="gemini-pro-orchestrator-neon"
OPTIMAL_MODEL_LABEL="Orchestrator (Neon)"
EXT_TIMEOUT_SEC=4

SESSION="omarchy-gemini-live"
SESSION_TARGET="=$SESSION"
PANE_TARGET="=$SESSION:"
STATE_DIR="${XDG_RUNTIME_DIR:-$HOME/.cache}/antigravity-live"
MODE_FILE="$STATE_DIR/mode"
CU_FILE="$STATE_DIR/computer-use"
EVENT_FILE="$STATE_DIR/last-event.json"
START_PID_FILE="$STATE_DIR/start.pid"
SESSION_LOCK_FILE="$STATE_DIR/session.lock"
POLICY_LOCK_FILE="$STATE_DIR/policy.lock"

cmd="${1:-status}"
shift || true

ensure_safe_state_dir() {
  if [[ -L "$STATE_DIR" ]]; then
    return 1
  fi
  if [[ ! -e "$STATE_DIR" ]]; then
    (umask 077 && mkdir -p "$STATE_DIR") 2>/dev/null || return 1
  fi
  if [[ -L "$STATE_DIR" || ! -d "$STATE_DIR" || ! -O "$STATE_DIR" ]]; then
    return 1
  fi
  chmod 700 "$STATE_DIR" 2>/dev/null || return 1
  return 0
}

STATE_DIR_OK=0
ensure_safe_state_dir && STATE_DIR_OK=1

emit_err() {
  local msg="${1:-Could not start Antigravity Live voice mode}"
  jq -cn --arg e "$msg" '{ok:false,error:$e}'
}

strip_ansi() {
  sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g' <<<"${1:-}"
}

clean_err() {
  strip_ansi "${1:-}" | tr '\n' ' ' | sed -e 's/[[:space:]]\+/ /g' -e 's/^ //; s/ $//' | cut -c1-200
}

run_bounded() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=2s "${secs}s" "$@" 8>&- 9>&-
  else
    "$@" 8>&- 9>&-
  fi
}

write_state_atomic() {
  local target="$1"
  local value="$2"
  (( STATE_DIR_OK == 1 )) || return 1
  [[ -L "$target" || -d "$target" ]] && return 1
  local tmp=""
  tmp=$(umask 077 && mktemp "${target}.tmp.XXXXXX" 2>/dev/null) || return 1
  if printf '%s\n' "$value" > "$tmp" 2>/dev/null && mv -Tf "$tmp" "$target" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

record_event() {
  local layer="$1"
  local detail="$2"
  local payload=""
  payload=$(jq -cn --arg l "$layer" --arg d "$detail" --argjson ts "$(date +%s)" \
    '{layer:$l,detail:$d,ts:$ts}' 2>/dev/null || true)
  [[ -n "$payload" ]] && write_state_atomic "$EVENT_FILE" "$payload" || true
}

read_last_event() {
  local fallback='{"layer":"","detail":"","ts":0}'
  if (( STATE_DIR_OK == 1 )) && [[ -f "$EVENT_FILE" && ! -L "$EVENT_FILE" ]]; then
    local raw=""
    raw=$(cat "$EVENT_FILE" 2>/dev/null || true)
    if [[ -n "$raw" ]] && jq -ce 'type == "object" and has("layer") and has("detail")' <<<"$raw" >/dev/null 2>&1; then
      printf '%s\n' "$raw"
      return 0
    fi
  fi
  printf '%s\n' "$fallback"
}

resolve_workdir() {
  local requested="${1:-}"
  if [[ "$requested" == "~" ]]; then
    requested="$HOME"
  elif [[ "$requested" == "~/"* ]]; then
    requested="${HOME}/${requested#~/}"
  fi
  if [[ -n "$requested" && "$requested" != -* && -d "$requested" ]]; then
    printf '%s\n' "$requested"
  elif [[ -d "$HOME/Work" ]]; then
    printf '%s\n' "$HOME/Work"
  else
    printf '%s\n' "$HOME"
  fi
}

sanitize_mode() {
  case "${1:-auto}" in
    full|auto|plan) printf '%s\n' "$1" ;;
    *) printf 'auto\n' ;;
  esac
}

mode_is_explicit() {
  (( STATE_DIR_OK == 1 )) && [[ -f "$MODE_FILE" && ! -L "$MODE_FILE" ]]
}

current_mode() {
  if mode_is_explicit; then
    sanitize_mode "$(cat "$MODE_FILE" 2>/dev/null || true)"
  else
    printf 'auto\n'
  fi
}

is_local_gate_on() {
  (( STATE_DIR_OK == 1 )) && [[ -f "$CU_FILE" && ! -L "$CU_FILE" && "$(cat "$CU_FILE" 2>/dev/null || true)" == "on" ]]
}

# Lock helpers using flock when available
acquire_lock_fd() {
  local fd="$1"
  local lock_file="$2"
  local wait_secs="${3:-8}"
  (( STATE_DIR_OK == 1 )) || return 1
  if command -v flock >/dev/null 2>&1; then
    eval "exec ${fd}>\"${lock_file}\"" 2>/dev/null || return 1
    flock -w "$wait_secs" "$fd" 2>/dev/null || return 1
  fi
  return 0
}

# Exact tmux session probe:
#   prints "present" (rc 0), "absent" (rc 1), or "error" (rc 2)
tmux_session_state() {
  if ! command -v tmux >/dev/null 2>&1; then
    printf 'absent\n'
    return 1
  fi
  local out rc=0
  out=$(run_bounded 3 tmux has-session -t "$SESSION_TARGET" 2>&1) || rc=$?
  if (( rc == 0 )); then
    printf 'present\n'
    return 0
  fi
  if (( rc == 124 || rc == 137 )); then
    printf 'error\n'
    return 2
  fi
  if grep -Eqi "can't find session|no server running|no current" <<<"$out"; then
    printf 'absent\n'
    return 1
  fi
  # Standard tmux exit 1 with empty stderr also indicates absent session
  if (( rc == 1 )) && [[ -z "$out" ]]; then
    printf 'absent\n'
    return 1
  fi
  printf 'error\n'
  return 2
}

tmux_capture_pane() {
  run_bounded 3 tmux capture-pane -pt "$PANE_TARGET" 2>/dev/null
}

tmux_list_clients_checked() {
  run_bounded 3 tmux list-clients -t "$SESSION_TARGET" 2>/dev/null
}

MCP_STATE="unchecked"
MCP_QUERY_ERR=""

# Bounded, fail-closed registration query (sets MCP_STATE and MCP_QUERY_ERR):
#   MCP_STATE = enabled | disabled | absent | unknown | unavailable
query_mcp_registration_state() {
  MCP_STATE="unknown"
  MCP_QUERY_ERR=""
  if ! command -v agy >/dev/null 2>&1; then
    MCP_STATE="unavailable"
    MCP_QUERY_ERR="Antigravity CLI (agy) is not installed"
    return 0
  fi
  local raw rc=0
  raw=$(NO_COLOR=1 run_bounded "$EXT_TIMEOUT_SEC" agy mcp list 2>&1) || rc=$?
  local out
  out=$(strip_ansi "$raw")
  if (( rc == 124 || rc == 137 )); then
    MCP_STATE="unknown"
    MCP_QUERY_ERR="agy mcp list timed out after ${EXT_TIMEOUT_SEC}s"
    return 0
  fi
  if (( rc != 0 )); then
    MCP_STATE="unknown"
    MCP_QUERY_ERR=$(clean_err "$out")
    [[ -z "$MCP_QUERY_ERR" ]] && MCP_QUERY_ERR="agy mcp list exited with status $rc"
    return 0
  fi
  if grep -Eqi "no mcp servers configured" <<<"$out"; then
    MCP_STATE="absent"
    return 0
  fi
  local line
  line=$(grep -E "^[[:space:]]*${MCP_NAME}[[:space:]]+" <<<"$out" | head -n 1 || true)
  if [[ -n "$line" ]]; then
    if grep -Eqi "[[:space:]]enabled([[:space:]]|$)" <<<"$line"; then
      MCP_STATE="enabled"
      return 0
    elif grep -Eqi "[[:space:]]disabled([[:space:]]|$)" <<<"$line"; then
      MCP_STATE="disabled"
      return 0
    else
      MCP_STATE="unknown"
      MCP_QUERY_ERR="Unrecognized status row for $MCP_NAME in agy mcp list"
      return 0
    fi
  fi
  if grep -Eq "^[[:space:]]*NAME[[:space:]]+TYPE[[:space:]]+STATUS" <<<"$out"; then
    MCP_STATE="absent"
    return 0
  fi
  MCP_STATE="unknown"
  MCP_QUERY_ERR="Unrecognized output from agy mcp list"
  return 0
}

live_session_running() {
  [[ "$(tmux_session_state || true)" == "present" ]]
}

# Promptly disable the local desktop-access gate FIRST (never waiting on external
# commands), then run bounded external MCP disable + verification, and report
# localGate and mcpState separately.
disable_computer_use_promptly() {
  local target_mode="${1:-auto}"

  if ! write_state_atomic "$CU_FILE" "off"; then
    local actual_lg=false; is_local_gate_on && actual_lg=true
    jq -cn \
      --arg e "Failed to write local desktop-access gate state" \
      --arg md "$(current_mode)" \
      --argjson lg "$actual_lg" \
      --arg model "$OPTIMAL_MODEL_LABEL" \
      --arg stack "$(desktop_stack_summary)" \
      '{ok:false,localGate:$lg,computerUse:$lg,mode:$md,mcpState:"unknown",mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
    return 1
  fi
  if ! write_state_atomic "$MODE_FILE" "$target_mode"; then
    jq -cn \
      --arg e "Local desktop gate is OFF, but failed to persist autonomy mode" \
      --arg md "$(current_mode)" \
      --arg model "$OPTIMAL_MODEL_LABEL" \
      --arg stack "$(desktop_stack_summary)" \
      '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:"unknown",mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
    return 1
  fi

  local running=false
  live_session_running && running=true

  query_mcp_registration_state
  local reg_state="$MCP_STATE"

  if [[ "$reg_state" == "unknown" || "$reg_state" == "unavailable" ]]; then
    record_event "COMPUTER-USE" "Local gate disabled; MCP registration $reg_state"
    jq -cn \
      --arg e "Local desktop gate is OFF, but agy MCP registration could not be verified (${reg_state}): ${MCP_QUERY_ERR:-agy mcp list failed}" \
      --arg ms "$reg_state" \
      --arg md "$target_mode" \
      --argjson running "$running" \
      --arg model "$OPTIMAL_MODEL_LABEL" \
      --arg stack "$(desktop_stack_summary)" \
      '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:$ms,mcpReady:false,runningSession:$running,optimalModel:$model,cuStack:$stack,error:$e}'
    return 1
  fi

  if [[ "$reg_state" == "enabled" ]]; then
    local err="" rc=0
    err=$(NO_COLOR=1 run_bounded "$EXT_TIMEOUT_SEC" agy mcp disable "$MCP_NAME" 2>&1) || rc=$?
    if (( rc != 0 )); then
      local detail
      if (( rc == 124 || rc == 137 )); then
        detail="agy mcp disable timed out after ${EXT_TIMEOUT_SEC}s"
      else
        detail=$(clean_err "$err")
        [[ -z "$detail" ]] && detail="agy mcp disable exited with status $rc"
      fi
      query_mcp_registration_state
      record_event "COMPUTER-USE" "Local gate disabled; agy mcp disable failed"
      jq -cn \
        --arg e "Local desktop gate is OFF, but disabling agy MCP registration failed: $detail" \
        --arg ms "$MCP_STATE" \
        --arg md "$target_mode" \
        --argjson mr "$([[ "$MCP_STATE" == "enabled" ]] && echo true || echo false)" \
        --argjson running "$running" \
        --arg model "$OPTIMAL_MODEL_LABEL" \
        --arg stack "$(desktop_stack_summary)" \
        '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:$ms,mcpReady:$mr,runningSession:$running,optimalModel:$model,cuStack:$stack,error:$e}'
      return 1
    fi

    query_mcp_registration_state
    local post_state="$MCP_STATE"
    if [[ "$post_state" != "disabled" && "$post_state" != "absent" ]]; then
      local msg="Local desktop gate is OFF, but agy MCP registration is still enabled"
      if [[ "$post_state" == "unknown" || "$post_state" == "unavailable" ]]; then
        msg="Local desktop gate is OFF, but agy MCP registration state is unknown: ${MCP_QUERY_ERR:-agy mcp list failed}"
      fi
      record_event "COMPUTER-USE" "Local gate disabled; MCP registration $post_state"
      jq -cn \
        --arg e "$msg" \
        --arg ms "$post_state" \
        --arg md "$target_mode" \
        --argjson mr "$([[ "$post_state" == "enabled" ]] && echo true || echo false)" \
        --argjson running "$running" \
        --arg model "$OPTIMAL_MODEL_LABEL" \
        --arg stack "$(desktop_stack_summary)" \
        '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:$ms,mcpReady:$mr,runningSession:$running,optimalModel:$model,cuStack:$stack,error:$e}'
      return 1
    fi
    reg_state="$post_state"
  fi

  record_event "COMPUTER-USE" "Local gate OFF & MCP revoked ($reg_state, mode: $target_mode)"
  jq -cn \
    --argjson cu false \
    --argjson mcp false \
    --argjson running "$running" \
    --arg ms "$reg_state" \
    --arg md "$target_mode" \
    --arg model "$OPTIMAL_MODEL_LABEL" \
    --arg stack "$(desktop_stack_summary)" \
    '{ok:true,localGate:false,computerUse:$cu,mode:$md,mcpState:$ms,mcpReady:$mcp,runningSession:$running,optimalModel:$model,cuStack:$stack}'
  return 0
}

desktop_stack_summary() {
  local parts=()
  command -v hyprctl >/dev/null 2>&1 && parts+=("Hyprland MCP")
  command -v grim >/dev/null 2>&1 && parts+=("grim")
  command -v wtype >/dev/null 2>&1 && parts+=("wtype")
  if command -v google-chrome-stable >/dev/null 2>&1 || command -v google-chrome >/dev/null 2>&1 || command -v chromium >/dev/null 2>&1; then
    parts+=("/browser")
  fi
  local joined=""
  for p in "${parts[@]}"; do
    joined="${joined:+$joined · }$p"
  done
  printf '%s\n' "${joined:-CLI shell}"
}

hypr_focus_addr() {
  local addr="$1"
  [[ "$addr" =~ ^0x[0-9a-fA-F]+$ ]] || return 1
  if command -v hyprctl >/dev/null 2>&1; then
    local out="" rc=0
    out=$(run_bounded 4 hyprctl eval "hl.dispatch(hl.dsp.focus({ window = \"address:${addr}\" }))" 2>&1) || rc=$?
    if (( rc != 0 )) || grep -Eqi "error|unknown|invalid" <<<"$out"; then
      run_bounded 4 hyprctl dispatch focuswindow "address:${addr}" >/dev/null 2>&1 || true
    fi
  fi
}

# Only parse the bottom live status strip and require the timestamp regex so
# scrollback text mentioning "● Live" can never cause false positives.
parse_live_fields() {
  local pane="$1"
  local line=""
  line=$(tail -n 6 <<<"$pane" | grep -F "● Live" | tail -n 1 || true)
  if [[ -z "$line" ]]; then
    return 1
  fi
  if [[ ! "$line" =~ ●[[:space:]]*Live[[:space:]]+([0-9:]+)[[:space:]]*·[[:space:]]*([^·]+) ]]; then
    return 1
  fi
  local elapsed="${BASH_REMATCH[1]}"
  local activity="${BASH_REMATCH[2]}"
  activity=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"$activity")
  [[ -z "$activity" ]] && activity="listening"
  local muted=false
  if [[ "${line,,}" =~ muted|unmute ]]; then
    muted=true
  fi
  printf '%s\t%s\t%s\n' "$elapsed" "$activity" "$muted"
  return 0
}

pane_is_connecting() {
  local pane="$1"
  tail -n 8 <<<"$pane" | grep -Eqi "Connecting\.\.\.|Connecting…|Connecting to"
}

pane_is_ready_prompt() {
  local pane="$1"
  grep -Fq '? for shortcuts' <<<"$pane" && grep -Eq 'Auto mode|Plan mode|Gemini|auto ·|Accept|Orchestrator' <<<"$pane"
}

parse_cli_action() {
  local pane="$1"
  local fallback="${2:-idle}"
  local action_line=""
  action_line=$(tail -n 20 <<<"$pane" | grep -E '● (Running|Reading|Editing|Writing|Searching|Creating|Deleting|Validating|Checking|Thinking|Web|Fetching)' | tail -n 1 || true)
  if [[ -n "$action_line" ]]; then
    case "$action_line" in
      *"● Running"*)    printf 'Running command…\n'; return 0 ;;
      *"● Editing"*)    printf 'Editing file…\n'; return 0 ;;
      *"● Writing"*)    printf 'Writing file…\n'; return 0 ;;
      *"● Reading"*)    printf 'Reading file…\n'; return 0 ;;
      *"● Searching"*)  printf 'Searching…\n'; return 0 ;;
      *"● Creating"*)   printf 'Creating file…\n'; return 0 ;;
      *"● Deleting"*)   printf 'Removing file…\n'; return 0 ;;
      *"● Checking"*|*"● Validating"*) printf 'Validating…\n'; return 0 ;;
      *"● Web"*|*"● Fetching"*) printf 'Searching web…\n'; return 0 ;;
      *"● Thinking"*)   printf 'Thinking…\n'; return 0 ;;
    esac
  fi
  if tail -n 14 <<<"$pane" | grep -qE '[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⡿⣟⣯⣷⣾⣽⣻⢿]'; then
    printf 'Thinking…\n'
    return 0
  fi
  printf '%s\n' "$fallback"
}

hypr_summary() {
  if ! command -v hyprctl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo '{"guiWindows":0,"guiFocused":false,"activeWs":0,"activeWin":""}'
    return 0
  fi
  local clients active
  clients=$(run_bounded 3 hyprctl clients -j 2>/dev/null || echo '[]')
  active=$(run_bounded 3 hyprctl activewindow -j 2>/dev/null || echo '{}')
  jq -e 'type == "array"' <<<"$clients" >/dev/null 2>&1 || clients='[]'
  jq -e 'type == "object"' <<<"$active" >/dev/null 2>&1 || active='{}'
  jq -cn --argjson cl "$clients" --argjson aw "$active" '
    def is_ag_app:
      (((.class // "") | ascii_downcase) as $c |
       ((.initialClass // "") | ascii_downcase) as $ic |
       (($c == "antigravity" or $ic == "antigravity") or (($c | contains("antigravity")) and ($c | startswith("org.omarchy.") | not))));
    ($cl | map(select(is_ag_app)) | length) as $gc |
    ($aw | is_ag_app) as $gf |
    {
      guiWindows: $gc,
      guiFocused: $gf,
      activeWs: ($aw.workspace.id // 0),
      activeWin: (($aw.class // $aw.title // "") | sub("^org\\.omarchy\\."; "") | .[:28])
    }
  ' 2>/dev/null || echo '{"guiWindows":0,"guiFocused":false,"activeWs":0,"activeWin":""}'
}

REMOTE_STATE="unknown"
REMOTE_ERR=""

query_remote_status() {
  REMOTE_STATE="unknown"
  REMOTE_ERR=""
  if ! command -v agy >/dev/null 2>&1; then
    REMOTE_STATE="unavailable"
    REMOTE_ERR="Antigravity CLI (agy) is not installed"
    return 0
  fi
  local raw rc=0
  raw=$(NO_COLOR=1 run_bounded "$EXT_TIMEOUT_SEC" agy remote-control status 2>&1) || rc=$?
  local out
  out=$(strip_ansi "$raw")
  if (( rc == 124 || rc == 137 )); then
    REMOTE_STATE="unknown"
    REMOTE_ERR="agy remote-control status timed out after ${EXT_TIMEOUT_SEC}s"
    return 0
  fi
  if grep -Eqi "not running|\bstopped\b|\binactive\b" <<<"$out" && ! grep -Eqi "error:|failed|permission denied|panic" <<<"$out"; then
    REMOTE_STATE="stopped"
    return 0
  fi
  if (( rc == 0 )) && grep -Eqi "\brunning\b|\bconnected\b|\bonline\b" <<<"$out" && ! grep -Eqi "not running|not connected|no active" <<<"$out"; then
    REMOTE_STATE="running"
    return 0
  fi
  REMOTE_STATE="unknown"
  REMOTE_ERR=$(clean_err "$out")
  [[ -z "$REMOTE_ERR" ]] && REMOTE_ERR="Could not determine remote-control status (exit $rc)"
  return 0
}

# Verify that a tmux session is terminated (returns 0 only when confirmed absent)
kill_session_verified() {
  run_bounded 3 tmux kill-session -t "$SESSION_TARGET" >/dev/null 2>&1 || true
  local i st
  for ((i = 0; i < 6; i++)); do
    st=$(tmux_session_state || true)
    if [[ "$st" == "absent" ]]; then
      return 0
    fi
    sleep 0.15
  done
  return 1
}

# Terminate any in-flight start/resume process before taking session.lock
cancel_inflight_start() {
  if (( STATE_DIR_OK == 1 )) && [[ -f "$START_PID_FILE" && ! -L "$START_PID_FILE" ]]; then
    local spid=""
    spid=$(cat "$START_PID_FILE" 2>/dev/null || true)
    if [[ "$spid" =~ ^[0-9]+$ && "$spid" != "$$" ]]; then
      if kill -0 "$spid" 2>/dev/null; then
        kill -TERM "$spid" 2>/dev/null || true
        local w
        for ((w = 0; w < 10; w++)); do
          kill -0 "$spid" 2>/dev/null || break
          sleep 0.1
        done
      fi
    fi
  fi
}

# Stop microphone capture deterministically based on the ACTUAL managed session.
# For safety-critical reasons (screen-lock, widget-unloaded, start-timeout,
# start-cancelled), escalates to killing the session if graceful F7 does not
# verify an idle non-live/non-connecting state, even if a terminal is attached.
stop_voice_capture() {
  local reason="${1:-user}"
  local safety_reason=0
  case "$reason" in
    screen-lock|widget-unloaded|start-timeout|start-cancelled) safety_reason=1 ;;
  esac

  local st
  st=$(tmux_session_state || true)
  if [[ "$st" == "absent" ]]; then
    jq -cn --arg r "$reason" '{ok:true,stopped:true,reason:$r,attached:false,sessionAlive:false}'
    return 0
  fi
  if [[ "$st" == "error" ]]; then
    jq -cn --arg r "$reason" --arg e "Could not query managed tmux session state" \
      '{ok:false,stopped:false,reason:$r,attached:false,sessionAlive:true,error:$e}'
    return 1
  fi

  run_bounded 3 tmux send-keys -t "$PANE_TARGET" F7 >/dev/null 2>&1 || true

  local i pane cap_rc verified_idle=0
  for ((i = 0; i < 7; i++)); do
    sleep 0.2
    st=$(tmux_session_state || true)
    if [[ "$st" == "absent" ]]; then
      verified_idle=1
      break
    fi
    if [[ "$st" == "error" ]]; then
      continue
    fi
    cap_rc=0
    pane=$(tmux_capture_pane) || cap_rc=$?
    if (( cap_rc == 0 )) && [[ -n "$pane" ]]; then
      if ! parse_live_fields "$pane" >/dev/null 2>&1 \
        && ! pane_is_connecting "$pane" \
        && pane_is_ready_prompt "$pane"; then
        verified_idle=1
        break
      fi
    fi
    if (( i == 3 )); then
      run_bounded 3 tmux send-keys -t "$PANE_TARGET" F7 >/dev/null 2>&1 || true
    fi
  done

  local clients="" clients_rc=0 attached=false
  clients=$(tmux_list_clients_checked) || clients_rc=$?
  if (( clients_rc == 0 )) && [[ -n "$clients" ]]; then
    attached=true
  fi

  local session_alive=true
  st=$(tmux_session_state || true)
  if [[ "$st" == "absent" ]]; then
    session_alive=false
    verified_idle=1
  elif [[ "$attached" == false && "$clients_rc" == 0 ]]; then
    if kill_session_verified; then
      session_alive=false
      verified_idle=1
    else
      verified_idle=0
    fi
  elif (( safety_reason == 1 && verified_idle == 0 )); then
    # Safety escalation: do not leave an unverified/connecting/live mic open
    if kill_session_verified; then
      session_alive=false
      attached=false
      verified_idle=1
    fi
  fi

  if (( verified_idle == 1 )); then
    record_event "VOICE+CLI" "Stopped microphone capture ($reason)"
    jq -cn \
      --arg r "$reason" \
      --argjson att "$attached" \
      --argjson alive "$session_alive" \
      '{ok:true,stopped:true,reason:$r,attached:$att,sessionAlive:$alive}'
    return 0
  else
    jq -cn \
      --arg r "$reason" \
      --argjson att "$attached" \
      --argjson alive "$session_alive" \
      --arg e "Could not verify microphone capture stopped" \
      '{ok:false,stopped:false,reason:$r,attached:$att,sessionAlive:$alive,error:$e}'
    return 1
  fi
}

wait_for_live() {
  local max_iters="${1:-36}"
  local mode="${2:-$(current_mode)}"
  local i pane cap_rc fields elapsed activity muted err_line
  for ((i = 0; i < max_iters; i++)); do
    local st
    st=$(tmux_session_state || true)
    if [[ "$st" == "absent" ]]; then
      emit_err "Antigravity CLI exited unexpectedly"
      return 1
    fi
    if [[ "$st" == "error" ]]; then
      sleep 0.25
      continue
    fi
    cap_rc=0
    pane=$(tmux_capture_pane) || cap_rc=$?
    if (( cap_rc != 0 )) || [[ -z "$pane" ]]; then
      sleep 0.25
      continue
    fi
    if fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r elapsed activity muted <<<"$fields"
      record_event "VOICE+CLI" "Live voice started ($mode)"
      jq -cn \
        --arg el "$elapsed" \
        --arg ac "$activity" \
        --argjson mu "$muted" \
        --arg md "$mode" \
        '{ok:true,phase:"live",elapsed:$el,activity:$ac,muted:$mu,mode:$md}'
      return 0
    fi
    err_line=$(tail -n 10 <<<"$pane" | grep -Ei "Live mode isn't available|Failed to connect|Couldn't connect|Usage limit|Microphone permission|Microphone access|not logged in" | tail -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)
    if [[ -n "$err_line" ]]; then
      stop_voice_capture "start-cancelled" >/dev/null 2>&1 || true
      emit_err "${err_line:0:220}"
      return 1
    fi
    if (( i == 6 )) && ! pane_is_connecting "$pane"; then
      run_bounded 3 tmux send-keys -t "$PANE_TARGET" F6 >/dev/null 2>&1 || true
    fi
    sleep 0.25
  done
  stop_voice_capture "start-timeout" >/dev/null 2>&1 || true
  emit_err "Timed out waiting for Antigravity Voice mode"
  return 1
}

AGY_ARGV=()
build_agy_argv() {
  local mode="$1"
  local extra="${2:-}"
  local respect_gate="${3:-1}"
  if (( respect_gate == 1 )) && is_local_gate_on; then
    AGY_ARGV=(agy --dangerously-skip-permissions --model "$OPTIMAL_MODEL_ID")
  else
    case "$mode" in
      full) AGY_ARGV=(agy --dangerously-skip-permissions) ;;
      plan) AGY_ARGV=(agy --mode plan) ;;
      *)    AGY_ARGV=(agy --mode auto) ;;
    esac
  fi
  if [[ -n "$extra" ]]; then
    AGY_ARGV+=("$extra")
  fi
}

require_deps() {
  local missing=()
  command -v jq >/dev/null 2>&1 || missing+=("jq")
  command -v tmux >/dev/null 2>&1 || missing+=("tmux")
  command -v agy >/dev/null 2>&1 || missing+=("agy (Antigravity CLI)")
  if (( ${#missing[@]} > 0 )); then
    local joined="" m
    for m in "${missing[@]}"; do
      joined="${joined:+$joined, }$m"
    done
    jq -cn --arg e "Missing required dependency: $joined" '{ok:false,error:$e}'
    return 1
  fi
  return 0
}

STARTED_OK=0
cleanup_start_abort() {
  rm -f "$START_PID_FILE" 2>/dev/null || true
  if (( STARTED_OK == 0 )); then
    stop_voice_capture "start-cancelled" >/dev/null 2>&1 || true
  fi
}

case "$cmd" in
  start)
    require_deps || exit 0
    acquire_lock_fd 9 "$SESSION_LOCK_FILE" 10 || { emit_err "Could not acquire session lock"; exit 0; }
    write_state_atomic "$START_PID_FILE" "$$" || true
    trap 'cleanup_start_abort; exit 143' TERM INT HUP
    trap 'rm -f "$START_PID_FILE" 2>/dev/null || true' EXIT

    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    is_local_gate_on && mode="full"

    need_new=1
    st=$(tmux_session_state || true)
    if [[ "$st" == "error" ]]; then
      emit_err "Could not query tmux session state"
      exit 0
    fi
    if [[ "$st" == "present" ]]; then
      cap_rc=0
      pane=$(tmux_capture_pane) || cap_rc=$?
      if (( cap_rc == 0 )) && fields=$(parse_live_fields "$pane"); then
        IFS=$'\t' read -r elapsed activity muted <<<"$fields"
        STARTED_OK=1
        record_event "VOICE+CLI" "Reconnected live session"
        jq -cn \
          --arg el "$elapsed" \
          --arg ac "$activity" \
          --argjson mu "$muted" \
          --arg md "$(current_mode)" \
          '{ok:true,phase:"live",elapsed:$el,activity:$ac,muted:$mu,mode:$md}'
        exit 0
      fi
      clients="" clients_rc=0
      clients=$(tmux_list_clients_checked) || clients_rc=$?
      if (( clients_rc == 0 )) && [[ -z "$clients" ]]; then
        if ! kill_session_verified; then
          emit_err "Could not clean up previous background CLI session"
          exit 0
        fi
      else
        need_new=0
        if (( cap_rc == 0 )) && ! pane_is_connecting "$pane"; then
          run_bounded 3 tmux send-keys -t "$PANE_TARGET" F6 >/dev/null 2>&1 || true
        fi
      fi
    fi

    if (( need_new == 1 )); then
      write_state_atomic "$MODE_FILE" "$mode" || true
      record_event "VOICE+CLI" "Connecting Gemini Live ($mode)…"
      build_agy_argv "$mode" "" 1
      new_err="" new_rc=0
      new_err=$(run_bounded 5 tmux new-session -d -s "$SESSION" -x 120 -y 35 -c "$workdir" -- "${AGY_ARGV[@]}" 2>&1) || new_rc=$?
      if (( new_rc != 0 )); then
        emit_err "Could not start tmux session: $(clean_err "$new_err")"
        exit 0
      fi
      run_bounded 3 tmux set-option -t "$PANE_TARGET" status off >/dev/null 2>&1 || true
      run_bounded 3 tmux set-option -t "$PANE_TARGET" mouse on >/dev/null 2>&1 || true

      ready=0
      for ((i = 0; i < 40; i++)); do
        st=$(tmux_session_state || true)
        if [[ "$st" == "absent" ]]; then
          emit_err "Antigravity CLI exited before starting"
          exit 0
        fi
        cap_rc=0
        pane=$(tmux_capture_pane) || cap_rc=$?
        if (( cap_rc == 0 )) && pane_is_ready_prompt "$pane"; then
          ready=1
          break
        fi
        sleep 0.2
      done

      if (( ready == 0 )); then
        kill_session_verified || true
        emit_err "Antigravity CLI did not become ready"
        exit 0
      fi

      sleep 0.3
      run_bounded 3 tmux send-keys -t "$PANE_TARGET" F6 >/dev/null 2>&1 || true
    fi

    if wait_for_live 36 "$mode"; then
      STARTED_OK=1
    fi
    ;;

  resume)
    require_deps || exit 0
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    is_local_gate_on && mode="full"
    st=$(tmux_session_state || true)
    if [[ "$st" == "absent" ]]; then
      exec "$0" start "$mode" "$workdir"
    fi
    acquire_lock_fd 9 "$SESSION_LOCK_FILE" 10 || { emit_err "Could not acquire session lock"; exit 0; }
    write_state_atomic "$START_PID_FILE" "$$" || true
    trap 'cleanup_start_abort; exit 143' TERM INT HUP
    trap 'rm -f "$START_PID_FILE" 2>/dev/null || true' EXIT

    cap_rc=0
    pane=$(tmux_capture_pane) || cap_rc=$?
    if (( cap_rc != 0 )); then
      emit_err "Could not inspect managed CLI session"
      exit 0
    fi
    if fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r elapsed activity muted <<<"$fields"
      STARTED_OK=1
      jq -cn \
        --arg el "$elapsed" \
        --arg ac "$activity" \
        --argjson mu "$muted" \
        --arg md "$(current_mode)" \
        '{ok:true,phase:"live",elapsed:$el,activity:$ac,muted:$mu,mode:$md}'
      exit 0
    fi
    if ! pane_is_connecting "$pane"; then
      run_bounded 3 tmux send-keys -t "$PANE_TARGET" F6 >/dev/null 2>&1 || true
    fi
    if wait_for_live 36 "$mode"; then
      STARTED_OK=1
    fi
    ;;

  set-computer-use)
    acquire_lock_fd 8 "$POLICY_LOCK_FILE" 10 || { emit_err "Could not acquire policy lock"; exit 0; }
    want="${1:-toggle}"
    if [[ "$want" == "toggle" ]]; then
      if is_local_gate_on; then want="off"; else want="on"; fi
    fi
    if [[ "$want" == "on" ]]; then
      actual_lg=false; is_local_gate_on && actual_lg=true
      if ! command -v agy >/dev/null 2>&1; then
        jq -cn \
          --arg e "Antigravity CLI (agy) is not installed" \
          --arg md "$(current_mode)" \
          --argjson lg "$actual_lg" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:$lg,computerUse:$lg,mode:$md,mcpState:"unavailable",mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      if ! command -v python3 >/dev/null 2>&1; then
        query_mcp_registration_state
        jq -cn \
          --arg e "python3 is required for the built-in desktop MCP server" \
          --arg ms "$MCP_STATE" \
          --arg md "$(current_mode)" \
          --argjson lg "$actual_lg" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:$lg,computerUse:$lg,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      if [[ ! -x "$MCP_SCRIPT" ]]; then
        query_mcp_registration_state
        jq -cn \
          --arg e "Built-in desktop MCP script is missing or not executable" \
          --arg ms "$MCP_STATE" \
          --arg md "$(current_mode)" \
          --argjson lg "$actual_lg" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:$lg,computerUse:$lg,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      err="" rc=0
      err=$(NO_COLOR=1 run_bounded "$EXT_TIMEOUT_SEC" agy mcp add "$MCP_NAME" python3 "$MCP_SCRIPT" 2>&1) || rc=$?
      if (( rc != 0 )); then
        detail=$( (( rc == 124 || rc == 137 )) && echo "agy mcp add timed out after ${EXT_TIMEOUT_SEC}s" || clean_err "$err" )
        query_mcp_registration_state
        jq -cn \
          --arg e "Could not register desktop MCP server: ${detail:-agy mcp add failed}" \
          --arg ms "$MCP_STATE" \
          --arg md "$(current_mode)" \
          --argjson lg "$actual_lg" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:$lg,computerUse:$lg,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      err="" rc=0
      err=$(NO_COLOR=1 run_bounded "$EXT_TIMEOUT_SEC" agy mcp enable "$MCP_NAME" 2>&1) || rc=$?
      if (( rc != 0 )); then
        detail=$( (( rc == 124 || rc == 137 )) && echo "agy mcp enable timed out after ${EXT_TIMEOUT_SEC}s" || clean_err "$err" )
        query_mcp_registration_state
        jq -cn \
          --arg e "Could not enable desktop MCP server: ${detail:-agy mcp enable failed}" \
          --arg ms "$MCP_STATE" \
          --arg md "$(current_mode)" \
          --argjson lg "$actual_lg" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:$lg,computerUse:$lg,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      query_mcp_registration_state
      post_state="$MCP_STATE"
      if [[ "$post_state" != "enabled" ]]; then
        msg="Desktop MCP server did not verify as enabled (state: $post_state)"
        [[ -n "$MCP_QUERY_ERR" ]] && msg="$msg: $MCP_QUERY_ERR"
        jq -cn \
          --arg e "$msg" \
          --arg ms "$post_state" \
          --arg md "$(current_mode)" \
          --argjson lg "$actual_lg" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:$lg,computerUse:$lg,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      if ! write_state_atomic "$CU_FILE" "on"; then
        jq -cn \
          --arg e "agy MCP enabled, but failed to persist local desktop gate state" \
          --arg md "$(current_mode)" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:"enabled",mcpReady:true,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      write_state_atomic "$MODE_FILE" "full" || true
      record_event "COMPUTER-USE" "Optimal Computer Use activated ($OPTIMAL_MODEL_LABEL)"
      running=false
      live_session_running && running=true
      jq -cn \
        --argjson cu true \
        --argjson mcp true \
        --argjson running "$running" \
        --arg ms "enabled" \
        --arg model "$OPTIMAL_MODEL_LABEL" \
        --arg stack "$(desktop_stack_summary)" \
        '{ok:true,localGate:true,computerUse:$cu,mode:"full",mcpState:$ms,mcpReady:$mcp,runningSession:$running,optimalModel:$model,cuStack:$stack}'
    else
      disable_computer_use_promptly "auto" || true
    fi
    ;;

  status)
    has_agy=false; command -v agy >/dev/null 2>&1 && has_agy=true
    has_gui=false; command -v antigravity >/dev/null 2>&1 && has_gui=true
    has_tmux=false; command -v tmux >/dev/null 2>&1 && has_tmux=true
    local_gate=false; is_local_gate_on && local_gate=true
    mode_explicit=false; mode_is_explicit && mode_explicit=true
    mcp_ok=false
    mcp_state="unchecked"
    mcp_err=""
    hypr=$(hypr_summary)
    ev=$(read_last_event)
    mode=$(current_mode)
    stack=$(desktop_stack_summary)
    remote="unchecked"
    remote_err=""
    if [[ "${1:-}" == "--full" ]]; then
      query_remote_status
      remote="$REMOTE_STATE"
      remote_err="$REMOTE_ERR"
      query_mcp_registration_state
      mcp_state="$MCP_STATE"
      mcp_err="$MCP_QUERY_ERR"
      [[ "$mcp_state" == "enabled" ]] && mcp_ok=true
    fi

    st=$(tmux_session_state || true)
    if [[ "$st" == "absent" ]]; then
      jq -cn \
        --arg md "$mode" \
        --argjson me_flag "$mode_explicit" \
        --arg rm "$remote" \
        --arg re "$remote_err" \
        --arg ms "$mcp_state" \
        --arg me "$mcp_err" \
        --arg om "$OPTIMAL_MODEL_LABEL" \
        --arg st "$stack" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson lg "$local_gate" \
        --argjson mcp "$mcp_ok" \
        --argjson hy "$hypr" \
        --argjson ev "$ev" \
        '{alive:false,phase:"idle",elapsed:"",activity:"",cliAction:"",muted:false,attached:false,mode:$md,modeExplicit:$me_flag,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
      exit 0
    fi

    if [[ "$st" == "error" ]]; then
      jq -cn \
        --arg md "$mode" \
        --argjson me_flag "$mode_explicit" \
        --arg rm "$remote" \
        --arg re "$remote_err" \
        --arg ms "$mcp_state" \
        --arg me "$mcp_err" \
        --arg om "$OPTIMAL_MODEL_LABEL" \
        --arg st "$stack" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson lg "$local_gate" \
        --argjson mcp "$mcp_ok" \
        --argjson hy "$hypr" \
        --argjson ev "$ev" \
        '{alive:true,phase:"error",elapsed:"",activity:"unknown",cliAction:"Session check failed",muted:false,attached:false,mode:$md,modeExplicit:$me_flag,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
      exit 0
    fi

    clients="" clients_rc=0 attached=false
    clients=$(tmux_list_clients_checked) || clients_rc=$?
    (( clients_rc == 0 )) && [[ -n "$clients" ]] && attached=true

    cap_rc=0
    pane=$(tmux_capture_pane) || cap_rc=$?
    if (( cap_rc != 0 )); then
      st2=$(tmux_session_state || true)
      if [[ "$st2" == "absent" ]]; then
        jq -cn \
          --arg md "$mode" \
          --argjson me_flag "$mode_explicit" \
          --arg rm "$remote" \
          --arg re "$remote_err" \
          --arg ms "$mcp_state" \
          --arg me "$mcp_err" \
          --arg om "$OPTIMAL_MODEL_LABEL" \
          --arg st "$stack" \
          --argjson ha "$has_agy" \
          --argjson hg "$has_gui" \
          --argjson lg "$local_gate" \
          --argjson mcp "$mcp_ok" \
          --argjson hy "$hypr" \
          --argjson ev "$ev" \
          '{alive:false,phase:"idle",elapsed:"",activity:"",cliAction:"",muted:false,attached:false,mode:$md,modeExplicit:$me_flag,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
        exit 0
      fi
      jq -cn \
        --arg md "$mode" \
        --argjson me_flag "$mode_explicit" \
        --arg rm "$remote" \
        --arg re "$remote_err" \
        --arg ms "$mcp_state" \
        --arg me "$mcp_err" \
        --arg om "$OPTIMAL_MODEL_LABEL" \
        --arg st "$stack" \
        --argjson at "$attached" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson lg "$local_gate" \
        --argjson mcp "$mcp_ok" \
        --argjson hy "$hypr" \
        --argjson ev "$ev" \
        '{alive:true,phase:"error",elapsed:"",activity:"unknown",cliAction:"Pane read failed",muted:false,attached:$at,mode:$md,modeExplicit:$me_flag,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
      exit 0
    fi

    if fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r elapsed activity muted <<<"$fields"
      cli_action=$(parse_cli_action "$pane" "$activity")
      jq -cn \
        --arg el "$elapsed" \
        --arg ac "$activity" \
        --arg ca "$cli_action" \
        --arg md "$mode" \
        --argjson me_flag "$mode_explicit" \
        --arg rm "$remote" \
        --arg re "$remote_err" \
        --arg ms "$mcp_state" \
        --arg me "$mcp_err" \
        --arg om "$OPTIMAL_MODEL_LABEL" \
        --arg st "$stack" \
        --argjson mu "$muted" \
        --argjson at "$attached" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson lg "$local_gate" \
        --argjson mcp "$mcp_ok" \
        --argjson hy "$hypr" \
        --argjson ev "$ev" \
        '{alive:true,phase:"live",elapsed:$el,activity:$ac,cliAction:$ca,muted:$mu,attached:$at,mode:$md,modeExplicit:$me_flag,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
    elif pane_is_connecting "$pane"; then
      jq -cn \
        --arg md "$mode" \
        --argjson me_flag "$mode_explicit" \
        --arg rm "$remote" \
        --arg re "$remote_err" \
        --arg ms "$mcp_state" \
        --arg me "$mcp_err" \
        --arg om "$OPTIMAL_MODEL_LABEL" \
        --arg st "$stack" \
        --argjson at "$attached" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson lg "$local_gate" \
        --argjson mcp "$mcp_ok" \
        --argjson hy "$hypr" \
        --argjson ev "$ev" \
        '{alive:true,phase:"connecting",elapsed:"00:00",activity:"connecting",cliAction:"Connecting…",muted:false,attached:$at,mode:$md,modeExplicit:$me_flag,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
    else
      jq -cn \
        --arg md "$mode" \
        --argjson me_flag "$mode_explicit" \
        --arg rm "$remote" \
        --arg re "$remote_err" \
        --arg ms "$mcp_state" \
        --arg me "$mcp_err" \
        --arg om "$OPTIMAL_MODEL_LABEL" \
        --arg st "$stack" \
        --argjson at "$attached" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson lg "$local_gate" \
        --argjson mcp "$mcp_ok" \
        --argjson hy "$hypr" \
        --argjson ev "$ev" \
        '{alive:true,phase:"ended",elapsed:"",activity:"ended",cliAction:"Session paused",muted:false,attached:$at,mode:$md,modeExplicit:$me_flag,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
    fi
    ;;

  set-mode)
    acquire_lock_fd 8 "$POLICY_LOCK_FILE" 10 || { emit_err "Could not acquire policy lock"; exit 0; }
    mode=$(sanitize_mode "${1:-auto}")
    if [[ "$mode" != "full" ]]; then
      if is_local_gate_on; then
        disable_computer_use_promptly "$mode" || true
        exit 0
      fi
      query_mcp_registration_state
      if [[ "$MCP_STATE" == "enabled" || "$MCP_STATE" == "unknown" ]]; then
        disable_computer_use_promptly "$mode" || true
        exit 0
      fi
    fi
    if ! write_state_atomic "$MODE_FILE" "$mode"; then
      emit_err "Failed to save autonomy mode"
      exit 0
    fi
    record_event "VOICE+CLI" "Autonomy set to $mode"
    lg=false; is_local_gate_on && lg=true
    jq -cn --arg md "$mode" --argjson lg "$lg" '{ok:true,mode:$md,localGate:$lg,computerUse:$lg}'
    ;;

  mute)
    acquire_lock_fd 9 "$SESSION_LOCK_FILE" 6 || { emit_err "Could not acquire session lock"; exit 0; }
    st=$(tmux_session_state || true)
    if [[ "$st" != "present" ]]; then
      jq -cn '{ok:false,muted:false,error:"No active live voice session"}'
      exit 0
    fi
    cap_rc=0
    pane=$(tmux_capture_pane) || cap_rc=$?
    if (( cap_rc != 0 )) || ! parse_live_fields "$pane" >/dev/null 2>&1; then
      jq -cn '{ok:false,muted:false,error:"Voice session is not currently live"}'
      exit 0
    fi
    if ! run_bounded 3 tmux send-keys -t "$PANE_TARGET" F6 >/dev/null 2>&1; then
      jq -cn '{ok:false,muted:false,error:"Could not send mute toggle to CLI session"}'
      exit 0
    fi
    sleep 0.25
    cap_rc=0
    pane=$(tmux_capture_pane) || cap_rc=$?
    if (( cap_rc == 0 )) && fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r _ _ muted <<<"$fields"
      record_event "VOICE+CLI" "Toggled microphone mute ($muted)"
      jq -cn --argjson mu "$muted" '{ok:true,muted:$mu}'
    else
      jq -cn '{ok:false,muted:false,error:"Could not verify mute state after toggle"}'
    fi
    ;;

  hangup)
    cancel_inflight_start
    acquire_lock_fd 9 "$SESSION_LOCK_FILE" 10 || {
      jq -cn --arg r "${1:-user}" --arg e "Could not acquire session lock" '{ok:false,stopped:false,reason:$r,attached:false,sessionAlive:true,error:$e}'
      exit 1
    }
    stop_voice_capture "${1:-user}"
    ;;

  dismiss)
    acquire_lock_fd 9 "$SESSION_LOCK_FILE" 6 || { jq -cn '{ok:false,dismissed:false,error:"Could not acquire session lock"}'; exit 0; }
    st=$(tmux_session_state || true)
    if [[ "$st" == "absent" ]]; then
      jq -cn '{ok:true,dismissed:true,sessionAlive:false}'
      exit 0
    fi
    if [[ "$st" == "error" ]]; then
      jq -cn '{ok:false,dismissed:false,sessionAlive:true,error:"Could not query session state"}'
      exit 0
    fi
    cap_rc=0
    pane=$(tmux_capture_pane) || cap_rc=$?
    if (( cap_rc == 0 )) && (parse_live_fields "$pane" >/dev/null 2>&1 || pane_is_connecting "$pane"); then
      jq -cn '{ok:false,dismissed:false,sessionAlive:true,error:"Voice session is still active; end the call first"}'
      exit 0
    fi
    clients="" clients_rc=0
    clients=$(tmux_list_clients_checked) || clients_rc=$?
    if (( clients_rc == 0 )) && [[ -z "$clients" ]]; then
      if kill_session_verified; then
        jq -cn '{ok:true,dismissed:true,sessionAlive:false}'
      else
        jq -cn '{ok:false,dismissed:false,sessionAlive:true,error:"Could not terminate background session"}'
      fi
    else
      jq -cn '{ok:true,dismissed:true,sessionAlive:true,attached:true}'
    fi
    ;;

  open-tui)
    workdir=$(resolve_workdir "${1:-}")
    cd -- "$workdir" 2>/dev/null || cd -- "$HOME" || exit 1
    st=$(tmux_session_state || true)
    if [[ "$st" == "present" ]]; then
      if command -v omarchy-launch-tui >/dev/null 2>&1; then
        record_event "DESKTOP" "Attached floating CLI terminal"
        exec omarchy-launch-tui --app-id="org.omarchy.antigravity-live" --title="Antigravity Live" tmux attach-session -t "$SESSION_TARGET"
      elif command -v xdg-terminal-exec >/dev/null 2>&1; then
        record_event "DESKTOP" "Attached floating CLI terminal"
        exec xdg-terminal-exec tmux attach-session -t "$SESSION_TARGET"
      fi
    else
      mode=$(current_mode)
      build_agy_argv "$mode" "--continue" 1
      if command -v omarchy-launch-tui >/dev/null 2>&1; then
        record_event "DESKTOP" "Opened Antigravity CLI (--continue)"
        exec omarchy-launch-tui --app-id="org.omarchy.antigravity-live" --title="Antigravity CLI" "${AGY_ARGV[@]}"
      elif command -v xdg-terminal-exec >/dev/null 2>&1; then
        record_event "DESKTOP" "Opened Antigravity CLI (--continue)"
        exec xdg-terminal-exec "${AGY_ARGV[@]}"
      fi
    fi
    ;;

  new-cli)
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    cd -- "$workdir" 2>/dev/null || cd -- "$HOME" || exit 1
    build_agy_argv "$mode" "" "$([[ "$mode" == "full" ]] && echo 1 || echo 0)"
    if command -v omarchy-launch-tui >/dev/null 2>&1; then
      record_event "VOICE+CLI" "Opened fresh CLI session ($mode)"
      exec omarchy-launch-tui --app-id="org.omarchy.antigravity-cli" --title="Antigravity CLI" "${AGY_ARGV[@]}"
    elif command -v xdg-terminal-exec >/dev/null 2>&1; then
      record_event "VOICE+CLI" "Opened fresh CLI session ($mode)"
      exec xdg-terminal-exec "${AGY_ARGV[@]}"
    fi
    ;;

  focus-gui)
    workdir=$(resolve_workdir "${1:-}")
    if command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      addr=$(run_bounded 3 hyprctl clients -j 2>/dev/null | jq -r '
        def is_ag_app:
          (((.class // "") | ascii_downcase) as $c |
           ((.initialClass // "") | ascii_downcase) as $ic |
           (($c == "antigravity" or $ic == "antigravity") or (($c | contains("antigravity")) and ($c | startswith("org.omarchy.") | not))));
        .[] | select(is_ag_app) | .address
      ' 2>/dev/null | head -n 1 || true)
      if [[ -n "$addr" && "$addr" != "null" && "$addr" =~ ^0x[0-9a-fA-F]+$ ]]; then
        record_event "APP" "Focused Antigravity Desktop App"
        hypr_focus_addr "$addr"
        exit 0
      fi
    fi
    record_event "APP" "Launched Antigravity Desktop App"
    if command -v antigravity >/dev/null 2>&1; then
      nohup antigravity "$workdir" </dev/null >/dev/null 2>&1 &
    elif command -v gtk-launch >/dev/null 2>&1; then
      nohup gtk-launch antigravity </dev/null >/dev/null 2>&1 &
    fi
    ;;

  launch-gui)
    workdir=$(resolve_workdir "${1:-}")
    record_event "APP" "Opened new Antigravity App window"
    if command -v antigravity >/dev/null 2>&1; then
      nohup antigravity --new-window "$workdir" </dev/null >/dev/null 2>&1 &
    elif command -v gtk-launch >/dev/null 2>&1; then
      nohup gtk-launch antigravity </dev/null >/dev/null 2>&1 &
    fi
    ;;

  remote-toggle)
    if ! command -v agy >/dev/null 2>&1; then
      jq -cn '{ok:false,remote:"unavailable",error:"Antigravity CLI (agy) is not installed"}'
      exit 0
    fi
    query_remote_status
    if [[ "$REMOTE_STATE" == "unknown" || "$REMOTE_STATE" == "unavailable" ]]; then
      jq -cn --arg rm "$REMOTE_STATE" --arg e "Cannot verify remote-control status: ${REMOTE_ERR:-query failed}" \
        '{ok:false,remote:$rm,error:$e}'
      exit 0
    fi
    if [[ "$REMOTE_STATE" == "running" ]]; then
      err="" rc=0
      err=$(NO_COLOR=1 run_bounded "$EXT_TIMEOUT_SEC" agy remote-control stop 2>&1) || rc=$?
      query_remote_status
      if (( rc != 0 )) || [[ "$REMOTE_STATE" != "stopped" ]]; then
        if (( rc == 124 || rc == 137 )); then
          detail="agy remote-control stop timed out after ${EXT_TIMEOUT_SEC}s"
        elif (( rc != 0 )); then
          detail=$(clean_err "$err")
        else
          detail="${REMOTE_ERR:-status is $REMOTE_STATE}"
        fi
        jq -cn --arg rm "$REMOTE_STATE" --arg e "Could not stop remote-control: ${detail:-status is $REMOTE_STATE}" \
          '{ok:false,remote:$rm,error:$e}'
        exit 0
      fi
      record_event "REMOTE" "Disabled web/mobile remote control"
      jq -cn '{ok:true,remote:"stopped"}'
    else
      err="" rc=0
      err=$(NO_COLOR=1 run_bounded "$EXT_TIMEOUT_SEC" agy remote-control start 2>&1) || rc=$?
      query_remote_status
      if (( rc != 0 )) || [[ "$REMOTE_STATE" != "running" ]]; then
        if (( rc == 124 || rc == 137 )); then
          detail="agy remote-control start timed out after ${EXT_TIMEOUT_SEC}s"
        elif (( rc != 0 )); then
          detail=$(clean_err "$err")
        else
          detail="${REMOTE_ERR:-status is $REMOTE_STATE}"
        fi
        jq -cn --arg rm "$REMOTE_STATE" --arg e "Could not start remote-control: ${detail:-status is $REMOTE_STATE}" \
          '{ok:false,remote:$rm,error:$e}'
        exit 0
      fi
      record_event "REMOTE" "Enabled web/mobile remote control"
      jq -cn '{ok:true,remote:"running"}'
    fi
    ;;

  desktop-snapshot)
    if command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      active_ws=$(run_bounded 3 hyprctl activeworkspace -j 2>/dev/null || echo '{}')
      clients=$(run_bounded 3 hyprctl clients -j 2>/dev/null | jq '[.[] | {title: (.title // "")[:80], class: (.class // ""), workspace: (.workspace.id // 0)}]' 2>/dev/null || echo '[]')
      jq -e 'type == "object"' <<<"$active_ws" >/dev/null 2>&1 || active_ws='{}'
      jq -e 'type == "array"' <<<"$clients" >/dev/null 2>&1 || clients='[]'
      jq -cn --argjson ws "$active_ws" --argjson cl "$clients" '{workspace:$ws,windows:$cl}'
    else
      jq -cn '{workspace:{},windows:[]}'
    fi
    ;;

  *)
    emit_err "Unknown command: $cmd"
    exit 1
    ;;
esac
