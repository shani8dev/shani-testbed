#!/usr/bin/env python3
"""Robot-click a ShaniOS Plymouth OSK at the LUKS prompt.

Usage: osk_robot.py <qmp.sock> <passphrase> <layout.tsv>

layout.tsv is `shanios-osk --layout W H` output for the boot's screen size
and keyboard layout (boot-probes/osk-us-keymap.tsv is us at 1280x800):
`button X Y`, `char C X Y LEVEL`, `shift|altgr|enter|back X Y`. Shift and
AltGr are one-shot on the OSK, so a level-1 character is shift then key.
Clicks are QMP input-send-event on the VM's usb-tablet (absolute axes).

It does not click on a timer. Taps before systemd-ask-password exists are
dropped, and under TCG (plus the 5 s boot menu) the prompt can come well
after any fixed delay, so a timed run once tapped all 23 characters into
nothing and the boot sat at the prompt for the rest of its 1800 s. The
robot polls QMP screendumps until the OSK button is drawn (the theme shows
it only at the password prompt, with a pointer present) and only then taps.
OSK_ROBOT_WAIT caps that wait (seconds, default 900).

With OSK_ROBOT_FRAMES=<dir> it keeps the real boot frames it saw:
prompt.ppm, keyboard.ppm and typed.ppm (the dots, just before Enter).
"""

import os
import shutil
import sys
import tempfile
import time

sys.path.insert(0, __file__.rsplit("/", 1)[0])
import qmp_client as q


def read_ppm(path):
    """(w, h, rgb bytes) of a binary P6 PPM, as QEMU's screendump writes it."""
    with open(path, "rb") as f:
        data = f.read()
    fields, pos = [], 0
    while len(fields) < 4:
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            pos = data.index(b"\n", pos) + 1
            continue
        end = pos
        while not data[end:end + 1].isspace():
            end += 1
        fields.append(data[pos:end])
        pos = end
    if fields[0] != b"P6":
        raise ValueError("not a P6 PPM: %r" % fields[0])
    w, h = int(fields[1]), int(fields[2])
    return w, h, data[pos + 1:pos + 1 + w * h * 3]


def button_drawn(ppm, x, y, half_w=30, half_h=14, light=150):
    """True when the OSK button at (x, y) shows its light keyboard icon.

    Before the prompt that corner of the splash is black; the button's icon
    is C_TEXT (near white) while the keyboard is hidden and C_ACCENT (coral,
    255,127,80) while it is shown, so "bright" is any channel >= light. A
    count, not one pixel, so a stray glyph cannot pass it alone."""
    w, h, rgb = read_ppm(ppm)
    hits = 0
    for yy in range(max(0, y - half_h), min(h, y + half_h + 1)):
        row = yy * w * 3
        for xx in range(max(0, x - half_w), min(w, x + half_w + 1)):
            i = row + xx * 3
            if max(rgb[i], rgb[i + 1], rgb[i + 2]) >= light:
                hits += 1
    return hits >= 12


def screendump(ch, path):
    ch.rpc("screendump", {"filename": os.path.abspath(path)})


def keep_frame(src, dst):
    """Copy, never rename: the probe sits in the container's tmpfs /tmp and
    the frames dir on the bind-mounted disk, so os.replace fails EXDEV (it
    once killed the robot at the prompt, before a single tap). A frame is a
    souvenir - failing to keep one must not stop the unlock."""
    try:
        shutil.copyfile(src, dst)
    except OSError as e:
        print("osk_robot: could not keep %s: %s" % (dst, e), file=sys.stderr)


def frame(ch, frames, name):
    if not frames:
        return
    try:
        screendump(ch, os.path.join(frames, name))
    except (OSError, RuntimeError) as e:
        print("osk_robot: could not keep %s: %s" % (name, e), file=sys.stderr)


def wait_for_prompt(ch, x, y, timeout, frames):
    fd, probe = tempfile.mkstemp(suffix=".ppm")
    os.close(fd)
    t0 = time.time()
    try:
        while time.time() - t0 < timeout:
            screendump(ch, probe)
            if button_drawn(probe, x, y):
                print("prompt up after %ds" % (time.time() - t0), file=sys.stderr)
                if frames:
                    keep_frame(probe, os.path.join(frames, "prompt.ppm"))
                return True
            time.sleep(2)
        return False
    finally:
        if os.path.exists(probe):
            os.remove(probe)


def click(ch, x, y, w, h):
    for axis, v, size in (("x", x, w), ("y", y, h)):
        ch.rpc("input-send-event", {"events": [
            {"type": "abs", "data": {"axis": axis, "value": int(v * 32767 / size)}}]})
    for down in (True, False):
        ch.rpc("input-send-event", {"events": [
            {"type": "btn", "data": {"down": down, "button": "left"}}]})
    print("clicked (%s,%s)" % (x, y), file=sys.stderr)


def load_layout(path):
    size, keys, chars = None, {}, {}
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if line.startswith("# shanios-osk layout "):
                size = tuple(int(v) for v in line.split()[3].split("x"))
                continue
            p = line.split("\t")
            if p[0] == "char" and len(p) == 5:
                c, x, y, lv = p[1], int(p[2]), int(p[3]), int(p[4])
                if c not in chars or lv < chars[c][2]:
                    chars[c] = (x, y, lv)
            elif len(p) == 3:
                keys.setdefault(p[0], (int(p[1]), int(p[2])))
    return size, keys, chars


def main():
    sock, text, layout_path = sys.argv[1], sys.argv[2], sys.argv[3]
    size, keys, chars = load_layout(layout_path)

    ch = q.Channel(sock, timeout=120)
    ch.reply()
    ch.rpc("qmp_capabilities")
    w, h = q.framebuffer_size(ch)
    print("framebuffer %dx%d, layout %s" % (w, h, size), file=sys.stderr)
    if size and size != (w, h):
        print("osk_robot: layout is for %dx%d, screen is %dx%d" % (size + (w, h)), file=sys.stderr)
        return 1

    frames = os.environ.get("OSK_ROBOT_FRAMES") or None
    if frames:
        os.makedirs(frames, exist_ok=True)
    wait = float(os.environ.get("OSK_ROBOT_WAIT", "900"))
    if not wait_for_prompt(ch, *keys["button"], wait, frames):
        print("osk_robot: no passphrase prompt (OSK button never drawn) in %ds" % wait,
              file=sys.stderr)
        return 1

    click(ch, *keys["button"], w, h)          # a tablet does not auto-show it
    time.sleep(0.8)
    if frames:
        time.sleep(0.7)
    frame(ch, frames, "keyboard.ppm")
    typed = 0
    for c in text:
        if c not in chars:
            print("osk_robot: no key for %r" % c, file=sys.stderr)
            return 1
        x, y, lv = chars[c]
        if lv & 1:
            click(ch, *keys["shift"], w, h); time.sleep(0.15)
        if lv & 2:
            click(ch, *keys["altgr"], w, h); time.sleep(0.15)
        click(ch, x, y, w, h)
        typed += 1
        time.sleep(0.15)
    if frames:
        time.sleep(0.5)
    frame(ch, frames, "typed.ppm")
    click(ch, *keys["enter"], w, h)
    print("osk_robot: clicked %d/%d chars + enter" % (typed, len(text)), file=sys.stderr)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ConnectionError, ValueError, TypeError, KeyError) as e:
        print("osk_robot: %s" % e, file=sys.stderr)
        sys.exit(1)
