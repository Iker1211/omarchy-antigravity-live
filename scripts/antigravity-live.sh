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
EXT_TIMEOUT_SEC=6

SESSION="omarchy-gemini-live"
STATE_DIR="${XDG_RUNTIME_DIR:-$HOME/.cache}/antigravity-live"
mkdir -p "$STATE_DIR" 2>/dev/null || true
chmod 700 "$STATE_DIR" 2>/dev/null || true
MODE_FILE="$STATE_DIR/mode"
CU_FILE="$STATE_DIR/computer-use"
EVENT_FILE="$STATE_DIR/last-event.json"

cmd="${1:-status}"
shift || true

emit_err() {
  local msg="${1:-Could not start Antigravity Live voice mode}"
  jq -cn --arg e "$msg" '{ok:false,error:$e}'
}

clean_err() {
  tr '\n' ' ' <<<"${1:-}" | sed -e 's/[[:space:]]\+/ /g' -e 's/^ //; s/ $//' | cut -c1-200
}

# Run any external command with a hard wall-clock timeout so stalled tools can
# never wedge revocation or the bar widget.
run_bounded() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=2s "${secs}s" "$@"
  else
    "$@"
  fi
}

write_state_atomic() {
  local target="$1"
  local value="$2"
  local tmp="${target}.tmp.$$"
  if printf '%s\n' "$value" > "$tmp" 2>/dev/null && mv -f "$tmp" "$target" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

record_event() {
  local layer="$1"
  local detail="$2"
  jq -cn --arg l "$layer" --arg d "$detail" --argjson ts "$(date +%s)" \
    '{layer:$l,detail:$d,ts:$ts}' > "$EVENT_FILE" 2>/dev/null || true
}

read_last_event() {
  if [[ -f "$EVENT_FILE" && ! -L "$EVENT_FILE" ]]; then
    cat "$EVENT_FILE" 2>/dev/null || echo '{"layer":"","detail":"","ts":0}'
  else
    echo '{"layer":"","detail":"","ts":0}'
  fi
}

resolve_workdir() {
  local requested="${1:-}"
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

current_mode() {
  if [[ -f "$MODE_FILE" && ! -L "$MODE_FILE" ]]; then
    sanitize_mode "$(cat "$MODE_FILE" 2>/dev/null || true)"
  else
    printf 'auto\n'
  fi
}

is_local_gate_on() {
  [[ -f "$CU_FILE" && ! -L "$CU_FILE" && "$(cat "$CU_FILE" 2>/dev/null || true)" == "on" ]]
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
  local out rc=0
  out=$(run_bounded "$EXT_TIMEOUT_SEC" agy mcp list 2>&1) || rc=$?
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
  line=$(grep -E "(^|[[:space:]])${MCP_NAME}([[:space:]]|$)" <<<"$out" | head -n 1 || true)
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
  command -v tmux >/dev/null 2>&1 && run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null
}

# Promptly disable the local desktop-access gate FIRST (never waiting on external
# commands), then perform bounded external MCP disable + verification, and report
# localGate and mcpState separately so unverified registration is never hidden.
disable_computer_use_promptly() {
  local target_mode="${1:-auto}"

  if ! write_state_atomic "$CU_FILE" "off"; then
    jq -cn \
      --arg e "Failed to write local desktop-access gate state" \
      --arg md "$(current_mode)" \
      --arg model "$OPTIMAL_MODEL_LABEL" \
      --arg stack "$(desktop_stack_summary)" \
      '{ok:false,localGate:true,computerUse:true,mode:$md,mcpState:"unknown",mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
    return 1
  fi
  write_state_atomic "$MODE_FILE" "$target_mode" || true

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
    err=$(run_bounded "$EXT_TIMEOUT_SEC" agy mcp disable "$MCP_NAME" 2>&1) || rc=$?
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
    local out
    out=$(run_bounded 4 hyprctl eval "hl.dispatch(hl.dsp.focus({ window = \"address:${addr}\" }))" 2>&1 || true)
    if grep -qi "error:" <<<"$out"; then
      run_bounded 4 hyprctl dispatch focuswindow "address:${addr}" >/dev/null 2>&1 || true
    fi
  fi
}

parse_live_fields() {
  local pane="$1"
  local line=""
  line=$(grep -F "● Live" <<<"$pane" | tail -n 1 || true)
  if [[ -z "$line" ]]; then
    return 1
  fi
  local elapsed="00:00"
  local activity="listening"
  local muted=false
  if [[ "$line" =~ ●[[:space:]]*Live[[:space:]]+([0-9:]+)[[:space:]]*·[[:space:]]*([^·]+) ]]; then
    elapsed="${BASH_REMATCH[1]}"
    activity="${BASH_REMATCH[2]}"
    activity=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"$activity")
  fi
  if [[ "${line,,}" =~ muted|unmute ]]; then
    muted=true
  fi
  printf '%s\t%s\t%s\n' "$elapsed" "$activity" "$muted"
  return 0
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
  local out rc=0
  out=$(run_bounded "$EXT_TIMEOUT_SEC" agy remote-control status 2>&1) || rc=$?
  if (( rc == 124 || rc == 137 )); then
    REMOTE_STATE="unknown"
    REMOTE_ERR="agy remote-control status timed out after ${EXT_TIMEOUT_SEC}s"
    return 0
  fi
  if grep -Eqi "not running|stopped|inactive|offline" <<<"$out"; then
    REMOTE_STATE="stopped"
    return 0
  fi
  if (( rc == 0 )) && grep -Eqi "running|connected|active|online" <<<"$out"; then
    REMOTE_STATE="running"
    return 0
  fi
  REMOTE_STATE="unknown"
  REMOTE_ERR=$(clean_err "$out")
  [[ -z "$REMOTE_ERR" ]] && REMOTE_ERR="Could not determine remote-control status (exit $rc)"
  return 0
}

wait_for_live() {
  local max_iters="${1:-48}"
  local mode="${2:-$(current_mode)}"
  local i pane fields elapsed activity muted err_line attached
  for ((i = 0; i < max_iters; i++)); do
    if ! run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      emit_err "Antigravity CLI exited unexpectedly"
      return 1
    fi
    pane=$(run_bounded 3 tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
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
    err_line=$(grep -Ei "Live mode isn't available|Failed to connect|Couldn't connect|Usage limit|Microphone|not logged in|authenticate" <<<"$pane" | tail -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)
    if [[ -n "$err_line" ]]; then
      attached=$(run_bounded 3 tmux list-clients -t "$SESSION" 2>/dev/null || true)
      [[ -z "$attached" ]] && run_bounded 3 tmux kill-session -t "$SESSION" 2>/dev/null || true
      emit_err "${err_line:0:220}"
      return 1
    fi
    if (( i == 6 )) && ! grep -qi "Connecting" <<<"$pane"; then
      run_bounded 3 tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1 || true
    fi
    sleep 0.25
  done
  attached=$(run_bounded 3 tmux list-clients -t "$SESSION" 2>/dev/null || true)
  [[ -z "$attached" ]] && run_bounded 3 tmux kill-session -t "$SESSION" 2>/dev/null || true
  emit_err "Timed out waiting for Antigravity Voice mode"
  return 1
}

# Build safe argv array in AGY_ARGV (no bash -lc string interpolation)
AGY_ARGV=()
build_agy_argv() {
  local mode="$1"
  local extra="${2:-}"
  if is_local_gate_on; then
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
    local joined
    joined=$(IFS=', '; echo "${missing[*]}")
    printf '{"ok":false,"error":"Missing required dependency: %s"}\n' "$joined"
    return 1
  fi
  return 0
}

# Stop microphone capture deterministically (sends F7, verifies live mode ended,
# and tears down any unattached headless session; if an unattached session still
# reports live capture, kills the session so no background mic survives).
stop_voice_capture() {
  local reason="${1:-user}"
  if ! command -v tmux >/dev/null 2>&1 || ! run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
    jq -cn --arg r "$reason" '{ok:true,stopped:true,reason:$r,attached:false}'
    return 0
  fi
  run_bounded 3 tmux send-keys -t "$SESSION" F7 >/dev/null 2>&1 || true
  local i pane still_live=true
  for ((i = 0; i < 8; i++)); do
    sleep 0.2
    if ! run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      still_live=false
      break
    fi
    pane=$(run_bounded 3 tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
    if ! parse_live_fields "$pane" >/dev/null 2>&1; then
      still_live=false
      break
    fi
    if (( i == 3 )); then
      run_bounded 3 tmux send-keys -t "$SESSION" F7 >/dev/null 2>&1 || true
    fi
  done

  local attached=""
  attached=$(run_bounded 3 tmux list-clients -t "$SESSION" 2>/dev/null || true)
  if [[ -z "$attached" ]]; then
    run_bounded 3 tmux kill-session -t "$SESSION" 2>/dev/null || true
    still_live=false
  fi
  record_event "VOICE+CLI" "Stopped microphone capture ($reason)"
  jq -cn \
    --arg r "$reason" \
    --argjson stopped "$([[ "$still_live" == false ]] && echo true || echo false)" \
    --argjson att "$([[ -n "$attached" ]] && echo true || echo false)" \
    '{ok:$stopped,stopped:$stopped,reason:$r,attached:$att}'
}

case "$cmd" in
  start)
    require_deps || exit 0
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    is_local_gate_on && mode="full"
    write_state_atomic "$MODE_FILE" "$mode" || true
    record_event "VOICE+CLI" "Connecting Gemini Live ($mode)…"

    need_new=1
    if run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      pane=$(run_bounded 3 tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
      if fields=$(parse_live_fields "$pane"); then
        IFS=$'\t' read -r elapsed activity muted <<<"$fields"
        record_event "VOICE+CLI" "Reconnected live session"
        jq -cn \
          --arg el "$elapsed" \
          --arg ac "$activity" \
          --argjson mu "$muted" \
          --arg md "$mode" \
          '{ok:true,phase:"live",elapsed:$el,activity:$ac,muted:$mu,mode:$md}'
        exit 0
      fi
      attached=$(run_bounded 3 tmux list-clients -t "$SESSION" 2>/dev/null || true)
      if [[ -z "$attached" ]]; then
        run_bounded 3 tmux kill-session -t "$SESSION" 2>/dev/null || true
      else
        need_new=0
        run_bounded 3 tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1 || true
      fi
    fi

    if (( need_new == 1 )); then
      build_agy_argv "$mode"
      run_bounded 5 tmux new-session -d -s "$SESSION" -x 120 -y 35 -c "$workdir" -- "${AGY_ARGV[@]}" >/dev/null 2>&1
      run_bounded 3 tmux set-option -t "$SESSION" status off >/dev/null 2>&1 || true
      run_bounded 3 tmux set-option -t "$SESSION" mouse on >/dev/null 2>&1 || true

      ready=0
      for ((i = 0; i < 60; i++)); do
        if ! run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
          emit_err "Antigravity CLI exited before starting"
          exit 0
        fi
        pane=$(run_bounded 3 tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
        if grep -Fq '? for shortcuts' <<<"$pane" && grep -Eq 'Auto mode|Plan mode|Gemini|auto ·|Accept|Orchestrator' <<<"$pane"; then
          ready=1
          break
        fi
        sleep 0.2
      done

      if (( ready == 0 )); then
        run_bounded 3 tmux kill-session -t "$SESSION" 2>/dev/null || true
        emit_err "Antigravity CLI did not become ready"
        exit 0
      fi

      sleep 0.3
      run_bounded 3 tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1 || true
    fi

    wait_for_live 48 "$mode" || true
    ;;

  resume)
    require_deps || exit 0
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    if ! run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      exec "$0" start "$mode" "$workdir"
    fi
    pane=$(run_bounded 3 tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
    if fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r elapsed activity muted <<<"$fields"
      jq -cn \
        --arg el "$elapsed" \
        --arg ac "$activity" \
        --argjson mu "$muted" \
        --arg md "$mode" \
        '{ok:true,phase:"live",elapsed:$el,activity:$ac,muted:$mu,mode:$md}'
      exit 0
    fi
    run_bounded 3 tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1 || true
    wait_for_live 40 "$mode" || true
    ;;

  set-computer-use)
    want="${1:-toggle}"
    if [[ "$want" == "toggle" ]]; then
      if is_local_gate_on; then want="off"; else want="on"; fi
    fi
    if [[ "$want" == "on" ]]; then
      if ! command -v agy >/dev/null 2>&1; then
        jq -cn \
          --arg e "Antigravity CLI (agy) is not installed" \
          --arg md "$(current_mode)" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:"unavailable",mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      if [[ ! -x "$MCP_SCRIPT" ]]; then
        query_mcp_registration_state
        jq -cn \
          --arg e "Built-in desktop MCP script is missing or not executable" \
          --arg ms "$MCP_STATE" \
          --arg md "$(current_mode)" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      err="" rc=0
      err=$(run_bounded "$EXT_TIMEOUT_SEC" agy mcp add "$MCP_NAME" python3 "$MCP_SCRIPT" 2>&1) || rc=$?
      if (( rc != 0 )); then
        detail=$( (( rc == 124 || rc == 137 )) && echo "agy mcp add timed out after ${EXT_TIMEOUT_SEC}s" || clean_err "$err" )
        query_mcp_registration_state
        jq -cn \
          --arg e "Could not register desktop MCP server: ${detail:-agy mcp add failed}" \
          --arg ms "$MCP_STATE" \
          --arg md "$(current_mode)" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      err="" rc=0
      err=$(run_bounded "$EXT_TIMEOUT_SEC" agy mcp enable "$MCP_NAME" 2>&1) || rc=$?
      if (( rc != 0 )); then
        detail=$( (( rc == 124 || rc == 137 )) && echo "agy mcp enable timed out after ${EXT_TIMEOUT_SEC}s" || clean_err "$err" )
        query_mcp_registration_state
        jq -cn \
          --arg e "Could not enable desktop MCP server: ${detail:-agy mcp enable failed}" \
          --arg ms "$MCP_STATE" \
          --arg md "$(current_mode)" \
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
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
          --arg model "$OPTIMAL_MODEL_LABEL" \
          --arg stack "$(desktop_stack_summary)" \
          '{ok:false,localGate:false,computerUse:false,mode:$md,mcpState:$ms,mcpReady:false,optimalModel:$model,cuStack:$stack,error:$e}'
        exit 0
      fi
      write_state_atomic "$CU_FILE" "on" || true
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

    if ! $has_tmux || ! run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      jq -cn \
        --arg md "$mode" \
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
        '{alive:false,phase:"idle",elapsed:"",activity:"",cliAction:"",muted:false,attached:false,mode:$md,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
      exit 0
    fi

    attached=false
    [[ -n "$(run_bounded 3 tmux list-clients -t "$SESSION" 2>/dev/null || true)" ]] && attached=true
    pane=$(run_bounded 3 tmux capture-pane -pt "$SESSION" 2>/dev/null || true)

    if fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r elapsed activity muted <<<"$fields"
      cli_action=$(parse_cli_action "$pane" "$activity")
      jq -cn \
        --arg el "$elapsed" \
        --arg ac "$activity" \
        --arg ca "$cli_action" \
        --arg md "$mode" \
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
        '{alive:true,phase:"live",elapsed:$el,activity:$ac,cliAction:$ca,muted:$mu,attached:$at,mode:$md,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
    elif tail -n 10 <<<"$pane" | grep -qi "Connecting"; then
      jq -cn \
        --arg md "$mode" \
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
        '{alive:true,phase:"connecting",elapsed:"00:00",activity:"connecting",cliAction:"Connecting…",muted:false,attached:$at,mode:$md,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
    else
      jq -cn \
        --arg md "$mode" \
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
        '{alive:true,phase:"ended",elapsed:"",activity:"ended",cliAction:"Session paused",muted:false,attached:$at,mode:$md,localGate:$lg,computerUse:$lg,mcpState:$ms,mcpError:$me,mcpReady:$mcp,optimalModel:$om,cuStack:$st,hasAgy:$ha,hasGui:$hg,guiWindows:$hy.guiWindows,guiFocused:$hy.guiFocused,activeWs:$hy.activeWs,activeWin:$hy.activeWin,remote:$rm,remoteError:$re,lastLayer:$ev.layer,lastAction:$ev.detail}'
    fi
    ;;

  set-mode)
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
    write_state_atomic "$MODE_FILE" "$mode" || true
    record_event "VOICE+CLI" "Autonomy set to $mode"
    jq -cn --arg md "$mode" --argjson lg "$(is_local_gate_on && echo true || echo false)" '{ok:true,mode:$md,localGate:$lg,computerUse:$lg}'
    ;;

  mute)
    if command -v tmux >/dev/null 2>&1 && run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      run_bounded 3 tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1 || true
      record_event "VOICE+CLI" "Toggled microphone mute"
    fi
    ;;

  hangup)
    stop_voice_capture "${1:-user}"
    ;;

  dismiss)
    if command -v tmux >/dev/null 2>&1 && run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      if [[ -z "$(run_bounded 3 tmux list-clients -t "$SESSION" 2>/dev/null || true)" ]]; then
        run_bounded 3 tmux kill-session -t "$SESSION" 2>/dev/null || true
      fi
    fi
    ;;

  open-tui)
    workdir=$(resolve_workdir "${1:-}")
    record_event "DESKTOP" "Attached floating CLI terminal"
    if command -v tmux >/dev/null 2>&1 && run_bounded 3 tmux has-session -t "$SESSION" 2>/dev/null; then
      if command -v omarchy-launch-tui >/dev/null 2>&1; then
        exec omarchy-launch-tui --app-id="org.omarchy.antigravity-live" --title="Antigravity Live" tmux attach-session -t "$SESSION"
      else
        exec xdg-terminal-exec tmux attach-session -t "$SESSION"
      fi
    else
      mode=$(current_mode)
      build_agy_argv "$mode" "--continue"
      cd "$workdir"
      if command -v omarchy-launch-tui >/dev/null 2>&1; then
        exec omarchy-launch-tui --app-id="org.omarchy.antigravity-live" --title="Antigravity CLI" "${AGY_ARGV[@]}"
      else
        exec xdg-terminal-exec "${AGY_ARGV[@]}"
      fi
    fi
    ;;

  new-cli)
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    build_agy_argv "$mode"
    record_event "VOICE+CLI" "Opened fresh CLI session"
    cd "$workdir"
    if command -v omarchy-launch-tui >/dev/null 2>&1; then
      exec omarchy-launch-tui --app-id="org.omarchy.antigravity-cli" --title="Antigravity CLI" "${AGY_ARGV[@]}"
    else
      exec xdg-terminal-exec "${AGY_ARGV[@]}"
    fi
    ;;

  focus-gui)
    workdir=$(resolve_workdir "${1:-}")
    if command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      addr=$(run_bounded 3 hyprctl clients -j 2>/dev/null | jq -r '.[] | select((((.class // "") | ascii_downcase) == "antigravity") or (((.initialClass // "") | ascii_downcase) == "antigravity")) | .address' | head -n 1)
      if [[ -n "$addr" && "$addr" != "null" && "$addr" =~ ^0x[0-9a-fA-F]+$ ]]; then
        record_event "APP" "Focused Antigravity Desktop App"
        hypr_focus_addr "$addr"
        exit 0
      fi
    fi
    record_event "APP" "Launched Antigravity Desktop App"
    if command -v antigravity >/dev/null 2>&1; then
      nohup antigravity "$workdir" >/dev/null 2>&1 &
    elif command -v gtk-launch >/dev/null 2>&1; then
      nohup gtk-launch antigravity >/dev/null 2>&1 &
    fi
    ;;

  launch-gui)
    workdir=$(resolve_workdir "${1:-}")
    record_event "APP" "Opened new Antigravity App window"
    if command -v antigravity >/dev/null 2>&1; then
      nohup antigravity --new-window "$workdir" >/dev/null 2>&1 &
    elif command -v gtk-launch >/dev/null 2>&1; then
      nohup gtk-launch antigravity >/dev/null 2>&1 &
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
      err=$(run_bounded "$EXT_TIMEOUT_SEC" agy remote-control stop 2>&1) || rc=$?
      query_remote_status
      if (( rc != 0 )) || [[ "$REMOTE_STATE" != "stopped" ]]; then
        detail=$( (( rc == 124 || rc == 137 )) && echo "agy remote-control stop timed out" || clean_err "$err" )
        jq -cn --arg rm "$REMOTE_STATE" --arg e "Could not stop remote-control: ${detail:-status is $REMOTE_STATE}" \
          '{ok:false,remote:$rm,error:$e}'
        exit 0
      fi
      record_event "REMOTE" "Disabled web/mobile remote control"
      jq -cn '{ok:true,remote:"stopped"}'
    else
      err="" rc=0
      err=$(run_bounded "$EXT_TIMEOUT_SEC" agy remote-control start 2>&1) || rc=$?
      query_remote_status
      if (( rc != 0 )) || [[ "$REMOTE_STATE" != "running" ]]; then
        detail=$( (( rc == 124 || rc == 137 )) && echo "agy remote-control start timed out" || clean_err "$err" )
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
