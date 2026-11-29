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

# Quickshell reports an unknown IPC invokable as the literal line
# "Function not found." (gate run 46239320107, ISO 20261128 on the 20261031
# base image). Only that literal is a version gap: any other IPC failure is a
# real fault and must FAIL. rc: 0 ok, 2 unsupported function, else failure.
ipc_call() {
  local out rc=0
  out="$(shell_ipc "$@" 2>&1)" || rc=$?
  [[ -z "$out" ]] || printf '%s\n' "$out"
  if grep -qF 'Function not found.' <<<"$out"; then return 2; fi
  return "$rc"
}

skipped=()
skip_surface() { # <surface> <function>
  local reason="this shell predates IPC function '$2' (Function not found.)"
  local marker="$1"
  # The tour judge keys screenshots and .skip markers by tour step name.
  [[ "$1" == osk && "$2" == oskPage ]] && marker=osk-emoji
  printf '%s' "$reason" > "$shots/tour-$marker.skip"
  echo "RESULT niri-$1 SKIP ($reason)"
  skipped+=("$1: $reason")
}

# One command of an optional surface. rc 2 means a SKIP was already reported;
# any other non-zero is a real fault and is reported as FAIL here.
optional_ipc() {
  local surface="$1" fn="$2"; shift 2
  local rc=0
  ipc_call "$fn" "$@" || rc=$?
  if (( rc == 2 )); then
    skip_surface "$surface" "$fn"
  elif (( rc != 0 )); then
    echo "RESULT niri-$surface FAIL (IPC call '$fn' failed, rc=$rc)" >&2
  fi
  return "$rc"
}

# A skipped surface must not stop the checks the older shell still supports.
run_optional() {
  local rc=0
  "$@" || rc=$?
  if (( rc == 2 )); then return 0; fi
  return "$rc"
}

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
  local name="$1" state="$2" rc=0; shift 2
  shell_ipc dismissAll
  shell_ipc "$@" || rc=$?
  if (( rc != 0 )); then
    echo "RESULT niri-$name FAIL (IPC call '$1' failed, rc=$rc)" >&2
    return 1
  fi
  wait_for "niri-$name" state_matches "$state" || return 1
  capture "$name"
}

# Optional surfaces use the same state assertions and screenshots, but an
# unknown IPC function is a SKIP with an explicit reason instead of a timeout.
optional_surface() {
  local name="$1" state="$2"; shift 2
  shell_ipc dismissAll
  optional_ipc "$name" "$@" || return $?
  wait_for "niri-$name" state_matches "$state" || return 1
  capture "$name"
}

calculator_surface() {
  shell_ipc dismissAll
  optional_ipc calculator calculatorOpen '6*7' || return $?
  optional_ipc calculator calculatorEquals || return $?
  wait_for niri-calculator state_matches '.calculatorShown and (.calculatorDisplay | tostring) == "42"' || return 1
  capture calculator
}

files_surface() {
  local work rc=0
  shell_ipc dismissAll
  work="$(mktemp -d "${HOME}/.testbed-files.XXXXXX")"
  optional_ipc files filesOpen "$work" || rc=$?
  if (( rc != 0 )); then
    if (( rc == 2 )); then rm -rf "$work"; fi
    return "$rc"
  fi
  optional_ipc files filesMakeFolder 'Testbed folder' || rc=$?
  (( rc == 0 )) || return "$rc"
  wait_for niri-files-location state_matches --arg folder "$work" '.filesShown and .filesPath == $folder' || return 1
  wait_for niri-files-folder test -d "$work/Testbed folder" || return 1
  capture files || return 1
  shell_ipc filesClose
}

osk_surface() {
  local rc=0
  shell_ipc dismissAll
  optional_ipc osk osk || return $?
  # Older shells can open the keyboard without exposing emoji or its height.
  optional_ipc osk oskPage emoji || rc=$?
  if (( rc != 0 )); then
    shell_ipc osk || return 1
    return "$rc"
  fi
  wait_for niri-osk state_matches '.osk == true and .oskHeight > 0' || return 1
  wait_for niri-osk-emoji state_matches '.oskPage == "emoji" and .emojiGroups > 0' || return 1
  capture osk-emoji || return 1
  shell_ipc osk
}

chronoa_surface() {
  shell_ipc dismissAll
  optional_ipc chronoa openChronoa || return $?
  wait_for niri-chronoa-bridge systemctl --user is-active --quiet shani-chronoa-bridge.service || return 1
  wait_for niri-chronoa state_matches '.chronoaOpen == true and (.chronoa // "offline") != "offline"' || return 1
  capture chronoa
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
run_optional optional_surface layout-switcher '.layoutSwitcher == true' layoutSwitcher
run_optional calculator_surface
run_optional files_surface
run_optional osk_surface
run_optional chronoa_surface

shell_ipc dismissAll
if (( ${#skipped[@]} )); then
  echo "SKIPPED surfaces: ${skipped[*]}"
fi
