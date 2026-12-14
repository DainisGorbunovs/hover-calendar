import SwiftUI

struct GlobeWeatherBadge: View {
    let layer: GlobeLayer
    let city: String
    let field: AppleWeatherField?
    let problem: AppleWeatherService.Problem?
    let failed: Bool
    let mapFrame: WeatherMapFrame?

    /// Where Apple asks WeatherKit data to be credited.
    private static let legalAttribution = URL(string: "https://weatherkit.apple.com/legal-attribution.html")!

    var body: some View {
        if layer == .temperature, let mapFrame {
            temperatureLegend(mapFrame)
        } else {
            badge
        }
    }

    private var badge: some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(layer.title)
                    .font(.system(size: 10, weight: .semibold))
                Spacer(minLength: 0)
                if let mapFrame {
                    Text(mapFrame.reading ?? "—").font(.system(size: 11, weight: .bold).monospacedDigit())
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.84)
            if let mapFrame {
                Text(city + " · " + mapFrame.date.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(1)
                scale
                HStack(spacing: 3) {
                    attribution
                    Text("· " + mapFrame.source)
                }
                .font(.system(size: 8))
                .foregroundStyle(.white.opacity(0.84))
                .lineLimit(1)
                .minimumScaleFactor(0.82)
            } else {
                Text(status)
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.80))
            }
            if mapFrame?.hasCoverageGaps == true || failed {
                noDataKey
            }
        }
        .foregroundStyle(.white)
        .frame(width: 120, alignment: .leading)
        .padding(6)
        .background(Color(white: 0.075).opacity(0.93), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.5).allowsHitTesting(false) }
    }

    @ViewBuilder private var attribution: some View {
        if let mark = field?.attribution {
            Link(destination: mark.legalPageURL) {
                AsyncImage(url: mark.combinedMarkLightURL) { image in
                    image.resizable().scaledToFit().frame(height: 9)
                } placeholder: {
                    Text(mark.serviceName)
                }
            }
        } else {
            Link("Apple Weather", destination: Self.legalAttribution)
        }
    }

    private func temperatureLegend(_ frame: WeatherMapFrame) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let stops = WeatherColorScale.temperature.map { stop in
            Gradient.Stop(color: Color(.sRGB, red: Double(stop.r) / 255, green: Double(stop.g) / 255,
                                       blue: Double(stop.b) / 255, opacity: 1),
                          location: GlobeLayer.temperature.encode(stop.value))
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text("Temperature")
                .font(.system(size: 10, weight: .semibold))
            if !frame.patches.isEmpty {
                Divider().overlay(.white.opacity(0.19))
                HStack(spacing: 4) {
                    Capsule().fill(LinearGradient(stops: stops, startPoint: .bottom, endPoint: .top))
                        .frame(width: 4)
                    GeometryReader { geometry in
                        ForEach([55, 30, 20, 10, 0, -20, -40], id: \.self) { degrees in
                            Text("\(degrees)")
                                .font(.system(size: 8, weight: .medium).monospacedDigit())
                                .fixedSize()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .position(x: geometry.size.width / 2,
                                          y: 4 + (geometry.size.height - 8) * (1 - GlobeLayer.temperature.encode(Double(degrees))))
                        }
                    }
                }
                .frame(height: 99)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Temperature scale, minus 40 to 55 degrees Celsius")
            }
            Text(frame.source)
                .font(.system(size: 8, weight: .medium))
            Text(frame.date.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 8).monospacedDigit())
            attribution.font(.system(size: 8))
            if frame.hasCoverageGaps { noDataKey }
        }
        .frame(width: 66, alignment: .leading)
        .padding(6)
        .foregroundStyle(.white)
        .background(Color(white: 0.06).opacity(0.43), in: shape)
        .help(city + (frame.reading.map { " · " + $0 } ?? ""))
    }

    private var noDataKey: some View {
        HStack(spacing: 4) {
            Canvas { context, size in
                var path = Path()
                for x in stride(from: -size.height, to: size.width, by: 4) {
                    path.move(to: CGPoint(x: x, y: size.height))
                    path.addLine(to: CGPoint(x: x + size.height, y: 0))
                }
                context.stroke(path, with: .color(.white.opacity(0.78)), lineWidth: 0.8)
            }
            .frame(width: 13, height: 8)
            .clipped()
            .accessibilityHidden(true)
            Text("No data").font(.system(size: 8))
        }
        .foregroundStyle(.white.opacity(0.8))
        .accessibilityLabel("Hatching marks areas without Apple weather map data")
    }

    private var status: String {
        switch problem {
        case .placeNotTracked: return "No cached Apple map for this area"
        default: return failed ? "Open this area’s map in Weather" : "Loading Apple Weather…"
        }
    }

    private var scale: some View {
        VStack(spacing: 2) {
            Capsule()
                .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                .frame(height: 3)
            HStack {
                Text(labels.0)
                Spacer()
                Text(labels.1)
            }
            .font(.system(size: 8, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.74))
        }
        .accessibilityHidden(true)
    }

    /// The legend reads straight off the ramp the globe draws with, so the two
    /// can never disagree.
    private var colors: [Color] {
        let radar = mapFrame?.radar == true
        guard let stops = radar ? WeatherColorScale.precipitationRadar : layer.colorStops else { return [] }
        return stride(from: 0, through: 12, by: 1).map { step in
            let position = Double(step) / 12
            let color = WeatherColorScale.color(in: stops, at: radar ? 5 + 50 * position : layer.value(at: position))
            return Color(.sRGB, red: color.r, green: color.g, blue: color.b, opacity: 1)
        }
    }

    private var labels: (String, String) {
        func reading(at position: Double) -> String {
            let value = layer.value(at: position)
            switch layer {
            case .daylight: return ""
            case .temperature: return "\(Int(value.rounded()))°C"
            case .precipitation:
                return value < 10
                    ? "\(value.formatted(.number.precision(.fractionLength(1)))) mm/h"
                    : "\(Int(value.rounded())) mm/h"
            case .wind: return "\(Int((value / 1.609344).rounded())) mph"
            }
        }
        if mapFrame?.radar == true { return ("5 dBZ", "55 dBZ") }
        return (reading(at: 0), reading(at: 1))
    }
}
