import AppKit
import HoverCalendarKit
import MapKit
import SwiftUI

final class FlyoverCoverageOverlay: NSObject, MKOverlay {
    let coordinate: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect: MKMapRect = .world

    private let lock = NSLock()
    private var regionPoints: [MKMapPoint] = []

    func updateRegions(_ regions: [FfiFlyoverRegion]) {
        let pts = regions.map {
            MKMapPoint(CLLocationCoordinate2D(latitude: $0.centerLat, longitude: $0.centerLon))
        }
        lock.lock()
        regionPoints = pts
        lock.unlock()
    }

    func snapshot() -> [MKMapPoint] {
        lock.lock()
        let copy = regionPoints
        lock.unlock()
        return copy
    }
}

final class FlyoverCoverageOverlayRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let cov = overlay as? FlyoverCoverageOverlay else { return }
        let pts = cov.snapshot()
        guard !pts.isEmpty else { return }

        let radius = max(3.5 / Double(zoomScale), 1800.0)
        context.setFillColor(NSColor(calibratedRed: 0.25, green: 0.78, blue: 1.0, alpha: 0.55).cgColor)
        context.setStrokeColor(NSColor(calibratedRed: 0.05, green: 0.20, blue: 0.35, alpha: 0.8).cgColor)
        context.setLineWidth(max(1.0 / Double(zoomScale), 350.0))

        let expanded = mapRect.insetBy(dx: -radius * 2, dy: -radius * 2)
        for p in pts {
            guard expanded.contains(p) else { continue }
            let cgPt = point(for: p)
            let r = CGRect(x: cgPt.x - radius, y: cgPt.y - radius, width: radius * 2, height: radius * 2)
            context.fillEllipse(in: r)
            context.strokeEllipse(in: r)
        }
    }
}

struct FlyoverMapView: NSViewRepresentable {
    @ObservedObject var store: FlyoverStore
    @Binding var mapStyleIndex: Int

    final class Coordinator: NSObject, MKMapViewDelegate {
        let store: FlyoverStore
        let coverageOverlay = FlyoverCoverageOverlay()
        let focusAnnotation = MKPointAnnotation()
        weak var coverageRenderer: FlyoverCoverageOverlayRenderer?
        var lastCenteredCoord: (Double, Double)?
        var lastRegionCount: Int = 0

        init(store: FlyoverStore) {
            self.store = store
        }

        @objc func handleClick(_ recognizer: NSClickGestureRecognizer) {
            guard let mapView = recognizer.view as? MKMapView else { return }
            let pt = recognizer.location(in: mapView)
            let coord = mapView.convert(pt, toCoordinateFrom: mapView)
            Task { @MainActor in
                self.store.jumpTo(lat: coord.latitude, lon: coord.longitude)
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let cov = overlay as? FlyoverCoverageOverlay {
                let r = FlyoverCoverageOverlayRenderer(overlay: cov)
                coverageRenderer = r
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            let id = "flyover-focus"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.markerTintColor = NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.14, alpha: 1.0)
            view.glyphImage = NSImage(systemSymbolName: "cube.transparent", accessibilityDescription: nil)
            view.titleVisibility = .adaptive
            return view
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(store: store) }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.mapType = .hybrid
        map.showsCompass = true
        map.showsScale = true
        map.addOverlay(context.coordinator.coverageOverlay, level: .aboveLabels)
        map.addAnnotation(context.coordinator.focusAnnotation)

        let click = NSClickGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleClick(_:))
        )
        map.addGestureRecognizer(click)
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        switch mapStyleIndex {
        case 0: map.mapType = .hybrid
        case 1: map.mapType = .satellite
        default: map.mapType = .standard
        }

        if context.coordinator.lastRegionCount != store.allRegions.count {
            context.coordinator.lastRegionCount = store.allRegions.count
            context.coordinator.coverageOverlay.updateRegions(store.allRegions)
            context.coordinator.coverageRenderer?.setNeedsDisplay()
        }

        let coord = CLLocationCoordinate2D(latitude: store.anchorLat, longitude: store.anchorLon)
        context.coordinator.focusAnnotation.coordinate = coord
        context.coordinator.focusAnnotation.title = store.locationTitle

        // Only recenter when the anchor coordinate actually changed (never snap back during free panning!)
        let prev = context.coordinator.lastCenteredCoord
        if prev == nil || abs(prev!.0 - store.anchorLat) > 1e-6 || abs(prev!.1 - store.anchorLon) > 1e-6 {
            context.coordinator.lastCenteredCoord = (store.anchorLat, store.anchorLon)
            let span = MKCoordinateSpan(latitudeDelta: 0.012, longitudeDelta: 0.012)
            map.setRegion(MKCoordinateRegion(center: coord, span: span), animated: prev != nil)
        }
    }
}
