import CoreLocation
import Foundation
import Security
import WeatherKit
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

enum PrecipitationMode: Int, CaseIterable, Identifiable, Sendable {
    case oneHour, twelveHour

    var id: Int { rawValue }

    var ffi: FfiPrecipitationMode {
        switch self {
        case .oneHour: .oneHour
        case .twelveHour: .twelveHour
        }
    }

    var shortTitle: String {
        switch self {
        case .oneHour: "1h"
        case .twelveHour: "12h"
        }
    }

    var title: String {
        switch self {
        case .oneHour: "Next-Hour Radar"
        case .twelveHour: "12-Hour Forecast"
        }
    }
}

enum GlobeLayer: Int, CaseIterable, Identifiable {
    case daylight, temperature, precipitation, wind

    var id: Int { rawValue }

    var ffi: FfiGlobeLayer {
        switch self {
        case .daylight: .daylight
        case .temperature: .temperature
        case .precipitation: .precipitation
        case .wind: .wind
        }
    }

    var symbol: String {
        switch self {
        case .daylight: "globe"
        case .temperature: "thermometer.medium"
        case .wind: "wind"
        case .precipitation: "cloud.rain.fill"
        }
    }

    var title: String {
        switch self {
        case .daylight: "Daylight Globe"
        case .temperature: "Temperature"
        case .precipitation: "Precipitation"
        case .wind: "Wind"
        }
    }

    func reading(_ sample: WeatherSample) -> String {
        switch self {
        case .daylight: ""
        case .temperature: "\(Int(sample.temperature.rounded()))°C"
        case .precipitation: "\(sample.precipitation.formatted(.number.precision(.fractionLength(1)))) mm/h"
        case .wind: "\(Int((hypot(sample.east, sample.north) / 1.609344).rounded())) mph"
        }
    }
}

extension GlobeLayer {
    var colorStops: [WeatherColorScale.Stop]? {
        switch self {
        case .daylight: nil
        case .temperature: WeatherColorScale.temperature
        case .precipitation: WeatherColorScale.precipitation
        case .wind: WeatherColorScale.wind
        }
    }

    /// Scales the ramp's own alpha so satellite terrain, coastlines, and ocean
    /// contrast stay readable through every weather overlay.
    var overlayOpacity: Double {
        switch self {
        case .daylight: 0
        case .temperature: 0.48
        case .wind: 0.36
        case .precipitation: 0.66
        }
    }

    /// The range of readings the sample texture stores for this layer, taken
    /// from the ramp itself so the two cannot drift apart. Temperature spans
    /// its ramp exactly, the way Apple's own scale does; precipitation and
    /// wind both start at nothing and run to the top of the ramp.
    var domain: ClosedRange<Double> {
        guard let stops = colorStops, let first = stops.first, let last = stops.last,
              first.value < last.value else { return 0...1 }
        switch self {
        case .temperature: return first.value...last.value
        case .precipitation, .wind: return 0...last.value
        case .daylight: return 0...1
        }
    }

    /// Places a reading on its ramp as a 0…1 position, clamping past either end.
    ///
    /// Precipitation follows a logarithmic curve so the ordinary millimetre or
    /// two keeps most of the ramp, rather than being crushed against one end by
    /// the cloudburst at the top of the scale.
    func encode(_ reading: Double) -> Double {
        weatherLayerEncode(layer: ffi, reading: reading)
    }

    /// Turns a 0…1 position back into a reading, undoing `encode`.
    func value(at position: Double) -> Double {
        weatherLayerValueAt(layer: ffi, position: position)
    }
}

struct GlobeMenu {
    let reset: (() -> Void)?
    let layer: GlobeLayer
    var regionalMap = false
    var toggleMap: (() -> Void)?
    let selectLayer: ((GlobeLayer) -> Void)?
}

struct WeatherRegion: Hashable, Sendable {
    static let side = 5
    static let mapZoom = 20.0
    let latitude: Double
    let longitude: Double
    let latitudeSpan: Double
    let longitudeSpan: Double
    let north: Double
    let west: Double
    let zoom: Int

    var ffi: FfiWeatherRegion {
        FfiWeatherRegion(
            latitude: latitude,
            longitude: longitude,
            latitudeSpan: latitudeSpan,
            longitudeSpan: longitudeSpan,
            north: north,
            west: west,
            zoom: Int32(zoom)
        )
    }

    init(ffi: FfiWeatherRegion) {
        latitude = ffi.latitude
        longitude = ffi.longitude
        latitudeSpan = ffi.latitudeSpan
        longitudeSpan = ffi.longitudeSpan
        north = ffi.north
        west = ffi.west
        zoom = Int(ffi.zoom)
    }

    init(around city: WorldClockLocation) {
        self.init(ffi: weatherRegionAroundCity(latitude: city.latitude, longitude: city.longitude))
    }

    static let global = WeatherRegion(ffi: weatherRegionGlobal())

    init(camera: GlobeCamera) {
        self.init(ffi: weatherRegionFromCamera(camera: camera.ffi))
    }

    func coordinate(row: Int, column: Int) -> (latitude: Double, longitude: Double) {
        let lat = north - Double(row) * latitudeSpan / Double(Self.side - 1)
        let lon = west + Double(column) * longitudeSpan / Double(Self.side - 1)
        return (lat, lon >= 180 ? lon - 360 : lon < -180 ? lon + 360 : lon)
    }
}

struct WeatherSample: Sendable {
    let temperature: Double
    let precipitation: Double
    let east: Double
    let north: Double

    /// How far either wind component can reach before it clamps, in km/h.
    static let windComponentLimit = 180.0

    var textureChannels: [UInt16] {
        func channel(_ position: Double) -> UInt16 {
            UInt16((min(1, max(0, position)) * Double(UInt16.max)).rounded())
        }

        // Temperature and precipitation are stored on their ramps. Wind keeps
        // its two components signed, and the globe turns them back into a
        // speed before looking that up on the wind ramp.
        let limit = Self.windComponentLimit
        return [
            channel(GlobeLayer.temperature.encode(temperature)),
            channel(GlobeLayer.precipitation.encode(precipitation)),
            channel((east + limit) / (2 * limit)),
            channel((north + limit) / (2 * limit))
        ]
    }
}

/// One hour of the forecast across the region's grid, in row-major order.
struct WeatherFrame: Sendable {
    let date: Date
    let samples: [WeatherSample]

    var center: WeatherSample { samples[samples.count / 2] }
}

struct AppleWeatherField: Sendable {
    /// How many hours of forecast to keep. Apple's own map asks for a similar
    /// span either side of now.
    static let frameLimit = 13

    /// Whether the readings vary across the region, or are one place's
    /// forecast standing in for all of it.
    enum Coverage: Sendable { case grid, point }

    let region: WeatherRegion
    let frames: [WeatherFrame]
    let attribution: WeatherAttribution?
    var coverage = Coverage.grid
    /// Tells one fetch from another, so a refreshed forecast for the same
    /// region and hours is drawn afresh rather than from the old one's uploads.
    let identity = UUID()

    var date: Date { frames.first?.date ?? .distantPast }

    /// The two frames `instant` falls between, and how far across it sits.
    /// Outside the forecast both frames are the nearest one, so the blend
    /// holds still rather than extrapolating.
    func bracket(at instant: Date) -> (earlier: WeatherFrame, later: WeatherFrame, progress: Double)? {
        guard let first = frames.first, let last = frames.last else { return nil }
        if instant <= first.date { return (first, first, 0) }
        if instant >= last.date { return (last, last, 0) }

        for index in 1..<frames.count {
            let later = frames[index]
            guard instant < later.date else { continue }
            let earlier = frames[index - 1]
            let span = later.date.timeIntervalSince(earlier.date)
            guard span > 0 else { return (earlier, earlier, 0) }
            let progress = instant.timeIntervalSince(earlier.date) / span
            return (earlier, later, min(1, max(0, progress)))
        }
        return (last, last, 0)
    }

    /// The reading at the middle of the grid, blended the same way the globe
    /// blends the overlay, so the badge and the colours agree.
    func center(at instant: Date) -> WeatherSample? {
        guard let bracket = bracket(at: instant) else { return nil }
        let earlier = bracket.earlier.center
        let later = bracket.later.center
        func blend(_ a: Double, _ b: Double) -> Double { a + (b - a) * bracket.progress }
        return WeatherSample(temperature: blend(earlier.temperature, later.temperature),
                             precipitation: blend(earlier.precipitation, later.precipitation),
                             east: blend(earlier.east, later.east),
                             north: blend(earlier.north, later.north))
    }

    /// Bilinear reading at the city pin, which can lie away from the center
    /// of a camera-aligned forecast grid.
    func sample(at city: WorldClockLocation, instant: Date) -> WeatherSample? {
        sample(latitude: city.latitude, longitude: city.longitude, instant: instant)
    }

    func sample(latitude: Double, longitude: Double, instant: Date) -> WeatherSample? {
        guard let hours = bracket(at: instant) else { return nil }
        let dx = (longitude - region.west + 720).truncatingRemainder(dividingBy: 360)
        let u = dx / region.longitudeSpan, v = (region.north - latitude) / region.latitudeSpan
        guard (0...1).contains(u), (0...1).contains(v) else { return nil }
        let side = WeatherRegion.side
        let x = u * Double(side - 1), y = v * Double(side - 1)
        let i = min(side - 2, Int(x)), j = min(side - 2, Int(y))
        func at(_ frame: WeatherFrame) -> SIMD4<Double> {
            func point(_ col: Int, _ row: Int) -> SIMD4<Double> {
                let s = frame.samples[row * side + col]
                return SIMD4(s.temperature, s.precipitation, s.east, s.north)
            }
            let a = x - Double(i), b = y - Double(j)
            let upper = point(i,j) * (1-a) + point(i+1,j) * a
            let lower = point(i,j+1) * (1-a) + point(i+1,j+1) * a
            return upper * (1-b) + lower * b
        }
        guard hours.earlier.samples.count == side*side, hours.later.samples.count == side*side else { return nil }
        let s = at(hours.earlier) * (1-hours.progress) + at(hours.later) * hours.progress
        return WeatherSample(temperature: s.x, precipitation: s.y, east: s.z, north: s.w)
    }

}

struct GlobeTileField: Sendable {
    /// Where the samples came from: a live request to
    /// `weather-map.apple.com`, or Weather's on-device CFURLCache.
    enum Source: Sendable { case live, cache }

    /// Full-globe equirectangular fallback (`-180…180°`, `-90…90°`) uploaded
    /// once per layer so fast pans outside the current zoomed footprint still
    /// render live weather everywhere on Earth until finer tiles arrive.
    struct Backdrop: Sendable {
        let identity: UUID
        let width: Int
        let height: Int
        let pixels: [SIMD2<UInt16>]
    }

    let identity = UUID()
    let source: Source
    let layer: GlobeLayer
    let region: WeatherRegion
    let date: Date
    /// The sample grid's pixel extent. Live tiles composite several
    /// `256×256` slippy cells side by side, so it is usually not square.
    let width: Int
    let height: Int
    let pixels: [SIMD2<UInt16>] // colour-scale position, valid-data mask
    let vectors: [SIMD2<Float>] // signed east/north km/h for the wind layer
    let reading: String?
    var radar: Bool = false
    var backdrop: Backdrop? = nil

    /// Sample the normalized `0…1` colour-scale position at `(latitude, longitude)`,
    /// preferring the high-resolution regional grid and falling back to the global backdrop.
    func samplePosition(latitude: Double, longitude: Double) -> Double? {
        func lookup(in grid: [SIMD2<UInt16>], width: Int, height: Int, u: Double, v: Double) -> Double? {
            guard width > 0, height > 0, grid.count == width * height,
                  u >= 0, u <= 1, v >= 0, v <= 1 else { return nil }
            let col = min(width - 1, max(0, Int((u * Double(width - 1)).rounded())))
            let row = min(height - 1, max(0, Int((v * Double(height - 1)).rounded())))
            let cell = grid[row * width + col]
            guard cell.y > 0 else { return nil }
            return min(1.0, max(0.0, Double(cell.x) / Double(cell.y)))
        }

        let offset = ((longitude - region.west).truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360)
        if region.longitudeSpan > 0, region.latitudeSpan > 0 {
            let u = offset / region.longitudeSpan
            let v = (region.north - latitude) / region.latitudeSpan
            if let pos = lookup(in: pixels, width: width, height: height, u: u, v: v) {
                return pos
            }
        }
        if let backdrop {
            let wrappedLon = ((longitude + 180).truncatingRemainder(dividingBy: 360) + 360)
                .truncatingRemainder(dividingBy: 360)
            let u = wrappedLon / 360.0
            let v = (90.0 - latitude) / 180.0
            return lookup(in: backdrop.pixels, width: backdrop.width, height: backdrop.height, u: u, v: v)
        }
        return nil
    }

    /// Sample signed `(east, north)` km/h wind vector at `(latitude, longitude)` if inside the regional grid.
    func sampleWindVector(latitude: Double, longitude: Double) -> SIMD2<Float>? {
        guard layer == .wind, width > 0, height > 0, vectors.count == width * height,
              region.longitudeSpan > 0, region.latitudeSpan > 0 else { return nil }
        let offset = ((longitude - region.west).truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360)
        let u = offset / region.longitudeSpan
        let v = (region.north - latitude) / region.latitudeSpan
        guard u >= 0, u <= 1, v >= 0, v <= 1 else { return nil }
        let col = min(width - 1, max(0, Int((u * Double(width - 1)).rounded())))
        let row = min(height - 1, max(0, Int((v * Double(height - 1)).rounded())))
        let vec = vectors[row * width + col]
        return hypot(vec.x, vec.y) > 0.01 ? vec : nil
    }
}

actor AppleWeatherService {
    static let shared = AppleWeatherService()

    static let entitled: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.weatherkit" as CFString, nil) as? Bool == true
    }()

    enum Problem: Error {
        case invalidReading
        /// Without WeatherKit, a city only has weather if Weather tracks it.
        case placeNotTracked
    }

    private var cache: [WeatherRegion: (field: AppleWeatherField, fetched: Date, lifetime: TimeInterval)] = [:]
    private var requests: [WeatherRegion: Task<AppleWeatherField, Error>] = [:]
    private var attribution: WeatherAttribution?
    private struct CityKey: Hashable { let latitude: Double; let longitude: Double }
    private var cityCache: [CityKey: (WeatherSample, Date)] = [:]
    private var cityRequests: [CityKey: Task<WeatherSample, Error>] = [:]

    func cityReading(for city: WorldClockLocation) async throws -> WeatherSample {
        guard Self.entitled else { throw Problem.invalidReading }
        let key = CityKey(latitude: city.latitude, longitude: city.longitude)
        cityCache = cityCache.filter { Date.now.timeIntervalSince($0.value.1) < 600 }
        if let entry = cityCache[key] { return entry.0 }
        if let request = cityRequests[key] { return try await request.value }
        let request = Task {
            let place = CLLocation(latitude: city.latitude, longitude: city.longitude)
            let (current, hourly) = try await WeatherService.shared.weather(for: place, including: .current, .hourly)
            let speed = current.wind.speed.converted(to: .kilometersPerHour).value
            let bearing = current.wind.direction.converted(to: .radians).value
            guard let hour = hourly.first(where: { $0.date <= .now && $0.date.addingTimeInterval(3600) > .now })
            else { throw Problem.invalidReading }
            return WeatherSample(temperature: current.temperature.converted(to: .celsius).value,
                                 precipitation: hour.precipitationAmount.converted(to: .millimeters).value,
                                 east: -sin(bearing) * speed, north: -cos(bearing) * speed)
        }
        cityRequests[key] = request
        defer { cityRequests[key] = nil }
        let sample = try await request.value
        cityCache[key] = (sample, .now)
        return sample
    }

    /// A fetch stays useful for far longer than it used to: it brings back
    /// hours of forecast, and the globe reads the current moment out of it
    /// rather than redrawing a snapshot. Holding it an hour keeps the display
    /// current while asking WeatherKit for a quarter as much.
    private static let cacheLifetime = 60.0 * 60

    /// Reading the store costs nothing but a local query, and weatherd keeps
    /// revising it, so look again far sooner.
    private static let storeLifetime = 10.0 * 60

    func field(for region: WeatherRegion) async throws -> AppleWeatherField {
        let now = Date.now
        cache = cache.filter { now.timeIntervalSince($0.value.fetched) < $0.value.lifetime }
        if let existing = cache[region] { return existing.field }

        guard Self.entitled else {
            let field = try Self.storedField(for: region)
            cache[region] = (field, .now, Self.storeLifetime)
            return field
        }
        if let running = requests[region] { return try await running.value }

        let running = Task { try await fetch(region) }
        requests[region] = running
        defer { requests[region] = nil }
        let field = try await running.value
        cache[region] = (field, .now, Self.cacheLifetime)
        return field
    }

    /// Apple's forecast for the tracked place at the middle of the region,
    /// standing in for the whole grid.
    static func storedField(for region: WeatherRegion) throws -> AppleWeatherField {
        guard let hours = AppleWeatherStore.hours(nearLatitude: region.latitude,
                                                  longitude: region.longitude)
        else { throw Problem.placeNotTracked }

        let cells = WeatherRegion.side * WeatherRegion.side
        let frames = hours.prefix(AppleWeatherField.frameLimit).map { hour in
            let bearing = hour.windDirection * .pi / 180
            let sample = WeatherSample(temperature: hour.temperature,
                                       precipitation: hour.precipitation,
                                       east: -sin(bearing) * hour.windSpeed,
                                       north: -cos(bearing) * hour.windSpeed)
            return WeatherFrame(date: hour.date, samples: Array(repeating: sample, count: cells))
        }
        var field = AppleWeatherField(region: region, frames: Array(frames), attribution: nil)
        field.coverage = .point
        return field
    }

    private func fetch(_ region: WeatherRegion) async throws -> AppleWeatherField {
        async let mark = serviceAttribution()
        let side = WeatherRegion.side
        let count = side * side
        let grid = try await withThrowingTaskGroup(of: (Int, [Date: WeatherSample]).self) { group in
            func schedule(_ index: Int) {
                let coordinate = region.coordinate(row: index / side, column: index % side)
                group.addTask {
                    let place = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                    let forecast = try await WeatherService.shared.weather(for: place, including: .hourly)
                    let start = Date.now.addingTimeInterval(-3600)
                    var hours: [Date: WeatherSample] = [:]
                    for hour in forecast where hour.date >= start {
                        let speed = hour.wind.speed.converted(to: .kilometersPerHour).value
                        let bearing = hour.wind.direction.converted(to: .radians).value
                        let amount = hour.precipitationAmount.converted(to: .millimeters).value
                        let temp = hour.temperature.converted(to: .celsius).value
                        guard speed.isFinite, bearing.isFinite, amount.isFinite, temp.isFinite else { continue }
                        hours[hour.date] = WeatherSample(temperature: temp, precipitation: max(0, amount),
                                                         east: -sin(bearing) * speed, north: -cos(bearing) * speed)
                        if hours.count == AppleWeatherField.frameLimit + 1 { break }
                    }
                    return (index, hours)
                }
            }
            var grid = Array(repeating: [Date: WeatherSample](), count: count)
            let concurrent = min(6, count)
            for index in 0..<concurrent { schedule(index) }
            var next = concurrent
            while let (index, hours) = try await group.next() {
                grid[index] = hours
                if next < count { schedule(next); next += 1 }
            }
            return grid
        }
        let frames = Self.frames(from: grid)
        guard !frames.isEmpty else { throw Problem.invalidReading }
        return try await AppleWeatherField(region: region, frames: frames, attribution: mark)
    }

    private func serviceAttribution() async throws -> WeatherAttribution {
        if let attribution { return attribution }
        let mark = try await WeatherService.shared.attribution
        attribution = mark
        return mark
    }

    /// Turns one hourly series per grid point into whole-grid frames, keeping
    /// only the hours every point reported so no frame has a hole in it.
    private static func frames(from grid: [[Date: WeatherSample]]) -> [WeatherFrame] {
        guard let first = grid.first else { return [] }
        let shared = first.keys
            .filter { date in grid.allSatisfy { $0[date] != nil } }
            .sorted()
        // Keep the hour we are in, so the blend has something to start from.
        let start = Date.now.addingTimeInterval(-3600)
        return shared
            .drop { $0 < start }
            .prefix(AppleWeatherField.frameLimit)
            .map { date in WeatherFrame(date: date, samples: grid.map { $0[date]! }) }
    }
}
