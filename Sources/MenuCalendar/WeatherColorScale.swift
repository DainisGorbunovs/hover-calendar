import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

/// Colour ramps for the globe's weather overlays, backed by `hover-core` (Rust).
/// Regenerate / inspect cached Apple Weather scales with `just colour-scales`.
enum WeatherColorScale {
    struct Stop {
        let value: Double
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8

        init(value: Double, r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            self.value = value
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        init(ffi: FfiColorStop) {
            value = ffi.value
            r = ffi.r
            g = ffi.g
            b = ffi.b
            a = ffi.a
        }

        var ffi: FfiColorStop {
            FfiColorStop(value: value, r: r, g: g, b: b, a: a)
        }
    }

    static let temperature: [Stop] = weatherColorStops(layer: .temperature, radar: false).map(Stop.init(ffi:))
    static let precipitation: [Stop] = weatherColorStops(layer: .precipitation, radar: false).map(Stop.init(ffi:))
    static let precipitationRadar: [Stop] = weatherColorStops(layer: .precipitation, radar: true).map(Stop.init(ffi:))
    static let wind: [Stop] = weatherColorStops(layer: .wind, radar: false).map(Stop.init(ffi:))

    static func color(in stops: [Stop], at value: Double) -> (r: Double, g: Double, b: Double, a: Double) {
        let c = weatherSampleColor(stops: stops.map(\.ffi), value: value)
        return (c.r, c.g, c.b, c.a)
    }

    static func rampTextureRGBA8(width: Int = 256) -> Data {
        weatherBuildColorRampRgba8(width: UInt32(width))
    }
}
