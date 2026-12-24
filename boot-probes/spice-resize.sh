#!/bin/bash
# Does the desktop follow the viewer's window, as virt-manager's "Auto resize
# VM with window" promises (shani-repo issue #1)? Run through
#   iso-install --boot-only --boot-gpu=spice
#     --console-put=/opt/shani-testbed/boot-probes/spice-resize.sh:/tmp/sr.sh
#     --console-exec="bash /tmp/sr.sh"
# The host runs a real SPICE client (remote-viewer on a private X display)
# against the guest's virtio-vga + vdagent channel. For each size this probe
# prints TESTBED_RESIZE WxH; the testbed resizes the viewer's window to it
# (lib/isoinstall.sh _isovm_resizer) and the probe watches two things:
#   drm   - what the virtual GPU now offers (the connector's preferred mode)
#   niri  - the mode the compositor really uses (niri msg outputs)
# The first says the client and QEMU did their part; the second is what a
# person sees. Prints SPICE key=value facts and RESULT lines; exit 0 only when
# every size reached the compositor.
set -u
wait_secs="${SR_WAIT_SECS:-240}"    # for the session after the boot marker (TCG is slow)
follow_secs="${SR_FOLLOW_SECS:-90}" # for each size to arrive
sizes="${SR_SIZES:-1600x900 1024x768}"

echo "SPICE virt=$(systemd-detect-virt 2>/dev/null || echo none)"
echo "SPICE ports=$(ls /dev/virtio-ports 2>/dev/null | tr '\n' ' ')"
echo "SPICE vdagentd=$(systemctl is-active spice-vdagentd.socket 2>&1)/$(systemctl is-active spice-vdagentd.service 2>&1)"
pgrep -a spice-vdagent 2>/dev/null | sed 's/^/SPICE agent=/' || echo "SPICE agent=none"
for conn in /sys/class/drm/card*-Virtual-*; do
  [[ -e "$conn/status" ]] && echo "SPICE connector=${conn##*/}=$(cat "$conn/status")"
done

drm_mode() { local c; for c in /sys/class/drm/card*-Virtual-1; do head -1 "$c/modes" 2>/dev/null && return; done; echo none; }

# the compositor's socket: the signed-in person's, else the greeter's
sock="" ipc="" owner="" dir=""
find_niri() {
  local s
  while IFS= read -r s; do
    [[ -S "$s" ]] || continue
    dir=$(dirname "$s"); sock=${s##*/}; owner=$(stat -c %U "$s")
    ipc=$(find "$dir" -maxdepth 1 -type s -name 'niri.*.sock' 2>/dev/null | head -1)
    [[ -n "$ipc" ]] && return 0
  done < <(find /run/user /run/shani-greeter -maxdepth 2 -type s -name 'wayland-*' 2>/dev/null)
  return 1
}
niri_mode() {
  [[ -n "$ipc" ]] || { echo none; return; }
  timeout 15 runuser -u "$owner" -- env NIRI_SOCKET="$ipc" XDG_RUNTIME_DIR="$dir" niri msg -j outputs 2>/dev/null | python3 -c '
import json, sys
try:
    outs = json.load(sys.stdin)
except Exception:
    print("none"); sys.exit()
for o in outs.values():
    m = o.get("modes") or []; i = o.get("current_mode")
    if i is not None and i < len(m):
        print("%dx%d" % (m[i]["width"], m[i]["height"])); break
    lg = o.get("logical")
    if lg: print("%dx%d" % (lg["width"], lg["height"])); break
else:
    print("none")'
}

for ((i=0; i<wait_secs/5; i++)); do
  find_niri && [[ "$(niri_mode)" != none ]] && break
  sleep 5
done
echo "SPICE compositor=${dir:-none}/${sock:-none} owner=${owner:-none}"
start=$(niri_mode)
echo "SPICE start niri=$start drm=$(drm_mode)"
[[ "$start" == none ]] && echo "RESULT spice-compositor-has-an-output FAIL (niri lists no output: the measured TCG limit, see README)"

# within a viewer's window the guest gets the client area, a little under the
# window (menu and toolbar): the width must match, the height come close
near() {  # <got WxH> <want WxH>
  local gw gh ww wh; gw=${1%x*}; gh=${1#*x}; ww=${2%x*}; wh=${2#*x}
  [[ "$gw" =~ ^[0-9]+$ && "$gh" =~ ^[0-9]+$ ]] || return 1
  (( gw > ww - 40 && gw <= ww + 8 && gh > wh - 140 && gh <= wh + 8 ))
}
# The SPICE client sends a window size only while the guest agent holds the
# com.redhat.spice.0 port open. Measure as shipped, then (SR_AGENT_RETRY=1,
# the default) with spice-vdagentd started by hand: the pair says whether the
# shipped socket activation is what keeps the size from arriving.
rc=0
follow() {  # <label> <sizes>
  local want got_drm got_niri t
  for want in $2; do
    echo "TESTBED_RESIZE $want"
    got_drm="" got_niri=""
    for ((t=0; t<follow_secs; t+=3)); do
      sleep 3
      got_drm=$(drm_mode); got_niri=$(niri_mode)
      near "$got_niri" "$want" && break
      [[ "$got_niri" == none ]] && near "$got_drm" "$want" && break
    done
    echo "SPICE $1 asked=$want drm=$got_drm niri=$got_niri after=${t}s"
    if near "$got_niri" "$want"; then
      echo "RESULT spice-$1-follows-window-$want PASS (niri $got_niri)"
    elif near "$got_drm" "$want"; then
      echo "RESULT spice-$1-follows-window-$want FAIL (the virtual GPU offers $got_drm but niri stays at $got_niri)"; rc=1
    else
      echo "RESULT spice-$1-follows-window-$want FAIL (nothing changed: drm $got_drm, niri $got_niri)"; rc=1
    fi
  done
}
follow shipped "$sizes"
if [[ "${SR_AGENT_RETRY:-1}" == 1 ]] && ! systemctl -q is-active spice-vdagentd.service; then
  systemctl start spice-vdagentd.service 2>&1 | sed 's/^/SPICE start-agent=/'
  sleep 5
  echo "SPICE vdagentd-now=$(systemctl is-active spice-vdagentd.service 2>&1)"
  journalctl -b -u spice-vdagentd --no-pager -n 5 2>/dev/null | sed 's/^/SPICE agent-log=/'
  follow agent "1440x900"
fi
echo "SPICE rc=$rc"
exit "$rc"
