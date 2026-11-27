#!/bin/bash
# A check of the harness itself: lib/visual_progress.py, run against synthetic
# P6 PPM frames, requiring its verdict to go both ways - "same" when the screen
# did not change (and when only a cursor-sized dot moved), "changed" when a
# window-sized region did.
#
# WHY THIS FILE EXISTS. `visual_progress.py` is what lets a GUI slot-test assert
# that a click or a keystroke actually changed the screen, instead of calling a
# step done when nothing happened. A comparator that always says "changed" would
# pass every such assertion while proving nothing, and one that always says
# "same" would fail every real step. "The control must be seen going both ways"
# is the rule this repo keeps paying for, so this drives it to each verdict.
#
# WHAT IS REAL AND WHAT IS SYNTHETIC. The MODULE is not stubbed: `compare()` and
# the CLI run unmodified. The PPMs are synthetic, because a host cannot be made
# to screendump a VM here - and the point being proved is that the *comparison*
# discriminates, not that QMP captures a frame (that is the slot/gui.sh job).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VP="$ROOT/lib/visual_progress.py"

[[ -f "$VP" ]] || { echo "FAIL: no $VP" >&2; exit 1; }

pass_n=0 fail_n=0
ok() { printf 'ok   %s\n' "$1"; pass_n=$((pass_n + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail_n=$((fail_n + 1)); }

TMP=$(mktemp -d /tmp/visual-progress-selftest.XXXXXX)
trap '[[ ${KEEP_TMP:-0} == 1 ]] || rm -rf "$TMP"' EXIT

# Synthetic frames: a dark base, a byte-identical copy, a 4x4 "cursor" dot, and a
# window-sized bright block. Written with the standard library, the same P6 the
# QMP screendump writes.
python3 - "$TMP" <<'PY'
import sys
d = sys.argv[1]
W, H = 320, 240

def ppm(name, patch=None):
    px = bytearray(bytes((10, 10, 10)) * (W * H))
    if patch:
        x0, y0, x1, y1, c = patch
        for y in range(y0, y1):
            for x in range(x0, x1):
                i = (y * W + x) * 3
                px[i:i + 3] = bytes(c)
    with open(f"{d}/{name}", "wb") as f:
        f.write(b"P6\n%d %d\n255\n" % (W, H))
        f.write(bytes(px))

ppm("base.ppm")
ppm("same.ppm")
ppm("cursor.ppm", (5, 5, 9, 9, (240, 240, 240)))
ppm("window.ppm", (40, 40, 280, 200, (240, 240, 240)))
ppm("right.ppm", (180, 90, 300, 150, (240, 240, 240)))  # a 320-wide frame's right half
# A settling run: grows, grows, then holds still twice (settled).
for i, box in enumerate([(0, 0, 40, 40), (0, 0, 120, 120), (0, 0, 200, 200),
                         (0, 0, 200, 200), (0, 0, 200, 200)]):
    ppm(f"settle{i}.ppm", (*box, (240, 240, 240)))
# A churning run: never holds still.
for i in range(5):
    ppm(f"churn{i}.ppm", (0, 0, 30 + i * 40, 30 + i * 40, (240, 240, 240)))
open(f"{d}/bad.ppm", "wb").write(b"not a ppm at all")
# The real failed vmspawn capture: 5 colours, ~99.5% black, spread 34. It has
# "content", but no greeter could have painted a handful of glyph pixels.
px = bytearray(bytes((0, 0, 0)) * (W * H))
for i in range(0, 700, 3):
    px[i * 3 : i * 3 + 3] = bytes(((170, 170, 170), (85, 85, 85), (0, 0, 170), (0, 170, 0), (170, 0, 0))[i % 5])
with open(f"{d}/console.ppm", "wb") as f:
    f.write(b"P6\n%d %d\n255\n" % (W, H)); f.write(bytes(px))
# A UI: many colours in large blocks, not glyph-sized specks.
px = bytearray()
for y in range(H):
    for x in range(W):
        px += bytes(((x * 5) % 256, (y * 7) % 256, ((x + y) * 3) % 256))
with open(f"{d}/shell.ppm", "wb") as f:
    f.write(b"P6\n%d %d\n255\n" % (W, H)); f.write(bytes(px))
PY

field() { python3 "$VP" compare "$1" "$2" | python3 -c "import json,sys;print(json.load(sys.stdin)[\"$3\"])"; }
verdict() { field "$1" "$2" verdict; }

# 1. Identical frames -> same.
[[ "$(verdict "$TMP/base.ppm" "$TMP/same.ppm")" == same ]] \
  && ok "identical frames read as 'same'" \
  || no "identical frames" "comparator did not say 'same'"

# 2. A cursor-sized dot -> same (the perceptual tolerance; a raw byte compare fails here).
[[ "$(verdict "$TMP/base.ppm" "$TMP/cursor.ppm")" == same ]] \
  && ok "a cursor-sized dot still reads as 'same'" \
  || no "cursor dot" "a 4x4 change tripped the verdict - too sensitive to be useful"

# 3. A window-sized change -> changed (the control, seen going green).
[[ "$(verdict "$TMP/base.ppm" "$TMP/window.ppm")" == changed ]] \
  && ok "a window-sized change reads as 'changed'" \
  || no "window change" "a large change did not register - the check cannot pass"

# 4. The changed region is reported, and lands where the change is (right half).
center="$(field "$TMP/base.ppm" "$TMP/right.ppm" center)"   # e.g. [240, 120]
cx="$(printf '%s' "$center" | python3 -c 'import sys,ast;print(ast.literal_eval(sys.stdin.read())[0])' 2>/dev/null)"
if [[ -n "$cx" && "$cx" -gt 160 ]]; then
  ok "the changed region's centre ($center) is in the right half"
else
  no "changed region" "a change in the right half was not localised there (centre $center)"
fi
[[ "$(field "$TMP/base.ppm" "$TMP/same.ppm" region)" == None ]] \
  && ok "an unchanged frame reports no region" \
  || no "no-change region" "a same frame reported a changed region"

# 5. settled: a run that stops moving reports where (exit 0); one that never does exits 2.
python3 "$VP" settled "$TMP"/settle0.ppm "$TMP"/settle1.ppm "$TMP"/settle2.ppm "$TMP"/settle3.ppm "$TMP"/settle4.ppm >/dev/null; [[ $? -eq 0 ]] \
  && ok "a settling run is detected as settled" \
  || no "settled run" "a screen that stopped moving was not seen to settle"
python3 "$VP" settled "$TMP"/churn0.ppm "$TMP"/churn1.ppm "$TMP"/churn2.ppm "$TMP"/churn3.ppm "$TMP"/churn4.ppm >/dev/null; [[ $? -eq 2 ]] \
  && ok "a churning run is reported as never settled" \
  || no "churn run" "a screen that kept changing was wrongly called settled"

# 6. assert-changed exit codes: 2 for 'same', 0 for 'changed'.
python3 "$VP" assert-changed "$TMP/base.ppm" "$TMP/same.ppm" >/dev/null; [[ $? -eq 2 ]] \
  && ok "assert-changed exits 2 on no change" \
  || no "assert-changed same" "did not exit 2 on an unchanged screen"
python3 "$VP" assert-changed "$TMP/base.ppm" "$TMP/window.ppm" >/dev/null; [[ $? -eq 0 ]] \
  && ok "assert-changed exits 0 on a real change" \
  || no "assert-changed changed" "did not exit 0 on a changed screen"

# 5. A malformed frame is an error (exit 65), not a silent 'changed'/'same'.
python3 "$VP" compare "$TMP/bad.ppm" "$TMP/base.ppm" >/dev/null 2>&1; [[ $? -eq 65 ]] \
  && ok "a non-PPM input is a clean error, not a verdict" \
  || no "bad input" "a malformed PPM did not exit 65"

# 7. content: a flat frame (a dead display manager's black screen) is blank,
#    exit 2; a frame with a window on it has content, exit 0.
python3 "$VP" content "$TMP/base.ppm" >/dev/null; [[ $? -eq 2 ]] \
  && ok "a flat frame is blank (exit 2)" \
  || no "content blank" "a one-colour frame was not called blank"
python3 "$VP" content "$TMP/window.ppm" >/dev/null; [[ $? -eq 0 ]] \
  && ok "a frame with a window has content (exit 0)" \
  || no "content window" "a frame with a window on it was called blank"

# 8. MIN_SPREAD can say no to a frame the default accepts. A firmware boot's
#    first console lines have a nonzero spread, so --first-screen waiting for
#    the UI needs a threshold that rejects them. The same 230-spread frame
#    passes at 200 and fails at 400 - the argument is actually consulted.
python3 "$VP" content "$TMP/window.ppm" 200 >/dev/null; [[ $? -eq 0 ]] \
  && ok "a window frame passes a 200 spread floor" \
  || no "strict content" "min_spread=200 rejected a 230-spread frame"
python3 "$VP" content "$TMP/window.ppm" 400 >/dev/null; [[ $? -eq 2 ]] \
  && ok "the same frame fails a 400 spread floor" \
  || no "strict content control" "min_spread=400 accepted a 230-spread frame - the floor is ignored"
python3 "$VP" content "$TMP/cursor.ppm" 200 >/dev/null; [[ $? -eq 2 ]] \
  && ok "a cursor-sized mark is not mistaken for a UI" \
  || no "strict content cursor" "a tiny mark passed a UI-level spread floor"

# 9. ui: the console frame that used to pass as a screenshot must go red, and a
#    UI frame must go green. Both directions are asserted, not just the green.
python3 "$VP" ui "$TMP/console.ppm" >/dev/null; [[ $? -eq 2 ]] \
  && ok "a glyph-on-black console frame is not a UI (exit 2)" \
  || no "ui console" "a VGA console frame was accepted as a UI screenshot"
python3 "$VP" ui "$TMP/shell.ppm" >/dev/null; [[ $? -eq 0 ]] \
  && ok "a compositor-like frame is a UI (exit 0)" \
  || no "ui shell" "a real UI-shaped frame was refused - the guard cannot pass"
python3 "$VP" ui "$TMP/bad.ppm" >/dev/null 2>&1; [[ $? -eq 65 ]] \
  && ok "a malformed frame is a ui error, not a console verdict" \
  || no "ui bad input" "a non-PPM did not exit 65"

printf '\n%d ok, %d failed\n' "$pass_n" "$fail_n"
[[ $fail_n -eq 0 ]]
