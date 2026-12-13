#!/usr/bin/env bash
set -uo pipefail

# Antigravity Live — Omarchy shell controller for Antigravity CLI (Gemini Live),
# Antigravity Desktop App / GUI, Remote Control, and Hyprland desktop state.

SESSION="omarchy-gemini-live"
STATE_DIR="${XDG_RUNTIME_DIR:-$HOME/.cache}/antigravity-live"
mkdir -p "$STATE_DIR" 2>/dev/null || true
chmod 700 "$STATE_DIR" 2>/dev/null || true
MODE_FILE="$STATE_DIR/mode"

cmd="${1:-status}"
shift || true

emit_err() {
  local msg="${1:-Could not start Antigravity Live voice mode}"
  jq -cn --arg e "$msg" '{ok:false,error:$e}'
}

resolve_workdir() {
  local requested="${1:-}"
  if [[ -n "$requested" && -d "$requested" ]]; then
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
  if [[ -f "$MODE_FILE" ]]; then
    sanitize_mode "$(cat "$MODE_FILE" 2>/dev/null || true)"
  else
    printf 'auto\n'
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

gui_window_count() {
  if ! command -v hyprctl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    printf '0\n'
    return 0
  fi
  hyprctl clients -j 2>/dev/null | jq '[.[] | select(((.class // "") | ascii_downcase | contains("antigravity")) or ((.initialClass // "") | ascii_downcase | contains("antigravity")))] | length' 2>/dev/null || printf '0\n'
}

remote_status_state() {
  if ! command -v agy >/dev/null 2>&1; then
    printf 'unavailable\n'
    return 0
  fi
  local out
  out=$(agy remote-control status 2>&1 || true)
  if grep -Eqi "running|connected|active|online" <<<"$out" && ! grep -Eqi "not running|stopped|inactive|offline" <<<"$out"; then
    printf 'running\n'
  else
    printf 'stopped\n'
  fi
}

wait_for_live() {
  local max_iters="${1:-48}"
  local mode="${2:-$(current_mode)}"
  local i pane fields elapsed activity muted err_line attached
  for ((i = 0; i < max_iters; i++)); do
    if ! tmux has-session -t "$SESSION" 2>/dev/null; then
      emit_err "Antigravity CLI exited unexpectedly"
      return 1
    fi
    pane=$(tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
    if fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r elapsed activity muted <<<"$fields"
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
      attached=$(tmux list-clients -t "$SESSION" 2>/dev/null || true)
      [[ -z "$attached" ]] && tmux kill-session -t "$SESSION" 2>/dev/null || true
      emit_err "${err_line:0:220}"
      return 1
    fi
    if (( i == 6 )) && ! grep -qi "Connecting" <<<"$pane"; then
      tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1
    fi
    sleep 0.25
  done
  attached=$(tmux list-clients -t "$SESSION" 2>/dev/null || true)
  [[ -z "$attached" ]] && tmux kill-session -t "$SESSION" 2>/dev/null || true
  emit_err "Timed out waiting for Antigravity Voice mode"
  return 1
}

build_agy_cmd() {
  local mode="$1"
  case "$mode" in
    full) printf 'agy --dangerously-skip-permissions\n' ;;
    plan) printf 'agy --mode plan\n' ;;
    *)    printf 'agy --mode auto\n' ;;
  esac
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

case "$cmd" in
  start)
    require_deps || exit 0
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    printf '%s\n' "$mode" > "$MODE_FILE"

    need_new=1
    if tmux has-session -t "$SESSION" 2>/dev/null; then
      pane=$(tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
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
      attached=$(tmux list-clients -t "$SESSION" 2>/dev/null || true)
      if [[ -z "$attached" ]]; then
        tmux kill-session -t "$SESSION" 2>/dev/null || true
      else
        need_new=0
        tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1
      fi
    fi

    if (( need_new == 1 )); then
      launch_cmd=$(build_agy_cmd "$mode")
      tmux new-session -d -s "$SESSION" -x 120 -y 35 -c "$workdir" "$launch_cmd" >/dev/null 2>&1
      tmux set-option -t "$SESSION" status off >/dev/null 2>&1 || true
      tmux set-option -t "$SESSION" mouse on >/dev/null 2>&1 || true

      ready=0
      for ((i = 0; i < 60; i++)); do
        if ! tmux has-session -t "$SESSION" 2>/dev/null; then
          emit_err "Antigravity CLI exited before starting"
          exit 0
        fi
        pane=$(tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
        if grep -Fq '? for shortcuts' <<<"$pane" && grep -Eq 'Auto mode|Plan mode|Gemini|auto ·|Accept' <<<"$pane"; then
          ready=1
          break
        fi
        sleep 0.2
      done

      if (( ready == 0 )); then
        tmux kill-session -t "$SESSION" 2>/dev/null || true
        emit_err "Antigravity CLI did not become ready"
        exit 0
      fi

      sleep 0.3
      tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1
    fi

    wait_for_live 48 "$mode" || true
    ;;

  resume)
    require_deps || exit 0
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    if ! tmux has-session -t "$SESSION" 2>/dev/null; then
      exec "$0" start "$mode" "$workdir"
    fi
    pane=$(tmux capture-pane -pt "$SESSION" 2>/dev/null || true)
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
    tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1
    wait_for_live 40 "$mode" || true
    ;;

  status)
    has_agy=false; command -v agy >/dev/null 2>&1 && has_agy=true
    has_gui=false; command -v antigravity >/dev/null 2>&1 && has_gui=true
    has_tmux=false; command -v tmux >/dev/null 2>&1 && has_tmux=true
    gui_count=$(gui_window_count)
    mode=$(current_mode)
    remote="unknown"
    if [[ "${1:-}" == "--full" ]]; then
      remote=$(remote_status_state)
    fi

    if ! $has_tmux || ! tmux has-session -t "$SESSION" 2>/dev/null; then
      jq -cn \
        --arg md "$mode" \
        --arg rm "$remote" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson gc "${gui_count:-0}" \
        '{alive:false,phase:"idle",elapsed:"",activity:"",muted:false,attached:false,mode:$md,hasAgy:$ha,hasGui:$hg,guiWindows:$gc,remote:$rm}'
      exit 0
    fi

    attached=false
    [[ -n "$(tmux list-clients -t "$SESSION" 2>/dev/null || true)" ]] && attached=true
    pane=$(tmux capture-pane -pt "$SESSION" 2>/dev/null || true)

    if fields=$(parse_live_fields "$pane"); then
      IFS=$'\t' read -r elapsed activity muted <<<"$fields"
      jq -cn \
        --arg el "$elapsed" \
        --arg ac "$activity" \
        --arg md "$mode" \
        --arg rm "$remote" \
        --argjson mu "$muted" \
        --argjson at "$attached" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson gc "${gui_count:-0}" \
        '{alive:true,phase:"live",elapsed:$el,activity:$ac,muted:$mu,attached:$at,mode:$md,hasAgy:$ha,hasGui:$hg,guiWindows:$gc,remote:$rm}'
    elif tail -n 10 <<<"$pane" | grep -qi "Connecting"; then
      jq -cn \
        --arg md "$mode" \
        --arg rm "$remote" \
        --argjson at "$attached" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson gc "${gui_count:-0}" \
        '{alive:true,phase:"connecting",elapsed:"00:00",activity:"connecting",muted:false,attached:$at,mode:$md,hasAgy:$ha,hasGui:$hg,guiWindows:$gc,remote:$rm}'
    else
      jq -cn \
        --arg md "$mode" \
        --arg rm "$remote" \
        --argjson at "$attached" \
        --argjson ha "$has_agy" \
        --argjson hg "$has_gui" \
        --argjson gc "${gui_count:-0}" \
        '{alive:true,phase:"ended",elapsed:"",activity:"ended",muted:false,attached:$at,mode:$md,hasAgy:$ha,hasGui:$hg,guiWindows:$gc,remote:$rm}'
    fi
    ;;

  set-mode)
    mode=$(sanitize_mode "${1:-auto}")
    printf '%s\n' "$mode" > "$MODE_FILE"
    jq -cn --arg md "$mode" '{ok:true,mode:$md}'
    ;;

  mute)
    if command -v tmux >/dev/null 2>&1 && tmux has-session -t "$SESSION" 2>/dev/null; then
      tmux send-keys -t "$SESSION" F6 >/dev/null 2>&1 || true
    fi
    ;;

  hangup)
    if command -v tmux >/dev/null 2>&1 && tmux has-session -t "$SESSION" 2>/dev/null; then
      tmux send-keys -t "$SESSION" F7 >/dev/null 2>&1 || true
      sleep 0.4
      if [[ -z "$(tmux list-clients -t "$SESSION" 2>/dev/null || true)" ]]; then
        tmux kill-session -t "$SESSION" 2>/dev/null || true
      fi
    fi
    ;;

  dismiss)
    if command -v tmux >/dev/null 2>&1 && tmux has-session -t "$SESSION" 2>/dev/null; then
      if [[ -z "$(tmux list-clients -t "$SESSION" 2>/dev/null || true)" ]]; then
        tmux kill-session -t "$SESSION" 2>/dev/null || true
      fi
    fi
    ;;

  open-tui)
    workdir=$(resolve_workdir "${1:-}")
    if command -v tmux >/dev/null 2>&1 && tmux has-session -t "$SESSION" 2>/dev/null; then
      if command -v omarchy-launch-tui >/dev/null 2>&1; then
        exec omarchy-launch-tui --app-id="org.omarchy.antigravity-live" --title="Antigravity Live" tmux attach-session -t "$SESSION"
      else
        exec xdg-terminal-exec tmux attach-session -t "$SESSION"
      fi
    else
      mode=$(current_mode)
      launch_cmd=$(build_agy_cmd "$mode")
      if command -v omarchy-launch-tui >/dev/null 2>&1; then
        cd "$workdir" && exec omarchy-launch-tui --app-id="org.omarchy.antigravity-live" --title="Antigravity CLI" bash -lc "$launch_cmd --continue"
      else
        cd "$workdir" && exec xdg-terminal-exec bash -lc "$launch_cmd --continue"
      fi
    fi
    ;;

  new-cli)
    mode=$(sanitize_mode "${1:-$(current_mode)}")
    workdir=$(resolve_workdir "${2:-}")
    launch_cmd=$(build_agy_cmd "$mode")
    if command -v omarchy-launch-tui >/dev/null 2>&1; then
      cd "$workdir" && exec omarchy-launch-tui --app-id="org.omarchy.antigravity-cli" --title="Antigravity CLI" bash -lc "$launch_cmd"
    else
      cd "$workdir" && exec xdg-terminal-exec bash -lc "$launch_cmd"
    fi
    ;;

  focus-gui)
    workdir=$(resolve_workdir "${1:-}")
    if command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      addr=$(hyprctl clients -j 2>/dev/null | jq -r '.[] | select(((.class // "") | ascii_downcase | contains("antigravity")) or ((.initialClass // "") | ascii_downcase | contains("antigravity"))) | .address' | head -n 1)
      if [[ -n "$addr" && "$addr" != "null" ]]; then
        hyprctl dispatch focuswindow "address:$addr" >/dev/null 2>&1 || true
        exit 0
      fi
    fi
    if command -v antigravity >/dev/null 2>&1; then
      nohup antigravity "$workdir" >/dev/null 2>&1 &
    elif command -v gtk-launch >/dev/null 2>&1; then
      nohup gtk-launch antigravity >/dev/null 2>&1 &
    fi
    ;;

  launch-gui)
    workdir=$(resolve_workdir "${1:-}")
    if command -v antigravity >/dev/null 2>&1; then
      nohup antigravity --new-window "$workdir" >/dev/null 2>&1 &
    elif command -v gtk-launch >/dev/null 2>&1; then
      nohup gtk-launch antigravity >/dev/null 2>&1 &
    fi
    ;;

  remote-toggle)
    if ! command -v agy >/dev/null 2>&1; then
      emit_err "Antigravity CLI (agy) is not installed"
      exit 0
    fi
    state=$(remote_status_state)
    if [[ "$state" == "running" ]]; then
      agy remote-control stop >/dev/null 2>&1 || true
      jq -cn '{ok:true,remote:"stopped"}'
    else
      agy remote-control start >/dev/null 2>&1 || true
      new_state=$(remote_status_state)
      jq -cn --arg rm "$new_state" '{ok:true,remote:$rm}'
    fi
    ;;

  desktop-snapshot)
    if command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      active_ws=$(hyprctl activeworkspace -j 2>/dev/null || echo '{}')
      clients=$(hyprctl clients -j 2>/dev/null | jq '[.[] | {title: (.title // "")[:80], class: (.class // ""), workspace: (.workspace.id // 0)}]' 2>/dev/null || echo '[]')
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
