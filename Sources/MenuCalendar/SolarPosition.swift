import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

struct SolarPosition {
    // Apparent upper limb at the horizon, including standard refraction.
    static let sunriseElevation = -50.0 / 60.0

    let latitude: Double
    let longitude: Double

    init(at date: Date) {
        let pos = solarPositionAt(unixSecs: date.timeIntervalSince1970)
        latitude = pos.latitude
        longitude = pos.longitude
    }

    func elevation(at location: WorldClockLocation) -> Double {
        solarElevation(
            sun: FfiSolarPosition(latitude: latitude, longitude: longitude),
            observerLat: location.latitude,
            observerLon: location.longitude
        )
    }
}
