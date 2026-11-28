#!/usr/bin/env bash
# Run as root on the debug console of a freshly installed Niri VM.
set -euo pipefail
setup_frame="${1:?missing setup screenshot path}"
desktop_probe="${2:?missing desktop probe script}"
shots="${3:?missing desktop screenshot directory}"
greeter_frame="${4:?missing returning greeter screenshot path}"
user=nirigatetest

diagnose() {
  local result=$?
  if (( result )); then
    journalctl -b -u greetd --no-pager -n 70 || true
    loginctl seat-status seat0 --no-pager || true
  fi
}
trap diagnose EXIT
if id "$user" >/dev/null 2>&1; then
  echo "RESULT niri-first-login FAIL ($user already exists)"
  exit 1
fi

greeter_rt="/run/user/$(id -u greeter)"
greeter_cmd=(runuser -u greeter -- env "XDG_RUNTIME_DIR=$greeter_rt")
setup_ipc() {
  timeout 10 "${greeter_cmd[@]}" env -u DISPLAY "WAYLAND_DISPLAY=$setup_display" \
    XDG_SESSION_TYPE=wayland QT_QPA_PLATFORM=wayland qs -c shani-setup ipc call setup "$@"
}
on_greeter_output() {
  local socket display
  for socket in "$greeter_rt"/niri.wayland-*.sock; do
    [[ -S "$socket" ]] || continue
    display="${socket##*/niri.}"
    setup_display="${display%.*.sock}"
    if timeout 8 "${greeter_cmd[@]}" env "NIRI_SOCKET=$socket" niri msg -j outputs \
      | jq -e 'any(.[]; .logical)' >/dev/null; then
      return 0
    fi
  done
  return 1
}
ready=0
for ((attempt=0; attempt<90; attempt++)); do
  if on_greeter_output && setup_ipc state | jq -e '.page == "welcome"' >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 3
done
if (( ! ready )); then
  echo "RESULT niri-first-login FAIL (setup never drew on a Niri output)"
  exit 1
fi
timeout 20 "${greeter_cmd[@]}" env "WAYLAND_DISPLAY=$setup_display" grim "$setup_frame"
[[ -s "$setup_frame" ]]
echo "RESULT niri-first-setup PASS (Wayland frame)"

for page in keyboard network time account; do
  setup_ipc next
  setup_ipc state | jq -e --arg page "$page" '.page == $page' >/dev/null
done
# Throwaway account in the gate's disposable guest. Setup's IPC uses the same
# validation, account creation, PAM and greetd launch as its Next button.
password="$(head -c 18 /dev/urandom | base64)Aa0!"
setup_ipc set fullname "ShaniOS Gate"
setup_ipc set username "$user"
setup_ipc set password "$password"
setup_ipc set password2 "$password"
unset password
setup_ipc state | jq -e '.problem == ""' >/dev/null
setup_ipc next
setup_ipc state | jq -e '.page == "chronoa"' >/dev/null
setup_ipc next

uid=""
for ((attempt=0; attempt<90; attempt++)); do
  uid="$(id -u "$user" 2>/dev/null || true)"
  if [[ -n "$uid" && -S "/run/user/$uid/bus" ]] \
    && [[ "$(loginctl show-user "$user" -p State --value)" == active ]]; then
    break
  fi
  sleep 3
done
if [[ -z "$uid" || "$(loginctl show-user "$user" -p State --value)" != active ]]; then
  echo "RESULT niri-first-login FAIL (setup did not hand off to a logged-in user)"
  exit 1
fi
install -d -o "$user" "$shots"
as_user=(runuser -u "$user" -- env "XDG_RUNTIME_DIR=/run/user/$uid"
  "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus")
"${as_user[@]}" bash "$desktop_probe" "$shots"
echo "RESULT niri-first-login PASS (greetd started the user desktop)"

user_sockets=("/run/user/$uid"/niri.wayland-*.sock)
[[ -S "${user_sockets[0]}" ]]
"${as_user[@]}" env "NIRI_SOCKET=${user_sockets[0]}" niri msg action quit --skip-confirmation
for ((attempt=0; attempt<90; attempt++)); do
  if pgrep -u greeter -f '^(/usr/bin/)?qs -c shani-greeter( |$)' >/dev/null && on_greeter_output; then
    timeout 20 "${greeter_cmd[@]}" env "WAYLAND_DISPLAY=$setup_display" grim "$greeter_frame"
    [[ -s "$greeter_frame" ]]
    echo "RESULT niri-greeter PASS (login screen returned after logout)"
    exit 0
  fi
  sleep 3
done
echo "RESULT niri-greeter FAIL (login screen did not return after logout)"
exit 1
