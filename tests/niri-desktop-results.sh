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
echo 'PASS: missing, mis-sized, text-only and unresponsive desktop sessions fail'
