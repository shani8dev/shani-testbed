#!/bin/bash
# The game controller's pointer (shani-shell bridge/gamepad.py: the right stick
# moves a virtual mouse, LB held makes it a wheel, the triggers click), measured
# where it is safe to make one: a firmware boot's OWN kernel. A uinput device
# made under systemd-nspawn or in the shell's dev container is a device of the
# HOST's kernel, and would move the developer's real pointer - which is why the
# shell's own session points SHANI_UINPUT at nothing and only a stand-in pointer
# is unit-tested there. This makes the real one and reads it back through evdev,
# as a compositor would: the struct the bridge hands UI_DEV_SETUP, the name, the
# capabilities, and what the stick, LB + stick and RT send.
#
#   iso-install -p <profile> --boot-only --iso=iso-latest \
#     --console-put=/opt/shani-shell/bridge/gamepad.py:/tmp/gamepad.py \
#     --console-put=/opt/shani-testbed/boot-probes/pad-pointer-facts.sh:/tmp/pad-pointer-facts.sh \
#     --console-exec="bash /tmp/pad-pointer-facts.sh" --boot-timeout=900
#
# Prints `PADFACT key=value` lines; boot-probes/pad-pointer-verify.sh turns
# them into RESULT lines (tests/pad-pointer-verify-results.sh: it can say no).
set -u
f() { printf 'PADFACT %s=%s\n' "$1" "${2-}"; }
f kernel "$(uname -r)"
[ -f /tmp/gamepad.py ] && f bridge present || { f bridge missing; exit 0; }
[ -c /dev/uinput ] || modprobe uinput 2>/dev/null
[ -c /dev/uinput ] && f uinput present || { f uinput missing; exit 0; }
python3 - <<'PY'
import importlib.util, os, select, struct, sys, time
spec = importlib.util.spec_from_file_location("gamepad", "/tmp/gamepad.py")
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
def f(k, v): print("PADFACT %s=%s" % (k, v), flush=True)

try:
    p = g.Pointer("/dev/uinput")
except OSError as e:
    f("created", "no:" + str(e)); sys.exit(0)
f("created", "yes")
time.sleep(0.5)                                  # udev makes the node
node, caps = None, ""
block = ""
for part in open("/proc/bus/input/devices").read().split("\n\n"):
    if g.POINTER_NAME.decode() in part:
        block = part
for line in block.splitlines():
    if line.startswith("H: Handlers="):
        node = next((h for h in line.split("=", 1)[1].split() if h.startswith("event")), None)
    if line.startswith("B: REL="):
        caps = line.split("=", 1)[1].strip()
f("listed", "yes" if block else "no")
f("node", node or "")
f("rel_caps", caps)
if not node:
    sys.exit(0)
fd = os.open("/dev/input/" + node, os.O_RDONLY | os.O_NONBLOCK)
EV = struct.Struct("llHHi")

def drain(wait=0.4):
    got, end = [], time.time() + wait
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            data = os.read(fd, EV.size * 64)
            for i in range(0, len(data) - EV.size + 1, EV.size):
                _, _, t, c, v = EV.unpack_from(data, i)
                if t != 0:                       # not SYN
                    got.append((t, c, v))
    return got

# the stick, through Nav as the reader runs it: a second to the right
clock = [0.0]
n = g.Nav(lambda k: None, lambda s: None, lambda: clock[0])
n.pointer = p
n.event(3, 0x03, 32767)
for _ in range(60):
    clock[0] += g.FRAME
    n.tick()
n.event(3, 0x03, 0); n.tick()
ev = drain()
f("stick_rel_x", sum(v for t, c, v in ev if t == g.EV_REL and c == g.REL_X))
f("stick_rel_y", sum(v for t, c, v in ev if t == g.EV_REL and c == g.REL_Y))
# LB held, the stick up a second: the wheel, not the pointer
n.event(1, 0x136, 1)
n.event(3, 0x04, -32768)
for _ in range(60):
    clock[0] += g.FRAME
    n.tick()
n.event(3, 0x04, 0); n.tick()
n.event(1, 0x136, 0)
ev = drain()
f("lb_wheel", sum(v for t, c, v in ev if t == g.EV_REL and c == g.REL_WHEEL))
f("lb_rel_y", sum(v for t, c, v in ev if t == g.EV_REL and c == g.REL_Y))
# RT: the left button down and up
n.event(1, 0x139, 1); n.event(1, 0x139, 0)
ev = drain()
f("rt_left", ",".join(str(v) for t, c, v in ev if t == 1 and c == g.BTN_LEFT))
os.close(fd)
p.close()
time.sleep(0.3)
f("gone", "no" if g.POINTER_NAME.decode() in open("/proc/bus/input/devices").read() else "yes")
PY
f done 1
