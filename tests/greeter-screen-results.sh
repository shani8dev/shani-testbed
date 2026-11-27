#!/bin/bash
# Host self-test of boot-probes/greeter-screen.sh: does it recognise the
# greeter's Wayland socket, capture a PNG, and REFUSE a capture that wrote
# nothing useful? No boot, no root, no disk. grim and niri are stubbed; the
# probe itself runs unmodified.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROBE="$ROOT/boot-probes/greeter-screen.sh"
[[ -f "$PROBE" ]] || { echo "FAIL: no $PROBE" >&2; exit 1; }

pass=0 fail=0
ok() { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail=$((fail + 1)); }

TMP="$(mktemp -d /tmp/greeter-screen-selftest.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/run/user/1000" "$TMP/run/shani-greeter" "$TMP/empty"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$TMP/run/user/1000/wayland-1"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$TMP/run/user/1000/niri.wayland-1.1000.sock"

cat > "$TMP/bin/grim" <<'STUB'
#!/bin/bash
case "${GS_STUB_MODE:-png}" in
  png) { printf '\x89PNG\r\n\x1a\nstubbed greeter pixels'; head -c 9000 /dev/zero; } > "$1" ;;
  empty) : > "$1" ;;
  text) printf 'no wl_output\n' > "$1" ;;
esac
STUB
cat > "$TMP/bin/niri" <<'STUB'
#!/bin/bash
if [[ "${GS_STUB_NO_OUTPUT:-0}" == 1 ]]; then printf '{}'; else printf '{"Virtual-1": {"width": 1280, "height": 800}}'; fi
STUB
cat > "$TMP/bin/runuser" <<'STUB'
#!/bin/bash
while [[ "$1" != "--" ]]; do shift; done
shift
exec "$@"
STUB
chmod 755 "$TMP/bin"/*
export PATH="$TMP/bin:$PATH"
export GS_WAIT_SECS=0                    # a host test must not wait for a boot
export GS_OUTPUT_WAIT_SECS=5                 # one probe of niri, then give up

OUT="$(GS_RUNTIME_ROOT="$TMP/run" GS_STUB_MODE=png bash "$PROBE" "$TMP/good.png" 2>&1)"; rc=$?
check_rc() { [[ "$1" == "$2" ]] && ok "$3" || no "$3" "expected rc $2, got $1"; }
check_rc "$rc" 0 "a live greeter socket yields a captured PNG"
magic="$(od -An -tx1 -N8 "$TMP/good.png" 2>/dev/null | tr -d ' \n')"
[[ "$magic" == 89504e470d0a1a0a ]] && ok "the capture has a PNG magic number" || no "PNG magic" "got ${magic:-none}"
grep -q 'GREETERSCREEN socket=.*wayland-1' <<<"$OUT" && ok "the probe names the socket it used" || no "socket fact" "no socket line in: ${OUT//$'\n'/ | }"
grep -q 'GREETERSCREEN outputs=.*Virtual-1' <<<"$OUT" && ok "the probe reads niri's own outputs" || no "outputs fact" "no niri output in: ${OUT//$'\n'/ | }"

OUT="$(GS_RUNTIME_ROOT="$TMP/empty" GS_STUB_MODE=png bash "$PROBE" "$TMP/none.png" 2>&1)"; rc=$?
check_rc "$rc" 1 "a boot with no compositor socket fails"
[[ ! -e "$TMP/none.png" ]] && ok "a failed probe leaves no capture file" || no "no capture file" "a no-socket probe still wrote a PNG"

OUT="$(GS_RUNTIME_ROOT="$TMP/run" GS_STUB_MODE=text bash "$PROBE" "$TMP/bad.png" 2>&1)"; rc=$?
check_rc "$rc" 1 "a grim refusal ('no wl_output') fails"
[[ ! -e "$TMP/bad.png" ]] && ok "a non-PNG capture is deleted, not returned" || no "non-PNG deletion" "the probe kept a text file as a screenshot"
grep -q 'bad_png' <<<"$OUT" && ok "a non-PNG capture is named as bad" || no "bad_png fact" "no reason in: ${OUT//$'\n'/ | }"

OUT="$(GS_RUNTIME_ROOT="$TMP/run" GS_STUB_NO_OUTPUT=1 GS_STUB_MODE=text bash "$PROBE" "$TMP/blank.png" 2>&1)"; rc=$?
check_rc "$rc" 1 "a compositor with no output is refused, not captured"
[[ ! -e "$TMP/blank.png" ]] && ok "a no-output capture leaves no PNG" || no "no-output PNG" "a blank screen was returned as a screenshot"
grep -q 'FAIL no compositor PNG' <<<"$OUT" && ok "the no-output refusal names its cause" || no "no-output cause" "no reason in: ${OUT//$'\n'/ | }"

printf '\n%d ok, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
