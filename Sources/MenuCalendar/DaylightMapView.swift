import AppKit
import Combine
import SwiftUI

struct GlobeFocusRequest {
    let city: WorldClockLocation
    let tactile: Bool
}

struct DaylightMapView: View {
    let palette: CalendarPalette
    @Binding var selected: WorldClockLocation?
    let swipes: AnyPublisher<TrackpadMotion, Never>
    let input: PopupInput
    @ObservedObject var location: LocalGlobeLocation

    let focusRequests: AnyPublisher<GlobeFocusRequest, Never>
    let showOptions: (GlobeMenu) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var camera: GlobeCamera
    @State private var dragStart: GlobeCamera?
    @State private var trackpadStart: GlobeCamera?
    @State private var pinchStart: GlobeCamera?
    @State private var dragSample: (translation: CGSize, date: Date)?
    @State private var dragVelocity: CGSize = .zero
    @State private var acceptsMomentum = false
    @State private var cameraTask: Task<Void, Never>?
    @State private var metal: GlobeMetalRenderer.Resources?
    @State private var preparing = true
    @State private var followsHome = true
    @AppStorage("GlobeLayer") private var layer = GlobeLayer.daylight
    @AppStorage("PrecipitationMode") private var precipitationMode = PrecipitationMode.oneHour
    @State private var regionalMap = false
    @State private var mapFocus = 0
    @State private var forecast: GlobeForecast?
    @State private var forecastKey: GlobeForecastKey?
    @State private var satelliteDetail: GlobeSatelliteDetail?
    @State private var hoverLocation: (point: CGPoint, size: CGSize)?
    /// The camera the globe last fetched weather for. The fetch task keys off
    /// this rather than the live camera, so dragging never restarts the fetch
    /// or swaps the texture mid-gesture — it re-targets only once the camera
    /// settles (see `settleCamera`).
    @State private var fetchCamera: GlobeCamera?
    /// Bumps every time the camera changes, so a trailing task can wait for
    /// movement to stop before fetching the settled footprint.
    @State private var cameraGeneration = 0
    @State private var citySample: (WorldClockLocation, WeatherSample)?
    private struct CityRequest: Hashable { let id: String; let lat: Double; let lon: Double; let period: Int }

    private struct Request: Hashable {
        let key: GlobeForecastKey
        let minute: Int
    }

    private var zoomLimit: Double { GlobeCamera.maximumZoom }

    private struct Textures {
        let day: URL
        let night: URL
        let cloud: URL
    }

    private static let textures: Textures? = {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let night = bundle.url(forResource: "EarthNight", withExtension: "jpg", subdirectory: "EarthTextures"),
              let cloud = bundle.url(forResource: "EarthClouds", withExtension: "jpg", subdirectory: "EarthTextures")
        else { return nil }
        // The day side shows Apple's own satellite imagery (style=7 tiles,
        // stitched by `just satellite` / `hover-tools satellite`); the painted
        // EarthDay stays as the fallback when the satellite map is missing.
        let day = bundle.url(forResource: "EarthSatellite", withExtension: "jpg", subdirectory: "EarthTextures")
            ?? bundle.url(forResource: "EarthDay", withExtension: "jpg", subdirectory: "EarthTextures")
        guard let day else { return nil }
        return Textures(day: day, night: night, cloud: cloud)
    }()

    private static let preparation = {
        let textureURLs = textures
        return Task.detached(priority: .utility) {
            textureURLs.flatMap { GlobeMetalRenderer.Resources(dayURL: $0.day, nightURL: $0.night, cloudURL: $0.cloud) }
        }
    }()

    static func prepareGlobe() {
        _ = preparation
    }
    private static let fallback = textures.flatMap { EarthMapRenderer(dayURL: $0.day, nightURL: $0.night) }

    init(palette: CalendarPalette, selected: Binding<WorldClockLocation?>,
         swipes: AnyPublisher<TrackpadMotion, Never>, input: PopupInput, location: LocalGlobeLocation,
         focusRequests: AnyPublisher<GlobeFocusRequest, Never>, showOptions: @escaping (GlobeMenu) -> Void) {
        self.palette = palette
        _selected = selected
        self.swipes = swipes
        self.input = input
        self.location = location
        self.focusRequests = focusRequests
        self.showOptions = showOptions

        let home = selected.wrappedValue ?? location.place ?? WorldClockLocation.localOrDefault
        let initial = GlobeCamera.overview(sun: SolarPosition(at: .now), home: home)
        _camera = State(initialValue: initial)
        _fetchCamera = State(initialValue: initial)
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let sun = SolarPosition(at: context.date)
            let city = selected ?? location.place ?? WorldClockLocation.localOrDefault
            // The forecast follows the settled camera, not the moving one: the
            // fetch task keys off `fetchCamera`, which only updates once the
            // globe stops moving, so a drag never swaps the texture mid-gesture
            // — the heatmap stays pinned to the geography while orbiting.
            let settled = layer == .daylight || regionalMap ? nil : city.map {
                GlobeForecastKey(region: WeatherRegion(camera: fetchCamera ?? camera), layer: layer, city: $0.id,
                                 latitude: $0.latitude, longitude: $0.longitude,
                                 precipitationMode: layer == .precipitation ? precipitationMode : .oneHour)
            }
            let visible = settled != nil && forecastKey?.city == city?.id && forecastKey?.layer == layer
                && forecastKey?.precipitationMode == settled?.precipitationMode ? forecast : nil
            scene(active: city, at: context.date, sun: sun, forecast: visible)
                .overlay(alignment: .bottomLeading) {
                    if let city, !regionalMap, layer == .daylight {
                        GlobeSolarBadge(city: city, instant: context.date).equatable()
                            .padding(4)
                            .id(city.id)
                            .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 3)))
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottom) {
                    if !regionalMap, layer != .daylight, let city {
                        let hoverReading: GlobeWeatherHover? = {
                            guard dragStart == nil, pinchStart == nil, let h = hoverLocation,
                                  h.point.y >= 26, h.point.y <= h.size.height - 38,
                                  let coord = camera.unproject(h.point, in: h.size)
                            else { return nil }
                            return GlobeWeatherHover.sample(
                                at: coord.latitude, longitude: coord.longitude, zoom: camera.zoom,
                                layer: layer, forecast: visible, date: context.date
                            )
                        }()
                        GlobeLayerReading(layer: layer, precipitationMode: precipitationMode,
                                          forecast: visible, city: city, date: context.date,
                                          citySample: citySample?.0 == city ? citySample?.1 : nil,
                                          hover: hoverReading)
                            .padding(4)
                    }
                }
                .task(id: AppleWeatherService.entitled && settled != nil ? city.map {
                    CityRequest(id: $0.id, lat: $0.latitude, lon: $0.longitude,
                                period: Int(context.date.timeIntervalSince1970 / 600))
                } : nil) {
                    if AppleWeatherService.entitled, settled != nil, let city,
                       let reading = try? await AppleWeatherService.shared.cityReading(for: city), !Task.isCancelled {
                        citySample = (city, reading)
                    }
                }
                .task(id: settled.map { Request(key: $0, minute: Int(context.date.timeIntervalSince1970 / 60)) }) {
                    guard let settled, let city else { return }
                    if let cached = await GlobeForecasts.shared.cached(settled) {
                        guard !Task.isCancelled else { return }
                        forecastKey = settled
                        forecast = cached
                        return
                    }
                    do {
                        let result = try await GlobeForecasts.shared.load(settled, city: city)
                        try Task.checkCancellation()
                        forecastKey = settled
                        forecast = result
                    } catch {
                        guard !Task.isCancelled else { return }
                        forecastKey = settled
                        forecast = .unavailable
                    }
                }
        }
        .task {
            metal = await Self.preparation.value
            preparing = false
            if metal != nil, let selected {
                let target = focusedCamera(on: selected)
                camera = target
                fetchCamera = target
            }
        }
        // Debounce: every camera change re-keys this task and cancels the
        // previous sleep, so `fetchCamera` only catches up once the globe has
        // been still for a moment. Until then the fetch tasks keep drawing the
        // last settled footprint, and both weather heatmaps and live satellite
        // detail stay pinned to the geography instead of jumping mid-gesture.
        .task(id: cameraGeneration) {
            guard !regionalMap, pinchStart == nil, dragStart == nil else { return }
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled, pinchStart == nil, dragStart == nil else { return }
            fetchCamera = camera
        }
        .task(id: regionalMap ? nil : fetchCamera) {
            guard let target = fetchCamera, !regionalMap else { return }
            let viewport = CGSize(width: 270, height: 221)
            guard LiveSatelliteTiles.shared.needsDetail(camera: target, viewport: viewport) else {
                satelliteDetail = nil
                return
            }
            if let detail = await LiveSatelliteTiles.shared.load(camera: target, viewport: viewport),
               !Task.isCancelled {
                satelliteDetail = detail
            }
        }
        .onChange(of: regionalMap) { isRegional in
            if !isRegional { fetchCamera = camera }
        }
        .onReceive(swipes, perform: orbitWithTrackpad)
        .onReceive(input.globePinches, perform: pinch)
        .onChange(of: camera) { _ in
            cameraGeneration &+= 1
        }
        .onChange(of: location.coordinate) { _ in
            guard followsHome else { return }
            transition(to: overview(sun: SolarPosition(at: .now)))
        }
        .onReceive(focusRequests) { focusRequest in
            guard focusRequest.tactile || (dragStart == nil && pinchStart == nil) else { return }
            focus(on: focusRequest.city, withFeedback: focusRequest.tactile)
        }
        .onDisappear { stopCameraMotion() }
    }

    private func scene(active: WorldClockLocation?, at date: Date, sun: SolarPosition, forecast: GlobeForecast?) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7)

        return ZStack(alignment: .topTrailing) {
            if regionalMap, layer != .daylight, let active {
                RegionalWeatherMap(city: active, layer: layer, focus: mapFocus, input: input,
                                   select: { focus(on: $0, withFeedback: true) })
            } else if let metal {
                GlobeScene(
                    camera: camera, sun: sun, resources: metal, layer: layer,
                    forecast: forecast, citySample: citySample, satellite: satelliteDetail,
                    instant: date, selectedID: active?.id,
                    select: { location in focus(on: location, withFeedback: true) },
                    input: input, devicePlace: location.place,
                    zoomIn: { point, size in zoom(by: 2.0, around: point, in: size) },
                    onHover: { hoverLocation = $0 }
                )
                .simultaneousGesture(orbitGesture)
            } else if preparing {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Loading globe")
            } else if let image = Self.fallback?.image(at: date, sun: sun) {
                GeometryReader { geometry in
                    let mapHeight = geometry.size.width / 2
                    ZStack {
                        Image(decorative: image, scale: 2).resizable()
                        ForEach(WorldClockLocation.locations + [location.place].compactMap { $0 }) { location in
                            GlobePin(selected: location.id == active?.id)
                                .position(x: (location.longitude + 180) / 360 * geometry.size.width,
                                          y: (90 - location.latitude) / 180 * mapHeight)
                        }
                    }
                    .frame(width: geometry.size.width, height: mapHeight)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
                .accessibilityLabel("Daylight map")
            } else {
                Text("Earth imagery is unavailable")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: 221)
        .background(palette.track, in: shape)
        .overlay(alignment: .topLeading) {
            HStack(spacing: 3) {
                ForEach([GlobeLayer.temperature, .wind, .precipitation]) { choice in
                    globeControl(choice.symbol, label: choice.title, selected: layer == choice) {
                        selectLayer(layer == choice ? .daylight : choice)
                    }
                }
                if layer == .precipitation, !regionalMap {
                    precipitationModeToggle
                }
            }
            .padding(5)
        }
        .overlay(alignment: .topTrailing) {
            globeControl("ellipsis", label: "Options") {
                showOptions(GlobeMenu(
                    reset: {
                        mapFocus &+= 1
                        selected = nil
                        followsHome = true
                        transition(to: overview(sun: sun))
                        feedback(.alignment)
                    },
                    layer: layer,
                    regionalMap: regionalMap,
                    toggleMap: layer == .daylight ? nil : { regionalMap.toggle() },
                    selectLayer: { choice in
                        selectLayer(choice)
                    }
                ))
            }
            .padding(5)
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(palette.outline, lineWidth: 0.75).allowsHitTesting(false) }
    }

    private func globeControl(_ symbol: String, label: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.9))
                .frame(width: 22, height: 19)
                .background(selected ? palette.accent : Color(white: 0.12).opacity(0.74), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(label)
    }

    private var precipitationModeToggle: some View {
        HStack(spacing: 1) {
            ForEach(PrecipitationMode.allCases) { mode in
                let selected = precipitationMode == mode
                Button {
                    precipitationMode = mode
                    fetchCamera = camera
                    feedback(.alignment)
                } label: {
                    Text(mode.shortTitle)
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(selected ? 0.96 : 0.65))
                        .frame(width: 24, height: 17)
                        .background(selected ? palette.accent : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(mode.title)
            }
        }
        .padding(1)
        .background(Color(white: 0.12).opacity(0.74), in: RoundedRectangle(cornerRadius: 5))
    }

    private var orbitGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { drag in
                guard pinchStart == nil else { return }
                if dragStart == nil {
                    followsHome = false
                    stopCameraMotion()
                    dragStart = camera
                }
                if let sample = dragSample {
                    let interval = drag.time.timeIntervalSince(sample.date)
                    if interval > 0.002, interval < 0.14 {
                        let x = (drag.translation.width - sample.translation.width) / interval
                        let y = (drag.translation.height - sample.translation.height) / interval
                        dragVelocity = CGSize(width: 0.24 * dragVelocity.width + 0.76 * x,
                                              height: 0.24 * dragVelocity.height + 0.76 * y)
                    } else {
                        dragVelocity = .zero
                    }
                }
                dragSample = (drag.translation, drag.time)
                if let dragStart {
                    camera = dragStart.orbit(horizontal: drag.translation.width, vertical: drag.translation.height)
                }
            }
            .onEnded { drag in
                if dragStart != nil, let sample = dragSample, drag.time.timeIntervalSince(sample.date) < 0.11 {
                    coast(with: dragVelocity)
                }
                dragStart = nil
                dragSample = nil
                dragVelocity = .zero
                cameraGeneration &+= 1
            }
    }

    private func pinch(_ event: PopupPinch) {
        if event.phase.contains(.cancelled) {
            if let pinchStart { transition(to: pinchStart) }
            pinchStart = nil
            cameraGeneration &+= 1
            return
        }
        if event.phase.contains(.began) { pinchStart = nil }
        magnify(event.scale, around: event.anchor, in: event.size)
        if event.phase.contains(.ended) {
            endMagnification(around: event.anchor, in: event.size)
        }
    }

    private func magnify(_ factor: CGFloat, around point: CGPoint, in size: CGSize) {
        if pinchStart == nil {
            followsHome = false
            stopCameraMotion()
            dragStart = nil
            dragSample = nil
            trackpadStart = nil
            pinchStart = camera
        }
        if let pinchStart {
            camera = pinchStart.magnified(by: factor, around: point, in: size, elastic: !reduceMotion, maximumZoom: zoomLimit)
        }
    }

    private func endMagnification(around point: CGPoint, in size: CGSize) {
        guard pinchStart != nil else { return }
        pinchStart = nil
        cameraGeneration &+= 1

        let zoom = camera.zoom
        let overview = GlobeCamera.overviewZoom
        let target = abs(zoom - overview) < overview * 0.045
            ? overview : min(zoomLimit, max(GlobeCamera.minimumZoom, zoom))
        if abs(zoom - target) > 0.001 {
            transition(to: camera.magnified(by: target / zoom, around: point, in: size, maximumZoom: zoomLimit))
            feedback(.levelChange)
        }
    }

    private func orbitWithTrackpad(_ motion: TrackpadMotion) {
        guard metal != nil, pinchStart == nil else { return }

        if motion.isMomentum {
            guard acceptsMomentum, !reduceMotion else { return }
            camera = camera.orbit(horizontal: -motion.travel.width, vertical: -motion.travel.height)
            if motion.finished || motion.cancelled { acceptsMomentum = false }
            return
        }

        if motion.started {
            followsHome = false
            stopCameraMotion()
            trackpadStart = camera
        }
        guard let trackpadStart else { return }

        if motion.cancelled {
            transition(to: trackpadStart)
        } else {
            camera = trackpadStart.orbit(horizontal: -motion.travel.width, vertical: -motion.travel.height)
        }
        if motion.finished || motion.cancelled {
            self.trackpadStart = nil
            acceptsMomentum = motion.finished && !motion.cancelled && hypot(motion.travel.width, motion.travel.height) > 8
        }
    }

    private func focus(on location: WorldClockLocation, withFeedback: Bool) {
        followsHome = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            selected = location
        }
        mapFocus &+= 1
        if metal != nil, !regionalMap {
            let target = focusedCamera(on: location)
            if reduceMotion {
                stopCameraMotion()
                camera = target
            } else {
                let flight = GlobeFlight(from: camera, to: target)
                animate(for: flight.duration) { time in camera = flight.frame(at: time) }
            }
        }
        if withFeedback { feedback(.alignment) }
    }

    private func stopCameraMotion() {
        cameraTask?.cancel()
        cameraTask = nil
        acceptsMomentum = false
    }

    private func transition(to destination: GlobeCamera) {
        stopCameraMotion()
        let start = camera
        let landing = camera.nearestEquivalent(of: destination)
        guard !reduceMotion else {
            camera = landing
            return
        }
        animate(for: 0.54) { time in
            let spring = 12 * time
            let progress = time >= 0.54 ? 1 : 1 - (1 + spring) * exp(-spring)
            camera = start.interpolated(to: landing, progress: progress)
        }
    }

    private func coast(with velocity: CGSize) {
        guard !reduceMotion else { return }
        let speed = hypot(velocity.width, velocity.height)
        guard speed > 50 else { return }
        let scale = min(1, 820 / speed)
        let start = camera
        animate(for: 0.90) { time in
            let distance = scale * (1 - exp(-5.5 * time)) / 5.5
            camera = start.orbit(horizontal: velocity.width * distance, vertical: velocity.height * distance)
        }
    }

    private func animate(for duration: TimeInterval, frame: @escaping (TimeInterval) -> Void) {
        stopCameraMotion()
        cameraTask = Task { @MainActor in
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let elapsed = min(duration, ProcessInfo.processInfo.systemUptime - start)
                frame(elapsed)
                if elapsed >= duration { break }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
    }

    private func zoom(by factor: Double, around point: CGPoint? = nil, in size: CGSize = .zero) {
        let destination = camera.magnified(by: factor, around: point, in: size, maximumZoom: zoomLimit)
        guard camera.zoom != destination.zoom else { return }
        followsHome = false
        transition(to: destination)
        feedback(.levelChange)
    }

    private func selectLayer(_ choice: GlobeLayer) {
        layer = choice
        if choice == .daylight {
            regionalMap = false
            if camera.zoom > zoomLimit {
                var target = camera
                target.zoom = zoomLimit
                transition(to: target)
            }
        } else {
            fetchCamera = camera
        }
    }

    private func focusedCamera(on city: WorldClockLocation) -> GlobeCamera {
        var target = camera.focused(on: city)
        target.zoom = max(GlobeCamera.cityZoom, camera.zoom)
        return target
    }

    private func overview(sun: SolarPosition) -> GlobeCamera {
        GlobeCamera.overview(sun: sun, home: location.place ?? WorldClockLocation.localOrDefault)
    }

    private func feedback(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}

private struct GlobeScene: View {
    let camera: GlobeCamera
    let sun: SolarPosition
    let resources: GlobeMetalRenderer.Resources
    let layer: GlobeLayer
    let forecast: GlobeForecast?
    let citySample: (WorldClockLocation, WeatherSample)?
    let satellite: GlobeSatelliteDetail?
    let instant: Date
    let selectedID: String?
    let select: (WorldClockLocation) -> Void

    let input: PopupInput
    let devicePlace: WorldClockLocation?
    let zoomIn: (CGPoint, CGSize) -> Void
    let onHover: ((point: CGPoint, size: CGSize)?) -> Void

    var body: some View {
        GeometryReader { geometry in
            let allLocations: [WorldClockLocation] = {
                var list = WorldClockLocation.locations
                if let place = devicePlace, !list.contains(where: { $0.id == place.id }) {
                    list.append(place)
                }
                return list
            }()
            let pins = allLocations.compactMap { location in
                camera.project(location, in: geometry.size).map { Pin(location: location, point: $0) }
            }
            let gaugeItems = weatherGaugePins(from: pins, in: geometry.size)
            let gaugeIDs = Set(gaugeItems.map(\.pin.id))
            ZStack {
                GlobeMetalView(camera: camera, sun: sun, resources: resources, layer: layer,
                               weather: forecast?.field, tiles: forecast?.tiles, satellite: satellite, instant: instant)
                    .allowsHitTesting(false)

                if layer != .daylight {
                    GlobePlaceLabels(camera: camera, pins: pins.map { ($0.location.name, $0.point) },
                                     selectedName: pins.first { $0.id == selectedID }?.location.name,
                                     topLeadingWidth: layer == .precipitation ? 136 : 80,
                                     gaugePins: gaugeItems.map { ($0.pin.location.name, $0.pin.point) })
                        .allowsHitTesting(false)
                }

                ForEach(pins) { pin in
                    if !gaugeIDs.contains(pin.id) {
                        GlobePin(selected: pin.id == selectedID)
                            .position(pin.point)
                            .zIndex(pin.id == selectedID ? 1 : 0)
                    }
                }

                ForEach(gaugeItems) { item in
                    GlobeWeatherGaugePin(
                        name: item.pin.location.name,
                        data: item.data,
                        selected: item.pin.id == selectedID
                    ) {
                        select(item.pin.location)
                    }
                    .position(item.pin.point)
                    .zIndex(item.pin.id == selectedID ? 3 : 2)
                }
            }
            .background {
                PopupSurface(input: input, kind: .globe)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    onHover((pt, geometry.size))
                case .ended:
                    onHover(nil)
                }
            }
            .gesture(taps(pins: pins, size: geometry.size))
            .accessibilityLabel("Interactive Earth globe with the current day and night boundary")
        }
    }

    private struct GaugeItem: Identifiable {
        let pin: Pin
        let data: GlobeCityPinData
        var id: String { pin.id }
    }

    private func weatherGaugePins(from pins: [Pin], in size: CGSize) -> [GaugeItem] {
        guard layer != .daylight else { return [] }
        // Prioritize the selected city so it always gets a full gauge pin, then place
        // non-overlapping gauge pins for all other visible world-clock cities.
        let ordered = pins.sorted { ($0.id == selectedID ? 0 : 1) < ($1.id == selectedID ? 0 : 1) }
        var placedRects: [CGRect] = []
        var result: [GaugeItem] = []
        let topBarRect = CGRect(x: 0, y: 0, width: layer == .precipitation ? 136 : 80, height: 28)
        let bottomDockRect = CGRect(x: 0, y: size.height - 38, width: size.width, height: 38)
        let safeInset = CGRect(origin: .zero, size: size).insetBy(dx: 14, dy: 14)

        for pin in ordered {
            let isSelected = pin.id == selectedID
            let sample = citySample?.0 == pin.location ? citySample?.1 : nil
            guard let data = GlobeCityPinData.build(
                layer: layer, location: pin.location, forecast: forecast,
                date: instant, citySample: sample
            ) else { continue }

            let halfW: CGFloat = isSelected ? 18 : 15
            let box = CGRect(x: pin.point.x - halfW, y: pin.point.y - 34, width: halfW * 2, height: 46)
            if !isSelected {
                guard safeInset.contains(pin.point),
                      !topBarRect.intersects(box),
                      !bottomDockRect.intersects(box),
                      !placedRects.contains(where: { $0.intersects(box) }) else { continue }
            }
            placedRects.append(box)
            result.append(GaugeItem(pin: pin, data: data))
        }
        return result
    }

    private func taps(pins: [Pin], size: CGSize) -> some Gesture {
        SpatialTapGesture(count: 2)
            .exclusively(before: SpatialTapGesture())
            .onEnded { tap in
                switch tap {
                case let .first(double):
                    zoomIn(double.location, size)
                case let .second(single):
                    func distance(_ pin: Pin) -> CGFloat {
                        hypot(pin.point.x - single.location.x, pin.point.y - single.location.y)
                    }
                    if let pin = pins.min(by: { distance($0) < distance($1) }), distance(pin) <= 11 {
                        select(pin.location)
                    }
                }
            }
    }

    private struct Pin: Identifiable {
        let location: WorldClockLocation
        let point: CGPoint
        var id: String { location.id }
    }
}

private struct GlobePin: View {
    let selected: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ripple = 1.0

    var body: some View {
        let gold = Color(red: 1, green: 0.74, blue: 0.35)
        ZStack {
            if selected {
                Circle().fill(gold.opacity(0.24)).frame(width: 15, height: 15)
                Circle()
                    .strokeBorder(gold.opacity(0.58 * (1 - ripple)), lineWidth: 1)
                    .frame(width: 16, height: 16)
                    .scaleEffect(1 + ripple * 0.75)
            }
            Circle()
                .fill(selected ? gold : Color.white.opacity(0.95))
                .overlay { Circle().strokeBorder(.black.opacity(0.55), lineWidth: 0.65) }
                .frame(width: selected ? 7 : 5, height: selected ? 7 : 5)
        }
        .onAppear { pulse() }
        .onChange(of: selected) { _ in pulse() }
        .accessibilityHidden(true)
    }

    private func pulse() {
        guard selected, !reduceMotion else { return }
        ripple = 0
        withAnimation(.easeOut(duration: 0.85)) { ripple = 1 }
    }
}
