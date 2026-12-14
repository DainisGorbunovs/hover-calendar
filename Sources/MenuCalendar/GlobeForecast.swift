import Foundation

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

    /// The signer the live tile path uses. Tests and a credentialed build
    /// replace it; the default sends no `Authorization` header, so the
    /// server's 401 degrades the frame back to the on-device cache reader.
    nonisolated(unsafe) static var signer: WeatherMapSigner = UnsignedWeatherMapSigner()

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
        let west = Int(floor((region.west + 180) / 360 * Double(1 << zoom)))
        let east = Int(floor((region.west + region.longitudeSpan + 180) / 360 * Double(1 << zoom)))
        let north = Int(floor((90 - region.north) / 180 * Double(1 << zoom)))
        let south = Int(floor((90 - region.north + region.latitudeSpan) / 180 * Double(1 << zoom)))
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
        var fetched = 0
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
                if let data { tiles[cell] = data; fetched += 1 }
                inFlight -= 1
                pump()
            }
        }
        guard fetched > 0 else { return nil }
        // The bodies are the same AGR PNGs WeatherMapCache.TileImage decodes
        // from the on-device cache; sampling them into the globe's geographic
        // texture goes through that renderer in a follow-up so live and cached
        // frames keep identical semantics. Until then the fetched bytes stay
        // unused and the caller falls back to the cache path.
        _ = tiles
        return nil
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
        } else if WeatherMapFetcher.liveEnabled,
                  let layer = await Self.liveTile(key.layer, region: key.region, city: city) {
            // Same wire format Weather.app sends (see WeatherMapEndpoint and
            // docs/weather-auth-path.md), fetched with an injected signer.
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
