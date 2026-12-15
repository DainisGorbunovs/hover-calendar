import AppKit
import CoreLocation
import Foundation
import HoverCalendarKit
import Metal
import SwiftUI
import simd

@MainActor
final class LookAroundStore: ObservableObject {
    /// Full street-level auto-scan limit (`z=17` tiles are ~190×190 m at UK latitudes, ~305 m at
    /// equator). 225 tiles (~15×15 ≈ 2.9×2.9 km) covers an entire town/neighborhood like Cheam +
    /// Sutton and streams onto the map in waves of 24 tiles (~200 ms per wave).
    static let maxFullScanTiles = 225
    /// Wider regional/valley overview probe limit (~60×60 `z=17` tiles ≈ 11×11 km). Above
    /// `maxFullScanTiles` and up to this ceiling we sample a globally-aligned sparse grid of
    /// ~36 tiles so panning across mountains or boroughs still reveals Look Around regions.
    static let maxProbeScanTiles = 3600
    /// Number of tiles fetched per streaming wave (16 concurrent HTTP/2 streams in Rust).
    static let scanWaveSize = 24

    let renderer: LookAroundPanoramaRenderer
    private let client: FfiLiveMuninClient
    private weak var mtkView: InteractiveLookAroundMTKView?

    @Published var tilesByKey: [String: [LookAroundStop]] = [:]
    @Published var totalStopCount: Int = 0
    @Published var stopsRevision: Int = 0
    @Published var activeStop: LookAroundStop?
    @Published var comparisonStop: LookAroundStop?
    @Published var availableEras: [TimeTravelEra] = []
    @Published var nearbyTargets: [NearbyStepTarget] = []

    @Published var camera = LookAroundCamera()
    @Published var splitCompareEnabled = false
    @Published var splitPosition: Double = 0.5
    @Published var debugSeams = false
    @Published var showDepthMesh = false
    @Published var showMapSidebar = true

    @Published var autoScanCoverage = true {
        didSet {
            if autoScanCoverage, let region = lastMapRegionBounds {
                handleMapRegionChanged(
                    minLat: region.minLat,
                    maxLat: region.maxLat,
                    minLon: region.minLon,
                    maxLon: region.maxLon
                )
            } else if !autoScanCoverage {
                coverageScanTask?.cancel()
                isScanningCoverage = false
            }
        }
    }
    @Published var isScanningCoverage = false
    @Published var mapZoomTooWideForScan = false
    @Published var mapScanIsOverviewProbe = false
    @Published var mapViewHasNoCoverage = false
    @Published var scanningTileCount = 0

    @Published var loadedLod: UInt32?
    @Published var activeMeshAlt: Double?
    @Published var activeMesh: LookAroundDepthMesh?
    @Published var hoverDistanceMeters: Double?
    @Published var hoverIsGround = true
    @Published var isExportingMesh = false
    @Published var exportNotice: String?
    @Published var isLoadingTile = false
    @Published var isLoadingPano = false
    @Published var statusText = "Ready"
    @Published var errorMessage: String?

    @Published var mapRecenterToken: Int = 0
    @Published var mapZoomToScanToken: Int = 0
    @Published var mapFocusCoordinate = CLLocationCoordinate2D(latitude: 51.360616, longitude: -0.190938)

    /// Precomputed MapKit render buckets keyed by tileKey (updated in O(changed tiles), read by MapKit).
    private(set) var tileBuckets: [LookAroundTileBucket] = []
    private var tileBucketsByKey: [String: LookAroundTileBucket] = [:]

    /// Direct low-latency callback into MapKit's GPU-rotated FOV cone annotation (0.01ms, zero redraw).
    var onLiveCameraHeadingChanged: ((Double, Double) -> Void)?

    var primarySlot: LoadedPanoSlot?
    var secondarySlot: LoadedPanoSlot?

    private var panoLoadTask: Task<Void, Never>?
    private var meshLoadTask: Task<Void, Never>?
    private var compareLoadTask: Task<Void, Never>?
    private var tileLoadTask: Task<Void, Never>?
    private var coverageScanTask: Task<Void, Never>?

    // Smooth inertia + clean dissolve state (driven on VSync render tick).
    private var velHeading = 0.0
    private var velPitch = 0.0
    private var crossFadeProgress: Float = 0.0
    private var isCrossFading = false
    private var pendingFadeFromSlot: LoadedPanoSlot?

    private var lastHudSyncTime: CFTimeInterval = 0
    private var lastHoverSyncTime: CFTimeInterval = 0
    private var activeMeshCurve: [Float] = []

    /// Tracks `z/x/y` tiles already fetched from live `style=57` (including empty 404 tiles).
    private var scannedTileKeys: Set<String> = []
    private var lastMapRegionBounds: (minLat: Double, maxLat: Double, minLon: Double, maxLon: Double)?

    var isCoasting: Bool {
        abs(velHeading) > 0.4 || abs(velPitch) > 0.4
    }

    init() {
        guard let renderer = LookAroundPanoramaRenderer() else {
            fatalError("Metal device unavailable for Look Around viewer")
        }
        self.renderer = renderer

        let roots = Self.discoverArchiveRoots()
        do {
            self.client = try FfiLiveMuninClient(archiveRoots: roots)
        } catch {
            fatalError("Failed to initialize Look Around engine: \(error)")
        }

        renderer.onFrameTick = { [weak self] dt in
            MainActor.assumeIsolated {
                self?.advanceAnimation(dt: dt) ?? false
            }
        }
    }

    static func discoverArchiveRoots() -> [String] {
        var roots: [String] = []
        let fm = FileManager.default
        let candidates: [URL] = [
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("tools/look-around"),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("tools/look-around"),
            Bundle.main.bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("tools/look-around"),
        ]
        for url in candidates {
            let std = url.standardizedFileURL.path
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: std, isDirectory: &isDir), isDir.boolValue, !roots.contains(std) {
                roots.append(std)
            }
        }
        return roots
    }

    func attach(mtkView: InteractiveLookAroundMTKView) {
        self.mtkView = mtkView
        mtkView.syncDiscreteStateFromStore()
    }

    func bootstrap() {
        let archived = client.scanArchives()
        mergeTilesBatch(archived, markScanned: false)

        if let sutton2026 = findStop(imdataId: 13_061_436_854_452_084_163) {
            selectStop(sutton2026, alignHeadingToRig: true, recenterMap: true)
            enrichTileInBackground(z: sutton2026.tileZ, x: sutton2026.tileX, y: sutton2026.tileY)
        } else if let localFirst = tilesByKey.values.flatMap({ $0 }).first(where: { $0.hasLocalImagery }) {
            selectStop(localFirst, alignHeadingToRig: true, recenterMap: true)
            enrichTileInBackground(z: localFirst.tileZ, x: localFirst.tileX, y: localFirst.tileY)
        } else {
            explore(lat: 51.360616, lon: -0.190938, label: "Sutton High Street")
        }
    }

    func openArchiveFolder() {
        let panel = NSOpenPanel()
        panel.title = "Open Look Around Export Folder"
        panel.message = "Choose a folder containing <z>_<x>_<y> Look Around exports (e.g. tools/look-around)."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            client.addArchiveRoot(root: url.path)
            let tiles = client.scanArchives()
            mergeTilesBatch(tiles, markScanned: false)
            if let first = tiles.first?.stops.first(where: { $0.hasLocalImagery }) ?? tiles.first?.stops.first {
                selectStop(LookAroundStop(first), alignHeadingToRig: true, recenterMap: true)
            }
        }
    }

    // MARK: - Viewport Coverage Auto-Scan (Explorable Street Discovery)

    func requestMapZoomToScan() {
        mapZoomToScanToken += 1
    }

    func recenterMapOnActiveStop() {
        guard let active = activeStop else { return }
        mapFocusCoordinate = active.coordinate
        mapRecenterToken += 1
    }

    /// Called by `MKMapViewDelegate.mapView(_:regionDidChangeAnimated:)` whenever the user pans
    /// or zooms the coverage map. Auto-fetches all visible `z=17` `style=57` tiles up to
    /// `maxAutoScanTiles` so every explorable street lights up on the map.
    func handleMapRegionChanged(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) {
        let cMinLat = max(min(minLat, 84.5), -84.5)
        let cMaxLat = max(min(maxLat, 84.5), -84.5)
        let cMinLon = max(min(minLon, 179.999), -179.999)
        let cMaxLon = max(min(maxLon, 179.999), -179.999)
        guard cMaxLat > cMinLat, cMaxLon > cMinLon else { return }
        lastMapRegionBounds = (cMinLat, cMaxLat, cMinLon, cMaxLon)

        let topLeft = muninLatlonToTile(lat: cMaxLat, lon: cMinLon, zoom: 17)
        let botRight = muninLatlonToTile(lat: cMinLat, lon: cMaxLon, zoom: 17)
        let x0 = min(topLeft.x, botRight.x)
        let x1 = max(topLeft.x, botRight.x)
        let y0 = min(topLeft.y, botRight.y)
        let y1 = max(topLeft.y, botRight.y)

        let cols = Int(x1) - Int(x0) + 1
        let rows = Int(y1) - Int(y0) + 1
        let total = cols * rows

        if total > Self.maxProbeScanTiles || cols > 80 || rows > 80 {
            mapZoomTooWideForScan = true
            mapScanIsOverviewProbe = false
            mapViewHasNoCoverage = false
            coverageScanTask?.cancel()
            isScanningCoverage = false
            scanningTileCount = 0
            return
        }

        mapZoomTooWideForScan = false
        let isOverviewProbe = (total > Self.maxFullScanTiles || cols > 24 || rows > 24)
        mapScanIsOverviewProbe = isOverviewProbe
        guard autoScanCoverage else {
            mapViewHasNoCoverage = false
            return
        }

        let centerX = Double(x0 + x1) * 0.5
        let centerY = Double(y0 + y1) * 0.5
        var visibleKeys: [String] = []
        var missing: [(FfiMuninTileCoord, Double)] = []

        if isOverviewProbe {
            // Sample a globally-aligned stride grid (~25–42 tiles) so small pans reuse already
            // probed tiles instead of re-querying shifted coordinates.
            let stride = UInt32(max(2, Int(ceil(sqrt(Double(total) / 36.0)))))
            let startX = ((x0 + stride - 1) / stride) * stride
            let startY = ((y0 + stride - 1) / stride) * stride
            var xs: [UInt32] = []
            var cx = startX
            while cx <= x1 {
                xs.append(cx)
                cx += stride
            }
            if xs.isEmpty { xs.append((x0 + x1) / 2) }
            var ys: [UInt32] = []
            var cy = startY
            while cy <= y1 {
                ys.append(cy)
                cy += stride
            }
            if ys.isEmpty { ys.append((y0 + y1) / 2) }

            for x in xs {
                for y in ys {
                    let key = "17/\(x)/\(y)"
                    visibleKeys.append(key)
                    if !scannedTileKeys.contains(key) {
                        let dist = hypot(Double(x) - centerX, Double(y) - centerY)
                        missing.append((FfiMuninTileCoord(z: 17, x: x, y: y), dist))
                    }
                }
            }
        } else {
            for x in x0...x1 {
                for y in y0...y1 {
                    let key = "17/\(x)/\(y)"
                    visibleKeys.append(key)
                    if !scannedTileKeys.contains(key) {
                        let dist = hypot(Double(x) - centerX, Double(y) - centerY)
                        missing.append((FfiMuninTileCoord(z: 17, x: x, y: y), dist))
                    }
                }
            }
        }

        guard !missing.isEmpty else {
            isScanningCoverage = false
            scanningTileCount = 0
            mapViewHasNoCoverage = !isOverviewProbe
                && visibleKeys.allSatisfy { (tilesByKey[$0]?.isEmpty ?? true) }
            return
        }

        missing.sort { $0.1 < $1.1 }
        let allCoords = missing.map(\.0)

        coverageScanTask?.cancel()
        let munin = client
        coverageScanTask = Task {
            // Brief 160ms debounce so continuous map dragging doesn't fire intermediate batches.
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled else { return }

            self.isScanningCoverage = true
            self.mapViewHasNoCoverage = false
            var remaining = allCoords.count
            self.scanningTileCount = remaining

            // Stream in waves from viewport center outward so street dots appear within ~200 ms.
            var idx = 0
            while idx < allCoords.count {
                guard !Task.isCancelled else { return }
                let end = min(idx + Self.scanWaveSize, allCoords.count)
                let wave = Array(allCoords[idx..<end])
                idx = end

                let loaded = await Task.detached(priority: .utility) {
                    munin.loadTilesBatch(coords: wave)
                }.value

                guard !Task.isCancelled else { return }
                for c in wave {
                    self.scannedTileKeys.insert("\(c.z)/\(c.x)/\(c.y)")
                }
                self.mergeTilesBatch(loaded, markScanned: true)
                remaining = max(0, remaining - wave.count)
                self.scanningTileCount = remaining
            }

            self.isScanningCoverage = false
            self.scanningTileCount = 0
            self.mapViewHasNoCoverage = !isOverviewProbe
                && visibleKeys.allSatisfy { (self.tilesByKey[$0]?.isEmpty ?? true) }
        }
    }

    // MARK: - Spatial Tile Helpers (Fast 3x3 Lookup Even with 50,000+ Stops on Map)

    func stopsInNeighborhood(ofTileZ z: UInt32, x: UInt32, y: UInt32, radiusTiles: Int = 1) -> [LookAroundStop] {
        var result: [LookAroundStop] = []
        let xi = Int(x)
        let yi = Int(y)
        let maxCoord = (1 << Int(z)) - 1
        for dx in -radiusTiles...radiusTiles {
            let nx = xi + dx
            guard nx >= 0 && nx <= maxCoord else { continue }
            for dy in -radiusTiles...radiusTiles {
                let ny = yi + dy
                guard ny >= 0 && ny <= maxCoord else { continue }
                if let list = tilesByKey["\(z)/\(nx)/\(ny)"] {
                    result.append(contentsOf: list)
                }
            }
        }
        return result
    }

    func stopsNear(coordinate: CLLocationCoordinate2D, radiusTiles: Int = 1) -> [LookAroundStop] {
        let t = muninLatlonToTile(lat: coordinate.latitude, lon: coordinate.longitude, zoom: 17)
        return stopsInNeighborhood(ofTileZ: t.z, x: t.x, y: t.y, radiusTiles: radiusTiles)
    }

    private func findStop(imdataId: UInt64) -> LookAroundStop? {
        for list in tilesByKey.values {
            if let hit = list.first(where: { $0.imdataId == imdataId }) {
                return hit
            }
        }
        return nil
    }

    // MARK: - Tile Discovery & Exploration

    func explore(preset: LookAroundPreset) {
        explore(lat: preset.lat, lon: preset.lon, label: preset.name)
    }

    func explore(lat: Double, lon: Double, label: String? = nil, keepHeading: Bool = false) {
        errorMessage = nil
        isLoadingTile = true
        statusText = label.map { "Finding Look Around near \($0)…" }
            ?? String(format: "Finding Look Around at %.5f, %.5f…", lat, lon)
        mapFocusCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        if !keepHeading {
            mapRecenterToken += 1
        }

        tileLoadTask?.cancel()
        let munin = client
        tileLoadTask = Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<FfiMuninTileData, Error> in
                do {
                    return .success(try munin.loadTileAt(lat: lat, lon: lon))
                } catch {
                    return .failure(error)
                }
            }.value

            guard !Task.isCancelled else { return }
            self.isLoadingTile = false
            switch result {
            case .success(let tile):
                self.mergeTilesBatch([tile], markScanned: true)
                let stops = tile.stops.map(LookAroundStop.init)
                if let nearest = Self.nearestStop(toLat: lat, lon: lon, in: stops, preferLatest: true) {
                    self.selectStop(
                        nearest,
                        alignHeadingToRig: !keepHeading,
                        recenterMap: !keepHeading
                    )
                } else {
                    self.errorMessage = "No capture stops found in tile \(tile.z)/\(tile.x)/\(tile.y)."
                }
            case .failure(let err):
                let tc = muninLatlonToTile(lat: lat, lon: lon, zoom: 17)
                self.scannedTileKeys.insert("\(tc.z)/\(tc.x)/\(tc.y)")
                self.errorMessage = err.localizedDescription
                self.statusText = "No coverage at tapped point"
            }
        }
    }

    private func enrichTileInBackground(z: UInt32, x: UInt32, y: UInt32) {
        let key = "\(z)/\(x)/\(y)"
        guard !scannedTileKeys.contains(key) else { return }
        scannedTileKeys.insert(key)
        let munin = client
        Task {
            let tile = await Task.detached(priority: .utility) {
                try? munin.loadTile(z: z, x: x, y: y)
            }.value
            guard let tile else { return }
            self.mergeTilesBatch([tile], markScanned: true)
            if let cur = self.activeStop,
               let refreshed = self.tilesByKey[key]?.first(where: { $0.imdataId == cur.imdataId })
            {
                self.activeStop = refreshed
                self.recomputeNeighborsAndEras(for: refreshed)
                if let slot = self.primarySlot, slot.stop.imdataId == refreshed.imdataId {
                    self.primarySlot = LoadedPanoSlot(
                        stop: refreshed,
                        lod: slot.lod,
                        textures: slot.textures,
                        fromCache: slot.fromCache
                    )
                    self.mtkView?.syncDiscreteStateFromStore()
                }
            }
        }
    }

    private func mergeTilesBatch(_ ffiTiles: [FfiMuninTileData], markScanned: Bool) {
        guard !ffiTiles.isEmpty else { return }
        var anyChanged = false
        var touchedActiveNeighborhood = false
        let curStop = activeStop
        for ffiTile in ffiTiles {
            let key = "\(ffiTile.z)/\(ffiTile.x)/\(ffiTile.y)"
            if markScanned {
                scannedTileKeys.insert(key)
            }
            if let cur = curStop,
               ffiTile.z == cur.tileZ,
               abs(Int(ffiTile.x) - Int(cur.tileX)) <= 1,
               abs(Int(ffiTile.y) - Int(cur.tileY)) <= 1
            {
                touchedActiveNeighborhood = true
            }
            let incoming = ffiTile.stops.map(LookAroundStop.init)
            var byId: [UInt64: LookAroundStop] = [:]
            for existing in tilesByKey[key] ?? [] {
                byId[existing.imdataId] = existing
            }
            for stop in incoming {
                if let prev = byId[stop.imdataId], prev.hasLocalImagery && !stop.hasLocalImagery {
                    if stop.buildId != 0 {
                        byId[stop.imdataId] = stop
                    }
                } else {
                    byId[stop.imdataId] = stop
                }
            }
            let merged = Array(byId.values).sorted {
                if $0.timestampMs != $1.timestampMs { return $0.timestampMs > $1.timestampMs }
                return $0.imdataId < $1.imdataId
            }
            tilesByKey[key] = merged
            tileBucketsByKey[key] = LookAroundTileBucket(tileKey: key, stops: merged)
            anyChanged = true
        }
        guard anyChanged else { return }
        tileBuckets = Array(tileBucketsByKey.values)
        totalStopCount = tilesByKey.values.reduce(0) { $0 + $1.count }
        stopsRevision += 1
        if touchedActiveNeighborhood, let cur = curStop {
            recomputeNeighborsAndEras(for: cur)
        }
    }

    // MARK: - Stop Selection, Progressive Streaming & MCP4 Depth Info

    func selectStop(
        _ stop: LookAroundStop,
        alignHeadingToRig: Bool = false,
        recenterMap: Bool = false,
        preserveSplitCompare: Bool = false
    ) {
        errorMessage = nil
        let previousSlot = primarySlot
        activeStop = stop
        activeMeshCurve = []
        activeMeshAlt = nil
        activeMesh = nil
        renderer.updateDepthMesh(nil)
        hoverDistanceMeters = nil
        hoverIsGround = true
        renderer.walkHoverTarget = nil

        mapFocusCoordinate = stop.coordinate
        if recenterMap {
            mapRecenterToken += 1
        }
        if alignHeadingToRig {
            camera.headingDeg = stop.headingDeg
            camera.pitchDeg = 1.0
            camera.normalize()
            renderer.camera = camera
            onLiveCameraHeadingChanged?(camera.headingDeg, camera.fovDeg)
        }
        if !preserveSplitCompare {
            splitCompareEnabled = false
            comparisonStop = nil
        }

        recomputeNeighborsAndEras(for: stop)
        enrichTileInBackground(z: stop.tileZ, x: stop.tileX, y: stop.tileY)

        if !splitCompareEnabled, let prev = previousSlot, prev.stop.imdataId != stop.imdataId {
            pendingFadeFromSlot = prev
        } else {
            pendingFadeFromSlot = nil
        }

        loadPanoFaces(for: stop, intoComparisonSlot: false)
        loadMeshInfo(for: stop)
    }

    private func loadMeshInfo(for stop: LookAroundStop) {
        let targetId = stop.imdataId
        let munin = client
        meshLoadTask?.cancel()
        meshLoadTask = Task {
            let decoded = await Task.detached(priority: .utility) { () -> (FfiMuninMesh, LookAroundDepthMesh)? in
                guard let ffiMesh = try? munin.fetchPanoMesh(
                    imdataId: stop.imdataId,
                    buildId: stop.buildId,
                    tileZ: stop.tileZ,
                    tileX: stop.tileX,
                    tileY: stop.tileY
                ) else { return nil }
                return (ffiMesh, LookAroundDepthMesh(ffi: ffiMesh))
            }.value
            guard !Task.isCancelled, self.activeStop?.imdataId == targetId, let (ffiMesh, mesh) = decoded else {
                return
            }
            self.activeMeshAlt = ffiMesh.alt
            self.activeMeshCurve = ffiMesh.azimuthCurve
            self.activeMesh = mesh
            self.renderer.updateDepthMesh(mesh)
            self.mtkView?.syncDiscreteStateFromStore()
        }
    }

    func exportActiveMesh() {
        guard let stop = activeStop else { return }
        let panel = NSOpenPanel()
        panel.title = "Export Decoded MCP4 3D Mesh (.obj + RGB .ply)"
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        isExportingMesh = true
        exportNotice = nil
        let munin = client
        let lod = loadedLod ?? (stop.minLod > 0 ? stop.minLod : 2)
        let ffiFaces = stop.faces.map {
            FfiMuninFaceCalibration(
                index: $0.index,
                fovSDeg: $0.fovSDeg,
                fovHDeg: $0.fovHDeg,
                cyDeg: $0.cyDeg,
                yawDeg: $0.yawDeg,
                pitchDeg: $0.pitchDeg,
                rollDeg: $0.rollDeg
            )
        }
        Task {
            let res = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                do {
                    let plyPath = try munin.exportPanoMesh(
                        imdataId: stop.imdataId,
                        buildId: stop.buildId,
                        tileZ: stop.tileZ,
                        tileX: stop.tileX,
                        tileY: stop.tileY,
                        lod: lod,
                        faces: ffiFaces,
                        outDir: folder.path
                    )
                    return .success(plyPath)
                } catch {
                    return .failure(error)
                }
            }.value
            self.isExportingMesh = false
            switch res {
            case .success(let plyPath):
                let name = URL(fileURLWithPath: plyPath).lastPathComponent
                self.exportNotice = "Exported \(name) + .obj"
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: plyPath)])
                Task {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if self.exportNotice == "Exported \(name) + .obj" {
                        self.exportNotice = nil
                    }
                }
            case .failure(let err):
                self.errorMessage = "Mesh export failed: \(err.localizedDescription)"
            }
        }
    }

    func switchToEra(_ era: TimeTravelEra) {
        guard era.stop.imdataId != activeStop?.imdataId else { return }
        if splitCompareEnabled {
            let oldActive = activeStop
            selectStop(era.stop, alignHeadingToRig: false, recenterMap: false, preserveSplitCompare: true)
            if let old = oldActive, old.eraKey != era.eraKey {
                loadComparisonStop(old)
            }
        } else {
            selectStop(era.stop, alignHeadingToRig: false, recenterMap: false)
        }
    }

    func toggleSplitCompare() {
        guard let active = activeStop else { return }
        if splitCompareEnabled {
            splitCompareEnabled = false
            comparisonStop = nil
            secondarySlot = nil
            mtkView?.syncDiscreteStateFromStore()
            return
        }
        guard let otherEra = availableEras.first(where: { $0.eraKey != active.eraKey }) else {
            return
        }
        splitCompareEnabled = true
        renderer.walkHoverTarget = nil
        hoverDistanceMeters = nil
        loadComparisonStop(otherEra.stop)
    }

    func loadComparisonStop(_ stop: LookAroundStop) {
        comparisonStop = stop
        isCrossFading = false
        pendingFadeFromSlot = nil
        crossFadeProgress = 0.0
        renderer.crossFade = 0.0
        renderer.glideZoomScale = 1.0
        loadPanoFaces(for: stop, intoComparisonSlot: true)
    }

    private func loadPanoFaces(for stop: LookAroundStop, intoComparisonSlot: Bool) {
        let targetId = stop.imdataId
        let munin = client
        let renderer = self.renderer
        let minLod = stop.minLod > 0 ? stop.minLod : 2
        let maxLod = stop.maxLod >= minLod ? stop.maxLod : 7

        if intoComparisonSlot {
            compareLoadTask?.cancel()
        } else {
            panoLoadTask?.cancel()
            isLoadingPano = true
            statusText = stop.hasLocalImagery
                ? "Loading \(stop.shortDateLabel) (local)…"
                : "Streaming \(stop.shortDateLabel)…"
        }

        let task = Task {
            if !stop.hasLocalImagery && maxLod > minLod {
                let previewRes = await Task.detached(priority: .userInitiated) {
                    try? munin.fetchPanoFaces(
                        imdataId: stop.imdataId,
                        buildId: stop.buildId,
                        tileZ: stop.tileZ,
                        tileX: stop.tileX,
                        tileY: stop.tileY,
                        lod: maxLod
                    )
                }.value

                if !Task.isCancelled, let faces = previewRes, !faces.isEmpty {
                    let slot = Self.uploadTextures(stop: stop, lod: maxLod, faces: faces, renderer: renderer)
                    self.applyLoadedSlot(slot, targetId: targetId, isComparison: intoComparisonSlot)
                }
            }

            guard !Task.isCancelled else { return }

            let hdRes = await Task.detached(priority: .userInitiated) { () -> Result<[FfiMuninDecodedFace], Error> in
                do {
                    return .success(
                        try munin.fetchPanoFaces(
                            imdataId: stop.imdataId,
                            buildId: stop.buildId,
                            tileZ: stop.tileZ,
                            tileX: stop.tileX,
                            tileY: stop.tileY,
                            lod: minLod
                        )
                    )
                } catch {
                    return .failure(error)
                }
            }.value

            guard !Task.isCancelled else { return }
            switch hdRes {
            case .success(let faces):
                let slot = Self.uploadTextures(stop: stop, lod: minLod, faces: faces, renderer: renderer)
                self.applyLoadedSlot(slot, targetId: targetId, isComparison: intoComparisonSlot)
                if !intoComparisonSlot {
                    self.isLoadingPano = false
                    self.statusText = "\(stop.fullDateLabel) · LOD \(minLod)\(slot.fromCache ? " (cached)" : "")"
                }
            case .failure(let err):
                if !intoComparisonSlot {
                    self.isLoadingPano = false
                    self.errorMessage = err.localizedDescription
                    self.statusText = "Failed to load panorama"
                }
            }
        }

        if intoComparisonSlot {
            compareLoadTask = task
        } else {
            panoLoadTask = task
        }
    }

    private nonisolated static func uploadTextures(
        stop: LookAroundStop,
        lod: UInt32,
        faces: [FfiMuninDecodedFace],
        renderer: LookAroundPanoramaRenderer
    ) -> LoadedPanoSlot {
        var textures = [MTLTexture?](repeating: nil, count: 6)
        var allCached = true
        for face in faces {
            let idx = Int(face.face)
            guard idx >= 0, idx < 6 else { continue }
            allCached = allCached && face.fromCache
            textures[idx] = renderer.makeTexture(
                width: Int(face.width),
                height: Int(face.height),
                rgbaBytes: face.rgbaBytes
            )
        }
        return LoadedPanoSlot(stop: stop, lod: lod, textures: textures, fromCache: allCached)
    }

    private func applyLoadedSlot(_ slot: LoadedPanoSlot, targetId: UInt64, isComparison: Bool) {
        if isComparison {
            guard comparisonStop?.imdataId == targetId else { return }
            secondarySlot = slot
            mtkView?.syncDiscreteStateFromStore()
        } else {
            guard activeStop?.imdataId == targetId else { return }
            let isFirstArrivalForStop = (primarySlot?.stop.imdataId != targetId)
            primarySlot = slot
            loadedLod = slot.lod

            if isFirstArrivalForStop, !splitCompareEnabled, let outgoing = pendingFadeFromSlot {
                pendingFadeFromSlot = nil
                secondarySlot = outgoing
                crossFadeProgress = 1.0
                isCrossFading = true
                renderer.secondarySlot = outgoing
                renderer.crossFade = 1.0
                renderer.glideZoomScale = 1.0
                mtkView?.syncDiscreteStateFromStore()
                mtkView?.startAnimating()
            } else {
                mtkView?.syncDiscreteStateFromStore()
            }
        }
    }

    // MARK: - 3D MCP4 Depth-Mesh Raycasting & Click-to-Walk Anywhere on the Street

    func resolveWalkTarget(forRayEnu ray: SIMD3<Double>) -> WalkHoverTarget? {
        guard let cur = activeStop else { return nil }

        let hitE: Double
        let hitN: Double
        let hitU: Double
        let hitNormal: SIMD3<Float>
        let hitRange: Double
        let isGround: Bool

        // Prefer true 3D Möller-Trumbore intersection against the decoded MCP4 Edgebreaker mesh.
        if let mesh = activeMesh, mesh.panoId == cur.imdataId {
            guard let hit = mesh.raycast(dirEnu: ray, minDistance: 1.0, maxDistance: 240.0) else {
                return nil
            }
            hitE = hit.pointEnu.x
            hitN = hit.pointEnu.y
            hitU = hit.pointEnu.z
            hitNormal = SIMD3<Float>(
                Float(hit.normalEnu.x),
                Float(hit.normalEnu.y),
                Float(hit.normalEnu.z)
            )
            hitRange = hit.distanceMeters
            isGround = hit.isGroundLike
        } else {
            // Smooth fallback to the local ground plane during the ~50ms before MCP4 arrives.
            guard ray.z < -0.014 && ray.z > -0.94 else { return nil }
            let bearing = Self.headingFromEnu(east: ray.x, north: ray.y)
            let pitchAlong = cur.pitchDeg * cos((bearing - cur.headingDeg) * .pi / 180.0)
            let effectiveSlope = tan(max(min(pitchAlong, 6.0), -6.0) * .pi / 180.0)
            let camHeight = 2.65
            let denom = max((-ray.z) + hypot(ray.x, ray.y) * effectiveSlope, (-ray.z) * 0.5)
            guard denom > 0.012 else { return nil }
            let t = min(max(camHeight / denom, 2.6), 140.0)
            hitE = ray.x * t
            hitN = ray.y * t
            hitU = ray.z * t
            hitNormal = SIMD3<Float>(0, 0, 1)
            hitRange = t
            isGround = true
        }

        let hitHorizDist = hypot(hitE, hitN)
        let bearing = Self.headingFromEnu(east: hitE, north: hitN)
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = max(111_320.0 * cos(cur.lat * .pi / 180.0), 1000.0)
        let hitLat = cur.lat + hitN / metersPerDegLat
        let hitLon = cur.lon + hitE / metersPerDegLon

        // Non-ground surface (building wall, facade, tree, pole): show true-normal 3D reticle + laser range!
        if !isGround {
            guard hitRange >= 1.5 && hitRange <= 220.0 else { return nil }
            return WalkHoverTarget(
                stop: nil,
                lat: hitLat,
                lon: hitLon,
                enuOffset: SIMD3<Float>(Float(hitE), Float(hitN), Float(hitU)),
                normalEnu: hitNormal,
                isGroundLike: false,
                hitDistanceMeters: hitRange,
                distanceMeters: hitRange,
                bearingDeg: bearing
            )
        }

        guard hitHorizDist >= 1.8 && hitHorizDist <= 165.0 else { return nil }

        let snapRadius = max(14.0, hitHorizDist * 0.36)
        var bestSameEra: (LookAroundStop, Double)?
        var bestAnyEra: (LookAroundStop, Double)?

        // Fast 3x3 z=17 tile neighborhood lookup (< 0.05ms even with 50,000+ stops loaded).
        let localStops = stopsInNeighborhood(ofTileZ: cur.tileZ, x: cur.tileX, y: cur.tileY, radiusTiles: 1)
        for stop in localStops {
            guard stop.imdataId != cur.imdataId else { continue }
            let dE = (stop.lon - cur.lon) * metersPerDegLon
            let dN = (stop.lat - cur.lat) * metersPerDegLat
            let distFromHit = hypot(dE - hitE, dN - hitN)
            guard distFromHit <= snapRadius else { continue }
            if stop.eraKey == cur.eraKey {
                if bestSameEra == nil || distFromHit < bestSameEra!.1 {
                    bestSameEra = (stop, distFromHit)
                }
            }
            if bestAnyEra == nil || distFromHit < bestAnyEra!.1 {
                bestAnyEra = (stop, distFromHit)
            }
        }

        if let snapped = bestSameEra?.0 ?? bestAnyEra?.0 {
            let sE = (snapped.lon - cur.lon) * metersPerDegLon
            let sN = (snapped.lat - cur.lat) * metersPerDegLat
            let sDist = hypot(sE, sN)
            let sBrg = Self.headingFromEnu(east: sE, north: sN)
            return WalkHoverTarget(
                stop: snapped,
                lat: snapped.lat,
                lon: snapped.lon,
                enuOffset: SIMD3<Float>(Float(hitE), Float(hitN), Float(hitU)),
                normalEnu: hitNormal,
                isGroundLike: true,
                hitDistanceMeters: hitRange,
                distanceMeters: sDist,
                bearingDeg: sBrg
            )
        }

        let tile = muninLatlonToTile(lat: hitLat, lon: hitLon, zoom: 17)
        let key = "\(tile.z)/\(tile.x)/\(tile.y)"
        if !scannedTileKeys.contains(key) {
            return WalkHoverTarget(
                stop: nil,
                lat: hitLat,
                lon: hitLon,
                enuOffset: SIMD3<Float>(Float(hitE), Float(hitN), Float(hitU)),
                normalEnu: hitNormal,
                isGroundLike: true,
                hitDistanceMeters: hitRange,
                distanceMeters: hitRange,
                bearingDeg: bearing
            )
        }

        // Still show the ground 3D disc even on sidewalks/plazas without a nearby capture stop.
        return WalkHoverTarget(
            stop: nil,
            lat: hitLat,
            lon: hitLon,
            enuOffset: SIMD3<Float>(Float(hitE), Float(hitN), Float(hitU)),
            normalEnu: hitNormal,
            isGroundLike: true,
            hitDistanceMeters: hitRange,
            distanceMeters: hitRange,
            bearingDeg: bearing
        )
    }

    func walk(to target: WalkHoverTarget) {
        guard target.isGroundLike else { return }
        stopInertia()
        if let stop = target.stop {
            selectStop(stop, alignHeadingToRig: false, recenterMap: false)
        } else {
            explore(lat: target.lat, lon: target.lon, keepHeading: true)
        }
    }

    func updateHoverHint(_ target: WalkHoverTarget?) {
        let now = CACurrentMediaTime()
        if target == nil {
            if hoverDistanceMeters != nil {
                hoverDistanceMeters = nil
            }
            return
        }
        guard now - lastHoverSyncTime >= 0.06 else { return }
        lastHoverSyncTime = now
        hoverDistanceMeters = target?.hitDistanceMeters
        hoverIsGround = target?.isGroundLike ?? true
    }

    // MARK: - Street Stepping & Time Travel Analysis

    func stepForward() {
        step(towardHeading: renderer.camera.headingDeg)
    }

    func stepBackward() {
        step(towardHeading: (renderer.camera.headingDeg + 180.0).truncatingRemainder(dividingBy: 360.0))
    }

    func step(towardHeading targetHeading: Double) {
        guard let cur = activeStop else { return }
        let localStops = stopsInNeighborhood(ofTileZ: cur.tileZ, x: cur.tileX, y: cur.tileY, radiusTiles: 1)
        let candidates = localStops.compactMap { stop -> (LookAroundStop, Double, Double, Bool)? in
            guard stop.imdataId != cur.imdataId else { return nil }
            let dist = muninHaversineMeters(
                lat1: cur.lat,
                lon1: cur.lon,
                lat2: stop.lat,
                lon2: stop.lon
            )
            guard dist >= 3.0, dist <= 90.0 else { return nil }
            let brg = muninBearingDegrees(
                lat1: cur.lat,
                lon1: cur.lon,
                lat2: stop.lat,
                lon2: stop.lon
            )
            let diff = abs(Self.signedAngleDelta(from: targetHeading, to: brg))
            guard diff <= 52.0 else { return nil }
            return (stop, dist, diff, stop.eraKey == cur.eraKey)
        }

        let best = candidates.min { a, b in
            if a.3 != b.3 { return a.3 && !b.3 }
            let scoreA = a.2 * 0.8 + abs(a.1 - 16.0) * 0.65
            let scoreB = b.2 * 0.8 + abs(b.1 - 16.0) * 0.65
            return scoreA < scoreB
        }

        if let next = best?.0 {
            selectStop(next, alignHeadingToRig: false, recenterMap: false)
        } else {
            let (nextLat, nextLon) = Self.offsetCoordinate(
                lat: cur.lat,
                lon: cur.lon,
                bearingDeg: targetHeading,
                distanceMeters: 40.0
            )
            let nextTile = muninLatlonToTile(lat: nextLat, lon: nextLon, zoom: 17)
            let key = "\(nextTile.z)/\(nextTile.x)/\(nextTile.y)"
            if !scannedTileKeys.contains(key) {
                explore(lat: nextLat, lon: nextLon, keepHeading: true)
            } else {
                statusText = "End of street coverage in this direction"
            }
        }
    }

    private func recomputeNeighborsAndEras(for cur: LookAroundStop) {
        let localStops = stopsInNeighborhood(ofTileZ: cur.tileZ, x: cur.tileX, y: cur.tileY, radiusTiles: 1)

        var bestByEra: [String: (LookAroundStop, Double)] = [:]
        for stop in localStops {
            let dist = muninHaversineMeters(
                lat1: cur.lat,
                lon1: cur.lon,
                lat2: stop.lat,
                lon2: stop.lon
            )
            guard dist <= 70.0 else { continue }
            let key = stop.eraKey
            if stop.imdataId == cur.imdataId {
                bestByEra[key] = (stop, 0.0)
            } else if let prev = bestByEra[key] {
                if prev.0.imdataId != cur.imdataId && dist < prev.1 {
                    bestByEra[key] = (stop, dist)
                }
            } else {
                bestByEra[key] = (stop, dist)
            }
        }
        availableEras = bestByEra.map { key, pair in
            TimeTravelEra(
                eraKey: key,
                label: pair.0.shortDateLabel,
                year: pair.0.captureYear,
                stop: pair.0,
                distanceMeters: pair.1
            )
        }
        .sorted { $0.stop.timestampMs > $1.stop.timestampMs }

        let nearby = localStops.compactMap { stop -> NearbyStepTarget? in
            guard stop.imdataId != cur.imdataId else { return nil }
            let dist = muninHaversineMeters(
                lat1: cur.lat,
                lon1: cur.lon,
                lat2: stop.lat,
                lon2: stop.lon
            )
            guard dist >= 3.5, dist <= 55.0 else { return nil }
            let brg = muninBearingDegrees(
                lat1: cur.lat,
                lon1: cur.lon,
                lat2: stop.lat,
                lon2: stop.lon
            )
            let diff = Self.signedAngleDelta(from: renderer.camera.headingDeg, to: brg)
            return NearbyStepTarget(
                stop: stop,
                distanceMeters: dist,
                bearingDeg: brg,
                angleDiffDeg: diff
            )
        }
        .sorted {
            let sameA = $0.stop.eraKey == cur.eraKey
            let sameB = $1.stop.eraKey == cur.eraKey
            if sameA != sameB { return sameA }
            return $0.distanceMeters < $1.distanceMeters
        }
        nearbyTargets = Array(nearby.prefix(6))
    }

    // MARK: - Live Zero-Lag Camera Sync & Smooth Inertia

    func notifyLiveCamera(_ live: LookAroundCamera, forceHUD: Bool) {
        onLiveCameraHeadingChanged?(live.headingDeg, live.fovDeg)
        let now = CACurrentMediaTime()
        if forceHUD || (now - lastHudSyncTime >= 0.05) {
            lastHudSyncTime = now
            camera = live
        }
    }

    func startInertia(velHeading: Double, velPitch: Double) {
        self.velHeading = velHeading
        self.velPitch = velPitch
    }

    func stopInertia() {
        velHeading = 0
        velPitch = 0
    }

    func nudgeCamera(dHeading: Double, dPitch: Double) {
        stopInertia()
        renderer.camera.headingDeg += dHeading
        renderer.camera.pitchDeg += dPitch
        renderer.camera.normalize()
        notifyLiveCamera(renderer.camera, forceHUD: true)
        mtkView?.requestImmediateRedraw()
    }

    func zoomFov(delta: Double) {
        stopInertia()
        renderer.camera.fovDeg += delta
        renderer.camera.normalize()
        notifyLiveCamera(renderer.camera, forceHUD: true)
        mtkView?.requestImmediateRedraw()
    }

    func faceNorth() {
        stopInertia()
        renderer.camera.headingDeg = 0.0
        renderer.camera.pitchDeg = 0.0
        renderer.camera.normalize()
        notifyLiveCamera(renderer.camera, forceHUD: true)
        mtkView?.requestImmediateRedraw()
    }

    func resetView() {
        stopInertia()
        renderer.camera.headingDeg = activeStop?.headingDeg ?? 0.0
        renderer.camera.pitchDeg = 1.0
        renderer.camera.fovDeg = 78.0
        renderer.camera.normalize()
        notifyLiveCamera(renderer.camera, forceHUD: true)
        mtkView?.requestImmediateRedraw()
    }

    private func advanceAnimation(dt: CFTimeInterval) -> Bool {
        var needsMore = false

        if abs(velHeading) > 0.4 || abs(velPitch) > 0.4 {
            renderer.camera.headingDeg += velHeading * dt
            renderer.camera.pitchDeg += velPitch * dt
            renderer.camera.normalize()
            let decay = pow(0.004, dt)
            velHeading *= decay
            velPitch *= decay
            notifyLiveCamera(renderer.camera, forceHUD: false)
            needsMore = true
        } else if velHeading != 0 || velPitch != 0 {
            velHeading = 0
            velPitch = 0
            notifyLiveCamera(renderer.camera, forceHUD: true)
        }

        if isCrossFading {
            let duration: Float = 0.22
            crossFadeProgress -= Float(dt) / duration
            if crossFadeProgress <= 0 {
                crossFadeProgress = 0
                isCrossFading = false
                renderer.glideZoomScale = 1.0
                if !splitCompareEnabled {
                    secondarySlot = nil
                    renderer.secondarySlot = nil
                }
            } else {
                needsMore = true
            }
            let t = crossFadeProgress
            renderer.crossFade = t * t * (3.0 - 2.0 * t)
            renderer.glideZoomScale = 1.0
        }

        return needsMore
    }

    // MARK: - Headless Visual Verification Snapshots

    func renderPreviewSuite(to outputDir: URL) -> Bool {
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let archived = client.scanArchives()
        mergeTilesBatch(archived, markScanned: false)
        guard
            let sutton2026 = findStop(imdataId: 13_061_436_854_452_084_163),
            let faces2026 = try? client.fetchPanoFaces(
                imdataId: sutton2026.imdataId,
                buildId: sutton2026.buildId,
                tileZ: sutton2026.tileZ,
                tileX: sutton2026.tileX,
                tileY: sutton2026.tileY,
                lod: sutton2026.minLod
            )
        else {
            NSLog("renderPreviewSuite: Sutton 2026 local archive not found")
            return false
        }

        let slot2026 = Self.uploadTextures(
            stop: sutton2026,
            lod: sutton2026.minLod,
            faces: faces2026,
            renderer: renderer
        )
        renderer.primarySlot = slot2026
        renderer.secondarySlot = nil
        renderer.splitCompare = false
        renderer.crossFade = 0
        renderer.glideZoomScale = 1.0
        renderer.debugSeams = false

        renderer.camera = LookAroundCamera(headingDeg: 102.0, pitchDeg: 1.0, fovDeg: 78.0)
        renderer.walkHoverTarget = WalkHoverTarget(
            stop: sutton2026,
            lat: sutton2026.lat,
            lon: sutton2026.lon,
            enuOffset: SIMD3<Float>(16.0, -3.5, -2.65),
            normalEnu: SIMD3<Float>(0, 0, 1),
            isGroundLike: true,
            hitDistanceMeters: 16.4,
            distanceMeters: 16.4,
            bearingDeg: 102.0
        )
        var ok = renderer.renderOffscreenPNG(
            width: 1440,
            height: 820,
            to: outputDir.appendingPathComponent("sutton-2026-wide-walkdisc.png")
        )
        renderer.walkHoverTarget = nil

        if let ffiMesh = try? client.fetchPanoMesh(
            imdataId: sutton2026.imdataId,
            buildId: sutton2026.buildId,
            tileZ: sutton2026.tileZ,
            tileX: sutton2026.tileX,
            tileY: sutton2026.tileY
        ) {
            let depthMesh = LookAroundDepthMesh(ffi: ffiMesh)
            renderer.updateDepthMesh(depthMesh)
            renderer.showDepthMesh = true
            ok = ok && renderer.renderOffscreenPNG(
                width: 1440,
                height: 820,
                to: outputDir.appendingPathComponent("sutton-2026-3d-wireframe.png")
            )
            renderer.showDepthMesh = false
        }

        ok = ok && renderer.renderOffscreenPNG(
            width: 960,
            height: 760,
            to: outputDir.appendingPathComponent("sutton-2026-split-aspect.png")
        )
        return ok
    }

    // MARK: - Geodesic Helpers

    private static func headingFromEnu(east: Double, north: Double) -> Double {
        var h = atan2(east, north) * 180.0 / .pi
        if h < 0 { h += 360.0 }
        return h
    }

    private static func nearestStop(
        toLat lat: Double,
        lon: Double,
        in stops: [LookAroundStop],
        preferLatest: Bool
    ) -> LookAroundStop? {
        guard !stops.isEmpty else { return nil }
        let scored = stops.map { s in
            (s, muninHaversineMeters(lat1: lat, lon1: lon, lat2: s.lat, lon2: s.lon))
        }
        guard let minDist = scored.map(\.1).min() else { return nil }
        if preferLatest {
            let near = scored.filter { $0.1 <= minDist + 12.0 }
            if let newest = near.max(by: { $0.0.timestampMs < $1.0.timestampMs }) {
                return newest.0
            }
        }
        return scored.min(by: { $0.1 < $1.1 })?.0
    }

    private static func signedAngleDelta(from a: Double, to b: Double) -> Double {
        var d = (b - a).truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        return d
    }

    private static func offsetCoordinate(
        lat: Double,
        lon: Double,
        bearingDeg: Double,
        distanceMeters: Double
    ) -> (Double, Double) {
        let r = 6_371_000.0
        let d = distanceMeters / r
        let brg = bearingDeg * .pi / 180.0
        let lat1 = lat * .pi / 180.0
        let lon1 = lon * .pi / 180.0
        let lat2 = asin(sin(lat1) * cos(d) + cos(lat1) * sin(d) * cos(brg))
        let lon2 = lon1 + atan2(sin(brg) * sin(d) * cos(lat1), cos(d) - sin(lat1) * sin(lat2))
        return (lat2 * 180.0 / .pi, lon2 * 180.0 / .pi)
    }
}
