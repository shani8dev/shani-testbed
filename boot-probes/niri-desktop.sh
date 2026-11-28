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

shell_ipc() { timeout 10 qs -c shani ipc call shani "$@"; }
state_matches() { shell_ipc state 2>/dev/null | jq -e "$@" >/dev/null 2>&1; }

capture() {
  local file="$shots/tour-$1.png"
  [[ "$1" != desktop ]] || file="$shots/desktop.png"
  sleep "$settle"
  if ! timeout 20 grim "$file" || [[ ! -s "$file" ]]; then
    echo "RESULT niri-$1 FAIL (no Wayland frame)" >&2
    return 1
  fi
  echo "RESULT niri-$1 PASS (Wayland frame)"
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
