#!/bin/bash
# Host self-test of iso-install's GPU choice. `-vga std` gives the guest a DRM
# card but no render node; niri then never creates a Wayland socket and every
# "screenshot" shows fbcon text. The virtio option must actually reach QEMU.
# No boot: swtpm and qemu are stubbed, the module's own _isovm_start runs.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/lib/isoinstall.sh"

TMP="$(mktemp -d /tmp/iso-gpu-selftest.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
export ISOVM="$TMP/vm" REC="$TMP/rec" ISOVM_CODE="$TMP/OVMF_CODE.fd"
mkdir -p "$ISOVM"
pass=0 fail=0
ok() { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail=$((fail + 1)); }
check() { [[ "$2" == "$3" ]] && ok "$1" || no "$1" "expected $3, got $2"; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/swtpm" <<'STUB'
#!/bin/bash
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$ISOVM/swtpm.sock"
STUB
cat > "$TMP/bin/qemu-system-x86_64" <<'STUB'
#!/bin/bash
printf 'QEMU %s\n' "$*" >> "$REC"
STUB
chmod 755 "$TMP/bin"/*
export PATH="$TMP/bin:$PATH"
log() { :; }
warn() { :; }
die() { echo "DIE $*" >&2; exit 2; }
_isovm_disk_args() { ISOVM_DISK_ARGS=(-drive dummy); }
wait_rec() { local i; for ((i=0; i<50; i++)); do [[ -s "$REC" ]] && return; sleep 0.1; done; }

ISOVM_GPU_ARGS=(-vga std)
_isovm_start installed "$TMP/console.log" disk
wait_rec
check "default boot uses std VGA" "$(grep -c -- '-vga std' "$REC" || true)" "1"
check "default boot has no virtio-vga" "$(grep -c 'device virtio-vga' "$REC" || true)" "0"

: > "$REC"
ISOVM_GPU_ARGS=(-vga std -device virtio-vga)
_isovm_start installed "$TMP/console.log" disk
wait_rec
check "virtio boot keeps card0 as std VGA" "$(grep -c -- '-vga std' "$REC" || true)" "1"
check "virtio boot adds virtio-vga" "$(grep -c 'device virtio-vga' "$REC" || true)" "1"
check "virtio boot does not disable the std VGA" "$(grep -c -- '-vga none' "$REC" || true)" "0"

# --boot-gpu=spice: one virtio-vga display on a SPICE socket, the vdagent
# channel the client's window size travels on, and a real viewer started on it
# (stubbed here; the boot probe runs the real one).
: > "$REC"
cat > "$TMP/bin/qemu-system-x86_64" <<'STUB'
#!/bin/bash
printf 'QEMU %s\n' "$*" >> "$REC"
for a; do case "$a" in unix=on,addr=*) a=${a#unix=on,addr=}; a=${a%%,*}
  python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$a";; esac; done
sleep 30
STUB
cat > "$TMP/bin/remote-viewer" <<'STUB'
#!/bin/bash
printf 'VIEWER %s DISPLAY=%s\n' "$*" "$DISPLAY" >> "$REC"
STUB
cat > "$TMP/bin/xdotool" <<'STUB'
#!/bin/bash
case "$1" in search) echo 4242 ;; windowsize) printf 'RESIZE %s %s %s\n' "$2" "$3" "$4" >> "$REC" ;; esac
STUB
chmod 755 "$TMP/bin"/*
APP_XVFB_PID=$$ APP_DISPLAY=:77    # the private display is _app_start_display's (tested with app)
ISOVM_GPU_ARGS=(-vga none -device virtio-vga) ISOVM_SPICE=1
_isovm_start installed "$TMP/console.log" disk
wait_rec
check "spice boot has one display, virtio-vga" "$(grep -c -- '-vga none -device virtio-vga' "$REC" || true)" "1"
check "spice boot serves SPICE on a socket" "$(grep -c -- "-spice unix=on,addr=$ISOVM/spice.sock,disable-ticketing=on" "$REC" || true)" "1"
check "spice boot has the vdagent channel" "$(grep -c 'virtserialport,chardev=vdagent0,name=com.redhat.spice.0' "$REC" || true)" "1"
for ((i=0; i<50; i++)); do grep -q VIEWER "$REC" && break; sleep 0.1; done
check "a viewer connects to that socket" "$(grep -c "VIEWER spice+unix://$ISOVM/spice.sock DISPLAY=:77" "$REC" || true)" "1"
# the resizer follows each TESTBED_RESIZE the guest prints, in order, once
printf 'noise\r\nTESTBED_RESIZE 1600x900\r\n' > "$TMP/dbg.log"
_isovm_resizer "$TMP/dbg.log" 0 & rz=$!
sleep 2.5; printf 'SPICE asked=1600x900\r\nTESTBED_RESIZE 1024x768\r\n' >> "$TMP/dbg.log"; sleep 2.5
kill "$rz" "$ISOVM_PID" 2>/dev/null; wait "$rz" "$ISOVM_PID" 2>/dev/null
check "resizer: each asked size, in order" "$(grep RESIZE "$REC" | tr '\n' ';')" "RESIZE 4242 1600 900;RESIZE 4242 1024 768;"
unset ISOVM_SPICE APP_XVFB_PID ISOVM_VIEWER_PID

# KVM can segfault on a CI host; TCG is a slower but valid fallback. The
# override must actually change QEMU's accel args, and the mutant that ignores
# it must go red.
: > "$TMP/kvm"; chmod 666 "$TMP/kvm"
SHANIOS_TEST_KVM_PATH="$TMP/kvm" _isovm_accel
check "default uses writable KVM" "${ACCEL_ARGS[*]}" "-accel kvm -cpu host"
SHANIOS_TEST_KVM_PATH="$TMP/kvm" SHANIOS_TEST_ISOVM_TCG=1 _isovm_accel
check "TCG override avoids KVM" "${ACCEL_ARGS[*]}" "-accel tcg"
sed 's/\[\[ -n "${SHANIOS_TEST_ISOVM_TCG:-}" \]\]/false/' "$ROOT/lib/isoinstall.sh" > "$TMP/mutant.sh"
source <(sed -n '/^_isovm_accel()/,/^}/p' "$TMP/mutant.sh")
SHANIOS_TEST_KVM_PATH="$TMP/kvm" SHANIOS_TEST_ISOVM_TCG=1 _isovm_accel
[[ "${ACCEL_ARGS[*]}" == "-accel tcg" ]] \
  && no "TCG mutant matched nothing" "the override still worked" \
  || ok "a mutant that ignores the TCG override goes red"

printf '\n%d ok, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
