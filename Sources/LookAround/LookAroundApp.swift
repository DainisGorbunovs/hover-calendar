import AppKit
import SwiftUI

@main
struct LookAroundApp: App {
    @StateObject private var store: LookAroundStore

    init() {
        let store = LookAroundStore()

        // Headless Metal snapshot check: `LookAround --render-preview <dir>`
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--render-preview"), idx + 1 < args.count {
            let outURL = URL(fileURLWithPath: args[idx + 1])
            let ok = MainActor.assumeIsolated {
                store.renderPreviewSuite(to: outURL)
            }
            exit(ok ? 0 : 1)
        }

        _store = StateObject(wrappedValue: store)
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("Look Around") {
            LookAroundRootView(store: store)
                .preferredColorScheme(.dark)
                .frame(minWidth: 960, minHeight: 620)
                .onAppear {
                    store.bootstrap()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Export Archive Folder…") {
                    store.openArchiveFolder()
                }
                .keyboardShortcut("o", modifiers: [.command])
            }
            CommandMenu("Navigate") {
                Button("Step Forward") { store.stepForward() }
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button("Step Backward") { store.stepBackward() }
                    .keyboardShortcut(.downArrow, modifiers: [])
                Divider()
                Button("Face True North") { store.faceNorth() }
                    .keyboardShortcut("n", modifiers: [.command])
                Button("Reset Camera") { store.resetView() }
                    .keyboardShortcut("0", modifiers: [.command])
                Button("Toggle Split Time Travel") { store.toggleSplitCompare() }
                    .keyboardShortcut("t", modifiers: [.command])
                    .disabled(store.availableEras.count < 2)
                Button("Toggle 3D Depth Mesh") { store.showDepthMesh.toggle() }
                    .keyboardShortcut("g", modifiers: [.command])
                    .disabled(store.activeMesh == nil)
                Button("Export 3D Mesh (.obj + .ply)…") { store.exportActiveMesh() }
                    .keyboardShortcut("e", modifiers: [.command])
                    .disabled(store.activeMesh == nil || store.isExportingMesh)
                Button("Toggle Asymmetric Rig Seams") { store.debugSeams.toggle() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Toggle Coverage Map") { store.showMapSidebar.toggle() }
                    .keyboardShortcut("m", modifiers: [.command])
            }
        }
    }
}

private struct SmokedGlassBackground<S: InsettableShape>: ViewModifier {
    let shape: S
    var strokeColor: Color = .white.opacity(0.18)

    func body(content: Content) -> some View {
        content
            .background(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.76), in: shape)
            .overlay(shape.strokeBorder(strokeColor, lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 8, y: 2)
    }
}

private extension View {
    func smokedGlass<S: InsettableShape>(_ shape: S, stroke: Color = .white.opacity(0.18)) -> some View {
        modifier(SmokedGlassBackground(shape: shape, strokeColor: stroke))
    }
}

struct LookAroundRootView: View {
    @ObservedObject var store: LookAroundStore
    @State private var mapStyle: LookAroundMapStyle = .hybrid
    @State private var showCoordPopover = false
    @State private var latInput = "51.360616"
    @State private var lonInput = "-0.190938"

    var body: some View {
        HSplitView {
            panoramaStage
                .frame(minWidth: 620, maxWidth: .infinity, maxHeight: .infinity)

            if store.showMapSidebar {
                mapSidebar
                    .frame(minWidth: 300, idealWidth: 350, maxWidth: 480, maxHeight: .infinity)
            }
        }
        .background(Color(red: 0.05, green: 0.07, blue: 0.10))
    }

    // MARK: - Main 360° Metal Stage + Crisp Dark-Glass HUDs

    private var panoramaStage: some View {
        ZStack {
            LookAroundMetalView(store: store)
                .ignoresSafeArea()

            if store.splitCompareEnabled,
               let active = store.activeStop,
               let comp = store.comparisonStop
            {
                splitCurtainOverlay(leftStop: comp, rightStop: active)
            }

            VStack(spacing: 0) {
                topHUD
                    .padding(.top, 14)
                    .padding(.horizontal, 16)

                Spacer()

                if let dist = store.hoverDistanceMeters, !store.splitCompareEnabled {
                    HStack(spacing: 6) {
                        Image(systemName: store.hoverIsGround ? "figure.walk" : "scope")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.cyan)
                        Text(
                            store.hoverIsGround
                                ? String(format: "Click road to move · %.1f m", dist)
                                : String(format: "3D surface · %.1f m", dist)
                        )
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.95))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .smokedGlass(Capsule())
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
                }

                if let notice = store.exportNotice {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(red: 0.35, green: 0.94, blue: 0.62))
                        Text(notice)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .smokedGlass(Capsule(), stroke: Color(red: 0.35, green: 0.94, blue: 0.62).opacity(0.75))
                    .padding(.bottom, 8)
                }

                if let err = store.errorMessage {
                    Text(err)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.82), in: Capsule())
                        .padding(.bottom, 8)
                }

                bottomHUD
                    .padding(.bottom, 16)
                    .padding(.horizontal, 16)
            }
        }
    }

    private var topHUD: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "binoculars.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.cyan)

                    VStack(alignment: .leading, spacing: 1) {
                        if let stop = store.activeStop {
                            HStack(spacing: 8) {
                                Text(String(format: "%.6f, %.6f", stop.lat, stop.lon))
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                                if let alt = store.activeMeshAlt {
                                    Text(String(format: "%.0f m", alt))
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(Color.cyan.opacity(0.9))
                                }
                                if let mesh = store.activeMesh {
                                    Text(String(format: "%.1fk △", Double(mesh.triangleCount) / 1000.0))
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(Color(red: 0.35, green: 0.94, blue: 0.62).opacity(0.92))
                                }
                            }
                            Text("Tile \(stop.tileKey) · \(stop.fullDateLabel) · #\(stop.imdataId)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                        } else {
                            Text("Look Around")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            Text(store.statusText)
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }

                    if store.isLoadingPano || store.isLoadingTile {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.8)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .smokedGlass(RoundedRectangle(cornerRadius: 12, style: .continuous))

                if store.availableEras.count >= 2 {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))

                        ForEach(store.availableEras) { era in
                            let isSelected = era.eraKey == store.activeStop?.eraKey
                            let isCompared = store.splitCompareEnabled
                                && era.eraKey == store.comparisonStop?.eraKey
                            Button {
                                store.switchToEra(era)
                            } label: {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(Color(LookAroundStopsOverlayRenderer.color(forYear: era.year)))
                                        .frame(width: 6, height: 6)
                                    Text(era.label)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    isSelected
                                        ? Color.cyan.opacity(0.35)
                                        : (isCompared ? Color.orange.opacity(0.32) : Color.white.opacity(0.09)),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            isSelected
                                                ? Color.cyan.opacity(0.85)
                                                : (isCompared ? Color.orange.opacity(0.85) : Color.clear),
                                            lineWidth: 1
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        Divider()
                            .frame(height: 14)
                            .overlay(.white.opacity(0.22))

                        Button {
                            store.toggleSplitCompare()
                        } label: {
                            Label(
                                store.splitCompareEnabled ? "Exit Split" : "Split Compare",
                                systemImage: "rectangle.split.2x1"
                            )
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                store.splitCompareEnabled
                                    ? Color.orange.opacity(0.88)
                                    : Color.white.opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .smokedGlass(Capsule())
                }
            }

            Spacer()

            HStack(spacing: 8) {
                Button {
                    store.faceNorth()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color(red: 1.0, green: 0.34, blue: 0.32))
                            .rotationEffect(.degrees(-store.camera.headingDeg))
                        Text(String(format: "%03.0f° %@", store.camera.headingDeg, store.camera.compassCardinal))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .smokedGlass(Capsule())
                }
                .buttonStyle(.plain)
                .help("Click to face True North (⌘N)")

                if let lod = store.loadedLod {
                    Text(lod <= 2 ? "HD · LOD \(lod)" : "Preview · LOD \(lod)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(lod <= 2 ? Color(red: 0.35, green: 0.94, blue: 0.56) : Color.yellow)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .smokedGlass(Capsule())
                }

                Button {
                    if let stop = store.activeStop {
                        latInput = String(format: "%.6f", stop.lat)
                        lonInput = String(format: "%.6f", stop.lon)
                    }
                    showCoordPopover.toggle()
                } label: {
                    Image(systemName: "mappin.and.ellipse")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .smokedGlass(Circle())
                }
                .buttonStyle(.plain)
                .help("Jump to latitude / longitude")
                .popover(isPresented: $showCoordPopover, arrowEdge: .bottom) {
                    coordinatePopover
                }

                Button {
                    store.showDepthMesh.toggle()
                } label: {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(store.showDepthMesh ? Color(red: 0.25, green: 0.94, blue: 0.88) : .white)
                        .frame(width: 30, height: 30)
                        .smokedGlass(
                            Circle(),
                            stroke: store.showDepthMesh
                                ? Color(red: 0.25, green: 0.94, blue: 0.88).opacity(0.85)
                                : .white.opacity(0.18)
                        )
                }
                .buttonStyle(.plain)
                .disabled(store.activeMesh == nil)
                .opacity(store.activeMesh == nil ? 0.45 : 1.0)
                .help("Overlay decoded MCP4 Edgebreaker 3D depth mesh wireframe (M)")

                Button {
                    store.exportActiveMesh()
                } label: {
                    Group {
                        if store.isExportingMesh {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.72)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .smokedGlass(Circle())
                }
                .buttonStyle(.plain)
                .disabled(store.activeMesh == nil || store.isExportingMesh)
                .opacity(store.activeMesh == nil ? 0.45 : 1.0)
                .help("Export decoded 3D mesh (.obj + RGB-colored .ply)")

                Button {
                    store.debugSeams.toggle()
                } label: {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(store.debugSeams ? Color.yellow : .white)
                        .frame(width: 30, height: 30)
                        .smokedGlass(
                            Circle(),
                            stroke: store.debugSeams ? Color.yellow.opacity(0.85) : .white.opacity(0.18)
                        )
                }
                .buttonStyle(.plain)
                .help("Highlight Apple's 6 asymmetric cubemap faces (⇧⌘D)")

                Button {
                    store.openArchiveFolder()
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .smokedGlass(Circle())
                }
                .buttonStyle(.plain)
                .help("Open offline Look Around export folder (⌘O)")

                Button {
                    store.showMapSidebar.toggle()
                } label: {
                    Image(systemName: "map")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(store.showMapSidebar ? Color.cyan : .white)
                        .frame(width: 30, height: 30)
                        .smokedGlass(
                            Circle(),
                            stroke: store.showMapSidebar ? Color.cyan.opacity(0.82) : .white.opacity(0.18)
                        )
                }
                .buttonStyle(.plain)
                .help("Toggle coverage map sidebar (⌘M)")
            }
        }
    }

    private var bottomHUD: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Button {
                    store.stepBackward()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 26)
                }
                .buttonStyle(.plain)
                .help("Step backward along street (↓ / S)")

                Button {
                    store.stepForward()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                        Text("Walk")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Step forward along view direction (↑ / W / click on road)")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .smokedGlass(Capsule())

            HStack(spacing: 6) {
                Button {
                    store.zoomFov(delta: 8.0)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Text(String(format: "%.0f°", store.camera.fovDeg))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 34)

                Button {
                    store.zoomFov(delta: -8.0)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .smokedGlass(Capsule())

            HStack(spacing: 4) {
                ForEach(LookAroundPreset.all) { preset in
                    Button {
                        store.explore(preset: preset)
                    } label: {
                        Text(preset.name)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Explore \(preset.name) (\(preset.subtitle))")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .smokedGlass(Capsule())
        }
    }

    private func splitCurtainOverlay(leftStop: LookAroundStop, rightStop: LookAroundStop) -> some View {
        GeometryReader { geo in
            let xPos = geo.size.width * store.splitPosition
            ZStack {
                HStack {
                    Text(leftStop.fullDateLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.orange.opacity(0.88), in: Capsule())
                    Spacer()
                    Text(rightStop.fullDateLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.cyan.opacity(0.88), in: Capsule())
                }
                .padding(.horizontal, 18)
                .position(x: geo.size.width * 0.5, y: geo.size.height - 70)

                ZStack {
                    Circle()
                        .fill(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.85))
                        .frame(width: 34, height: 34)
                        .overlay(Circle().strokeBorder(.white.opacity(0.92), lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.45), radius: 6)
                    Image(systemName: "chevron.left.chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                }
                .frame(width: 48, height: geo.size.height)
                .contentShape(Rectangle())
                .position(x: xPos, y: geo.size.height * 0.5)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let nx = Double(value.location.x / max(geo.size.width, 1))
                            store.splitPosition = min(max(nx, 0.06), 0.94)
                        }
                )
            }
        }
    }

    private var coordinatePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Jump to Coordinates")
                .font(.system(size: 13, weight: .semibold))
            HStack {
                TextField("Latitude", text: $latInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 110)
                TextField("Longitude", text: $lonInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 110)
            }
            HStack {
                Spacer()
                Button("Explore") {
                    if let lat = Double(latInput.trimmingCharacters(in: .whitespaces)),
                       let lon = Double(lonInput.trimmingCharacters(in: .whitespaces))
                    {
                        showCoordPopover = false
                        store.explore(lat: lat, lon: lon)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
    }

    // MARK: - Right Sidebar: Interactive Coverage Map + Stop Inspector

    private var mapSidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Coverage Map")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("\(store.totalStopCount) stops · \(store.tilesByKey.count) tile(s)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Spacer()
                Button {
                    store.recenterMapOnActiveStop()
                } label: {
                    Image(systemName: "scope")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 24, height: 22)
                        .background(Color.white.opacity(0.08), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Center map on current panorama")

                Button {
                    store.autoScanCoverage.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.autoScanCoverage ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Auto")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(store.autoScanCoverage ? Color.cyan : .white.opacity(0.6))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        store.autoScanCoverage ? Color.cyan.opacity(0.18) : Color.white.opacity(0.08),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            store.autoScanCoverage ? Color.cyan.opacity(0.65) : .white.opacity(0.14),
                            lineWidth: 1
                        )
                    )
                }
                .buttonStyle(.plain)
                .help("Automatically scan Look Around street coverage as you pan/zoom the map")

                Picker("", selection: $mapStyle) {
                    ForEach(LookAroundMapStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 148)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.04))

            ZStack(alignment: .top) {
                LookAroundMapView(store: store, mapStyle: mapStyle)
                    .frame(minHeight: 280, maxHeight: .infinity)

                if store.isScanningCoverage {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.72)
                        Text(
                            store.mapScanIsOverviewProbe
                                ? "Probing \(store.scanningTileCount) spot(s)…"
                                : "Scanning \(store.scanningTileCount) tile(s)…"
                        )
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .smokedGlass(Capsule())
                    .padding(.top, 10)
                } else if store.mapZoomTooWideForScan && store.autoScanCoverage {
                    Button {
                        store.requestMapZoomToScan()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus.magnifyingglass")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.cyan)
                            Text("Zoom in to scan streets")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .smokedGlass(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                    .help("Zoom into town scale to discover every explorable Look Around street")
                } else if store.mapScanIsOverviewProbe && store.autoScanCoverage {
                    Button {
                        store.requestMapZoomToScan()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus.magnifyingglass")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.cyan)
                            Text("Overview · Zoom in for all streets")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .smokedGlass(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                    .help("Sparse regional probe active — zoom in to fill in every single street")
                } else if store.mapViewHasNoCoverage && store.autoScanCoverage {
                    Text("No Look Around coverage here")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .smokedGlass(Capsule())
                        .padding(.top, 10)
                }
            }

            HStack(spacing: 12) {
                legendDot(color: LookAroundStopsOverlayRenderer.color(forYear: 2026), label: "2025–26")
                legendDot(color: LookAroundStopsOverlayRenderer.color(forYear: 2023), label: "2023–24")
                legendDot(color: LookAroundStopsOverlayRenderer.color(forYear: 2021), label: "2021–22")
                legendDot(color: LookAroundStopsOverlayRenderer.color(forYear: 2019), label: "2019–20")
                Spacer()
                HStack(spacing: 4) {
                    Circle()
                        .strokeBorder(.white, lineWidth: 1.5)
                        .frame(width: 7, height: 7)
                    Text("Local")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.03))

            Divider().overlay(.white.opacity(0.1))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Nearby Capture Stops")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                    Spacer()
                    Text(store.statusText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.58))
                        .lineLimit(1)
                }

                if store.nearbyTargets.isEmpty {
                    Text("Click any stop dot or anywhere on the map to load Look Around imagery.")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.vertical, 6)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(store.nearbyTargets) { target in
                                Button {
                                    store.selectStop(target.stop, alignHeadingToRig: false, recenterMap: false)
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(Color(LookAroundStopsOverlayRenderer.color(forYear: target.stop.captureYear)))
                                            .frame(width: 8, height: 8)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(target.stop.fullDateLabel)
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(.white)
                                            Text(String(format: "%.0f m · %03.0f° · #%llu", target.distanceMeters, target.bearingDeg, target.stop.imdataId))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.58))
                                        }
                                        Spacer()
                                        if target.stop.hasLocalImagery {
                                            Image(systemName: "internaldrive")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.cyan)
                                        }
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.4))
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 165)
                }
            }
            .padding(12)
            .background(Color(red: 0.06, green: 0.08, blue: 0.12))
        }
    }

    private func legendDot(color: NSColor, label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color(color))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.7))
        }
    }
}
