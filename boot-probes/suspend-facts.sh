#!/bin/bash
# Suspend and resume on a firmware boot's OWN kernel, with the hardware
# watchdog as ShaniOS ships it (shani-settings system.conf.d/watchdog.conf:
# RuntimeWatchdogSec=30s) and with it off, in one boot. nspawn shares the
# host's kernel and cannot suspend anything; only a VM boot can.
#
# Why it exists: a v20261129 user report (HP EliteBook 830 G7) of freezes and
# reboots on every suspend. That image moved the kernel 7.2.11 -> 7.3.6,
# linux-firmware, intel-ucode, AND turned the hardware watchdog on. A VM cannot
# reproduce an HP embedded controller, but it can say whether 7.3.6 suspends
# and resumes at all, and whether our watchdog setting resets a machine that
# sleeps longer than its timeout.
#
#   iso-install -p <profile> --boot-only --iso=iso-latest --acpi-s3 --wake-after=75 \
#     --console-put=/opt/shani-testbed/boot-probes/suspend-facts.sh:/tmp/suspend-facts.sh \
#     --console-exec="bash /tmp/suspend-facts.sh" --console-timeout=1200 --boot-timeout=900
#
# The VM's RTC alarm wakes S3 but never s2idle, and neither does a PS/2 key
# (measured 2026-12-18), so the harness presses the power button 75 s after
# each TESTBED_SLEEPING line the guest has not woken from (TESTBED_AWAKE), as a
# person would; a sleep the alarm did not end then lasts ~75 s, not forever.
#
# Each sleep is SUSPEND_SECS (default 45 s: longer than the 30 s watchdog).
# Order: watchdog OFF first (the control: does this VM suspend at all), then
# as shipped. If the shipped run never returns, its `.start` line is the last
# fact - boot-probes/suspend-verify.sh reports that as the machine not coming
# back, and the serial log says whether it rebooted.
#
# Prints `SUSPFACT key=value` lines; boot-probes/suspend-verify.sh turns them
# into RESULT lines (tests/suspend-verify-results.sh: it can say no).
set -u
secs=${SUSPEND_SECS:-45}
f() { printf 'SUSPFACT %s=%s\n' "$1" "${2-}"; }
wd_usec() {  # microseconds, as a number ("systemctl show" prints "30s")
  busctl get-property org.freedesktop.systemd1 /org/freedesktop/systemd1 \
    org.freedesktop.systemd1.Manager RuntimeWatchdogUSec 2>/dev/null | awk '{print $2}'
}
set_wd() {  # <usec> - systemd >= 251 takes it over D-Bus, no reexec
  busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 \
    org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t "$1" 2>&1
}
ok_count() { cat /sys/power/suspend_stats/success 2>/dev/null || echo; }

f kernel "$(uname -r)"
f image "$(cat /etc/shani-version 2>/dev/null)"
f secs "$secs"
f mem_sleep "$(cat /sys/power/mem_sleep 2>/dev/null)"
f states "$(cat /sys/power/state 2>/dev/null)"
f watchdog_dev "$([ -c /dev/watchdog0 ] && echo present || echo absent)"
f watchdog_identity "$(cat /sys/class/watchdog/watchdog0/identity 2>/dev/null)"
f watchdog_conf "$([ -f /usr/lib/systemd/system.conf.d/watchdog.conf ] && grep -h '^RuntimeWatchdogSec' /usr/lib/systemd/system.conf.d/watchdog.conf)"
shipped=$(wd_usec)
f watchdog_shipped_usec "$shipped"
# the wake source: rtc_cmos takes its alarm through the ACPI RTC fixed event
# on firmware it judges new enough ("use_acpi_alarm"); a VM may never raise it
f rtc_alarm_path "$(journalctl -k -q --no-pager -b 2>/dev/null | grep -o 'rtc_cmos[^:]*: .*alarms.*' | head -1 | tr -cd '[:print:]')"
f rtc_use_acpi_alarm "$(cat /sys/module/rtc_cmos/parameters/use_acpi_alarm 2>/dev/null)"
f rtc_wakeup "$(cat /sys/class/rtc/rtc0/device/power/wakeup 2>/dev/null)"
command -v rtcwake >/dev/null && f rtcwake present || { f rtcwake absent; f done 1; exit 0; }

run() {  # <mode freeze|mem> <label off|shipped>
  local mode=$1 wd=$2 k="$1.$2" before after b0 b1 t0 t1 rc since
  if [ "$mode" = mem ] && ! grep -qw deep /sys/power/mem_sleep 2>/dev/null; then
    f "$k.offered" no; return; fi
  if [ "$mode" = freeze ] && ! grep -qw freeze /sys/power/state 2>/dev/null; then
    f "$k.offered" no; return; fi
  f "$k.offered" yes
  f "$k.watchdog_usec" "$(wd_usec)"
  b0=$(cat /proc/sys/kernel/random/boot_id); before=$(ok_count)
  since=$(date '+%Y-%m-%d %H:%M:%S')
  f "$k.start" 1
  echo TESTBED_SLEEPING
  sync
  t0=$(date +%s)
  rtcwake -m "$mode" -s "$secs" >/dev/null 2>&1; rc=$?
  t1=$(date +%s)
  echo TESTBED_AWAKE
  sleep 3   # let resume messages land
  b1=$(cat /proc/sys/kernel/random/boot_id); after=$(ok_count)
  f "$k.rc" "$rc"
  f "$k.elapsed" "$(( t1 - t0 ))"
  f "$k.same_boot" "$([ "$b0" = "$b1" ] && echo yes || echo no)"
  f "$k.success_delta" "$(( ${after:-0} - ${before:-0} ))"
  # what the kernel said about this sleep, one line, no control characters
  f "$k.kernel_errors" "$(journalctl -k -q --no-pager --since "$since" -p err 2>/dev/null \
      | sed 's/^[^:]*: //' | tr -d '\r' | tr '\n' '|' | tr -cd '[:print:]' | cut -c1-400)"
  f "$k.watchdog_lines" "$(journalctl -k -q --no-pager --since "$since" 2>/dev/null \
      | grep -ci watchdog)"
}

# S3 before s2idle: an s2idle the VM never wakes from (run 1: the RTC alarm
# did not fire in s2idle) must not cost the S3 measurements behind it
modes=${SUSPEND_MODES:-mem freeze}
out=$(set_wd 0); f watchdog_off_set "$(wd_usec)${out:+ ($out)}"
for m in $modes; do run "$m" off; done
out=$(set_wd "${shipped:-0}"); f watchdog_restored "$(wd_usec)${out:+ ($out)}"
for m in $modes; do run "$m" shipped; done
f done 1
