import CoreLocation
import ImageIO
import MapKit

struct GlobeForecastKey: Hashable {
    let region: WeatherRegion
    let layer: GlobeLayer
    let city: String
    let latitude: Double
    let longitude: Double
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

    private struct DecodedTile {
        let layer: GlobeLayer
        let width: Int
        let stride: Int
        let bytes: Data
        let littleEndian: Bool

        init?(data: Data, layer: GlobeLayer) {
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
                if layer == .precipitation {
                    // Apple's precipitationForecast AGR bytes encode mm/h
                    // logarithmically across [0.01, 205] with 0 = dry.
                    value = byte == 0 ? 0.0 : 0.01 * pow(205.0 / 0.01, Double(byte) / 254.0)
                } else {
                    value = Double(byte) / 254.0
                }
                weighted += value * w
                totalWeight += w
            }
            guard totalWeight > 0 else { return nil }
            let average = weighted / totalWeight
            let position = layer == .precipitation ? GlobeLayer.precipitation.encode(average) : average
            return .init(position: position)
        }
    }

    /// Resamples downloaded Web Mercator tiles into the globe's equirectangular
    /// geographic texture (`region.north`…`south`, `region.west`…`east`) so the
    /// Metal shader projects temperatures and wind onto the exact coastlines,
    /// and reads the pin's physical value directly from the Mercator tile.
    static func assembleLiveField(layer: GlobeLayer, region: WeatherRegion,
                                  city: WorldClockLocation, zoom: Int,
                                  tiles: [WeatherTileID: Data],
                                  date: Date = .now) -> GlobeTileField? {
        guard layer != .daylight else { return nil }
        var decoded = [WeatherTileID: DecodedTile]()
        decoded.reserveCapacity(tiles.count)
        for (cell, data) in tiles where cell.zoom == zoom {
            if let image = DecodedTile(data: data, layer: layer) {
                decoded[cell] = image
            }
        }
        guard !decoded.isEmpty else { return nil }

        let tileCount = 1 << zoom
        let world = MKMapRect.world.width
        let tileSize = world / Double(tileCount)
        let minX = (region.west + 180) / 360 * world
        let spanX = region.longitudeSpan / 360 * world
        let maxSampleX = region.longitudeSpan < 360 ? minX + spanX - 1e-6 : minX + spanX

        func sample(at point: MKMapPoint) -> WeatherMapPatch.Pixel? {
            let cell = WeatherTileID(at: point, zoom: zoom)
            guard let image = decoded[cell] else { return nil }
            let u = point.x / tileSize - floor(point.x / tileSize)
            let v = min(1, max(0, point.y / tileSize - Double(cell.y)))
            return image.sample(u, v)
        }

        let height = 256
        let width = min(512, max(256, Int((Double(height) * region.longitudeSpan / max(region.latitudeSpan, 1)).rounded())))
        var pixels = [SIMD2<UInt16>](repeating: .zero, count: width * height)
        var vectors = layer == .wind ? [SIMD2<Float>](repeating: .zero, count: width * height) : []
        var count = 0

        for row in 0..<height {
            guard !Task.isCancelled else { return nil }
            let lat = region.north - Double(row) / Double(height - 1) * region.latitudeSpan
            // Web Mercator stops at ±85.05113°; extend the edge sample across the
            // small polar cap when that edge tile is present so the pole doesn't
            // show an artificial dark hole on the globe.
            let sampleLat = min(85.05113, max(-85.05113, lat))
            let y = MKMapPoint(CLLocationCoordinate2D(latitude: sampleLat, longitude: 0)).y
            for column in 0..<width {
                let rawX = minX + Double(column) / Double(width - 1) * spanX
                let x = column == width - 1 ? min(rawX, maxSampleX) : rawX
                guard let pixel = sample(at: MKMapPoint(x: x, y: y)) else { continue }
                let index = row * width + column
                pixels[index] = SIMD2(UInt16((min(1, max(0, pixel.position)) * 65535).rounded()), 65535)
                if !vectors.isEmpty { vectors[index] = pixel.wind }
                count += 1
            }
        }
        guard count > 0 else { return nil }

        let cityPoint = MKMapPoint(CLLocationCoordinate2D(latitude: city.latitude, longitude: city.longitude))
        let citySample = sample(at: cityPoint)
        let reading = citySample.map { sample -> String in
            switch layer {
            case .temperature:
                return "\(Int(layer.value(at: sample.position).rounded()))°C"
            case .wind:
                return "\(Int((layer.value(at: sample.position) / 1.609344).rounded())) mph"
            case .precipitation:
                let rate = layer.value(at: sample.position)
                return "\(rate.formatted(.number.precision(.fractionLength(1)))) mm/h"
            case .daylight:
                return ""
            }
        }
        return GlobeTileField(source: .live, layer: layer, region: region, date: date,
                              width: width, height: height,
                              pixels: pixels, vectors: vectors, reading: reading)
    }

    /// Downloads the tiles covering `region` for `layer` the way iOS 15.6.1
    /// Weather.app does: one request per 256×256 slippy cell, `scale=1`,
    /// `colorFormat=agr`, hourly `startTime` for precipitation. Returns nil
    /// when requests are rejected or no cell came back — the caller then falls
    /// through to `WeatherMapCache`.
    private static func liveTile(_ layer: GlobeLayer, region: WeatherRegion,
                                 city: WorldClockLocation) async -> GlobeTileField? {
        guard layer != .daylight else { return nil }
        let country = WeatherMapFetcher.countryCode()
        // Weather snaps startTime to the top of the UTC hour; every request
        // for that hour hits the same CDN object.
        let startTime = Date(timeIntervalSince1970:
            (Date.now.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        // One level finer than the coarse footprint zoom keeps overview and
        // mid-zoom globes crisp while requesting at most ~9 tiles, capped at
        // Apple's published baseZoom (6).
        let zoom = min(6, region.zoom + 1)
        let cells = liveTileCells(for: region, zoom: zoom)
        guard !cells.isEmpty else { return nil }

        // Bounded like the remote config's maxRequestConcurrency.
        let concurrency = WeatherMapRemoteConfig.maxRequestConcurrency
        var tiles = [WeatherTileID: Data]()
        await withTaskGroup(of: (WeatherTileID, Data?).self) { group in
            var next = cells.startIndex
            var inFlight = 0
            func pump() {
                while next < cells.count, inFlight < concurrency {
                    let cell = cells[next]; next += 1
                    let endpoint: WeatherMapEndpoint
                    switch layer {
                    case .temperature:
                        endpoint = .temperature(x: cell.x, y: cell.y, zoom: cell.zoom)
                    case .precipitation:
                        endpoint = .precipitationForecast(x: cell.x, y: cell.y, zoom: cell.zoom,
                                                           startTime: startTime)
                    case .wind:
                        endpoint = .wind(x: cell.x, y: cell.y, zoom: cell.zoom)
                    case .daylight:
                        continue
                    }
                    guard let request = WeatherMapFetcher.request(for: endpoint, signer: signer,
                                                                  countryCode: country) else { continue }
                    inFlight += 1
                    group.addTask { (cell, try? await WeatherMapFetcher.fetch(request)) }
                }
            }
            pump()
            for await (cell, data) in group {
                if let data { tiles[cell] = data }
                inFlight -= 1
                pump()
            }
        }
        guard !tiles.isEmpty else { return nil }
        return assembleLiveField(layer: layer, region: region, city: city, zoom: zoom, tiles: tiles)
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
        } else if let layer = await Self.liveTile(key.layer, region: key.region, city: city) {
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
