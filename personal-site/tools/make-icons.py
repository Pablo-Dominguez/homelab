#!/usr/bin/env python3
"""Render public/favicon.svg into the raster icons browsers actually ask for.

    python3 tools/make-icons.py              # rewrites public/*.png + favicon.ico
    python3 tools/make-icons.py /tmp/out     # or render somewhere else

Why this exists: `favicon.svg` is what modern browsers use, but Safari and iOS do
not render SVG favicons (and an `apple-touch-icon` must be a PNG, 180x180, or
iOS puts a screenshot of the page on the home screen), Chrome wants a 192/512
PNG in the manifest before it offers "Install", and a missing `/favicon.ico` is a
404 that a few clients request on every visit. Deriving the rasters from the same
vector source keeps them from drifting.

Only the commands favicon.svg uses are implemented (M m H h V v L l C c S s Z):
the host has neither rsvg-convert, inkscape nor cairosvg, so the path is
flattened here and filled with PIL at 8x supersampling. Requires Pillow.
"""
import re
import sys
from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parent.parent
SVG = ROOT / "public" / "favicon.svg"
SS = 8  # supersampling factor

NUM = re.compile(r"[-+]?(?:\d*\.\d+|\d+)(?:[eE][-+]?\d+)?")
CMD = re.compile(r"[MmHhVvCcSsLlZz]")


def tokenize(d):
    """Yield (command, [numbers]) pairs from a path's `d` attribute."""
    i, cmd = 0, None
    while i < len(d):
        m = CMD.match(d, i)
        if m:
            cmd = m.group(0)
            i = m.end()
            nums = []
            while True:
                mm = NUM.match(d, i)
                if not mm:
                    break
                nums.append(float(mm.group(0)))
                i = mm.end()
                while i < len(d) and d[i] in " ,\t\n":  # separators
                    i += 1
                if i < len(d) and CMD.match(d, i):  # next command starts
                    break
            yield cmd, nums
        elif d[i] in " ,\t\n":
            i += 1
        else:
            raise ValueError(f"unexpected {d[i]!r} at {i}")


def bezier(p0, p1, p2, p3, steps=24):
    pts = []
    for k in range(1, steps + 1):
        t, u = k / steps, 1 - k / steps
        pts.append(
            (
                u**3 * p0[0] + 3 * u * u * t * p1[0] + 3 * u * t * t * p2[0] + t**3 * p3[0],
                u**3 * p0[1] + 3 * u * u * t * p1[1] + 3 * u * t * t * p2[1] + t**3 * p3[1],
            )
        )
    return pts


def flatten(d):
    """Return the subpaths of `d` (lists of absolute points), one per contour."""
    subpaths, cur = [], []
    x = y = 0.0
    start = (0.0, 0.0)
    last_ctrl = None  # reflection point for the smooth `s`

    for cmd, n in tokenize(d):
        rel = cmd.islower()
        c = cmd.upper()
        if c == "Z":
            if cur:
                cur.append(start)
                subpaths.append(cur)
                cur = []
            x, y = start
            last_ctrl = None
        elif c == "M":
            for idx, (px, py) in enumerate(zip(n[0::2], n[1::2])):
                if rel:
                    px, py = x + px, y + py
                x, y = px, py
                if idx:
                    cur.append((x, y))
                else:
                    if cur:
                        subpaths.append(cur)
                    cur = [(x, y)]
                    start = (x, y)
            last_ctrl = None
        elif c in "HV":
            for v in n:
                if c == "H":
                    x = x + v if rel else v
                else:
                    y = y + v if rel else v
                cur.append((x, y))
            last_ctrl = None
        elif c == "L":
            for px, py in zip(n[0::2], n[1::2]):
                if rel:
                    px, py = x + px, y + py
                x, y = px, py
                cur.append((x, y))
            last_ctrl = None
        elif c in "CS":
            pairs = list(zip(n[0::2], n[1::2]))
            if c == "C":
                groups = [pairs[i : i + 3] for i in range(0, len(pairs), 3)]
            else:
                groups = [[None] + pairs[i : i + 2] for i in range(0, len(pairs), 2)]
            for g in groups:
                if c == "C":
                    (x1, y1), (x2, y2), (x3, y3) = g
                    if rel:
                        x1, y1, x2, y2, x3, y3 = (
                            x + x1, y + y1, x + x2, y + y2, x + x3, y + y3,
                        )
                else:
                    (x2, y2), (x3, y3) = g[1], g[2]
                    if rel:
                        x2, y2, x3, y3 = x + x2, y + y2, x + x3, y + y3
                    x1, y1 = (x, y) if last_ctrl is None else (2 * x - last_ctrl[0], 2 * y - last_ctrl[1])
                cur.extend(bezier((x, y), (x1, y1), (x2, y2), (x3, y3)))
                last_ctrl = (x2, y2)
                x, y = x3, y3
        else:
            raise ValueError(f"unsupported path command {cmd!r}")

    if cur:
        subpaths.append(cur)
    return subpaths


def read_spec(svg=SVG):
    """Pull the geometry and colours out of favicon.svg."""
    text = svg.read_text(encoding="utf-8")
    view = float(re.search(r'viewBox="0 0 ([\d.]+)', text).group(1))
    rect = re.search(r"<rect[^>]*>", text).group(0)
    bg = re.search(r'fill="(#[0-9a-fA-F]{3,6})"', rect).group(1)
    rx = float(re.search(r'rx="([\d.]+)"', rect).group(1)) if 'rx="' in rect else 0.0
    paths = []
    for block in re.findall(r"<path[^>]*>", text):
        d = re.search(r'd="([^"]+)"', block).group(1)
        fill = re.search(r'fill="(#[0-9a-fA-F]{3,6})"', block)
        paths.append((flatten(d), fill.group(1) if fill else "#000000"))
    if not paths:
        raise ValueError(f"no <path> in {svg}")
    # The first contour of the first path is the mark; a second one is the counter
    # of a letter like P. Later paths would need compositing, which this does not do.
    return {"view": view, "bg": bg, "rx": rx, "contours": paths[0][0], "fg": paths[0][1]}



def render(spec, size, *, square=False, mark_scale=1.0):
    """A tile of `size` px: rounded (the favicon) or full-bleed (iOS/maskable)."""
    big = size * SS
    img = Image.new("RGBA", (big, big), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    if square:
        draw.rectangle([0, 0, big - 1, big - 1], fill=spec["bg"])
    else:
        draw.rounded_rectangle(
            [0, 0, big - 1, big - 1], radius=spec["rx"] / spec["view"] * big, fill=spec["bg"]
        )

    scale = big / spec["view"] * mark_scale
    offset = (big - spec["view"] * scale) / 2  # centre the scaled mark on the tile

    def tx(p):
        return (offset + p[0] * scale, offset + p[1] * scale)

    # Contour 0 is the letter; contour 1 (if present) is its counter. Painting the
    # counter in the tile colour is exact because the mark never leaves the tile.
    for i, contour in enumerate(spec["contours"]):
        draw.polygon([tx(p) for p in contour], fill=spec["fg"] if i == 0 else spec["bg"])

    return img.resize((size, size), Image.LANCZOS)


def main(out: Path):
    spec = read_spec()
    out.mkdir(parents=True, exist_ok=True)
    written = [
        # Chrome/Firefox/Edge prefer the SVG; these are the PNG fallbacks and the
        # manifest/apple-touch entries (that last one must be opaque and square:
        # iOS rounds it itself, and a transparent corner turns black).
        ("icon-192.png", render(spec, 192)),
        ("icon-512.png", render(spec, 512)),
        ("favicon-32.png", render(spec, 32)),
        ("apple-touch-icon.png", render(spec, 180, square=True, mark_scale=0.78).convert("RGB")),
        # Android's maskable safe zone is the central 80%, so the letter sits at 60%.
        ("maskable-512.png", render(spec, 512, square=True, mark_scale=0.6).convert("RGB")),
    ]
    for name, img in written:
        img.save(out / name)
    # 16/32/48 in one file: what Safari, the OS file manager and old clients fetch
    # at /favicon.ico without being told.
    render(spec, 64).save(out / "favicon.ico", sizes=[(16, 16), (32, 32), (48, 48)])
    written.append(("favicon.ico", None))

    for name, _ in written:
        print(f"{name}: {(out / name).stat().st_size} bytes")


if __name__ == "__main__":
    main(Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "public")

