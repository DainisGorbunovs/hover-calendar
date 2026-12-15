import AppKit
import Foundation
import HoverCalendarKit
import simd

struct FlyoverPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let lat: Double
    let lon: Double
    let defaultZoom: UInt32
    let defaultRadius: UInt32
    let initialYawDeg: Float
    let initialPitchDeg: Float
    let initialDistance: Float
    let initialTargetHeight: Float

    static let curated: [FlyoverPreset] = [
        FlyoverPreset(
            id: "vauxhall",
            title: "Vauxhall",
            subtitle: "London · h=0/h=1 Skyscrapers",
            lat: 51.48395, lon: -0.12772,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: 35, initialPitchDeg: 30, initialDistance: 360, initialTargetHeight: 55
        ),
        FlyoverPreset(
            id: "westminster",
            title: "Westminster",
            subtitle: "Big Ben & Parliament",
            lat: 51.5007, lon: -0.1246,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: -45, initialPitchDeg: 28, initialDistance: 340, initialTargetHeight: 35
        ),
        FlyoverPreset(
            id: "shard",
            title: "The Shard",
            subtitle: "London Bridge · 309 m",
            lat: 51.5045, lon: -0.0865,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: 25, initialPitchDeg: 28, initialDistance: 460, initialTargetHeight: 90
        ),
        FlyoverPreset(
            id: "manhattan",
            title: "Midtown NYC",
            subtitle: "Empire State Building",
            lat: 40.7484, lon: -73.9857,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: -35, initialPitchDeg: 22, initialDistance: 640, initialTargetHeight: 155
        ),
        FlyoverPreset(
            id: "wtc",
            title: "Lower NYC",
            subtitle: "One World Trade Center",
            lat: 40.7127, lon: -74.0134,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: 55, initialPitchDeg: 27, initialDistance: 540, initialTargetHeight: 120
        ),
        FlyoverPreset(
            id: "sf",
            title: "San Francisco",
            subtitle: "Transamerica & Financial District",
            lat: 37.7952, lon: -122.4028,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: 40, initialPitchDeg: 28, initialDistance: 440, initialTargetHeight: 75
        ),
        FlyoverPreset(
            id: "paris",
            title: "Paris",
            subtitle: "Eiffel Tower & Champ de Mars",
            lat: 48.8584, lon: 2.2945,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: -50, initialPitchDeg: 26, initialDistance: 480, initialTargetHeight: 85
        ),
        FlyoverPreset(
            id: "tokyo",
            title: "Tokyo",
            subtitle: "Tokyo Tower & Minato",
            lat: 35.6586, lon: 139.7454,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: 30, initialPitchDeg: 28, initialDistance: 460, initialTargetHeight: 85
        ),
        FlyoverPreset(
            id: "rome",
            title: "Rome",
            subtitle: "Colosseum & Forum",
            lat: 41.8902, lon: 12.4922,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: -30, initialPitchDeg: 32, initialDistance: 360, initialTargetHeight: 30
        ),
        FlyoverPreset(
            id: "yosemite",
            title: "Yosemite",
            subtitle: "Half Dome Granite Monolith",
            lat: 37.7459, lon: -119.5332,
            defaultZoom: 15, defaultRadius: 1,
            initialYawDeg: -60, initialPitchDeg: 25, initialDistance: 1400, initialTargetHeight: 240
        ),
    ]
}

enum FlyoverRenderMode: Int32, CaseIterable, Identifiable {
    case photogrammetry = 0
    case xrayOctree = 1
    case wireframe = 2
    case elevation = 3

    var id: Int32 { rawValue }
    var label: String {
        switch self {
        case .photogrammetry: return "3D"
        case .xrayOctree: return "4D h"
        case .wireframe: return "Wire"
        case .elevation: return "Elev"
        }
    }
    var helpText: String {
        switch self {
        case .photogrammetry: return "Textured C3M HEIC photogrammetry"
        case .xrayOctree: return "Color-code 4D octree altitude slices (h=0 ground vs h=1+ skyscrapers)"
        case .wireframe: return "Edgebreaker triangle mesh wireframe overlay"
        case .elevation: return "Relative height colormap"
        }
    }
}

enum FlyoverHeightFilter: Int, CaseIterable, Identifiable {
    case all = 0
    case groundOnly = 1
    case skyscrapersOnly = 2

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .all: return "All h"
        case .groundOnly: return "h=0"
        case .skyscrapersOnly: return "h>0"
        }
    }
}

@MainActor
final class FlyoverStore: ObservableObject {
    private let client: FfiLiveFlyoverClient?

    @Published var anchorLat: Double = FlyoverPreset.curated[0].lat
    @Published var anchorLon: Double = FlyoverPreset.curated[0].lon
    @Published var anchorAltWgs84: Double = 55.0
    @Published var locationTitle: String = FlyoverPreset.curated[0].title

    @Published var detailZoom: UInt32 = 17
    @Published var gridRadius: UInt32 = 1
    @Published var renderMode: FlyoverRenderMode = .photogrammetry
    @Published var heightFilter: FlyoverHeightFilter = .all
    @Published var autoOrbit: Bool = false
    @Published var showMapSidebar: Bool = true
    @Published var sunAzimuthDeg: Float = 215
    @Published var sunElevationDeg: Float = 42

    // Camera state (ENU: +X = East, +Y = North, +Z = Up)
    @Published var cameraYawDeg: Float = FlyoverPreset.curated[0].initialYawDeg
    @Published var cameraPitchDeg: Float = FlyoverPreset.curated[0].initialPitchDeg
    @Published var cameraDistance: Float = FlyoverPreset.curated[0].initialDistance
    @Published var cameraTargetEnu: SIMD3<Float> = SIMD3<Float>(0, 0, FlyoverPreset.curated[0].initialTargetHeight)

    @Published var activeRegion: FfiFlyoverRegion?
    @Published var allRegions: [FfiFlyoverRegion] = []
    @Published var discoveredKeys: [FfiFlyoverTileKey] = []
    @Published var loadedTiles: [FfiFlyoverTileMesh] = []
    @Published var isLoading: Bool = false
    @Published var statusText: String = "Initializing Flyover 3D…"
    @Published var exportNotice: String?
    @Published var sceneRevision: UInt64 = 0

    private var loadGeneration: UInt64 = 0
    private var loadTask: Task<Void, Never>?

    var totalVertices: Int {
        loadedTiles.reduce(0) { $0 + Int($1.vertexCount) }
    }

    var totalTriangles: Int {
        loadedTiles.reduce(0) { $0 + Int($1.triangleCount) }
    }

    var skyscraperTileCount: Int {
        loadedTiles.filter { $0.key.h > 0 }.count
    }

    var elevationSpanMeters: (Float, Float) {
        guard !loadedTiles.isEmpty else { return (0, 120) }
        let lo = loadedTiles.map(\.minUpM).min() ?? 0
        let hi = loadedTiles.map(\.maxUpM).max() ?? 120
        return (lo, max(hi, lo + 10))
    }

    init() {
        do {
            self.client = try FfiLiveFlyoverClient()
        } catch {
            self.client = nil
            self.statusText = "Flyover client init failed: \(error.localizedDescription)"
        }
        loadRegionsCatalog()
    }

    func loadRegionsCatalog() {
        guard let client else { return }
        Task { [weak self] in
            let regions = await Task.detached(priority: .utility) {
                try? client.listRegions()
            }.value
            guard let self, let regions else { return }
            self.allRegions = regions
        }
    }

    func selectPreset(_ preset: FlyoverPreset) {
        locationTitle = preset.title
        detailZoom = preset.defaultZoom
        gridRadius = preset.defaultRadius
        cameraYawDeg = preset.initialYawDeg
        cameraPitchDeg = preset.initialPitchDeg
        cameraDistance = preset.initialDistance
        cameraTargetEnu = SIMD3<Float>(0, 0, preset.initialTargetHeight)
        loadLocation(lat: preset.lat, lon: preset.lon, title: preset.title)
    }

    func jumpTo(lat: Double, lon: Double, title: String? = nil) {
        let label = title ?? String(format: "%.4f°, %.4f°", lat, lon)
        locationTitle = label
        cameraTargetEnu = SIMD3<Float>(0, 0, 50)
        cameraDistance = detailZoom >= 18 ? 220 : (detailZoom <= 15 ? 1100 : 400)
        loadLocation(lat: lat, lon: lon, title: label)
    }

    func reloadCurrentLocation() {
        loadLocation(lat: anchorLat, lon: anchorLon, title: locationTitle)
    }

    func resetCamera() {
        let span = elevationSpanMeters
        cameraTargetEnu = SIMD3<Float>(0, 0, max(25, (span.0 + span.1) * 0.35))
        cameraPitchDeg = 28
        cameraDistance = detailZoom >= 18 ? 240 : (detailZoom <= 15 ? 1200 : 420)
    }

    func loadLocation(lat: Double, lon: Double, title: String) {
        guard let client else { return }
        loadTask?.cancel()
        loadGeneration &+= 1
        let gen = loadGeneration
        let zoom = detailZoom
        let radius = gridRadius

        anchorLat = lat
        anchorLon = lon
        locationTitle = title
        loadedTiles = []
        discoveredKeys = []
        isLoading = true
        statusText = "Querying C3MM octree for \(title) (z=\(zoom))…"
        sceneRevision &+= 1

        loadTask = Task { [weak self] in
            do {
                let discovery = try await Task.detached(priority: .userInitiated) {
                    try client.discoverTilesAround(
                        lat: lat, lon: lon, targetZ: zoom, radiusTiles: radius
                    )
                }.value
                guard let self, !Task.isCancelled, self.loadGeneration == gen else { return }

                let keys = discovery.tiles
                self.activeRegion = discovery.region
                self.discoveredKeys = keys
                if keys.isEmpty {
                    self.isLoading = false
                    self.statusText = "No Apple Flyover 3D coverage at \(title)"
                    return
                }
                let hCount = keys.filter { $0.h > 0 }.count
                self.statusText = "Streaming \(keys.count) tiles (\(hCount) h>0 skyscrapers)…"

                // Stream center-outward in batches of 6 so the centerpiece appears almost immediately.
                let firstBatchSize = min(4, keys.count)
                let firstKeys = Array(keys[0..<firstBatchSize])
                let (groundAlt, firstAligned) = await Task.detached(priority: .userInitiated) {
                    let probe = client.fetchTilesBatch(
                        keys: firstKeys,
                        anchorLat: lat,
                        anchorLon: lon,
                        anchorAltM: 0.0
                    )
                    let alt = probe.map(\.originAltWgs84M).min() ?? 45.0
                    let aligned = client.fetchTilesBatch(
                        keys: firstKeys,
                        anchorLat: lat,
                        anchorLon: lon,
                        anchorAltM: alt
                    )
                    return (alt, aligned)
                }.value
                guard !Task.isCancelled, self.loadGeneration == gen else { return }

                self.anchorAltWgs84 = groundAlt
                self.loadedTiles = firstAligned
                self.sceneRevision &+= 1
                self.statusText = "Loaded \(self.loadedTiles.count)/\(keys.count) tiles…"

                var offset = firstBatchSize
                while offset < keys.count {
                    if Task.isCancelled || self.loadGeneration != gen { return }
                    let end = min(offset + 6, keys.count)
                    let slice = Array(keys[offset..<end])
                    let batch = await Task.detached(priority: .userInitiated) {
                        client.fetchTilesBatch(
                            keys: slice,
                            anchorLat: lat,
                            anchorLon: lon,
                            anchorAltM: groundAlt
                        )
                    }.value
                    if Task.isCancelled || self.loadGeneration != gen { return }
                    self.loadedTiles.append(contentsOf: batch)
                    self.sceneRevision &+= 1
                    self.statusText = "Loaded \(self.loadedTiles.count)/\(keys.count) tiles…"
                    offset = end
                }

                self.isLoading = false
                let totalH = self.skyscraperTileCount
                self.statusText = "\(self.loadedTiles.count) tiles · \(self.totalTriangles.formatted()) tris · \(totalH) h>0 skyscraper tiles"
            } catch {
                guard let self, !Task.isCancelled, self.loadGeneration == gen else { return }
                self.isLoading = false
                self.statusText = "Flyover error: \(error.localizedDescription)"
            }
        }
    }

    /// Blocking load used exclusively by headless `--render-preview`.
    func loadBlockingForPreview(preset: FlyoverPreset) {
        guard let client else { return }
        locationTitle = preset.title
        anchorLat = preset.lat
        anchorLon = preset.lon
        detailZoom = preset.defaultZoom
        gridRadius = preset.defaultRadius
        cameraYawDeg = preset.initialYawDeg
        cameraPitchDeg = preset.initialPitchDeg
        cameraDistance = preset.initialDistance
        cameraTargetEnu = SIMD3<Float>(0, 0, preset.initialTargetHeight)

        guard let discovery = try? client.discoverTilesAround(
            lat: preset.lat, lon: preset.lon, targetZ: preset.defaultZoom, radiusTiles: preset.defaultRadius
        ), !discovery.tiles.isEmpty else {
            return
        }
        activeRegion = discovery.region
        discoveredKeys = discovery.tiles
        let probe = client.fetchTilesBatch(
            keys: Array(discovery.tiles.prefix(3)),
            anchorLat: preset.lat,
            anchorLon: preset.lon,
            anchorAltM: 0.0
        )
        let groundAlt = probe.map(\.originAltWgs84M).min() ?? 45.0
        anchorAltWgs84 = groundAlt
        loadedTiles = client.fetchTilesBatch(
            keys: discovery.tiles,
            anchorLat: preset.lat,
            anchorLon: preset.lon,
            anchorAltM: groundAlt
        )
        sceneRevision &+= 1
    }

    func exportCurrentScene() {
        guard let client, !loadedTiles.isEmpty else { return }
        let keys = loadedTiles.map(\.key)
        let lat = anchorLat
        let lon = anchorLon
        let alt = anchorAltWgs84
        let zoom = detailZoom
        let safeName = locationTitle
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let stem = "flyover-\(safeName.isEmpty ? "scene" : safeName)-z\(zoom)"

        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let outDir = desktop.appendingPathComponent("Flyover3D-\(safeName.isEmpty ? "export" : safeName)-z\(zoom)")

        exportNotice = "Exporting .obj + .mtl + .png + .ply…"
        Task { [weak self] in
            do {
                let objPath = try await Task.detached(priority: .userInitiated) {
                    try client.exportSceneFiles(
                        keys: keys,
                        anchorLat: lat,
                        anchorLon: lon,
                        anchorAltM: alt,
                        outDir: outDir.path,
                        stem: stem
                    )
                }.value
                guard let self else { return }
                self.exportNotice = "Exported to \(outDir.lastPathComponent)/"
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: objPath)])
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self.exportNotice = nil
            } catch {
                self?.exportNotice = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}
