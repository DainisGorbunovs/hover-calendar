import SwiftUI

/// Reading and arc metadata for an Apple Weather–style map city pin.
struct GlobeCityPinData {
    let valueText: String
    let subtitleLeft: String?
    let subtitleRight: String?
    let subtitleLeftColor: Color
    let subtitleRightColor: Color
    let unitText: String?
    /// `0…1` position of the indicator dot along the arc (`nil` for a clean full-ring badge).
    let markerFraction: Double?
    let arcColors: [Color]
    let ringColor: Color

    static func color(for layer: GlobeLayer, position: Double, radar: Bool = false) -> Color {
        if layer == .wind {
            let t = min(1, max(0, position))
            return Color(.sRGB,
                         red: 0.06 + 0.62 * t,
                         green: 0.48 + 0.46 * t,
                         blue: 0.78 + 0.22 * t,
                         opacity: 1)
        }
        let stops = (radar && layer == .precipitation)
            ? WeatherColorScale.precipitationRadar
            : (layer.colorStops ?? WeatherColorScale.temperature)
        let val = (radar && layer == .precipitation) ? (5.0 + 50.0 * position) : layer.value(at: position)
        let c = WeatherColorScale.color(in: stops, at: val)
        return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
    }

    static func build(layer: GlobeLayer, location: WorldClockLocation,
                      forecast: GlobeForecast?, date: Date,
                      citySample: WeatherSample?) -> Self? {
        guard layer != .daylight else { return nil }

        var position: Double?
        var radar = false
        var sample: WeatherSample? = citySample

        switch forecast {
        case .tiles(let tiles):
            radar = tiles.radar
            position = tiles.samplePosition(latitude: location.latitude, longitude: location.longitude)
        case .live(let field):
            if sample == nil {
                sample = field.sample(at: location, instant: date)
            }
        case .unavailable, nil:
            break
        }

        switch layer {
        case .temperature:
            let celsius: Double
            if let sample {
                celsius = sample.temperature
            } else if let position {
                celsius = layer.value(at: position)
            } else {
                return nil
            }
            let pos = layer.encode(celsius)
            let currentColor = color(for: .temperature, position: pos)
            let daily = AppleWeatherStore.dailyRange(nearLatitude: location.latitude,
                                                     longitude: location.longitude, day: date)
            if let daily, daily.high > daily.low {
                let span = max(1.0, daily.high - daily.low)
                let frac = min(1.0, max(0.0, (celsius - daily.low) / span))
                let lowPos = layer.encode(daily.low)
                let highPos = layer.encode(daily.high)
                let arcSteps = stride(from: 0, through: 12, by: 1).map { i in
                    let p = lowPos + (highPos - lowPos) * (Double(i) / 12.0)
                    return color(for: .temperature, position: p)
                }
                return Self(
                    valueText: "\(Int(celsius.rounded()))°",
                    subtitleLeft: "\(Int(daily.low.rounded()))",
                    subtitleRight: "\(Int(daily.high.rounded()))",
                    subtitleLeftColor: color(for: .temperature, position: lowPos),
                    subtitleRightColor: color(for: .temperature, position: highPos),
                    unitText: nil,
                    markerFraction: frac,
                    arcColors: arcSteps,
                    ringColor: currentColor
                )
            }
            // No daily low–high available: show a clean full-ring badge colored to the
            // current temperature (matching Apple Weather's compact map city pins).
            return Self(
                valueText: "\(Int(celsius.rounded()))°",
                subtitleLeft: nil,
                subtitleRight: nil,
                subtitleLeftColor: currentColor,
                subtitleRightColor: currentColor,
                unitText: nil,
                markerFraction: nil,
                arcColors: [currentColor],
                ringColor: currentColor
            )

        case .wind:
            let kmh: Double
            if let sample {
                kmh = hypot(sample.east, sample.north)
            } else if let position {
                kmh = layer.value(at: position)
            } else {
                return nil
            }
            let mph = kmh / 1.609344
            let frac = min(1.0, max(0.0, mph / 70.0))
            let arcSteps = stride(from: 0, through: 8, by: 1).map { i in
                color(for: .wind, position: Double(i) / 8.0)
            }
            let currentColor = color(for: .wind, position: frac)
            return Self(
                valueText: "\(Int(mph.rounded()))",
                subtitleLeft: nil,
                subtitleRight: nil,
                subtitleLeftColor: .white,
                subtitleRightColor: .white,
                unitText: "mph",
                markerFraction: frac,
                arcColors: arcSteps,
                ringColor: currentColor
            )

        case .precipitation:
            if radar, let position {
                let dbz = 5.0 + 50.0 * position
                let label = dbz < 6.5 ? "0" : "\(Int(dbz.rounded()))"
                let arcSteps = stride(from: 0, through: 10, by: 1).map { i in
                    color(for: .precipitation, position: Double(i) / 10.0, radar: true)
                }
                let currentColor = color(for: .precipitation, position: position, radar: true)
                return Self(
                    valueText: label,
                    subtitleLeft: nil,
                    subtitleRight: nil,
                    subtitleLeftColor: .white,
                    subtitleRightColor: .white,
                    unitText: "dBZ",
                    markerFraction: min(1.0, max(0.0, position)),
                    arcColors: arcSteps,
                    ringColor: currentColor
                )
            }
            let mmh: Double
            if let sample {
                mmh = sample.precipitation
            } else if let position {
                mmh = layer.value(at: position)
            } else {
                return nil
            }
            let pos = layer.encode(mmh)
            let label = mmh < 0.05 ? "0" : (mmh < 10 ? String(format: "%.1f", mmh) : "\(Int(mmh.rounded()))")
            let arcSteps = stride(from: 0, through: 10, by: 1).map { i in
                color(for: .precipitation, position: Double(i) / 10.0, radar: false)
            }
            let currentColor = color(for: .precipitation, position: pos, radar: false)
            return Self(
                valueText: label,
                subtitleLeft: nil,
                subtitleRight: nil,
                subtitleLeftColor: .white,
                subtitleRightColor: .white,
                unitText: "mm",
                markerFraction: min(1.0, max(0.0, pos)),
                arcColors: arcSteps,
                ringColor: currentColor
            )

        case .daylight:
            return nil
        }
    }
}

/// Crisp circular balloon with a subtle narrow bottom pointer matching Apple Weather's selected pin.
private struct WeatherPinBubbleShape: Shape {
    let tailHeight: CGFloat

    func path(in rect: CGRect) -> Path {
        let diameter = min(rect.width, rect.height - tailHeight)
        let r = diameter / 2
        let center = CGPoint(x: rect.midX, y: r)
        let tipY = diameter + tailHeight

        // Narrower tangent join (74°..106°) keeps the circular body crisp and round.
        let rightDeg = 74.0
        let leftDeg = 106.0
        let rightRad = rightDeg * .pi / 180
        let leftRad = leftDeg * .pi / 180
        let rightJoin = CGPoint(x: center.x + r * cos(rightRad), y: center.y + r * sin(rightRad))
        let leftJoin = CGPoint(x: center.x + r * cos(leftRad), y: center.y + r * sin(leftRad))

        var path = Path()
        path.addArc(center: center, radius: r,
                    startAngle: .degrees(leftDeg), endAngle: .degrees(rightDeg),
                    clockwise: false)
        path.addQuadCurve(
            to: CGPoint(x: center.x, y: tipY),
            control: CGPoint(x: center.x + (rightJoin.x - center.x) * 0.35, y: tipY - tailHeight * 0.45)
        )
        path.addQuadCurve(
            to: leftJoin,
            control: CGPoint(x: center.x + (leftJoin.x - center.x) * 0.35, y: tipY - tailHeight * 0.45)
        )
        path.closeSubpath()
        return path
    }
}

/// Apple Weather–style map city pin:
/// - Selected city gets a generous `34 pt` teardrop gauge pin (smooth conic gradient arc or clean ring).
/// - Secondary visible cities get a crisp `22 pt` circular ringed badge (`12°`) like iOS Apple Weather.
struct GlobeWeatherGaugePin: View {
    let name: String
    let data: GlobeCityPinData
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if selected {
                selectedPin
            } else {
                compactPin
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(data.valueText)")
    }

    private var selectedPin: some View {
        let diameter: CGFloat = 34
        let tail: CGFloat = 4.5
        let bubbleH = diameter + tail
        let dotSize: CGFloat = 4.5
        let hasSubtitle = (data.subtitleLeft != nil && data.subtitleRight != nil) || data.unitText != nil

        return VStack(spacing: 1.5) {
            ZStack {
                WeatherPinBubbleShape(tailHeight: tail)
                    .fill(Color(white: 0.11).opacity(0.96))
                    .overlay {
                        WeatherPinBubbleShape(tailHeight: tail)
                            .stroke(.white.opacity(0.16), lineWidth: 0.6)
                    }
                    .shadow(color: .black.opacity(0.55), radius: 3, y: 1.5)

                ringOrGauge(diameter: diameter, lineWidth: 2.3)
                    .frame(width: diameter, height: diameter)
                    .offset(y: -tail / 2)

                VStack(spacing: -0.5) {
                    Text(data.valueText)
                        .font(.system(size: hasSubtitle ? 10.5 : 11.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)

                    if let left = data.subtitleLeft, let right = data.subtitleRight {
                        HStack(spacing: 3) {
                            Text(left).foregroundStyle(data.subtitleLeftColor)
                            Text(right).foregroundStyle(data.subtitleRightColor)
                        }
                        .font(.system(size: 6.5, weight: .bold, design: .rounded).monospacedDigit())
                        .lineLimit(1)
                    } else if let unit = data.unitText {
                        Text(unit)
                            .font(.system(size: 6.2, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: diameter - 10)
                .offset(y: -tail / 2 + (hasSubtitle ? 1.0 : 0))
            }
            .frame(width: diameter, height: bubbleH)

            Circle()
                .fill(Color(white: 0.12))
                .overlay { Circle().strokeBorder(.white.opacity(0.85), lineWidth: 0.75) }
                .frame(width: dotSize, height: dotSize)

            Text(name)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.95), radius: 1.8)
                .shadow(color: .black.opacity(0.95), radius: 0.7)
                .lineLimit(1)
        }
        // Align the anchor dot with the exact geographic coordinate.
        .offset(y: -(bubbleH / 2 - 4.5))
    }

    private var compactPin: some View {
        let diameter: CGFloat = 22
        return VStack(spacing: 1.5) {
            ZStack {
                Circle()
                    .fill(Color(white: 0.11).opacity(0.92))
                    .overlay {
                        Circle()
                            .strokeBorder(data.ringColor.opacity(0.92), lineWidth: 1.75)
                    }
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)

                Text(data.valueText)
                    .font(.system(size: 8.5, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 2.5)
            }
            .frame(width: diameter, height: diameter)

            Text(name)
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.95), radius: 1.6)
                .shadow(color: .black.opacity(0.95), radius: 0.6)
                .lineLimit(1)
        }
        .offset(y: 4)
    }

    private func ringOrGauge(diameter: CGFloat, lineWidth: CGFloat) -> some View {
        Canvas { context, size in
            let inset: CGFloat = 2.2
            let r = min(size.width, size.height) / 2 - inset - lineWidth / 2
            let center = CGPoint(x: size.width / 2, y: size.height / 2)

            guard let markerFraction = data.markerFraction else {
                // Clean continuous 360° ring colored to the current reading.
                var ring = Path()
                ring.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                context.stroke(ring, with: .color(data.ringColor), style: StrokeStyle(lineWidth: lineWidth))
                return
            }

            // Smooth single-stroke 260° open-bottom arc using a continuous conic gradient (zero banding).
            let startDeg = 140.0
            let sweepDeg = 260.0
            let sweepFrac = sweepDeg / 360.0
            var arc = Path()
            arc.addArc(center: center, radius: r,
                       startAngle: .degrees(startDeg),
                       endAngle: .degrees(startDeg + sweepDeg),
                       clockwise: false)

            let colors = data.arcColors.isEmpty ? [data.ringColor] : data.arcColors
            let stops: [Gradient.Stop] = colors.enumerated().map { idx, color in
                let f = colors.count > 1 ? Double(idx) / Double(colors.count - 1) : 0.0
                return Gradient.Stop(color: color, location: f * sweepFrac)
            }
            context.stroke(
                arc,
                with: .conicGradient(Gradient(stops: stops), center: center, angle: .degrees(startDeg)),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
            )

            // Current-value indicator dot with dark cutout collar.
            let markerDeg = startDeg + sweepDeg * markerFraction
            let mRad = markerDeg * .pi / 180
            let pt = CGPoint(x: center.x + r * cos(mRad), y: center.y + r * sin(mRad))
            let collarR = lineWidth * 0.95
            let dotR = lineWidth * 0.56
            context.fill(
                Path(ellipseIn: CGRect(x: pt.x - collarR, y: pt.y - collarR, width: collarR * 2, height: collarR * 2)),
                with: .color(Color(white: 0.11))
            )
            context.fill(
                Path(ellipseIn: CGRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2)),
                with: .color(data.ringColor)
            )
        }
    }
}
