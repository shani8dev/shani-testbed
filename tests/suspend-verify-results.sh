#!/bin/bash
# boot-probes/suspend-verify.sh can say no (host, no docker): a clean set of
# facts passes; a sleep that never came back fails, and names RESET or HUNG from
# the serial log; a resume into another boot, an rtcwake the kernel never
# counted and a wake far too early fail; a state the VM lacks, a watchdog that
# was not in the stated state and a probe that never ran are SKIPs, not PASSes.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
v="$here/boot-probes/suspend-verify.sh"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
good() { cat <<'EOF'
SUSPFACT kernel=7.3.6-arch1-1
SUSPFACT image=shanios-20261129-niri
SUSPFACT secs=45
SUSPFACT mem_sleep=s2idle [deep]
SUSPFACT states=freeze mem
SUSPFACT watchdog_dev=present
SUSPFACT watchdog_identity=iTCO_wdt
SUSPFACT watchdog_conf=RuntimeWatchdogSec=30s
SUSPFACT watchdog_shipped_usec=30000000
SUSPFACT rtcwake=present
SUSPFACT watchdog_off_set=0
SUSPFACT freeze.off.offered=yes
SUSPFACT freeze.off.watchdog_usec=0
SUSPFACT freeze.off.start=1
SUSPFACT freeze.off.rc=0
SUSPFACT freeze.off.elapsed=46
SUSPFACT freeze.off.same_boot=yes
SUSPFACT freeze.off.success_delta=1
SUSPFACT freeze.off.kernel_errors=
SUSPFACT mem.off.offered=yes
SUSPFACT mem.off.watchdog_usec=0
SUSPFACT mem.off.start=1
SUSPFACT mem.off.rc=0
SUSPFACT mem.off.elapsed=47
SUSPFACT mem.off.same_boot=yes
SUSPFACT mem.off.success_delta=1
SUSPFACT mem.off.kernel_errors=
SUSPFACT watchdog_restored=30000000
SUSPFACT freeze.shipped.offered=yes
SUSPFACT freeze.shipped.watchdog_usec=30000000
SUSPFACT freeze.shipped.start=1
SUSPFACT freeze.shipped.rc=0
SUSPFACT freeze.shipped.elapsed=46
SUSPFACT freeze.shipped.same_boot=yes
SUSPFACT freeze.shipped.success_delta=1
SUSPFACT freeze.shipped.kernel_errors=
SUSPFACT mem.shipped.offered=yes
SUSPFACT mem.shipped.watchdog_usec=30000000
SUSPFACT mem.shipped.start=1
SUSPFACT mem.shipped.rc=0
SUSPFACT mem.shipped.elapsed=46
SUSPFACT mem.shipped.same_boot=yes
SUSPFACT mem.shipped.success_delta=1
SUSPFACT mem.shipped.kernel_errors=
SUSPFACT done=1
EOF
}
fails=0
expect() {   # expect <name> <PASS|FAIL|SKIP> <file> <why> [serial] [detail regex]
  local line got
  line=$(bash "$v" "$3" ${5:+"$5"} | grep "^RESULT suspend-$1 ")
  got=$(awk '{print $3}' <<<"$line")
  if [ "$got" != "$2" ]; then echo "FAIL $1: wanted $2, got '${got:-nothing}' ($4)"; fails=1; return; fi
  if [ -n "${6:-}" ] && ! grep -qE "$6" <<<"$line"; then
    echo "FAIL $1: $2 but the reason lacks /$6/: $line"; fails=1; return; fi
  echo "ok   $1 $2 ($4)"
}
good > "$t/good"
for n in watchdog-armed freeze-watchdog-off mem-watchdog-off freeze-watchdog-shipped mem-watchdog-shipped; do
  expect "$n" PASS "$t/good" "real facts"; done
[ -z "$(bash "$v" "$t/good" | grep ' FAIL\| SKIP')" ] && echo "ok   good facts: no FAIL or SKIP at all" \
  || { echo "FAIL good facts produced a FAIL/SKIP"; fails=1; }

# the shipped S3 run never came back: cut everything after its start
sed '/mem.shipped.rc/,$d' "$t/good" > "$t/gone"
printf '[ 0.19] Kernel command line: quiet\n...\n[ 0.19] Kernel command line: quiet\n' > "$t/serial-reset"
printf '[ 0.19] Kernel command line: quiet\nLinux version 7.3.6 (hidden at loglevel 3)\n' > "$t/serial-hung"
expect mem-watchdog-shipped FAIL "$t/gone" "never came back, no serial log" "" "never reported back"
expect mem-watchdog-shipped FAIL "$t/gone" "never came back, rebooted" "$t/serial-reset" "RESET"
expect mem-watchdog-shipped FAIL "$t/gone" "never came back, one boot" "$t/serial-hung" "HUNG"
expect freeze-watchdog-shipped PASS "$t/gone" "the earlier run still counts"
expect probe FAIL "$t/gone" "a probe that did not finish says so"

sed 's/freeze.off.elapsed=46/freeze.off.elapsed=1501/' "$t/good" > "$t/late"
expect freeze-watchdog-off FAIL "$t/late" "run 1: woke 1501s into a 45s sleep" "" "nothing woke it"
sed 's/freeze.off.elapsed=46/freeze.off.elapsed=78/' "$t/good" > "$t/key"
expect freeze-watchdog-off PASS "$t/key" "woken by the harness power button" "" "harness's power button, not the RTC alarm"
sed 's/freeze.off.same_boot=yes/freeze.off.same_boot=no/' "$t/good" > "$t/reboot"
expect freeze-watchdog-off FAIL "$t/reboot" "resumed into another boot"
sed 's/mem.off.success_delta=1/mem.off.success_delta=0/' "$t/good" > "$t/nosleep"
expect mem-watchdog-off FAIL "$t/nosleep" "rtcwake returned, kernel counted nothing" "" "counted no suspend"
sed 's/freeze.shipped.elapsed=46/freeze.shipped.elapsed=31/' "$t/good" > "$t/early"
expect freeze-watchdog-shipped FAIL "$t/early" "woke at 31s of 45s" "" "woke after 31s"

sed 's/mem.off.offered=yes/mem.off.offered=no/; /mem.off\.[a-z_]*=/{/offered/!d}' "$t/good" > "$t/nos3"
expect mem-watchdog-off SKIP "$t/nos3" "no S3 in this VM"
sed 's/mem.shipped.watchdog_usec=30000000/mem.shipped.watchdog_usec=0/' "$t/good" > "$t/notarmed"
expect mem-watchdog-shipped SKIP "$t/notarmed" "watchdog was not armed: no A/B"
sed 's/freeze.off.watchdog_usec=0/freeze.off.watchdog_usec=30000000/' "$t/good" > "$t/notoff"
expect freeze-watchdog-off SKIP "$t/notoff" "watchdog was not off: no A/B"
sed 's/watchdog_shipped_usec=30000000/watchdog_shipped_usec=0/' "$t/good" > "$t/unarmed"
expect watchdog-armed FAIL "$t/unarmed" "device present, systemd not using it"
sed 's/watchdog_dev=present/watchdog_dev=absent/' "$t/good" > "$t/nodev"
expect watchdog-armed SKIP "$t/nodev" "no watchdog device"
: > "$t/empty"
expect probe SKIP "$t/empty" "nothing measured"
exit $fails
