#!/usr/bin/env bash
# Host self-test of boot-probes/niri-first-login.sh: no boot, no root, no disk.
#
# The probe is run unmodified with stubbed guest tools. It must say FAIL for a
# broken first boot, SKIP (rc 77) when the guest exposes no Wayland output, and
# never count a console-text file or a truncated PNG as a compositor frame.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
probe="$root/boot-probes/niri-first-login.sh"
[[ -f "$probe" ]] || { echo "FAIL: no $probe" >&2; exit 1; }

pass=0 fail=0
ok() { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail=$((fail + 1)); }
rc_is() { [[ "$1" == "$2" ]] && ok "$3" || no "$3" "expected rc $2, got $1"; }
has() { grep -qF -- "$1" <<<"$OUT"; }

# The FAIL diagnostic contract. Used both on the real probe and on mutants, so
# a missing DIAG line or a live-output fault read as SKIP turns this red.
diag_ok() { # <rc> <out> <last page>
  local rc="$1" out="$2" page="$3" tag
  [[ "$rc" == 1 ]] || return 1
  grep -qF 'RESULT niri-first-login FAIL (setup never reported the welcome page on a live Niri output)' <<<"$out" || return 1
  grep -qF 'RESULT niri-first-login SKIP' <<<"$out" && return 1
  for tag in 'DIAG setup-proc:' 'DIAG niri-proc:' 'DIAG greetd-journal' \
             'DIAG niri-outputs' 'DIAG state-rc:' 'DIAG state-stdout:' \
             'DIAG state-stderr:' 'DIAG last-page:'; do
    grep -qF -- "$tag" <<<"$out" || return 1
  done
  grep -qE '^DIAG state-rc: [0-9]+$' <<<"$out" || return 1
  grep -qE '^DIAG setup-proc: .+' <<<"$out" || return 1
  grep -qE '^DIAG niri-proc: .+' <<<"$out" || return 1
  grep -qF 'stub journal: greetd started' <<<"$out" || return 1
  grep -qF 'logical' <<<"$out" || return 1
  grep -qF 'DIAG state-stdout: {"page":"account"' <<<"$out" || return 1
  grep -qF "DIAG last-page: $page" <<<"$out" || return 1
  return 0
}

T=$(mktemp -d /tmp/niri-first-login-selftest.XXXXXX)
trap 'kill "${server:-}" "${user_server:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T/stubs" "$T/runtime" "$T/user/1000" "$T/home"
sock="$T/runtime/niri.wayland-1.1000.sock"
python3 - "$sock" <<'PY' &
import signal, socket, sys
with socket.socket(socket.AF_UNIX) as s:
    s.bind(sys.argv[1])
    signal.pause()
PY
server=$!
python3 - "$T/user/1000/bus" "$T/user/1000/niri.wayland-1.1000.sock" <<'PY' &
import signal, socket, sys
socks = [socket.socket(socket.AF_UNIX) for _ in sys.argv[1:]]
for s, path in zip(socks, sys.argv[1:]):
    s.bind(path)
signal.pause()
PY
user_server=$!
for ((i=0; i<50; i++)); do
  [[ -S "$sock" && -S "$T/user/1000/bus" && -S "$T/user/1000/niri.wayland-1.1000.sock" ]] && break
  sleep .1
done
[[ -S "$sock" && -S "$T/user/1000/bus" && -S "$T/user/1000/niri.wayland-1.1000.sock" ]] \
  || { echo "FAIL: stub sockets never appeared"; exit 1; }

VALID='{"winit":{"logical":{"width":1280,"height":800}}}'

cat >"$T/stubs/id" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == "-u greeter" ]]; then echo 1000; exit 0; fi
if [[ "$1" == greeter && $# -eq 1 ]]; then echo 'uid=1000(greeter)'; exit 0; fi
if [[ "$1" == "-u" && "$2" == nirigatetest ]]; then
  [[ "${STUB_USER_EXISTS:-0}" == 1 ]] && echo 1000 || exit 1
fi
if [[ "$1" == nirigatetest ]]; then
  [[ "${STUB_USER_EXISTS:-0}" == 1 ]] && echo 'uid=1000(nirigatetest)' || exit 1
fi
exec /usr/bin/id "$@"
STUB
cat >"$T/stubs/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *'is-active --quiet greetd.service'*)  [[ "${STUB_GREETD_INACTIVE:-0}" != 1 ]] ;;
  *'is-active --quiet graphical.target'*) [[ "${STUB_NO_LOGIN_TARGET:-0}" != 1 ]] ;;
  *'--failed'*)
    [[ -z "${STUB_FAILED_UNITS:-}" ]] || printf '%s\n' "$STUB_FAILED_UNITS"
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
cat >"$T/stubs/loginctl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  seat-status) exit 0 ;;
  show-user)   echo "${STUB_USER_STATE:-active}" ;;
  *) exit 0 ;;
esac
STUB
cat >"$T/stubs/journalctl" <<'STUB'
#!/usr/bin/env bash
echo 'stub journal: greetd started'
STUB
cat >"$T/stubs/pgrep" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *'-af'*'qs -c shani-setup'*)
                           [[ "${STUB_NO_SETUP:-0}" != 1 ]] && echo '999 /usr/bin/qs -c shani-setup' ;;
  *'-af'*'niri'*)          [[ "${STUB_NO_NIRI:-0}" != 1 ]] && echo '999 /usr/bin/niri' ;;
  *'-u greeter'*'qs -c shani-setup'*)
                           [[ "${STUB_NO_SETUP:-0}" != 1 ]] && echo 999 ;;
  *'-u greeter'*)          [[ "${STUB_NO_GREETER:-0}" != 1 ]] ;;
  *'-x niri'*)             [[ "${STUB_NO_NIRI:-0}" != 1 ]] ;;
  *'qs -c shani-setup'*)   [[ "${STUB_NO_SETUP:-0}" != 1 ]] ;;
  *) exit 1 ;;
esac
STUB
cat >"$T/stubs/greetd" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat >"$T/stubs/niri" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == *"action quit"* ]]; then
  if [[ -n "${STUB_NIRI_OLD_QUIT:-}" && "$*" == *--skip-confirmation* ]]; then
    echo 'Error: error communicating with niri' >&2
    exit 1
  fi
  exit 0
fi
printf '%s\n' "${STUB_OUTPUTS:?STUB_OUTPUTS not set}"
STUB
cat >"$T/stubs/qs" <<'STUB'
#!/usr/bin/env bash
# Only the setup IPC the probe uses: state / next / set. The state file makes
# the page sequence observable, so a probe that stops early cannot look green.
# Quickshell refuses a caller whose display tag differs from the running
# instance, and the probe forwards the shell's private bus too. The stub
# answers only to the exact environment the running setup process has, so a
# probe that guesses either one from the debug shell gets no JSON and must
# FAIL, not pass by accident.
if [[ -n "${STUB_EXPECT_BUS:-}" && "${DBUS_SESSION_BUS_ADDRESS:-}" != "$STUB_EXPECT_BUS" ]]; then
  echo "stub qs: wrong or missing session bus" >&2; exit 3
fi
if [[ -n "${STUB_EXPECT_DISPLAY:-}" && "${WAYLAND_DISPLAY:-}" != "$STUB_EXPECT_DISPLAY" ]]; then
  echo "stub qs: wrong display ${WAYLAND_DISPLAY:-none}" >&2; exit 4
fi
cmd="${6:-}"   # qs -c shani-setup ipc call setup <cmd> [values...]
state="${STUB_QS_STATE:?}"
case "$cmd" in
  state)
    # Real Quickshell 0.3.2 prints a locale WARN to stdout before its JSON on
    # a fresh ISO. A probe that pipes this straight into jq sees no page.
    [[ -z "${STUB_QS_WARN:-}" ]] || printf '%s\n' 'WARN: Detected locale "C" with character encoding "ANSI_X3.4-1968", which is not UTF-8.'
    if [[ -r "$state" ]]; then cat "$state"; else printf '%s' '{"page":"welcome","problem":""}'; fi ;;
  next)
    page=$(jq -r '.page // "welcome"' "$state" 2>/dev/null || echo welcome)
    if [[ -n "${STUB_QS_NEXT_FAIL:-}" && "$page" == account ]]; then
      echo "stub qs: next refused" >&2; exit 4
    fi
    if [[ -n "${STUB_QS_OLD_FLOW:-}" && "$page" == account ]]; then
      # shani-shell before 9e894a2 (2026-11-22): account Next starts apply
      # directly, so page stays account and status becomes working.
      printf '{"page":"account","status":"working","problem":""}' > "$state"
      exit 0
    fi
    case "$page" in
      welcome)  next=keyboard ;;
      keyboard) next=network ;;
      network)  next=time ;;
      time)     next=account ;;
      account)  next=chronoa ;;
      *)        next=chronoa ;;
    esac
    printf '{"page":"%s","problem":""}' "$next" > "$state" ;;
  set) ;;  # validation is not stubbed; state always reports problem=""
  *) echo "stub qs: unknown command $cmd" >&2; exit 2 ;;
esac
STUB
cat >"$T/stubs/runuser" <<'STUB'
#!/usr/bin/env bash
while [[ "$1" != "--" ]]; do shift; done
shift
exec "$@"
STUB
cat >"$T/stubs/grim" <<'STUB'
#!/usr/bin/env bash
file="$1"
case "${STUB_GRIM_MODE:-png}" in
  png)    { printf '\x89PNG\r\n\x1a\n'; head -c 9000 /dev/zero; } > "$file" ;;
  refuse) echo 'no wl_output' >&2; exit 4 ;;
  text)   printf 'no wl_output\n' > "$file" ;;                 # console text, not a UI
  tiny)   printf '\x89PNG\r\n\x1a\n' > "$file" ;;             # magic but no frame
  empty)  : > "$file" ;;
esac
STUB
cat >"$T/stubs/install" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "-d" ]]; then mkdir -p "${@: -1}"; exit 0; fi
exec /usr/bin/install "$@"
STUB
cat >"$T/stubs/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod 755 "$T/stubs/"*

cat >"$T/desktop-probe" <<'STUB'
#!/usr/bin/env bash
set -e
dir="$1"
{ printf '\x89PNG\r\n\x1a\n'; head -c 9000 /dev/zero; } > "$dir/desktop.png"
echo 'RESULT stub-desktop PASS (desktop frame)'
STUB
chmod 755 "$T/desktop-probe"

bin_for() { # <name> [stub to omit ...]
  local d="$T/bin-$1" f; shift
  mkdir -p "$d"
  cp "$T/stubs/"* "$d/"
  for f in "$@"; do rm -f "$d/$f"; done
  printf '%s' "$d"
}
GOOD="$(bin_for good)"

# Stand in for /proc/<setup pid>/environ. The display deliberately differs
# from the socket-derived `wayland-1`: a probe that guesses from the socket
# instead of reading the running shell's env must not reach the stub.
STUB_BUS='unix:path=/tmp/stub-greeter-bus'
printf 'DBUS_SESSION_BUS_ADDRESS=%s\0WAYLAND_DISPLAY=wayland-9\0XDG_RUNTIME_DIR=%s\0' \
  "$STUB_BUS" "$T/runtime" > "$T/setup-env"
STUB_EXPECT=(STUB_EXPECT_BUS="$STUB_BUS" STUB_EXPECT_DISPLAY=wayland-9
  NIRI_SETUP_ENV_FILE="$T/setup-env")

run_probe() { # <label> <bin> [VAR=value ...]
  local label="$1" bin="$2" state="$T/qs-state-$1" a initial="" env_file="$T/setup-env"; shift 2
  for a in "$@"; do
    [[ "$a" == QS_INITIAL=* ]] && initial="${a#QS_INITIAL=}"
    [[ "$a" == SETUP_ENV_FILE=* ]] && env_file="${a#SETUP_ENV_FILE=}"
  done
  rm -f "$state" "$T/setup.png" "$T/greeter.png"
  rm -rf "$T/shots"; mkdir -p "$T/shots"
  [[ -z "$initial" ]] || printf '%s' "$initial" > "$state"
  OUT="$(env PATH="$bin:/usr/bin:/bin" STUB_QS_STATE="$state" \
    "${STUB_EXPECT[@]}" NIRI_SETUP_ENV_FILE="$env_file" \
    NIRI_GREETER_RUNTIME_ROOT="$T/runtime" NIRI_USER_RUNTIME_ROOT="$T/user" \
    "$@" bash "${PROBE_OVERRIDE:-$probe}" "$T/setup.png" "$T/desktop-probe" "$T/shots" "$T/greeter.png" 2>&1)"
  RC=$?
  echo "--- $label (rc=$RC)"
}

# 1. Positive: live output, setup -> user -> greeter, all frames are real PNGs.
run_probe live-output "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
rc_is "$RC" 0 'a live Niri output completes setup, login and greeter return'
has 'RESULT niri-first-setup PASS (Wayland PNG' && ok 'setup shot is a Wayland PNG' || no 'setup PNG' "$OUT"
has 'RESULT niri-first-login PASS' && ok 'greetd handed off to the desktop user' || no 'login PASS' "$OUT"
has 'RESULT niri-greeter PASS (Wayland PNG' && ok 'returning greeter shot is a Wayland PNG' || no 'greeter PNG' "$OUT"

# Quickshell's locale WARN is not a stuck wizard: the JSON after it is valid.
STUB_QS_WARN=1 run_probe warn-prefix "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
rc_is "$RC" 0 'a WARN-prefixed IPC reply still completes setup'
has 'RESULT niri-first-setup PASS (Wayland PNG' \
  && ok 'the probe parses JSON after the WARN' || no 'WARN prefix' "$OUT"

# A refused Next from the account page must name the IPC failure, not read as
# a stuck wizard. The stub refuses only that call.
STUB_QS_NEXT_FAIL=1 run_probe next-refused "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
rc_is "$RC" 1 'a refused Next from account fails the gate'
has 'setup did not advance past the account page (next rc=4' \
  && ok 'the Next rc and stderr are in the verdict' || no 'Next diagnostics' "$OUT"

# An older but valid setup flow starts apply from account Next. The probe
# must not demand a Chronoa page or send a second next into a running apply.
STUB_QS_OLD_FLOW=1 run_probe old-flow "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
rc_is "$RC" 0 'an older account Next that starts apply still passes the gate'
has 'RESULT niri-first-login PASS' \
  && ok 'the older apply-from-account flow is accepted' || no 'old flow' "$OUT"

# An older niri rejects `quit --skip-confirmation`; the probe must retry the
# plain action and still check the returning greeter.
STUB_NIRI_OLD_QUIT=1 run_probe old-quit "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
rc_is "$RC" 0 'an older niri quit flag still reaches the returning greeter'
has 'RESULT niri-greeter PASS' \
  && ok 'the old quit form still yields a greeter check' || no 'old quit form' "$OUT"

# 2. The failure this probe was written for: product fine, no wl_output.
run_probe no-output "$GOOD" STUB_OUTPUTS='{}' STUB_GRIM_MODE=refuse
rc_is "$RC" 77 'a guest with no Wayland output SKIPs with rc 77'
has 'RESULT niri-first-login SKIP (guest exposes no Wayland output' \
  && ok 'the SKIP names the no-output environment' || no 'SKIP cause' "$OUT"
has 'grim: no wl_output' && ok 'the SKIP quotes grim refusal' || no 'grim reason' "$OUT"
if grep -qE '^RESULT [^ ]+ +PASS' <<<"$OUT"; then no 'unmeasurable boot printed a PASS' "$OUT"
else ok 'an unmeasurable boot prints no PASS'; fi
[[ ! -e "$T/setup.png" ]] && ok 'a SKIP leaves no screenshot to transfer' || no 'SKIP left a frame' 'setup.png exists'

# 3. Real first-boot regressions must FAIL, each naming its own cause.
GREETD_GONE="$(bin_for no-greetd greetd)"
run_probe greetd-absent "$GREETD_GONE" STUB_OUTPUTS='{}' STUB_GRIM_MODE=refuse
rc_is "$RC" 1 'missing greetd is a FAIL, not a SKIP'
has 'greetd-binary-absent' && ok 'missing greetd is named' || no 'greetd cause' "$OUT"

NIRI_GONE="$(bin_for no-niri niri)"
run_probe niri-absent "$NIRI_GONE" STUB_OUTPUTS='{}' STUB_GRIM_MODE=refuse STUB_NO_NIRI=1
rc_is "$RC" 1 'missing niri is a FAIL, not a SKIP'
has 'niri-binary-absent' && ok 'missing niri is named' || no 'niri cause' "$OUT"

QS_GONE="$(bin_for no-qs qs)"
run_probe setup-absent "$QS_GONE" STUB_OUTPUTS='{}' STUB_GRIM_MODE=refuse STUB_NO_SETUP=1
rc_is "$RC" 1 'missing shani-setup is a FAIL, not a SKIP'
has 'shani-setup-not-running' && ok 'missing setup is named' || no 'setup cause' "$OUT"

run_probe setup-absent-live "$QS_GONE" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_NO_SETUP=1
rc_is "$RC" 1 'no setup shell on a live output is a FAIL, not a SKIP'
has 'shani-setup is not running on a live Niri output' \
  && ok 'a missing setup shell is named on a live output' || no 'live setup cause' "$OUT"

run_probe no-login-target "$GOOD" STUB_OUTPUTS='{}' STUB_GRIM_MODE=refuse STUB_NO_LOGIN_TARGET=1
rc_is "$RC" 1 'no login target is a FAIL, not a SKIP'
has 'no-login-target' && ok 'missing login target is named' || no 'login target cause' "$OUT"

run_probe failed-units "$GOOD" STUB_OUTPUTS='{}' STUB_GRIM_MODE=refuse \
  STUB_FAILED_UNITS='● greetd.service - Greeter daemon'
rc_is "$RC" 1 'a failed login unit is a FAIL, not a SKIP'
has 'failed-login-units' && ok 'failed service is named' || no 'failed unit cause' "$OUT"

run_probe setup-stuck "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png \
  QS_INITIAL='{"page":"account","problem":""}'
rc_is "$RC" 1 'setup stuck on a live output is a FAIL'
has 'setup never reported the welcome page on a live Niri output' \
  && ok 'a real setup regression is named' || no 'setup stuck cause' "$OUT"
if diag_ok "$RC" "$OUT" account; then
  ok 'FAIL carries processes, greetd tail, outputs, state rc/streams and page'
else no 'FAIL diagnostics' "$OUT"; fi

# 4. A frame that is not a compositor PNG cannot pass as a UI.
run_probe console-text "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=text
rc_is "$RC" 1 'a console-text file is refused as a screenshot'
has 'setup frame is not a Wayland PNG' && ok 'console text is named as no PNG' || no 'text frame cause' "$OUT"
[[ ! -e "$T/setup.png" ]] && ok 'a refused frame is deleted' || no 'text frame kept' 'setup.png exists'

run_probe tiny-png "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=tiny
rc_is "$RC" 1 'a PNG with no frame bytes is refused'

# 5. IPC identity controls. The stub only answers a caller carrying the
# display and private session bus of the running setup shell. The positive
# case above already proves they are forwarded; these prove the refusal is
# real, so a probe that guessed from the debug shell cannot pass by accident.
WRONG_BUS="$T/wrong-bus-env"
printf 'DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/not-the-shell-bus\0WAYLAND_DISPLAY=wayland-9\0XDG_RUNTIME_DIR=%s\0' \
  "$T/runtime" > "$WRONG_BUS"
run_probe wrong-bus "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png \
  SETUP_ENV_FILE="$WRONG_BUS"
rc_is "$RC" 1 'a caller on the wrong session bus cannot read setup state'
has 'stub qs: wrong or missing session bus' \
  && ok 'the wrong bus is named as the IPC refusal' || no 'wrong bus cause' "$OUT"

WRONG_DISPLAY="$T/wrong-display-env"
printf 'DBUS_SESSION_BUS_ADDRESS=%s\0WAYLAND_DISPLAY=wayland-8\0XDG_RUNTIME_DIR=%s\0' \
  "$STUB_BUS" "$T/runtime" > "$WRONG_DISPLAY"
run_probe wrong-display "$GOOD" STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png \
  SETUP_ENV_FILE="$WRONG_DISPLAY"
rc_is "$RC" 1 'a caller on the wrong display cannot read setup state'
has 'stub qs: wrong display' && ok 'the wrong display is named' || no 'wrong display cause' "$OUT"

# 6. Negative controls. A mutant with the diagnostic call removed must fail
# diag_ok; a mutant that classifies a live-output stuck setup as unmeasurable
# must fail the verdict half of it. Both sed expressions are checked for a
# match, or the control would be a no-op that passes as a rubber stamp.
MUT_NO_DIAG="$T/mut-no-diag"
sed 's/^    diagnose_block$/    :/' "$probe" > "$MUT_NO_DIAG"
(( $(grep -c 'diagnose_block' "$MUT_NO_DIAG") < $(grep -c 'diagnose_block' "$probe") )) \
  && ok 'missing-diagnostic mutant removed the call' \
  || no 'missing-diagnostic mutant matched nothing' 'sed did not change the probe'
PROBE_OVERRIDE="$MUT_NO_DIAG" run_probe mutant-no-diag "$GOOD" \
  STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png QS_INITIAL='{"page":"account","problem":""}'
if diag_ok "$RC" "$OUT" account; then
  no 'a probe with no diagnostics still passes the control' "$OUT"
else ok 'a missing diagnostic FAILs the negative control'; fi

MUT_MISCLASS="$T/mut-misclass"
sed 's/^  if record_outputs; then$/  if false; then/' "$probe" > "$MUT_MISCLASS"
grep -qF '  if false; then' "$MUT_MISCLASS" \
  && ok 'misclassification mutant applied' \
  || no 'misclassification mutant matched nothing' 'sed did not change the probe'
PROBE_OVERRIDE="$MUT_MISCLASS" run_probe mutant-misclass "$GOOD" \
  STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png QS_INITIAL='{"page":"account","problem":""}'
rc_is "$RC" 77 'a misclassified live-output fault reads as SKIP in the mutant'
if diag_ok "$RC" "$OUT" account; then
  no 'a product fault misread as SKIP still passes the control' "$OUT"
else ok 'a misclassified product fault FAILs the negative control'; fi

MUT_NO_JSON_FILTER="$T/mut-no-json-filter"
sed 's/ipc_json "$out" | jq/printf %s "$out" | jq/' "$probe" > "$MUT_NO_JSON_FILTER"
grep -qF 'printf %s "$out" | jq' "$MUT_NO_JSON_FILTER" \
  && ok 'WARN-filter mutant applied' \
  || no 'WARN-filter mutant matched nothing' 'sed did not change the probe'
PROBE_OVERRIDE="$MUT_NO_JSON_FILTER" STUB_QS_WARN=1 run_probe mutant-warn "$GOOD" \
  STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
rc_is "$RC" 1 'a probe that pipes WARN text into jq fails on a live output'
has 'RESULT niri-first-login FAIL' \
  && ok 'the WARN-filter control names the product verdict' || no 'WARN-filter verdict' "$OUT"

MUT_NO_OLD_FLOW="$T/mut-no-old-flow"
sed 's/.page == "account" and .status == "working"/false/' "$probe" > "$MUT_NO_OLD_FLOW"
grep -qF 'false' "$MUT_NO_OLD_FLOW" \
  && ok 'old-flow mutant applied' || no 'old-flow mutant matched nothing' 'sed did not change the probe'
PROBE_OVERRIDE="$MUT_NO_OLD_FLOW" STUB_QS_OLD_FLOW=1 run_probe mutant-old-flow "$GOOD" \
  STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
rc_is "$RC" 1 'a probe that rejects the older flow fails the control'
has 'setup did not advance past the account page' \
  && ok 'the old-flow control names the account page' || no 'old-flow verdict' "$OUT"

MUT_NO_QUIT_FALLBACK="$T/mut-no-quit-fallback"
sed '/niri msg action quit >\/dev\/null 2>&1 || true/d' "$probe" > "$MUT_NO_QUIT_FALLBACK"
(( $(grep -c 'action quit >/dev/null' "$MUT_NO_QUIT_FALLBACK") < $(grep -c 'action quit >/dev/null' "$probe") )) \
  && ok 'quit-fallback mutant removed the retry' \
  || no 'quit-fallback mutant matched nothing' 'sed did not change the probe'
PROBE_OVERRIDE="$MUT_NO_QUIT_FALLBACK" STUB_NIRI_OLD_QUIT=1 run_probe mutant-old-quit "$GOOD" \
  STUB_OUTPUTS="$VALID" STUB_GRIM_MODE=png STUB_USER_EXISTS=1
[[ "$RC" -ne 0 ]] \
  && ok 'a probe without the old quit retry fails the control' \
  || no 'quit fallback control' 'the mutant returned success'

printf '\n%d ok, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
