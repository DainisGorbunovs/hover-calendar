import CoreGraphics
import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

struct GlobeCamera: Equatable {
    var latitude: Double
    var longitude: Double
    var zoom: Double

    static let minimumZoom = 0.78
    static let maximumZoom = 1024.0
    static let overviewZoom = 2.60
    static let cityZoom = 4.50

    var ffi: FfiGlobeCamera {
        FfiGlobeCamera(latitude: latitude, longitude: longitude, zoom: zoom)
    }

    init(latitude: Double, longitude: Double, zoom: Double) {
        self.latitude = latitude
        self.longitude = longitude
        self.zoom = zoom
    }

    init(ffi: FfiGlobeCamera) {
        latitude = ffi.latitude
        longitude = ffi.longitude
        zoom = ffi.zoom
    }

    static func overview(sun: SolarPosition, home: WorldClockLocation? = WorldClockLocation.localOrDefault) -> Self {
        Self(ffi: globeCameraOverview(
            sun: FfiSolarPosition(latitude: sun.latitude, longitude: sun.longitude),
            homeLat: home?.latitude,
            homeLon: home?.longitude
        ))
    }

    func focused(on location: WorldClockLocation) -> Self {
        nearestEquivalent(of: Self(latitude: location.latitude, longitude: location.longitude, zoom: Self.cityZoom))
    }

    func nearestEquivalent(of destination: Self) -> Self {
        Self(ffi: globeCameraNearestEquivalent(current: ffi, destination: destination.ffi))
    }

    func interpolated(to destination: Self, progress: Double) -> Self {
        Self(latitude: latitude + (destination.latitude - latitude) * progress,
             longitude: longitude + (destination.longitude - longitude) * progress,
             zoom: zoom + (destination.zoom - zoom) * progress)
    }

    func orbit(horizontal: Double, vertical: Double) -> Self {
        Self(ffi: globeCameraOrbit(camera: ffi, horizontal: horizontal, vertical: vertical))
    }

    func magnified(by factor: Double, around point: CGPoint? = nil, in size: CGSize = .zero,
                   elastic: Bool = false, maximumZoom: Double = Self.maximumZoom) -> Self {
        Self(ffi: globeCameraMagnified(
            camera: ffi,
            factor: factor,
            point: point.map { FfiPoint2D(x: Double($0.x), y: Double($0.y)) },
            size: FfiSize2D(width: Double(size.width), height: Double(size.height)),
            elastic: elastic,
            maximumZoom: maximumZoom
        ))
    }

    static func radius(in size: CGSize, zoom: Double) -> CGFloat {
        min(size.width, size.height) * 0.46 * zoom
    }

    func project(_ location: WorldClockLocation, in size: CGSize) -> CGPoint? {
        project(latitude: location.latitude, longitude: location.longitude, in: size)
    }

    func project(latitude degrees: Double, longitude meridian: Double, in size: CGSize) -> CGPoint? {
        globeCameraProject(
            camera: ffi,
            latitude: degrees,
            longitude: meridian,
            size: FfiSize2D(width: Double(size.width), height: Double(size.height))
        ).map { CGPoint(x: $0.x, y: $0.y) }
    }

    func unproject(_ point: CGPoint, in size: CGSize) -> (latitude: Double, longitude: Double)? {
        globeCameraUnproject(
            camera: ffi,
            point: FfiPoint2D(x: Double(point.x), y: Double(point.y)),
            size: FfiSize2D(width: Double(size.width), height: Double(size.height))
        ).map { ($0.latitude, $0.longitude) }
    }
}
