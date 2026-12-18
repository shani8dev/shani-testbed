#!/bin/bash
# boot-probes/suspend-facts.sh's SUSPFACT lines -> RESULT lines.
#   suspend-verify.sh <file with SUSPFACT lines> [serial console log]
# For each sleep (freeze = s2idle, mem = S3; watchdog off, then as shipped):
#   PASS  it slept (the kernel's suspend success count went up by one), slept
#         about as long as asked, and came back in the same boot;
#   FAIL  it started and never reported back (hung or reset - the serial log,
#         if given, says which), came back in another boot, or rtcwake
#         returned without the kernel counting a suspend;
#         or woke long after its alarm (the alarm did not wake it);
#   SKIP  this VM does not offer the state - nothing measured, never a PASS.
# Also: the watchdog really was armed for the "shipped" runs and really off for
# the "off" runs, or the A/B says nothing and those runs are SKIPs.
set -u
log=${1:?usage: suspend-verify.sh <facts or console log> [serial log]}
serial=${2:-}
fact() { grep -a -o "SUSPFACT $1=[^[:cntrl:]]*" "$log" | tail -1 | cut -d= -f2-; }
has() { grep -a -q "SUSPFACT $1=" "$log"; }
r() { echo "RESULT suspend-$1 $2${3:+ ($3)}"; }
secs=$(fact secs); secs=${secs:-45}

boots=""
if [ -n "$serial" ] && [ -f "$serial" ]; then
  # "Linux version" is below ShaniOS's loglevel=3 and never reaches the
  # console; the command line is printed at every kernel start (lower-case c)
  boots=$(grep -a -c -i 'Kernel command line:' "$serial")
fi

has kernel || { r probe SKIP "no SUSPFACT lines: the probe never ran"; exit 0; }
[ "$(fact rtcwake)" = present ] || { r probe SKIP "no rtcwake on this image"; exit 0; }

wd_dev=$(fact watchdog_dev); shipped=$(fact watchdog_shipped_usec)
if [ "$wd_dev" != present ]; then
  r watchdog-armed SKIP "no /dev/watchdog0 in this VM: shipped and off are the same run"
elif [ -n "$shipped" ] && [ "$shipped" != 0 ]; then
  r watchdog-armed PASS "$(fact watchdog_identity), RuntimeWatchdogUSec=$shipped"
else
  r watchdog-armed FAIL "watchdog device present but systemd runs it at '${shipped}' (shipped conf: $(fact watchdog_conf))"
fi

one() {  # <mode> <wd>
  local mode=$1 wd=$2 k="$1.$2" name="$1-watchdog-$2" want_wd rc el same delta
  if ! has "$k.offered"; then
    if has done; then r "$name" SKIP "not attempted"
    else r "$name" SKIP "the probe stopped before this run"; fi
    return; fi
  [ "$(fact "$k.offered")" = yes ] || { r "$name" SKIP "this VM does not offer $mode"; return; }
  # the A/B only means something if the watchdog really was in the stated state
  want_wd=$(fact "$k.watchdog_usec")
  if [ "$wd_dev" = present ]; then
    if [ "$wd" = off ] && [ "${want_wd:-x}" != 0 ]; then
      r "$name" SKIP "the watchdog was not off (RuntimeWatchdogUSec=$want_wd)"; return; fi
    if [ "$wd" = shipped ] && { [ -z "$want_wd" ] || [ "$want_wd" = 0 ]; }; then
      r "$name" SKIP "the watchdog was not armed (RuntimeWatchdogUSec=$want_wd)"; return; fi
  fi
  if ! has "$k.rc"; then
    local why="started a ${secs}s sleep and never reported back"
    if [ -n "$boots" ]; then
      if [ "$boots" -gt 1 ]; then why+="; the serial log shows $boots kernel starts: the machine RESET"
      else why+="; one kernel start on the serial log: it HUNG"; fi
    fi
    r "$name" FAIL "$why"; return; fi
  rc=$(fact "$k.rc"); el=$(fact "$k.elapsed"); same=$(fact "$k.same_boot"); delta=$(fact "$k.success_delta")
  local errs; errs=$(fact "$k.kernel_errors")
  if [ "$same" != yes ]; then r "$name" FAIL "came back in a different boot"; return; fi
  if [ "${delta:-0}" -lt 1 ]; then r "$name" FAIL "rtcwake rc=$rc after ${el}s but the kernel counted no suspend${errs:+; kernel: $errs}"; return; fi
  if [ "${el:-0}" -lt $(( secs - 5 )) ]; then r "$name" FAIL "woke after ${el}s of a ${secs}s sleep${errs:+; kernel: $errs}"; return; fi
  # a wake long after the alarm means the alarm did not wake it - something
  # else did (in run 1 the harness's ACPI power button, 1501 s into a 45 s sleep)
  if [ "${el:-0}" -gt $(( secs + 60 )) ]; then r "$name" FAIL "slept ${el}s of a ${secs}s alarm: nothing woke it until the harness gave up"; return; fi
  # between: the harness's --wake-after power button woke it, not the alarm. It still
  # slept past the watchdog's timeout and came back, which is the question.
  if [ "${el:-0}" -gt $(( secs + 15 )) ]; then
    r "$name" PASS "slept ${el}s and resumed in the same boot; woken by the harness's power button, not the RTC alarm${errs:+; kernel errors: $errs}"; return; fi
  r "$name" PASS "slept ${el}s, resumed in the same boot${errs:+; kernel errors: $errs}"
}
for wd in off shipped; do for mode in freeze mem; do one "$mode" "$wd"; done; done
has done || r probe FAIL "the probe did not finish (last facts above)"
exit 0
