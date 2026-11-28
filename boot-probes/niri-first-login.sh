#!/usr/bin/env bash
# Run as root on the debug console of a freshly installed Niri VM.
#
# A first boot has two very different ways to produce no screenshot:
#   1. the product is broken - greetd, niri or shani-setup is missing, the
#      login target was not reached, a login unit failed, or setup never
#      reached its welcome page on a live output. That is a FAIL.
#   2. the guest has no usable Wayland output (QEMU std-VGA/TCG, or a DRM
#      connector that niri never turns into a wl_output). The first login is
#      unmeasurable there. That is an explicit SKIP, rc 77.
# The release gate blocks promotion on BOTH: 77 is non-zero, and lib/gate.sh
# names it as a SKIP in the gate log. A SKIP must never be counted as PASS.
set -euo pipefail
setup_frame="${1:?missing setup screenshot path}"
desktop_probe="${2:?missing desktop probe script}"
shots="${3:?missing desktop screenshot directory}"
greeter_frame="${4:?missing returning greeter screenshot path}"
user=nirigatetest
SKIP_RC=77
last_outputs=""
grimmer="grim wrote no frame"
frame_info=""

diagnose() {
  local result=$?
  if (( result )); then
    journalctl -b -u greetd --no-pager -n 70 || true
    loginctl seat-status seat0 --no-pager || true
  fi
}
trap diagnose EXIT

# The host self-test cannot create /run/user/<uid>; these two roots let it
# put the greeter and user sockets in a temp dir. Real boots use the defaults.
greeter_uid="$(id -u greeter 2>/dev/null || true)"
greeter_rt="${NIRI_GREETER_RUNTIME_ROOT:-/run/user/${greeter_uid:-none}}"
user_rt="${NIRI_USER_RUNTIME_ROOT:-/run/user}"

fail() { echo "RESULT niri-first-login FAIL ($1)"; exit 1; }
skip() { echo "RESULT niri-first-login SKIP ($1)"; exit "$SKIP_RC"; }

# A screenshot from the VGA text console is not a compositor frame. grim's
# PNG magic and a real frame's size are the same contract greeter-screen.sh
# uses: a refusal, a text file or a one-pixel PNG cannot become a UI shot.
frame_ok() {
  local file="$1" magic bytes
  [[ -s "$file" ]] || return 1
  magic="$(od -An -tx1 -N8 "$file" 2>/dev/null | tr -d ' \n')"
  [[ "$magic" == 89504e470d0a1a0a ]] || return 1
  bytes="$(stat -c %s "$file" 2>/dev/null || echo 0)"
  (( bytes >= 8192 )) || return 1
  return 0
}

# Anything here is a product/boot failure, not a display limitation.
product_problem() {
  local problems=() failed=""
  id greeter >/dev/null 2>&1 || problems+=(greeter-user-absent)
  command -v greetd >/dev/null 2>&1 || problems+=(greetd-binary-absent)
  command -v niri >/dev/null 2>&1 || problems+=(niri-binary-absent)
  command -v qs >/dev/null 2>&1 || problems+=(qs-binary-absent)
  systemctl is-active --quiet greetd.service 2>/dev/null || problems+=(greetd-not-active)
  systemctl is-active --quiet graphical.target 2>/dev/null || problems+=(no-login-target)
  pgrep -x niri >/dev/null 2>&1 || problems+=(niri-not-running)
  pgrep -f 'qs -c shani-setup' >/dev/null 2>&1 || problems+=(shani-setup-not-running)
  failed="$(systemctl --failed --no-pager --plain 2>/dev/null || true)"
  if grep -Eqi 'greetd|niri|shani-|display-manager' <<<"$failed"; then
    problems+=("failed-login-units: $(grep -Ei 'greetd|niri|shani-|display-manager' <<<"$failed" | tr '\n' ' ')")
  fi
  printf '%s' "${problems[*]-}"
}

# Record the last niri answer, and adopt the display only if niri really
# published a logical output. jq reads a key, never a sentence in the JSON.
record_outputs() {
  local socket display json
  for socket in "$greeter_rt"/niri.wayland-*.sock; do
    [[ -S "$socket" ]] || continue
    display="${socket##*/niri.}"
    display="${display%.*.sock}"
    json="$(timeout 8 "${greeter_cmd[@]}" env "NIRI_SOCKET=$socket" niri msg -j outputs 2>&1 || true)"
    last_outputs="${json:-no JSON}"
    if jq -e 'any(.[]?; .logical)' <<<"$json" >/dev/null 2>&1; then
      setup_display="$display"
      return 0
    fi
  done
  return 1
}

# Ask grim why no frame is available; the reason goes into the SKIP line.
grim_reason() {
  local socket display err
  for socket in "$greeter_rt"/niri.wayland-*.sock; do
    [[ -S "$socket" ]] || continue
    display="${socket##*/niri.}"
    display="${display%.*.sock}"
    err="$(timeout 8 "${greeter_cmd[@]}" env "WAYLAND_DISPLAY=$display" grim "$setup_frame" 2>&1 || true)"
    [[ -n "$err" ]] && grimmer="$(printf '%s' "$err" | head -1)"
    rm -f "$setup_frame"
  done
}

classify_no_output() {
  local problems connector
  problems="$(product_problem)"
  [[ -z "$problems" ]] || fail "first boot is broken (${problems})"
  grim_reason
  connector="$(cat /sys/class/drm/card*-Virtual-*/status 2>/dev/null | head -1 || true)"
  skip "guest exposes no Wayland output (niri msg -j outputs = ${last_outputs:-no socket}; grim: ${grimmer}; connector: ${connector:-none}; greetd, niri and shani-setup are running and no login unit failed)"
}

greeter_cmd=(runuser -u greeter -- env "XDG_RUNTIME_DIR=$greeter_rt")
setup_ipc() {
  timeout 10 "${greeter_cmd[@]}" env -u DISPLAY "WAYLAND_DISPLAY=$setup_display" \
    XDG_SESSION_TYPE=wayland QT_QPA_PLATFORM=wayland qs -c shani-setup ipc call setup "$@"
}

capture_frame() {
  local file="$1" err=""
  rm -f "$file"
  if ! err="$(timeout 20 "${greeter_cmd[@]}" env "WAYLAND_DISPLAY=$setup_display" grim "$file" 2>&1)"; then
    grimmer="$(printf '%s' "$err" | head -1)"
    return 1
  fi
  if ! frame_ok "$file"; then
    grimmer="grim wrote no Wayland PNG ($(printf '%s' "$err" | head -1))"
    rm -f "$file"
    return 1
  fi
  frame_info="$(stat -c %s "$file") bytes from $setup_display"
}

if id "$user" >/dev/null 2>&1; then
  fail "$user already exists"
fi

ready=0
rm -f "$setup_frame"
for ((attempt=0; attempt<90; attempt++)); do
  if record_outputs && setup_ipc state | jq -e '.page == "welcome"' >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 3
done
if (( ! ready )); then
  # A live output with no welcome page is a setup regression, not a SKIP.
  if record_outputs; then
    fail "setup never reported the welcome page on a live Niri output"
  fi
  classify_no_output
fi
capture_frame "$setup_frame" || {
  if ! record_outputs; then classify_no_output; fi
  fail "setup frame is not a Wayland PNG (${grimmer})"
}
echo "RESULT niri-first-setup PASS (Wayland PNG, ${frame_info})"

for page in keyboard network time account; do
  setup_ipc next
  setup_ipc state | jq -e --arg page "$page" '.page == $page' >/dev/null \
    || fail "setup did not advance to ${page}"
done
# Throwaway account in the gate's disposable guest. Setup's IPC uses the same
# validation, account creation, PAM and greetd launch as its Next button.
password="$(head -c 18 /dev/urandom | base64)Aa0!"
setup_ipc set fullname "ShaniOS Gate"
setup_ipc set username "$user"
setup_ipc set password "$password"
setup_ipc set password2 "$password"
unset password
setup_ipc state | jq -e '.problem == ""' >/dev/null || fail "setup rejected the account details"
setup_ipc next
setup_ipc state | jq -e '.page == "chronoa"' >/dev/null || fail "setup did not reach the Chronoa page"
setup_ipc next

uid=""
for ((attempt=0; attempt<90; attempt++)); do
  uid="$(id -u "$user" 2>/dev/null || true)"
  if [[ -n "$uid" && -S "$user_rt/$uid/bus" ]] \
    && [[ "$(loginctl show-user "$user" -p State --value)" == active ]]; then
    break
  fi
  sleep 3
done
if [[ -z "$uid" || "$(loginctl show-user "$user" -p State --value)" != active ]]; then
  fail "setup did not hand off to a logged-in user"
fi
install -d -o "$user" "$shots"
as_user=(runuser -u "$user" -- env "XDG_RUNTIME_DIR=$user_rt/$uid"
  "DBUS_SESSION_BUS_ADDRESS=unix:path=$user_rt/$uid/bus")
"${as_user[@]}" bash "$desktop_probe" "$shots" || fail "user desktop probe failed"
echo "RESULT niri-first-login PASS (greetd started the user desktop)"

user_sockets=("$user_rt/$uid"/niri.wayland-*.sock)
[[ -S "${user_sockets[0]}" ]] || fail "the logged-in user has no Niri socket"
"${as_user[@]}" env "NIRI_SOCKET=${user_sockets[0]}" niri msg action quit --skip-confirmation
for ((attempt=0; attempt<90; attempt++)); do
  if pgrep -u greeter -f '^(/usr/bin/)?qs -c shani-greeter( |$)' >/dev/null && record_outputs; then
    if capture_frame "$greeter_frame"; then
      echo "RESULT niri-greeter PASS (Wayland PNG, ${frame_info})"
      exit 0
    fi
  fi
  sleep 3
done
fail "login screen did not return after logout"
