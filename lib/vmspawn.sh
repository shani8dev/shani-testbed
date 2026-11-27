# lib/vmspawn.sh — `vmspawn`: real UEFI boot under systemd-vmspawn — HOST-ONLY
#
#   vmspawn [--image=PATH | --iso=PATH] [--timeout=SECS] [--until=REGEX]
#           [--fail=REGEX] [--tpm=yes|no] [--secure-boot=no|yes] [--force]
#           [--commit] [--screenshot=FILE.ppm] [--screenshot-delay=S]
#
# THE GUEST'S WRITES ARE DISCARDED UNLESS YOU PASS --commit.
#
# The guest boots a qcow2 overlay backed by the image, so a boot cannot
# scribble on install.img - a sound default, since almost every question asked
# of this command is answered without persisting anything.
#
# But it makes an entire class of question unanswerable *by omission rather
# than by design*: anything where the boot is supposed to CHANGE the disk. A
# hook that rewrites loader.conf, a service that clears a marker, a deploy that
# flips a slot. Those tests do not fail. They read the pre-boot state, which is
# indistinguishable from the boot having done nothing.
#
# This cost a long stretch of a boot-hook investigation, which concluded - from
# three independent guest writes all missing from disk - that the hook's write
# was being lost. The hook was fine; the harness was throwing the result away.
# The symptom that gives it away: a guest that *deletes* a file and is then
# rebooted still finds the file.
#
# --commit writes the overlay back into the image. Opt-in, because it mutates
# the image.
#
# nspawn (enter/probe/verify-boot/app) can't exercise firmware, systemd-boot
# entry selection, the UKI or a TPM; qemu/iso/gui can, but are slow and
# interactive. systemd-vmspawn boots OVMF -> systemd-boot -> UKI with a swtpm
# TPM, and works with --kvm=no: the real shanios-gnome ISO reached its login
# prompt in ~4 minutes on a host with no /dev/kvm (2026-09-23).
#
# Runs the shani-builder image with systemd as PID 1 (vmspawn needs a system
# bus), installs qemu-base/edk2-ovmf/swtpm into it on demand (reusing
# cache/pacman_cache), and boots a qcow2 OVERLAY on top of the image. The
# overlay and the NVRAM/TPM state vmspawn creates next to it all live inside
# that throwaway container, so the image is never written and no new image
# files appear in disk/. Only disk/vmspawn-<name>-console.log is written.
#
# Default image: disk/install.img (from bootstrap). Refuses to boot an image
# that a harness run still has loop-attached, unless --force.
# Exit: 0 = --until matched, 1 = --fail matched / timeout, 2 = usage/setup.

_vmspawn_die() { printf '[vmspawn][ERROR] %s\n' "$*" >&2; exit 2; }

cmd_vmspawn() {
  if _in_container; then
    echo "vmspawn starts its own privileged container — run it on the HOST:" >&2
    echo "  test-env/test.sh vmspawn [--image=PATH|--iso=PATH] [--timeout=SECS]" >&2
    exit 2
  fi
  # Under TCG a niri boot reached its login prompt at the very end of a
  # 900-second wait - the machine was up, the harness gave up first.
  local image="" iso="" timeout=1800 tpm=yes secure_boot=no force=0 commit=0 screenshot="" screenshot_delay=20 arg
  local until_re='login:|Reached target .*(Multi-User|Graphical)'
  local fail_re='Kernel panic|You are in emergency mode|Entering emergency mode|dracut-initqueue.*timeout|Failed to mount /sysroot'
  for arg in "$@"; do
    case "$arg" in
      --image=*)       image="${arg#--image=}" ;;
      --iso=*)         iso="${arg#--iso=}" ;;
      --timeout=*)     timeout="${arg#--timeout=}" ;;
      --until=*)       until_re="${arg#--until=}" ;;
      --fail=*)        fail_re="${arg#--fail=}" ;;
      --tpm=*)         tpm="${arg#--tpm=}" ;;
      --secure-boot=*) secure_boot="${arg#--secure-boot=}" ;;
      --force)         force=1 ;;
      --commit)         commit=1 ;;
      --screenshot=*)   screenshot="${arg#--screenshot=}" ;;
      --screenshot-delay=*) screenshot_delay="${arg#--screenshot-delay=}" ;;
      *) _vmspawn_die "usage: vmspawn [--image=PATH|--iso=PATH] [--timeout=SECS] [--until=REGEX] [--fail=REGEX] [--tpm=yes|no] [--secure-boot=no|yes] [--force] [--commit] [--screenshot=FILE.ppm] [--screenshot-delay=S]" ;;
    esac
  done
  [[ -n "$image" && -n "$iso" ]] && _vmspawn_die "--image and --iso are mutually exclusive"
  [[ "$timeout" =~ ^[0-9]+$ ]] || _vmspawn_die "--timeout must be seconds"
  [[ "$screenshot_delay" =~ ^[0-9]+$ ]] || _vmspawn_die "--screenshot-delay must be seconds"
  command -v docker >/dev/null || _vmspawn_die "docker is required"

  local src
  src="$(realpath -m "${iso:-${image:-$INSTALL_IMG}}")"
  [[ -f "$src" ]] || _vmspawn_die "no such image: $src (bootstrap first, or pass --image/--iso)"
  if (( ! force )) && losetup -j "$src" 2>/dev/null | grep -q .; then
    _vmspawn_die "$src is loop-attached (a harness run is using it, or no 'clean' yet) — clean first, or pass --force"
  fi

  local name; name="$(basename "$src")"; name="${name%.*}"
  local log_file="${DATA_DIR}/vmspawn-${name}-console.log"
  local pacman_cache="${REPO_ROOT}/cache/pacman_cache/pkg"
  local builder="${SHANIOS_TEST_BUILDER_IMAGE:-shrinivasvkumbhar/shani-builder:latest}"
  local overlay="/var/tmp/vmspawn-${name}.qcow2"   # inside the container
  local kvm=no; local -a kvm_dev=()
  if [[ -e /dev/kvm ]]; then kvm=yes; kvm_dev=(--device /dev/kvm); fi
  mkdir -p "$DATA_DIR" "$pacman_cache"

  VMSPAWN_CONTAINER="shanios-vmspawn-$$"
  VMSPAWN_CAPTURE_DIR=""
  trap 'docker rm -f "$VMSPAWN_CONTAINER" >/dev/null 2>&1 || true; [[ -z "$VMSPAWN_CAPTURE_DIR" ]] || rm -rf -- "$VMSPAWN_CAPTURE_DIR"' EXIT
  local -a capture_mount=() qemu_env=() extra_packages=() qemu_extra=()
  if [[ -n "$screenshot" ]]; then
    screenshot=$(realpath -m "$screenshot")
    [[ "$screenshot" == *.ppm ]] || _vmspawn_die "--screenshot requires a .ppm path"
    VMSPAWN_CAPTURE_DIR=$(mktemp -d /tmp/shani-vm-capture.XXXXXX)
    capture_mount=(-v "${VMSPAWN_CAPTURE_DIR}:${VMSPAWN_CAPTURE_DIR}")
    extra_packages=(qemu-hw-display-virtio-gpu qemu-hw-display-virtio-vga)
    # Read-only console mode keeps serial logging and suppresses the host GUI.
    # A guest GPU and QMP socket let it draw and hand us its framebuffer anyway.
    qemu_extra=(-device virtio-vga "-qmp unix:${VMSPAWN_CAPTURE_DIR}/qmp.sock,server=on,wait=off")
    log "capture socket: ${VMSPAWN_CAPTURE_DIR}/qmp.sock"
  fi
  # systemd-vmspawn starts swtpm through systemd-socket-activate with its
  # control socket under /run/systemd/vmspawn. On this host (kernel 7.0) the
  # emulator cannot answer CMD_SET_DATAFD on that socket: "Could not send
  # response: Permission denied", qemu reports "Failed to send CMD_SET_DATAFD"
  # and the VM exits before the firmware ever starts. Measured with a blank
  # qcow2: chowning the TPM state dir did not help, while a swtpm whose control
  # channel is a plain path under /var/tmp works. So keep the guest TPM, but
  # serve it the way iso-install does: our own path-based swtpm, and tell
  # vmspawn not to start its own one.
  local tpm_dir="" vmspawn_tpm="$tpm"
  if [[ "$tpm" == yes ]]; then
    tpm_dir="/var/tmp/vmspawn-tpm-${name}"
    qemu_extra+=(-chardev "socket,id=chrtpm,path=${tpm_dir}/swtpm.sock" \
                 -tpmdev emulator,id=tpm0,chardev=chrtpm \
                 -device tpm-tis,tpmdev=tpm0)
    vmspawn_tpm=no
  fi
  if (( ${#qemu_extra[@]} )); then
    qemu_env=(-e "SYSTEMD_VMSPAWN_QEMU_EXTRA=${qemu_extra[*]}")
  fi
  log "vmspawn: ${src} (kvm=${kvm} tpm=${tpm} secure-boot=${secure_boot} timeout=${timeout}s)"
  log "console: ${log_file}"
  # The source is bind-mounted read-only so a boot cannot scribble on the image
  # through the filesystem -- except under --commit, which exists precisely to
  # write to it. qemu-img commit writes into the overlay's BACKING file, and that
  # path is refused by the kernel when the bind is :ro. Measured, not assumed:
  # a read-only bind gives `commit` exit 1 with the guest's write absent from the
  # base image. `-U` does NOT rescue it -- that bypasses image locks, not
  # filesystem permissions.
  local src_ro="ro" src_mode=""
  (( commit )) && src_ro="rw" && src_mode=" (--commit: the image is being written)"
  docker run -d --name "$VMSPAWN_CONTAINER" --privileged --cgroupns=host \
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /tmp \
    -v "$(dirname "$src"):/src:${src_ro}" -v "${pacman_cache}:/var/cache/pacman/pkg" "${kvm_dev[@]}" \
    "${capture_mount[@]}" --user root --entrypoint /usr/lib/systemd/systemd "$builder" >/dev/null \
    || _vmspawn_die "could not start the systemd container"
  [[ -n "$src_mode" ]] && log "vmspawn: source bind mounted rw$src_mode"

  local state="" i
  for (( i=0; i<60; i++ )); do
    state=$(docker exec "$VMSPAWN_CONTAINER" systemctl is-system-running 2>/dev/null || true)
    [[ "$state" == running || "$state" == degraded ]] && break
    sleep 2
  done
  [[ "$state" == running || "$state" == degraded ]] || _vmspawn_die "container systemd did not come up (${state:-none})"

  log "installing qemu-base edk2-ovmf swtpm openssh (cached after the first run)..."
  # -Sy only is not enough: upstream's openssl 4 moved while this builder image
  # still held packages built against libcrypto.so=3, so pacman refused the
  # transaction ("installing openssl breaks dependency ... required by
  # curl/pacman/sudo") and every vmspawn boot died before starting. -Syu takes
  # the whole container forward together; it is throwaway, so no host state is
  # changed.
  docker exec "$VMSPAWN_CONTAINER" pacman -Syu --noconfirm --needed qemu-base edk2-ovmf swtpm openssh "${extra_packages[@]}" >/dev/null \
    || _vmspawn_die "installing qemu/ovmf/swtpm failed"
  docker exec "$VMSPAWN_CONTAINER" qemu-img create -q -f qcow2 -F raw -b "/src/$(basename "$src")" "$overlay" \
    || _vmspawn_die "could not create the qcow2 overlay"

  if [[ -n "$tpm_dir" ]]; then
    # Fresh state inside the throwaway container: no inherited 0640 file from
    # another uid, which is what broke iso-install's second boot. The socket
    # must be a path, not the fd-based /run socket systemd-vmspawn uses.
    docker exec "$VMSPAWN_CONTAINER" mkdir -p "$tpm_dir/state" \
      || _vmspawn_die "vmspawn: could not create the TPM state directory"
    docker exec "$VMSPAWN_CONTAINER" chown -R tss:tss "$tpm_dir" \
      || _vmspawn_die "vmspawn: could not chown the TPM state directory to tss"
    docker exec "$VMSPAWN_CONTAINER" bash -c \
      "rm -f '$tpm_dir/swtpm.sock' '$tpm_dir/swtpm.log'; swtpm socket --tpm2 --tpmstate 'dir=$tpm_dir/state' --ctrl 'type=unixio,path=$tpm_dir/swtpm.sock' --log 'file=$tpm_dir/swtpm.log' >/dev/null 2>&1 &" \
      || _vmspawn_die "vmspawn: could not start swtpm"
    local tpm_wait
    for (( tpm_wait=0; tpm_wait<50; tpm_wait++ )); do
      docker exec "$VMSPAWN_CONTAINER" test -S "$tpm_dir/swtpm.sock" >/dev/null 2>&1 && break
      sleep 0.2
    done
    docker exec "$VMSPAWN_CONTAINER" test -S "$tpm_dir/swtpm.sock" >/dev/null 2>&1 \
      || _vmspawn_die "vmspawn: swtpm did not open its control socket: $(docker exec "$VMSPAWN_CONTAINER" tail -3 "$tpm_dir/swtpm.log" 2>/dev/null | tr '\n' ' ')"
  fi

  : > "$log_file"
  # Only an unbuffered `tr` in the live pipe: getty prints "login: " with no
  # trailing newline, and a line-buffered filter (the first version used sed)
  # holds that partial line until the pipe closes, so --until could never
  # match it. ANSI escapes are stripped only when printing the summary.
  docker exec "${qemu_env[@]}" "$VMSPAWN_CONTAINER" systemd-vmspawn --kvm="$kvm" --tpm="$vmspawn_tpm" --secure-boot="$secure_boot" \
      --register=no --console=read-only --cpus=4 --ram=4G --image-format=qcow2 -i "$overlay" 2>&1 \
    | stdbuf -o0 tr -d '\r' >> "$log_file" &
  local vm_pid=$! start rc=1 result
  start=$(date +%s); result="timeout after ${timeout}s"
  while :; do
    if grep -aqE "$fail_re" "$log_file"; then result="FAIL: $(grep -aoE "$fail_re" "$log_file" | head -1)"; rc=1; break; fi
    if grep -aqE "$until_re" "$log_file"; then result="OK: $(grep -aoE "$until_re" "$log_file" | head -1)"; rc=0; break; fi
    kill -0 "$vm_pid" 2>/dev/null || { result="VM exited before a match"; rc=1; break; }
    (( $(date +%s) - start >= timeout )) && break
    sleep 3
  done
  local elapsed=$(( $(date +%s) - start ))
  local capture_rc=0
  if [[ -n "$screenshot" ]]; then
    (( rc != 0 )) || sleep "$screenshot_delay"
    if [[ -S "${VMSPAWN_CAPTURE_DIR}/qmp.sock" ]]; then
      local frame="${VMSPAWN_CAPTURE_DIR}/frame.ppm"
      if docker exec -i "$VMSPAWN_CONTAINER" python3 - screendump "${VMSPAWN_CAPTURE_DIR}/qmp.sock" "$frame" < "${LIB_DIR}/qmp_client.py" \
         && [[ -s "$frame" ]] && cp -- "$frame" "$screenshot"; then
        # A QMP screendump of this guest shows fbcon's text on the virtio-vga
        # framebuffer even while niri runs: content/spread see "something drawn"
        # in those few glyph pixels and used to call it a UI frame. A frame that
        # cannot show the UI must fail here, not look like a captured greeter.
        local verdict
        verdict=$(python3 "${LIB_DIR}/visual_progress.py" ui "$screenshot" 2>&1 || true)
        if [[ "$verdict" == *'"verdict": "ui"'* ]]; then
          log "vmspawn framebuffer: $screenshot ($verdict)"
        else
          warn "vmspawn: captured $screenshot, but it is the VGA console, not a UI frame ($verdict)"
          capture_rc=1
        fi
      else
        warn "vmspawn: could not capture the framebuffer"
        capture_rc=1
      fi
    else
      warn "vmspawn: QMP capture socket never appeared"
      capture_rc=1
    fi
  fi
  docker exec "$VMSPAWN_CONTAINER" pkill -f qemu-system >/dev/null 2>&1 || true
  [[ -z "$tpm_dir" ]] || docker exec "$VMSPAWN_CONTAINER" pkill -f 'swtpm socket' >/dev/null 2>&1 || true
  kill "$vm_pid" 2>/dev/null || true

  # Wait for qemu to ACTUALLY be gone before touching the image.
  #
  # pkill is asynchronous: it signals and returns, and the commit below used to
  # run immediately after it, while qemu still had the backing file open. When
  # that happened `qemu-img commit` failed on the lock and the harness reported
  #
  #   --commit: qemu-img commit failed; the image is unchanged
  #
  # which names the commit and not the cause, and is exactly the "a test that
  # cannot fail" shape in reverse - a test that can fail for a reason that has
  # nothing to do with the thing under test. Observed on a boot whose guest
  # rebooted ITSELF: the in-boot recovery rewrote loader.conf, cleared the
  # marker, rebooted and reached a login prompt, and every on-disk check then
  # read the PRE-boot state, because the commit had lost the race and the
  # harness said so in a sentence about qemu-img.
  #
  # Bounded, so a qemu that will not die cannot hang the harness.
  for _ in $(seq 1 30); do
    docker exec "$VMSPAWN_CONTAINER" pgrep -f qemu-system >/dev/null 2>&1 || break
    sleep 1
  done

  # The guest booted a qcow2 OVERLAY backed by the image, and everything it
  # wrote went there. By default that overlay is thrown away, which is the
  # right default: a boot must not be able to scribble on install.img, and
  # almost every question asked of this command ("does it boot", "what did the
  # console say") is answered without persisting anything.
  #
  # But it makes a whole class of question unanswerable by omission rather
  # than by design: anything where the boot is supposed to CHANGE the disk -
  # a hook that rewrites loader.conf, a service that writes a marker, a deploy
  # that flips a slot. Those tests do not fail; they silently read the
  # pre-boot state, which looks exactly like the boot having done nothing.
  #
  # --commit opts into writing the overlay back into the image. It is opt-in
  # for that reason: it mutates the image.
  #
  # No flags. `commit` already writes into the backing file -- that is what it is
  # for -- and the two flags this originally carried were both wrong:
  # `-r` is --rate-limit (so the `-f` after it was parsed as the limit's
  # argument: "Invalid rate limit specified: '-f'", exit 1), and `-f` is not
  # needed to name a format here. Measured in the builder image.
  if (( commit )); then
    if docker exec "$VMSPAWN_CONTAINER" qemu-img commit "$overlay" >/dev/null 2>&1; then
      log "committed the guest's writes into $(basename "$src") (--commit)"
    else
      _vmspawn_die "--commit: qemu-img commit failed; the image is unchanged"
    fi
  else
    log "guest writes discarded (qcow2 overlay not committed) - use --commit to keep them"
  fi
  # A TCG guest can flush its login prompt only as qemu shuts down, after the
  # live poll ran out. Judge the final console too, but never overturn a real
  # FAIL from fail_re.
  if [[ "$result" == timeout* || "$result" == "VM exited before a match" ]] \
     && grep -aqE "$until_re" "$log_file"; then
    result="OK: $(grep -aoE "$until_re" "$log_file" | head -1) (logged at shutdown)"
    rc=0
  fi
  log "vmspawn ${result} (${elapsed}s)"
  sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$log_file" \
    | grep -aE 'Linux version|systemd-boot|Welcome to|tpm0|Trusted Platform|Reached target|login:|emergency|panic' \
    | cut -c1-140 | tail -12 | sed 's/^/  | /' || true
  (( rc == 0 && capture_rc == 0 ))
}
