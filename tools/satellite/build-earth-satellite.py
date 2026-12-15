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
import os
import random
import string
import subprocess
import sys
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor

SECRET = "4cjLaD4jGRwlQ9U" + "72xIzEBe0vHBmf9"
TILE_SET_VERSION = "10491"
HOST = "gspe11-ssl.ls.apple.com"

DEFAULT_ZOOMS = [2, 3, 4, 5]
TILE = 256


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


def load_tile_pixels(path: str) -> bytes:
    """Decoded RGB rows (BGR order, like a bottom-up BMP) from a JPEG tile."""
    out = path + ".rgb"
    subprocess.run(["sips", "-s", "format", "bmp", path, "--out", out],
                   capture_output=True, check=True)
    data = open(out, "rb").read()
    os.remove(out)
    width = int.from_bytes(data[18:22], "little", signed=True)
    height = abs(int.from_bytes(data[22:26], "little", signed=True))
    offset = int.from_bytes(data[10:14], "little")
    return data[offset:offset + width * height * 3], width, height


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zoom", type=int, default=5,
                        help="highest zoom to stitch (2..5; higher needs more tiles)")
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument("--output", default=None)
    args = parser.parse_args()

    out_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tiles")
    os.makedirs(out_dir, exist_ok=True)
    output = args.output or os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "..",
        "Sources", "MenuCalendar", "EarthTextures", "EarthSatellite.jpg")

    for z in range(2, args.zoom + 1):
        side = 1 << z
        want = [(x, y) for x in range(side) for y in range(side // 2)]
        print(f"z={z}: {len(want)} tiles …", flush=True)
        missing = 0
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futures = {}
            for x, y in want:
                path = os.path.join(out_dir, f"{z}_{x}_{y}.jpg")
                if os.path.exists(path) and os.path.getsize(path) > 0:
                    continue
                futures[pool.submit(fetch_tile, z, x, y)] = path
            for future, path in futures.items():
                data = future.result()
                if data:
                    with open(path, "wb") as f:
                        f.write(data)
                else:
                    missing += 1
        if missing:
            print(f"  {missing} tiles missing at z={z}", file=sys.stderr)

    # Stitch: every zoom contributes the land it covers. Start from the coarsest
    # layer and paint finer layers on top, so the finest imagery wins where it
    # exists and the world view fills the rest.
    width = TILE * (1 << args.zoom)
    height = (1 << args.zoom) // 2 * TILE
    canvas = bytearray(width * height * 3)
    print(f"canvas {width}×{height}", flush=True)

    for z in range(2, args.zoom + 1):
        side = 1 << z
        cols = side
        rows = side // 2
        # This zoom's tile grid maps onto the canvas with a fixed scale factor.
        scale_x = width // (cols * TILE)
        scale_y = height // (rows * TILE)
        assert scale_x == scale_y == 1 << (args.zoom - z)
        painted = 0
        for y in range(rows):
            for x in range(cols):
                path = os.path.join(out_dir, f"{z}_{x}_{y}.jpg")
                if not os.path.exists(path) or os.path.getsize(path) == 0:
                    continue
                try:
                    pixels, tw, th = load_tile_pixels(path)
                except Exception:
                    continue
                assert tw == th == TILE
                # Canvas is image-space top-down (row 0 = north pole); the BMP
                # writer flips it to bottom-up. Tile row y runs north→south, so
                # paste it straight into canvas rows y*TILE … y*TILE+TILE-1.
                for ty in range(TILE):
                    src = ty * TILE * 3
                    dst = ((y * TILE + ty) * width + x * TILE) * 3
                    canvas[dst:dst + TILE * 3] = pixels[src:src + TILE * 3]
                painted += 1
        print(f"  z={z}: painted {painted} tiles", flush=True)

    # Polar caps: the slippy grid stops at ±85.05°; paint the poles a deep
    # ocean blue that matches the tile imagery at the seam. Image rows run
    # top-down (row 0 = north pole); the grid covers rows
    # [height*(180-2*85.05)/360 … height*(180+2*85.05)/360].
    cap = b"\xe0\x78\x3c" * width  # BGR: bright ice-ish blue
    north_cap = int(height * (90 - 85.05) / 180) + 1
    south_cap = height - int(height * (90 + 85.05) / 180)
    for row in range(north_cap):
        off = row * width * 3
        canvas[off:off + width * 3] = cap
    for row in range(south_cap):
        off = (height - 1 - row) * width * 3
        canvas[off:off + width * 3] = cap

    # Write a bottom-up 24-bit BMP, then let sips encode it as JPEG.
    row_bytes = width * 3
    file_size = 54 + row_bytes * height
    header = (b"BM" + file_size.to_bytes(4, "little") + b"\x00" * 4 + (54).to_bytes(4, "little")
              + (40).to_bytes(4, "little") + width.to_bytes(4, "little", signed=True)
              + height.to_bytes(4, "little", signed=True)
              + (1).to_bytes(2, "little") + (24).to_bytes(2, "little") + b"\x00" * 24)
    bmp = os.path.join(out_dir, "earth.bmp")
    with open(bmp, "wb") as f:
        f.write(header)
        # BMP wants bottom-up rows; the canvas is already top-down in memory.
        for row in range(height - 1, -1, -1):
            f.write(canvas[row * width * 3:(row + 1) * width * 3])
    subprocess.run(["sips", "-s", "format", "jpeg", "-s", "formatOptions", "85",
                    bmp, "--out", output], capture_output=True, check=True)
    size = os.path.getsize(output)
    print(f"wrote {output} ({size:,} bytes, {width}×{height})")


if __name__ == "__main__":
    main()
