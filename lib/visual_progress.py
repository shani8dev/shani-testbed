#!/usr/bin/env python3
"""Did a GUI action change the screen? A dependency-free framebuffer diff.

The harness drives a VM's desktop over QMP and screendumps the framebuffer as a
P6 PPM (`qmp_client.py screendump`). What it could not do was *verify* a step:
a click that misses, a type into an unfocused window, or a hung app all leave the
screen unchanged, and the harness called the step done anyway.

This compares two PPM captures and says whether the screen actually changed - the
`extra_soul_wait` / stall-breaker idea from AIYantra's "Extra" desktop engine
(perceptual-hash diff plus a pixel-change fraction), reimplemented in the standard
library so it needs no Pillow, numpy or imagehash. A test VM is fully ours, so
there is none of Chronoa's screen-capture consent to weigh here.

The two signals, together:

- **Average hash (aHash).** Both frames are reduced to a `GRID`x`GRID` grayscale
  thumbnail; each cell becomes one bit, set when it is brighter than the frame's
  mean. The Hamming distance between the two hashes is how much the *layout* of
  light and dark moved - robust to a blinking cursor or one-pixel jitter, which
  a raw byte compare is not.
- **Changed-cell fraction.** Of the same thumbnail cells, the share whose
  brightness moved by more than `CELL_DELTA`. This catches a large, uniform
  change (a window that went all white) that barely moves the hash.

Either one over its floor means the screen changed. Both near zero means it did
not - the signal a step did nothing.

Usage:
    visual_progress.py compare BEFORE.ppm AFTER.ppm      # prints a JSON verdict
    visual_progress.py assert-changed BEFORE.ppm AFTER.ppm  # exit 0 changed, 2 same
    visual_progress.py content FRAME.ppm                  # exit 0 something drawn, 2 blank
    visual_progress.py ui FRAME.ppm                       # exit 0 a UI, 2 a text console
"""

from __future__ import annotations

import json
import sys
from collections import Counter

#: Thumbnail edge. 16 gives a 256-bit hash - fine enough to place a change on the
#: screen, coarse enough that a cursor blink or a clock tick does not trip it.
GRID = 16

#: A cell counts as moved when its 0-255 grayscale shifts by more than this.
CELL_DELTA = 24

#: The screen "changed" when the hash moved at least this many bits...
HAMMING_FLOOR = 6
#: ...or at least this fraction of cells moved (a big uniform change the hash misses).
FRACTION_FLOOR = 0.04


class PPMError(ValueError):
    """A file that is not a readable P6 PPM. The message is fit to print."""


def _read_token(data: bytes, pos: int) -> "tuple[bytes, int]":
    """One whitespace-delimited header token from `pos`, skipping '#' comments."""
    n = len(data)
    while pos < n and data[pos : pos + 1].isspace():
        pos += 1
    if pos < n and data[pos : pos + 1] == b"#":
        while pos < n and data[pos : pos + 1] not in (b"\n", b"\r"):
            pos += 1
        return _read_token(data, pos)
    start = pos
    while pos < n and not data[pos : pos + 1].isspace():
        pos += 1
    return data[start:pos], pos


def load_ppm(path: str) -> "tuple[int, int, bytes]":
    """(width, height, rgb_bytes) from a binary P6 PPM; raises PPMError otherwise."""
    with open(path, "rb") as handle:
        data = handle.read()
    if not data.startswith(b"P6"):
        raise PPMError(f"{path} is not a P6 PPM (QMP screendump writes P6)")
    pos = 2
    width_tok, pos = _read_token(data, pos)
    height_tok, pos = _read_token(data, pos)
    maxval_tok, pos = _read_token(data, pos)
    try:
        width, height, maxval = int(width_tok), int(height_tok), int(maxval_tok)
    except ValueError:
        raise PPMError(f"{path} has a malformed PPM header")
    if maxval != 255:
        raise PPMError(f"{path} maxval {maxval} unsupported; expected 255")
    pos += 1  # the single whitespace byte after maxval, before the pixels
    pixels = data[pos : pos + width * height * 3]
    if len(pixels) < width * height * 3:
        raise PPMError(
            f"{path} is truncated: {len(pixels)} of {width * height * 3} pixel bytes"
        )
    return width, height, pixels


def thumbnail(path: str, grid: int = GRID) -> "tuple[list[int], int, int]":
    """(cells, width, height): a grid*grid list of 0-255 grayscale cell averages,
    each the mean luminance of the pixels sampled from that cell, and the frame's
    pixel size (so a changed region can be reported in real coordinates)."""
    width, height, px = load_ppm(path)
    if width == 0 or height == 0:
        raise PPMError(f"{path} has a zero dimension")
    cells = []
    for gy in range(grid):
        y0, y1 = (
            gy * height // grid,
            max(gy * height // grid + 1, (gy + 1) * height // grid),
        )
        # Sample a bounded number of rows/cols per cell so a 4K frame stays cheap.
        ys = range(y0, y1, max(1, (y1 - y0) // 4 or 1))
        for gx in range(grid):
            x0, x1 = (
                gx * width // grid,
                max(gx * width // grid + 1, (gx + 1) * width // grid),
            )
            xs = range(x0, x1, max(1, (x1 - x0) // 4 or 1))
            total = count = 0
            for y in ys:
                row = (y * width) * 3
                for x in xs:
                    i = row + x * 3
                    # Rec. 601 luma, integer: (r*77 + g*150 + b*29) >> 8
                    total += (px[i] * 77 + px[i + 1] * 150 + px[i + 2] * 29) >> 8
                    count += 1
            cells.append(total // count if count else 0)
    return cells, width, height


def _ahash(cells: "list[int]") -> int:
    mean = sum(cells) // len(cells)
    bits = 0
    for i, value in enumerate(cells):
        if value > mean:
            bits |= 1 << i
    return bits


def _region(moved_cells: "list[tuple[int, int]]", grid: int, width: int, height: int):
    """The pixel bounding box [x0, y0, x1, y1] of the changed grid cells, and its
    centre [cx, cy] - what a slot-test asserts against ("the menu opened to the
    right of the click"). None when nothing moved."""
    if not moved_cells:
        return None, None
    gxs = [gx for gx, _ in moved_cells]
    gys = [gy for _, gy in moved_cells]
    x0 = min(gxs) * width // grid
    y0 = min(gys) * height // grid
    x1 = (max(gxs) + 1) * width // grid
    y1 = (max(gys) + 1) * height // grid
    return [x0, y0, x1, y1], [(x0 + x1) // 2, (y0 + y1) // 2]


def compare(before_path: str, after_path: str, grid: int = GRID) -> dict:
    """How much the screen changed between two PPM frames, where, and a verdict."""
    a, _aw, _ah = thumbnail(before_path, grid)
    b, width, height = thumbnail(
        after_path, grid
    )  # the "after" frame is the screen now
    hamming = bin(_ahash(a) ^ _ahash(b)).count("1")
    moved_cells = [
        (i % grid, i // grid)
        for i, (x, y) in enumerate(zip(a, b))
        if abs(x - y) > CELL_DELTA
    ]
    fraction = len(moved_cells) / len(a)
    changed = hamming >= HAMMING_FLOOR or fraction >= FRACTION_FLOOR
    region, center = _region(moved_cells, grid, width, height)
    return {
        "verdict": "changed" if changed else "same",
        "hamming": hamming,
        "changed_cells": len(moved_cells),
        "changed_fraction": round(fraction, 4),
        "region": region,
        "center": center,
        "grid": grid,
    }


#: Consecutive "same" comparisons that mean the screen has stopped moving.
STABLE_RUN = 2


#: A frame is blank when its brightest and darkest cells are this close: one
#: colour (a black screen, a background with nothing on it).
CONTENT_SPREAD = 16


def content(path: str, grid: int = GRID, min_spread: int = CONTENT_SPREAD) -> dict:
    """Is anything drawn on this frame, or is it one flat colour? The question
    a first-boot screenshot has to answer before anyone looks at it: a display
    manager that died leaves a black (or plain background) screen, and a
    screenshot of that "succeeds" as well as one of the setup.

    Boot text also has a nonzero spread (two niri/greetd lines: 34). A caller
    waiting for a UI raises min_spread so log-only frames do not count."""
    cells, width, height = thumbnail(path, grid)
    spread = max(cells) - min(cells)
    return {
        "verdict": "content" if spread > min_spread else "blank",
        "spread": spread,
        "width": width,
        "height": height,
    }


#: A captured frame is refused as a UI when it looks like the VGA TEXT console:
#: a handful of glyph colours on an almost-uniform background. Measured on a
#: real failed boot: 5 colours, 99.5% black, spread 34 - `content` saw "content"
#: and the harness passed a console frame off as the greeter. A real shell has
#: large blocks and many colours; requiring both keeps a flat dark UI plausible.
UI_COLORS = 32
UI_DOMINANT = 0.9
UI_SPREAD = 32


def ui(path: str) -> dict:
    """Is this frame a compositor UI, or just the VGA console? A dependency-free
    guard for screenshot modes: a frame that cannot show the UI must not pass
    as one. Sampling every fourth pixel keeps a 4K capture cheap."""
    width, height, px = load_ppm(path)
    count = width * height
    samples = Counter(px[i : i + 3] for i in range(0, count * 3, 12))
    colors = len(samples)
    dominant = max(samples.values()) / sum(samples.values())
    cells, _, _ = thumbnail(path)
    spread = max(cells) - min(cells)
    verdict = (
        "ui"
        if (colors >= UI_COLORS and spread > CONTENT_SPREAD)
        or (colors >= 8 and dominant <= UI_DOMINANT and spread > UI_SPREAD)
        else "console"
    )
    return {
        "verdict": verdict,
        "colors": colors,
        "dominant": round(dominant, 4),
        "spread": spread,
    }


def settled(frame_paths: "list[str]", stable_run: int = STABLE_RUN, grid: int = GRID):
    """The index of the first frame by which the screen had held still for
    `stable_run` comparisons in a row (settled), or None if it never did.

    The adaptive wait Extra calls `extra_soul_wait`: instead of a fixed sleep
    after an action, the harness screendumps a few times and asks this where the
    animation stopped - so a slow dialog is waited out and a fast one is not
    waited on needlessly. The capturing is the caller's (the harness already
    screendumps); this is only the "has it stopped" judgement, so it stays
    host-testable against a fixed sequence of frames.
    """
    if len(frame_paths) < stable_run + 1:
        return None  # too few frames to prove it held still
    run = 0
    for i in range(1, len(frame_paths)):
        if compare(frame_paths[i - 1], frame_paths[i], grid)["verdict"] == "same":
            run += 1
            if run >= stable_run:
                return i
        else:
            run = 0
    return None


def main(argv: "list[str]") -> int:
    if argv[:1] == ["content"] and len(argv) in (2, 3):
        try:
            minimum = int(argv[2]) if len(argv) == 3 else CONTENT_SPREAD
        except ValueError:
            sys.stderr.write("visual_progress: content MIN_SPREAD must be an integer\n")
            return 64
        try:
            result = content(argv[1], min_spread=minimum)
        except (OSError, PPMError) as exc:
            sys.stderr.write(f"visual_progress: {exc}\n")
            return 65
        print(json.dumps(result))
        return 0 if result["verdict"] == "content" else 2
    if argv[:1] == ["ui"] and len(argv) == 2:
        try:
            result = ui(argv[1])
        except (OSError, PPMError) as exc:
            sys.stderr.write(f"visual_progress: {exc}\n")
            return 65
        print(json.dumps(result))
        return 0 if result["verdict"] == "ui" else 2
    if argv[:1] == ["settled"]:
        paths = argv[1:]
        if len(paths) < STABLE_RUN + 1:
            sys.stderr.write(
                "usage: visual_progress.py settled FRAME1.ppm FRAME2.ppm FRAME3.ppm [...]\n"
            )
            return 64
        try:
            where = settled(paths)
        except (OSError, PPMError) as exc:
            sys.stderr.write(f"visual_progress: {exc}\n")
            return 65
        print(json.dumps({"settled_at": where, "frames": len(paths)}))
        return 0 if where is not None else 2

    if len(argv) != 3 or argv[0] not in ("compare", "assert-changed"):
        sys.stderr.write(
            "usage: visual_progress.py compare|assert-changed BEFORE.ppm AFTER.ppm\n"
            "       visual_progress.py content FRAME.ppm [MIN_SPREAD]\n"
            "       visual_progress.py ui FRAME.ppm\n"
            "       visual_progress.py settled FRAME1.ppm FRAME2.ppm FRAME3.ppm [...]\n"
        )
        return 64
    try:
        result = compare(argv[1], argv[2])
    except (OSError, PPMError) as exc:
        sys.stderr.write(f"visual_progress: {exc}\n")
        return 65
    print(json.dumps(result))
    if argv[0] == "assert-changed":
        return 0 if result["verdict"] == "changed" else 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
