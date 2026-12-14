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
