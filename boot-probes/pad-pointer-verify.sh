#!/bin/bash
# boot-probes/pad-pointer-facts.sh's PADFACT lines (a firmware boot's console
# log, or any file holding them) -> RESULT lines. What it holds the bridge to:
#   - the virtual mouse is made and listed by the kernel as "Shani controller pointer";
#   - its REL capabilities include X, Y, the wheel and the horizontal wheel
#     (bits 0, 1, 6, 8: 0x143);
#   - a second of the right stick all the way right moves ~1,400-1,500 px right and none down;
#   - LB held with the stick up turns the wheel up 12-15 notches and moves nothing;
#   - RT presses and releases the left button;
#   - closing it removes the device.
# A fact that is not there is a SKIP naming it (nothing measured), never a PASS.
#   pad-pointer-verify.sh <file with PADFACT lines>
set -u
log=${1:?usage: pad-pointer-verify.sh <console log or facts file>}
fact() { grep -a -o "PADFACT $1=[^[:cntrl:]]*" "$log" | tail -1 | cut -d= -f2-; }
r() { echo "RESULT pad-pointer-$1 $2${3:+ ($3)}"; }
[ "$(fact done)" = 1 ] || { r probe SKIP "the probe did not finish: no PADFACT done=1"; exit 0; }
[ "$(fact bridge)" = present ] || { r probe SKIP "gamepad.py was not put into the boot"; exit 0; }
[ "$(fact uinput)" = present ] || { r uinput SKIP "this kernel has no /dev/uinput"; exit 0; }
[ "$(fact created)" = yes ] && r created PASS || r created FAIL "$(fact created)"
[ "$(fact listed)" = yes ] && [ -n "$(fact node)" ] && r listed PASS "$(fact node)" || r listed FAIL "listed $(fact listed) node '$(fact node)'"
caps=$(fact rel_caps)
if [ -z "$caps" ]; then r capabilities SKIP "no REL bitmask read"
elif [ $(( 0x$caps & 0x143 )) -eq $(( 0x143 )) ]; then r capabilities PASS "REL=$caps"
else r capabilities FAIL "REL=$caps lacks x/y/wheel/hwheel (0x143)"; fi
x=$(fact stick_rel_x); y=$(fact stick_rel_y)
if [ -z "$x" ]; then r stick SKIP "no stick motion read"
elif [ "$x" -ge 1400 ] && [ "$x" -le 1500 ] && [ "${y:-1}" = 0 ]; then r stick PASS "x $x, y $y"
else r stick FAIL "x $x (1400-1500), y $y (0)"; fi
w=$(fact lb_wheel); wy=$(fact lb_rel_y)
if [ -z "$w" ]; then r lb-scroll SKIP "no wheel read"
elif [ "$w" -ge 12 ] && [ "$w" -le 15 ] && [ "${wy:-1}" = 0 ]; then r lb-scroll PASS "wheel $w, pointer y $wy"
else r lb-scroll FAIL "wheel $w (12-15), pointer y $wy (0)"; fi
[ "$(fact rt_left)" = "1,0" ] && r rt-click PASS || r rt-click FAIL "left button '$(fact rt_left)' (1,0)"
[ "$(fact gone)" = yes ] && r closed PASS || r closed FAIL "still listed after close"
