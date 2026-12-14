import MapKit
import SwiftUI

struct RegionalWeatherMap: View {
    let city: WorldClockLocation
    let layer: GlobeLayer
    let focus: Int
    let input: PopupInput
    let select: (WorldClockLocation) -> Void
    @State private var display: Display?
    @State private var failedKey: Key?
    @State private var viewport: WeatherMapViewport?
    @State private var problem: AppleWeatherService.Problem?

    private struct Key: Hashable {
        let region: WeatherRegion
        let cityID: String
        let latitude: Double
        let longitude: Double
        let layer: GlobeLayer
    }
    private struct Request: Hashable {
        let key: Key
        let minute: Int
        let viewport: WeatherMapViewport
    }
    private struct Display {
        let key: Key
        let frame: WeatherMapFrame
        let field: AppleWeatherField?
    }

    var body: some View {
        TimelineView(.everyMinute) { time in
            let key = Key(region: WeatherRegion(around: city), cityID: city.id,
                          latitude: city.latitude, longitude: city.longitude, layer: layer)
            let current = display?.key == key ? display : nil
            let area = viewport ?? WeatherMapViewport(around: city)
            ZStack(alignment: layer == .temperature && current != nil ? .topLeading : .bottomLeading) {
                WeatherMapView(city: city, focus: focus, patches: current?.frame.patches ?? [], input: input, layer: layer, reading: current?.frame.reading, select: select,
                               coverageKnown: current != nil || failedKey == key,
                               viewportChanged: { viewport = $0 })
                GlobeWeatherBadge(layer: layer, city: city.name, field: current?.field,
                                  problem: failedKey == key ? problem : nil, failed: failedKey == key,
                                  mapFrame: current?.frame)
                    .padding(.leading, 5)
                    .padding(.top, 5)
                    .padding(.bottom, 21)
            }
            .task(id: Request(key: key, minute: Int(time.date.timeIntervalSince1970 / 60), viewport: area)) {
                let now = time.date
                if !AppleWeatherService.entitled {
                    let work = Task.detached(priority: .utility) { WeatherMapCache.frame(layer: layer, city: city, at: now, viewport: area) }
                    let native = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                    guard !Task.isCancelled else { return }
                    if let native {
                        display = Display(key: key, frame: native, field: nil)
                        failedKey = nil
                        return
                    }
                }
                do {
                    let field = try await AppleWeatherService.shared.field(for: key.region)
                    guard !Task.isCancelled else { return }
                    let patch = await Task.detached(priority: .utility) {
                        WeatherMapPatch.forecast(field: field, layer: layer, at: now)
                    }.value
                    guard !Task.isCancelled else { return }
                    guard let reading = field.center(at: now) else { throw AppleWeatherService.Problem.invalidReading }
                    let source = field.coverage == .point ? "City forecast" : "WeatherKit grid"
                    let frame = WeatherMapFrame(patches: [patch].compactMap { $0 }, reading: layer.reading(reading), source: source, date: now)
                    display = Display(key: key, frame: frame, field: field)
                    failedKey = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    display = nil
                    problem = error as? AppleWeatherService.Problem
                    failedKey = key
                }
            }
        }
    }
}

struct WeatherMapView: NSViewRepresentable {
    let city: WorldClockLocation
    let focus: Int
    let patches: [WeatherMapPatch]
    let input: PopupInput

    var layer = GlobeLayer.daylight
    var reading: String?
    var select: ((WorldClockLocation) -> Void)?
    var coverageKnown = true
    var viewportChanged: ((WeatherMapViewport) -> Void)?

    func makeNSView(context: Context) -> WeatherMapCanvas {
        let canvas = WeatherMapCanvas()
        input.weatherViewport = canvas
        return canvas
    }

    func updateNSView(_ view: WeatherMapCanvas, context: Context) {
        view.viewportChanged = viewportChanged
        view.select = select
        view.update(city: city, focus: focus, layer: layer, reading: reading, patches: patches, coverageKnown: coverageKnown,
                    reduceMotion: context.environment.accessibilityReduceMotion)
    }

    static func dismantleNSView(_ view: WeatherMapCanvas, coordinator: ()) { view.wind.stop() }
}

final class WeatherMapCanvas: NSView, MKMapViewDelegate {
    private let map = MKMapView()
    private let boundaries = MapBoundaryView()
    private let gaps = MapCoverageView()
    var viewportChanged: ((WeatherMapViewport) -> Void)?
    private var lastViewport: WeatherMapViewport?
    fileprivate let wind = MapWindView()
    var select: ((WorldClockLocation) -> Void)?
    private final class PlacePin: MKPointAnnotation {
        let place: WorldClockLocation
        init(_ place: WorldClockLocation) {
            self.place = place
            super.init()
            coordinate = CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
            title = place.name
        }
    }
    private var pins = [PlacePin]()
    private var city: WorldClockLocation?
    private var focus: Int?
    private var displayedLayer: GlobeLayer?
    private var reading: String?
    private var patches = [WeatherMapPatch]()
    private var overlays = [MKOverlay]()

    private static let borders: [MKMultiPolyline] = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "WeatherBoundaries", withExtension: "geojson"),
              let data = try? Data(contentsOf: url),
              let features = try? MKGeoJSONDecoder().decode(data) as? [MKGeoJSONFeature] else { return [] }
        return features.compactMap { feature in
            guard let lines = feature.geometry.first as? MKMultiPolyline else { return nil }
            lines.title = feature.identifier
            return lines
        }
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.showsCompass = false
        map.showsZoomControls = false
        map.delegate = self
        gaps.map = map
        boundaries.map = map
        boundaries.geometry = Self.borders
        for view in [map as NSView, gaps, boundaries, wind] {
            addSubview(view)
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
        }
        wind.map = map
    }
    required init?(coder: NSCoder) { nil }

    func update(city newCity: WorldClockLocation, focus newFocus: Int, layer newLayer: GlobeLayer,
                reading newReading: String?, patches newPatches: [WeatherMapPatch], coverageKnown: Bool, reduceMotion: Bool) {
        let markerChanged = newLayer != displayedLayer || newReading != reading
        if displayedLayer != newLayer {
            displayedLayer = newLayer
            // The Catalyst Weather temperature map on macOS 27 uses standard
            // configuration emphasis 101 (map type 109). This is an OS-private
            // style; use the public muted style on other OS versions.
            var emphasis: MKStandardMapConfiguration.EmphasisStyle = .default
            if newLayer == .temperature {
                emphasis = .muted
                if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27,
                   let weatherStyle = MKStandardMapConfiguration.EmphasisStyle(rawValue: 101) {
                    emphasis = weatherStyle
                }
            }
            let config = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: emphasis)
            config.pointOfInterestFilter = .excludingAll
            map.appearance = newLayer == .temperature ? NSAppearance(named: .darkAqua) : nil
            map.preferredConfiguration = config
            boundaries.isHidden = newLayer == .temperature && map.mapType.rawValue == 109
        }
        reading = newReading
        if newCity != city || newFocus != focus {
            city = newCity
            focus = newFocus
            let center = CLLocationCoordinate2D(latitude: newCity.latitude, longitude: newCity.longitude)
            map.removeAnnotations(pins)
            var places = WorldClockLocation.locations
            if !places.contains(where: { $0.id == newCity.id }) { places.append(newCity) }
            pins = places.map(PlacePin.init)
            map.addAnnotations(pins)
            if newLayer == .temperature {
                // Weather's 504-point regional map showed 16,407 Mercator
                // points per screen point. Keep that geographic width while
                // adapting its height to the calendar's landscape panel.
                let point = MKMapPoint(center)
                let width = 504.0 * 16_407
                let aspect = bounds.width > 0 && bounds.height > 0 ? bounds.height / bounds.width : 221.0 / 270
                let height = width * aspect
                map.setVisibleMapRect(MKMapRect(x: point.x - width / 2, y: point.y - height / 2,
                                                width: width, height: height), animated: false)
            } else {
                map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: 720_000, longitudinalMeters: 720_000),
                              animated: false)
            }
        } else if markerChanged, let active = pins.first(where: { $0.place.id == city?.id }),
                  let view = map.view(for: active) {
            configure(view, for: active)
        }
        if !patches.elementsEqual(newPatches, by: { $0 === $1 }) {
            map.removeOverlays(overlays)
            patches = newPatches
            gaps.patches = patches
            if newLayer == .temperature, !patches.isEmpty {
                overlays = [TemperatureTileOverlay(patches: patches)]
            } else {
                overlays = patches
            }
            map.addOverlays(overlays, level: .aboveRoads)
        }
        gaps.isHidden = !coverageKnown
        wind.update(patches: patches.filter { !$0.vectors.isEmpty }, reduceMotion: reduceMotion)
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        let renderer: MKOverlayRenderer
        if let tiles = overlay as? TemperatureTileOverlay {
            renderer = MKTileOverlayRenderer(tileOverlay: tiles)
        } else {
            renderer = WeatherPatchRenderer(overlay: overlay)
        }
        renderer.alpha = displayedLayer == .temperature ? 0.75 : 0.65
        return renderer
    }
    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        guard let place = annotation as? PlacePin else { return nil }
        let pin = MKAnnotationView(annotation: annotation, reuseIdentifier: nil)
        configure(pin, for: place)
        pin.canShowCallout = true
        return pin
    }

    private func configure(_ pin: MKAnnotationView, for place: PlacePin) {
        let active = place.place.id == city?.id
        if active, displayedLayer == .temperature, let reading {
            let text = reading.replacingOccurrences(of: "°C", with: "°") as NSString
            pin.image = NSImage(size: NSSize(width: 40, height: 42), flipped: false) { _ in
                let body = NSBezierPath(ovalIn: NSRect(x: 2, y: 5, width: 36, height: 36))
                let ink = NSColor(white: 0.15, alpha: 0.95)
                ink.setFill()
                body.fill()
                let tip = NSBezierPath()
                tip.move(to: NSPoint(x: 16, y: 7))
                tip.line(to: NSPoint(x: 20, y: 1))
                tip.line(to: NSPoint(x: 24, y: 7))
                tip.close()
                tip.fill()
                NSColor.white.withAlphaComponent(0.32).setStroke()
                NSBezierPath(ovalIn: NSRect(x: 4.5, y: 7.5, width: 31, height: 31)).stroke()
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white]
                let size = text.size(withAttributes: attributes)
                text.draw(at: NSPoint(x: 20 - size.width / 2, y: 23 - size.height / 2), withAttributes: attributes)
                return true
            }
            pin.centerOffset = CGPoint(x: 0, y: -20)
            return
        }
        pin.centerOffset = .zero
        pin.image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { _ in
            let dot = NSBezierPath(ovalIn: CGRect(x: 1, y: 1, width: 8, height: 8))
            (active ? NSColor.systemOrange : .systemGray).setFill()
            dot.fill()
            NSColor.white.setStroke()
            dot.lineWidth = 1.3
            dot.stroke()
            return true
        }
    }
    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        if let pin = view.annotation as? PlacePin, pin.place.id != city?.id { select?(pin.place) }
    }
    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        wind.refreshStillTrails()
        // setRegion can call back inside updateNSView. Publish the settled
        // viewport after layout, without feeding camera changes back into MapKit.
        Task { @MainActor [weak self] in
            guard let self, map.bounds.width > 0, map.visibleMapRect.width > 0 else { return }
            let viewport = WeatherMapViewport(rect: map.visibleMapRect)
            if viewport != lastViewport {
                lastViewport = viewport
                viewportChanged?(viewport)
            }
        }
    }
    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        gaps.needsDisplay = true
        boundaries.needsDisplay = true
        wind.needsDisplay = true
    }
}

/// The hatch stays fixed in screen points. Cut out every measured pixel,
/// including clear radar returns, before compositing it over the basemap.
private final class MapCoverageView: NSView {
    weak var map: MKMapView?
    var patches = [WeatherMapPatch]() { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let visible = map?.visibleMapRect, visible.width > 0, visible.height > 0,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let sx = bounds.width / visible.width, sy = bounds.height / visible.height
        context.saveGState()
        context.clip(to: bounds)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(CGColor(gray: 0.3, alpha: 0.17))
        context.fill(bounds)
        context.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.28).cgColor)
        context.setLineWidth(0.7)
        for x in stride(from: -bounds.height, through: bounds.width, by: 8) {
            context.move(to: CGPoint(x: x, y: bounds.maxY))
            context.addLine(to: CGPoint(x: x + bounds.height, y: bounds.minY))
        }
        context.strokePath()
        context.setBlendMode(.clear)
        context.setShouldAntialias(false)
        for patch in patches {
            for offset in [-MKMapRect.world.width, 0, MKMapRect.world.width] {
                let rect = patch.boundingMapRect.offsetBy(dx: offset, dy: 0)
                guard visible.intersects(rect) else { continue }
                let box = CGRect(x: (rect.minX - visible.minX) * sx, y: (rect.minY - visible.minY) * sy,
                                 width: rect.width * sx, height: rect.height * sy)
                context.saveGState()
                if let mask = patch.coverageMask {
                    context.translateBy(x: box.minX, y: box.maxY)
                    context.scaleBy(x: 1, y: -1)
                    let local = CGRect(origin: .zero, size: box.size)
                    context.clip(to: local, mask: mask)
                    context.fill(local)
                } else {
                    context.fill(box)
                }
                context.restoreGState()
            }
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

/// Draw geographic linework at the display scale. MapKit may resample an
/// overlay tile during zoom, which makes thin coastlines disappear.
private final class MapBoundaryView: NSView {
    weak var map: MKMapView?
    var geometry = [MKMultiPolyline]()
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let rect = map?.visibleMapRect, rect.width > 0, rect.height > 0,
              let context = NSGraphicsContext.current?.cgContext else { return }
        context.clip(to: bounds)
        let sx = bounds.width / rect.width, sy = bounds.height / rect.height
        for group in geometry {
            let coast = group.title == "coastline"
            context.setStrokeColor(CGColor(gray: 1, alpha: coast ? 0.77 : 0.7))
            context.setLineWidth(coast ? 0.7 : 0.65)
            context.setLineJoin(.round)
            context.setLineDash(phase: 0, lengths: coast ? [] : [2, 1.5])
            for offset in [-MKMapRect.world.width, 0, MKMapRect.world.width] {
                let visible = rect.offsetBy(dx: -offset, dy: 0)
                for line in group.polylines where line.pointCount > 1 && visible.intersects(line.boundingMapRect) {
                    let points = line.points()
                    func screen(_ i: Int) -> CGPoint {
                        CGPoint(x: (points[i].x - visible.minX) * sx, y: (points[i].y - visible.minY) * sy)
                    }
                    context.move(to: screen(0))
                    for i in 1..<line.pointCount { context.addLine(to: screen(i)) }
                }
            }
            context.strokePath()
        }
    }
}

/// Short trails advected in map coordinates. The base map handles labels and
/// navigation, and only this transparent view redraws between forecast updates.
final class MapWindView: NSView {
    weak var map: MKMapView?
    private var patches = [WeatherMapPatch]()
    private var reduced = false
    private var timer: Timer?
    private struct Particle { var trail: [MKMapPoint]; var life: Int }
    private var particles = [Particle]()
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(patches: [WeatherMapPatch], reduceMotion: Bool) {
        guard reduced != reduceMotion || !self.patches.elementsEqual(patches, by: { $0 === $1 }) else { return }
        stop()
        self.patches = patches
        reduced = reduceMotion
        particles.removeAll(keepingCapacity: true)
        if !patches.isEmpty {
            for _ in 0..<9 { step() }
            if !reduced {
                let clock = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.step() }
                RunLoop.main.add(clock, forMode: .common)
                timer = clock
            }
        }
        needsDisplay = true
    }
    func stop() { timer?.invalidate(); timer = nil }
    func refreshStillTrails() {
        guard reduced, !patches.isEmpty else { return }
        particles.removeAll(keepingCapacity: true)
        for _ in 0..<9 { step() }
    }
    private func step() {
        guard let map, bounds.width > 0, map.visibleMapRect.width > 0 else { return }
        let rect = map.visibleMapRect
        func spawn() -> Particle {
            Particle(trail: [MKMapPoint(x: rect.minX + Double.random(in: 0..<1) * rect.width,
                                        y: rect.minY + Double.random(in: 0..<1) * rect.height)],
                     life: Int.random(in: 12...52))
        }
        if particles.isEmpty { particles = (0..<200).map { _ in spawn() } }
        for index in particles.indices {
            guard let p = particles[index].trail.last, rect.contains(p), particles[index].life > 0,
                  let velocity = patches.lazy.compactMap({ $0.wind(at: p) }).first,
                  velocity != .zero else { particles[index] = spawn(); continue }
            let speed = hypot(Double(velocity.x), Double(velocity.y))
            let distance = min(MKMapPointsPerMeterAtLatitude(p.coordinate.latitude) * 140,
                               5 * rect.width / (bounds.width * speed))
            let next = MKMapPoint(x: p.x + Double(velocity.x) * distance, y: p.y - Double(velocity.y) * distance)
            particles[index].trail.append(next)
            if particles[index].trail.count > 8 { particles[index].trail.removeFirst() }
            particles[index].life -= 1
        }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let map, let context = NSGraphicsContext.current?.cgContext, !particles.isEmpty else { return }
        let rect = map.visibleMapRect
        guard rect.width > 0, rect.height > 0 else { return }
        func screen(_ p: MKMapPoint) -> CGPoint {
            CGPoint(x: (p.x - rect.minX) / rect.width * bounds.width, y: (p.y - rect.minY) / rect.height * bounds.height)
        }
        context.clip(to: bounds)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.62).cgColor)
        context.setLineWidth(0.65)
        context.setLineCap(.round)
        for particle in particles where particle.trail.count > 1 {
            context.move(to: screen(particle.trail[0]))
            for p in particle.trail.dropFirst() { context.addLine(to: screen(p)) }
        }
        context.strokePath()
    }
}
