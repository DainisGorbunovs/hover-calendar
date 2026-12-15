import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

struct GlobeFlight {
    let duration: TimeInterval
    private let inner: FfiGlobeFlight

    init(from departure: GlobeCamera, to arrival: GlobeCamera) {
        let flight = FfiGlobeFlight(departure: departure.ffi, arrival: arrival.ffi)
        inner = flight
        duration = flight.duration()
    }

    func frame(at elapsed: TimeInterval) -> GlobeCamera {
        GlobeCamera(ffi: inner.frame(elapsed: elapsed))
    }
}
