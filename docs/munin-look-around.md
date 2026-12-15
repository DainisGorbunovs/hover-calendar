# Apple Maps Look Around ("Munin"): wire format & offline export

How iOS 15.6.1 (`19G82`) Maps.app serves Look Around street-view imagery, what
this repo reproduces, and how `hover-tools munin` exports it for offline use.

Primary sources (all in the GhidraRS project
`/Users/dainis/ghidra/projects/iOS/iOS.grsproj`):

- Notebook `ios-15-6-1-look-around-street-view-architecture` — the full dissection.
- `files/ios-network-maps.har` — capture used for empirical verification
  (entries #882–#926 are `mnn_us` imagery; #885 is a `style=57` metadata tile).
- Implementation: `crates/hover-tools/src/munin.rs` (shares the signing helpers
  with `satellite.rs`).

## 1. Two-stage fetch

### Stage 1 — discovery: `style=57` metadata tiles

```
GET https://gspe76-ssl.ls.apple.com/api/tile
User-Agent:      19G82
Maps-Tile-Style: style=57&size=2&scale=0&v=0&preflight=2
Maps-Tile-X:     <x>
Maps-Tile-Z:     <z>
Maps-Tile-Y:     <y>
Maps-Auth-Token: <token>
```

Tile coordinates travel in **headers**, not the query string — the request URL is
bare `/api/tile`. `style=57` is Apple's internal `MUNIN_METADATA` tile style.

`Maps-Auth-Token` is deterministic (no time component):

```
token = Base64( HMAC-SHA256( SHA-512(SECRET_A ‖ SECRET_B), "0" ) )
```

The device signs the tile version string `v="0"`; this matched all 45 captured
gspe76 requests in the HAR bit-for-bit. (`SECRET_A`/`SECRET_B` live in
`satellite.rs` and are the same pair the satellite-tile path uses.)

The response body is a protobuf `GEOPDGroundMetadataTile`:

| Field | Meaning |
| --- | --- |
| 1 | repeated photo positions (`imdataId`, capture timestamp, tile-relative position) |
| 4 | build tables: 3 = `buildId`, 5 = `minLod`, 9 = `faceCount`, 10 = `maxLod` |
| 5 | camera metadata tables (per face profile): 1 = index, 4 = lens {2 = fov_s, 3 = fov_h, 8 = cy}, 5 = orientation {4 = yaw, 5 = pitch, 6 = roll} |
| 6 | coord |

### Stage 2 — imagery: `mnn_us` HEIC cubemap faces

```
GET https://gspe72-ssl.ls.apple.com/mnn_us/<p0>/<p1>/<p2>/<p3>/<p4>/<buildId:010>/t/<face>/<lod>?accessKey=<key>
GET https://gspe72-ssl.ls.apple.com/mnn_us/<p0>/<p1>/<p2>/<p3>/<p4>/<buildId:010>/m/0?accessKey=<key>   ← MCP4 mesh
```

- `<p0..p4>` — the 20-digit zero-padded `imdataId` sharded into five 4-digit
  path segments (CDN hot-spotting avoidance):
  `10437524704392950832` → `1043/7524/7043/9295/0832`.
- `<face>` — 0…5. The 19G82 rig is an asymmetric six-face layout: front/back
  (123.75° horizontal FOV), sides (67.5°), zenith (60°, square) and an
  oversized nadir face. Observed at LOD 2: faces 0/2 = 2208×1648, faces 1/3 =
  1200×1648, face 4 = 1072×1072, face 5 = 2176×2320.
- `<lod>` — levels of detail; the exporter defaults to the buildTable's
  `minLod` (2 on 19G82), which is full resolution.

The `accessKey` query parameter uses the same AES scheme as the satellite-tile
path (`satellite::access_key`):

```
key       = SHA-256( SECRET_A ‖ SECRET_B ‖ nonce16 )          ← nonce is IN the key
plaintext = path ‖ expiry ‖ nonce16                             (no separators)
cipher    = AES-256-CBC, IV = 0, manual PKCS#7 padding
accessKey = "{expiry}_{nonce16}_{base64(ciphertext)}"
```

`expiry = CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970 + TTL`;
the device used a ~3896 s TTL and the server accepted freshly generated keys.
The plaintext `path` is the bare resource path with **no query string** — unlike
the satellite path, which signs its full `/tile?style=7…` query.

## 2. Decoding `GEOPDOrientedTilePosition`

Each photo position carries a tile-relative sub-tile coordinate quantised to
2¹⁴ units per tile axis:

```
lon = (tileX + x / 2^14) / 2^z * 360 − 180
lat = mercInv( (tileY + 1 − y / 2^14) / 2^z )
```

**The y axis is flipped within the tile** relative to slippy convention — this
was a decompilation misreading corrected against ground truth. Verified
sub-centimetre against the MCP4 mesh `la_data` chapter (ECEF → WGS-84) for
panos in tile 17/65418/43712 (Fetcham, UK):

| imdataId | mesh la_data | tilePosition geocode | Δ |
| --- | --- | --- | --- |
| 10437524704392950832 | 51.288446, −0.323401 | 51.288446, −0.323401 | < 0.01 m |
| 10437524704393129587 | 51.288434, −0.323390 | 51.288434, −0.323390 | < 0.01 m |
| 10437524704392870793 | 51.287902, −0.321363 | 51.287902, −0.321363 | < 0.01 m |

## 3. Usage

A z17 slippy tile is only ~200 × 400 m at UK latitudes, so "everything in
Sutton" usually means one or two tiles — list first, then export what you want.

**List the capture stops** (metadata tile only, nothing downloaded; ranked by
distance from the query point):

```sh
just munin-list 51.360616 -0.190938           # Sutton High Street → tile 17/65466/43670
just munin-list-tile 17/65466/43670           # or list a slippy tile directly
```

Each row shows the rank, `imdataId`, geocoded lat/lon, distance from the query
point and the imagery capture date. Note a street can hold several survey passes
(Sutton's High Street tile mixes 2019-08 and 2026-04 captures) — the dates tell
them apart.

**Export**:

```sh
just munin                                    # default tile: Fetcham, UK (17/65418/43712), 4 stops
just munin 17/65466/43670 8                   # 8 stops nearest the tile centre
just munin-near 51.360616 -0.190938 4 --mesh  # N nearest stops to a coordinate (+ optional --mesh)
just munin-pano 17/65466/43670 13061436854452084163 --mesh  # pin specific id(s) from a --list run
just munin-all 17/65466/43670                 # every stop in a z17 tile (--limit 0)
just munin-mesh tools/look-around             # offline: decode MCP4 Edgebreaker meshes to .obj + RGB .ply
```

Options: `--tile z/x/y` or `--lat/--lon` (+ `--zoom`, default 17) selects the
metadata tile; `--limit N` exports the N nearest capture stops to the query point
(0 = all); `--pano <imdataId>` (repeatable) pins specific ids from a `--list`
run; `--lod` overrides the buildTable minimum; `--mesh` also fetches each pano's
MCP4 3D depth mesh and decodes its 6-face `CHNK` Edgebreaker triangle meshes
into metric ENU `mesh.obj` + RGB-colored `mesh.ply`; `--decode-mesh <path>`
decodes existing `mesh.mcp4` files offline; `--out`, `--ttl`, `--jobs` tune
output/TTL/concurrency.

Output layout: `tools/look-around/<z>_<x>_<y>/` containing

- `tile.json` — every photoPosition in the tile, geocoded, plus the build tables
  and camera calibration profiles (rewritten each run; it is a pure dump of the
  last metadata fetch).
- `exported.json` — one entry per *exported* pano: imdataId, buildId, imagery
  timestamp, geocoded lat/lon, raw tilePosition, LOD, per-face dimensions and
  frustum calibration, mesh byte count. **Merges across runs**, so pinning
  different `--pano` ids in separate invocations accumulates rather than
  clobbers.
- `<imdataId>/face<N>_lod<L>.heic` — the original HEIC cubemap faces, plus
  `.jpg` re-encodes (ImageIO, q 0.92), `mesh.mcp4`, `mesh.obj` (Wavefront ENU
  meters), and `mesh.ply` (RGB vertex-colored 3D triangle mesh) when `--mesh`
  is set.

Face dimensions vary by build table: Fetcham's tile is 2208×1648 side faces at
LOD 2, Sutton's High Street tile is 2208×1872 — read the actual sizes from
`exported.json` / `tile.json` rather than assuming.

## 4. Verification status

- style=57 token: matched all captured gspe76 requests bit-for-bit.
- HEIC face + MCP4 mesh byte sizes match HAR entries exactly (e.g. face 0 LOD 2
  = 292,410 B; mesh = 31,533 B).
- Geocoding verified against mesh `la_data` ground truth (§2 table).
- The exporter re-signs credentials per request, so exports work with fresh
  keys as long as the embedded secrets remain valid for the Maps build.
