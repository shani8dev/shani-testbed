#!/usr/bin/env bash
# Exercise the probe's output and screenshot checks with a socket and fake clients.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d)"
trap 'kill "${server:-}" 2>/dev/null || true; rm -rf "$temp"' EXIT
export XDG_RUNTIME_DIR="$temp/runtime" HOME="$temp/home"
export PATH="$temp/bin:$PATH" NIRI_DESKTOP_ATTEMPTS=1 NIRI_DESKTOP_POLL=0
mkdir -p "$XDG_RUNTIME_DIR" "$HOME" "$temp"/{bin,shots}

python3 - "$XDG_RUNTIME_DIR/niri.wayland-1.99.sock" <<'PY' &
import signal
import socket
import sys

with socket.socket(socket.AF_UNIX) as sock:
    sock.bind(sys.argv[1])
    signal.pause()
PY
server=$!
for ((attempt=0; attempt<50; attempt++)); do
  [[ -S "$XDG_RUNTIME_DIR/niri.wayland-1.99.sock" ]] && break
  sleep .1
done

cat >"$temp/bin/niri" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$OUTPUTS"
SH
cat >"$temp/bin/qs" <<'SH'
#!/usr/bin/env bash
printf '%s\n' '{"displays":"winit"}'
SH
cat >"$temp/bin/grim" <<'SH'
#!/usr/bin/env bash
[[ "$WAYLAND_DISPLAY" == wayland-1 ]] || exit 4
case "${FRAME:-}" in
  yes|png) { printf '\x89PNG\r\n\x1a\n'; head -c 9000 /dev/zero; } > "$1" ;;
  text)    printf 'no wl_output\n' > "$1" ;;
  tiny)    printf '\x89PNG\r\n\x1a\n' > "$1" ;;
esac
SH
chmod +x "$temp/bin/"*

reject() {
  local expected="$1" outputs="$2" frame="$3"
  if log=$(OUTPUTS="$outputs" FRAME="$frame" bash "$root/boot-probes/niri-desktop.sh" "$temp/shots" 0 "" 390x844 2>&1); then
    echo "FAIL: accepted $expected"
    exit 1
  fi
  grep -F "$expected" <<<"$log" || { printf '%s\n' "$log"; exit 1; }
}
reject 'niri-output FAIL' '{}' no
reject 'niri-output FAIL' '{"winit":{"logical":{"width":1280,"height":800}}}' no
reject 'niri-desktop FAIL' '{"winit":{"logical":{"width":390,"height":844}}}' no
reject 'niri-desktop FAIL' '{"winit":{"logical":{"width":390,"height":844}}}' text
reject 'niri-desktop FAIL' '{"winit":{"logical":{"width":390,"height":844}}}' tiny
reject 'niri-launcher FAIL' '{"winit":{"logical":{"width":390,"height":844}}}' yes
# Quickshell can print a locale WARN before IPC JSON; a probe that pipes that
# into jq times out on a healthy shell (the ISO gate saw this in 46236644705).
source <(sed -n '/^ipc_json()/,/^}/p' "$root/boot-probes/niri-desktop.sh")
warned=$'WARN: Detected locale "C" with character encoding "ANSI_X3.4-1968", which is not UTF-8.\n{"displays":"winit"}'
[[ "$(ipc_json "$warned" | jq -r .displays)" == winit ]] \
  && echo 'PASS: JSON after a locale WARN is parsed' \
  || { echo 'FAIL: WARN-prefixed IPC JSON was not parsed'; exit 1; }
[[ "$(printf '%s' "$warned" | jq -r .displays 2>/dev/null)" == winit ]] \
  && { echo 'FAIL: the raw WARN still parses as JSON'; exit 1; } \
  || echo 'PASS: negative control - raw WARN is not JSON'

# Version compat: the 20261128 ISO ships the 20261031 shell, whose IPC has no
# layoutSwitcher (gate run 46239320107). An unknown function must SKIP only
# that surface; any other IPC failure must FAIL. Run the REAL probe with a
# mode-aware qs stub — no hand-copied probe logic.
VALID='{"winit":{"logical":{"width":390,"height":844}}}'
OLD_STATE='{"displays":"winit","launcher":true,"settingsOpen":true}'
SKIP_LAYOUT="RESULT niri-layout-switcher SKIP (this shell predates IPC function 'layoutSwitcher' (Function not found.))"
cat >"$temp/bin/qs" <<'SH'
#!/usr/bin/env bash
cmd="${6:-}"   # qs -c shani ipc call shani <cmd> [values...]
case "${QS_MODE:-}" in
  old|old-osk|osk-timeout|fault|rcsame)
    case "$cmd" in
      state) printf '%s\n' "$QS_STATE" ;;
      dismissAll|openLauncher|settings) : ;;
      osk)
        if [[ "$QS_MODE" == old-osk || "$QS_MODE" == osk-timeout ]]; then exit 0; fi
        echo 'Function not found.'; exit 1 ;;
      oskPage)
        if [[ "$QS_MODE" == osk-timeout ]]; then exit 0; fi
        echo 'Function not found.'; exit 1 ;;
      *)
        if [[ "$QS_MODE" == old || "$QS_MODE" == old-osk || "$QS_MODE" == osk-timeout ]]; then
          echo 'Function not found.'; exit 1
        elif [[ "$QS_MODE" == rcsame ]]; then
          echo 'qs: generic IPC error'; exit 1
        fi
        echo "qs: arbitrary IPC failure for $cmd"; exit 3 ;;
    esac ;;
  core-launch|core-state)
    case "$cmd" in
      state)
        if [[ "$QS_MODE" == core-state ]]; then echo 'Function not found.'; exit 1; fi
        if [[ "$QS_MODE" == core-launch ]]; then
          printf '%s\n' '{"displays":"winit","launcher":false,"settingsOpen":true}'
        else
          printf '%s\n' "$QS_STATE"
        fi ;;
      openLauncher)
        if [[ "$QS_MODE" == core-launch ]]; then echo 'Function not found.'; exit 1; fi ;;
    esac ;;
  *) printf '%s\n' '{"displays":"winit"}' ;;
esac
SH
chmod +x "$temp/bin/qs"

fails=0
check() { if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; fails=$((fails + 1)); fi; }
run_probe() { # <probe> <mode>
  local probe="$1" mode="$2"
  rm -f "$temp/shots"/*.png
  QS_MODE="$mode" QS_STATE="$OLD_STATE" OUTPUTS="$VALID" FRAME=yes \
    bash "$probe" "$temp/shots" 0 "" 390x844 >"$temp/probe.log" 2>&1 && RC=0 || RC=$?
  OUT="$(cat "$temp/probe.log")"
}
has() { grep -qF -- "$1" <<<"$OUT"; }
has_fail() { grep -qE 'RESULT niri-[^ ]+ FAIL' <<<"$OUT"; }
skip_line() { # <surface> <function>
  has "RESULT niri-$1 SKIP (this shell predates IPC function '$2' (Function not found.))"
}
arbitrary_fault_red() { # <probe> - a non-Function-not-found IPC error must not SKIP
  run_probe "$1" fault
  [[ $RC -ne 0 ]] && has 'RESULT niri-layout-switcher FAIL' && ! has "$SKIP_LAYOUT"
}

run_probe "$root/boot-probes/niri-desktop.sh" old
check 'old shell: probe exits 0 with core surfaces intact' '[[ $RC -eq 0 ]]'
check 'old shell: desktop, launcher and settings still PASS' \
  'has "RESULT niri-desktop PASS" && has "RESULT niri-launcher PASS" && has "RESULT niri-settings PASS"'
for pair in layout-switcher:layoutSwitcher calculator:calculatorOpen files:filesOpen \
            osk:osk chronoa:openChronoa; do
  surface="${pair%%:*}" fn="${pair#*:}"
  check "old shell: $surface skipped with exact reason" "skip_line '$surface' '$fn'"
done
check 'old shell: summary names every skipped surface' \
  "has 'SKIPPED surfaces:' && has 'layout-switcher' && has 'calculator' && has 'files' && has 'osk' && has 'chronoa'"
check 'old shell: no surface FAIL' '! has_fail'

run_probe "$root/boot-probes/niri-desktop.sh" old-osk
check 'older keyboard without emoji IPC skips the emoji check' \
  '[[ $RC -eq 0 ]] && skip_line osk oskPage && ! has_fail'

run_probe "$root/boot-probes/niri-desktop.sh" osk-timeout
check 'a keyboard that supports emoji but never appears fails the probe' \
  '[[ $RC -ne 0 ]] && has "RESULT niri-osk FAIL (timed out)" && ! has "RESULT niri-osk-emoji PASS"'

run_probe "$root/boot-probes/niri-desktop.sh" core-launch
check 'core strict: missing openLauncher FAILs, no SKIP' \
  '[[ $RC -ne 0 ]] && has "RESULT niri-launcher FAIL" && ! has "RESULT niri-launcher SKIP" && ! has "SKIPPED surfaces:"'
run_probe "$root/boot-probes/niri-desktop.sh" core-state
check 'core strict: missing state FAILs, no SKIP' \
  '[[ $RC -ne 0 ]] && has "RESULT niri-shell FAIL" && ! has "SKIPPED surfaces:"'

check 'real fault: arbitrary IPC error FAILs, never SKIPs' \
  "arbitrary_fault_red '$root/boot-probes/niri-desktop.sh'"
run_probe "$root/boot-probes/niri-desktop.sh" rcsame
check 'real fault: same rc without the literal still FAILs' \
  '[[ $RC -ne 0 ]] && has "RESULT niri-layout-switcher FAIL" && ! has "$SKIP_LAYOUT"'

# Mutant: treat any non-zero IPC rc as "unsupported". It must go red under the
# arbitrary-fault control above; otherwise that control cannot discriminate.
mutant="$temp/mutant.sh"
awk '
  /grep -qF .Function not found/ { print "  (( rc != 0 )) && return 2"; next }
  { print }
' "$root/boot-probes/niri-desktop.sh" >"$mutant"
check 'mutant replaces only the literal detection' \
  "grep -qF '(( rc != 0 )) && return 2' '$mutant' && ! grep -qF 'grep -qF .Function not found' '$mutant'"
run_probe "$mutant" fault
check 'mutant turns an arbitrary IPC failure into SKIP (control is live)' "has \"$SKIP_LAYOUT\""
check 'mutant goes red under the arbitrary-fault control' "! arbitrary_fault_red '$mutant'"

if (( fails == 0 )); then
  echo 'PASS: missing, mis-sized, text-only and unresponsive desktop sessions fail'
  echo 'PASS: version-compat SKIP scenarios and negative controls'
else
  echo "FAIL: $fails version-compat check(s) failed"
  exit 1
fi
