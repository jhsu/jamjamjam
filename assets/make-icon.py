#!/usr/bin/env python3
"""Draw icon.svg and AppIcon.icns from the mark and colours in view.blood.

Needs rsvg-convert (brew install librsvg). Each size is drawn on its own pixel
grid, so the mark stays sharp, and small sizes leave out the fine detail.
"""
import pathlib, subprocess, tempfile

HERE = pathlib.Path(__file__).parent
BG, LINE, GREEN, PINK, DOTS = "#07070a", "#3c3c44", "#3ee0a8", "#f08ccc", "#26262f"
MARK = "....#..../....#..#./.#..#..#./.#.##.##./#########/.#.##.##./.#..#..#./....#..#./....#....".split("/")


def draw(size):
    k = size / 1024
    dot = max(1, round(56 * k))
    edge = round(100 * k) if size > 16 else 1
    body = size - 2 * edge
    out = []

    def rect(x, y, w, h, ink):
        out.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" fill="{ink}"/>')

    border = max(1, round(8 * k))
    shape = f'x="{edge}" y="{edge}" width="{body}" height="{body}" rx="{round(185 * k)}"'
    out.append(f'<clipPath id="body"><rect {shape}/></clipPath><rect {shape} fill="{BG}"/>')
    if size >= 128:
        # A dithered floor that thins out as it rises, like the app's stippled fills.
        cell = max(2, round(14 * k))
        out.append('<g clip-path="url(#body)">')
        for r in range(20):
            y = size - edge - (r + 1) * cell
            step = 2 if r < 6 else 4 if r < 13 else 8
            if step > 2 and r % 2: continue
            for c in range(body // cell + 1):
                if (c + (r if step == 2 else r // 2 * (step // 2))) % step == 0:
                    rect(edge + c * cell, y, cell, cell, DOTS)
        out.append("</g>")
    left = (size - 9 * dot) // 2
    if size >= 64:
        # The corner marks of a pad.
        inset, arm, thick = edge + round(118 * k), round(84 * k), max(1, round(16 * k))
        far = size - inset
        for x in (inset, far - arm):
            for y in (inset, far - thick): rect(x, y, arm, thick, PINK)
        for x in (inset, far - thick):
            for y in (inset, far - arm): rect(x, y, thick, arm, PINK)
    for y, row in enumerate(MARK):
        for run in range(9):
            if row[run] == "#" and (run == 0 or row[run - 1] == "."):
                n = len(row[run:].split(".")[0])
                rect(left + run * dot, left + y * dot, n * dot, dot, GREEN)
    half = border / 2
    out.append(f'<rect x="{edge + half}" y="{edge + half}" width="{body - border}" height="{body - border}" rx="{185 * k - half:g}" fill="none" stroke="{LINE}" stroke-width="{border}"/>')
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {size} {size}" width="{size}" height="{size}" shape-rendering="auto">'
            + "\n".join(out) + "</svg>\n")


(HERE / "icon.svg").write_text(draw(1024))
with tempfile.TemporaryDirectory() as tmp:
    folder = pathlib.Path(tmp) / "AppIcon.iconset"
    folder.mkdir()
    for points in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            name = f"icon_{points}x{points}{'@2x' if scale == 2 else ''}.png"
            subprocess.run(["rsvg-convert", "-o", folder / name], input=draw(points * scale).encode(), check=True)
    subprocess.run(["iconutil", "-c", "icns", folder, "-o", HERE / "AppIcon.icns"], check=True)
