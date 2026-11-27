#!/usr/bin/env bash
# A host self-test of iso-install's --console-get transfer, with its control.
#
# The real path runs inside a firmware boot's debug console (hvc0), which this
# host cannot boot here. The encode/extract logic is real: the helper is
# sourced unmodified from lib/isoinstall.sh; only the two console primitives
# (_isovm_type, _isovm_wait_log) are stubbed, with a fake log. A helper that
# always returned success, or accepted a truncated stream, has to go red.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/lib/isoinstall.sh"

TMP=$(mktemp -d /tmp/iso-console-get-selftest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
ISOVM="$TMP"

pass_n=0 fail_n=0
ok() { printf 'ok   %s\n' "$1"; pass_n=$((pass_n + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail_n=$((fail_n + 1)); }

printf 'console noise before the transfer\n' > "$TMP/debug-console.log"
printf 'screenshot bytes from the real session\n' > "$TMP/remote.png"

# Positive stub: type the command, then echo base64 lines with both markers.
_isovm_type() {
  printf '%s\n' "$1" >> "$TMP/debug-console.log"
  printf 'CE_GET_42_BEGIN\n' >> "$TMP/debug-console.log"
  base64 -w76 "$TMP/remote.png" >> "$TMP/debug-console.log"
  printf 'CE_GET_42_DONE\n' >> "$TMP/debug-console.log"
}
_isovm_wait_log() { grep -aqE "$3" "$1"; }
_isovm_console_tail() { :; }
warn() { :; }
log() { :; }

if _isovm_console_get /tmp/remote.png "$TMP/local.png" \
   && cmp -s "$TMP/remote.png" "$TMP/local.png"; then
  ok "a complete base64 stream comes back byte-identical"
else
  no "console-get positive" "the round trip lost or changed bytes"
fi

# Negative control: no end marker. A helper that ignores the marker accepts it.
printf 'console noise before the transfer\n' > "$TMP/debug-console.log"
_isovm_type() {
  printf '%s\n' "$1" >> "$TMP/debug-console.log"
  printf 'CE_GET_42_BEGIN\n' >> "$TMP/debug-console.log"
  base64 -w76 "$TMP/remote.png" >> "$TMP/debug-console.log"
}
_isovm_wait_log() { grep -aqE "$3" "$1"; }
rm -f "$TMP/truncated.png"
if _isovm_console_get /tmp/remote.png "$TMP/truncated.png"; then
  no "console-get control" "a stream with no CE_GET_END was accepted"
else
  [[ ! -e "$TMP/truncated.png" ]] \
    && ok "a stream with no end marker is refused" \
    || no "console-get control" "a refused transfer still wrote a file"
fi

printf '\n%d ok, %d failed\n' "$pass_n" "$fail_n"
[[ $fail_n -eq 0 ]]
