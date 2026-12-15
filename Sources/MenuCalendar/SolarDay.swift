import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

struct SolarDay {
    let interval: DateInterval
    let sunrise: Date?
    let sunset: Date?
    let daylight: [DateInterval]

    init?(at date: Date, in city: WorldClockLocation) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = city.timeZone
        guard let interval = calendar.dateInterval(of: .day, for: date) else { return nil }

        let computed = solarDayCompute(
            intervalStartUnix: interval.start.timeIntervalSince1970,
            intervalEndUnix: interval.end.timeIntervalSince1970,
            latitude: city.latitude,
            longitude: city.longitude
        )
        self.interval = interval
        sunrise = computed.sunriseUnix.map { Date(timeIntervalSince1970: $0) }
        sunset = computed.sunsetUnix.map { Date(timeIntervalSince1970: $0) }
        daylight = computed.daylight.map {
            DateInterval(
                start: Date(timeIntervalSince1970: $0.startUnix),
                end: Date(timeIntervalSince1970: $0.endUnix)
            )
        }
    }

    func fraction(at date: Date) -> Double {
        min(1, max(0, date.timeIntervalSince(interval.start) / interval.duration))
    }
}
