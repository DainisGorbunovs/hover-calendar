import CoreLocation
import ImageIO
import MapKit

struct GlobeForecastKey: Hashable {
    let region: WeatherRegion
    let layer: GlobeLayer
    let city: String
    let latitude: Double
    let longitude: Double
    var precipitationMode: PrecipitationMode = .oneHour
}

enum GlobeForecast: Sendable {
    case live(AppleWeatherField)
    case tiles(GlobeTileField)
    case unavailable

    var field: AppleWeatherField? {
        if case .live(let field) = self { return field }
        return nil
    }
    var tiles: GlobeTileField? {
        if case .tiles(let tiles) = self { return tiles }
        return nil
    }
}

actor GlobeForecasts {
    static let shared = GlobeForecasts()
    private var cache: [GlobeForecastKey: (GlobeForecast, Date)] = [:]

    private enum ProductKey: Hashable {
        case temperature, wind, precipitationRadar, precipitationForecast

        init?(layer: GlobeLayer, mode: PrecipitationMode) {
            switch layer {
            case .daylight: return nil
            case .temperature: self = .temperature
            case .wind: self = .wind
            case .precipitation: self = mode == .oneHour ? .precipitationRadar : .precipitationForecast
            }
        }
    }

    private struct TileCacheKey: Hashable {
        let product: ProductKey
        let cell: WeatherTileID
        let stamp: String?
    }
    private struct BackdropEntry {
        let backdrop: GlobeTileField.Backdrop
        let tiles: [WeatherTileID: Data]
        let stamp: String?
        let fetched: Date
    }
    private static let tileCacheLifetime: TimeInterval = 10 * 60
    private static let tileCacheLimit = 384
    private static let backdropZoom = 1
    private var tileCache: [TileCacheKey: (data: Data, fetched: Date)] = [:]
    private var backdropCache: [ProductKey: BackdropEntry] = [:]

    /// The signer the live tile path uses. `HHMACWeatherMapSigner` reproduces
    /// WeatherDaemon's signing key, so requests carry a valid `Authorization`
    /// header; replace it with another `WeatherMapSigner` for tests or a
    /// differently-provisioned build.
    nonisolated(unsafe) static var signer: WeatherMapSigner = HHMACWeatherMapSigner()

    /// Web Mercator slippy cells covering `region` at `zoom`, wrapping across
    /// the antimeridian so Pacific regions never drop their far edge.
    static func liveTileCells(for region: WeatherRegion, zoom: Int) -> [WeatherTileID] {
        let tileCount = 1 << zoom
        let world = MKMapRect.world.width
        let tileSize = world / Double(tileCount)
        let northLat = min(85.05113, max(-85.05113, region.north))
        let southLat = min(85.05113, max(-85.05113, region.north - region.latitudeSpan))
        let northY = MKMapPoint(CLLocationCoordinate2D(latitude: northLat, longitude: 0)).y
        let southY = MKMapPoint(CLLocationCoordinate2D(latitude: southLat, longitude: 0)).y
        let top = min(tileCount - 1, max(0, Int(floor(northY / tileSize))))
        let bottom = min(tileCount - 1, max(top, Int(floor(southY / tileSize))))

        let minX = (region.west + 180) / 360 * world
        let spanX = region.longitudeSpan / 360 * world
        let start = Int(floor(minX / tileSize))
        let end = Int(ceil((minX + spanX) / tileSize))
        let columns = min(tileCount, max(1, end - start))

        var cells = [WeatherTileID]()
        cells.reserveCapacity((bottom - top + 1) * columns)
        for row in top...bottom {
            for offset in 0..<columns {
                let x = ((start + offset) % tileCount + tileCount) % tileCount
                cells.append(WeatherTileID(x: x, y: row, zoom: zoom))
            }
        }
        return cells
    }

    /// Returns a raw PNG tile directly, or extracts the first non-empty PNG
    /// (`frame0`) from the POSIX `ustar` TAR that `/v1/mapOverlay/precipitationForecast`
    /// returns for its 16-hour timeline.
    static func extractTilePNG(from data: Data) -> Data? {
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if data.starts(with: pngSignature) { return data }

        var offset = 0
        while offset + 512 <= data.count {
            let header = data[offset..<(offset + 512)]
            if header.allSatisfy({ $0 == 0 }) { break }
            let sizeSlice = data[(offset + 124)..<(offset + 136)]
            let sizeText = String(bytes: sizeSlice, encoding: .ascii)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0 ")) ?? ""
            guard let size = Int(sizeText, radix: 8), size >= 0,
                  offset + 512 + size <= data.count else { break }
            if size > 0 {
                let payload = data[(offset + 512)..<(offset + 512 + size)]
                if payload.starts(with: pngSignature) {
                    return Data(payload)
                }
            }
            let padded = ((size + 511) / 512) * 512
            offset += 512 + padded
        }
        return nil
    }

    /// Chooses the sharpest slippy zoom for `region` within a tile budget so
    /// zoomed-in 1h Doppler radar reaches z=6…7 detail while staying fast.
    static func liveTileZoom(for region: WeatherRegion, layer: GlobeLayer, radar: Bool) -> Int {
        if layer == .precipitation, !radar {
            // 12h precipitationForecast responses are 16-frame TARs (~350 KB each).
            return min(6, region.zoom + 1)
        }
        let maxZoom = radar ? 7 : 6
        let budget = radar ? 26 : 16
        var best = 1
        for candidate in 1...maxZoom {
            if liveTileCells(for: region, zoom: candidate).count <= budget {
                best = candidate
            } else {
                break
            }
        }
        return best
    }

    private struct DecodedTile {
        let layer: GlobeLayer
        let radar: Bool
        let width: Int
        let stride: Int
        let bytes: Data
        let littleEndian: Bool

        init?(data: Data, layer: GlobeLayer, radar: Bool = false) {
            guard let png = GlobeForecasts.extractTilePNG(from: data),
                  let provider = CGDataProvider(data: png as CFData),
                  let image = CGImage(pngDataProviderSource: provider, decode: nil,
                                      shouldInterpolate: false, intent: .defaultIntent),
                  [256, 512].contains(image.width), image.width == image.height,
                  image.colorSpace?.model == .monochrome,
                  image.bitsPerPixel == (layer == .wind ? 16 : 8),
                  image.bitsPerComponent == image.bitsPerPixel,
                  let raw = image.dataProvider?.data else { return nil }
            let bytes = raw as Data
            let stride = image.bytesPerRow
            guard bytes.count >= stride * image.width else { return nil }
            self.layer = layer
            self.radar = radar
            self.width = image.width
            self.stride = stride
            self.bytes = bytes
            self.littleEndian = image.bitmapInfo.contains(.byteOrder16Little)
        }

        private func windVector(x: Int, y: Int) -> SIMD2<Double> {
            let i = y * stride + x * 2
            let hi = bytes[i + (littleEndian ? 1 : 0)]
            let lo = bytes[i + (littleEndian ? 0 : 1)]
            let factor = 140.0 * 3.6 / 255
            return SIMD2((127.5 - Double(lo)) * factor, (Double(hi) - 127.5) * factor)
        }

        func sample(_ u: Double, _ v: Double) -> WeatherMapPatch.Pixel? {
            let maxIndex = width - 1
            let fx = min(Double(maxIndex), max(0, u * Double(width) - 0.5))
            let fy = min(Double(maxIndex), max(0, v * Double(width) - 0.5))
            let x0 = Int(floor(fx)), y0 = Int(floor(fy))
            let x1 = min(maxIndex, x0 + 1), y1 = min(maxIndex, y0 + 1)
            let tx = fx - Double(x0), ty = fy - Double(y0)

            if layer == .wind {
                let top = windVector(x: x0, y: y0) * (1 - tx) + windVector(x: x1, y: y0) * tx
                let bottom = windVector(x: x0, y: y1) * (1 - tx) + windVector(x: x1, y: y1) * tx
                let vec = top * (1 - ty) + bottom * ty
                return .init(position: min(1, hypot(vec.x, vec.y) / 252),
                             wind: SIMD2(Float(vec.x), Float(vec.y)))
            }

            let nx = min(maxIndex, max(0, Int(floor(u * Double(width)))))
            let ny = min(maxIndex, max(0, Int(floor(v * Double(width)))))
            guard bytes[ny * stride + nx] != 255 else { return nil }

            let corners: [(Int, Int, Double)] = [
                (x0, y0, (1 - tx) * (1 - ty)),
                (x1, y0, tx * (1 - ty)),
                (x0, y1, (1 - tx) * ty),
                (x1, y1, tx * ty)
            ]
            var weighted = 0.0
            var totalWeight = 0.0
            for (x, y, w) in corners where w > 0 {
                let byte = bytes[y * stride + x]
                guard byte != 255 else { continue }
                let value: Double
                if layer == .precipitation, !radar {
                    // Apple's 12h precipitationForecast AGR bytes encode mm/h
                    // logarithmically across [0.01, 205] with 0 = dry.
                    value = byte == 0 ? 0.0 : 0.01 * pow(205.0 / 0.01, Double(byte) / 254.0)
                } else {
                    // Temperature (-40…55 °C) and 1h Doppler radar (5…55 dBZ)
                    // both store linear 0…254 samples with 255 = missing.
                    value = Double(byte) / 254.0
                }
                weighted += value * w
                totalWeight += w
            }
            guard totalWeight > 0 else { return nil }
            let average = weighted / totalWeight
            let position = (layer == .precipitation && !radar)
                ? GlobeLayer.precipitation.encode(average)
                : average
            return .init(position: position)
        }
    }

    /// Resamples downloaded Web Mercator tiles into the globe's equirectangular
    /// geographic texture (`region.north`…`south`, `region.west`…`east`) so the
    /// Metal shader projects readings onto the exact coastlines, and reads the
    /// pin's physical value directly from the Mercator tile.
    ///
    /// When `backdropTiles` (at `backdropZoom`) are supplied, out-of-viewport
    /// city pins (and uncovered non-radar pixels) fall back to the coarse
    /// global tiles rather than leaving holes or dropping the city's reading.
    static func assembleLiveField(layer: GlobeLayer, region: WeatherRegion,
                                  city: WorldClockLocation, zoom: Int,
                                  tiles: [WeatherTileID: Data],
                                  radar: Bool = false,
                                  backdropTiles: [WeatherTileID: Data]? = nil,
                                  backdropZoom: Int = 1,
                                  backdrop: GlobeTileField.Backdrop? = nil,
                                  date: Date = .now) -> GlobeTileField? {
        guard layer != .daylight else { return nil }
        func decodeMap(_ raw: [WeatherTileID: Data], expectedZoom: Int) -> [WeatherTileID: DecodedTile] {
            var map = [WeatherTileID: DecodedTile]()
            map.reserveCapacity(raw.count)
            for (cell, data) in raw where cell.zoom == expectedZoom {
                if let image = DecodedTile(data: data, layer: layer, radar: radar) {
                    map[cell] = image
                }
            }
            return map
        }
        let decoded = decodeMap(tiles, expectedZoom: zoom)
        let fallbackDecoded = backdropTiles.map { decodeMap($0, expectedZoom: backdropZoom) } ?? [:]
        guard !decoded.isEmpty || !fallbackDecoded.isEmpty || (radar && backdrop != nil) else { return nil }

        let world = MKMapRect.world.width
        let tileSize = world / Double(1 << zoom)
        let fallbackTileSize = world / Double(1 << backdropZoom)
        let minX = (region.west + 180) / 360 * world
        let spanX = region.longitudeSpan / 360 * world
        let maxSampleX = region.longitudeSpan < 360 ? minX + spanX - 1e-6 : minX + spanX

        func sampleTile(_ map: [WeatherTileID: DecodedTile], tileZoom: Int, size: Double,
                        at point: MKMapPoint) -> WeatherMapPatch.Pixel? {
            let cell = WeatherTileID(at: point, zoom: tileZoom)
            guard let image = map[cell] else { return nil }
            let u = point.x / size - floor(point.x / size)
            let v = min(1, max(0, point.y / size - Double(cell.y)))
            return image.sample(u, v)
        }

        func sample(at point: MKMapPoint, allowBackdrop: Bool) -> WeatherMapPatch.Pixel? {
            if let primary = sampleTile(decoded, tileZoom: zoom, size: tileSize, at: point) {
                return primary
            }
            if allowBackdrop, !fallbackDecoded.isEmpty {
                return sampleTile(fallbackDecoded, tileZoom: backdropZoom, size: fallbackTileSize, at: point)
            }
            return nil
        }

        // Use a finer output grid when zoomed in so z=5…7 Doppler radar cells
        // stay crisp on a 2x Retina globe.
        let highRes = region.latitudeSpan <= 46 && (radar || zoom >= 4)
        let height = highRes ? 512 : 256
        let maxWidth = highRes ? 1024 : 512
        let width = min(maxWidth, max(height, Int((Double(height) * region.longitudeSpan / max(region.latitudeSpan, 1)).rounded())))
        var pixels = [SIMD2<UInt16>](repeating: .zero, count: width * height)
        var vectors = layer == .wind ? [SIMD2<Float>](repeating: .zero, count: width * height) : []
        var count = 0

        // For 1h radar, HTTP 204 marks regions genuinely outside radar coverage,
        // so keep those cells uncovered when zoomed in instead of masking them
        // with a coarse z=1 tile.
        let allowGridBackdrop = !radar
        for row in 0..<height {
            guard !Task.isCancelled else { return nil }
            let lat = region.north - Double(row) / Double(height - 1) * region.latitudeSpan
            let sampleLat = min(85.05113, max(-85.05113, lat))
            let y = MKMapPoint(CLLocationCoordinate2D(latitude: sampleLat, longitude: 0)).y
            for column in 0..<width {
                let rawX = minX + Double(column) / Double(width - 1) * spanX
                let x = column == width - 1 ? min(rawX, maxSampleX) : rawX
                guard let pixel = sample(at: MKMapPoint(x: x, y: y), allowBackdrop: allowGridBackdrop) else { continue }
                let index = row * width + column
                pixels[index] = SIMD2(UInt16((min(1, max(0, pixel.position)) * 65535).rounded()), 65535)
                if !vectors.isEmpty { vectors[index] = pixel.wind }
                count += 1
            }
        }
        guard count > 0 || (radar && backdrop != nil) else { return nil }

        let cityPoint = MKMapPoint(CLLocationCoordinate2D(latitude: city.latitude, longitude: city.longitude))
        let citySample = sample(at: cityPoint, allowBackdrop: true)
        let reading = citySample.map { sample -> String in
            switch layer {
            case .temperature:
                let current = "\(Int(layer.value(at: sample.position).rounded()))°C"
                // Apple's city marker pairs the current temperature with the
                // day's high–low; match it when the store holds today's hours.
                if let range = AppleWeatherStore.dailyRange(nearLatitude: city.latitude,
                                                            longitude: city.longitude),
                   range.high > range.low {
                    return "\(current) · \(Int(range.low.rounded()))–\(Int(range.high.rounded()))°"
                }
                return current
            case .wind:
                return "\(Int((layer.value(at: sample.position) / 1.609344).rounded())) mph"
            case .precipitation:
                if radar {
                    return sample.position <= 0 ? "No echo" : "\(Int((5 + 50 * sample.position).rounded())) dBZ"
                }
                let rate = layer.value(at: sample.position)
                return "\(rate.formatted(.number.precision(.fractionLength(1)))) mm/h"
            case .daylight:
                return ""
            }
        }
        return GlobeTileField(source: .live, layer: layer, region: region, date: date,
                              width: width, height: height,
                              pixels: pixels, vectors: vectors, reading: reading,
                              radar: radar, backdrop: backdrop)
    }

    static func assembleGlobalBackdrop(layer: GlobeLayer, radar: Bool = false, zoom: Int = 1,
                                       tiles: [WeatherTileID: Data]) -> GlobeTileField.Backdrop? {
        let placeholder = WorldClockLocation(name: "", timeZone: .gmt, flag: "", latitude: 0, longitude: 0)
        guard let field = assembleLiveField(layer: layer, region: .global, city: placeholder,
                                            zoom: zoom, tiles: tiles, radar: radar) else { return nil }
        return GlobeTileField.Backdrop(identity: UUID(), width: field.width, height: field.height,
                                       pixels: field.pixels)
    }

    private func fetchTiles(_ cells: [WeatherTileID], product: ProductKey,
                            time: Date, stamp: String?,
                            country: String) async -> [WeatherTileID: Data] {
        let now = Date.now
        tileCache = tileCache.filter { now.timeIntervalSince($0.value.fetched) < Self.tileCacheLifetime }

        var result = [WeatherTileID: Data]()
        var missing = [WeatherTileID]()
        var seen = Set<WeatherTileID>()
        for cell in cells where seen.insert(cell).inserted {
            let key = TileCacheKey(product: product, cell: cell, stamp: stamp)
            if let hit = tileCache[key] {
                result[cell] = hit.data
            } else {
                missing.append(cell)
            }
        }

        if !missing.isEmpty {
            let concurrency = WeatherMapRemoteConfig.maxRequestConcurrency
            let activeSigner = Self.signer
            var downloaded = [WeatherTileID: Data]()
            await withTaskGroup(of: (WeatherTileID, Data?).self) { group in
                var next = missing.startIndex
                var inFlight = 0
                func pump() {
                    while next < missing.count, inFlight < concurrency {
                        let cell = missing[next]; next += 1
                        let endpoint: WeatherMapEndpoint
                        switch product {
                        case .temperature:
                            endpoint = .temperature(x: cell.x, y: cell.y, zoom: cell.zoom)
                        case .precipitationForecast:
                            endpoint = .precipitationForecast(x: cell.x, y: cell.y, zoom: cell.zoom,
                                                               startTime: time)
                        case .precipitationRadar:
                            endpoint = .precipitationRadar(x: cell.x, y: cell.y, zoom: cell.zoom,
                                                           frameTime: time)
                        case .wind:
                            endpoint = .wind(x: cell.x, y: cell.y, zoom: cell.zoom)
                        }
                        guard let request = WeatherMapFetcher.request(for: endpoint, signer: activeSigner,
                                                                      countryCode: country) else { continue }
                        inFlight += 1
                        group.addTask { (cell, try? await WeatherMapFetcher.fetch(request)) }
                    }
                }
                pump()
                for await (cell, data) in group {
                    if let data { downloaded[cell] = data }
                    inFlight -= 1
                    pump()
                }
            }
            let fetchedAt = Date.now
            for (cell, data) in downloaded {
                result[cell] = data
                let key = TileCacheKey(product: product, cell: cell, stamp: stamp)
                tileCache[key] = (data, fetchedAt)
            }
            if tileCache.count > Self.tileCacheLimit {
                let overflow = tileCache.count - Self.tileCacheLimit
                for oldKey in tileCache.sorted(by: { $0.value.fetched < $1.value.fetched }).prefix(overflow).map(\.key) {
                    tileCache.removeValue(forKey: oldKey)
                }
            }
        }
        return result
    }

    /// Downloads the tiles covering `region` for `layer` (and `mode` for
    /// precipitation: 1h high-res Doppler radar via `precipitationRadarMap`,
    /// or 12h global model forecast via `precipitationForecast`). Keeps a
    /// cached global `z = 1` backdrop per product so rapid panning outside the
    /// zoomed footprint renders live weather immediately.
    private func liveTile(_ layer: GlobeLayer, mode: PrecipitationMode,
                          region: WeatherRegion, city: WorldClockLocation) async -> GlobeTileField? {
        guard let product = ProductKey(layer: layer, mode: mode) else { return nil }
        let radar = product == .precipitationRadar
        let country = WeatherMapFetcher.countryCode()
        let now = Date.now
        let time: Date
        let stamp: String?
        switch product {
        case .precipitationRadar:
            time = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 600).rounded(.down) * 600)
            stamp = WeatherMapEndpoint.tenMinute(time)
        case .precipitationForecast:
            time = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
            stamp = WeatherMapEndpoint.hour(time)
        case .temperature, .wind:
            time = now
            stamp = nil
        }

        let zoom = Self.liveTileZoom(for: region, layer: layer, radar: radar)
        let cells = Self.liveTileCells(for: region, zoom: zoom)
        guard !cells.isEmpty else { return nil }

        var backdropEntry = backdropCache[product].flatMap { entry -> BackdropEntry? in
            guard now.timeIntervalSince(entry.fetched) < Self.tileCacheLifetime,
                  entry.stamp == stamp else { return nil }
            return entry
        }
        let globalCells = backdropEntry == nil ? Self.liveTileCells(for: .global, zoom: Self.backdropZoom) : []
        let allFetched = await fetchTiles(cells + globalCells, product: product,
                                          time: time, stamp: stamp, country: country)

        if backdropEntry == nil {
            let z1Tiles = Dictionary(uniqueKeysWithValues: globalCells.compactMap { cell in
                allFetched[cell].map { (cell, $0) }
            })
            if let backdrop = Self.assembleGlobalBackdrop(layer: layer, radar: radar,
                                                          zoom: Self.backdropZoom, tiles: z1Tiles) {
                let entry = BackdropEntry(backdrop: backdrop, tiles: z1Tiles, stamp: stamp, fetched: .now)
                backdropCache[product] = entry
                backdropEntry = entry
            }
        }

        let regionTiles = Dictionary(uniqueKeysWithValues: cells.compactMap { cell in
            allFetched[cell].map { (cell, $0) }
        })
        guard !regionTiles.isEmpty || backdropEntry != nil else { return nil }
        return Self.assembleLiveField(
            layer: layer, region: region, city: city, zoom: zoom,
            tiles: regionTiles,
            radar: radar,
            backdropTiles: backdropEntry?.tiles,
            backdropZoom: Self.backdropZoom,
            backdrop: backdropEntry?.backdrop
        )
    }

    func cached(_ key: GlobeForecastKey) -> GlobeForecast? {
        guard let entry = cache[key], Date.now.timeIntervalSince(entry.1) < 60 else { return nil }
        return entry.0
    }

    func load(_ key: GlobeForecastKey, city: WorldClockLocation) async throws -> GlobeForecast {
        if let ready = cached(key) { return ready }
        let result: GlobeForecast
        if AppleWeatherService.entitled {
            // This request is for the viewport coordinates. It works with
            // Weather closed and has no dependency on the user's saved places.
            result = .live(try await AppleWeatherService.shared.field(for: key.region))
        } else if let layer = await liveTile(key.layer, mode: key.precipitationMode,
                                             region: key.region, city: city) {
            // Same wire format Weather.app sends (see WeatherMapEndpoint and
            // docs/weather-auth-path.md), fetched with the HHMAC signer.
            result = .tiles(layer)
        } else {
            // Offline preview for a development build without a WeatherKit profile.
            let work = Task.detached(priority: .utility) {
                WeatherMapCache.globe(layer: key.layer, city: city, region: key.region, at: .now)
            }
            let native = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            try Task.checkCancellation()
            result = native.map(GlobeForecast.tiles) ?? .unavailable
        }
        cache = cache.filter { Date.now.timeIntervalSince($0.value.1) < 60 }
        if cache.count >= 12, let oldest = cache.min(by: { $0.value.1 < $1.value.1 })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[key] = (result, .now)
        return result
    }
}
