# lib/isoinstall.sh — `iso-install`: install from a real ISO the way a user
# does, then boot the result through firmware.
#
#   iso-install -p <profile> --iso=<iso-latest|iso-stable|YYYYMMDD|file.iso>
#               [--encrypted] [--live-timeout=S] [--install-timeout=S]
#               [--boot-timeout=S] [--boot-only [--reset-firmware]] [--osk-robot] [--disk-size=BYTES]
#               [--disk-bus=virtio|usb|uas|ehci] [--boot-disk-bus=BUS]
#               [--boot-gpu=std|virtio|virgl|spice] [--acpi-s3] [--wake-after=S]
#
# --boot-gpu=spice: the guest gets virtio-vga on a SPICE display, the way
# virt-manager sets up a desktop VM, with the spicevmc channel
# (com.redhat.spice.0) that carries the client's window size. A real
# remote-viewer connects from a private Xvfb, and during --console-exec every
# "TESTBED_RESIZE WxH" line the guest prints resizes that viewer's window
# (xdotool; no window manager to refuse it). boot-probes/spice-resize.sh asks
# for sizes and reports whether niri followed (shani-repo issue #1).
#
# --acpi-s3: offer the guest ACPI S3 (suspend-to-RAM) as well as s2idle, so
# boot-probes/suspend-facts.sh can test both sleep states (q35's ICH9-LPC).
# --wake-after=S: during --console-exec, S seconds after each TESTBED_SLEEPING
# line the guest prints on hvc0, press the ACPI power button (QMP) - unless the
# guest has printed TESTBED_AWAKE since, because a press on a running guest
# powers it off. Measured 2026-12-18 on q35/OVMF/TCG: the RTC alarm wakes S3
# but never s2idle (rtc_cmos.use_acpi_alarm already N), a PS/2 key does not
# wake s2idle either; the power button does, and the kernel reports a waking
# press as KEY_WAKEUP, so logind does not power off.
#
# --boot-only: skip 1-2 and boot the disk the last iso-install installed,
# with its NVRAM and TPM state (debugging the firmware boot without a
# 20+ min reinstall under TCG).
#
# 1. The ISO boots under OVMF (UEFI) with a software TPM and disk/install.img
#    as a blank virtio disk: firmware, the ISO's bootloader, its kernel and
#    initramfs, the archiso live root - nothing faked.
# 2. In the live session, through the ISO's own qemu-guest-agent, the
#    installer runs exactly as os-installer runs it (read from its source,
#    installation_scripting.py / envvar_creator.py): `/bin/bash
#    /etc/os-installer/scripts/<step>.sh` for prepare, install, configure;
#    as the live user (`shani`, wheel); in a pty; cwd /; an environment of
#    ONLY that step's OSI_* variables. So the ISO's own scripts, tools and
#    kernel do the install - not the builder container's.
# 3. The installed disk boots under the same firmware NVRAM and TPM (the
#    boot entries configure.sh wrote are what OVMF finds): systemd-boot ->
#    the signed UKI -> userspace. Its serial console goes to disk/ via
#    systemd-stub's SMBIOS kernel-cmdline-extra (console=ttyS0 only).
#
# What is NOT clicked: the os-installer GUI pages themselves (they only
# collect the OSI_* values). Secure Boot stays off: shim/MOK enrollment
# needs MokManager at the console.
#
# install.img is left in place, so enter/verify-boot/slot-test/upgrade/
# rollback continue on the firmware-installed disk (`gate` does).

ISOVM_DIR_NAME="isovm"

# `-vga std` gives the guest only card0 and NO render node. A virtio-vga card
# on its own becomes card1 and niri finds no output on it. Keep the std card
# as card0 (the one niri probes) AND add virtio-vga for its render node.
# QMP screendump still sees card0, so this is also the scanout we can capture.
ISOVM_GPU_ARGS=(-vga std)
ISOVM_ACPI_ARGS=()   # --acpi-s3

_isovm_tools() {
  local missing=()
  command -v qemu-system-x86_64 >/dev/null || missing+=(qemu-base)
  command -v swtpm >/dev/null || missing+=(swtpm)
  [[ -f /usr/share/edk2/x64/OVMF_CODE.4m.fd || -f /usr/share/edk2/x64/OVMF_CODE.fd ]] || missing+=(edk2-ovmf)
  command -v python3 >/dev/null || missing+=(python)
  (( ${#missing[@]} )) || return 0
  # Only the CACHE is persistent (it is bind-mounted); the builder container is
  # --rm, so the installation itself is discarded and redone on every run. As of
  # the shani-builder image carrying qemu-base/edk2-ovmf/swtpm this list is
  # normally empty; the fallback is what runs on an older image.
  log "iso-install: installing ${missing[*]} into the builder container (cache only - the --rm container discards the install)"
  local try
  for try in 1 2 3; do
    pacman -Sy --needed --noconfirm "${missing[@]}" && return 0
    warn "pacman failed (try ${try}/3)"; sleep 20
  done
  die "iso-install: could not install ${missing[*]}"
}

_isovm_ovmf() {
  local d=/usr/share/edk2/x64
  if [[ -f $d/OVMF_CODE.4m.fd ]]; then ISOVM_CODE=$d/OVMF_CODE.4m.fd; ISOVM_VARS_TEMPLATE=$d/OVMF_VARS.4m.fd
  else ISOVM_CODE=$d/OVMF_CODE.fd; ISOVM_VARS_TEMPLATE=$d/OVMF_VARS.fd; fi
}

_isovm_qga() {  # <cmd> [timeout] — run as root in the guest, print output, return its rc
  python3 "${LIB_DIR}/qmp_client.py" qga-exec "${ISOVM}/qga.sock" "$1" "${2:-60}"
}

_isovm_qmp() {  # <qmp-command> — fire and forget
  python3 - "${ISOVM}/qmp.sock" "$1" <<'PY' 2>/dev/null || true
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(5); s.connect(sys.argv[1])
f = s.makefile("rw")
f.readline()
for cmd in ("qmp_capabilities", sys.argv[2]):
    f.write(json.dumps({"execute": cmd}) + "\n"); f.flush(); f.readline()
PY
}

# The target disk's qemu devices for a bus (--disk-bus / --boot-disk-bus).
# virtio is the default. The USB ones model an external SSD (user report
# 2026-10-08: an unencrypted plasma install to a USB SSD hung in the dracut
# initqueue): usb = usb-storage (BOT) on xHCI, uas = USB Attached SCSI on
# xHCI (most SSD enclosures), ehci = usb-storage on a USB 2 EHCI controller.
# Every bus keeps serial=shanitarget, which the live runner looks the disk up
# by. Installing on one bus and booting on another is a different port or
# controller on the same machine - the case a hostonly initramfs can miss.
_isovm_disk_args() {  # <bus> -> ISOVM_DISK_ARGS
  local tgt=(-drive "file=${INSTALL_IMG},if=none,id=target,format=raw")
  case "$1" in
    virtio) ISOVM_DISK_ARGS=("${tgt[@]}" -device "virtio-blk-pci,drive=target,serial=shanitarget,bootindex=2") ;;
    usb)    ISOVM_DISK_ARGS=("${tgt[@]}" -device qemu-xhci,id=tgtxhci -device "usb-storage,bus=tgtxhci.0,drive=target,serial=shanitarget,removable=off,bootindex=2") ;;
    uas)    ISOVM_DISK_ARGS=("${tgt[@]}" -device qemu-xhci,id=tgtxhci -device usb-uas,id=tgtuas,bus=tgtxhci.0,serial=shanitarget
                             -device "scsi-hd,bus=tgtuas.0,scsi-id=0,lun=0,drive=target,serial=shanitarget,bootindex=2") ;;
    ehci)   ISOVM_DISK_ARGS=("${tgt[@]}" -device usb-ehci,id=tgtehci -device "usb-storage,bus=tgtehci.0,drive=target,serial=shanitarget,removable=off,bootindex=2") ;;
    *) die "iso-install: unknown disk bus '$1' (virtio|usb|uas|ehci)" ;;
  esac
}

# <label> <console-log> <boot-from: iso|disk> — starts swtpm + qemu in the
# background; sets ISOVM_PID / ISOVM_TPM_PID.
# QEMU under KVM can segfault on some CI hosts (Promote Latest to Stable
# 46288542295, qemu-system-x86_64 core dumped in iso:first-login). A TCG boot
# is slower but exercises the same image, so CI can opt out of KVM with
# SHANIOS_TEST_ISOVM_TCG=1 (forwarded by run_in_container.sh).
_isovm_accel() {
  if [[ -n "${SHANIOS_TEST_ISOVM_TCG:-}" ]]; then
    ACCEL_ARGS=(-accel tcg)
  elif [[ -w "${SHANIOS_TEST_KVM_PATH:-/dev/kvm}" ]]; then
    ACCEL_ARGS=(-accel kvm -cpu host)
  else
    ACCEL_ARGS=(-accel tcg)
  fi
}

_isovm_start() {
  local label="$1" console="$2" from="$3"
  # swtpm.log too: one left by an earlier run (another uid, e.g. vmspawn's
  # swtpm) made swtpm exit at once with "Could not open logfile for writing",
  # and qemu then failed on the missing socket with no hint why
  rm -f "${ISOVM}"/{qga,qmp,swtpm,serial,debug,spice}.sock "${ISOVM}/swtpm.log"
  # The TPM state must belong to whoever runs swtpm now. swtpm drops its
  # capabilities, so root cannot read a 0640 tpm2-00.permall a previous run
  # left owned by another uid - and every firmware boot after the first died
  # with "TPM result for CMD_INIT: 0x101" (swtpm.log: "opening ...permall for
  # read, Permission denied"), found 2026-10-01.
  mkdir -p "${ISOVM}/tpm"
  chown -R "$(id -u):$(id -g)" "${ISOVM}/tpm" 2>/dev/null || true
  # 9>&- closes the dispatcher's disk-lock descriptor in these two: both are VMs
  # that outlive the harness command by design (the firmware boot is inspected
  # after it finishes), and an inherited descriptor would hold an flock on the
  # test disk with no harness process behind it. See the comment in `testbed`.
  swtpm socket --tpm2 --tpmstate "dir=${ISOVM}/tpm" \
    --ctrl "type=unixio,path=${ISOVM}/swtpm.sock" --log "file=${ISOVM}/swtpm.log" 9>&- &
  ISOVM_TPM_PID=$!
  local i; for (( i=0; i<50; i++ )); do [[ -S "${ISOVM}/swtpm.sock" ]] && break; sleep 0.2; done
  [[ -S "${ISOVM}/swtpm.sock" ]] \
    || die "iso-install: swtpm did not start: $(tail -3 "${ISOVM}/swtpm.log" 2>/dev/null | tr '\n' ' ')"
  local -a accel=() media=() dbg=() display=(-display none) qemu_env=()
  _isovm_accel; accel=("${ACCEL_ARGS[@]}")
  if [[ "${ISOVM_GPU_ARGS[*]}" == *virtio-vga-gl* ]]; then
    APP_OUT="$ISOVM"
    _app_start_display virtual 1280x800
    # CI repeatedly lost the QEMU process during first setup with SDL/GL.
    # Use GTK's GL display on the private X server for the same guest GPU.
    display=(-display gtk,gl=on)
    qemu_env=("DISPLAY=$APP_DISPLAY" "GDK_BACKEND=x11" "LIBGL_ALWAYS_SOFTWARE=1")
  fi
  local -a spice=()
  if [[ -n "${ISOVM_SPICE:-}" ]]; then
    spice=(-spice "unix=on,addr=${ISOVM}/spice.sock,disable-ticketing=on"
           -chardev spicevmc,id=vdagent0,name=vdagent
           -device virtserialport,chardev=vdagent0,name=com.redhat.spice.0)
  fi
  if [[ "$from" == iso ]]; then _isovm_disk_args "${ISOVM_DISK_BUS:-virtio}"
  else _isovm_disk_args "${ISOVM_BOOT_DISK_BUS:-${ISOVM_DISK_BUS:-virtio}}"; fi

  if [[ "$from" == iso ]]; then
    media=(-drive "file=${ISO_FILE},if=none,id=cd,media=cdrom,readonly=on" -device ide-cd,drive=cd,bus=ide.0,bootindex=1)
  else
    # systemd-stub appends this SMBIOS string to the UKI's command line
    # (Secure Boot is off): the only change to the booted system - console
    # output only. loglevel=6 undoes `quiet` for notices, so the kernel's
    # "Command line:" (which slot booted) reaches the console.
    # (",," is qemu's escape for a literal comma inside an option value)
    local extra="console=ttyS0,,115200 loglevel=6"
    # --console-exec: a root shell (systemd's own debug shell) on a virtio
    # console, /dev/hvc0 - no login, nothing changed on the installed
    # system; only on such boots, so a normal boot stays what a user boots.
    # Not a second serial port: OVMF takes that as another console and the
    # boot menu stopped counting down (the machine never booted).
    if [[ -n "${ISOVM_CONSOLE_EXEC:-}" ]]; then
      # serial-getty@hvc0 masked: a getty on the same tty took it over again
      # and again, each debug shell respawned and got a slice of the typed
      # line, and a mangled command still reported CE_RC=0 (see below)
      extra+=" systemd.debug_shell=/dev/hvc0 systemd.mask=serial-getty@hvc0.service"
      : > "${ISOVM}/debug-console.log"
      dbg=(-chardev "socket,id=dbg0,path=${ISOVM}/debug.sock,server=on,wait=off,logfile=${ISOVM}/debug-console.log"
           -device virtconsole,chardev=dbg0)  # after -device virtio-serial below
    fi
    media+=(-smbios "type=11,value=io.systemd.stub.kernel-cmdline-extra=${extra}")
  fi
  : > "$console"
  log "iso-install: ${label} ($([[ ${accel[1]} == kvm ]] && echo KVM || echo 'TCG, slow'); console ${console})"
  env "${qemu_env[@]}" qemu-system-x86_64 -name "shanios-${label}" -machine q35 -smp 4 -m "${QEMU_MEM:-4096}" "${accel[@]}" \
    -drive "if=pflash,format=raw,readonly=on,file=${ISOVM_CODE}" \
    -drive "if=pflash,format=raw,file=${ISOVM}/OVMF_VARS.fd" \
    -chardev "socket,id=chrtpm,path=${ISOVM}/swtpm.sock" -tpmdev emulator,id=tpm0,chardev=chrtpm -device tpm-tis,tpmdev=tpm0 \
    "${ISOVM_DISK_ARGS[@]}" \
    "${media[@]}" \
    -chardev "socket,path=${ISOVM}/qga.sock,server=on,wait=off,id=qga0" \
    -device virtio-serial -device virtserialport,chardev=qga0,name=org.qemu.guest_agent.0 \
    "${dbg[@]}" "${spice[@]}" \
    -qmp "unix:${ISOVM}/qmp.sock,server=on,wait=off" \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    -chardev "socket,id=ser0,path=${ISOVM}/serial.sock,server=on,wait=off,logfile=${console}" -serial chardev:ser0 \
    "${ISOVM_GPU_ARGS[@]}" "${ISOVM_ACPI_ARGS[@]}" -device qemu-xhci,id=osktab -device usb-tablet,bus=osktab.0 "${display[@]}" -monitor none \
    >"${ISOVM}/qemu-${label}.log" 2>&1 9>&- &
  ISOVM_PID=$!
  [[ -n "${ISOVM_SPICE:-}" ]] && _isovm_spice_viewer
  return 0
}

# pacman -S in the builder, whose sync database is as old as its image: when a
# version it names has left the mirrors (spice-gtk 0.43-2, 2026-12-24) the
# same versions come from the Arch Linux Archive, which keeps every build.
# Not -Sy: a fresh database asked for qemu modules newer than the image's qemu.
_isovm_pacman() {
  pacman -S --needed --noconfirm "$@" >/dev/null 2>&1 && return 0
  local n f; local -a urls=()
  while read -r n f; do
    [[ -n "$f" ]] && urls+=("https://archive.archlinux.org/packages/${n:0:1}/${n}/${f}")
  done < <(pacman -Sp --needed --print-format '%n %f' "$@" 2>/dev/null)
  (( ${#urls[@]} )) || { pacman -S --needed --noconfirm "$@"; return; }
  log "iso-install: ${#urls[@]} packages from the Arch Linux Archive (the mirrors moved on)"
  pacman -U --needed --noconfirm "${urls[@]}" >/dev/null
}

# --boot-gpu=spice: remote-viewer on a private X display, as a person's
# virt-manager window would be. Auto resize is the viewer's default.
_isovm_spice_viewer() {
  local i
  for (( i=0; i<100; i++ )); do [[ -S "${ISOVM}/spice.sock" ]] && break; sleep 0.2; done
  [[ -S "${ISOVM}/spice.sock" ]] || { warn "spice: QEMU opened no SPICE socket"; return 0; }
  if [[ -z "${APP_XVFB_PID:-}" ]]; then
    APP_OUT="$ISOVM"
    _app_start_display virtual 1920x1200
  fi
  DISPLAY="$APP_DISPLAY" remote-viewer "spice+unix://${ISOVM}/spice.sock" \
    >"${ISOVM}/remote-viewer.log" 2>&1 9>&- &
  ISOVM_VIEWER_PID=$!
  log "iso-install: remote-viewer on ${APP_DISPLAY} (SPICE, auto resize)"
}

# During --console-exec: resize the viewer's window to each size the guest
# asks for with a "TESTBED_RESIZE WxH" line on hvc0.
_isovm_resizer() {  # <log> <offset>
  local seen=0 n want w
  while kill -0 "$ISOVM_PID" 2>/dev/null; do
    n=$(_isovm_count "$1" "$2" TESTBED_RESIZE)
    if (( n > seen )); then
      seen=$n
      want=$(tail -c +"$(( $2 + 1 ))" "$1" | sed 's/\r//g' | grep -aoE 'TESTBED_RESIZE [0-9]+x[0-9]+' | sed -n "${seen}p" | cut -d' ' -f2)
      w=$(DISPLAY="$APP_DISPLAY" xdotool search --sync --onlyvisible --class remote-viewer 2>/dev/null | tail -1)
      if [[ -n "$w" && -n "$want" ]]; then
        DISPLAY="$APP_DISPLAY" xdotool windowsize "$w" "${want%x*}" "${want#*x}"
        log "iso-install: spice: viewer window -> ${want} (request #${seen})"
      else
        warn "spice: request #${seen} '${want}' but no remote-viewer window"
      fi
    fi
    sleep 1
  done
}

# Graceful: ACPI power button, then up to 180s, then quit.
_isovm_stop() {
  local i
  if kill -0 "$ISOVM_PID" 2>/dev/null; then
    _isovm_qmp system_powerdown
    for (( i=0; i<180; i++ )); do kill -0 "$ISOVM_PID" 2>/dev/null || break; sleep 1; done
    if kill -0 "$ISOVM_PID" 2>/dev/null; then
      warn "iso-install: guest did not power off in 180s - quitting qemu"
      _isovm_qmp quit; sleep 3; kill "$ISOVM_PID" 2>/dev/null || true
    fi
  fi
  wait "$ISOVM_PID" 2>/dev/null || true
  kill "$ISOVM_TPM_PID" 2>/dev/null || true; wait "$ISOVM_TPM_PID" 2>/dev/null || true
  if [[ -n "${ISOVM_VIEWER_PID:-}" ]]; then
    kill "$ISOVM_VIEWER_PID" 2>/dev/null || true; wait "$ISOVM_VIEWER_PID" 2>/dev/null || true
    unset ISOVM_VIEWER_PID
  fi
  if [[ -n "${APP_XVFB_PID:-}" ]]; then
    kill "$APP_XVFB_PID" 2>/dev/null || true
    wait "$APP_XVFB_PID" 2>/dev/null || true
    unset APP_XVFB_PID
  fi
}

# The script run inside the live session: os-installer's invocation of
# prepare/install/configure (see the header). <profile> <encrypted 0|1>
_isovm_runner() {
  local profile="$1" encrypted="$2"
  local pin="${SHANIOS_TEST_LUKS_PIN:-shanios-test-passphrase}"
  local -a inst_env=(
    "OSI_DESKTOP=${profile}" "OSI_LOCALE=${SHANIOS_TEST_OSI_LOCALE:-en_US.UTF-8}"
    "OSI_KEYBOARD_LAYOUT=${SHANIOS_TEST_OSI_KEYBOARD:-us}" "OSI_DEVICE_PATH=@DEV@"
    "OSI_DEVICE_IS_PARTITION=0" "OSI_DEVICE_EFI_PARTITION=" "OSI_USE_ENCRYPTION=${encrypted}"
    "OSI_ENCRYPTION_PIN=$( (( encrypted )) && echo "$pin")"
  )
  local -a conf_env=(
    "OSI_USER_NAME=${SHANIOS_TEST_OSI_USER_NAME:-Test User}" "OSI_USER_USERNAME=${SHANIOS_TEST_OSI_USERNAME:-testuser}"
    "OSI_USER_AUTOLOGIN=${SHANIOS_TEST_OSI_AUTOLOGIN:-0}" "OSI_USER_PASSWORD=${SHANIOS_TEST_OSI_USER_PASSWORD:-testpass123}"
    "OSI_ROOT_PASSWORD=${SHANIOS_TEST_OSI_ROOT_PASSWORD:-}" "OSI_FORMATS=${SHANIOS_TEST_OSI_FORMATS:-en_US.UTF-8}"
    "OSI_TIMEZONE=${SHANIOS_TEST_OSI_TIMEZONE:-UTC}" "OSI_ADDITIONAL_SOFTWARE=" "OSI_ADDITIONAL_FEATURES="
  )
  local q_inst q_conf
  q_inst=$(printf '%q ' "${inst_env[@]}"); q_conf=$(printf '%q ' "${conf_env[@]}")
  q_inst=${q_inst//@DEV@/'$dev'}   # expanded in the guest
  # Runs detached in the guest (a guest-exec must not outlive its timeout).
  # Progress also goes to the serial console, so the host log shows it live.
  cat <<EOF
set -u
# by serial, whatever the bus (virtio-shanitarget, usb-..._shanitarget-0:0, ...). For
# USB, udev names the disk from the USB device's serial, so usb-uas carries it too.
for _ in \$(seq 30); do
  dev=\$(ls /dev/disk/by-id/ 2>/dev/null | grep shanitarget | grep -v -- '-part[0-9]' | head -1); [ -n "\$dev" ] && break; sleep 1
done
[ -n "\$dev" ] && dev=\$(readlink -f "/dev/disk/by-id/\$dev") || { echo "no target disk (by-id: \$(ls /dev/disk/by-id/ | tr '\\n' ' '))" > /tmp/osi/fatal; exit 1; }
user=\$(getent group wheel | cut -d: -f4 | cut -d, -f1); user=\${user:-shani}
cd /
step() {  # <name> <env...>
  local n=\$1; shift
  echo "OSI-STEP \$n start (dev=\$dev user=\$user)" | tee /dev/ttyS0
  local q=""; (( \$# )) && q=\$(printf '%q ' "\$@")   # prepare gets none
  script -qefc "runuser -u \$user -- env -i \$q /bin/bash /etc/os-installer/scripts/\$n.sh" /tmp/osi/\$n.log >/dev/null 2>&1
  local rc=\$?
  echo \$rc > /tmp/osi/\$n.rc
  echo "OSI-STEP \$n rc=\$rc" | tee /dev/ttyS0
  return \$rc
}
# "finished" only after all three succeeded: the host treats it as success
step prepare && step install ${q_inst} && step configure ${q_inst} ${q_conf} \\
  && echo done > /tmp/osi/finished
EOF
}

# Boot disk/install.img under the firmware NVRAM + TPM iso-install left
# (the boot entries configure.sh wrote are what OVMF finds). <timeout>
# Types into the serial console (a user at the keyboard): <text>
_isovm_type() {  # <text> [socket]
  python3 - "${2:-${ISOVM}/serial.sock}" "$1" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.settimeout(5); s.connect(sys.argv[1])
# one key at a time: plymouth's serial prompt took 2 of a burst-written
# passphrase ("*", "**") and dropped the rest, then waited forever
for ch in sys.argv[2].encode() + b"\r":
    s.sendall(bytes([ch])); time.sleep(0.15)
s.close()
PY
}

# Types a file's lines into a logged-in shell (a shell reads bursts fine -
# only plymouth's prompt needed one key at a time). <file>
_isovm_type_lines() {  # <file> [socket]
  python3 - "${2:-${ISOVM}/serial.sock}" "$1" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.settimeout(30); s.connect(sys.argv[1])
for line in open(sys.argv[2], "rb"):
    s.sendall(line.rstrip(b"\n") + b"\r"); time.sleep(0.02)
s.close()
PY
}

# What the console showed since <offset> (the last 20 lines): why a step stalled
_isovm_console_tail() {  # <log> <offset>
  log "iso-install: console since the last step:"
  tail -c +"$(( $2 + 1 ))" "$1" | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r//g' | grep -av -e '^\s*$' -e '\$\$\$' -e '[.:`]\s*[,.:;\$()]\{4\}' | tail -25 | cut -c1-160 | sed 's/^/  > /' || true
}

# Wait until <regex> appears in <log> after byte <offset>; <timeout> s.
_isovm_wait_log() {  # <log> <offset> <regex> <timeout>
  local t0; t0=$(date +%s)
  until tail -c +"$(( $2 + 1 ))" "$1" 2>/dev/null | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' | grep -aqE "$3"; do
    (( $(date +%s) - t0 < $4 )) || return 1
    kill -0 "$ISOVM_PID" 2>/dev/null || return 1
    sleep 2
  done
}

# --console-exec: run <cmd> as root in systemd's debug shell on hvc0 (see
# _isovm_start) - the real firmware-booted system, TPM and all, without a
# login (the ISO installer creates no user: skip_user). Prints the output;
# returns the command's exit status.
_isovm_console_exec() {  # <boot log (unused)> <cmd> <timeout>
  local log="${ISOVM}/debug-console.log" sock="${ISOVM}/debug.sock" cmd="$2" to="$3" off b64 rc
  off=0
  # the debug shell starts with the boot; wait until it really runs commands
  local i
  for (( i=0; i<30; i++ )); do
    _isovm_type 'echo CE_SHELL_$((6*7))' "$sock" 2>/dev/null || true
    _isovm_wait_log "$log" "$off" 'CE_SHELL_42' 10 && break
  done
  (( i < 30 )) || { _isovm_console_tail "$log" 0; warn "console-exec: no debug shell on hvc0"; return 92; }
  # --console-put LOCAL:REMOTE: base64 lines through a heredoc (each line
  # far below the tty's 4096-byte canonical limit)
  local put src dst tmpb
  for put in ${ISOVM_CONSOLE_PUT:-}; do
    src=${put%%:*}; dst=${put#*:}
    [[ -f "$src" ]] || { warn "console-put: no ${src}"; return 95; }
    tmpb=$(mktemp); { echo "base64 -d > '${dst}' <<'__CE_B64__'"; base64 -w76 "$src"; echo "__CE_B64__"; } > "$tmpb"
    off=$(stat -c %s "$log")
    _isovm_type_lines "$tmpb" "$sock"; rm -f "$tmpb"
    _isovm_type "sha256sum '${dst}' | cut -c1-16; echo CE_PUT_DONE" "$sock"
    _isovm_wait_log "$log" "$off" '^CE_PUT_DONE' 300 || { _isovm_console_tail "$log" "$off"; warn "console-put: ${dst} did not arrive"; return 96; }
    log "iso-install: console-put ${src##*/} -> ${dst} (sha256 here $(sha256sum "$src" | cut -c1-16))"
  done
  # base64: no quoting of <cmd> on a typed command line; the marker is only
  # produced by the shell expanding $? - the echoed typed line shows it raw
  # The script runs only if it arrived intact: a getty sharing hvc0 once
  # handed the shell just the tail of this line, base64 -d wrote an empty
  # script, and `bash` of nothing returned CE_RC=0 - a check that never ran
  # read as a pass. A mismatch is CE_RC=97. No pager, no stdin: on the
  # debug shell's tty `systemctl --failed` opened less and waited for a key.
  local sum
  b64=$(printf '%s' "$cmd" | base64 -w0)
  sum=$(printf '%s' "$cmd" | sha256sum | cut -c1-16)
  off=$(stat -c %s "$log")
  local wpid=""
  if [[ -n "${ISOVM_WAKE_AFTER:-}" ]]; then
    _isovm_waker "$log" "$off" "$ISOVM_WAKE_AFTER" & wpid=$!
  elif [[ -n "${ISOVM_SPICE:-}" ]]; then
    _isovm_resizer "$log" "$off" & wpid=$!
  fi
  _isovm_type "echo $b64 | base64 -d > /tmp/ce.sh; if [ \"\$(sha256sum < /tmp/ce.sh | cut -c1-16)\" = $sum ]; then SYSTEMD_PAGER=cat PAGER=cat bash /tmp/ce.sh 2>&1 </dev/null; else (exit 97); fi; echo CE_RC=\$?_END" "$sock"
  local got=0
  _isovm_wait_log "$log" "$off" 'CE_RC=[0-9]+_END' "$to" && got=1
  if [[ -n "$wpid" ]]; then kill "$wpid" 2>/dev/null || true; wait "$wpid" 2>/dev/null || true; fi
  if (( ! got )); then
    _isovm_console_tail "$log" "$off"
    if kill -0 "$ISOVM_PID" 2>/dev/null; then
      warn "console-exec: no result in ${to}s"
    else
      rc=0
      wait "$ISOVM_PID" || rc=$?
      warn "console-exec: QEMU exited before the guest returned a result (status ${rc})"
      tail -n 20 "${ISOVM}/qemu-installed.log" >&2
    fi
    return 93
  fi
  rc=$(tail -c +"$(( off + 1 ))" "$log" | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' | grep -aoE 'CE_RC=[0-9]+_END' | tail -1 | tr -cd '0-9')
  log "iso-install: console-exec output (rc=${rc}):"
  tail -c +"$(( off + 1 ))" "$log" | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r//g' \
    | grep -av -e 'base64 -d > /tmp/ce.sh' -e 'CE_RC=' | sed 's/^/  $ /' || true
  [[ "$rc" == 97 ]] && warn "console-exec: the command arrived mangled on hvc0 and was not run"
  return "${rc:-94}"
}

# --wake-after: the power button <secs> after each new TESTBED_SLEEPING line
# the guest prints on hvc0 (after byte <offset>), only while that sleep has no
# TESTBED_AWAKE yet; ends with QEMU or when killed.
_isovm_count() { tail -c +"$(( $2 + 1 ))" "$1" 2>/dev/null | grep -ac "$3" || true; }
_isovm_waker() {  # <log> <offset> <secs>
  local seen=0 n
  while kill -0 "$ISOVM_PID" 2>/dev/null; do
    n=$(_isovm_count "$1" "$2" TESTBED_SLEEPING)
    if (( n > seen )); then
      seen=$n; sleep "$3"
      if (( $(_isovm_count "$1" "$2" TESTBED_AWAKE) < seen )); then
        _isovm_qmp system_powerdown
        log "iso-install: --wake-after: power button ${3}s into sleep #${seen}"
      else
        log "iso-install: --wake-after: sleep #${seen} already woke on its own"
      fi
    fi
    sleep 1
  done
}

# --console-get REMOTE:LOCAL: base64 the file out of the booted machine's
# debug console. QMP screendump sees the VGA text console, not the DRM
# framebuffer a Wayland compositor paints, so a real niri screenshot has to be
# taken inside the session (grim) and handed back this way.
_isovm_console_get() {  # <remote> <local>
  local remote="$1" out="$2" log="${ISOVM}/debug-console.log" sock="${ISOVM}/debug.sock" off
  off=$(stat -c %s "$log" 2>/dev/null || echo 0)
  # Markers are produced by shell arithmetic: the typed line carries
  # $((6*7)), not 42, so it cannot satisfy the wait or the extractor.
  _isovm_type "echo CE_GET_\$((6*7))_BEGIN; base64 -w76 '${remote}'; echo CE_GET_\$((6*7))_DONE" "$sock" || return 96
  _isovm_wait_log "$log" "$off" 'CE_GET_[0-9]+_DONE' 300 || {
    _isovm_console_tail "$log" "$off"
    warn "console-get: no CE_GET_DONE for ${remote}"
    return 97
  }
  tail -c +"$(( off + 1 ))" "$log" | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r//g' \
    | awk '/^CE_GET_[0-9]+_BEGIN$/{on=1;next} /^CE_GET_[0-9]+_DONE$/{on=0} on' | base64 -d > "$out" || return 98
  [[ -s "$out" ]] || { warn "console-get: ${remote} came back empty"; return 98; }
  return 0
}

_isovm_boot_installed() {  # <timeout> [expected slot]
  local boot_to="$1" expect="${2:-}" boot_log="${DATA_DIR}/iso-install-boot-console.log"
  local until_re='login:|Reached target .*(Graphical Interface|Multi-User System)'
  local fail_re='Kernel panic|emergency mode|Failed to mount /sysroot|dracut-initqueue.*timeout|You are in rescue mode'
  local pin="" typed=0 robot_started=0
  [[ -f "${ISOVM}/luks-pin" ]] && pin=$(cat "${ISOVM}/luks-pin")
  _isovm_start installed "$boot_log" disk
  t0=$(date +%s)
  local result=""
  while :; do
    # --osk-robot: a graphical Plymouth keeps the passphrase prompt off the
    # serial console, so there is no prompt text to wait for. The robot
    # watches the screen itself (QMP screendumps) until the OSK button is
    # drawn - a fixed delay once tapped the whole passphrase in before the
    # prompt existed (TCG + the 5 s boot menu) and the boot sat there 1800 s.
    # It runs in the background so this loop keeps checking for failures;
    # the frames it saw land in ${ISOVM}/osk-frames.
    if [[ "${ISOVM_OSK_ROBOT:-0}" == 1 ]] && (( ! robot_started )) \
       && (( $(date +%s) - t0 >= ${ISOVM_OSK_ROBOT_DELAY:-5} )); then
      robot_started=1; log "iso-install: OSK robot - waiting for the graphical prompt"
      echo "start $(date -Is)" >>"${ISOVM}/osk-robot.log"
      rm -rf "${ISOVM}/osk-frames"
      ( OSK_ROBOT_FRAMES="${ISOVM}/osk-frames" OSK_ROBOT_WAIT="$boot_to" \
          python3 "${LIB_DIR}/osk_robot.py" "${ISOVM}/qmp.sock" "$pin" \
          "${LIB_DIR}/../boot-probes/osk-us-keymap.tsv" \
          >>"${ISOVM}/osk-robot.log" 2>&1 \
          || echo "osk_robot: exit $?" >>"${ISOVM}/osk-robot.log" ) &
    fi
    # an encrypted install asks for the LUKS passphrase on the console
    # (TPM2 auto-unlock is only enrolled later, gen-efi enroll-tpm2)
    if [[ -n "$pin" ]] && (( typed < 3 )) \
       && (( $(grep -acE 'Please enter passphrase|Enter passphrase for' "$boot_log") > typed )); then
      typed=$((typed + 1)); log "iso-install: LUKS passphrase prompt - typing the test passphrase (${typed})"
      if [[ "${ISOVM_OSK_ROBOT:-0}" == 1 ]]; then
        echo "start $(date -Is)" >>"${ISOVM}/osk-robot.log"
        python3 "${LIB_DIR}/osk_robot.py" "${ISOVM}/qmp.sock" "$pin" \
          "${LIB_DIR}/../boot-probes/osk-us-keymap.tsv" \
          >>"${ISOVM}/osk-robot.log" 2>&1 \
          || warn "iso-install: OSK robot could not type the passphrase"
      else
        _isovm_type "$pin" || warn "iso-install: could not type into the serial console"
      fi
    fi
    grep -aqE "$fail_re" "$boot_log" && { result="FAIL: $(grep -aoE "$fail_re" "$boot_log" | head -1)"; break; }
    grep -aqE "$until_re" "$boot_log" && { result="OK: $(grep -aoE "$until_re" "$boot_log" | head -1)"; break; }
    kill -0 "$ISOVM_PID" 2>/dev/null || {
      result="FAIL: qemu exited: $(tail -3 "${ISOVM}/qemu-installed.log" | tr '\n' ' ')"
      # a TPM-side failure is only explained by swtpm's own log
      grep -q 'tpm-emulator' "${ISOVM}/qemu-installed.log" 2>/dev/null \
        && result+=" | swtpm.log: $(tail -5 "${ISOVM}/swtpm.log" 2>/dev/null | tr '\n' ' ') | tpm state: $(ls -ln "${ISOVM}/tpm" 2>/dev/null | tail -n +2 | awk '{print $1, $3":"$4, $5, $9}' | tr '\n' ';')"
      break; }
    (( $(date +%s) - t0 < boot_to )) || { result="FAIL: no login/target after ${boot_to}s"; break; }
    sleep 5
  done
  # which slot really booted: systemd-boot picked a UKI whose command line
  # names it (rootflags=subvol=@<slot>), echoed by the kernel on the console
  # as "Kernel command line:" (lower-case c)
  # (|| true: no match must not end the run under pipefail before the
  # result is logged - it did, silently, on every failed boot)
  ISOVM_BOOTED_SLOT=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$boot_log" | grep -aoiE 'command line:.*' | grep -oE 'subvol=@(blue|green)' | head -1 | sed 's/.*@//' || true)
  if [[ -z "$ISOVM_BOOTED_SLOT" ]]; then
    log "iso-install: no subvol=@blue|@green in the kernel command line: $(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$boot_log" | grep -aoiE 'command line:.*' | head -1 | cut -c1-400 || true)"
  fi
  if [[ "$result" == OK:* && -n "${ISOVM_EXPECT_TPM_UNLOCK:-}" ]] && (( typed > 0 )); then
    result="FAIL: asked for the LUKS passphrase - TPM2 automatic unlock did not happen"
  fi
  if [[ "$result" == OK:* && -n "$expect" && "$ISOVM_BOOTED_SLOT" != "$expect" ]]; then
    result="FAIL: firmware booted @${ISOVM_BOOTED_SLOT:-?}, expected @${expect}"
  fi
  log "iso-install: installed-disk boot ${result} ($(( $(date +%s) - t0 ))s, @${ISOVM_BOOTED_SLOT:-?})"
  ISOVM_CONSOLE_RC=0
  ISOVM_CONSOLE_GET_RC=0
  if [[ "$result" == OK:* && -n "${ISOVM_CONSOLE_EXEC:-}" ]]; then
    _isovm_console_exec "$boot_log" "$ISOVM_CONSOLE_EXEC" "${ISOVM_CONSOLE_TIMEOUT:-600}" || ISOVM_CONSOLE_RC=$?
  fi
  if [[ "$result" == OK:* && -n "${ISOVM_CONSOLE_GET:-}" ]]; then
    local get src dst
    for get in ${ISOVM_CONSOLE_GET}; do
      src="${get%%:*}"; dst="${get#*:}"
      if ! kill -0 "$ISOVM_PID" 2>/dev/null; then
        warn "console-get: cannot collect guest files because QEMU exited"
        ISOVM_CONSOLE_GET_RC=96
        break
      fi
      if _isovm_console_get "$src" "$dst"; then
        log "iso-install: console-get ${src} -> ${dst}"
      else
        ISOVM_CONSOLE_GET_RC=$?
      fi
    done
  fi
  ISOVM_SCREEN_RC=0
  if [[ "$result" == OK:* && -n "${ISOVM_FIRST_SCREEN:-}" ]]; then
    # --first-screen=FILE[:SECS[:MIN_SPREAD]]: MIN_SPREAD is the pixel spread a
    # frame must exceed to count as the UI. Two lines of boot text pass the
    # default (measured: spread 34), so a greeter wait raises it.
    local fs_spec="${ISOVM_FIRST_SCREEN}" fs_file fs_secs="" fs_min=""
    fs_file="${fs_spec%%:*}"
    if [[ "$fs_spec" == *:* ]]; then
      fs_secs="${fs_spec#*:}"
      fs_secs="${fs_secs%%:*}"
      if [[ "${fs_spec#*:}" == *:* ]]; then fs_min="${fs_spec#*:}"; fs_min="${fs_min#*:}"; fi
    fi
    _isovm_first_screen "$fs_file" "$fs_secs" "$fs_min" || ISOVM_SCREEN_RC=$?
  fi
  sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$boot_log" | grep -aE 'Linux version|systemd-boot|shanios|tpm|TPM|Reached target|login:|FAILED|emergency' \
    | cut -c1-140 | tail -10 | sed 's/^/  | /' || true
  if [[ "$result" != OK:* ]]; then  # the filter above misses a hang: show where it stopped
    log "iso-install: last console lines:"
    sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r//g' "$boot_log" | grep -av '^\s*$' | tail -25 | cut -c1-160 | sed 's/^/  > /' || true
  fi
  _isovm_stop
  trap - EXIT
  [[ "$result" == OK:* ]] || die "iso-install: the installed disk did not boot (${boot_log})"
  (( ISOVM_CONSOLE_RC == 0 )) || die "iso-install: --console-exec command failed (rc=${ISOVM_CONSOLE_RC})"
  (( ISOVM_CONSOLE_GET_RC == 0 )) || die "iso-install: --console-get failed (rc=${ISOVM_CONSOLE_GET_RC})"
  (( ISOVM_SCREEN_RC == 0 )) || die "iso-install: --first-screen: nothing was drawn on the screen (${ISOVM_FIRST_SCREEN%%:*})"
}

# --first-screen=FILE[:SECS]: what a person sees when the installed machine is
# switched on. Screendumps the VGA output every 15 s until two frames in a row
# are the same (visual_progress.py settled) AND something is drawn (content:
# not one flat colour - a display manager that died leaves a black screen),
# then keeps that frame as FILE (P6 PPM). SECS (default 900: TCG paints a
# compositor slowly) bounds the wait. Pair it with --console-exec checking the
# first setup's process: the picture shows it, the process proves it.
_isovm_first_screen() {  # <file.ppm> [secs] [min_spread]
  local out="$1" secs="${2:-900}" min_spread="${3:-}" dir="${ISOVM}/first-screen" i=0 t0 last=""
  local -a content_args=()
  [[ -n "$min_spread" ]] && content_args=("$min_spread")
  local vp="${LIB_DIR}/visual_progress.py"
  rm -rf "$dir"; mkdir -p "$dir" "$(dirname "$out")"
  t0=$(date +%s)
  while (( $(date +%s) - t0 < secs )); do
    i=$((i + 1))
    python3 "${LIB_DIR}/qmp_client.py" screendump "${ISOVM}/qmp.sock" "${dir}/f${i}.ppm" >/dev/null 2>&1 || { sleep 15; continue; }
    if [[ -n "$last" ]] && python3 "$vp" settled "$last" "$last" "${dir}/f${i}.ppm" >/dev/null 2>&1 \
       && python3 "$vp" content "${dir}/f${i}.ppm" "${content_args[@]}" >/dev/null 2>&1; then
      cp "${dir}/f${i}.ppm" "$out"
      log "iso-install: first screen settled after $(( $(date +%s) - t0 ))s: ${out} ($(python3 "$vp" content "$out" "${content_args[@]}"))"
      return 0
    fi
    last="${dir}/f${i}.ppm"
    sleep 15
  done
  [[ -n "$last" ]] && cp "$last" "$out"
  warn "iso-install: first screen: no settled frame with spread > ${min_spread:-16} in ${secs}s (last frame: ${out}: $(python3 "$vp" content "$out" "${content_args[@]}" 2>/dev/null))"
  return 1
}

cmd_iso_install() {
  local usage="Usage: $(basename "$0") iso-install -p <profile> --iso=<iso-latest|iso-stable|YYYYMMDD|file.iso> [--encrypted] [--live-timeout=S] [--install-timeout=S] [--boot-timeout=S] [--boot-only [--reset-firmware]] [--osk-robot] [--disk-size=BYTES] [--disk-bus=virtio|usb|uas|ehci] [--boot-disk-bus=BUS] [--boot-gpu=std|virtio|virgl|spice] [--acpi-s3] [--wake-after=S] [--expect-slot=blue|green] [--console-exec=CMD] [--console-put=LOCAL:REMOTE] [--console-timeout=S] [--expect-tpm-unlock] [--console-get=REMOTE:LOCAL] [--first-screen=FILE.ppm[:SECS[:MIN_SPREAD]]]"
  local profile="" sel="" encrypted=0 live_to=1800 inst_to=10800 boot_to=1800 boot_only=0 reset_fw=0 disk_size="" expect_slot="" gpu=std osk_robot=0
  while (( $# )); do
    case "$1" in
      -p) profile="${2:-}"; shift ;;
      --iso=*) sel="${1#--iso=}" ;;
      --encrypted) encrypted=1 ;;
      --live-timeout=*) live_to="${1#*=}" ;;
      --install-timeout=*) inst_to="${1#*=}" ;;
      --boot-timeout=*) boot_to="${1#*=}" ;;
      --boot-only) boot_only=1 ;;
      --osk-robot) osk_robot=1 ;;
      --reset-firmware) reset_fw=1 ;;
      --disk-size=*) disk_size="${1#*=}" ;;
      --disk-bus=*) ISOVM_DISK_BUS="${1#*=}" ;;
      --boot-disk-bus=*) ISOVM_BOOT_DISK_BUS="${1#*=}" ;;
      --boot-gpu=*) gpu="${1#*=}" ;;
      --acpi-s3) ISOVM_ACPI_ARGS=(-global ICH9-LPC.disable_s3=0) ;;
      --wake-after=*) ISOVM_WAKE_AFTER="${1#*=}" ;;
      --expect-slot=*) expect_slot="${1#*=}" ;;
      --console-exec=*) ISOVM_CONSOLE_EXEC="${1#*=}" ;;
      --console-timeout=*) ISOVM_CONSOLE_TIMEOUT="${1#*=}" ;;
      --console-put=*) ISOVM_CONSOLE_PUT="${ISOVM_CONSOLE_PUT:+${ISOVM_CONSOLE_PUT} }${1#*=}" ;;
      --console-get=*) ISOVM_CONSOLE_GET="${ISOVM_CONSOLE_GET:+${ISOVM_CONSOLE_GET} }${1#*=}" ;;
      --expect-tpm-unlock) ISOVM_EXPECT_TPM_UNLOCK=1 ;;
      --first-screen=*) ISOVM_FIRST_SCREEN="${1#*=}" ;;
      *) die "$usage" ;;
    esac
    shift
  done
  [[ -n "$profile" && -n "$sel" ]] || die "$usage"
  ISOVM_OSK_ROBOT="$osk_robot"
  case "$gpu" in
    std)    ISOVM_GPU_ARGS=(-vga std) ;;
    virtio) ISOVM_GPU_ARGS=(-vga std -device virtio-vga)
            # qemu-base in the builder image has no virtio display hardware;
            # install it on demand (the container is --rm, only the cache
            # persists), exactly as vmspawn's screenshot mode does.
            pacman -S --needed --noconfirm qemu-hw-display-virtio-gpu qemu-hw-display-virtio-vga >/dev/null \
              || die "iso-install: could not install the virtio display packages" ;;
    virgl)  # Mesa renders on the host via Xvfb; the guest gets a 3D DRM device.
            ISOVM_GPU_ARGS=(-vga none -device virtio-vga-gl)
            pacman -S --needed --noconfirm \
              qemu-hw-display-virtio-gpu qemu-hw-display-virtio-vga \
              qemu-hw-display-virtio-gpu-gl qemu-hw-display-virtio-vga-gl \
              qemu-ui-gtk qemu-ui-opengl xorg-server-xvfb mesa >/dev/null \
              || die "iso-install: could not install the VirGL display packages" ;;
    spice)  # one display, virtio-vga (OVMF drives it too), shown over SPICE
            ISOVM_GPU_ARGS=(-vga none -device virtio-vga); ISOVM_SPICE=1
            local -a sp=(qemu-hw-display-virtio-gpu qemu-hw-display-virtio-vga
                         qemu-ui-spice-core qemu-chardev-spice virt-viewer xorg-server-xvfb xdotool)
            _isovm_pacman "${sp[@]}" || die "iso-install: could not install the SPICE packages" ;;
    *) die "iso-install: unknown --boot-gpu '$gpu' (std|virtio|virgl|spice)" ;;
  esac

  _isovm_tools
  _isovm_ovmf
  ISOVM="${DATA_DIR}/${ISOVM_DIR_NAME}"
  if (( boot_only )); then
    [[ -f "$INSTALL_IMG" ]] || die "iso-install --boot-only: no install.img to boot (run iso-install or bootstrap first)"
    mkdir -p "$ISOVM"
    _detach_all_loops "$INSTALL_IMG"
    # bootstrap/install re-create install.img (rm + truncate: a new inode).
    # Booting that disk with the last iso-install's NVRAM and TPM state means
    # boot entries and sealed keys for a disk that no longer exists, so a
    # different disk gets FRESH NVRAM + TPM - firmware then boots its
    # removable-media path, as a new machine would.
    # --reset-firmware forces the same: a TPM whose state was corrupted (swtpm
    # "CMD_INIT: 0x101 operation failed" on every boot) can otherwise only be
    # recovered by deleting harness state by hand. It loses TPM-sealed keys,
    # so an encrypted install falls back to its passphrase.
    if (( reset_fw )) || [[ "$(cat "$ISOVM/installed-inode" 2>/dev/null)" != "$(stat -c %i "$INSTALL_IMG")" ]]; then
      if (( reset_fw )); then log "iso-install --boot-only --reset-firmware: fresh NVRAM and TPM"
      else log "iso-install --boot-only: install.img is not the disk the last iso-install wrote (re-created by bootstrap/install) - booting it with fresh NVRAM and TPM"; fi
      rm -rf "$ISOVM/tpm"; mkdir -p "$ISOVM/tpm"
      cp "$ISOVM_VARS_TEMPLATE" "$ISOVM/OVMF_VARS.fd"
      printf '%s' "${SHANIOS_TEST_LUKS_PIN:-shanios-test-passphrase}" > "$ISOVM/luks-pin"
      echo "bootstrap" > "$ISOVM/installed-date"
      stat -c %i "$INSTALL_IMG" > "$ISOVM/installed-inode"
    fi
    ISO_DATE=$(cat "$ISOVM/installed-date"); ISO_FILE=""
    trap '_isovm_stop' EXIT
    _isovm_boot_installed "$boot_to" "$expect_slot"
    return
  fi
  _fetch_published_iso "$profile" "$sel"

  # a fresh machine: blank disk, fresh NVRAM and TPM. The disk is the
  # smallest one this ISO's installer accepts (its config.yaml min_size, in
  # decimal GB - os-installer's GIGABYTE_FACTOR is 1000^3): the worst case a
  # user can really have, and the size the first update must still fit in.
  local size="${disk_size:-${INSTALL_DISK_SIZE:-}}" min_gb
  if [[ -z "$size" ]]; then
    _mount_iso "$ISO_FILE"
    min_gb=$(awk '/^[[:space:]]*min_size:/ {print $2; exit}' "${OSI_ROOT}/config.yaml" 2>/dev/null)
    _umount_iso; unset OSI_ROOT
    [[ "$min_gb" =~ ^[0-9]+$ ]] || { warn "iso-install: no disk min_size in the ISO's config.yaml - using 32 GB"; min_gb=32; }
    size=$(( min_gb * 1000 * 1000 * 1000 ))
    log "iso-install: target disk ${min_gb} GB (the ISO installer's minimum)"
  else
    log "iso-install: target disk ${size} bytes (--disk-size / INSTALL_DISK_SIZE)"
  fi
  _detach_all_loops "$INSTALL_IMG"
  _reset_slot_overlays
  rm -f "$INSTALL_IMG"
  truncate -s "$size" "$INSTALL_IMG"
  rm -rf "$ISOVM"; mkdir -p "$ISOVM/tpm"
  cp "$ISOVM_VARS_TEMPLATE" "$ISOVM/OVMF_VARS.fd"
  # the throwaway test passphrase, typed at every later boot of this disk
  (( encrypted )) && printf '%s' "${SHANIOS_TEST_LUKS_PIN:-shanios-test-passphrase}" > "$ISOVM/luks-pin"
  trap '_isovm_stop' EXIT

  # ---- 1. live ISO
  local live_log="${DATA_DIR}/iso-install-live-console.log" t0 i
  _isovm_start live "$live_log" iso
  t0=$(date +%s)
  log "iso-install: waiting up to ${live_to}s for the live session's guest agent"
  until python3 "${LIB_DIR}/qmp_client.py" qga-ping "${ISOVM}/qga.sock" >/dev/null 2>&1; do
    kill -0 "$ISOVM_PID" 2>/dev/null || { tail -5 "${ISOVM}/qemu-live.log"; die "iso-install: qemu exited during the live boot"; }
    (( $(date +%s) - t0 < live_to )) || die "iso-install: no guest agent after ${live_to}s (console: ${live_log})"
    sleep 10
  done
  log "iso-install: live session up after $(( $(date +%s) - t0 ))s: $(_isovm_qga 'uname -r; cat /etc/os-release | grep ^PRETTY' | tr '\n' ' ')"

  # Which base image this ISO embeds, from the record the ISO's own dated
  # folder publishes (base-image.txt, written by build-iso.sh and uploaded
  # beside the ISO). Two other sources do not work, both measured on the
  # 2026-10-03 gate:
  #
  #  - The ISO's live root has no /etc/shani-version. That file lives in the
  #    image, not in the installer environment: `cat /etc/shani-version` over
  #    the guest agent answers "No such file or directory" while the same
  #    session answers uname and os-release perfectly.
  #  - The image itself cannot be asked cheaply. shanios/x86_64/rootfs.zst is
  #    a zstd btrfs *send* stream (install.sh pipes it into `btrfs receive`),
  #    so there is no tar to read one file out of; the alternative is
  #    receiving a 3 GB image to learn eight digits.
  #
  # The record is a claim, not the evidence: iso:identity checks the disk the
  # ISO actually installed against it, so an ISO whose payload disagrees with
  # its own record fails the gate rather than passing on the claim.
  iso_img_date=""
  if [[ -n "${ISO_BASE_IMAGE_RECORD:-}" && -f "${ISO_BASE_IMAGE_RECORD}" ]]; then
    iso_img_date=$(tr -cd '0-9' < "${ISO_BASE_IMAGE_RECORD}" | head -c 8)
  fi
  if [[ ! "$iso_img_date" =~ ^[0-9]{8}$ ]]; then
    die "iso-install: ${ISO_BASE_IMAGE_RECORD:-no base-image.txt record} names no base image (got '${iso_img_date:-unreadable}') - without it there is nothing to check the installed disk's identity against but the ISO's own folder date, which is its BUILD date and can be newer than the image it carries"
  fi
  printf '%s\n' "$iso_img_date" > "$ISOVM/iso-version"
  log "iso-install: ISO ${ISO_DATE} carries base image ${iso_img_date} (recorded in $(basename "${ISO_BASE_IMAGE_RECORD}"))"

  # ---- 2. os-installer's own invocation of its scripts
  local runner
  runner=$(_isovm_runner "$profile" "$encrypted")
  _isovm_qga "mkdir -p /tmp/osi && cat > /tmp/osi/run.sh <<'RUN'
${runner}
RUN
setsid bash /tmp/osi/run.sh >/tmp/osi/runner.log 2>&1 < /dev/null & echo started" 30 >/dev/null \
    || die "iso-install: could not start the installer in the guest"
  t0=$(date +%s)
  local st="" last=""
  while :; do
    st=$(_isovm_qga 'for s in prepare install configure; do [ -f /tmp/osi/$s.rc ] && echo "$s=$(cat /tmp/osi/$s.rc)"; done; [ -f /tmp/osi/finished ] && echo finished; [ -f /tmp/osi/fatal ] && cat /tmp/osi/fatal; true' 30 2>/dev/null | tr '\n' ' ') || true
    [[ "$st" != "$last" ]] && log "iso-install: [$(( $(date +%s) - t0 ))s] ${st:-prepare running}" && last="$st"
    [[ "$st" == *finished* || "$st" =~ =[1-9] || "$st" == *"no target"* ]] && break
    kill -0 "$ISOVM_PID" 2>/dev/null || die "iso-install: qemu exited during the install"
    (( $(date +%s) - t0 < inst_to )) || { st+=" TIMEOUT"; break; }
    sleep 30
  done
  local s
  for s in prepare install configure; do
    _isovm_qga "cat /tmp/osi/$s.log 2>/dev/null" 120 > "${DATA_DIR}/iso-install-${s}.log" 2>/dev/null || true
  done
  if [[ "$st" != *finished* ]]; then
    for s in prepare install configure; do
      [[ -s "${DATA_DIR}/iso-install-${s}.log" ]] && { log "── ${s}.sh (last lines) ──"; tail -15 "${DATA_DIR}/iso-install-${s}.log" | sed 's/^/  | /'; }
    done
    die "iso-install: the ISO's installer failed (${st}) - logs: ${DATA_DIR}/iso-install-{prepare,install,configure}.log"
  fi
  log "iso-install: os-installer scripts done in $(( $(date +%s) - t0 ))s (${st})"
  echo "$ISO_DATE" > "$ISOVM/installed-date"
  stat -c %i "$INSTALL_IMG" > "$ISOVM/installed-inode"
  _isovm_stop

  # ---- 3. the installed disk, through firmware
  _isovm_boot_installed "$boot_to" "${expect_slot:-blue}"
  ISO_INSTALLED_DATE="$ISO_DATE"
  log "iso-install: PASSED - ${ISO_FILE##*/} installed by its own live installer and booted via UEFI"
}
