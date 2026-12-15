import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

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
    private let rustClient: FfiLiveWeatherClient? = try? FfiLiveWeatherClient()

    nonisolated(unsafe) static var signer: WeatherMapSigner = HHMACWeatherMapSigner()

    static func liveTileCells(for region: WeatherRegion, zoom: Int) -> [WeatherTileID] {
        weatherLiveTileCells(region: region.ffi, zoom: Int32(zoom)).map {
            WeatherTileID(x: Int($0.x), y: Int($0.y), zoom: Int($0.zoom))
        }
    }

    static func extractTilePNG(from data: Data) -> Data? {
        weatherExtractTilePng(data: data)
    }

    static func liveTileZoom(for region: WeatherRegion, layer: GlobeLayer, radar: Bool) -> Int {
        Int(weatherLiveTileZoom(region: region.ffi, layer: layer.ffi, radar: radar))
    }

    private static func decodeRG16(_ bytes: Data) -> [SIMD2<UInt16>] {
        let count = bytes.count / 4
        var out = [SIMD2<UInt16>](repeating: .zero, count: count)
        guard count > 0 else { return out }
        bytes.withUnsafeBytes { raw in
            out.withUnsafeMutableBytes { dst in
                dst.copyBytes(from: raw.prefix(count * 4))
            }
        }
        return out
    }

    private static func encodeRG16(_ pixels: [SIMD2<UInt16>]) -> Data {
        pixels.withUnsafeBytes { Data($0) }
    }

    private static func decodeVectors(_ bytes: Data) -> [SIMD2<Float>] {
        let count = bytes.count / 8
        var out = [SIMD2<Float>](repeating: .zero, count: count)
        guard count > 0 else { return out }
        bytes.withUnsafeBytes { raw in
            out.withUnsafeMutableBytes { dst in
                dst.copyBytes(from: raw.prefix(count * 8))
            }
        }
        return out
    }

    private static func convertField(_ ffi: FfiAssembledTileField, source: GlobeTileField.Source) -> GlobeTileField {
        let layer: GlobeLayer = switch ffi.layer {
        case .daylight: .daylight
        case .temperature: .temperature
        case .precipitation: .precipitation
        case .wind: .wind
        }
        let backdrop = ffi.backdrop.map { b in
            GlobeTileField.Backdrop(
                identity: UUID(uuidString: b.identity) ?? UUID(),
                width: Int(b.width),
                height: Int(b.height),
                pixels: decodeRG16(b.pixelsRg16Bytes)
            )
        }
        return GlobeTileField(
            source: source,
            layer: layer,
            region: WeatherRegion(ffi: ffi.region),
            date: Date(timeIntervalSince1970: ffi.dateUnix),
            width: Int(ffi.width),
            height: Int(ffi.height),
            pixels: decodeRG16(ffi.pixelsRg16Bytes),
            vectors: decodeVectors(ffi.windVectorsXyBytes),
            reading: ffi.reading,
            radar: ffi.radar,
            backdrop: backdrop
        )
    }

    static func assembleLiveField(layer: GlobeLayer, region: WeatherRegion,
                                  city: WorldClockLocation, zoom: Int,
                                  tiles: [WeatherTileID: Data],
                                  radar: Bool = false,
                                  backdropTiles: [WeatherTileID: Data]? = nil,
                                  backdropZoom: Int = 1,
                                  backdrop: GlobeTileField.Backdrop? = nil,
                                  date: Date = .now) -> GlobeTileField? {
        guard layer != .daylight else { return nil }
        let ffiTiles = tiles.map { cell, data in
            FfiTileDataEntry(
                cell: FfiWeatherTileId(x: Int32(cell.x), y: Int32(cell.y), zoom: Int32(cell.zoom)),
                data: data
            )
        }
        let ffiBackdropTiles = backdropTiles?.map { cell, data in
            FfiTileDataEntry(
                cell: FfiWeatherTileId(x: Int32(cell.x), y: Int32(cell.y), zoom: Int32(cell.zoom)),
                data: data
            )
        }
        let ffiBackdrop = backdrop.map { b in
            FfiAssembledBackdrop(
                identity: b.identity.uuidString,
                width: UInt32(b.width),
                height: UInt32(b.height),
                pixelsRg16Bytes: encodeRG16(b.pixels)
            )
        }
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: date)
        let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay)
        guard let assembled = weatherAssembleLiveField(
            layer: layer.ffi,
            region: region.ffi,
            cityLat: city.latitude,
            cityLon: city.longitude,
            zoom: Int32(zoom),
            tiles: ffiTiles,
            radar: radar,
            backdropTiles: ffiBackdropTiles,
            backdropZoom: Int32(backdropZoom),
            backdrop: ffiBackdrop,
            dateUnix: date.timeIntervalSince1970,
            dayStartUnix: startOfDay.timeIntervalSince1970,
            dayEndUnix: endOfDay?.timeIntervalSince1970
        ) else { return nil }
        return convertField(assembled, source: .live)
    }

    static func assembleGlobalBackdrop(layer: GlobeLayer, radar: Bool = false, zoom: Int = 1,
                                       tiles: [WeatherTileID: Data]) -> GlobeTileField.Backdrop? {
        let ffiTiles = tiles.map { cell, data in
            FfiTileDataEntry(
                cell: FfiWeatherTileId(x: Int32(cell.x), y: Int32(cell.y), zoom: Int32(cell.zoom)),
                data: data
            )
        }
        guard let b = weatherAssembleGlobalBackdrop(
            layer: layer.ffi,
            radar: radar,
            zoom: Int32(zoom),
            tiles: ffiTiles
        ) else { return nil }
        return GlobeTileField.Backdrop(
            identity: UUID(uuidString: b.identity) ?? UUID(),
            width: Int(b.width),
            height: Int(b.height),
            pixels: decodeRG16(b.pixelsRg16Bytes)
        )
    }

    private func liveTile(_ layer: GlobeLayer, mode: PrecipitationMode,
                          region: WeatherRegion, city: WorldClockLocation) async -> GlobeTileField? {
        guard let client = rustClient, layer != .daylight else { return nil }
        let country = WeatherMapFetcher.countryCode()
        let now = Date.now
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: now)
        let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay)
        let ffiLayer = layer.ffi
        let ffiMode = mode.ffi
        let ffiRegion = region.ffi
        let cityLat = city.latitude
        let cityLon = city.longitude
        let nowUnix = now.timeIntervalSince1970
        let startUnix = startOfDay.timeIntervalSince1970
        let endUnix = endOfDay?.timeIntervalSince1970

        let assembled = await Task.detached(priority: .userInitiated) {
            client.fetchLiveField(
                layer: ffiLayer,
                mode: ffiMode,
                region: ffiRegion,
                cityLat: cityLat,
                cityLon: cityLon,
                countryCode: country,
                nowUnix: nowUnix,
                dayStartUnix: startUnix,
                dayEndUnix: endUnix
            )
        }.value
        return assembled.map { Self.convertField($0, source: .live) }
    }

    func cached(_ key: GlobeForecastKey) -> GlobeForecast? {
        guard let entry = cache[key], Date.now.timeIntervalSince(entry.1) < 60 else { return nil }
        return entry.0
    }

    func load(_ key: GlobeForecastKey, city: WorldClockLocation) async throws -> GlobeForecast {
        if let ready = cached(key) { return ready }
        let result: GlobeForecast
        if AppleWeatherService.entitled {
            result = .live(try await AppleWeatherService.shared.field(for: key.region))
        } else if let layer = await liveTile(key.layer, mode: key.precipitationMode,
                                             region: key.region, city: city) {
            result = .tiles(layer)
        } else {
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
