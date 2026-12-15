#!/usr/bin/env python3
"""Build the globe's satellite day texture from Apple's own map tiles.

Apple Maps serves satellite imagery from `gspe11-ssl.ls.apple.com/tile` with
`style=7` — 256×256 Web Mercator JPEGs behind the GeoServices Mode A
`accessKey` scheme (AES-256-CBC over the request line, key
SHA-256(secret ‖ nonce)). The scheme, the secret pair, and a live 200
response were verified from the iOS 15.6.1 dissection; see
`docs/weather-auth-path.md` §3.

The script downloads the requested zoom levels, stitches them into one
equirectangular 2:1 map (the shape `EarthMapRenderer` and the globe shader
already expect), paints the polar caps the slippy grid does not cover, and
writes `Sources/MenuCalendar/EarthTextures/EarthSatellite.jpg`.

Zoom levels:
    z=2  → world overview (34.6 m/px at the equator is not needed here)
    z=4  → continents (6.9 m/px near the equator — cities legible)
    z=5  → land detail

Usage:
    python3 tools/satellite/build-earth-satellite.py [--zoom 5] [--jobs 8]

The `v=` tile-set version comes from the dynamic manifest the Maps client
fetches at startup (`gspe35-ssl.ls.apple.com/geo_manifest/dynamic/config`);
the captured value for style=7 in iOS 15.6.1 is 10491.
"""

import argparse
import base64
import hashlib
import math
import os
import random
import shutil
import string
import subprocess
import sys
import tempfile
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor

SECRET = "4cjLaD4jGRwlQ9U" + "72xIzEBe0vHBmf9"
TILE_SET_VERSION = "10491"
HOST = "gspe11-ssl.ls.apple.com"

TILE = 256
MAX_MERC_LAT = math.atan(math.sinh(math.pi))  # ±85.0511287798°


def nonce16():
    return "".join(random.choices(string.ascii_letters + string.digits, k=16))


def pkcs7(b: bytes) -> bytes:
    pad = 16 - (len(b) % 16)
    return b + bytes([pad]) * pad


def access_key(path_and_query: str, ttl: int = 3600) -> str:
    """GeoServices Mode A accessKey: AES-256-CBC(
    SHA-256(secret ‖ nonce), IV=0) over path+query ‖ expiry ‖ nonce."""
    expiry = int(time.time()) + ttl
    nonce = nonce16()
    key = hashlib.sha256((SECRET + nonce).encode()).digest()
    plaintext = pkcs7((path_and_query + str(expiry) + nonce).encode())
    out = subprocess.run(
        ["openssl", "enc", "-aes-256-cbc", "-e", "-nopad",
         "-K", key.hex(), "-iv", "00" * 16],
        input=plaintext, capture_output=True, check=True,
    )
    return f"{expiry}_{nonce}_{base64.b64encode(out.stdout).decode()}"


def fetch_tile(z: int, x: int, y: int, retries: int = 3) -> bytes | None:
    """One 256×256 JPEG, gzip-wrapped like the CDN serves it."""
    pq = (f"/tile?style=7&size=1&scale=2&v={TILE_SET_VERSION}"
          f"&z={z}&x={x}&y={y}&preflight=2")
    url = f"https://{HOST}{pq}&accessKey={urllib.parse.quote(access_key(pq))}"
    for attempt in range(retries):
        out = subprocess.run(
            ["curl", "-sS", "--compressed", "-A", "19G82",
             "--max-time", "30", "-o", "-", url],
            capture_output=True,
        )
        if out.returncode == 0 and out.stdout[:2] == b"\xff\xd8":
            return out.stdout
        if attempt == retries - 1:
            print(f"  z={z} x={x} y={y} failed after {retries} tries", file=sys.stderr)
            return None
        time.sleep(0.5 * (attempt + 1))
    return None


def decode_bmp_top_down(bmp_path: str) -> tuple[bytes, int, int]:
    """Read a 24-bit BMP and return top-down BGR pixels, width, height."""
    with open(bmp_path, "rb") as f:
        data = f.read()
    width = int.from_bytes(data[18:22], "little", signed=True)
    raw_height = int.from_bytes(data[22:26], "little", signed=True)
    height = abs(raw_height)
    bpp = int.from_bytes(data[28:30], "little")
    offset = int.from_bytes(data[10:14], "little")
    assert bpp == 24, f"unexpected BMP bpp={bpp}"
    stride = ((width * 3 + 3) // 4) * 4
    row_bytes = width * 3
    if raw_height < 0 and stride == row_bytes:
        return data[offset:offset + row_bytes * height], width, height
    out = bytearray(row_bytes * height)
    for y in range(height):
        src_y = y if raw_height < 0 else (height - 1 - y)
        src = offset + src_y * stride
        dst = y * row_bytes
        out[dst:dst + row_bytes] = data[src:src + row_bytes]
    return bytes(out), width, height


def decode_tile_strip(out_dir: str, z: int, y: int, side: int, tmp_dir: str) -> bytearray:
    """Decode one full tile row (side tiles wide, 256 px tall) in top-down BGR."""
    width = side * TILE
    strip = bytearray(width * TILE * 3)
    jpg_paths = []
    xs = []
    for x in range(side):
        path = os.path.join(out_dir, f"{z}_{x}_{y}.jpg")
        if os.path.exists(path) and os.path.getsize(path) > 0:
            jpg_paths.append(path)
            xs.append(x)
    if not jpg_paths:
        return strip

    strip_tmp = os.path.join(tmp_dir, f"row_{y}")
    os.makedirs(strip_tmp, exist_ok=True)
    subprocess.run(
        ["sips", "-s", "format", "bmp", *jpg_paths, "--out", strip_tmp],
        capture_output=True, check=True,
    )
    row_bytes = width * 3
    tile_row_bytes = TILE * 3
    for x, jpg_path in zip(xs, jpg_paths):
        base = os.path.splitext(os.path.basename(jpg_path))[0]
        bmp_path = os.path.join(strip_tmp, base + ".bmp")
        pixels, tw, th = decode_bmp_top_down(bmp_path)
        assert tw == th == TILE
        x_off = x * tile_row_bytes
        for ty in range(TILE):
            src = ty * tile_row_bytes
            dst = ty * row_bytes + x_off
            strip[dst:dst + tile_row_bytes] = pixels[src:src + tile_row_bytes]
    shutil.rmtree(strip_tmp, ignore_errors=True)
    return strip


def mean_bgr_row(row: memoryview) -> tuple[int, int, int]:
    """Mean (B, G, R) across a single BGR pixel row."""
    n = len(row) // 3
    if n == 0:
        return (48, 36, 20)
    b = sum(row[0::3]) // n
    g = sum(row[1::3]) // n
    r = sum(row[2::3]) // n
    return (b, g, r)


def blend_row_to_color(edge_row: bytes, color: tuple[int, int, int], t: float) -> bytes:
    """Linearly blend edge_row (t=0) toward a solid BGR color (t=1)."""
    inv = 1.0 - t
    cb, cg, cr = color[0] * t, color[1] * t, color[2] * t
    out = bytearray(len(edge_row))
    for i in range(0, len(edge_row), 3):
        out[i] = int(edge_row[i] * inv + cb + 0.5)
        out[i + 1] = int(edge_row[i + 1] * inv + cg + 0.5)
        out[i + 2] = int(edge_row[i + 2] * inv + cr + 0.5)
    return bytes(out)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zoom", type=int, default=5,
                        help="zoom level to fetch and reproject (2..5; 5 → 8192×4096)")
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument("--output", default=None)
    args = parser.parse_args()

    out_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tiles")
    os.makedirs(out_dir, exist_ok=True)
    output = args.output or os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "..",
        "Sources", "MenuCalendar", "EarthTextures", "EarthSatellite.jpg")

    z = args.zoom
    side = 1 << z
    # Full Web Mercator slippy grid is side × side (both hemispheres: y in 0..side-1).
    want = [(x, y) for y in range(side) for x in range(side)]
    to_fetch = []
    for x, y in want:
        path = os.path.join(out_dir, f"{z}_{x}_{y}.jpg")
        if not (os.path.exists(path) and os.path.getsize(path) > 0):
            to_fetch.append((x, y, path))
    print(f"z={z}: {len(want)} total tiles ({len(want) - len(to_fetch)} cached, {len(to_fetch)} to fetch) …", flush=True)

    missing = 0
    if to_fetch:
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futures = {pool.submit(fetch_tile, z, x, y): path for x, y, path in to_fetch}
            done = 0
            for future, path in futures.items():
                data = future.result()
                done += 1
                if data:
                    with open(path, "wb") as f:
                        f.write(data)
                else:
                    missing += 1
                if done % 100 == 0 or done == len(to_fetch):
                    print(f"  fetched {done}/{len(to_fetch)} (missing={missing})", flush=True)
    if missing:
        print(f"  WARNING: {missing} tiles missing at z={z}", file=sys.stderr)

    # Reproject Web Mercator (merc_size × merc_size) → Equirectangular (width × height).
    # Longitude (x) is identical and linear in both projections; only row y remaps via
    #   y_merc = 0.5 - ln(tan(pi/4 + lat/2)) / (2*pi)
    # Process one tile-row strip at a time so peak memory stays tiny (~6 MiB).
    merc_size = side * TILE
    width = merc_size
    height = merc_size // 2
    row_bytes = width * 3
    canvas = bytearray(row_bytes * height)
    print(f"reprojecting Web Mercator {merc_size}×{merc_size} → Equirectangular {width}×{height} …", flush=True)

    # Map each equirectangular row to its Web Mercator source row (or polar cap).
    row_plan: list[tuple[str, int]] = []
    for r in range(height):
        lat = math.pi * (0.5 - (r + 0.5) / height)
        if lat > MAX_MERC_LAT:
            row_plan.append(("north", r))
        elif lat < -MAX_MERC_LAT:
            row_plan.append(("south", r))
        else:
            y_merc = 0.5 - math.log(math.tan(math.pi / 4.0 + lat / 2.0)) / (2.0 * math.pi)
            sy = min(merc_size - 1, max(0, int(round(y_merc * merc_size - 0.5))))
            row_plan.append(("merc", sy))

    tmp_dir = tempfile.mkdtemp(prefix="earth-sat-")
    try:
        current_tile_y = -1
        current_strip: bytearray | None = None
        north_edge_row: bytes | None = None
        south_edge_row: bytes | None = None

        # Ensure edge strips (y=0 and y=side-1) are captured cleanly for polar blending.
        for r, (kind, val) in enumerate(row_plan):
            if kind != "merc":
                continue
            tile_y = val // TILE
            ty = val % TILE
            if tile_y != current_tile_y:
                current_strip = decode_tile_strip(out_dir, z, tile_y, side, tmp_dir)
                current_tile_y = tile_y
                if tile_y == 0:
                    north_edge_row = bytes(current_strip[0:row_bytes])
                if tile_y == side - 1:
                    south_edge_row = bytes(current_strip[(TILE - 1) * row_bytes:TILE * row_bytes])
            assert current_strip is not None
            src = ty * row_bytes
            dst = r * row_bytes
            canvas[dst:dst + row_bytes] = current_strip[src:src + row_bytes]

        # Fill polar caps past ±85.05° by smoothly blending the actual top/bottom
        # satellite seam rows into their mean color (Arctic ocean / Antarctic ice),
        # eliminating seams and polar pinch artifacts.
        north_rows = [r for r, (kind, _) in enumerate(row_plan) if kind == "north"]
        if north_rows and north_edge_row is not None:
            pole_color = mean_bgr_row(memoryview(north_edge_row))
            n_cap = len(north_rows)
            for idx, r in enumerate(north_rows):
                # r=0 is the pole (t=1), r=n_cap-1 is the 85.05° seam (t≈0)
                t = (n_cap - idx) / float(n_cap + 1)
                canvas[r * row_bytes:(r + 1) * row_bytes] = blend_row_to_color(north_edge_row, pole_color, t)

        south_rows = [r for r, (kind, _) in enumerate(row_plan) if kind == "south"]
        if south_rows and south_edge_row is not None:
            pole_color = mean_bgr_row(memoryview(south_edge_row))
            n_cap = len(south_rows)
            for idx, r in enumerate(south_rows):
                # idx=0 is the -85.05° seam (t≈0), idx=n_cap-1 is the South Pole (t=1)
                t = (idx + 1) / float(n_cap + 1)
                canvas[r * row_bytes:(r + 1) * row_bytes] = blend_row_to_color(south_edge_row, pole_color, t)
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)

    # Write a bottom-up 24-bit BMP, then let sips encode it as JPEG.
    file_size = 54 + row_bytes * height
    header = (b"BM" + file_size.to_bytes(4, "little") + b"\x00" * 4 + (54).to_bytes(4, "little")
              + (40).to_bytes(4, "little") + width.to_bytes(4, "little", signed=True)
              + height.to_bytes(4, "little", signed=True)
              + (1).to_bytes(2, "little") + (24).to_bytes(2, "little") + b"\x00" * 24)
    bmp = os.path.join(out_dir, "earth.bmp")
    with open(bmp, "wb") as f:
        f.write(header)
        for row in range(height - 1, -1, -1):
            f.write(canvas[row * row_bytes:(row + 1) * row_bytes])
    subprocess.run(["sips", "-s", "format", "jpeg", "-s", "formatOptions", "85",
                    bmp, "--out", output], capture_output=True, check=True)
    os.remove(bmp)
    size = os.path.getsize(output)
    print(f"wrote {output} ({size:,} bytes, {width}×{height})")


if __name__ == "__main__":
    main()
