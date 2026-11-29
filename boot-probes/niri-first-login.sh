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
diagnosed=0
state_rc=""
state_stdout=""
state_stderr=""
last_page=""
state_err_file=""

diagnose() {
  local result=$?
  # A FAIL already printed a labelled, shorter greetd tail in diagnose_block.
  # SKIP keeps the older tail; seat-status stays on every non-zero exit.
  if (( result )) && (( ! diagnosed )); then
    journalctl -b -u greetd --no-pager -n 70 || true
  fi
  if (( result )); then
    loginctl seat-status seat0 --no-pager || true
  fi
  [[ -z "$state_err_file" ]] || rm -f "$state_err_file"
}
trap diagnose EXIT

# The host self-test cannot create /run/user/<uid>; these two roots let it
# put the greeter and user sockets in a temp dir. Real boots use the defaults.
greeter_uid="$(id -u greeter 2>/dev/null || true)"
greeter_rt="${NIRI_GREETER_RUNTIME_ROOT:-/run/user/${greeter_uid:-none}}"
user_rt="${NIRI_USER_RUNTIME_ROOT:-/run/user}"

fail() {
  if (( ! diagnosed )); then
    diagnosed=1
    diagnose_block
  fi
  echo "RESULT niri-first-login FAIL ($1)"
  exit 1
}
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

# `qs ipc call` does not use a guessed name to find the shell: it resolves the
# instance by XDG_RUNTIME_DIR + config path AND the caller's display tag. A
# caller on another display is refused with rc 255 and NO JSON (measured in the
# dev image against the real setup config, Quickshell 0.3.2: with the wrong
# WAYLAND_DISPLAY it prints "No running instances ... Some instances on other
# displays match"). Deriving the display from the niri socket filename made
# `state` return nothing on a live boot, which read as a product failure.
# Read the env of the running setup shell instead: that is the instance we
# must talk to, and its private bus is forwarded with it.
setup_env_file() {
  local pid
  pid="$(pgrep -u greeter -f '^(/usr/bin/)?qs -c shani-setup( |$)' 2>/dev/null | head -1 || true)"
  if [[ -n "$pid" && -r "/proc/$pid/environ" ]]; then
    printf '%s' "/proc/$pid/environ"
    return 0
  fi
  # Host self-test stands in for /proc/<pid>/environ (no greeter process there).
  if [[ -n "${NIRI_SETUP_ENV_FILE:-}" && -r "$NIRI_SETUP_ENV_FILE" ]]; then
    printf '%s' "$NIRI_SETUP_ENV_FILE"
    return 0
  fi
  return 1
}
setup_env_value() { # <key> <nul-separated env file>
  local key="$1" file="$2" line
  # No head/sed pipeline: closing it early writes "Broken pipe" 90 times on
  # the console, once per poll, and buries the real verdict.
  while IFS= read -r -d '' line; do
    if [[ "$line" == "$key="* ]]; then printf '%s' "${line#*=}"; return 0; fi
  done < "$file" 2>/dev/null
  return 0
}
setup_ipc() {
  local file="" bus="" display="" rtdir=""
  file="$(setup_env_file || true)"
  local -a ipc_env=(-u DISPLAY)
  if [[ -n "$file" ]]; then
    bus="$(setup_env_value DBUS_SESSION_BUS_ADDRESS "$file")"
    display="$(setup_env_value WAYLAND_DISPLAY "$file")"
    rtdir="$(setup_env_value XDG_RUNTIME_DIR "$file")"
    [[ -z "$bus" ]] || ipc_env+=("DBUS_SESSION_BUS_ADDRESS=$bus")
    [[ -z "$rtdir" ]] || ipc_env+=("XDG_RUNTIME_DIR=$rtdir")
  fi
  # Quickshell tags an instance with the display it was started on; the CLI
  # must present the same tag. Fall back to the socket-derived display only
  # when no setup process is there to ask.
  [[ -n "$display" ]] || display="$setup_display"
  ipc_env+=("WAYLAND_DISPLAY=$display")
  timeout 10 "${greeter_cmd[@]}" env "${ipc_env[@]}" \
    XDG_SESSION_TYPE=wayland QT_QPA_PLATFORM=wayland qs -c shani-setup ipc call setup "$@"
}

# Quickshell 0.3.2 prints a locale WARN to STDOUT before its IPC JSON
# ("WARN: Detected locale C ... ANSI_X3.4-1968" on a fresh ISO). Piping that
# straight into jq silently yields "no page", which looks exactly like a
# stuck wizard. Keep only the JSON object, from its opening brace onwards.
ipc_json() {
  awk '/^\{/{seen=1} seen{print}' <<<"$1"
}

# Keep the rc and both streams of the exact command the wait loop uses.
# `setup_ipc state | jq -e ...` used to reduce a refused call to "no match",
# which read as a stuck wizard instead of a wrong IPC identity or a dead shell.
diag_state() {
  local out="" rc=0 page=""
  [[ -n "$state_err_file" ]] || state_err_file="$(mktemp /tmp/niri-first-login-state.XXXXXX 2>/dev/null || true)"
  if out="$(setup_ipc state 2>"${state_err_file:-/dev/null}")"; then rc=0; else rc=$?; fi
  state_rc="$rc"
  state_stdout="$(printf '%s\n' "$out" | head -n 3 || true)"
  state_stderr="$(head -n 3 "${state_err_file:-/dev/null}" 2>/dev/null || true)"
  page="$(ipc_json "$out" | jq -r '.page // empty' 2>/dev/null | head -n 1 || true)"
  [[ -n "$page" ]] && last_page="$page"
  [[ "$page" == welcome ]]
}

# Only the FAIL path. RESULT stays the decisive verdict line; every observation
# here is prefixed DIAG so no sentence can be mistaken for a gate verdict.
diagnose_block() {
  local socket out="" pids=""
  echo "--- niri-first-login diagnostics (FAIL)"
  pids="$(pgrep -af 'qs -c shani-setup' 2>/dev/null || true)"
  printf 'DIAG setup-proc: %s\n' "${pids:-none}"
  pids="$(pgrep -af '(^|/)niri( |$)' 2>/dev/null || true)"
  printf 'DIAG niri-proc: %s\n' "${pids:-none}"
  echo 'DIAG greetd-journal (tail):'
  journalctl -b -u greetd --no-pager -n 20 2>&1 | sed 's/^/  /' || true
  for socket in "$greeter_rt"/niri.wayland-*.sock; do
    [[ -S "$socket" ]] || continue
    out="$(timeout 8 "${greeter_cmd[@]}" env "NIRI_SOCKET=$socket" niri msg -j outputs 2>&1 || true)"
    printf 'DIAG niri-outputs (%s): %s\n' "${socket##*/}" "${out:-no JSON}"
  done
  [[ -n "$state_rc" ]] || diag_state || true
  printf 'DIAG state-rc: %s\n' "$state_rc"
  printf 'DIAG state-stdout: %s\n' "${state_stdout:-none}"
  printf 'DIAG state-stderr: %s\n' "${state_stderr:-none}"
  printf 'DIAG last-page: %s\n' "${last_page:-none}"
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
  if record_outputs && diag_state; then
    ready=1
    break
  fi
  sleep 3
done
if (( ! ready )); then
  # A live output with no welcome page is a setup regression, not a SKIP.
  if record_outputs; then
    # Say which failure this is. "No state" from a shell that is not running
    # is a missing product, not a stuck wizard - both FAIL, but the name must
    # send the reader to the right place.
    setup_pid="$(pgrep -u greeter -f '^(/usr/bin/)?qs -c shani-setup( |$)' 2>/dev/null | head -1 || true)"
    [[ -n "$setup_pid" ]] || fail "shani-setup is not running on a live Niri output"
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
  ipc_json "$(setup_ipc state)" | jq -e --arg page "$page" '.page == $page' >/dev/null \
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
ipc_json "$(setup_ipc state)" | jq -e '.problem == ""' >/dev/null || fail "setup rejected the account details"
# Keep the exact `next` call if the wizard refuses to advance: a refused IPC
# identity and a stuck account step look identical from the page alone.
[[ -n "$state_err_file" ]] || state_err_file="$(mktemp /tmp/niri-first-login-state.XXXXXX 2>/dev/null || true)"
: > "${state_err_file:-/dev/null}" 2>/dev/null || true
if next_out="$(setup_ipc next 2>"${state_err_file:-/dev/null}")"; then next_rc=0; else next_rc=$?; fi
next_state="$(ipc_json "$(setup_ipc state)" 2>/dev/null || true)"
# Two valid setup flows exist in images this gate can boot. A shell built
# before 2026-11-22 starts apply from account Next (page stays account, status
# becomes working); newer shells defer apply to the Chronoa page's Start.
if ipc_json "$next_state" | jq -e '.page == "chronoa"' >/dev/null; then
  setup_ipc next                         # the Chronoa page's Start -> finish()
elif ipc_json "$next_state" | jq -e '.page == "account" and .status == "working"' >/dev/null; then
  :                                      # older wizard already started apply
else
  fail "setup did not advance past the account page (next rc=${next_rc}, next stdout=${next_out:-none}, next stderr=$(head -n 2 "${state_err_file:-/dev/null}" 2>/dev/null | tr '\n' ' '), state=${next_state:-none})"
fi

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
# Niri before the 2026-11 update has no --skip-confirmation on `quit`: it
# returns a CLI parse error, which used to abort the probe before the returning
# greeter was checked. Try the modern form, then the plain action; if neither
# works the loop below still fails honestly when no greeter comes back.
if ! "${as_user[@]}" env "NIRI_SOCKET=${user_sockets[0]}" niri msg action quit --skip-confirmation >/dev/null 2>&1; then
  "${as_user[@]}" env "NIRI_SOCKET=${user_sockets[0]}" niri msg action quit >/dev/null 2>&1 || true
fi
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
