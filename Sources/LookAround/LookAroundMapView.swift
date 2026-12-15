import AppKit
import CoreLocation
import HoverCalendarKit
import MapKit
import QuartzCore
import SwiftUI

enum LookAroundMapStyle: String, CaseIterable, Identifiable {
    case hybrid = "Hybrid"
    case satellite = "Satellite"
    case standard = "Map"

    var id: String { rawValue }

    var mkMapType: MKMapType {
        switch self {
        case .hybrid: return .hybrid
        case .satellite: return .satellite
        case .standard: return .standard
        }
    }
}

/// Static coverage dot overlay — redrawn ONLY when tiles/stops change (0 CPU cost during 360° pan!).
final class LookAroundStopsOverlay: NSObject, MKOverlay {
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect

    init(center: CLLocationCoordinate2D) {
        self.coordinate = center
        self.boundingMapRect = MKMapRect.world
        super.init()
    }
}

final class LookAroundStopsOverlayRenderer: MKOverlayRenderer {
    private let stateLock = NSLock()
    private var buckets: [LookAroundTileBucket] = []
    private var comparisonStop: LookAroundStop?

    func update(buckets: [LookAroundTileBucket], comparisonStop: LookAroundStop?) {
        stateLock.lock()
        self.buckets = buckets
        self.comparisonStop = comparisonStop
        stateLock.unlock()
    }

    static func color(forYear year: Int) -> NSColor {
        switch year {
        case 2025...: return NSColor(calibratedRed: 0.22, green: 0.85, blue: 0.98, alpha: 0.92)
        case 2023...2024: return NSColor(calibratedRed: 0.32, green: 0.90, blue: 0.58, alpha: 0.92)
        case 2021...2022: return NSColor(calibratedRed: 0.68, green: 0.56, blue: 0.98, alpha: 0.92)
        case 2019...2020: return NSColor(calibratedRed: 0.99, green: 0.68, blue: 0.24, alpha: 0.92)
        default: return NSColor(calibratedRed: 0.78, green: 0.82, blue: 0.90, alpha: 0.85)
        }
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        stateLock.lock()
        let snapshotBuckets = buckets
        let snapshotComp = comparisonStop
        stateLock.unlock()

        let invScale = 1.0 / max(zoomScale, 1e-6)
        // Zoom-adaptive dot size & stride so street-level stops stay crisp AND zoomed-out
        // discovered neighborhoods / overview probes pop clearly on satellite imagery.
        let screenRadius: CGFloat
        let stride: Int
        if zoomScale >= 0.04 {
            screenRadius = 3.5
            stride = 1
        } else if zoomScale >= 0.015 {
            screenRadius = 2.9
            stride = 2
        } else if zoomScale >= 0.005 {
            screenRadius = 2.7
            stride = 4
        } else {
            screenRadius = 2.8
            stride = 8
        }
        let dotRadius = screenRadius * invScale
        let ringWidth = max(1.25 * invScale, 0.25)
        let padRect = mapRect.insetBy(dx: -dotRadius * 4, dy: -dotRadius * 4)

        for bucket in snapshotBuckets {
            guard bucket.bounds.intersects(padRect) else { continue }
            let dots = bucket.dots
            var i = 0
            while i < dots.count {
                let d = dots[i]
                i += stride
                guard padRect.contains(d.mapPoint) else { continue }
                let pt = point(for: d.mapPoint)
                let rect = CGRect(
                    x: pt.x - dotRadius,
                    y: pt.y - dotRadius,
                    width: dotRadius * 2,
                    height: dotRadius * 2
                )
                context.setFillColor(Self.color(forYear: d.year).cgColor)
                context.fillEllipse(in: rect)

                if d.hasLocalImagery && zoomScale >= 0.025 {
                    context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
                    context.setLineWidth(ringWidth)
                    context.strokeEllipse(in: rect.insetBy(dx: -ringWidth * 0.6, dy: -ringWidth * 0.6))
                }
            }
        }

        if let comp = snapshotComp {
            let pt = point(for: MKMapPoint(comp.coordinate))
            let r = dotRadius * 1.9
            let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            context.setFillColor(NSColor.systemOrange.cgColor)
            context.fillEllipse(in: rect)
            context.setStrokeColor(NSColor.white.cgColor)
            context.setLineWidth(ringWidth * 1.3)
            context.strokeEllipse(in: rect)
        }
    }
}

/// Lightweight GPU-rotated camera FOV cone + active stop pin annotation (0.01ms rotation,
/// never triggers CoreGraphics redraws of the coverage dots).
final class LookAroundCameraAnnotation: NSObject, MKAnnotation {
    dynamic var coordinate: CLLocationCoordinate2D

    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
}

final class LookAroundCameraAnnotationView: MKAnnotationView {
    private let coneLayer = CAShapeLayer()
    private let pinLayer = CAShapeLayer()
    private var lastHeadingDeg: Double = 0
    private var lastFovDeg: Double = -1

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        let fov = lastFovDeg > 0 ? lastFovDeg : 78
        lastFovDeg = -1
        updateCone(headingDeg: lastHeadingDeg, fovDeg: fov)
    }

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = NSRect(x: 0, y: 0, width: 96, height: 96)
        wantsLayer = true
        layer?.masksToBounds = false
        canShowCallout = false

        coneLayer.bounds = CGRect(x: 0, y: 0, width: 96, height: 96)
        coneLayer.position = CGPoint(x: 48, y: 48)
        coneLayer.fillColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 1.0, alpha: 0.34).cgColor
        coneLayer.strokeColor = NSColor(calibratedRed: 0.55, green: 0.90, blue: 1.0, alpha: 0.92).cgColor
        coneLayer.lineWidth = 1.4
        layer?.addSublayer(coneLayer)

        let pinRect = CGRect(x: 41, y: 41, width: 14, height: 14)
        pinLayer.path = CGPath(ellipseIn: pinRect, transform: nil)
        pinLayer.fillColor = NSColor(calibratedRed: 0.14, green: 0.55, blue: 1.0, alpha: 1.0).cgColor
        pinLayer.strokeColor = NSColor.white.cgColor
        pinLayer.lineWidth = 2.2
        pinLayer.shadowColor = NSColor.black.cgColor
        pinLayer.shadowOpacity = 0.45
        pinLayer.shadowRadius = 3
        pinLayer.shadowOffset = .zero
        layer?.addSublayer(pinLayer)

        updateCone(headingDeg: 0, fovDeg: 78)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateCone(headingDeg: Double, fovDeg: Double) {
        lastHeadingDeg = headingDeg
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let flipped = isFlipped || (layer?.isGeometryFlipped ?? false)
        if abs(fovDeg - lastFovDeg) > 1.0 {
            lastFovDeg = fovDeg
            let halfAngle = CGFloat(min(max(fovDeg * 0.85, 24.0), 105.0) * 0.5 * .pi / 180.0)
            let center = CGPoint(x: 48, y: 48)
            let radius: CGFloat = 42
            let northAngle: CGFloat = flipped ? -.pi / 2 : .pi / 2
            let path = CGMutablePath()
            path.move(to: center)
            path.addArc(
                center: center,
                radius: radius,
                startAngle: northAngle - halfAngle,
                endAngle: northAngle + halfAngle,
                clockwise: false
            )
            path.closeSubpath()
            coneLayer.path = path
        }

        let rotSign: CGFloat = flipped ? 1.0 : -1.0
        let rad = CGFloat(headingDeg * .pi / 180.0) * rotSign
        coneLayer.transform = CATransform3DMakeRotation(rad, 0, 0, 1)
        CATransaction.commit()
    }
}

struct LookAroundMapView: NSViewRepresentable {
    @ObservedObject var store: LookAroundStore
    let mapStyle: LookAroundMapStyle

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeNSView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.mapType = mapStyle.mkMapType
        mapView.showsCompass = true
        mapView.showsScale = true
        mapView.showsZoomControls = true
        mapView.isPitchEnabled = false
        mapView.isRotateEnabled = false

        let stopsOverlay = LookAroundStopsOverlay(center: store.mapFocusCoordinate)
        context.coordinator.stopsOverlay = stopsOverlay
        mapView.addOverlay(stopsOverlay, level: .aboveLabels)

        let camPin = LookAroundCameraAnnotation(
            coordinate: store.activeStop?.coordinate ?? store.mapFocusCoordinate
        )
        context.coordinator.cameraAnnotation = camPin
        mapView.addAnnotation(camPin)

        store.onLiveCameraHeadingChanged = { [weak coord = context.coordinator] heading, fov in
            coord?.cameraAnnotationView?.updateCone(headingDeg: heading, fovDeg: fov)
        }

        let click = NSClickGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleMapClick(_:))
        )
        click.numberOfClicksRequired = 1
        mapView.addGestureRecognizer(click)

        let region = MKCoordinateRegion(
            center: store.mapFocusCoordinate,
            latitudinalMeters: 520,
            longitudinalMeters: 520
        )
        mapView.setRegion(region, animated: false)
        context.coordinator.lastRecenterToken = store.mapRecenterToken
        context.coordinator.lastZoomToScanToken = store.mapZoomToScanToken
        context.coordinator.lastFollowedStopId = store.activeStop?.imdataId
        return mapView
    }

    func updateNSView(_ mapView: MKMapView, context: Context) {
        let coord = context.coordinator
        coord.store = store
        if mapView.mapType != mapStyle.mkMapType {
            mapView.mapType = mapStyle.mkMapType
        }

        let compId = store.splitCompareEnabled ? store.comparisonStop?.imdataId : nil
        if coord.lastStopsRevision != store.stopsRevision || coord.lastCompId != compId {
            coord.lastStopsRevision = store.stopsRevision
            coord.lastCompId = compId
            if let r = coord.stopsRenderer {
                r.update(
                    buckets: store.tileBuckets,
                    comparisonStop: store.splitCompareEnabled ? store.comparisonStop : nil
                )
                r.setNeedsDisplay()
            }
        }

        if let active = store.activeStop, let pin = coord.cameraAnnotation {
            if pin.coordinate.latitude != active.lat || pin.coordinate.longitude != active.lon {
                pin.coordinate = active.coordinate
            }
        }
        coord.cameraAnnotationView?.updateCone(
            headingDeg: store.renderer.camera.headingDeg,
            fovDeg: store.renderer.camera.fovDeg
        )

        if coord.lastZoomToScanToken != store.mapZoomToScanToken {
            coord.lastZoomToScanToken = store.mapZoomToScanToken
            let region = MKCoordinateRegion(
                center: mapView.centerCoordinate,
                latitudinalMeters: 1600,
                longitudinalMeters: 1600
            )
            mapView.setRegion(region, animated: true)
        } else if coord.lastRecenterToken != store.mapRecenterToken {
            coord.lastRecenterToken = store.mapRecenterToken
            let span = mapView.region.span
            let targetSpan = (span.latitudeDelta > 0.015 || span.latitudeDelta < 0.0004)
                ? MKCoordinateSpan(latitudeDelta: 0.0046, longitudeDelta: 0.0056)
                : span
            let region = MKCoordinateRegion(center: store.mapFocusCoordinate, span: targetSpan)
            mapView.setRegion(region, animated: true)
        } else if let active = store.activeStop, coord.lastFollowedStopId != active.imdataId {
            // Only follow the panorama when the user actually moved to a NEW stop — never snap
            // back while the user is freely panning/zooming the map to explore the world!
            coord.lastFollowedStopId = active.imdataId
            let pt = mapView.convert(active.coordinate, toPointTo: mapView)
            let safe = mapView.bounds.insetBy(dx: 34, dy: 34)
            if !safe.isEmpty && !safe.contains(pt) {
                mapView.setCenter(active.coordinate, animated: true)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var store: LookAroundStore
        var stopsOverlay: LookAroundStopsOverlay?
        weak var stopsRenderer: LookAroundStopsOverlayRenderer?
        var cameraAnnotation: LookAroundCameraAnnotation?
        weak var cameraAnnotationView: LookAroundCameraAnnotationView?
        var lastRecenterToken: Int = -1
        var lastZoomToScanToken: Int = -1
        var lastStopsRevision: Int = -1
        var lastCompId: UInt64?
        var lastFollowedStopId: UInt64?

        init(store: LookAroundStore) {
            self.store = store
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let rect = mapView.visibleMapRect
            guard !rect.isNull && !rect.isEmpty else { return }
            let nw = MKMapPoint(x: rect.minX, y: rect.minY).coordinate
            let se = MKMapPoint(x: rect.maxX, y: rect.maxY).coordinate
            let minLat = min(nw.latitude, se.latitude)
            let maxLat = max(nw.latitude, se.latitude)
            let minLon = min(nw.longitude, se.longitude)
            let maxLon = max(nw.longitude, se.longitude)
            Task { @MainActor in
                self.store.handleMapRegionChanged(
                    minLat: minLat,
                    maxLat: maxLat,
                    minLon: minLon,
                    maxLon: maxLon
                )
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let cov = overlay as? LookAroundStopsOverlay {
                let r = LookAroundStopsOverlayRenderer(overlay: cov)
                r.update(
                    buckets: store.tileBuckets,
                    comparisonStop: store.splitCompareEnabled ? store.comparisonStop : nil
                )
                stopsRenderer = r
                lastStopsRevision = store.stopsRevision
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is LookAroundCameraAnnotation {
                let view = LookAroundCameraAnnotationView(
                    annotation: annotation,
                    reuseIdentifier: "LookAroundCameraPin"
                )
                view.updateCone(
                    headingDeg: store.renderer.camera.headingDeg,
                    fovDeg: store.renderer.camera.fovDeg
                )
                cameraAnnotationView = view
                return view
            }
            return nil
        }

        @objc func handleMapClick(_ recognizer: NSClickGestureRecognizer) {
            guard let mapView = recognizer.view as? MKMapView else { return }
            let clickPt = recognizer.location(in: mapView)
            let coord = mapView.convert(clickPt, toCoordinateFrom: mapView)

            Task { @MainActor in
                // Fast O(3x3 tile) stop lookup around clicked coordinate.
                let candidates = store.stopsNear(coordinate: coord, radiusTiles: 1)
                var closestStop: LookAroundStop?
                var closestPx = CGFloat.greatestFiniteMagnitude
                for stop in candidates {
                    let pt = mapView.convert(stop.coordinate, toPointTo: mapView)
                    let d = hypot(pt.x - clickPt.x, pt.y - clickPt.y)
                    if d < 14.0 && d < closestPx {
                        closestPx = d
                        closestStop = stop
                    }
                }
                if let stop = closestStop {
                    store.selectStop(stop, alignHeadingToRig: false, recenterMap: false)
                } else {
                    store.explore(lat: coord.latitude, lon: coord.longitude)
                }
            }
        }
    }
}
