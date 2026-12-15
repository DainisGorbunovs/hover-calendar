import SwiftUI

struct GlobeSolarBadge: View, Equatable {
    let city: WorldClockLocation
    let instant: Date

    private let amber = Color(red: 1, green: 0.76, blue: 0.44)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.city == rhs.city && lhs.instant == rhs.instant
    }

    var body: some View {
        let elevation = SolarPosition(at: instant).elevation(at: city)
        let sunUp = elevation >= SolarPosition.sunriseElevation
        let twilight = !sunUp && elevation >= -6
        let light = sunUp ? "Daylight" : twilight ? "Twilight" : "Night"
        let day = SolarDay(at: instant, in: city)
        let times = [day?.sunrise, day?.sunset]
            .compactMap { $0.map { city.localTime(at: $0) } }
            .joined(separator: "–")
        let accessibility = [
            city.name,
            light,
            day?.sunrise.map { "Sunrise \(city.localTime(at: $0))" },
            day?.sunset.map { "Sunset \(city.localTime(at: $0))" }
        ].compactMap { $0 }.joined(separator: ", ")
        let shape = RoundedRectangle(cornerRadius: 6)

        return VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                Text(city.name)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)

                Image(systemName: sunUp ? "sun.max.fill" : twilight ? "sun.horizon" : "moon.stars")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(sunUp || twilight ? amber : Color.white.opacity(0.68))

                if !times.isEmpty {
                    Text(times)
                        .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                }
            }

            if let day {
                dayStrip(day)
            }
        }
        .foregroundStyle(.white)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 6)
        .padding(.vertical, 3.5)
        .background(Color(white: 0.08).opacity(0.74), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibility)
    }

    private func dayStrip(_ day: SolarDay) -> some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 4)
            let marker = day.fraction(at: instant) * width

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.22))
                    .frame(width: width, height: 1.75)

                ForEach(day.daylight, id: \.start) { interval in
                    let start = day.fraction(at: interval.start)
                    let end = day.fraction(at: interval.end)

                    Capsule()
                        .fill(amber.opacity(0.9))
                        .frame(width: (end - start) * width, height: 1.75)
                        .offset(x: start * width)
                }

                Circle()
                    .fill(.white)
                    .shadow(color: amber.opacity(0.65), radius: 1.5)
                    .frame(width: 4, height: 4)
                    .offset(x: marker - 2)
            }
            .padding(.leading, 2)
            .frame(height: geometry.size.height)
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}
