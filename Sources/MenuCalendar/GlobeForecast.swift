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

    /// Downloads the tiles covering `region` for `layer` the way iOS 15.6.1
    /// Weather.app does: one request per 256×256 slippy cell, `scale=1`,
    /// `colorFormat=agr`, hourly `startTime` for precipitation. Returns nil
    /// when live fetching is off, unsigned requests are rejected, or no cell
    /// came back — the caller then falls through to `WeatherMapCache`.
    private static func liveTile(_ layer: GlobeLayer, region: WeatherRegion,
                                 city: WorldClockLocation) async -> GlobeTileField? {
        guard layer != .daylight else { return nil }
        let country = WeatherMapFetcher.countryCode()
        // Weather snaps startTime to the top of the UTC hour; every request
        // for that hour hits the same CDN object.
        let startTime = Date(timeIntervalSince1970:
            (Date.now.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        let zoom = region.zoom
        let tileCount = 1 << zoom
        // Web Mercator tile rows: y follows asinh(tan φ), not a linear
        // latitude. MKMapPoint already applies that projection, and the
        // capture's London tiles (z7, y 40…45) sit on it; a linear
        // (90 − lat)/180 mapping fetches the wrong cells by tens of rows.
        let tileSize = MKMapRect.world.width / Double(tileCount)
        func tileRow(_ latitude: Double) -> Int {
            let y = MKMapPoint(CLLocationCoordinate2D(latitude: latitude, longitude: 0)).y
            return min(tileCount - 1, max(0, Int(floor(y / tileSize))))
        }
        let west = Int(floor((region.west + 180) / 360 * Double(tileCount)))
        let east = Int(floor((region.west + region.longitudeSpan + 180) / 360 * Double(tileCount)))
        let north = tileRow(min(85.05113, region.north))
        let south = tileRow(max(-85.05113, region.north - region.latitudeSpan))
        var cells = [WeatherTileID]()
        var row = max(0, north)
        while row <= min((1 << zoom) - 1, south) {
            var column = max(0, west)
            while column <= min((1 << zoom) - 1, east) {
                cells.append(WeatherTileID(x: column, y: row, zoom: zoom))
                column += 1
            }
            row += 1
        }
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
                    case .wind, .daylight:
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

        // Sample the downloaded AGR bytes into the globe's geographic texture
        // the same way WeatherMapCache does for cached bodies: grayscale
        // samples encode physical values, so map each byte straight onto the
        // colour-scale position and keep the wind components for the wind
        // layer. Rows arrive north-up like Web Mercator tiles, and each tile
        // owns its own sub-rect of the texture — writing every tile into the
        // same indices would leave whichever tile iterated last, so the
        // heatmap would jump around between fetches.
        let columns = cells.map(\.x).max()! - cells.map(\.x).min()! + 1
        let rows = cells.map(\.y).max()! - cells.map(\.y).min()! + 1
        let left = cells.map(\.x).min()!
        let top = cells.map(\.y).min()!
        var pixels = [SIMD2<UInt16>](repeating: .zero, count: columns * rows * 256)
        var vectors = layer == .wind ? [SIMD2<Float>](repeating: .zero, count: columns * rows * 256) : []
        var count = 0
        var citySample: WeatherMapPatch.Pixel?
        // The city's pixel inside the composite texture, in tile coordinates,
        // so the badge reads the sample under the pin rather than a guess.
        let cityPoint = MKMapPoint(CLLocationCoordinate2D(latitude: city.latitude, longitude: city.longitude))
        let cityPixelX = cityPoint.x / tileSize - Double(left) * 256
        let cityPixelY = cityPoint.y / tileSize - Double(top) * 256
        for (cell, data) in tiles {
            guard cell.zoom == zoom,
                  let image = CGImage(pngDataProviderSource: CGDataProvider(data: data as CFData)!,
                                      decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                  image.width == 256, image.height == 256,
                  image.colorSpace?.model == .monochrome,
                  let raw = image.dataProvider?.data else { continue }
            let bytes = raw as Data
            let stride = image.bytesPerRow
            let littleEndian = image.bitmapInfo.contains(.byteOrder16Little)
            let offsetX = (cell.x - left) * 256
            let offsetY = (cell.y - top) * 256
            for row in 0..<256 {
                for column in 0..<256 {
                    let index = (offsetY + row) * columns * 256 + offsetX + column
                    if index >= pixels.count { continue }
                    if layer == .wind {
                        let i = row * stride + column * 2
                        let hi = bytes[i + (littleEndian ? 1 : 0)], lo = bytes[i + (littleEndian ? 0 : 1)]
                        let factor = 140.0 * 3.6 / 255
                        let east = (127.5 - Double(lo)) * factor, north = (Double(hi) - 127.5) * factor
                        vectors[index] = SIMD2(Float(east), Float(north))
                        pixels[index] = SIMD2(UInt16(min(1, hypot(east, north) / 252) * 65535), 65535)
                        count += 1
                    } else {
                        let byte = bytes[row * stride + column]
                        guard byte != 255 else { continue }
                        pixels[index] = SIMD2(UInt16(Double(byte) / 254 * 65535), 65535)
                        count += 1
                        if abs(Double(row) - cityPixelY) < 0.5, abs(Double(column) - cityPixelX) < 0.5 {
                            citySample = .init(position: Double(byte) / 254)
                        }
                    }
                }
            }
        }
        guard count > 0 else { return nil }
        let reading = citySample.map { sample -> String in
            switch layer {
            case .temperature: return "\(Int(layer.value(at: sample.position).rounded()))°C"
            case .wind: return "\(Int((layer.value(at: sample.position) / 1.609344).rounded())) mph"
            case .precipitation: return sample.position <= 0 ? "No echo" : "\(Int(layer.value(at: sample.position).rounded())) mm/h"
            case .daylight: return ""
            }
        }
        let field = GlobeTileField(source: .live, layer: layer, region: region, date: .now,
                                    width: columns * 256, height: rows * 256,
                                    pixels: pixels, vectors: vectors, reading: reading)
        return field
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
