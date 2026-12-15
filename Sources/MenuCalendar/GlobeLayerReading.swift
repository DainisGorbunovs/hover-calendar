import SwiftUI

/// Live weather readout sampled under the pointer while hovering over the globe.
struct GlobeWeatherHover: Equatable {
    let label: String
    let coords: String
    let reading: String
    let scalePosition: Double?

    static func sample(at latitude: Double, longitude: Double, zoom: Double,
                       layer: GlobeLayer, forecast: GlobeForecast?, date: Date) -> Self? {
        guard layer != .daylight, let forecast else { return nil }

        let latText = String(format: "%.1f°%@", abs(latitude), latitude >= 0 ? "N" : "S")
        let lonText = String(format: "%.1f°%@", abs(longitude), longitude >= 0 ? "E" : "W")
        let coordString = "\(latText), \(lonText)"
        let maxKm = max(35.0, min(180.0, 320.0 / max(zoom, 0.78)))
        let place = GlobePlaceLabels.nearestName(latitude: latitude, longitude: longitude, maxKm: maxKm)
        let label = place ?? coordString
        let subtitleCoords = place != nil ? coordString : ""

        switch forecast {
        case .tiles(let tiles):
            guard let pos = tiles.samplePosition(latitude: latitude, longitude: longitude) else {
                if layer == .precipitation {
                    return Self(label: label, coords: subtitleCoords, reading: "Dry", scalePosition: nil)
                }
                return nil
            }
            switch layer {
            case .temperature:
                let celsius = layer.value(at: pos)
                return Self(label: label, coords: subtitleCoords,
                            reading: "\(Int(celsius.rounded()))°C", scalePosition: pos)
            case .wind:
                let kmh = layer.value(at: pos)
                let mph = Int((kmh / 1.609344).rounded())
                var dir = ""
                if let vec = tiles.sampleWindVector(latitude: latitude, longitude: longitude) {
                    dir = " " + compassFrom(east: Double(vec.x), north: Double(vec.y))
                }
                return Self(label: label, coords: subtitleCoords,
                            reading: "\(mph) mph\(dir)", scalePosition: pos)
            case .precipitation:
                if tiles.radar {
                    let dbz = 5.0 + 50.0 * pos
                    if dbz < 6.5 {
                        return Self(label: label, coords: subtitleCoords, reading: "Dry", scalePosition: nil)
                    }
                    let bucket = dbz < 18 ? "Light" : dbz < 30 ? "Moderate" : dbz < 45 ? "Heavy" : "Extreme"
                    return Self(label: label, coords: subtitleCoords,
                                reading: "\(bucket) · \(Int(dbz.rounded())) dBZ", scalePosition: pos)
                } else {
                    let mmh = layer.value(at: pos)
                    if mmh < 0.05 {
                        return Self(label: label, coords: subtitleCoords, reading: "Dry", scalePosition: nil)
                    }
                    let val = mmh < 10 ? String(format: "%.1f", mmh) : "\(Int(mmh.rounded()))"
                    return Self(label: label, coords: subtitleCoords,
                                reading: "\(val) mm/h", scalePosition: pos)
                }
            case .daylight:
                return nil
            }

        case .live(let field):
            guard let s = field.sample(latitude: latitude, longitude: longitude, instant: date) else {
                return nil
            }
            switch layer {
            case .temperature:
                let pos = layer.encode(s.temperature)
                return Self(label: label, coords: subtitleCoords,
                            reading: "\(Int(s.temperature.rounded()))°C", scalePosition: pos)
            case .wind:
                let kmh = hypot(s.east, s.north)
                let mph = Int((kmh / 1.609344).rounded())
                let dir = kmh > 0.5 ? " " + compassFrom(east: s.east, north: s.north) : ""
                return Self(label: label, coords: subtitleCoords,
                            reading: "\(mph) mph\(dir)", scalePosition: layer.encode(kmh))
            case .precipitation:
                if s.precipitation < 0.05 {
                    return Self(label: label, coords: subtitleCoords, reading: "Dry", scalePosition: nil)
                }
                let val = s.precipitation < 10
                    ? String(format: "%.1f", s.precipitation)
                    : "\(Int(s.precipitation.rounded()))"
                return Self(label: label, coords: subtitleCoords,
                            reading: "\(val) mm/h", scalePosition: layer.encode(s.precipitation))
            case .daylight:
                return nil
            }

        case .unavailable:
            return nil
        }
    }

    /// Meteorological wind direction (the compass direction the wind blows *from*).
    private static func compassFrom(east: Double, north: Double) -> String {
        let fromDeg = (atan2(-east, -north) * 180.0 / Double.pi + 360.0).truncatingRemainder(dividingBy: 360.0)
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return dirs[Int((fromDeg + 22.5) / 45.0) % 8]
    }
}

/// Compact unified horizontal bottom HUD for weather layers: city/hover location
/// + live reading + Apple Weather attribution + full-width color scale with live marker dot.
struct GlobeLayerReading: View {
    let layer: GlobeLayer
    var precipitationMode: PrecipitationMode = .oneHour
    let forecast: GlobeForecast?
    let city: WorldClockLocation
    let date: Date
    let citySample: WeatherSample?
    var hover: GlobeWeatherHover? = nil

    private let amber = Color(red: 1, green: 0.76, blue: 0.44)
    private static let legalURL = URL(string: "https://weatherkit.apple.com/legal-attribution.html")!

    private var isRadar: Bool {
        if case .tiles(let field) = forecast { return field.radar }
        return layer == .precipitation && precipitationMode == .oneHour
    }

    private func temperatureReading(_ sample: WeatherSample) -> String {
        let current = layer.reading(sample)
        guard layer == .temperature,
              let range = AppleWeatherStore.dailyRange(nearLatitude: city.latitude,
                                                       longitude: city.longitude),
              range.high > range.low
        else { return current }
        return "\(current) · \(Int(range.low.rounded()))–\(Int(range.high.rounded()))°"
    }

    private var readingText: String? {
        if let hover { return hover.reading }
        switch forecast {
        case .live(let field):
            guard let sample = citySample ?? field.sample(at: city, instant: date) else { return nil }
            return layer == .temperature ? temperatureReading(sample) : layer.reading(sample)
        case .tiles(let field):
            return field.reading
        case .unavailable:
            return AppleWeatherService.entitled ? "Unavailable" : "No cache"
        case nil:
            if let citySample {
                return layer == .temperature ? temperatureReading(citySample) : layer.reading(citySample)
            }
            return "…"
        }
    }

    private var activeScalePosition: Double? {
        if let hover { return hover.scalePosition }
        switch forecast {
        case .tiles(let tiles):
            guard let pos = tiles.samplePosition(latitude: city.latitude, longitude: city.longitude) else { return nil }
            if layer == .precipitation {
                if tiles.radar, 5.0 + 50.0 * pos < 6.5 { return nil }
                if !tiles.radar, layer.value(at: pos) < 0.05 { return nil }
            }
            return pos
        case .live(let field):
            guard let s = citySample ?? field.sample(at: city, instant: date) else { return nil }
            switch layer {
            case .temperature: return layer.encode(s.temperature)
            case .wind: return layer.encode(hypot(s.east, s.north))
            case .precipitation: return s.precipitation < 0.05 ? nil : layer.encode(s.precipitation)
            case .daylight: return nil
            }
        case .unavailable, nil:
            return nil
        }
    }

    private var cachedTimeLabel: String? {
        guard hover == nil, case .tiles(let field) = forecast, field.source == .cache else { return nil }
        return "Cached " + field.date.formatted(date: .omitted, time: .shortened)
    }

    var body: some View {
        let elevation = SolarPosition(at: date).elevation(at: city)
        let sunUp = elevation >= SolarPosition.sunriseElevation
        let twilight = !sunUp && elevation >= -6
        let day = SolarDay(at: date, in: city)
        let times = [day?.sunrise, day?.sunset]
            .compactMap { $0.map { city.localTime(at: $0) } }
            .joined(separator: "–")
        let shape = RoundedRectangle(cornerRadius: 6)

        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                if let hover {
                    HStack(spacing: 3) {
                        Image(systemName: "scope")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Text(hover.label)
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                        if !hover.coords.isEmpty {
                            Text(hover.coords)
                                .font(.system(size: 7.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.58))
                                .lineLimit(1)
                        }
                    }
                    .layoutPriority(1)
                } else {
                    HStack(spacing: 3) {
                        Text(city.name)
                            .font(.system(size: 9, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: sunUp ? "sun.max.fill" : twilight ? "sun.horizon" : "moon.stars")
                            .font(.system(size: 7.5, weight: .medium))
                            .foregroundStyle(sunUp || twilight ? amber : Color.white.opacity(0.65))
                        if !times.isEmpty {
                            Text(times)
                                .font(.system(size: 7.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.66))
                                .lineLimit(1)
                        }
                    }
                    .layoutPriority(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    if let reading = readingText {
                        Text(reading)
                            .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                            .lineLimit(1)
                    }
                    if let cached = cachedTimeLabel {
                        Text(cached)
                            .font(.system(size: 7, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.60))
                            .lineLimit(1)
                    }
                    if hover == nil {
                        attributionView
                    }
                }
            }

            scaleLegend
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 3.5)
        .background(Color(white: 0.08).opacity(0.78), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5).allowsHitTesting(false) }
    }

    @ViewBuilder private var attributionView: some View {
        if case .live(let field) = forecast, let attribution = field.attribution {
            Link(destination: attribution.legalPageURL) {
                AsyncImage(url: attribution.combinedMarkLightURL) { image in
                    image.resizable().scaledToFit().frame(height: 8)
                } placeholder: {
                    Text(attribution.serviceName)
                }
            }
            .font(.system(size: 7))
            .foregroundStyle(.white.opacity(0.58))
        } else {
            Link(" Weather", destination: Self.legalURL)
                .font(.system(size: 7, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
                .lineLimit(1)
        }
    }

    private struct Tick: Identifiable {
        let id: String
        let label: String
        let position: Double // 0...1 along the ramp
    }

    private var scaleLegend: some View {
        let ticks = scaleTicks
        let markerPos = activeScalePosition
        return VStack(spacing: 1.5) {
            GeometryReader { geometry in
                let w = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: scaleColors, startPoint: .leading, endPoint: .trailing))
                        .frame(height: 3.5)
                        .overlay {
                            Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.4)
                        }

                    if let pos = markerPos {
                        let clamped = min(1.0, max(0.0, pos))
                        let x = max(3, min(w - 3, w * clamped))
                        Circle()
                            .fill(.white)
                            .overlay { Circle().strokeBorder(.black.opacity(0.65), lineWidth: 0.75) }
                            .shadow(color: .black.opacity(0.6), radius: 1.5)
                            .frame(width: hover != nil ? 6.5 : 5, height: hover != nil ? 6.5 : 5)
                            .position(x: x, y: geometry.size.height / 2)
                    }
                }
            }
            .frame(height: 6.5)

            GeometryReader { geometry in
                let width = geometry.size.width
                ForEach(ticks) { tick in
                    let alignment: Alignment = tick.position <= 0.01 ? .leading
                        : tick.position >= 0.98 ? .trailing : .center
                    Text(tick.label)
                        .font(.system(size: 7.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.76))
                        .fixedSize()
                        .frame(width: alignment == .center ? nil : 52, alignment: alignment)
                        .position(
                            x: alignment == .leading ? 26
                                : alignment == .trailing ? max(26, width - 26)
                                : max(14, min(width - 14, width * tick.position)),
                            y: geometry.size.height / 2
                        )
                }
            }
            .frame(height: 8.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scaleAccessibility)
    }

    private var scaleColors: [Color] {
        if layer == .wind {
            return [
                Color(.sRGB, red: 0.08, green: 0.28, blue: 0.44, opacity: 0.55),
                Color(.sRGB, red: 0.04, green: 0.48, blue: 0.74, opacity: 0.85),
                Color(.sRGB, red: 0.08, green: 0.62, blue: 0.92, opacity: 1.0),
                Color(.sRGB, red: 0.35, green: 0.80, blue: 0.98, opacity: 1.0),
                Color(.sRGB, red: 0.78, green: 0.94, blue: 1.0, opacity: 1.0),
            ]
        }
        let radar = isRadar
        guard let stops = radar ? WeatherColorScale.precipitationRadar : layer.colorStops else { return [] }
        return stride(from: 0, through: 24, by: 1).map { step in
            let position = Double(step) / 24.0
            let val = radar ? 5.0 + 50.0 * position : layer.value(at: position)
            let c = WeatherColorScale.color(in: stops, at: val)
            return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: max(0.22, c.a))
        }
    }

    private var scaleTicks: [Tick] {
        switch layer {
        case .temperature:
            return [(-40.0, "-40°"), (-15.0, "-15°"), (0.0, "0°"), (15.0, "15°"), (30.0, "30°"), (55.0, "55°C")].map { val, text in
                Tick(id: text, label: text, position: GlobeLayer.temperature.encode(val))
            }
        case .wind:
            let maxKmh = GlobeLayer.wind.domain.upperBound
            return [
                Tick(id: "0", label: "0", position: 0.0),
                Tick(id: "25", label: "25", position: (25.0 * 1.609344) / maxKmh),
                Tick(id: "55", label: "55", position: (55.0 * 1.609344) / maxKmh),
                Tick(id: "100", label: "100", position: (100.0 * 1.609344) / maxKmh),
                Tick(id: "155 mph", label: "155 mph", position: 1.0),
            ]
        case .precipitation:
            return [
                Tick(id: "Light", label: "Light", position: 0.0),
                Tick(id: "Moderate", label: "Moderate", position: 0.34),
                Tick(id: "Heavy", label: "Heavy", position: 0.67),
                Tick(id: "Extreme", label: "Extreme", position: 1.0),
            ]
        case .daylight:
            return []
        }
    }

    private var scaleAccessibility: String {
        switch layer {
        case .temperature: "Temperature scale from minus 40 to 55 degrees Celsius"
        case .wind: "Wind speed scale from 0 to 155 miles per hour"
        case .precipitation: "Precipitation intensity scale from light to extreme"
        case .daylight: ""
        }
    }
}
