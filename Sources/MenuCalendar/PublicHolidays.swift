import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

enum HolidayRegion: String, CaseIterable, Identifiable {
    case unitedStates = "united-states"
    case englandAndWales = "england-and-wales"
    case scotland
    case northernIreland = "northern-ireland"

    var id: String { rawValue }

    static var localDefault: HolidayRegion {
        Locale.autoupdatingCurrent.region?.identifier == "GB" ? .englandAndWales : .unitedStates
    }

    var title: String {
        switch self {
        case .unitedStates: "U.S. federal holidays"
        case .englandAndWales: "England and Wales"
        case .scotland: "Scotland"
        case .northernIreland: "Northern Ireland"
        }
    }

    var abbreviation: String {
        switch self {
        case .unitedStates: "US"
        case .englandAndWales: "E&W"
        case .scotland: "SCO"
        case .northernIreland: "NI"
        }
    }
}

struct HolidayDay: Hashable, Comparable {
    let year: Int
    let month: Int
    let day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    init(_ date: Date, in calendar: Calendar) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        year = parts.year ?? 0
        month = parts.month ?? 0
        day = parts.day ?? 0
    }

    init?(iso: String) {
        let parts = iso.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        year = parts[0]
        month = parts[1]
        day = parts[2]
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }
}

struct PublicHolidays {
    private static let ukJSON: Data? = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "UKBankHolidays", withExtension: "json") else { return nil }
        return try? Data(contentsOf: url)
    }()

    let calendar: Calendar
    let dates: [HolidayDay: [String]]
    let coveredYears: ClosedRange<Int>?

    init(region: HolidayRegion, days: [Date], timeZone: TimeZone) {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        calendar = local

        if region == .unitedStates {
            let years = Array(Set(days.map { Int32(local.component(.year, from: $0)) }))
            let entries = usFederalHolidaysForYears(years: years)
            dates = Dictionary(uniqueKeysWithValues: entries.map { entry in
                (HolidayDay(year: Int(entry.day.year), month: Int(entry.day.month), day: Int(entry.day.day)), entry.names)
            })
            coveredYears = 1997...Int.max
        } else if let data = Self.ukJSON,
                  let schedule = parseUkBankHolidays(jsonBytes: data, regionId: region.rawValue) {
            dates = Dictionary(uniqueKeysWithValues: schedule.entries.map { entry in
                (HolidayDay(year: Int(entry.day.year), month: Int(entry.day.month), day: Int(entry.day.day)), entry.names)
            })
            if let first = schedule.minYear, let last = schedule.maxYear {
                coveredYears = Int(first)...Int(last)
            } else {
                coveredYears = nil
            }
        } else {
            dates = [:]
            coveredYears = nil
        }
    }

    func names(on date: Date) -> [String] {
        dates[HolidayDay(date, in: calendar)] ?? []
    }
}
