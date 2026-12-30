#!/usr/bin/env python3
"""Generate the 1024x1024 RGB (no alpha) SkyMic app icon using Python stdlib only."""

import math
import pathlib
import struct
import zlib

SIZE = 1024
BG_RGB = (10, 102, 214)       # Solid deep blue background
FG_RGB = (255, 255, 255)      # Pure white microphone glyph


def sd_segment(px: float, py: float, ax: float, ay: float, bx: float, by: float) -> float:
    """Signed distance to line segment AB (unsigned distance; subtract radius for capsule)."""
    pax, pay = px - ax, py - ay
    bax, bay = bx - ax, by - ay
    denom = bax * bax + bay * bay
    t = 0.0 if denom == 0.0 else max(0.0, min(1.0, (pax * bax + pay * bay) / denom))
    dx = pax - bax * t
    dy = pay - bay * t
    return math.hypot(dx, dy)


def sd_lower_semicircle(px: float, py: float, cx: float, cy: float, radius: float) -> float:
    """Distance to the lower semicircular arc centered at (cx, cy) with y >= cy."""
    dx = px - cx
    dy = py - cy
    if dy >= 0.0:
        return abs(math.hypot(dx, dy) - radius)
    # Closest point on lower semicircle when above center is one of the two endpoints (cx ± radius, cy).
    return math.hypot(abs(dx) - radius, dy)


def glyph_sdf(px: float, py: float) -> float:
    """Signed distance to the white microphone glyph (< 0 is inside)."""
    cx = SIZE * 0.5  # 512.0

    # 1. Microphone capsule (vertical rounded pill)
    capsule = sd_segment(px, py, cx, 333.0, cx, 459.0) - 112.0

    # 2. U-shaped cradle around lower capsule
    cradle = sd_lower_semicircle(px, py, cx, 436.0, 186.0) - 28.0

    # 3. Vertical stand stem
    stem = sd_segment(px, py, cx, 622.0, cx, 766.0) - 28.0

    # 4. Horizontal rounded base bar
    base = sd_segment(px, py, cx - 138.0, 766.0, cx + 138.0, 766.0) - 28.0

    return min(capsule, cradle, stem, base)


def png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def render_icon(output_path: pathlib.Path) -> None:
    bg_r, bg_g, bg_b = BG_RGB
    fg_r, fg_g, fg_b = FG_RGB

    raw_rows = bytearray()
    for y in range(SIZE):
        raw_rows.append(0)  # PNG filter type 0 (None)
        py = y + 0.5
        row = bytearray(SIZE * 3)
        for x in range(SIZE):
            px = x + 0.5
            d = glyph_sdf(px, py)
            if d <= -0.75:
                r, g, b = fg_r, fg_g, fg_b
            elif d >= 0.75:
                r, g, b = bg_r, bg_g, bg_b
            else:
                # Smooth 1.5 px anti-aliasing edge (no alpha channel; premixed into RGB).
                t = (0.75 - d) / 1.5
                r = int(round(bg_r + (fg_r - bg_r) * t))
                g = int(round(bg_g + (fg_g - bg_g) * t))
                b = int(round(bg_b + (fg_b - bg_b) * t))
            offset = x * 3
            row[offset] = r
            row[offset + 1] = g
            row[offset + 2] = b
        raw_rows.extend(row)

    # PNG color type 2 = Truecolor RGB (no alpha channel), bit depth 8.
    ihdr = struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), level=9)

    png_bytes = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", idat)
        + png_chunk(b"IEND", b"")
    )

    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_bytes(png_bytes)


def main() -> None:
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    out = repo_root / "Apps/iPad/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
    render_icon(out)
    print(f"Wrote {out} ({out.stat().st_size} bytes, {SIZE}x{SIZE} RGB no alpha)")


if __name__ == "__main__":
    main()
