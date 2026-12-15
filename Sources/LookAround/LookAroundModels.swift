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

/// 3D surface hover/click target computed from the cursor ray + decoded MCP4 3D triangle mesh
/// (falling back to the horizontal ground plane while the mesh loads) + nearby capture stops.
struct WalkHoverTarget: Equatable {
    /// Snapped capture stop to walk to (nil if clicking past the edge of the loaded tile).
    let stop: LookAroundStop?
    /// Target WGS-84 coordinate on the road/surface.
    let lat: Double
    let lon: Double
    /// 3D ENU point `(east, north, up)` lying directly on the cursor ray (`ray * t`) so the
    /// rendered perspective disc stays pixel-locked underneath the mouse pointer.
    let enuOffset: SIMD3<Float>
    /// Outward-facing unit surface normal in ENU `(east, north, up)` at the hit point.
    let normalEnu: SIMD3<Float>
    /// True when the ray hit a walkable horizontal/sloped ground surface (vs a vertical building facade).
    let isGroundLike: Bool
    /// 3D range to the cursor's hit point (meters), used to size the disc & show laser distance.
    let hitDistanceMeters: Double
    /// Actual walking distance to the destination capture stop (meters).
    let distanceMeters: Double
    /// Compass bearing from current stop toward target in degrees.
    let bearingDeg: Double
}

/// Decoded 6-face Apple Look Around `MCP4` `CHNK` Edgebreaker 3D triangle mesh in local ENU meters.
final class LookAroundDepthMesh {
    struct RayHit {
        let pointEnu: SIMD3<Double>
        let normalEnu: SIMD3<Double>
        let distanceMeters: Double
        let faceId: UInt32
        var isGroundLike: Bool { normalEnu.z > 0.60 }
    }

    private struct FaceChunk {
        let faceId: UInt32
        let minBound: SIMD3<Double>
        let maxBound: SIMD3<Double>
        let triStart: Int
        let triCount: Int
    }

    let panoId: UInt64
    let vertexCount: Int
    let triangleCount: Int
    /// Metric ENU positions `(east, north, up)` in meters relative to camera origin.
    let positions: [SIMD3<Float>]
    /// Flat triangle vertex indices (`3 * triangleCount`), filtered to real world geometry (< 340m).
    let worldTriIndices: [UInt32]
    /// Full triangle vertex indices including sky dome (`3 * triangleCount`).
    let allIndices: [UInt32]
    let vertexFaceIds: [UInt32]

    private let chunks: [FaceChunk]

    init(ffi: FfiMuninMesh) {
        self.panoId = ffi.panoId
        let nVerts = Int(ffi.vertexCount)
        self.vertexCount = nVerts
        self.triangleCount = Int(ffi.triangleCount)
        self.allIndices = ffi.indices
        self.vertexFaceIds = ffi.vertexFaceIds

        var verts: [SIMD3<Float>] = []
        verts.reserveCapacity(nVerts)
        let raw = ffi.positionsEnu
        var i = 0
        while i + 2 < raw.count {
            verts.append(SIMD3<Float>(raw[i], raw[i + 1], raw[i + 2]))
            i += 3
        }
        self.positions = verts

        // Group non-sky triangles (< 340m) by cubemap face with tight per-face 3D AABBs
        // so raycasting only tests the 1-2 faces along the cursor ray (< 0.15ms per move).
        var buckets: [[UInt32]] = Array(repeating: [], count: 6)
        var mins = Array(repeating: SIMD3<Double>(repeating: .greatestFiniteMagnitude), count: 6)
        var maxs = Array(repeating: SIMD3<Double>(repeating: -.greatestFiniteMagnitude), count: 6)

        let maxWorldRangeSq: Float = 340.0 * 340.0
        var t = 0
        while t + 2 < ffi.indices.count {
            let i0 = Int(ffi.indices[t])
            let i1 = Int(ffi.indices[t + 1])
            let i2 = Int(ffi.indices[t + 2])
            t += 3
            guard i0 < verts.count, i1 < verts.count, i2 < verts.count else { continue }
            let p0 = verts[i0]
            let p1 = verts[i1]
            let p2 = verts[i2]
            if simd_length_squared(p0) > maxWorldRangeSq
                || simd_length_squared(p1) > maxWorldRangeSq
                || simd_length_squared(p2) > maxWorldRangeSq
            {
                continue
            }
            let fid = min(Int(i0 < ffi.vertexFaceIds.count ? ffi.vertexFaceIds[i0] : 0), 5)
            buckets[fid].append(UInt32(i0))
            buckets[fid].append(UInt32(i1))
            buckets[fid].append(UInt32(i2))
            for p in [p0, p1, p2] {
                let d = SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z))
                mins[fid] = simd_min(mins[fid], d)
                maxs[fid] = simd_max(maxs[fid], d)
            }
        }

        var flatWorld: [UInt32] = []
        flatWorld.reserveCapacity(ffi.indices.count)
        var builtChunks: [FaceChunk] = []
        for fid in 0..<6 {
            let b = buckets[fid]
            guard !b.isEmpty else { continue }
            let start = flatWorld.count
            flatWorld.append(contentsOf: b)
            builtChunks.append(
                FaceChunk(
                    faceId: UInt32(fid),
                    minBound: mins[fid],
                    maxBound: maxs[fid],
                    triStart: start,
                    triCount: b.count / 3
                )
            )
        }
        self.worldTriIndices = flatWorld
        self.chunks = builtChunks
    }

    private static func rayHitsAabb(
        dir: SIMD3<Double>,
        invDir: SIMD3<Double>,
        minB: SIMD3<Double>,
        maxB: SIMD3<Double>,
        maxT: Double
    ) -> Bool {
        let tx1 = minB.x * invDir.x
        let tx2 = maxB.x * invDir.x
        var tmin = min(tx1, tx2)
        var tmax = max(tx1, tx2)

        let ty1 = minB.y * invDir.y
        let ty2 = maxB.y * invDir.y
        tmin = max(tmin, min(ty1, ty2))
        tmax = min(tmax, max(ty1, ty2))

        let tz1 = minB.z * invDir.z
        let tz2 = maxB.z * invDir.z
        tmin = max(tmin, min(tz1, tz2))
        tmax = min(tmax, max(tz1, tz2))

        return tmax >= max(0.0, tmin) && tmin <= maxT
    }

    /// Intersect a unit world-ENU ray starting at the camera origin `(0, 0, 0)` against the
    /// decoded 3D triangle mesh using Möller-Trumbore.
    func raycast(dirEnu: SIMD3<Double>, minDistance: Double = 0.8, maxDistance: Double = 320.0) -> RayHit? {
        let dir = simd_normalize(dirEnu)
        let invDir = SIMD3<Double>(
            abs(dir.x) > 1e-9 ? 1.0 / dir.x : (dir.x >= 0 ? 1e12 : -1e12),
            abs(dir.y) > 1e-9 ? 1.0 / dir.y : (dir.y >= 0 ? 1e12 : -1e12),
            abs(dir.z) > 1e-9 ? 1.0 / dir.z : (dir.z >= 0 ? 1e12 : -1e12)
        )

        var bestT = maxDistance
        var bestNormal = SIMD3<Double>(0, 0, 1)
        var bestFace: UInt32 = 0
        var hit = false

        for chunk in chunks {
            guard Self.rayHitsAabb(
                dir: dir,
                invDir: invDir,
                minB: chunk.minBound,
                maxB: chunk.maxBound,
                maxT: bestT
            ) else { continue }

            let end = chunk.triStart + chunk.triCount * 3
            var idx = chunk.triStart
            while idx < end {
                let p0f = positions[Int(worldTriIndices[idx])]
                let p1f = positions[Int(worldTriIndices[idx + 1])]
                let p2f = positions[Int(worldTriIndices[idx + 2])]
                idx += 3

                let v0 = SIMD3<Double>(Double(p0f.x), Double(p0f.y), Double(p0f.z))
                let v1 = SIMD3<Double>(Double(p1f.x), Double(p1f.y), Double(p1f.z))
                let v2 = SIMD3<Double>(Double(p2f.x), Double(p2f.y), Double(p2f.z))

                let e1 = v1 - v0
                let e2 = v2 - v0
                let pvec = simd_cross(dir, e2)
                let det = simd_dot(e1, pvec)
                if abs(det) < 1e-8 { continue }
                let invDet = 1.0 / det

                let tvec = -v0 // origin is (0, 0, 0)
                let u = simd_dot(tvec, pvec) * invDet
                if u < 0.0 || u > 1.0 { continue }

                let qvec = simd_cross(tvec, e1)
                let v = simd_dot(dir, qvec) * invDet
                if v < 0.0 || (u + v) > 1.0 { continue }

                let t = simd_dot(e2, qvec) * invDet
                if t > minDistance && t < bestT {
                    bestT = t
                    var n = simd_cross(e1, e2)
                    let nLen = simd_length(n)
                    if nLen > 1e-9 {
                        n /= nLen
                        if simd_dot(n, dir) > 0 { n = -n }
                    } else {
                        n = -dir
                    }
                    bestNormal = n
                    bestFace = chunk.faceId
                    hit = true
                }
            }
        }

        guard hit else { return nil }
        return RayHit(
            pointEnu: dir * bestT,
            normalEnu: bestNormal,
            distanceMeters: bestT,
            faceId: bestFace
        )
    }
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
