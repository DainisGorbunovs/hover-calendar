import CoreLocation
import Foundation
import HoverCalendarKit
import MapKit
import Metal
import simd

struct LookAroundPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let lat: Double
    let lon: Double

    static let all: [LookAroundPreset] = [
        LookAroundPreset(
            id: "sutton",
            name: "Sutton",
            subtitle: "2019 & 2026",
            lat: 51.360616,
            lon: -0.190938
        ),
        LookAroundPreset(
            id: "fetcham",
            name: "Fetcham",
            subtitle: "Surrey, UK",
            lat: 51.288446,
            lon: -0.323401
        ),
        LookAroundPreset(
            id: "london",
            name: "Piccadilly",
            subtitle: "London",
            lat: 51.510067,
            lon: -0.134625
        ),
        LookAroundPreset(
            id: "nyc",
            name: "Times Sq",
            subtitle: "New York",
            lat: 40.7580,
            lon: -73.9855
        ),
        LookAroundPreset(
            id: "tokyo",
            name: "Shibuya",
            subtitle: "Tokyo",
            lat: 35.6595,
            lon: 139.7004
        ),
        LookAroundPreset(
            id: "paris",
            name: "Triomphe",
            subtitle: "Paris",
            lat: 48.8738,
            lon: 2.2950
        ),
    ]
}

struct LookAroundFaceCal: Hashable {
    let index: UInt32
    let fovSDeg: Double
    let fovHDeg: Double
    let cyDeg: Double
    let yawDeg: Double
    let pitchDeg: Double
    let rollDeg: Double

    init(_ ffi: FfiMuninFaceCalibration) {
        self.index = ffi.index
        self.fovSDeg = ffi.fovSDeg
        self.fovHDeg = ffi.fovHDeg
        self.cyDeg = ffi.cyDeg
        self.yawDeg = ffi.yawDeg
        self.pitchDeg = ffi.pitchDeg
        self.rollDeg = ffi.rollDeg
    }
}

struct LookAroundStop: Identifiable, Hashable {
    var id: UInt64 { imdataId }

    let imdataId: UInt64
    let buildId: UInt64
    let timestampMs: UInt64
    let capturedIso: String
    let tileZ: UInt32
    let tileX: UInt32
    let tileY: UInt32
    let lat: Double
    let lon: Double
    let headingDeg: Double
    let pitchDeg: Double
    let rollDeg: Double
    let enuToRig: [Float]
    let minLod: UInt32
    let maxLod: UInt32
    let faces: [LookAroundFaceCal]
    let hasLocalImagery: Bool

    init(_ ffi: FfiMuninStop) {
        self.imdataId = ffi.imdataId
        self.buildId = ffi.buildId
        self.timestampMs = ffi.timestampMs
        self.capturedIso = ffi.capturedIso
        self.tileZ = ffi.tileZ
        self.tileX = ffi.tileX
        self.tileY = ffi.tileY
        self.lat = ffi.lat
        self.lon = ffi.lon
        self.headingDeg = ffi.headingDeg
        self.pitchDeg = ffi.pitchDeg
        self.rollDeg = ffi.rollDeg
        self.enuToRig = ffi.enuToRig
        self.minLod = ffi.minLod
        self.maxLod = ffi.maxLod
        self.faces = ffi.faces.map(LookAroundFaceCal.init)
        self.hasLocalImagery = ffi.hasLocalImagery
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var tileKey: String {
        "\(tileZ)/\(tileX)/\(tileY)"
    }

    var captureDate: Date {
        Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
    }

    /// Grouping key for Time Travel eras (e.g. `"2026-04"`, `"2019-08"`).
    var eraKey: String {
        if capturedIso.count >= 7 {
            return String(capturedIso.prefix(7))
        }
        return "unknown"
    }

    var captureYear: Int {
        if capturedIso.count >= 4, let y = Int(capturedIso.prefix(4)) {
            return y
        }
        return 0
    }

    var shortDateLabel: String {
        Self.monthYearFormatter.string(from: captureDate)
    }

    var fullDateLabel: String {
        Self.fullDateFormatter.string(from: captureDate)
    }

    private static let monthYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "MMM yyyy"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "d MMM yyyy"
        return f
    }()
}

struct LookAroundCamera: Equatable {
    /// True-North compass heading in degrees `[0, 360)`.
    var headingDeg: Double = 82.0
    /// Vertical pitch in degrees `[-82, +82]` (positive = looking up).
    var pitchDeg: Double = 1.0
    /// Diagonal field of view in degrees `[30, 104]` so resizing/toggling the sidebar keeps
    /// natural 35mm-like optical proportions with zero wide-window corner stretching.
    var fovDeg: Double = 78.0

    mutating func normalize() {
        headingDeg = headingDeg.truncatingRemainder(dividingBy: 360.0)
        if headingDeg < 0 { headingDeg += 360.0 }
        pitchDeg = min(max(pitchDeg, -82.0), 82.0)
        fovDeg = min(max(fovDeg, 30.0), 104.0)
    }

    var compassCardinal: String {
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let idx = Int(((headingDeg + 22.5).truncatingRemainder(dividingBy: 360.0)) / 45.0)
        return dirs[max(0, min(dirs.count - 1, idx))]
    }
}

struct TimeTravelEra: Identifiable, Hashable {
    var id: String { eraKey }
    let eraKey: String
    let label: String
    let year: Int
    let stop: LookAroundStop
    let distanceMeters: Double
}

struct NearbyStepTarget: Identifiable {
    var id: UInt64 { stop.imdataId }
    let stop: LookAroundStop
    let distanceMeters: Double
    let bearingDeg: Double
    let angleDiffDeg: Double
}

/// 3D road-surface hover/click target computed from the cursor ray + MCP4 ground depth + nearby stops.
struct WalkHoverTarget: Equatable {
    /// Snapped capture stop to walk to (nil if clicking past the edge of the loaded tile).
    let stop: LookAroundStop?
    /// Target WGS-84 coordinate on the road.
    let lat: Double
    let lon: Double
    /// 3D ENU point `(east, north, up)` lying directly on the cursor ray (`ray * t`) so the
    /// rendered perspective road disc stays pixel-locked underneath the mouse pointer.
    let enuOffset: SIMD3<Float>
    /// Horizontal distance to the cursor's road hit point (meters), used to size the 3D disc.
    let hitDistanceMeters: Double
    /// Actual walking distance to the destination capture stop (meters).
    let distanceMeters: Double
    /// Compass bearing from current stop toward target in degrees.
    let bearingDeg: Double
}

/// Pre-indexed MapKit render bucket for one `z=17` Look Around tile so drawing 50,000+ stops
/// across dozens of tiles stays `< 2 ms` via O(1) tile frustum culling and zoom-adaptive striding.
struct LookAroundTileBucket {
    struct Dot {
        let mapPoint: MKMapPoint
        let year: Int
        let hasLocalImagery: Bool
    }

    let tileKey: String
    let bounds: MKMapRect
    let dots: [Dot]

    init(tileKey: String, stops: [LookAroundStop]) {
        self.tileKey = tileKey
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        var dots: [Dot] = []
        dots.reserveCapacity(stops.count)
        for s in stops {
            let mp = MKMapPoint(s.coordinate)
            if mp.x < minX { minX = mp.x }
            if mp.y < minY { minY = mp.y }
            if mp.x > maxX { maxX = mp.x }
            if mp.y > maxY { maxY = mp.y }
            dots.append(Dot(mapPoint: mp, year: s.captureYear, hasLocalImagery: s.hasLocalImagery))
        }
        self.dots = dots
        if dots.isEmpty {
            self.bounds = .null
        } else {
            self.bounds = MKMapRect(
                x: minX,
                y: minY,
                width: max(maxX - minX, 1.0),
                height: max(maxY - minY, 1.0)
            )
        }
    }
}

final class LoadedPanoSlot {
    let stop: LookAroundStop
    var lod: UInt32
    var textures: [MTLTexture?]
    var fromCache: Bool

    init(stop: LookAroundStop, lod: UInt32, textures: [MTLTexture?], fromCache: Bool) {
        self.stop = stop
        self.lod = lod
        self.textures = textures
        self.fromCache = fromCache
    }
}
