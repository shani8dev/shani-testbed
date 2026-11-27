#!/bin/bash
# Grab the greeter compositor's OWN framebuffer from inside a real firmware
# boot. Run through `iso-install --boot-only --console-put/--console-exec`:
#
#   --console-put=/opt/shani-testbed/boot-probes/greeter-screen.sh:/tmp/gs.sh
#   --console-exec="bash /tmp/gs.sh /tmp/greeter.png"
#   --console-get=/tmp/greeter.png:$HOME/greeter.png
#
# QMP screendump shows fbcon's text on the virtio-vga scanout even while niri
# runs. grim connects to niri's Wayland socket instead, so the PNG is what the
# greeter actually painted. It needs the greeter user's XDG_RUNTIME_DIR and
# WAYLAND_DISPLAY - the debug shell has neither, which is why bare `grim`
# answers "no wl_output" from a boot with a setup window on screen.
#
# Boot the VM with `--boot-gpu=virtio`: `-vga std` gives the guest no
# /dev/dri/renderD128, and niri cannot initialise its DRM backend there.
# Under TCG the greeter starts well after the serial login prompt, so WAIT for
# the socket instead of measuring an unfinished boot.
#
# Prints GREETERSCREEN key=value facts (no base64: --console-get does that).
# Exit 0 only when a PNG from a live output was written: a probe that
# "captured" nothing must fail the boot, not pass it.
set -u

out="${1:-/tmp/greeter.png}"
root="${GS_RUNTIME_ROOT:-/run}"
wait_secs="${GS_WAIT_SECS:-180}"
output_wait="${GS_OUTPUT_WAIT_SECS:-120}"
echo "GREETERSCREEN output=$out"
rm -f "$out"

uid=$(id -u greeter 2>/dev/null || true)
echo "GREETERSCREEN greeter_uid=${uid:-none}"
pgrep -a niri 2>/dev/null | head -3 | sed 's/^/GREETERSCREEN niri=/' || true
pgrep -af 'qs -c shani-' 2>/dev/null | head -3 | sed 's/^/GREETERSCREEN shell=/' || true
for conn in /sys/class/drm/card*-*; do
  [[ -e "$conn/status" ]] || continue
  echo "GREETERSCREEN connector=${conn##*/}=$(cat "$conn/status" 2>/dev/null || echo '?')"
done
ls -l /dev/dri 2>/dev/null | grep -E 'renderD|card' | sed 's/^/GREETERSCREEN dri=/' || true

dirs=()
[[ -n "$uid" ]] && dirs+=("$root/user/$uid")
dirs+=("$root/shani-greeter")
for d in "$root"/user/*; do [[ -d "$d" ]] && dirs+=("$d"); done
# Also trust any Wayland socket found by name, not only the guessed dirs.
while IFS= read -r sockpath; do
  dirs+=("$(dirname "$sockpath")")
done < <(find "$root" -maxdepth 4 -type s -name 'wayland-*' 2>/dev/null | head -20)

has_socket() {
  local d sock
  for d in "${dirs[@]}"; do
    for sock in "$d"/wayland-*; do [[ -S "$sock" ]] && return 0; done
  done
  return 1
}
# The serial login prompt is NOT the greeter: under TCG niri can take another
# minute after it. Wait for a socket before deciding the boot has no UI.
for ((i=0; i<wait_secs/3; i++)); do
  has_socket && break
  sleep 3
done
has_socket || echo "GREETERSCREEN FAIL no Wayland socket after ${wait_secs}s"

rc=1
for d in "${dirs[@]}"; do
  [[ -d "$d" ]] || continue
  for sock in "$d"/wayland-*; do
    [[ -S "$sock" ]] || continue
    owner=$(stat -c %U "$sock" 2>/dev/null || echo '?')
    echo "GREETERSCREEN socket=$d/${sock##*/} owner=$owner"
    # niri's IPC socket is named for its display and PID, not niri.socket;
    # `niri msg` needs NIRI_SOCKET to find it.
    ipc=$(find "$d" -maxdepth 1 -type s -name 'niri.*.sock' 2>/dev/null | head -1)
    echo "GREETERSCREEN ipc=${ipc:-none}"
    # The Wayland socket appears before niri has finished probing DRM. Under
    # TCG that takes another minute; do not read {} as "no output forever".
    outputs=""
    for ((j=0; j<output_wait/5; j++)); do
      outputs=$(timeout 20 runuser -u "$owner" -- env NIRI_SOCKET="$ipc" XDG_RUNTIME_DIR="$d" WAYLAND_DISPLAY="${sock##*/}" niri msg -j outputs 2>&1 | head -c 300 || true)
      [[ "$outputs" == *'"width"'* ]] && break
      sleep 5
    done
    echo "GREETERSCREEN outputs=${outputs:-none}"
    # A socket with no output is a compositor painting nothing: a PNG of a
    # blank screen must not be reported as the greeter.
    [[ "$outputs" == *'"width"'* ]] || echo "GREETERSCREEN NOTE niri IPC lists no output; trying grim anyway"
    if timeout 30 env XDG_RUNTIME_DIR="$d" WAYLAND_DISPLAY="${sock##*/}" grim "$out" 2>&1 | sed 's/^/GREETERSCREEN grim=/' ; then
      magic=$(od -An -tx1 -N8 "$out" 2>/dev/null | tr -d ' \n')
      # A flat black/empty screen compresses to a few hundred bytes; a real
      # greeter frame at this resolution is far larger. Neither a missing
      # output nor an empty file may pass as a UI.
      bytes=$(stat -c %s "$out" 2>/dev/null || echo 0)
      if [[ "$magic" == 89504e470d0a1a0a && "$bytes" -ge 8192 ]]; then
        echo "GREETERSCREEN captured=$(stat -c %s "$out") bytes from=$d/${sock##*/}"
        rc=0
        break 2
      fi
      echo "GREETERSCREEN bad_png magic=${magic:-none}"
      rm -f "$out"
    fi
  done
done
(( rc == 0 )) || echo "GREETERSCREEN FAIL no compositor PNG (no niri output, or grim refused)"
echo "GREETERSCREEN rc=$rc"
exit "$rc"
