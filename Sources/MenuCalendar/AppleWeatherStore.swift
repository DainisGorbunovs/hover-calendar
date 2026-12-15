import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

/// Read-only access to Apple Weather's local SQLite forecast store (`~/Library/Weather/weather-data.db`),
/// implemented via `rusqlite` in `hover-core` (Rust).
enum AppleWeatherStore {
    struct Hour: Sendable {
        let date: Date
        let temperature: Double
        let precipitation: Double
        let windSpeed: Double
        let windDirection: Double
    }

    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Weather/weather-data.db")

    static let matchRadius = 40.0

    static func hours(nearLatitude latitude: Double, longitude: Double,
                      from start: Date = .now.addingTimeInterval(-3600)) -> [Hour]? {
        guard let rows = weatherStoreHours(
            dbPath: url.path,
            latitude: latitude,
            longitude: longitude,
            fromUnix: start.timeIntervalSince1970
        ) else { return nil }
        return rows.map {
            Hour(
                date: Date(timeIntervalSince1970: $0.unixSecs),
                temperature: $0.temperature,
                precipitation: $0.precipitation,
                windSpeed: $0.windSpeed,
                windDirection: $0.windDirection
            )
        }
    }

    static func dailyRange(nearLatitude latitude: Double, longitude: Double,
                           day: Date = .now) -> (low: Double, high: Double)? {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: day)
        guard let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay),
              let range = weatherStoreDailyRange(
                dbPath: url.path,
                latitude: latitude,
                longitude: longitude,
                dayStartUnix: startOfDay.timeIntervalSince1970,
                dayEndUnix: endOfDay.timeIntervalSince1970
              ) else { return nil }
        return (range.low, range.high)
    }
}
