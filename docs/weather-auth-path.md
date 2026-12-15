# Apple Weather map overlay: request format & the HHMAC auth path

How iOS 15.6.1 (`19G82`) Weather.app loads its map overlays, what this repo
reproduces, and what a shipped macOS client needs from the Weather team to
fetch live tiles the same way.

Primary sources (all in the GhidraRS project
`/Users/dainis/ghidra/projects/iOS/iOS.grsproj`):

- Notebook `ios-15-6-1-weather-maps-architecture` — the full dissection
  (open with `grs://open?project=…&notebook=ios-15-6-1-weather-maps-architecture`).
- `files/ios-network-weather2.har` — 799 captured exchanges.
- `files/ios-network-maps.har` — 1,044 captured VMP4 vector-tile exchanges.
- `files/iPhone11,8,iPhone12,1_15.6.1_19G82_Restore.ipsw` — the binaries.
- `files/iPhone12,1_27.2.1_24B156_Restore.ipsw` — iOS 27.2.1 binaries
  (dissected in §2a).

## 1. The wire format (reproduced in code)

`Sources/MenuCalendar/WeatherMapEndpoint.swift` builds the exact requests
Weather sends; `Tests/MenuCalendarTests/WeatherMapEndpointTests.swift` pins
them against the capture.

| Product | Query parameters | Time model |
| --- | --- | --- |
| `/v1/mapOverlay/temperature` | `x, y, z, scale=1, colorFormat=agr` | none — freshness from the HTTP `Date` header |
| `/v1/mapOverlay/precipitationForecast` | `x, y, z, scale=1, startTime=<yyyy-MM-dd'T'HH:mm'Z'>, colorFormat=agr` | `startTime` snapped to the top of the UTC hour; response is gzip → POSIX `ustar` TAR of 16 × 256×256 8-bit PNGs (`frame0…frame15`, `frameInterval = 3600 s`, `startFrameOffset = 4`) |
| `/v1/mapOverlay/airQuality` | `x, y, z, scale=1, country=<ISO-2>, colorFormat=agr` | per-hour; **16-bit** grayscale; `204 No Content` outside the 20 coverage polygons |
| `/v1/mapOverlay/en-US/metadata` | none | GeoJSON coverage regions + per-overlay `baseZoom`, `frameCount`, `frameInterval`, CLUT stops |

Headers on every request (verified against HAR entries #184, #336–#395):

```
User-Agent:      Weather_iOS_Version 15.6.1 (Build 19G82)
GeoCountryCode:  <ISO-2>            ← resolved once from gspe1-ssl.ls.apple.com/pep/gcc
Accept-Encoding: gzip, deflate, br
Authorization:   HHMAC;signature=<base64>;key=apiKey;date=<ISO8601-UTC>
```

Tiles are standard Web Mercator slippy `(z, x, y)` at `scale=1` (256 px).
The `z_vmp4 = z_overlay − 2` rule in the notebook only matters when drawing a
VMP4 vector basemap underneath — the globe path here renders its own Natural
Earth linework, so it is not needed.

The zoom-level table (`maps.zoomLevels` from `PUT weather-edge.apple.com/v1/configs`)
chooses products per zoom; `precipitationSwitchThreshold: 9.0` is where the
hourly forecast product hands over to 10-minute radar. Captured defaults live
in `WeatherMapRemoteConfig`.

### Pixel encodings (`colorFormat=agr`)

- **Temperature** — 8-bit linear over `[−40, 55] °C`: `T = −40 + (p/255)·95`.
- **Precipitation forecast** — 8-bit logarithmic over `[0.01, 205] mm/h`,
  `p = 0` transparent.
- **Air quality** — 16-bit linear between the scale's `minValue`/`maxValue`,
  `u16 = 0` transparent.

`WeatherColorScale.swift` already carries the published stops; the existing
`WeatherMapCache` decoder maps samples the same way for cached bodies.

## 2. The auth path (cracked and shipped)

`Authorization: HHMAC;signature=…;key=apiKey;date=…` is assembled by
`-[WDSSignature header]` (`WDSSignature.header.getter`,
`0x200bbbd00` in `WeatherDaemon.framework`, iOS 15.6.1 arm64e):

- The header is string-concatenated from the literals `"HHMAC;signature="`,
  `";key="`, `";date="` plus three runtime values (notebook cell 21).
- `key=apiKey` is **not** a secret — in the capture it is the literal string
  `apiKey`, a key-slot identifier telling Apple's edge gateway which
  server-side verification key to check `signature=` against.
- `signature=` is `Base64(HMAC-SHA256(key, message))` computed by
  `WDSAuthenticator.createSignature` (`0x200b4ebd0`) over the canonical
  request string `METHOD + host + path [+ "?" + query] + date + "apiKey"`.
  The `?` is included whenever the URL carries one, even with an empty query
  (`URLComponents.query` is nil for both "no ?" and "?", so check
  `url.absoluteString`). The 32-byte HMAC key is the base64 string
  `WeatherDaemon` embeds at `0x200c27a70`
  (`m7K5xE7hT9lf4luzWj6CO9PDWdtkoNQbI3akfwHNu+A=`); decoded, it is the
  signing key. Verified byte-for-byte against all 358 HHMAC-signed
  exchanges in `ios-network-weather2.har`; the signer lives in
  `HHMACWeatherMapSigner` and its tests pin captured signatures.
- The other embedded string, `j9Th5smJpdztHwc+i39zIg`
  (`0x200c26a88`/`0x2094f56d0`), is a 16-byte key that signed **nothing**
  in the capture — not the request-signing key.
- `date=` bounds the replay window; `WeatherCore`'s
  `shouldRetryInvalidAuthorizationErrors: true` retries on 401 after clock
  skew, so a client must re-sign per request rather than reuse headers.

The Maps side is separate: `GeoServices._GEOURLAuthenticationForComponents`
(`0x186ec0a20`) attaches `Maps-Tile-X/Y/Z/Style` + `Maps-Auth-Token` headers
for styles 1 and 20, and a query-string `accessKey`
(`<expiry>_<nonce>_<sig>`) for style 68. Same story — daemon-held material.

## 2a. iOS 27.2.1: same scheme, refactored (verified Dec 2026)

The `iPhone12,1_27.2.1_24B156_Restore.ipsw` was dissected to check whether
the cracked auth survives the 27.x rewrite. It does — **for the map-overlay
(tiles) path the wire format is unchanged**, so `HHMACWeatherMapSigner` in
`WeatherMapEndpoint.swift` needs no variant for iOS 27:

| Piece | 15.6.1 | 27.2.1 |
| --- | --- | --- |
| Signing key | `m7K5xE7hT9lf4luzWj6CO9PDWdtkoNQbI3akfwHNu+A=` @ `0x200c27a70` | same string @ `0x1cbb88ba0` |
| Key-slot literal | `apiKey` | `apiKey` |
| Header assembly | `"HHMAC;signature=" + sig + ";key=" + key + ";date=" + date` (`WDSSignature.header.getter` @ `0x200bbbd00`) | identical three literals, same order (`WDSSignature.header.getter` @ `0x1cba88144`) |
| Context | `WDSAuthenticationContext.init(date:url:httpMethod:apiKey:)` fields at +0x14/+0x18/+0x1c/+0x20 | same four fields, same offsets (`WDSAuthenticationContext.init` @ `0x1cb9aaa18`) |
| Date rounding | `signatureRoundingInterval` (default 60 s buckets), `stringFromDate` | same |
| `j9Th5smJpdztHwc+i39zIg` | 16-byte key, signed nothing in the capture | still present (@ `0x1cbb8890b`), still not the request key |

Structural changes in 27 that do **not** affect the tile path:

- The signer was extracted from `WDSAuthenticator` into a dedicated
  `WDSHMACSigner` class (`WDSHMACSigner.createSignature` @ `0x1cba91580`);
  `WDSAuthenticator.createSignature` (@ `0x1cbaaf138`) is now a thin wrapper.
  Same HMAC-SHA256-over-`method+host+path[+?+query]+date+apiKey` message.
- **New JWT path alongside HHMAC:** `WDSJWTMescalSigner`,
  `WDSJWTAuthenticatorService`, an `X-Apple-ActionSignature` header string,
  and `isJWTEnabled` threaded through
  `makeAuthenticator(for:version:isJWTEnabled:)`. This serves the WDS data
  API (forecast endpoint), not `weather-map.apple.com`; mirroring it would
  mean replicating Apple Media Services / Mescal device signing, which the
  tile path does not use.
- New `baselineStartDate` config string — unrelated to signing.

Consequence: the 401/ACL behaviour on `weather-map.apple.com` is not a
signature-scheme difference — an iOS 27 device presents the same
`HHMAC;signature=…;key=apiKey;date=…` header. The gateway filtering
documented in §2 (tile allow-list, precipitation `startTime` pinning) applies
equally to both OS versions.

Note on locating the 27 binaries: the rootfs DMG (`141-08279-223.dmg.aea`)
is AEA/WKMS-encrypted; the `WeatherDaemon.framework/WeatherDaemon` **dylib**
(the one holding the key) is not in the rootfs — system dylibs live in the
dyld shared cache inside the second DMG
(`141-10128-235.dmg.aea` →
`System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e`). The
extracted cache is browsable via the `aea-mounts/…/*.grsaea` archive paths.

### What the app does today

- **Default:** live fetching with `HHMACWeatherMapSigner` — the signing key
  recovered from `WeatherDaemon` (0x200c27a70) is shipped as the default
  signer, so `GlobeForecasts.load` goes straight to `liveTile` on the
  non-WeatherKit (ad-hoc/SPM) build. `GlobeTileField.source == .live`
  marks these; the reading badge only says "Cached" for
  `WeatherMapCache`-sourced fields.
- **Fallback:** when the edge gateway rejects the tiles (401), the path
  degrades to Apple Weather's on-device caches (`WeatherMapCache`,
  `AppleWeatherStore`) — no network, no credentials.

### Live server behaviour observed (Dec 2026, from a residential IP)

The signature verifies — the edge answers 200 for correctly signed requests —
but responses are filtered beyond signature validation:

- **Tile/window ACL.** For each product only certain `(z, x, y)` cells
  return 200; the allowed set is larger than, and loosely correlated with,
  what the HAR capture requested (e.g. temperature z7 allowed x 61–65,
  y 38–45 while the capture had x 62–65 y 40–45). Uncaptured tiles 401
  consistently. Hypotheses: per-tile ACL seeded by the capture session,
  per-IP edge state, or CDN cache-key gating — unresolved; probing a full
  zoom sweep hit DNS/connection failures partway, consistent with rate
  limiting on sustained requests.
- **Precipitation `startTime`.** Only the captured hour's `startTime`
  returned 200; every other hour 401'd, even with a fresh `date` header.
  The response body is byte-identical to the capture's, so this is gateway
  policy, not content expiry.
- **`airQuality`** 401'd for every tile tried.
- Temperature tiles flapped 200/401 across consecutive requests early on,
  suggesting rate limiting or edge propagation on first hits; they settled
  to stable per-tile behaviour.

Practical consequence: the live path reliably serves the tiles Apple's own
client recently fetched (the gateway recognises them); arbitrary tiles
401. The app treats any non-200 as "no data" and falls back to the cache,
so coverage is partial-by-design until the ACL rule is characterised.

### Open items for the Weather team

1. **Tile ACL.** The edge gateway answers 200 for correctly signed requests
   but only for certain tiles/products per session. Decide whether a
   first-party macOS client can be provisioned with the same per-tile
   allow-list `Weather.app` gets, or whether the gateway will accept a
   Maps-style `Maps-Auth-Token` / access-key flow for
   `weather-map.apple.com`.
2. **Terms review.** These endpoints are not public API; serving our app's
   traffic under `Weather_iOS_Version 15.6.1 (Build 19G82)` from a macOS
   binary should be reviewed before any build leaves the building. The UA and
   header set are easy to change in one place (`WeatherMapFetcher`) once a
   supported client identity exists.
3. **Rate/coverage parity.** Honor the remote-config `maps` block
   (`maxRequestConcurrency: 20`, `implicationTimerMs: 100`, per-layer
   `zoomLevels`) fetched from `weather-edge.apple.com/v1/configs` rather than
   the captured constants in `WeatherMapRemoteConfig`, so server-side changes
   propagate without an app update.
4. **TAR timeline.** The precipitation live path currently fetches single-tile
   bodies; to animate like iOS, unpack the 16-frame `ustar` TAR in memory and
   drive a keyframe clock (`frameInterval`/`startFrameOffset` come from the
   metadata endpoint). The cache path already distinguishes radar from
   forecast; the live path should keep that distinction.

## 3. Where things live

| Concern | File |
| --- | --- |
| URL/query/header construction, signer protocol | `Sources/MenuCalendar/WeatherMapEndpoint.swift` |
| Wire-format tests pinned to the HAR | `Tests/MenuCalendarTests/WeatherMapEndpointTests.swift` |
| Reading Weather's on-device CFURLCache / weatherd stores | `Sources/MenuCalendar/WeatherMapCache.swift`, `AppleWeatherStore.swift` |
| Colour ramps from cached overlay metadata | `Sources/MenuCalendar/WeatherColorScale.swift`, `tools/extract-weather-color-scales.py` |
| Forecast selection (WeatherKit → live tiles → cache) | `Sources/MenuCalendar/GlobeForecast.swift` |

## 4. Satellite imagery (style=7) — cracked and shipped

The globe's day side now shows Apple's own satellite imagery, fetched from
the same Maps CDN Apple Maps uses, rather than the painted `EarthDay`
texture. The pipeline lives in `tools/satellite/build-earth-satellite.py`;
the output is `Sources/MenuCalendar/EarthTextures/EarthSatellite.jpg`
(8192×4096 equirectangular, stitched from z=2…5 style=7 tiles).

### The wire format (GeoServices Mode A)

Satellite tiles come from `gspe11-ssl.ls.apple.com/tile`:

```
/tile?style=7&size=1&scale=2&v=<tileset>&z=&x=&y=&preflight=2&accessKey=<key>
```

- **`style=7`** is the satellite/hybrid raster product; 256×256 baseline
  JPEGs, Web Mercator, `scale=2` = @2x.
- **`v=`** is the tile-set version, served by the dynamic manifest
  (`gspe35-ssl.ls.apple.com/geo_manifest/dynamic/config`); the captured
  value for style=7 in iOS 15.6.1 is `10491`. A wrong `v` returns **410**
  (the server validates it), so it is not optional.
- **`accessKey`** is GeoServices Mode A (the scheme the maps notebook
  documents in cells 6–7): `expiry_nonce16_base64(AES-256-CBC(
  SHA-256(secret ‖ nonce16), IV=0, PKCS7(path+query ‖ expiry ‖ nonce16)))`.
  The secret pair recovered from `GeoServices` is
  `4cjLaD4jGRwlQ9U` + `72xIzEBe0vHBmf9`. Unlike the weather-map edge, this
  gateway **accepted every tile tried** — captured and uncaptured, z=5…15,
  random worldwide — with no rate limiting observed up to 40 concurrent
  requests. (The weather-map 401 ACL does not apply here.)
- No header auth is needed; `User-Agent: 19G82` matches the capture but the
  gateway did not reject other UAs during probing.

### Stitching

`build-earth-satellite.py` downloads each zoom's full 2^z × 2^(z-1) grid
(cached under `tools/satellite/tiles/`), paints the finer zooms over the
coarser ones onto one 2:1 equirectangular canvas (row 0 = north pole),
fills the polar caps beyond ±85.05° (the slippy grid's limit) with a flat
ice blue, and writes the JPEG via `sips`. Re-running is incremental —
existing tiles are kept.

### Wiring into the globe

`DaylightMapView.textures` prefers `EarthSatellite.jpg` for the day side
and falls back to the painted `EarthDay.jpg` when it is missing;
`EarthMapRenderer` (the CPU fallback) and `tools/render-globe.swift` pick
it up the same way. The Metal shader samples it as lit terrain with the
existing irradiance/twilight/cloud-shadow treatment, so night lights and
the cloud shell are unchanged.
