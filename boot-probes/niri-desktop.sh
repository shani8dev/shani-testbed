#!/usr/bin/env bash
# Run as the desktop user with the session's runtime directory and bus.
set -euo pipefail
shots="${1:?missing screenshot directory}"
settle="${2:-3}"
extra="${3:-}"
size="${4:-}"

wait_for() {
  local label="$1" attempt; shift
  for ((attempt=0; attempt<${NIRI_DESKTOP_ATTEMPTS:-60}; attempt++)); do
    if "$@"; then return 0; fi
    sleep "${NIRI_DESKTOP_POLL:-2}"
  done
  echo "RESULT $label FAIL (timed out)" >&2
  return 1
}

has_output() {
  local socket display
  for socket in "$XDG_RUNTIME_DIR"/niri.wayland-*.sock; do
    [[ -S "$socket" ]] || continue
    display="${socket##*/niri.}"
    export NIRI_SOCKET="$socket" WAYLAND_DISPLAY="${display%.*.sock}"
    if timeout 5 niri msg -j outputs | jq -e --arg size "$size" \
      'any(.[]; .logical and ($size == "" or "\(.logical.width)x\(.logical.height)" == $size))' >/dev/null; then
      return 0
    fi
  done
  return 1
}

# A frame from the VGA text console is not a UI. grim must have painted a
# real Wayland PNG; a console-text file or a truncated PNG cannot stand in
# for a compositor frame (same contract as greeter-screen.sh).
frame_ok() {
  local file="$1" magic bytes
  [[ -s "$file" ]] || return 1
  magic="$(od -An -tx1 -N8 "$file" 2>/dev/null | tr -d ' \n')"
  [[ "$magic" == 89504e470d0a1a0a ]] || return 1
  bytes="$(stat -c %s "$file" 2>/dev/null || echo 0)"
  (( bytes >= 8192 )) || return 1
  return 0
}

shell_ipc() { timeout 10 qs -c shani ipc call shani "$@"; }
# Quickshell can print a locale WARN to stdout before its IPC JSON; feeding
# that straight into jq makes every wait_for time out on a healthy shell.
ipc_json() { awk '/^\{/{seen=1} seen{print}' <<<"$1"; }
state_matches() { ipc_json "$(shell_ipc state 2>/dev/null)" | jq -e "$@" >/dev/null 2>&1; }

capture() {
  local file="$shots/tour-$1.png"
  [[ "$1" != desktop ]] || file="$shots/desktop.png"
  sleep "$settle"
  if ! timeout 20 grim "$file" || ! frame_ok "$file"; then
    echo "RESULT niri-$1 FAIL (no Wayland PNG frame)" >&2
    rm -f "$file"
    return 1
  fi
  echo "RESULT niri-$1 PASS (Wayland PNG, $(stat -c %s "$file") bytes)"
}

open_surface() {
  local name="$1" state="$2"; shift 2
  shell_ipc dismissAll
  shell_ipc "$@"
  wait_for "niri-$name" state_matches "$state"
  capture "$name"
}

wait_for niri-output has_output
export XDG_SESSION_TYPE=wayland QT_QPA_PLATFORM=wayland
unset DISPLAY
wait_for niri-shell state_matches '(.displays // "") | length > 0'
if [[ -n "$extra" ]]; then bash -c "$extra"; fi
shell_ipc dismissAll
capture desktop
open_surface launcher '.launcher == true' openLauncher
open_surface settings '.settingsOpen == true' settings
open_surface layout-switcher '.layoutSwitcher == true' layoutSwitcher

shell_ipc dismissAll
shell_ipc calculatorOpen '6*7'
shell_ipc calculatorEquals
wait_for niri-calculator state_matches '.calculatorShown and (.calculatorDisplay | tostring) == "42"'
capture calculator

shell_ipc dismissAll
work="$(mktemp -d "${HOME}/.testbed-files.XXXXXX")"
shell_ipc filesOpen "$work"
wait_for niri-files-location state_matches --arg folder "$work" '.filesShown and .filesPath == $folder'
shell_ipc filesMakeFolder 'Testbed folder'
wait_for niri-files-folder test -d "$work/Testbed folder"
capture files
shell_ipc filesClose

shell_ipc osk
wait_for niri-osk state_matches '.osk == true and .oskHeight > 0'
shell_ipc oskPage emoji
wait_for niri-osk-emoji state_matches '.oskPage == "emoji" and .emojiGroups > 0'
capture osk-emoji
shell_ipc osk

wait_for niri-chronoa-bridge systemctl --user is-active --quiet shani-chronoa-bridge.service
open_surface chronoa '.chronoaOpen == true and (.chronoa // "offline") != "offline"' openChronoa
shell_ipc dismissAll
