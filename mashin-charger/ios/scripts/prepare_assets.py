#!/usr/bin/env python3
"""Syncs ../index.html into Web/index.html and generates opaque PNG AppIcons."""
import json
import math
import os
import shutil
import struct
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
IOS_DIR = os.path.dirname(HERE)
WEB_HTML_SRC = os.path.join(os.path.dirname(IOS_DIR), "index.html")
WEB_HTML_DST = os.path.join(IOS_DIR, "Web", "index.html")
ICONSET_DIR = os.path.join(IOS_DIR, "Assets.xcassets", "AppIcon.appiconset")


def write_png_rgb(path: str, size: int, render_row):
    raw = bytearray()
    for y in range(size):
        raw.append(0)  # filter type 0 (None)
        raw.extend(render_row(y, size))

    def chunk(tag: bytes, data: bytes) -> bytes:
        return (
            struct.pack(">I", len(data))
            + tag
            + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        )

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)  # 8-bit RGB (no alpha)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def make_icon_renderer():
    # Crisp battery + lightning bolt icon on deep blue gradient
    def point_in_Bolt(nx: float, ny: float) -> bool:
        # Lightning bolt polygon inside battery body
        # Upper triangle: (0.54, 0.30) -> (0.40, 0.53) -> (0.51, 0.53)
        # Lower triangle: (0.46, 0.70) -> (0.60, 0.47) -> (0.49, 0.47)
        def sign(p1x, p1y, p2x, p2y, p3x, p3y):
            return (p1x - p3x) * (p2y - p3y) - (p2x - p3x) * (p1y - p3y)

        def in_tri(px, py, ax, ay, bx, by, cx, cy):
            d1 = sign(px, py, ax, ay, bx, by)
            d2 = sign(px, py, bx, by, cx, cy)
            d3 = sign(px, py, cx, cy, ax, ay)
            has_neg = (d1 < 0) or (d2 < 0) or (d3 < 0)
            has_pos = (d1 > 0) or (d2 > 0) or (d3 > 0)
            return not (has_neg and has_pos)

        return in_tri(nx, ny, 0.55, 0.31, 0.39, 0.53, 0.51, 0.53) or in_tri(
            nx, ny, 0.45, 0.69, 0.61, 0.47, 0.49, 0.47
        )

    def in_rounded_rect(nx: float, ny: float, x0: float, y0: float, x1: float, y1: float, r: float) -> bool:
        if nx < x0 or nx > x1 or ny < y0 or ny > y1:
            return False
        cx = min(max(nx, x0 + r), x1 - r)
        cy = min(max(ny, y0 + r), y1 - r)
        return (nx - cx) ** 2 + (ny - cy) ** 2 <= r * r

    def render_row(y: int, size: int) -> bytes:
        ny = (y + 0.5) / size
        bg_r = int(10 + 14 * ny)
        bg_g = int(78 + 42 * (1.0 - ny))
        bg_b = int(165 + 45 * (1.0 - ny))
        row = bytearray(size * 3)
        idx = 0
        for x in range(size):
            nx = (x + 0.5) / size
            # Battery terminal cap
            if in_rounded_rect(nx, ny, 0.40, 0.16, 0.60, 0.23, 0.02):
                r, g, b = 255, 255, 255
            # Battery outer body
            elif in_rounded_rect(nx, ny, 0.27, 0.22, 0.73, 0.82, 0.06):
                # Inner dark-navy cutout
                if in_rounded_rect(nx, ny, 0.32, 0.27, 0.68, 0.77, 0.03):
                    if point_in_Bolt(nx, ny):
                        r, g, b = 255, 214, 51  # Warm gold bolt
                    else:
                        r, g, b = 12, 48, 102
                else:
                    r, g, b = 255, 255, 255
            else:
                r, g, b = bg_r, bg_g, bg_b
            row[idx] = r
            row[idx + 1] = g
            row[idx + 2] = b
            idx += 3
        return bytes(row)

    return render_row


def main():
    os.makedirs(os.path.dirname(WEB_HTML_DST), exist_ok=True)
    shutil.copy2(WEB_HTML_SRC, WEB_HTML_DST)
    print(f"Synced {WEB_HTML_SRC} -> {WEB_HTML_DST}")

    os.makedirs(ICONSET_DIR, exist_ok=True)
    with open(os.path.join(IOS_DIR, "Assets.xcassets", "Contents.json"), "w", encoding="utf-8") as f:
        json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)

    specs = [
        ("iphone", "20x20", "2x", 40),
        ("iphone", "20x20", "3x", 60),
        ("iphone", "29x29", "2x", 58),
        ("iphone", "29x29", "3x", 87),
        ("iphone", "40x40", "2x", 80),
        ("iphone", "40x40", "3x", 120),
        ("iphone", "60x60", "2x", 120),
        ("iphone", "60x60", "3x", 180),
        ("ipad", "20x20", "1x", 20),
        ("ipad", "20x20", "2x", 40),
        ("ipad", "29x29", "1x", 29),
        ("ipad", "29x29", "2x", 58),
        ("ipad", "40x40", "1x", 40),
        ("ipad", "40x40", "2x", 80),
        ("ipad", "76x76", "1x", 76),
        ("ipad", "76x76", "2x", 152),
        ("ipad", "83.5x83.5", "2x", 167),
        ("ios-marketing", "1024x1024", "1x", 1024),
    ]

    renderer = make_icon_renderer()
    generated_px = set()
    images_json = []
    for idiom, pt_size, scale, px in specs:
        filename = f"icon-{px}.png"
        if px not in generated_px:
            write_png_rgb(os.path.join(ICONSET_DIR, filename), px, renderer)
            generated_px.add(px)
        images_json.append({
            "idiom": idiom,
            "size": pt_size,
            "scale": scale,
            "filename": filename,
        })

    with open(os.path.join(ICONSET_DIR, "Contents.json"), "w", encoding="utf-8") as f:
        json.dump({"images": images_json, "info": {"author": "xcode", "version": 1}}, f, indent=2)
    print(f"Generated {len(generated_px)} AppIcon PNG sizes in {ICONSET_DIR}")


if __name__ == "__main__":
    main()
