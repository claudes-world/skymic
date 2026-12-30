#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Generate Driver/SkyMic.icns (original SkyMic audio-device icon) using Python stdlib only."""

import math
import pathlib
import struct
import zlib

# Deep sky-blue rounded-square tile with white microphone glyph (original SkyMic artwork).
BG_TOP = (24, 134, 240)
BG_BOT = (10, 92, 204)
FG_RGB = (255, 255, 255)

# Standard PNG-payload macOS .icns chunk types mapped to square pixel dimensions.
ICNS_TYPES = [
    (b"icp4", 16),    # 16x16
    (b"icp5", 32),    # 32x32
    (b"icp6", 64),    # 64x64
    (b"ic07", 128),   # 128x128
    (b"ic08", 256),   # 256x256
    (b"ic09", 512),   # 512x512
    (b"ic10", 1024),  # 1024x1024 (512@2x)
    (b"ic11", 32),    # 16@2x
    (b"ic12", 64),    # 32@2x
    (b"ic13", 256),   # 128@2x
    (b"ic14", 512),   # 256@2x
]


def sd_rounded_box(px: float, py: float, cx: float, cy: float, half: float, radius: float) -> float:
    qx = abs(px - cx) - (half - radius)
    qy = abs(py - cy) - (half - radius)
    outside = math.hypot(max(qx, 0.0), max(qy, 0.0))
    inside = min(max(qx, qy), 0.0)
    return outside + inside - radius


def sd_segment(px: float, py: float, ax: float, ay: float, bx: float, by: float) -> float:
    pax, pay = px - ax, py - ay
    bax, bay = bx - ax, by - ay
    denom = bax * bax + bay * bay
    t = 0.0 if denom == 0.0 else max(0.0, min(1.0, (pax * bax + pay * bay) / denom))
    return math.hypot(pax - bax * t, pay - bay * t)


def sd_lower_semicircle(px: float, py: float, cx: float, cy: float, radius: float) -> float:
    dx, dy = px - cx, py - cy
    if dy >= 0.0:
        return abs(math.hypot(dx, dy) - radius)
    return math.hypot(abs(dx) - radius, dy)


def glyph_sdf_norm(nx: float, ny: float) -> float:
    """Microphone glyph SDF in normalized [0, 1] coordinates (< 0 inside)."""
    capsule = sd_segment(nx, ny, 0.5, 0.315, 0.5, 0.455) - 0.112
    cradle = sd_lower_semicircle(nx, ny, 0.5, 0.435, 0.186) - 0.030
    stem = sd_segment(nx, ny, 0.5, 0.621, 0.5, 0.758) - 0.030
    base = sd_segment(nx, ny, 0.365, 0.758, 0.635, 0.758) - 0.030
    return min(capsule, cradle, stem, base)


def png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def render_rgba_png(size: int) -> bytes:
    aa = 1.1 / size
    raw_rows = bytearray()
    for y in range(size):
        raw_rows.append(0)  # filter type 0 (None)
        ny = (y + 0.5) / size
        # Vertical sky-blue gradient
        bg_r = BG_TOP[0] + (BG_BOT[0] - BG_TOP[0]) * ny
        bg_g = BG_TOP[1] + (BG_BOT[1] - BG_TOP[1]) * ny
        bg_b = BG_TOP[2] + (BG_BOT[2] - BG_TOP[2]) * ny
        row = bytearray(size * 4)
        for x in range(size):
            nx = (x + 0.5) / size
            tile_d = sd_rounded_box(nx, ny, 0.5, 0.5, 0.455, 0.115)
            if tile_d >= aa:
                continue
            tile_alpha = 1.0 if tile_d <= -aa else (aa - tile_d) / (2.0 * aa)

            gd = glyph_sdf_norm(nx, ny)
            if gd <= -aa:
                r, g, b = FG_RGB
            elif gd >= aa:
                r, g, b = int(round(bg_r)), int(round(bg_g)), int(round(bg_b))
            else:
                t = (aa - gd) / (2.0 * aa)
                r = int(round(bg_r + (FG_RGB[0] - bg_r) * t))
                g = int(round(bg_g + (FG_RGB[1] - bg_g) * t))
                b = int(round(bg_b + (FG_RGB[2] - bg_b) * t))

            a = int(round(tile_alpha * 255.0))
            off = x * 4
            row[off] = r
            row[off + 1] = g
            row[off + 2] = b
            row[off + 3] = a
        raw_rows.extend(row)

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)  # RGBA 8-bit
    idat = zlib.compress(bytes(raw_rows), level=9)
    return (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", idat)
        + png_chunk(b"IEND", b"")
    )


def build_icns(output_path: pathlib.Path) -> None:
    png_cache: dict[int, bytes] = {}
    body = bytearray()
    for chunk_type, size in ICNS_TYPES:
        if size not in png_cache:
            png_cache[size] = render_rgba_png(size)
        payload = png_cache[size]
        body.extend(chunk_type)
        body.extend(struct.pack(">I", 8 + len(payload)))
        body.extend(payload)

    icns_bytes = b"icns" + struct.pack(">I", 8 + len(body)) + bytes(body)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_bytes(icns_bytes)


def main() -> None:
    driver_dir = pathlib.Path(__file__).resolve().parent
    out = driver_dir / "SkyMic.icns"
    build_icns(out)
    print(f"Wrote {out} ({out.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
