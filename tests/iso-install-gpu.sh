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
