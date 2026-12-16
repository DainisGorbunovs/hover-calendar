import AppKit
import Foundation
import HoverCalendarKit
import UniformTypeIdentifiers
import os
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
            id: "sutton",
            title: "Sutton",
            subtitle: "London · Clean 2026 Street Panos",
            lat: 51.360616, lon: -0.190938,
            defaultZoom: 17, defaultRadius: 1,
            initialYawDeg: 25, initialPitchDeg: 32, initialDistance: 260, initialTargetHeight: 28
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
    private let muninClient: FfiLiveMuninClient?
    let localizer = FlyoverLocalizer()
    weak var renderer: FlyoverMetalRenderer?

    @Published var anchorLat: Double = FlyoverPreset.curated[0].lat
    @Published var anchorLon: Double = FlyoverPreset.curated[0].lon
    @Published var anchorAltWgs84: Double = 55.0
    @Published var locationTitle: String = FlyoverPreset.curated[0].title

    @Published var detailZoom: UInt32 = 20
    @Published var useMultiLod: Bool = true
    @Published var gridRadius: UInt32 = 1
    @Published var renderMode: FlyoverRenderMode = .photogrammetry
    @Published var heightFilter: FlyoverHeightFilter = .all
    @Published var autoOrbit: Bool = false
    @Published var showMapSidebar: Bool = true
    @Published var showStreetNodes: Bool = true
    @Published var sunAzimuthDeg: Float = 215
    @Published var sunElevationDeg: Float = 42

    // Orbit camera state (ENU: +X = East, +Y = North, +Z = Up)
    @Published var cameraYawDeg: Float = FlyoverPreset.curated[0].initialYawDeg
    @Published var cameraPitchDeg: Float = FlyoverPreset.curated[0].initialPitchDeg
    @Published var cameraDistance: Float = FlyoverPreset.curated[0].initialDistance
    @Published var cameraTargetEnu: SIMD3<Float> = SIMD3<Float>(0, 0, FlyoverPreset.curated[0].initialTargetHeight)

    // Free 6-DoF camera (active in Free-Fly, Street View, OR Solved Photo Localization mode)
    @Published var freeCameraPose: FreeCameraPose? {
        didSet { freeCameraRevision &+= 1 }
    }
    var freeCameraRevision: UInt64 = 0

    // Continuous Street-to-Sky Free-Fly, Instant 4K MCP4 Projective Street World & Optional 3DGS
    @Published var freeFlyMode: Bool = false
    @Published var showStreetMesh: Bool = true
    @Published var loadedStreetMeshCount: Int = 0
    @Published var isStreamingStreetMesh: Bool = false
    @Published var streetMeshSurveyDate: String?
    @Published var showSplatPanel: Bool = false
    @Published var showGaussianSplat: Bool = false
    @Published var splatStandaloneMode: Bool = false
    @Published var splatBlendAlpha: Float = 1.0
    @Published var splatSplitEnabled: Bool = false
    @Published var splatSplitPosition: Float = 0.55
    @Published var isBakingSplat: Bool = false
    @Published var splatBakeProgress: Double = 0
    @Published var splatStatus: String?
    @Published var splatGaussianCount: Int = 0
    @Published var splatPsnrDb: Float = 0
    @Published var splatSurveyDate: String?
    @Published var splatLoadedFromCache: Bool = false
    var splatSampleStreetPose: FreeCameraPose?
    var splatSampleBirdsEyePose: FreeCameraPose?

    // Unified Look Around Street View integration
    @Published var streetNodes: [StreetCaptureNode] = []
    @Published var streetNodesRevision: UInt64 = 0
    @Published var activeStreetPano: ActiveStreetPano?
    @Published var streetOverlayAlpha: Float = 0.78
    @Published var streetLoadingStatus: String?

    // 6-DoF "Locate Photo…" workflow state
    @Published var showLocatePanel: Bool = false
    @Published var queryPhotoImage: CGImage?
    @Published var queryPhotoName: String?
    @Published var queryPhotoRevision: UInt64 = 0
    @Published var queryPhotoOverlayAlpha: Float = 0.55
    @Published var isLocalizing: Bool = false
    @Published var localizeStatus: String?
    @Published var localizationResult: LocalizationResult?
    @Published var manualPairs: [ManualLandmarkPair] = []
    @Published var isPicking3DLandmark: Bool = false
    @Published var pendingManualPairIndex: Int?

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
    private var streetTask: Task<Void, Never>?
    private var streetMeshStreamTask: Task<Void, Never>?
    private var tsdfFusionTask: Task<Void, Never>?
    private var lastTsdfStopIds: Set<UInt64> = []
    private var allStreetStops: [StreetCaptureNode] = []
    private var inFlightStreetMeshIds: Set<UInt64> = []
    private var pendingStreetEyeSnapStopId: UInt64?
    private var splatBakeTask: Task<Void, Never>?
    private var splatCancelFlag = OSAllocatedUnfairLock(initialState: false)

    var liveMuninClient: FfiLiveMuninClient? { muninClient }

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
        self.muninClient = try? FfiLiveMuninClient(archiveRoots: [])
        loadRegionsCatalog()
    }

    func attachRenderer(_ renderer: FlyoverMetalRenderer) {
        self.renderer = renderer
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
        exitFreeFlyMode()
        exitStreetView()
        clearLocalizationOverlay()
        clearGaussianSplat()
        clearStreetMeshState()
        locationTitle = preset.title
        useMultiLod = preset.defaultZoom >= 17
        detailZoom = useMultiLod ? 20 : preset.defaultZoom
        gridRadius = preset.defaultRadius
        cameraYawDeg = preset.initialYawDeg
        cameraPitchDeg = preset.initialPitchDeg
        cameraDistance = preset.initialDistance
        cameraTargetEnu = SIMD3<Float>(0, 0, preset.initialTargetHeight)
        loadLocation(lat: preset.lat, lon: preset.lon, title: preset.title)
    }

    func jumpTo(lat: Double, lon: Double, title: String? = nil) {
        exitFreeFlyMode()
        exitStreetView()
        clearLocalizationOverlay()
        clearGaussianSplat()
        clearStreetMeshState()
        let label = title ?? String(format: "%.4f°, %.4f°", lat, lon)
        locationTitle = label
        cameraTargetEnu = SIMD3<Float>(0, 0, 50)
        cameraDistance = detailZoom >= 18 ? 220 : (detailZoom <= 15 ? 1100 : 400)
        loadLocation(lat: lat, lon: lon, title: label)
    }

    func reloadCurrentLocation() {
        exitStreetView()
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
        let multiLod = useMultiLod
        let radius = gridRadius

        anchorLat = lat
        anchorLon = lon
        locationTitle = title
        loadedTiles = []
        discoveredKeys = []
        streetNodes = []
        allStreetStops = []
        streetNodesRevision &+= 1
        isLoading = true
        statusText = multiLod
            ? "Querying Multi-LOD C3MM octree for \(title) (z20 core → z17 skyline)…"
            : "Querying C3MM octree for \(title) (z=\(zoom))…"
        sceneRevision &+= 1

        loadTask = Task { [weak self] in
            do {
                let discovery = try await Task.detached(priority: .userInitiated) {
                    if multiLod {
                        return try client.discoverMultilodTilesAround(
                            lat: lat, lon: lon, maxZ: zoom, outerRadiusTiles: radius, coreRadiusM: 65.0
                        )
                    } else {
                        return try client.discoverTilesAround(
                            lat: lat, lon: lon, targetZ: zoom, radiusTiles: radius
                        )
                    }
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
                let zMaxLoaded = keys.map(\.z).max() ?? zoom
                self.statusText = "Streaming \(keys.count) tiles (z\(zMaxLoaded) max · \(hCount) h>0)…"

                let firstBatchSize = min(12, keys.count)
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

                // Stream Look Around style=57 street orbs for this area in parallel!
                self.loadStreetNodesForCurrentAnchor(gen: gen)

                var offset = firstBatchSize
                while offset < keys.count {
                    if Task.isCancelled || self.loadGeneration != gen { return }
                    let end = min(offset + 16, keys.count)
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
                self.statusText = "\(self.loadedTiles.count) tiles · \(self.totalTriangles.formatted()) tris · \(totalH) h>0"
                self.reprojectStreetNodeHeights()
                self.tryLoadCachedSplatForCurrentLocation()
            } catch {
                guard let self, !Task.isCancelled, self.loadGeneration == gen else { return }
                self.isLoading = false
                self.statusText = "Flyover error: \(error.localizedDescription)"
            }
        }
    }

    // -----------------------------------------------------------------------
    // Continuous Street-to-Sky Free-Fly & Photorealistic 3D Gaussian Splats
    // -----------------------------------------------------------------------

    func toggleFreeFlyMode() {
        if freeFlyMode {
            exitFreeFlyMode()
        } else {
            enterFreeFlyMode()
        }
    }

    func enterFreeFlyMode(pose: FreeCameraPose? = nil) {
        exitStreetView()
        autoOrbit = false
        let startPose = pose ?? renderer?.currentEffectiveCameraPose() ?? FreeCameraPose.fromYawPitchRoll(
            eye: SIMD3<Float>(0, -140, max(30, elevationSpanMeters.0 + 60)),
            yawDeg: 0, pitchDeg: -22, fovYDeg: 58
        )
        freeFlyMode = true
        freeCameraPose = startPose
        startStreetMeshStreamer()
        showTransientNotice("4K Street ↔ Sky Free-Fly ON · WASD move · E/Space ↑ · Q/C ↓ · Drag look · F/Esc exit")
    }

    func exitFreeFlyMode() {
        guard freeFlyMode else { return }
        if let cur = renderer?.freeCameraPose {
            // Smoothly hand off back to orbit camera looking ahead of where you flew
            let lookTarget = cur.eye + cur.forward * 140.0
            cameraTargetEnu = SIMD3<Float>(lookTarget.x, lookTarget.y, max(elevationSpanMeters.0, lookTarget.z))
            cameraYawDeg = cur.yawDeg
            cameraPitchDeg = max(12.0, min(75.0, -cur.pitchDeg))
            cameraDistance = max(60.0, min(800.0, length(cur.eye - cameraTargetEnu)))
            renderer?.snapCamera(
                yawDeg: cameraYawDeg, pitchDeg: cameraPitchDeg,
                distance: cameraDistance, target: cameraTargetEnu
            )
        }
        renderer?.heldMoveKeys.removeAll()
        freeFlyMode = false
        freeCameraPose = nil
    }

    func flyToStreetNode(_ node: StreetCaptureNode) {
        pendingStreetEyeSnapStopId = node.stop.imdataId
        streetMeshSurveyDate = String(node.stop.capturedIso.prefix(10))
        let p = FreeCameraPose.fromYawPitchRoll(
            eye: node.positionEnu - SIMD3<Float>(0, 0, 2.6),
            yawDeg: Float(node.stop.headingDeg),
            pitchDeg: 5.0,
            fovYDeg: 62.0
        )
        enterFreeFlyMode(pose: p)
    }

    func flyToStreetLevel(preferBakedSplat: Bool = false) {
        if preferBakedSplat, showGaussianSplat, splatGaussianCount > 0,
           let sp = splatSampleStreetPose {
            enterFreeFlyMode(pose: sp)
            return
        }
        let pool = allStreetStops.isEmpty ? streetNodes : allStreetStops
        let ref: SIMD3<Float> = freeFlyMode
            ? (renderer?.currentEffectiveCameraPose().eye ?? cameraTargetEnu)
            : cameraTargetEnu
        if let nearest = pool.min(by: {
            hypot($0.positionEnu.x - ref.x, $0.positionEnu.y - ref.y)
                < hypot($1.positionEnu.x - ref.x, $1.positionEnu.y - ref.y)
        }) {
            flyToStreetNode(nearest)
        } else if let sp = splatSampleStreetPose {
            enterFreeFlyMode(pose: sp)
        } else {
            let p = FreeCameraPose.fromYawPitchRoll(
                eye: SIMD3<Float>(0, 0, elevationSpanMeters.0 + 6.0),
                yawDeg: cameraYawDeg, pitchDeg: 5.0, fovYDeg: 62.0
            )
            enterFreeFlyMode(pose: p)
        }
    }

    func toggleNearest360Photo() {
        if activeStreetPano != nil {
            let cur = renderer?.currentEffectiveCameraPose()
            enterFreeFlyMode(pose: cur)
            return
        }
        let pool = allStreetStops.isEmpty ? streetNodes : allStreetStops
        guard !pool.isEmpty else {
            showTransientNotice("No Look Around 360° stops in this area")
            return
        }
        let curPose = renderer?.currentEffectiveCameraPose()
        let ref = curPose?.eye ?? cameraTargetEnu
        let preferred: StreetCaptureNode?
        if let day = streetMeshSurveyDate,
           let sameDay = pool.filter({ $0.stop.capturedIso.hasPrefix(day) }).min(by: {
               hypot($0.positionEnu.x - ref.x, $0.positionEnu.y - ref.y)
                   < hypot($1.positionEnu.x - ref.x, $1.positionEnu.y - ref.y)
           }),
           hypot(sameDay.positionEnu.x - ref.x, sameDay.positionEnu.y - ref.y) < 35.0 {
            preferred = sameDay
        } else {
            preferred = pool.min(by: {
                hypot($0.positionEnu.x - ref.x, $0.positionEnu.y - ref.y)
                    < hypot($1.positionEnu.x - ref.x, $1.positionEnu.y - ref.y)
            })
        }
        if let target = preferred {
            enterStreetNode(target, preserveLook: curPose, initialAlpha: 1.0)
        }
    }

    // -----------------------------------------------------------------------
    // Instant 4K Watertight Projective Street Cubemap Streamer (C3M + MCP4 Dual-Depth)
    // -----------------------------------------------------------------------

    func clearStreetMeshState() {
        stopStreetMeshStreamer()
        tsdfFusionTask?.cancel()
        tsdfFusionTask = nil
        lastTsdfStopIds.removeAll()
        inFlightStreetMeshIds.removeAll()
        pendingStreetEyeSnapStopId = nil
        streetMeshSurveyDate = nil
        loadedStreetMeshCount = 0
        isStreamingStreetMesh = false
        renderer?.clearStreetMeshStops()
    }

    private func scheduleTsdfStreetFusionIfNeeded(gen: UInt64) {
        guard let renderer else { return }
        let ids = renderer.loadedStreetMeshIds
        guard ids.count >= 3 else { return }
        let countDelta = abs(ids.count - lastTsdfStopIds.count)
        let allDone = inFlightStreetMeshIds.isEmpty
        if !allDone && countDelta < 3 && !lastTsdfStopIds.isEmpty { return }
        if allDone && ids == lastTsdfStopIds && renderer.fusedStreetTriangleCount > 0 { return }

        let inputs = renderer.currentTsdfStopInputs()
        lastTsdfStopIds = ids
        tsdfFusionTask?.cancel()
        tsdfFusionTask = Task { [weak self] in
            let fused = await Task.detached(priority: .utility) {
                fuseStreetStopsTsdf(stops: inputs, voxelSize: 0.22, maxRangeM: 34.0)
            }.value
            guard let self, !Task.isCancelled, self.loadGeneration == gen, let r = self.renderer else { return }
            r.uploadFusedStreetMesh(fused)
        }
    }

    func startStreetMeshStreamer() {
        guard streetMeshStreamTask == nil else { return }
        let gen = loadGeneration
        streetMeshStreamTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.loadGeneration == gen else { break }
                if self.showStreetMesh && self.activeStreetPano == nil {
                    self.scheduleNearbyStreetMeshLoads(gen: gen)
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }
    }

    func stopStreetMeshStreamer() {
        streetMeshStreamTask?.cancel()
        streetMeshStreamTask = nil
        isStreamingStreetMesh = false
    }

    private func scheduleNearbyStreetMeshLoads(gen: UInt64) {
        let pool = allStreetStops.isEmpty ? streetNodes : allStreetStops
        guard let muninClient, let renderer, !pool.isEmpty else { return }
        let pose = renderer.currentEffectiveCameraPose()
        let lookRef = pose.eye + pose.forward * 14.0

        // Stream 4K cubemaps whenever camera is within 145 m vertically of the street corridor
        let nearby = pool
            .map {
                (
                    node: $0,
                    horizEye: hypot($0.positionEnu.x - pose.eye.x, $0.positionEnu.y - pose.eye.y),
                    horizLook: hypot($0.positionEnu.x - lookRef.x, $0.positionEnu.y - lookRef.y)
                )
            }
            .filter { $0.horizEye <= 130.0 || $0.horizLook <= 115.0 }
        guard !nearby.isEmpty else { return }

        if let closest = nearby.min(by: { $0.horizEye < $1.horizEye }) {
            let altAboveRoad = pose.eye.z - closest.node.positionEnu.z
            if altAboveRoad > 145.0 { return }
        }

        // Choose ONE temporally consistent survey date (newest pass with >= 6 stops, or keep active pass)
        var byDate: [String: [(node: StreetCaptureNode, horizEye: Float, horizLook: Float)]] = [:]
        for item in nearby {
            let day = String(item.node.stop.capturedIso.prefix(10))
            byDate[day, default: []].append(item)
        }
        let targetDate: String
        if let curDate = streetMeshSurveyDate, (byDate[curDate]?.count ?? 0) >= 3 {
            targetDate = curDate
        } else if let richNewest = byDate.keys.sorted(by: >).first(where: { (byDate[$0]?.count ?? 0) >= 6 }) {
            targetDate = richNewest
        } else if let richest = byDate.max(by: { $0.value.count < $1.value.count })?.key {
            targetDate = richest
        } else {
            return
        }
        streetMeshSurveyDate = targetDate

        // Pick up to 10 closest well-spaced stops (>= 5.0 m apart) anchored near eye & gaze!
        let group = byDate[targetDate] ?? []
        let ranked = group.sorted { min($0.horizEye, $0.horizLook * 0.92) < min($1.horizEye, $1.horizLook * 0.92) }
        var desired: [(stop: FfiMuninStop, targetLod: UInt32)] = []
        var pickedPos: [SIMD2<Float>] = []
        for item in ranked {
            let p2 = SIMD2<Float>(item.node.positionEnu.x, item.node.positionEnu.y)
            if !pickedPos.isEmpty && !pickedPos.allSatisfy({ length($0 - p2) >= 5.0 }) {
                continue
            }
            pickedPos.append(p2)
            // Closest 6 stops upgrade to full 4K native LOD 2 (2208x1872); outer 4 stay fast LOD 3 (1104x936)
            let wantLod: UInt32 = desired.count < 6
                ? min(item.node.stop.maxLod, max(item.node.stop.minLod, 2))
                : min(item.node.stop.maxLod, max(item.node.stop.minLod, 3))
            desired.append((item.node.stop, wantLod))
            if desired.count >= 10 { break }
        }

        let lat = anchorLat
        let lon = anchorLon
        let alt = anchorAltWgs84

        // Launch up to 4 concurrent background fetches (fast LOD 3 preview first, then 4K LOD 2 upgrade!)
        for item in desired {
            if inFlightStreetMeshIds.count >= 4 { break }
            let stop = item.stop
            let loadedLod = renderer.loadedStreetMeshLod(for: stop.imdataId)
            // Note: smaller LOD number = higher resolution (LOD 2 = 2208x1872, LOD 3 = 1104x936)
            if let cur = loadedLod, cur <= item.targetLod { continue }
            if inFlightStreetMeshIds.contains(stop.imdataId) { continue }

            // Fetch fast LOD 3 first if stop isn't loaded yet, then upgrade to LOD 2 on next cycle!
            let fetchLod: UInt32 = (loadedLod == nil)
                ? min(stop.maxLod, max(stop.minLod, 3))
                : item.targetLod

            inFlightStreetMeshIds.insert(stop.imdataId)
            isStreamingStreetMesh = true

            Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) { () -> (mesh: FfiMuninProjectiveMesh, masked: [UInt32: Data])? in
                    guard let m = try? muninClient.fetchPanoProjectiveMesh(
                        imdataId: stop.imdataId,
                        buildId: stop.buildId,
                        tileZ: stop.tileZ,
                        tileX: stop.tileX,
                        tileY: stop.tileY,
                        lod: fetchLod,
                        anchorLat: lat,
                        anchorLon: lon,
                        anchorAltM: alt,
                        maxDistM: 86.0
                    ) else { return nil }
                    let masked = FlyoverMetalRenderer.maskPedestriansInFaces(m.faces)
                    return (m, masked)
                }.value

                guard let self else { return }
                self.inFlightStreetMeshIds.remove(stop.imdataId)
                self.isStreamingStreetMesh = !self.inFlightStreetMeshIds.isEmpty
                guard self.loadGeneration == gen, let (mesh, masked) = result, let r = self.renderer else { return }

                let curEye = r.currentEffectiveCameraPose().eye
                r.upsertStreetMeshStop(stop: stop, mesh: mesh, lod: fetchLod, cameraEye: curEye, maskedFaces: masked)
                self.loadedStreetMeshCount = r.currentStreetMeshStopCount
                self.scheduleTsdfStreetFusionIfNeeded(gen: gen)

                // Snap eye height to exact MCP4 la_data altitude on initial drop-to-street
                if self.pendingStreetEyeSnapStopId == stop.imdataId,
                   self.freeFlyMode,
                   var livePose = r.freeCameraPose {
                    self.pendingStreetEyeSnapStopId = nil
                    let exactEye = SIMD3<Float>(mesh.eyeEnu.east, mesh.eyeEnu.north, mesh.eyeEnu.up)
                    if hypot(livePose.eye.x - exactEye.x, livePose.eye.y - exactEye.y) < 8.0 {
                        livePose.eye = exactEye
                        r.freeCameraPose = livePose
                        self.freeCameraPose = livePose
                    }
                }
            }
        }
    }

    func flyToBirdsEye() {
        if let bp = splatSampleBirdsEyePose {
            enterFreeFlyMode(pose: bp)
            return
        }
        let span = elevationSpanMeters
        let eye = SIMD3<Float>(cameraTargetEnu.x, cameraTargetEnu.y - 160.0, span.1 + 130.0)
        let fwd = normalize(SIMD3<Float>(cameraTargetEnu.x, cameraTargetEnu.y, span.0 + 10.0) - eye)
        let right = normalize(cross(fwd, SIMD3<Float>(0, 0, 1)))
        let up = cross(right, fwd)
        enterFreeFlyMode(pose: FreeCameraPose(eye: eye, forward: fwd, right: right, up: up, fovYDeg: 54.0))
    }

    func toggleGaussianSplatDisplay() {
        guard splatGaussianCount > 0 else {
            showSplatPanel = true
            showTransientNotice("No 3DGS baked here yet — click Bake 3DGS Block!")
            return
        }
        showGaussianSplat.toggle()
        showTransientNotice(showGaussianSplat
            ? "3D Gaussian Splats: ON (\(splatGaussianCount.formatted()))"
            : "3D Gaussian Splats: OFF (raw Flyover mesh)")
    }

    func clearGaussianSplat() {
        cancelSplatBake()
        renderer?.splatEngine?.clear()
        splatGaussianCount = 0
        splatPsnrDb = 0
        splatSurveyDate = nil
        splatLoadedFromCache = false
        splatStatus = nil
        splatSampleStreetPose = nil
        splatSampleBirdsEyePose = nil
    }

    func cancelSplatBake() {
        splatCancelFlag.withLock { $0 = true }
        splatBakeTask?.cancel()
        splatBakeTask = nil
        isBakingSplat = false
    }

    private func cachedSplatURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = caches.appendingPathComponent("HoverCalendar/splats", isDirectory: true)
        // v3 = dynamic vehicle/bus-masked + C3M+MCP4 joint open-sky + flat surfel street 3DGS
        let key = String(format: "splat_v3_%.4f_%.4f.ply", anchorLat, anchorLon)
        return dir.appendingPathComponent(key)
    }

    func tryLoadCachedSplatForCurrentLocation() {
        guard let engine = renderer?.splatEngine, !isBakingSplat else { return }
        let url = cachedSplatURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if let meta = try? engine.loadPLY(from: url) {
            // Re-align only if anchor matches closely (<25 m)
            let dist = muninHaversineMeters(lat1: anchorLat, lon1: anchorLon, lat2: meta.anchorLat, lon2: meta.anchorLon)
            if dist < 25.0 && abs(anchorAltWgs84 - meta.anchorAltWgs84) < 5.0 {
                splatGaussianCount = engine.gaussianCount
                splatPsnrDb = meta.finalPsnrDb
                splatLoadedFromCache = true
                showGaussianSplat = false
                if meta.blockCenterEnu.count == 3 {
                    let c = SIMD3<Float>(meta.blockCenterEnu[0], meta.blockCenterEnu[1], meta.blockCenterEnu[2])
                    splatSampleStreetPose = FreeCameraPose.fromYawPitchRoll(eye: c, yawDeg: 0, pitchDeg: 4, fovYDeg: 62)
                }
                splatStatus = String(
                    format: "Cached street splat ready (%.1f dB · %@ surfels — click Enter Splat)",
                    meta.finalPsnrDb, engine.gaussianCount.formatted()
                )
            } else {
                engine.clear()
            }
        }
    }

    func bakePureStreetSplat(stopCount: Int = 2) {
        guard let renderer, let engine = renderer.splatEngine, let munin = muninClient else {
            splatStatus = "Look Around / Metal engine unavailable."
            return
        }
        cancelSplatBake()
        splatCancelFlag.withLock { $0 = false }
        showSplatPanel = true
        isBakingSplat = true
        showGaussianSplat = false
        splatStandaloneMode = true
        splatBlendAlpha = 1.0
        splatLoadedFromCache = false
        splatBakeProgress = 0.02
        splatStatus = "Preparing pure \(stopCount)-panorama street Gaussian Splat…"

        let lat = anchorLat
        let lon = anchorLon
        let alt = anchorAltWgs84
        let title = locationTitle
        let livePose = renderer.currentEffectiveCameraPose()
        let rawFocus = (freeFlyMode || cameraDistance < 140.0) ? livePose.eye : cameraTargetEnu
        var centerEnu = SIMD3<Float>(rawFocus.x, rawFocus.y, 0)
        let stopPool = allStreetStops.isEmpty ? streetNodes : allStreetStops
        if let nearest = stopPool.min(by: {
            hypot($0.positionEnu.x - rawFocus.x, $0.positionEnu.y - rawFocus.y)
                < hypot($1.positionEnu.x - rawFocus.x, $1.positionEnu.y - rawFocus.y)
        }) {
            let d = hypot(nearest.positionEnu.x - rawFocus.x, nearest.positionEnu.y - rawFocus.y)
            if d > 30.0 {
                centerEnu = SIMD3<Float>(nearest.positionEnu.x, nearest.positionEnu.y, 0)
            }
        }
        let saveURL = cachedSplatURL()
        let cancelFlag = splatCancelFlag
        let totalIters = stopCount <= 2 ? 2400 : 3000
        let maxGaussians = stopCount <= 2 ? 260_000 : 340_000

        splatBakeTask = Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GaussianSplatBaker.bakePureStreetPanoramas(
                    engine: engine,
                    renderer: renderer,
                    muninClient: munin,
                    anchorLat: lat,
                    anchorLon: lon,
                    anchorAltWgs84: alt,
                    locationTitle: title,
                    blockCenterEnu: centerEnu,
                    stopCount: stopCount,
                    trainWidth: 768,
                    trainHeight: 512,
                    totalIters: totalIters,
                    maxGaussians: maxGaussians,
                    shouldCancel: { cancelFlag.withLock { $0 } },
                    onProgress: { prog in
                        Task { @MainActor [weak self] in
                            guard let self, self.isBakingSplat else { return }
                            self.splatBakeProgress = prog.fraction
                            self.splatStatus = prog.stage
                            if prog.gaussianCount > 0 {
                                self.splatGaussianCount = prog.gaussianCount
                            }
                            if prog.psnrDb > 0 {
                                self.splatPsnrDb = prog.psnrDb
                            }
                        }
                    }
                )
            }.value

            guard let self else { return }
            self.isBakingSplat = false
            guard let res else {
                self.splatStatus = "Street splat bake cancelled or no nearby panoramas found."
                self.splatStandaloneMode = false
                return
            }

            self.splatGaussianCount = res.gaussianCount
            self.splatPsnrDb = res.finalPsnrDb
            self.splatSurveyDate = res.surveyDate
            self.splatSampleStreetPose = res.sampleStreetPose
            self.splatSampleBirdsEyePose = res.sampleBirdsEyePose
            self.showGaussianSplat = true
            self.splatStandaloneMode = true
            self.splatStatus = String(
                format: "Pure Street 3DGS ready · %.1f dB · %@ surfels (%d panos, %.0fs)",
                res.finalPsnrDb, res.gaussianCount.formatted(), res.streetStopCount, res.elapsedSec
            )
            if let sp = res.sampleStreetPose {
                self.enterFreeFlyMode(pose: sp)
            }

            Task.detached(priority: .utility) {
                try? engine.savePLY(to: saveURL, trainingIters: totalIters, finalPsnrDb: res.finalPsnrDb)
            }
        }
    }

    func bakePhotorealistic3DGSBlock(highQuality: Bool = false) {
        guard let renderer, let engine = renderer.splatEngine, !loadedTiles.isEmpty else {
            splatStatus = "Wait for Flyover 3D tiles to finish loading first."
            return
        }
        cancelSplatBake()
        splatCancelFlag.withLock { $0 = false }
        showSplatPanel = true
        isBakingSplat = true
        showGaussianSplat = true
        splatBlendAlpha = 1.0
        splatLoadedFromCache = false
        splatBakeProgress = 0.02
        splatStatus = "Starting Zero-COLMAP Look Around + Flyover 3DGS bake…"

        let lat = anchorLat
        let lon = anchorLon
        let alt = anchorAltWgs84
        let title = locationTitle
        // Anchor bake center right where the user is flying/standing (not stale orbit focus!)
        let livePose = renderer.currentEffectiveCameraPose()
        let rawFocus = (freeFlyMode || cameraDistance < 160.0) ? livePose.eye : cameraTargetEnu
        var centerEnu = SIMD3<Float>(rawFocus.x, rawFocus.y, 0)
        let stopPool = allStreetStops.isEmpty ? streetNodes : allStreetStops
        if let nearest = stopPool.min(by: {
            hypot($0.positionEnu.x - rawFocus.x, $0.positionEnu.y - rawFocus.y)
                < hypot($1.positionEnu.x - rawFocus.x, $1.positionEnu.y - rawFocus.y)
        }) {
            let d = hypot(nearest.positionEnu.x - rawFocus.x, nearest.positionEnu.y - rawFocus.y)
            if d > 45.0 {
                centerEnu = SIMD3<Float>(nearest.positionEnu.x, nearest.positionEnu.y, 0)
            }
        }
        let span = elevationSpanMeters
        let munin = muninClient
        let saveURL = cachedSplatURL()
        let cancelFlag = splatCancelFlag

        var cfg = GSBakeConfig()
        if highQuality {
            cfg.streetRadiusM = 52.0
            cfg.stopSpacingM = 5.5
            cfg.maxStops = 12
            cfg.trainWidth = 768
            cfg.trainHeight = 512
            cfg.totalIters = 5000
            cfg.maxGaussians = 320_000
            cfg.preferredLod = 2
        } else {
            cfg.streetRadiusM = 44.0
            cfg.stopSpacingM = 5.5
            cfg.maxStops = 9
            cfg.trainWidth = 640
            cfg.trainHeight = 448
            cfg.totalIters = 3600
            cfg.maxGaussians = 220_000
            cfg.preferredLod = 2
        }

        splatBakeTask = Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GaussianSplatBaker.bakeBlock(
                    engine: engine,
                    renderer: renderer,
                    muninClient: munin,
                    anchorLat: lat,
                    anchorLon: lon,
                    anchorAltWgs84: alt,
                    locationTitle: title,
                    blockCenterEnu: centerEnu,
                    minUp: span.0,
                    maxUp: span.1,
                    config: cfg,
                    shouldCancel: { cancelFlag.withLock { $0 } },
                    onProgress: { prog in
                        Task { @MainActor [weak self] in
                            guard let self, self.isBakingSplat else { return }
                            self.splatBakeProgress = prog.fraction
                            self.splatStatus = prog.stage
                            if prog.gaussianCount > 0 {
                                self.splatGaussianCount = prog.gaussianCount
                            }
                            if prog.psnrDb > 0 {
                                self.splatPsnrDb = prog.psnrDb
                            }
                        }
                    }
                )
            }.value

            guard let self else { return }
            self.isBakingSplat = false
            guard let res else {
                self.splatStatus = "3DGS bake cancelled."
                return
            }

            self.splatGaussianCount = res.gaussianCount
            self.splatPsnrDb = res.finalPsnrDb
            self.splatSurveyDate = res.surveyDate
            self.splatSampleStreetPose = res.sampleStreetPose
            self.splatSampleBirdsEyePose = res.sampleBirdsEyePose
            self.splatStatus = String(
                format: "Photorealistic 3DGS ready · %.1f dB · %@ Gaussians (%d street + %d aerial views, %.0fs)",
                res.finalPsnrDb, res.gaussianCount.formatted(),
                res.streetViewCount, res.aerialViewCount, res.elapsedSec
            )

            // Save binary `.ply` + sidecar to disk cache in background
            Task.detached(priority: .utility) {
                try? engine.savePLY(to: saveURL, trainingIters: cfg.totalIters, finalPsnrDb: res.finalPsnrDb)
            }
        }
    }

    func exportTrainedSplatPLY() {
        guard let engine = renderer?.splatEngine, engine.gaussianCount > 0 else { return }
        let safeName = locationTitle
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let dst = desktop.appendingPathComponent("Flyover3D-\(safeName.isEmpty ? "scene" : safeName)-3dgs.ply")
        do {
            try engine.savePLY(to: dst, trainingIters: 2400, finalPsnrDb: splatPsnrDb)
            showTransientNotice("Exported 3DGS .ply (\(engine.gaussianCount.formatted()) Gaussians) to Desktop")
            NSWorkspace.shared.activateFileViewerSelecting([dst])
        } catch {
            showTransientNotice("PLY export failed: \(error.localizedDescription)")
        }
    }

    // -----------------------------------------------------------------------
    // Unified Look Around Street Orbs + Swoop-to-Street Overlay
    // -----------------------------------------------------------------------

    func toggleStreetNodesWithNotice() {
        if activeStreetPano != nil {
            exitStreetView()
            showStreetNodes = true
            showTransientNotice("Returned to Flyover 3D · Street Orbs ON (\(streetNodes.count))")
            return
        }
        showStreetNodes.toggle()
        if showStreetNodes {
            if streetNodes.isEmpty {
                showTransientNotice("Street Orbs ON (no Look Around coverage here)")
            } else {
                showTransientNotice("Look Around Street Orbs: ON (\(streetNodes.count))")
            }
        } else {
            showTransientNotice("Look Around Street Orbs: OFF")
        }
    }

    private func showTransientNotice(_ message: String) {
        exportNotice = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            if self?.exportNotice == message {
                self?.exportNotice = nil
            }
        }
    }

    /// Build a fast 2D road-surface elevation grid (`8 m` cells) from upward-facing `h == 0`
    /// Flyover vertices (`normal.z > 0.72`) so street orbs sit cleanly on top of the road pavement
    /// instead of getting buried underneath hills, viaducts, or riverbanks.
    private func buildRoadElevationGrid() -> (grid: [Int64: Float], fallbackZ: Float) {
        var grid: [Int64: Float] = [:]
        grid.reserveCapacity(4096)
        var allRoadZs: [Float] = []

        for tile in loadedTiles where tile.key.h == 0 {
            for sub in tile.submeshes {
                let n = Int(sub.vertexCount)
                guard n > 0,
                      sub.positionsEnuBytes.count >= n * 12,
                      sub.normalsEnuBytes.count >= n * 12 else { continue }
                sub.positionsEnuBytes.withUnsafeBytes { pRaw in
                    sub.normalsEnuBytes.withUnsafeBytes { nRaw in
                        guard let pBase = pRaw.baseAddress?.assumingMemoryBound(to: Float.self),
                              let nBase = nRaw.baseAddress?.assumingMemoryBound(to: Float.self) else { return }
                        for i in 0..<n {
                            let nz = nBase[i * 3 + 2]
                            if abs(nz) < 0.72 { continue } // ignore vertical walls & tile boundary skirts
                            let x = pBase[i * 3 + 0]
                            let y = pBase[i * 3 + 1]
                            let z = pBase[i * 3 + 2]
                            let gx = Int64(floor(x / 8.0))
                            let gy = Int64(floor(y / 8.0))
                            let key = (gx << 32) ^ (gy & 0xFFFF_FFFF)
                            if let cur = grid[key] {
                                if z < cur { grid[key] = z }
                            } else {
                                grid[key] = z
                            }
                            if i % 8 == 0 {
                                allRoadZs.append(z)
                            }
                        }
                    }
                }
            }
        }

        allRoadZs.sort()
        let fallbackZ: Float
        if !allRoadZs.isEmpty {
            fallbackZ = allRoadZs[min(allRoadZs.count - 1, allRoadZs.count / 5)]
        } else {
            fallbackZ = elevationSpanMeters.0 + 12.0
        }
        return (grid, fallbackZ)
    }

    private static func sampleRoadZ(
        east: Float,
        north: Float,
        grid: [Int64: Float],
        fallbackZ: Float
    ) -> Float {
        let gx = Int64(floor(east / 8.0))
        let gy = Int64(floor(north / 8.0))
        let exactKey = (gx << 32) ^ (gy & 0xFFFF_FFFF)
        if let z = grid[exactKey] {
            return z
        }
        var best: Float?
        for dx in -2...2 {
            for dy in -2...2 {
                let k = ((gx + Int64(dx)) << 32) ^ ((gy + Int64(dy)) & 0xFFFF_FFFF)
                if let z = grid[k] {
                    if let b = best {
                        if z < b { best = z }
                    } else {
                        best = z
                    }
                }
            }
        }
        return best ?? fallbackZ
    }

    func reprojectStreetNodeHeights() {
        guard (!streetNodes.isEmpty || !allStreetStops.isEmpty), !loadedTiles.isEmpty else { return }
        let (grid, fallbackZ) = buildRoadElevationGrid()
        streetNodes = streetNodes.map { node in
            let roadZ = Self.sampleRoadZ(
                east: node.positionEnu.x,
                north: node.positionEnu.y,
                grid: grid,
                fallbackZ: fallbackZ
            )
            return StreetCaptureNode(
                id: node.id,
                stop: node.stop,
                positionEnu: SIMD3<Float>(node.positionEnu.x, node.positionEnu.y, roadZ + 5.0),
                colorRgb: node.colorRgb
            )
        }
        allStreetStops = allStreetStops.map { node in
            let roadZ = Self.sampleRoadZ(
                east: node.positionEnu.x,
                north: node.positionEnu.y,
                grid: grid,
                fallbackZ: fallbackZ
            )
            return StreetCaptureNode(
                id: node.id,
                stop: node.stop,
                positionEnu: SIMD3<Float>(node.positionEnu.x, node.positionEnu.y, roadZ + 5.0),
                colorRgb: node.colorRgb
            )
        }
        streetNodesRevision &+= 1
    }

    nonisolated private static func fetchStreetNodesSync(
        muninClient: FfiLiveMuninClient,
        lat: Double,
        lon: Double,
        alt: Double,
        minUp: Float
    ) -> (orbs: [StreetCaptureNode], allStops: [StreetCaptureNode]) {
        let center = muninLatlonToTile(lat: lat, lon: lon, zoom: 17)
        var coords: [FfiMuninTileCoord] = []
        for dx in -1...1 {
            for dy in -1...1 {
                let tx = Int64(center.x) + Int64(dx)
                let ty = Int64(center.y) + Int64(dy)
                if tx >= 0 && ty >= 0 {
                    coords.append(FfiMuninTileCoord(z: 17, x: UInt32(tx), y: UInt32(ty)))
                }
            }
        }
        let tiles = muninClient.loadTilesBatch(coords: coords)
        var allStops = tiles.flatMap(\.stops)
        allStops.sort { $0.timestampMs > $1.timestampMs }

        var occupied = Set<Int64>()
        var orbs: [StreetCaptureNode] = []
        var dense: [StreetCaptureNode] = []
        dense.reserveCapacity(min(allStops.count, 5000))
        for stop in allStops {
            let enu = flyoverLlaToEnu(
                anchorLat: lat, anchorLon: lon, anchorAltM: alt,
                lat: stop.lat, lon: stop.lon, altM: alt + Double(minUp) + 6.0
            )
            if abs(enu.east) > 450 || abs(enu.north) > 450 { continue }
            let color = Self.colorForCaptureIso(stop.capturedIso)
            let node = StreetCaptureNode(
                id: stop.imdataId,
                stop: stop,
                positionEnu: SIMD3<Float>(enu.east, enu.north, enu.up),
                colorRgb: color
            )
            if dense.count < 6000 {
                dense.append(node)
            }
            if orbs.count < 450 {
                let gx = Int64(floor(enu.east / 18.0))
                let gy = Int64(floor(enu.north / 18.0))
                let cellKey = (gx << 32) ^ (gy & 0xFFFF_FFFF)
                if occupied.insert(cellKey).inserted {
                    orbs.append(node)
                }
            }
        }
        return (orbs, dense)
    }

    func loadBlockingStreetNodes() {
        guard let muninClient else { return }
        let fetched = Self.fetchStreetNodesSync(
            muninClient: muninClient,
            lat: anchorLat,
            lon: anchorLon,
            alt: anchorAltWgs84,
            minUp: elevationSpanMeters.0
        )
        streetNodes = fetched.orbs
        allStreetStops = fetched.allStops
        reprojectStreetNodeHeights()
    }

    private func loadStreetNodesForCurrentAnchor(gen: UInt64) {
        guard let muninClient else { return }
        let lat = anchorLat
        let lon = anchorLon
        let alt = anchorAltWgs84
        let minUp = elevationSpanMeters.0

        Task { [weak self] in
            let fetched = await Task.detached(priority: .utility) {
                Self.fetchStreetNodesSync(
                    muninClient: muninClient, lat: lat, lon: lon, alt: alt, minUp: minUp
                )
            }.value

            guard let self, self.loadGeneration == gen else { return }
            self.streetNodes = fetched.orbs
            self.allStreetStops = fetched.allStops
            self.reprojectStreetNodeHeights()
            self.startStreetMeshStreamer()
        }
    }

    nonisolated private static func colorForCaptureIso(_ iso: String) -> SIMD3<Float> {
        if iso.hasPrefix("2025") || iso.hasPrefix("2026") {
            return SIMD3<Float>(0.22, 0.85, 1.00) // cyan
        } else if iso.hasPrefix("2023") || iso.hasPrefix("2024") {
            return SIMD3<Float>(0.24, 0.90, 0.56) // emerald
        } else if iso.hasPrefix("2021") || iso.hasPrefix("2022") {
            return SIMD3<Float>(0.62, 0.54, 1.00) // indigo
        } else {
            return SIMD3<Float>(1.00, 0.72, 0.24) // amber
        }
    }

    func enterNearestStreetNode() {
        guard !streetNodes.isEmpty else { return }
        let target = cameraTargetEnu
        if let nearest = streetNodes.min(by: {
            hypot($0.positionEnu.x - target.x, $0.positionEnu.y - target.y)
                < hypot($1.positionEnu.x - target.x, $1.positionEnu.y - target.y)
        }) {
            enterStreetNode(nearest)
        }
    }

    func enterStreetNode(
        _ node: StreetCaptureNode,
        preserveLook: FreeCameraPose? = nil,
        initialAlpha: Float = 0.72
    ) {
        guard let muninClient else { return }
        streetTask?.cancel()
        clearLocalizationOverlay()
        let stop = node.stop
        let lat = anchorLat
        let lon = anchorLon
        let alt = anchorAltWgs84

        // Immediately swoop camera to estimated street height facing preserveLook or car heading
        let initialEye = node.positionEnu - SIMD3<Float>(0, 0, 2.6)
        let initialPose = FreeCameraPose.fromYawPitchRoll(
            eye: initialEye,
            yawDeg: preserveLook?.yawDeg ?? Float(stop.headingDeg),
            pitchDeg: preserveLook?.pitchDeg ?? 4.0,
            fovYDeg: preserveLook?.fovYDeg ?? 62.0
        )
        freeCameraPose = initialPose
        streetOverlayAlpha = initialAlpha
        streetLoadingStatus = "Loading 360° Look Around #\(stop.imdataId) (\(stop.capturedIso.prefix(10)))…"

        streetTask = Task { [weak self] in
            // 1) Fetch exact MCP4 la_data WGS84 altitude + LOD 4 fast preview faces in parallel
            let (exactAlt, fastFaces) = await Task.detached(priority: .userInitiated) {
                let meshInfo = try? muninClient.fetchPanoMeshInfo(
                    imdataId: stop.imdataId, buildId: stop.buildId,
                    tileZ: stop.tileZ, tileX: stop.tileX, tileY: stop.tileY
                )
                let fastLod = min(stop.maxLod, max(stop.minLod, 4))
                let faces = (try? muninClient.fetchPanoFaces(
                    imdataId: stop.imdataId, buildId: stop.buildId,
                    tileZ: stop.tileZ, tileX: stop.tileX, tileY: stop.tileY,
                    lod: fastLod
                )) ?? []
                return (meshInfo?.alt, faces)
            }.value

            guard let self, !Task.isCancelled else { return }
            let resolvedAlt = exactAlt ?? (alt + Double(node.positionEnu.z))
            let exactEnu = flyoverLlaToEnu(
                anchorLat: lat, anchorLon: lon, anchorAltM: alt,
                lat: stop.lat, lon: stop.lon, altM: resolvedAlt
            )
            let exactEye = SIMD3<Float>(exactEnu.east, exactEnu.north, exactEnu.up)
            if var cur = self.freeCameraPose {
                cur.eye = exactEye
                self.freeCameraPose = cur
            }
            if let r = self.renderer {
                var textures = [MTLTexture?](repeating: nil, count: 6)
                for f in fastFaces where Int(f.face) < 6 {
                    textures[Int(f.face)] = r.makeTexture(rgba: f.rgbaBytes, width: Int(f.width), height: Int(f.height))
                }
                self.activeStreetPano = ActiveStreetPano(
                    stop: stop, eyeEnu: exactEye, altWgs84M: resolvedAlt, textures: textures
                )
            }
            self.streetLoadingStatus = "Street View · \(stop.capturedIso.prefix(10)) · \(String(format: "%.1f m WGS84", resolvedAlt))"

            // 2) Upgrade to HD LOD 2 in background
            if stop.minLod < 4 {
                let hdFaces = await Task.detached(priority: .utility) {
                    (try? muninClient.fetchPanoFaces(
                        imdataId: stop.imdataId, buildId: stop.buildId,
                        tileZ: stop.tileZ, tileX: stop.tileX, tileY: stop.tileY,
                        lod: stop.minLod
                    )) ?? []
                }.value
                guard !Task.isCancelled, self.activeStreetPano?.stop.imdataId == stop.imdataId,
                      let r = self.renderer, !hdFaces.isEmpty else { return }
                var textures = [MTLTexture?](repeating: nil, count: 6)
                for f in hdFaces where Int(f.face) < 6 {
                    textures[Int(f.face)] = r.makeTexture(rgba: f.rgbaBytes, width: Int(f.width), height: Int(f.height))
                }
                self.activeStreetPano = ActiveStreetPano(
                    stop: stop, eyeEnu: exactEye, altWgs84M: resolvedAlt, textures: textures
                )
                self.streetLoadingStatus = "Street View HD · \(stop.capturedIso.prefix(10)) · \(String(format: "%.1f m WGS84", resolvedAlt))"
            }
        }
    }

    func exitStreetView() {
        streetTask?.cancel()
        if let pano = activeStreetPano {
            cameraTargetEnu = pano.eyeEnu + SIMD3<Float>(0, 0, 25)
            cameraDistance = 260
            cameraPitchDeg = 28
        }
        activeStreetPano = nil
        streetLoadingStatus = nil
        if localizationResult == nil {
            freeCameraPose = nil
        }
    }

    // -----------------------------------------------------------------------
    // 6-DoF "Locate Photo…" Workflow (Automatic Vision+PnP & Manual 4-Point)
    // -----------------------------------------------------------------------

    func pickQueryPhotoFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Photo to Locate in 3D"
        panel.allowedContentTypes = [.image, .jpeg, .png, .heic]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadQueryPhoto(from: url)
    }

    func loadQueryPhoto(from url: URL) {
        guard let nsImg = NSImage(contentsOf: url),
              let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            localizeStatus = "Failed to open image \(url.lastPathComponent)"
            return
        }
        exitStreetView()
        queryPhotoImage = cg
        queryPhotoName = url.lastPathComponent
        queryPhotoRevision &+= 1
        queryPhotoOverlayAlpha = 0.0
        localizationResult = nil
        manualPairs = []
        isPicking3DLandmark = false
        pendingManualPairIndex = nil
        localizeStatus = "Loaded \(url.lastPathComponent) (\(cg.width)×\(cg.height)). Click Auto-Locate or pin 4+ landmarks."
        showLocatePanel = true
    }

    func runAutomaticLocalization() {
        guard let cg = queryPhotoImage, let renderer else {
            localizeStatus = "Load a photo and 3D city first."
            return
        }
        exitStreetView()
        isLocalizing = true
        localizeStatus = "Running Stage 1 Vision search + Stage 2 World-XYZ PnP…"
        let rev = sceneRevision
        let lat = anchorLat
        let lon = anchorLon
        let alt = anchorAltWgs84
        let span = elevationSpanMeters
        let loc = localizer

        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                loc.localizeAutomatically(
                    queryImage: cg,
                    renderer: renderer,
                    sceneRevision: rev,
                    anchorLat: lat,
                    anchorLon: lon,
                    anchorAltWgs84: alt,
                    minUp: span.0,
                    maxUp: span.1,
                    fovHintDeg: nil
                )
            }.value

            guard let self else { return }
            self.isLocalizing = false
            switch res {
            case .success(let out):
                self.localizationResult = out
                self.freeCameraPose = out.pose
                self.queryPhotoOverlayAlpha = 0.48
                self.localizeStatus = out.methodDescription
            case .failure(let err):
                self.localizeStatus = err.localizedDescription
            }
        }
    }

    func addPhotoLandmark(normX: Double, normY: Double) {
        manualPairs.append(ManualLandmarkPair(photoNormX: normX, photoNormY: normY, worldEnu: nil))
        pendingManualPairIndex = manualPairs.count - 1
        isPicking3DLandmark = true
        localizeStatus = "Now click the matching point #\(manualPairs.count) on the 3D city!"
    }

    func recordPicked3DLandmark(_ worldEnu: SIMD3<Float>) {
        guard let idx = pendingManualPairIndex, idx < manualPairs.count else {
            isPicking3DLandmark = false
            return
        }
        manualPairs[idx].worldEnu = worldEnu
        isPicking3DLandmark = false
        pendingManualPairIndex = nil
        let completed = manualPairs.filter { $0.worldEnu != nil }.count
        if completed >= 4 {
            localizeStatus = "\(completed) pairs pinned — click Solve 6-DoF Pose!"
        } else {
            localizeStatus = "Pinned #\(idx + 1) (\(String(format: "%.0f, %.0f, %.0f m", worldEnu.x, worldEnu.y, worldEnu.z))). Pin \(4 - completed) more."
        }
    }

    func solveManualLocalization() {
        guard let cg = queryPhotoImage else { return }
        let span = elevationSpanMeters
        let res = localizer.solveFromManualPairs(
            pairs: manualPairs,
            queryImage: cg,
            anchorLat: anchorLat,
            anchorLon: anchorLon,
            anchorAltWgs84: anchorAltWgs84,
            minUp: span.0
        )
        switch res {
        case .success(let out):
            localizationResult = out
            freeCameraPose = out.pose
            queryPhotoOverlayAlpha = 0.50
            localizeStatus = out.methodDescription
        case .failure(let err):
            localizeStatus = err.localizedDescription
        }
    }

    func clearLocalizationOverlay() {
        localizationResult = nil
        queryPhotoOverlayAlpha = 0.0
        isPicking3DLandmark = false
        pendingManualPairIndex = nil
        if activeStreetPano == nil {
            freeCameraPose = nil
        }
    }

    // -----------------------------------------------------------------------
    // Headless helpers & Scene Export
    // -----------------------------------------------------------------------

    func loadBlockingForPreview(preset: FlyoverPreset, useMultiLodZ20: Bool = true) {
        guard let client else { return }
        locationTitle = preset.title
        anchorLat = preset.lat
        anchorLon = preset.lon
        useMultiLod = useMultiLodZ20 && preset.defaultZoom >= 17
        detailZoom = useMultiLod ? 20 : preset.defaultZoom
        gridRadius = preset.defaultRadius
        cameraYawDeg = preset.initialYawDeg
        cameraPitchDeg = preset.initialPitchDeg
        cameraDistance = preset.initialDistance
        cameraTargetEnu = SIMD3<Float>(0, 0, preset.initialTargetHeight)

        let discoveryOpt: FfiFlyoverDiscovery?
        if useMultiLod {
            discoveryOpt = try? client.discoverMultilodTilesAround(
                lat: preset.lat, lon: preset.lon, maxZ: 20, outerRadiusTiles: preset.defaultRadius, coreRadiusM: 65.0
            )
        } else {
            discoveryOpt = try? client.discoverTilesAround(
                lat: preset.lat, lon: preset.lon, targetZ: preset.defaultZoom, radiusTiles: preset.defaultRadius
            )
        }
        guard let discovery = discoveryOpt, !discovery.tiles.isEmpty else {
            return
        }
        activeRegion = discovery.region
        discoveredKeys = discovery.tiles
        let probe = client.fetchTilesBatch(
            keys: Array(discovery.tiles.prefix(6)),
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

    /// Blocking Look Around stop + face fetch used by `--export-sim2real` headless verification.
    func loadBlockingStreetPano(nearLat lat: Double, lon: Double, renderer: FlyoverMetalRenderer) -> ActiveStreetPano? {
        guard let muninClient,
              let tile = try? muninClient.loadTileAt(lat: lat, lon: lon),
              !tile.stops.isEmpty else {
            return nil
        }
        // Pick the closest stop from the newest pass
        let sorted = tile.stops.sorted { a, b in
            let da = muninHaversineMeters(lat1: lat, lon1: lon, lat2: a.lat, lon2: a.lon)
            let db = muninHaversineMeters(lat1: lat, lon1: lon, lat2: b.lat, lon2: b.lon)
            return da < db
        }
        guard let stop = sorted.first else { return nil }
        let meshInfo = try? muninClient.fetchPanoMeshInfo(
            imdataId: stop.imdataId, buildId: stop.buildId,
            tileZ: stop.tileZ, tileX: stop.tileX, tileY: stop.tileY
        )
        let resolvedAlt = meshInfo?.alt ?? (anchorAltWgs84 + 2.5)
        let enu = flyoverLlaToEnu(
            anchorLat: anchorLat, anchorLon: anchorLon, anchorAltM: anchorAltWgs84,
            lat: stop.lat, lon: stop.lon, altM: resolvedAlt
        )
        let lod = min(stop.maxLod, max(stop.minLod, 3))
        let faces = (try? muninClient.fetchPanoFaces(
            imdataId: stop.imdataId, buildId: stop.buildId,
            tileZ: stop.tileZ, tileX: stop.tileX, tileY: stop.tileY, lod: lod
        )) ?? []
        var textures = [MTLTexture?](repeating: nil, count: 6)
        for f in faces where Int(f.face) < 6 {
            textures[Int(f.face)] = renderer.makeTexture(rgba: f.rgbaBytes, width: Int(f.width), height: Int(f.height))
        }
        return ActiveStreetPano(
            stop: stop,
            eyeEnu: SIMD3<Float>(enu.east, enu.north, enu.up),
            altWgs84M: resolvedAlt,
            textures: textures
        )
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
