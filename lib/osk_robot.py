#!/usr/bin/env python3
"""Robot-click a ShaniOS Plymouth OSK at the LUKS prompt.

Usage: osk_robot.py <qmp.sock> <passphrase> <layout.tsv>

layout.tsv is `shanios-osk --layout W H` output for the boot's screen size
and keyboard layout (boot-probes/osk-us-keymap.tsv is us at 1280x800):
`button X Y`, `char C X Y LEVEL`, `shift|altgr|enter|back X Y`. Shift and
AltGr are one-shot on the OSK, so a level-1 character is shift then key.
Clicks are QMP input-send-event on the VM's usb-tablet (absolute axes).
"""

import sys
import time

sys.path.insert(0, __file__.rsplit("/", 1)[0])
import qmp_client as q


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

    click(ch, *keys["button"], w, h)          # a tablet does not auto-show it
    time.sleep(0.8)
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
    click(ch, *keys["enter"], w, h)
    print("osk_robot: clicked %d/%d chars + enter" % (typed, len(text)), file=sys.stderr)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ConnectionError, ValueError, TypeError, KeyError) as e:
        print("osk_robot: %s" % e, file=sys.stderr)
        sys.exit(1)
