#!/bin/bash
# A check of the harness itself: cmd_vmspawn's overlay handling and its --commit
# flag (lib/vmspawn.sh), with docker and losetup replaced by recorders on PATH.
# No root, no disks, no VM, no network.
#
# Why this exists. vmspawn boots a qcow2 OVERLAY backed by the image and throws it
# away on exit, so the guest's writes never reach install.img. That is the right
# default — a boot must not scribble on the image — but it makes every question of
# the form "did this boot CHANGE the disk?" unanswerable *by omission*: the test
# reads the pre-boot state, which is indistinguishable from the boot having done
# nothing. That is not theoretical. A dracut boot-failover hook was investigated
# for a long stretch on the conclusion that its write to loader.conf was being
# lost, from three independent guest writes all missing from disk. The hook was
# fine; this overlay was discarding the evidence. The give-away is a guest that
# DELETES a file, reboots, and finds the file still there.
#
# --commit is the opt-in that makes those tests possible. Three ways it can be
# wrong, each asserted below rather than assumed:
#   * never called when asked for            -> the flag parses and does nothing
#   * called without the flag                -> a boot silently mutates the image
#   * called on a failed commit, unnoticed   -> a test believes it persisted
#                                             writes that were thrown away
#
# The assertions are about what the real function DID (recorded argv), not about
# what the source says: "qemu-img commit" appears in the usage comment too.
#
#   tests/vmspawn-args.sh     (no root, no disks, no network, no VM)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
pass=0 fail=0
ok() { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail=$((fail + 1)); }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected [$3], got [$2]"; fi; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/disk"

# The image the guest is nominally booting. Never mounted, never written: the
# commit is asserted from the argv the function built, not from bytes on disk.
IMG="$TMP/disk/install.img"
: > "$IMG"

# --- recorders -------------------------------------------------------------
# `docker` is an external command, so the recorder is a real executable on PATH
# (the same reasoning tests/enter-args.sh uses for systemd-nspawn).
cat >"$TMP/bin/docker" <<'RECORDER'
#!/bin/bash
# Records every invocation, answers the ones cmd_vmspawn branches on.
printf 'DOCKER %s\n' "$*" >> "$REC"
case "${1:-}" in
  run) exit 0 ;;                       # -d --name ... (container up)
  rm)  exit 0 ;;                       # the EXIT trap
  exec)
    shift
    capture_socket=""
    while [[ "${1:-}" == -* ]]; do
      case "$1" in
        -e) capture_socket="${2##*unix:}"; capture_socket="${capture_socket%%,*}"; shift 2 ;;
        -i) shift ;;
      esac
    done
    shift                              # container name
    case "${1:-}" in
      systemctl)  echo running; exit 0 ;;            # the container-is-up probe
      pacman)     exit 0 ;;                           # qemu-base edk2-ovmf swtpm openssh
      pkill)      exit 0 ;;                           # tearing qemu down
      pgrep)      exit 1 ;;                           # qemu is gone; skip the 30s wait
      qemu-img)
        case "${2:-}" in
          # Last field is the overlay path in both create and commit.
          create) printf 'CREATE %s\n' "${*: -1}" >> "$REC"; exit 0 ;;
          commit) printf 'COMMIT %s\n' "${*: -1}"  >> "$REC"
                  exit "${SHANIOS_TEST_COMMIT_RC:-0}" ;;
        esac ;;
      python3)
        # Prove the host receives the QMP dump and only then reports success.
        # A UI frame by default; SHANIOS_TEST_CONSOLE_FRAME writes the 5-colour,
        # 99.5%-black shape of the real fbcon capture, which must be REFUSED.
        /usr/bin/python3 - "${*: -1}" "${SHANIOS_TEST_CONSOLE_FRAME:-0}" <<'PY'
import sys
path, console = sys.argv[1], sys.argv[2] == "1"
w, h = 64, 64
px = bytearray((0, 0, 0) * (w * h))
if console:
    for i in range(0, 300, 3):
        px[i * 3 : i * 3 + 3] = ((170, 170, 170) if i % 2 else (85, 85, 85))
else:
    for i in range(w * h):
        px[i * 3 : i * 3 + 3] = (i % 48 + 16, (i // 64) % 48 + 16, (i // 8) % 48 + 16)
open(path, "wb").write(b"P6\n64 64\n255\n" + bytes(px))
PY
        exit 0 ;;
      mkdir) printf 'MKDIR %s\n' "${*: -1}" >> "$REC"; exit 0 ;;
      chown) shift; printf 'CHOWN %s\n' "$*" >> "$REC"; exit 0 ;;
      bash)
        # The external TPM launcher. In the real container swtpm creates its
        # control socket; here a marker stands in for it. A wrong state dir
        # makes the emulator fail to open it, which is the negative control.
        script="${*: -1}"
        if [[ "$script" == *'swtpm socket'* ]]; then
          printf 'SWTPM %s\n' "$script" >> "$REC"
          [[ "${SHANIOS_TEST_BAD_TPM_STATE:-0}" == 1 ]] || : > "$TMP/tpm-socket"
        fi
        exit 0 ;;
      test)  [[ -e "$TMP/tpm-socket" ]]; exit $? ;;
      tail)  exit 0 ;;
      systemd-vmspawn)
        if [[ -n "$capture_socket" && "${SHANIOS_TEST_NO_CAPTURE:-0}" == 0 ]]; then
          python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$capture_socket"
        fi
        # Matches cmd_vmspawn's default --until ('login:'), then lingers so the
        # poll loop greps the console log before the pipeline can be reaped.
        echo "Welcome to Shanios login:"; sleep 6; exit 0 ;;
    esac ;;
esac
exit 0
RECORDER
chmod 755 "$TMP/bin/docker"

# losetup -j must report "not loop-attached", or cmd_vmspawn refuses up front.
cat >"$TMP/bin/losetup" <<'STUB'
#!/bin/bash
exit 0
STUB
chmod 755 "$TMP/bin/losetup"

export PATH="$TMP/bin:$PATH"

run_vmspawn() {
  # Everything cmd_vmspawn needs from the harness core, stubbed. Only log,
  # warn and _in_container are called by name; the rest is configuration.
  VMSPAWN_SRC="${VMSPAWN_SRC:-$ROOT/lib/vmspawn.sh}"
  REC="$TMP/rec"
  export REC TMP VMSPAWN_SRC
  bash -c '
    set -uo pipefail
    log()   { echo "LOG: $*"; }
    warn()  { echo "WARN: $*" >&2; }
    _in_container() { return 1; }        # host-only command
    _vmspawn_die() { printf "[vmspawn][ERROR] %s\n" "$*" >&2; exit 2; }
    INSTALL_IMG="'"$IMG"'"
    DATA_DIR="'"$TMP"'/disk"
    REPO_ROOT="'"$TMP"'"
    LIB_DIR="'"$ROOT"'/lib"
    SHANIOS_TEST_BUILDER_IMAGE=builder:test
    source "$VMSPAWN_SRC"
    cmd_vmspawn "$@"
  ' vmspawn "$@" 2>&1
  printf 'RC=%s\n' "$?"
}

# --- 1. the DEFAULT: the overlay is discarded, and never committed ----------
OUT="$(run_vmspawn --image="$IMG" --timeout=60)"
check "default run commits nothing" "$(grep -c '^COMMIT ' "$TMP/rec" 2>/dev/null || true)" "0"
check "default run created an overlay" "$(grep -c '^CREATE ' "$TMP/rec" 2>/dev/null || true)" "1"
if grep -q 'guest writes discarded' <<<"$OUT"; then
  ok "default run says the writes were discarded"
else
  no "default run says the writes were discarded" "not stated in: ${OUT//$'\n'/ | }"
fi

# --- 2. --commit: the overlay created is the overlay committed --------------
OUT="$(run_vmspawn --image="$IMG" --timeout=60 --commit)"
check "--commit commits exactly once" "$(grep -c '^COMMIT ' "$TMP/rec" 2>/dev/null || true)" "1"
CREATED="$(grep '^CREATE ' "$TMP/rec" 2>/dev/null | awk '{print $NF}' | tail -1)"
COMMITTED="$(grep '^COMMIT ' "$TMP/rec" 2>/dev/null | awk '{print $NF}' | tail -1)"
# The two paths being equal is the assertion that matters: committing some other
# file would still print a success line and still persist nothing.
check "--commit commits the overlay it created" "$COMMITTED" "$CREATED"
if grep -q 'committed the guest' <<<"$OUT"; then
  ok "--commit reports the commit"
else
  no "--commit reports the commit" "not stated in: ${OUT//$'\n'/ | }"
fi

# --- 3. NEGATIVE CONTROL: a commit that fails must not read as success -------
# If the `|| _vmspawn_die` were dropped, this would exit 0 and print a success
# line, and every write test relying on it would believe it had persisted writes
# that were thrown away. A test that cannot fail is not a check.
OUT="$(SHANIOS_TEST_COMMIT_RC=1 run_vmspawn --image="$IMG" --timeout=60 --commit)"
check "a failed commit exits non-zero" "$(grep -c '^RC=2$' <<<"$OUT")" "1"
if grep -q 'qemu-img commit failed' <<<"$OUT"; then
  ok "a failed commit says so"
else
  no "a failed commit says so" "not stated in: ${OUT//$'\n'/ | }"
fi
if grep -q 'committed the guest' <<<"$OUT"; then
  no "a failed commit must NOT report success" "it reported a commit"
else
  ok "a failed commit must NOT report success"
fi

# --- 4. --commit is a real flag, not a usage rejection ----------------------
# Both a usage error and a commit failure exit 2, so the message is the only
# thing that tells them apart. Asserting rc alone would pass either way.
OUT="$(run_vmspawn --image="$IMG" --timeout=60 --commit)"
check "--commit is accepted, not refused as usage" "$(grep -c '^RC=2$' <<<"$OUT")" "0"

# --- 5. the backing file must be writable when --commit is asked for --------
# qemu-img commit writes to the overlay's BACKING file, which is the bind-mounted
# source image. If that mount is :ro the commit cannot succeed - and the run
# reports it as "the image is unchanged", which is true and useless.
# Measured in the builder image against a real read-only bind: `commit` exits 1
# with the guest's write absent from the base image, and `-U` does not help (it
# bypasses image locks, not filesystem permissions).
# $rec accumulates across every run, so each of these starts from empty.
: > "$TMP/rec"
OUT="$(run_vmspawn --image="$IMG" --timeout=60 --commit)"
check "--commit bind-mounts the source writable" "$(grep -c '/src:ro' "$TMP/rec" 2>/dev/null || true)" "0"
check "--commit bind-mounts the source explicitly rw" "$(grep -c '/src:rw' "$TMP/rec" 2>/dev/null || true)" "1"

# `commit` needs NO flags to write into the backing file - that is what it is for.
# `-r` is --rate-limit, and it made the whole flag fail on its first real use
# ("Invalid rate limit specified: '-f'"), which an earlier version of this file
# asserted the presence of. Assert the absence, so it cannot come back.
check "--commit's commit carries no rate-limit/format flags" \
  "$(grep -cE 'qemu-img commit -|qemu-img commit .* -r|qemu-img commit -r' "$TMP/rec" 2>/dev/null || true)" "0"
check "--commit's commit is the plain commit form" \
  "$(grep -c 'COMMIT ' "$TMP/rec" 2>/dev/null || true)" "1"

# ...and the default keeps that mount read-only, so a boot that is NOT asked to
# persist cannot touch the image even if something else in the guest tries to.
: > "$TMP/rec"
OUT="$(run_vmspawn --image="$IMG" --timeout=60)"
check "without --commit the source stays mounted read-only" \
  "$(grep -c '/src:ro' "$TMP/rec" 2>/dev/null || true)" "1"

: > "$TMP/rec"
OUT="$(run_vmspawn --image="$IMG" --screenshot="$TMP/frame.ppm" --screenshot-delay=0)"
check "capture mode installs both virtio display modules" \
  "$(grep -c 'pacman .*qemu-hw-display-virtio-gpu qemu-hw-display-virtio-vga' "$TMP/rec" || true)" "1"
check "capture mode passes graphics and a private QMP socket through vmspawn" \
  "$(grep -c 'SYSTEMD_VMSPAWN_QEMU_EXTRA=-device virtio-vga -qmp unix:.* systemd-vmspawn ' "$TMP/rec" || true)" "1"
check "capture mode returns success with a framebuffer" "$(grep -c '^RC=0$' <<<"$OUT")" "1"
check "capture file returned to the host" "$(head -1 "$TMP/frame.ppm" 2>/dev/null || true)" "P6"

OUT="$(SHANIOS_TEST_NO_CAPTURE=1 run_vmspawn --image="$IMG" --screenshot="$TMP/missing.ppm" --screenshot-delay=0)"
check "boot without a capture socket fails screenshot mode" "$(grep -c '^RC=1$' <<<"$OUT")" "1"
check "failed capture leaves no output file" "$(test -e "$TMP/missing.ppm" && echo yes || echo no)" "no"

# --- 6. the default TPM: external swtpm on a path, not vmspawn's /run fd ---
# vmspawn's own swtpm dies before boot on this host: its control socket is
# passed by fd under /run/systemd/vmspawn and the emulator answers
# CMD_SET_DATAFD with EACCES. The fix serves the guest from our own path-based
# swtpm and tells vmspawn not to start one. Assert what the function DID.
: > "$TMP/rec"
rm -f "$TMP/tpm-socket"
OUT="$(run_vmspawn --image="$IMG" --timeout=60)"
check "default run starts our swtpm" "$(grep -c '^SWTPM ' "$TMP/rec" 2>/dev/null || true)" "1"
check "swtpm control channel is a path, not an fd" "$(grep -c '^SWTPM .*type=unixio,path=' "$TMP/rec" 2>/dev/null || true)" "1"
check "swtpm state is inside the throwaway container" "$(grep -c '^SWTPM .*/var/tmp/vmspawn-tpm-.*/state' "$TMP/rec" 2>/dev/null || true)" "1"
check "vmspawn's own TPM is off" "$(grep -c 'systemd-vmspawn .* --tpm=no ' "$TMP/rec" 2>/dev/null || true)" "1"
check "guest still gets a TPM device" "$(grep -c 'tpm-tis,tpmdev=tpm0' "$TMP/rec" 2>/dev/null || true)" "1"
check "TPM state dir is chowned before swtpm starts" "$(grep -c '^CHOWN -R tss:tss' "$TMP/rec" 2>/dev/null || true)" "1"

# A single predicate is what the negative controls below turn red. Without
# this, a suite could stay green because none of its individual greps can
# fail for the mutation being tested.
tpm_setup_ok() {
  local rec="$1"
  [[ $(grep -c '^CHOWN -R tss:tss' "$rec" 2>/dev/null || true) == 1 &&
     $(grep -c '^SWTPM ' "$rec" 2>/dev/null || true) == 1 ]] && echo PASS || echo FAIL
}
check "the TPM setup check is green" "$(tpm_setup_ok "$TMP/rec")" "PASS"

# Negative control 1: a wrong state directory (foreign uid, no socket) must
# fail the run rather than report a TPM-equipped boot that never happened.
: > "$TMP/rec"
rm -f "$TMP/tpm-socket"
OUT="$(SHANIOS_TEST_BAD_TPM_STATE=1 run_vmspawn --image="$IMG" --timeout=60)"
check "a wrong TPM state dir fails the run" "$(grep -c '^RC=2$' <<<"$OUT")" "1"
if grep -q 'swtpm did not open its control socket' <<<"$OUT"; then
  ok "a wrong TPM state dir is named in the failure"
else
  no "a wrong TPM state dir is named in the failure" "not stated in: ${OUT//$'\n'/ | }"
fi

# Negative control 2: mutate the product, not the recorder. Delete the chown
# and the same predicate must go red; a control that stays green proves
# nothing about the line it claims to guard.
mkdir -p "$TMP/mutant"
sed '/chown -R tss:tss/d' "$ROOT/lib/vmspawn.sh" > "$TMP/mutant/vmspawn.sh"
: > "$TMP/rec"
OUT="$(VMSPAWN_SRC="$TMP/mutant/vmspawn.sh" run_vmspawn --image="$IMG" --timeout=60)"
check "the TPM setup check can fail (mutation)" "$(tpm_setup_ok "$TMP/rec")" "FAIL"

# --tpm=no must still mean no TPM at all: no external emulator and no device.
: > "$TMP/rec"
OUT="$(run_vmspawn --image="$IMG" --timeout=60 --tpm=no)"
check "--tpm=no starts no external swtpm" "$(grep -c '^SWTPM ' "$TMP/rec" 2>/dev/null || true)" "0"
check "--tpm=no adds no guest TPM device" "$(grep -c 'tpm-tis,tpmdev=tpm0' "$TMP/rec" 2>/dev/null || true)" "0"

# --- 7. NEGATIVE CONTROL: a console frame is not a UI screenshot -------------
# The real 54d2815 capture was 99.5% black with five glyph colours, yet rc=0
# and a success line. That is an absence-shaped green: the file exists and
# proves nothing about the greeter. Its replacement must go red and say why.
OUT="$(SHANIOS_TEST_CONSOLE_FRAME=1 run_vmspawn --image="$IMG" --screenshot="$TMP/console.ppm" --screenshot-delay=0)"
check "a VGA console frame fails screenshot mode" "$(grep -c '^RC=1$' <<<"$OUT")" "1"
check "a console frame is named as a console" "$(grep -c 'VGA console, not a UI frame' <<<"$OUT")" "1"
if grep -q 'vmspawn framebuffer:' <<<"$OUT"; then
  no "a console frame must NOT report a captured framebuffer" "it reported success"
else
  ok "a console frame must NOT report a captured framebuffer"
fi


echo
echo "${pass} passed, ${fail} failed"
[[ "$fail" -eq 0 ]]