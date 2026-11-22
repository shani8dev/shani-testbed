#!/bin/bash
# boot-probes/pad-pointer-verify.sh can say no (host, no docker): good facts
# pass, and each way the pointer can be wrong - a missing wheel capability, the
# stick also moving down, LB scrolling the pointer instead, a click never let go,
# a device left behind - fails by name; a probe that did not finish is a SKIP.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
v="$here/boot-probes/pad-pointer-verify.sh"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
good() { cat <<'EOF'
PADFACT kernel=6.18.0
PADFACT bridge=present
PADFACT uinput=present
PADFACT created=yes
PADFACT listed=yes
PADFACT node=event7
PADFACT rel_caps=143
PADFACT stick_rel_x=1462
PADFACT stick_rel_y=0
PADFACT lb_wheel=14
PADFACT lb_rel_y=0
PADFACT rt_left=1,0
PADFACT gone=yes
PADFACT done=1
EOF
}
fails=0
expect() {   # expect <name> <PASS|FAIL|SKIP> <file>
    got=$(bash "$v" "$3" | grep "^RESULT pad-pointer-$1 " | awk '{print $3}')
    if [ "$got" = "$2" ]; then echo "ok   $1 $2 ($4)"; else echo "FAIL $1: wanted $2, got '${got:-nothing}' ($4)"; fails=1; fi
}
good > "$t/good"
for n in created listed capabilities stick lb-scroll rt-click closed; do expect "$n" PASS "$t/good" "real facts"; done
good | sed 's/rel_caps=143/rel_caps=3/' > "$t/nowheel";        expect capabilities FAIL "$t/nowheel" "no wheel bits"
good | sed 's/stick_rel_y=0/stick_rel_y=37/' > "$t/diag";      expect stick FAIL "$t/diag" "the stick also moved down"
good | sed 's/stick_rel_x=1462/stick_rel_x=90/' > "$t/slow";   expect stick FAIL "$t/slow" "far too slow"
good | sed 's/lb_rel_y=0/lb_rel_y=-400/' > "$t/lbmove";        expect lb-scroll FAIL "$t/lbmove" "LB moved the pointer"
good | sed 's/lb_wheel=14/lb_wheel=0/' > "$t/nowheel2";        expect lb-scroll FAIL "$t/nowheel2" "no wheel turned"
good | sed 's/rt_left=1,0/rt_left=1/' > "$t/stuck";            expect rt-click FAIL "$t/stuck" "the button never let go"
good | sed 's/gone=yes/gone=no/' > "$t/left";                  expect closed FAIL "$t/left" "device left behind"
good | grep -v "done=1" > "$t/cut";                            expect probe SKIP "$t/cut" "the probe did not finish"
good | sed '/stick_rel_x/d' > "$t/nostick";                    expect stick SKIP "$t/nostick" "nothing measured"
exit $fails
