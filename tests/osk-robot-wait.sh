#!/usr/bin/env bash
# Proves osk_robot.py's prompt detector can say no as well as yes (host only).
#
# The robot taps the passphrase only once button_drawn() sees the OSK button.
# A detector that always says yes is the old fixed-delay robot again (it
# tapped 23 characters into a boot that had no prompt yet); one that always
# says no hangs every encrypted boot. Frames are synthetic PPMs at the real
# 1280x800 layout, with the button position read from osk-us-keymap.tsv.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root="$here/.."
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT

# A fresh bytecode cache: min()/max() mutations are the same length, so a
# same-second edit otherwise runs the old .pyc and a mutation reads green.
PYTHONPYCACHEPREFIX="$work/pyc" python3 - "$root/lib" "$root/boot-probes/osk-us-keymap.tsv" "$work" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import osk_robot as r

size, keys, _ = r.load_layout(sys.argv[2])
w, h = size
bx, by = keys["button"]
work = sys.argv[3]

def frame(name, paint=(), rgb=None):
    px = bytearray(w * h * 3)
    for (x0, y0, x1, y1, v) in paint:
        for y in range(y0, y1):
            for x in range(x0, x1):
                i = (y * w + x) * 3
                px[i:i + 3] = bytes(v) if isinstance(v, tuple) else bytes((v, v, v))
    path = "%s/%s.ppm" % (work, name)
    with open(path, "wb") as f:
        f.write(b"P6\n# qemu\n%d %d\n255\n" % (w, h))
        f.write(px)
    return path

cases = [
    ("black splash", frame("black"), False),
    ("logo in the middle only", frame("logo", [(w//2 - 60, h//2 - 60, w//2 + 60, h//2 + 60, 240)]), False),
    ("one stray pixel at the button", frame("stray", [(bx, by, bx + 1, by + 1, 255)]), False),
    ("dim card, no icon", frame("dim", [(bx - 38, by - 22, bx + 38, by + 22, 40)]), False),
    ("button with its light icon", frame("button", [(bx - 38, by - 22, bx + 38, by + 22, 30),
                                                    (bx - 20, by - 6, bx + 20, by + 6, 235)]), True),
    ("button shown (coral icon)", frame("coral", [(bx - 38, by - 22, bx + 38, by + 22, (68, 40, 32)),
                                                 (bx - 20, by - 6, bx + 20, by + 6, (255, 127, 80))]), True),
    ("dim coral card, no icon", frame("dimcoral", [(bx - 38, by - 22, bx + 38, by + 22, (68, 40, 32))]), False),
]
fails = 0
for name, path, want in cases:
    got = r.button_drawn(path, bx, by)
    ok = got == want
    fails += not ok
    print("%s %s (want %s, got %s)" % ("PASS" if ok else "FAIL", name, want, got))
print("%d/%d" % (len(cases) - fails, len(cases)))
sys.exit(1 if fails else 0)
PY
