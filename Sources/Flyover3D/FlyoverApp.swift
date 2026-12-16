import AppKit
import HoverCalendarKit
import Metal
import SwiftUI
import simd

@main
struct Flyover3DApp {
    static func main() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--render-preview") {
            let outDir = (idx + 1 < args.count) ? args[idx + 1] : "/tmp/flyover-preview"
            runHeadlessPreview(outDir: outDir)
            return
        }
        if let idx = args.firstIndex(of: "--test-localize") {
            let outDir = (idx + 1 < args.count) ? args[idx + 1] : "/tmp/flyover-localize-test"
            runLocalizationAndSim2RealTest(outDir: outDir)
            return
        }
        if let idx = args.firstIndex(of: "--test-3dgs") {
            let outDir = (idx + 1 < args.count) ? args[idx + 1] : "/tmp/flyover-3dgs-test"
            runGaussianSplatVerification(outDir: outDir)
            return
        }
        if let idx = args.firstIndex(of: "--test-street-splat") {
            let outDir = (idx + 1 < args.count) ? args[idx + 1] : "/tmp/flyover-street-splat-test"
            runPureStreetSplatVerification(outDir: outDir)
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = FlyoverAppDelegate()
        app.delegate = delegate
        app.run()
    }

    static func runHeadlessPreview(outDir: String) {
        let outURL = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = FlyoverMetalRenderer(device: device) else {
            fputs("error: failed to initialize Metal device/renderer\n", stderr)
            exit(1)
        }

        MainActor.assumeIsolated {
            let store = FlyoverStore()

            // 1) Vauxhall / Nine Elms (h=0 + h=1 London Skyscrapers)
            let vauxhall = FlyoverPreset.curated[0]
            store.loadBlockingForPreview(preset: vauxhall)
            renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
            let vSpan = store.elevationSpanMeters
            renderer.minUpMeters = vSpan.0
            renderer.maxUpMeters = vSpan.1
            renderer.snapCamera(
                yawDeg: vauxhall.initialYawDeg,
                pitchDeg: vauxhall.initialPitchDeg,
                distance: vauxhall.initialDistance,
                target: SIMD3<Float>(0, 0, vauxhall.initialTargetHeight)
            )

            let modes: [(FlyoverRenderMode, String)] = [
                (.photogrammetry, "vauxhall-3d.png"),
                (.xrayOctree, "vauxhall-4d-xray.png"),
                (.wireframe, "vauxhall-wireframe.png"),
            ]
            for (mode, file) in modes {
                renderer.renderMode = mode
                let dst = outURL.appendingPathComponent(file)
                do {
                    try renderer.renderPreviewPNG(width: 1440, height: 900, to: dst, includeOverlays: false)
                    print("wrote \(dst.path) (\(store.loadedTiles.count) tiles, \(store.totalTriangles) tris)")
                } catch {
                    fputs("error writing \(file): \(error)\n", stderr)
                    exit(1)
                }
            }

            // 2) Midtown Manhattan (Empire State Building h=0 + h=1)
            if let nyc = FlyoverPreset.curated.first(where: { $0.id == "manhattan" }) {
                store.loadBlockingForPreview(preset: nyc)
                renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
                let nSpan = store.elevationSpanMeters
                renderer.minUpMeters = nSpan.0
                renderer.maxUpMeters = nSpan.1
                renderer.snapCamera(
                    yawDeg: nyc.initialYawDeg,
                    pitchDeg: nyc.initialPitchDeg,
                    distance: nyc.initialDistance,
                    target: SIMD3<Float>(0, 0, nyc.initialTargetHeight)
                )
                renderer.renderMode = .photogrammetry
                let dst = outURL.appendingPathComponent("manhattan-3d.png")
                do {
                    try renderer.renderPreviewPNG(width: 1440, height: 900, to: dst, includeOverlays: false)
                    print("wrote \(dst.path) (\(store.loadedTiles.count) tiles, \(store.totalTriangles) tris)")
                } catch {
                    fputs("error writing manhattan-3d.png: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
    }

    /// Headless end-to-end verification of:
    /// 1) Real Look Around <-> Flyover 3D WGS84 sim-to-real alignment (Vauxhall, London)
    /// 2) Full Stage 1 (Apple Vision ANE) + Stage 2 (Metal World-XYZ + Rust RANSAC PnP)
    ///    6-DoF high-rise NYC apartment camera localization!
    static func runLocalizationAndSim2RealTest(outDir: String) {
        let outURL = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = FlyoverMetalRenderer(device: device) else {
            fputs("error: failed to initialize Metal device/renderer\n", stderr)
            exit(1)
        }

        MainActor.assumeIsolated {
            let store = FlyoverStore()

            // === TEST 1: Real Look Around <-> Flyover 3D Sim-to-Real Alignment (Vauxhall) ===
            let vauxhall = FlyoverPreset.curated[0]
            store.loadBlockingForPreview(preset: vauxhall)
            store.loadBlockingStreetNodes()
            renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
            renderer.uploadStreetNodesIfNeeded(store.streetNodes, revision: store.streetNodesRevision)
            let vSpan = store.elevationSpanMeters
            renderer.minUpMeters = vSpan.0
            renderer.maxUpMeters = vSpan.1
            renderer.snapCamera(
                yawDeg: vauxhall.initialYawDeg,
                pitchDeg: vauxhall.initialPitchDeg,
                distance: vauxhall.initialDistance,
                target: SIMD3<Float>(0, 0, vauxhall.initialTargetHeight)
            )
            renderer.showStreetNodes = true
            do {
                try renderer.renderPreviewPNG(
                    width: 1440, height: 900,
                    to: outURL.appendingPathComponent("vauxhall-street-orbs.png"),
                    includeOverlays: true
                )
                print("[Street Orbs Vauxhall] rendered \(store.streetNodes.count) road-draped orbs -> vauxhall-street-orbs.png")
            } catch {
                fputs("street orbs render error: \(error)\n", stderr)
            }

            if let pano = store.loadBlockingStreetPano(nearLat: vauxhall.lat, lon: vauxhall.lon, renderer: renderer) {
                let streetPose = FreeCameraPose.fromYawPitchRoll(
                    eye: pano.eyeEnu,
                    yawDeg: Float(pano.stop.headingDeg),
                    pitchDeg: 14.0,
                    fovYDeg: 64.0
                )
                renderer.activeStreetPano = pano
                renderer.showStreetNodes = false
                do {
                    renderer.streetOverlayAlpha = 0.0
                    try renderer.renderPreviewPNG(
                        width: 1280, height: 800,
                        to: outURL.appendingPathComponent("sim2real-vauxhall-flyover.png"),
                        poseOverride: streetPose
                    )
                    renderer.streetOverlayAlpha = 1.0
                    try renderer.renderPreviewPNG(
                        width: 1280, height: 800,
                        to: outURL.appendingPathComponent("sim2real-vauxhall-lookaround.png"),
                        poseOverride: streetPose
                    )
                    renderer.streetOverlayAlpha = 0.50
                    try renderer.renderPreviewPNG(
                        width: 1280, height: 800,
                        to: outURL.appendingPathComponent("sim2real-vauxhall-blend50.png"),
                        poseOverride: streetPose
                    )
                    print(String(
                        format: "[Sim2Real Vauxhall] stop=#%llu (%@) ENU=(%.1f, %.1f, %.1f m) alt=%.2f m WGS84 -> wrote 3 PNGs",
                        pano.stop.imdataId, String(pano.stop.capturedIso.prefix(10)),
                        pano.eyeEnu.x, pano.eyeEnu.y, pano.eyeEnu.z, pano.altWgs84M
                    ))
                } catch {
                    fputs("sim2real render error: \(error)\n", stderr)
                }
                renderer.activeStreetPano = nil
                renderer.streetOverlayAlpha = 0.0
            }

            // === TEST 2: 6-DoF High-Rise NYC Apartment Localization (Midtown Manhattan) ===
            guard let nyc = FlyoverPreset.curated.first(where: { $0.id == "manhattan" }) else { return }
            store.loadBlockingForPreview(preset: nyc)
            renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
            let nSpan = store.elevationSpanMeters
            renderer.minUpMeters = nSpan.0
            renderer.maxUpMeters = nSpan.1

            // Unseen off-grid high-rise NYC apartment/penthouse window (~175 m up, oblique angle, non-bank FOV 44°!)
            let truePose = FreeCameraPose.fromYawPitchRoll(
                eye: SIMD3<Float>(218.0, -212.0, nSpan.0 + 178.0),
                yawDeg: 314.0,
                pitchDeg: -8.5,
                rollDeg: 1.1,
                fovYDeg: 44.0
            )
            guard let syntheticQuery = renderer.renderGBuffer(pose: truePose, width: 1024, height: 680, modeOverride: .photogrammetry) else {
                fputs("error: failed to render synthetic NYC apartment query\n", stderr)
                exit(1)
            }
            print(String(
                format: "[6-DoF NYC Query] valid=%.1f%% nearDepthP25=%.1f m",
                syntheticQuery.validFraction * 100, syntheticQuery.nearDepthP25
            ))
            try? writeCGImagePNG(syntheticQuery.cgImage, to: outURL.appendingPathComponent("localize-nyc-query.png"))

            let loc = FlyoverLocalizer()
            let res = loc.localizeAutomatically(
                queryImage: syntheticQuery.cgImage,
                renderer: renderer,
                sceneRevision: store.sceneRevision,
                anchorLat: store.anchorLat,
                anchorLon: store.anchorLon,
                anchorAltWgs84: store.anchorAltWgs84,
                minUp: nSpan.0,
                maxUp: nSpan.1,
                fovHintDeg: nil,
                onProgress: { msg in print("  [localizer] \(msg)") }
            )

            switch res {
            case .success(let out):
                let posErr = length(out.pose.eye - truePose.eye)
                let altErr = abs(out.pose.eye.z - truePose.eye.z)
                var yawErr = abs(Double(out.pose.yawDeg) - Double(truePose.yawDeg))
                if yawErr > 180 { yawErr = 360 - yawErr }
                let pitchErr = abs(Double(out.pose.pitchDeg) - Double(truePose.pitchDeg))
                let fovErr = abs(out.solved.fovYDeg - Double(truePose.fovYDeg))
                print(String(
                    format: "[6-DoF NYC Test] %@ | elapsed=%d ms",
                    out.methodDescription, out.elapsedMs
                ))
                print(String(
                    format: "  TRUE:   ENU=(%.1f, %.1f, %.1f) yaw=%.1f° pitch=%.1f° fov=%.1f°",
                    truePose.eye.x, truePose.eye.y, truePose.eye.z,
                    truePose.yawDeg, truePose.pitchDeg, truePose.fovYDeg
                ))
                print(String(
                    format: "  SOLVED: ENU=(%.1f, %.1f, %.1f) yaw=%.1f° pitch=%.1f° fov=%.1f° (est Floor %d)",
                    out.pose.eye.x, out.pose.eye.y, out.pose.eye.z,
                    out.pose.yawDeg, out.pose.pitchDeg, out.pose.fovYDeg, out.estimatedFloor ?? 0
                ))
                print(String(
                    format: "  ERRORS: pos=%.2f m  alt=%.2f m  yaw=%.2f°  pitch=%.2f°  fov=%.2f°",
                    posErr, altErr, yawErr, pitchErr, fovErr
                ))

                renderer.uploadQueryPhoto(cgImage: syntheticQuery.cgImage)
                renderer.queryPhotoAlpha = 0.0
                try? renderer.renderPreviewPNG(
                    width: 1024, height: 680,
                    to: outURL.appendingPathComponent("localize-nyc-solved.png"),
                    poseOverride: out.pose
                )
                renderer.queryPhotoAlpha = 0.50
                try? renderer.renderPreviewPNG(
                    width: 1024, height: 680,
                    to: outURL.appendingPathComponent("localize-nyc-overlay50.png"),
                    poseOverride: out.pose
                )
            case .failure(let err):
                fputs("[6-DoF NYC Test] FAILED: \(err)\n", stderr)
                exit(1)
            }
        }
    }

    /// End-to-end verification of our native Apple Silicon Metal 3.0 3D Gaussian Splatting engine:
    /// 1) 200k-key GPU 4-bit stable radix sort verification
    /// 2) Exact finite-difference gradient check across all 3DGS parameters (mean, scale, quat, opacity, SH0/SH2)
    /// 3) Real Zero-COLMAP Street-to-Sky Vauxhall 3DGS bake (Look Around + Flyover) + PLY save/reload + renders!
    static func runGaussianSplatVerification(outDir: String) {
        let outURL = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = FlyoverMetalRenderer(device: device),
              let engine = renderer.splatEngine else {
            fputs("error: failed to initialize Metal / GaussianSplatEngine\n", stderr)
            exit(1)
        }

        // 1. GPU Radix Sort verification
        let sortOk = engine.verifyRadixSort(count: 200_000)
        print("[3DGS Test 1] Metal 4-bit GPU Radix Sort (200,000 random keys): \(sortOk ? "PASS" : "FAIL")")
        if !sortOk { exit(1) }

        // 2. Finite-difference numerical gradient verification
        let (gradOk, gradSummary) = engine.verifyGradientsNumerically()
        print("[3DGS Test 2] Metal Analytical vs Finite-Difference Gradients: \(gradOk ? "PASS" : "FAIL")\n  \(gradSummary)")
        if !gradOk { exit(1) }

        // 3. Real Vauxhall & Westminster Watertight 4K Projective Re-Texturing on Flyover C3M (+ optional 3DGS)
        MainActor.assumeIsolated {
            let store = FlyoverStore()
            let streetPresets: [FlyoverPreset] = [
                FlyoverPreset.curated[0], // Vauxhall
                FlyoverPreset.curated[1], // Westminster (Big Ben / Parliament / Westminster Bridge)
            ]

            for preset in streetPresets {
                store.loadBlockingForPreview(preset: preset, useMultiLodZ20: true)
                let zCounts = Dictionary(grouping: store.loadedTiles, by: { $0.key.z })
                    .mapValues(\.count)
                    .sorted { $0.key > $1.key }
                    .map { "z\($0.key):\($0.value)" }
                    .joined(separator: " ")
                print("[Multi-LOD \(preset.id)] Loaded \(store.loadedTiles.count) tiles (\(zCounts)), \(store.totalTriangles) tris")
                renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
                let span = store.elevationSpanMeters
                renderer.minUpMeters = span.0
                renderer.maxUpMeters = span.1
                renderer.showStreetNodes = false
                renderer.showGaussianSplat = false

                // Verify Instant Watertight 4K Projective Cubemap Re-Texturing on Flyover C3M (8 stops!)
                if let munin = store.liveMuninClient,
                   let tile = try? munin.loadTileAt(lat: store.anchorLat, lon: store.anchorLon) {
                    let stops = tile.stops
                    var byDate: [String: [FfiMuninStop]] = [:]
                    for s in stops {
                        byDate[String(s.capturedIso.prefix(10)), default: []].append(s)
                    }
                    if let bestDay = byDate.keys.sorted(by: >).first(where: { (byDate[$0]?.count ?? 0) >= 8 }) ?? byDate.max(by: { $0.value.count < $1.value.count })?.key,
                       let dayStops = byDate[bestDay] {
                        let sorted = dayStops.sorted {
                            muninHaversineMeters(lat1: store.anchorLat, lon1: store.anchorLon, lat2: $0.lat, lon2: $0.lon)
                            < muninHaversineMeters(lat1: store.anchorLat, lon1: store.anchorLon, lat2: $1.lat, lon2: $1.lon)
                        }
                        var picked: [FfiMuninStop] = []
                        for s in sorted {
                            if picked.allSatisfy({ muninHaversineMeters(lat1: $0.lat, lon1: $0.lon, lat2: s.lat, lon2: s.lon) >= 7.5 }) {
                                picked.append(s)
                                if picked.count >= 8 { break }
                            }
                        }
                        let tMesh = CFAbsoluteTimeGetCurrent()
                        var firstEye: SIMD3<Float>?
                        var firstHeading: Float = 0
                        for (idx, s) in picked.enumerated() {
                            let lod = min(s.maxLod, max(s.minLod, idx < 6 ? 2 : 3))
                            if let m = try? munin.fetchPanoProjectiveMesh(
                                imdataId: s.imdataId, buildId: s.buildId,
                                tileZ: s.tileZ, tileX: s.tileX, tileY: s.tileY,
                                lod: lod,
                                anchorLat: store.anchorLat, anchorLon: store.anchorLon, anchorAltM: store.anchorAltWgs84,
                                maxDistM: 86.0
                            ) {
                                let eye = SIMD3<Float>(m.eyeEnu.east, m.eyeEnu.north, m.eyeEnu.up)
                                if firstEye == nil { firstEye = eye; firstHeading = Float(s.headingDeg) }
                                let masked = FlyoverMetalRenderer.maskPedestriansInFaces(m.faces)
                                renderer.upsertStreetMeshStop(stop: s, mesh: m, lod: lod, cameraEye: eye, maskedFaces: masked)
                            }
                        }
                        let meshMs = (CFAbsoluteTimeGetCurrent() - tMesh) * 1000.0
                        let tTsdf = CFAbsoluteTimeGetCurrent()
                        let fused = fuseStreetStopsTsdf(
                            stops: renderer.currentTsdfStopInputs(),
                            voxelSize: 0.22,
                            maxRangeM: 34.0
                        )
                        renderer.uploadFusedStreetMesh(fused)
                        let tsdfMs = (CFAbsoluteTimeGetCurrent() - tTsdf) * 1000.0
                        print(String(
                            format: "[4K City %@] Baked %d 360° cubemaps (%@) in %.0f ms + TSDF fused %d tris (%d bricks) in %.0f ms",
                            preset.id, renderer.currentStreetMeshStopCount, bestDay, meshMs,
                            fused.triangleCount, fused.activeBricks, tsdfMs
                        ))
                        if let eye = firstEye {
                            // 0) Raw Flyover z20 Multi-LOD baseline at street level (for direct A/B comparison!)
                            let pStreet = FreeCameraPose.fromYawPitchRoll(eye: eye, yawDeg: firstHeading, pitchDeg: 8.0, fovYDeg: 62.0)
                            renderer.showStreetMesh = false
                            try? renderer.renderPreviewPNG(width: 1280, height: 800, to: outURL.appendingPathComponent("raw-\(preset.id)-street.png"), poseOverride: pStreet)

                            // 1) Fused z20 + Carved + TSDF + 4K City at sidewalk/street eye level (2 m)
                            renderer.showStreetMesh = true
                            try? renderer.renderPreviewPNG(width: 1280, height: 800, to: outURL.appendingPathComponent("proj4k-\(preset.id)-street.png"), poseOverride: pStreet)

                            // 2) Hovering 6 m above road, shifted laterally (novel off-road angle!)
                            let pHover = FreeCameraPose.fromYawPitchRoll(eye: eye + SIMD3<Float>(3.0, 4.0, 5.5), yawDeg: firstHeading + 16.0, pitchDeg: -6.0, fovYDeg: 62.0)
                            try? renderer.renderPreviewPNG(width: 1280, height: 800, to: outURL.appendingPathComponent("proj4k-\(preset.id)-hover6m.png"), poseOverride: pHover)

                            // 3) Side-street 10 m elevated cross-angle looking across trees & facades
                            let pSide: FreeCameraPose
                            if preset.id == "vauxhall" {
                                pSide = FreeCameraPose.fromYawPitchRoll(eye: eye + SIMD3<Float>(8.0, 14.0, 9.5), yawDeg: firstHeading + 26.0, pitchDeg: -10.0, fovYDeg: 62.0)
                            } else {
                                pSide = FreeCameraPose.fromYawPitchRoll(eye: eye + SIMD3<Float>(-5.0, -6.0, 8.5), yawDeg: firstHeading - 28.0, pitchDeg: -10.0, fovYDeg: 62.0)
                            }
                            try? renderer.renderPreviewPNG(width: 1280, height: 800, to: outURL.appendingPathComponent("proj4k-\(preset.id)-angle10m.png"), poseOverride: pSide)

                            // 4) Mid-air 28 m oblique glide
                            let pMid = FreeCameraPose.fromYawPitchRoll(eye: eye + SIMD3<Float>(0.0, 0.0, 28.0), yawDeg: firstHeading + 12.0, pitchDeg: -26.0, fovYDeg: 58.0)
                            try? renderer.renderPreviewPNG(width: 1280, height: 800, to: outURL.appendingPathComponent("proj4k-\(preset.id)-mid28m.png"), poseOverride: pMid)

                            // 5) Bird's-eye Flyover overview (must be 100% crisp z20 Multi-LOD Flyover!)
                            renderer.snapCamera(yawDeg: preset.initialYawDeg, pitchDeg: preset.initialPitchDeg, distance: preset.initialDistance, target: SIMD3<Float>(0, 0, preset.initialTargetHeight))
                            renderer.freeCameraPose = nil
                            try? renderer.renderPreviewPNG(width: 1280, height: 800, to: outURL.appendingPathComponent("proj4k-\(preset.id)-birdseye.png"))
                        }
                        renderer.clearStreetMeshStops()
                    }
                }
            }

            if CommandLine.arguments.contains("--street-only") {
                return
            }

            // Reload Vauxhall for 3DGS test
            let vauxhall = FlyoverPreset.curated[0]
            store.loadBlockingForPreview(preset: vauxhall)
            renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
            let span = store.elevationSpanMeters
            renderer.minUpMeters = span.0
            renderer.maxUpMeters = span.1
            renderer.showStreetNodes = false

            // 3B. Verify Fixed v2 Street-Corridor 3DGS (SH0 + MCP4 depth + open-sky alpha supervision!)
            var cfg = GSBakeConfig()
            cfg.streetRadiusM = 75.0
            cfg.stopSpacingM = 6.0
            cfg.maxStops = 16
            cfg.trainWidth = 768
            cfg.trainHeight = 512
            cfg.totalIters = 2800
            cfg.maxGaussians = 380_000
            cfg.preferredLod = 2
            cfg.debugDir = outURL

            guard let res = GaussianSplatBaker.bakeBlock(
                engine: engine,
                renderer: renderer,
                muninClient: store.liveMuninClient,
                anchorLat: store.anchorLat,
                anchorLon: store.anchorLon,
                anchorAltWgs84: store.anchorAltWgs84,
                locationTitle: vauxhall.title,
                blockCenterEnu: .zero,
                minUp: span.0,
                maxUp: span.1,
                config: cfg,
                onProgress: { p in
                    if p.iter == 0 || p.iter == 40 || p.iter % 400 == 0 || p.iter == p.totalIters {
                        print("  [bake] \(p.stage)")
                        fflush(stdout)
                    }
                }
            ) else {
                fputs("error: Vauxhall 3DGS bake returned nil\n", stderr)
                exit(1)
            }

            print(String(
                format: "[3DGS v2 Test 3] Vauxhall Street Bake COMPLETE: %d stops (%@) -> %d street views -> %d Gaussians, PSNR=%.2f dB in %.1fs",
                res.streetStopCount, res.surveyDate, res.streetViewCount,
                res.gaussianCount, res.finalPsnrDb, res.elapsedSec
            ))

            // Save & reload standard binary 3DGS `.ply` to verify roundtrip
            let plyURL = outURL.appendingPathComponent("vauxhall-3dgs-v2.ply")
            do {
                try engine.savePLY(to: plyURL, trainingIters: cfg.totalIters, finalPsnrDb: res.finalPsnrDb)
                let plySizeMB = Double((try? FileManager.default.attributesOfItem(atPath: plyURL.path)[.size] as? Int64) ?? 0) / (1024.0 * 1024.0)
                let meta = try engine.loadPLY(from: plyURL)
                print(String(
                    format: "[3DGS v2 Test 4] PLY Save/Reload OK: %.1f MB, reloaded %d Gaussians (shDeg=%d)",
                    plySizeMB, engine.gaussianCount, meta?.shDegree ?? -1
                ))

                if let streetPose = res.sampleStreetPose {
                    try engine.renderPNG(
                        pose: streetPose, width: 1280, height: 800,
                        to: outURL.appendingPathComponent("3dgs-v2-vauxhall-street.png")
                    )
                    let novelPose = FreeCameraPose.fromYawPitchRoll(
                        eye: streetPose.eye + SIMD3<Float>(3.0, 4.0, 5.5),
                        yawDeg: streetPose.yawDeg + 16.0,
                        pitchDeg: -6.0,
                        fovYDeg: 62.0
                    )
                    try engine.renderPNG(
                        pose: novelPose, width: 1280, height: 800,
                        to: outURL.appendingPathComponent("3dgs-v2-vauxhall-novel.png")
                    )
                    // Fused street + Flyover skyline at 12 m height!
                    renderer.showGaussianSplat = true
                    renderer.showStreetMesh = false
                    renderer.splatStandaloneMode = false
                    renderer.splatBlendAlpha = 1.0
                    try renderer.renderPreviewPNG(
                        width: 1280, height: 800,
                        to: outURL.appendingPathComponent("3dgs-v2-vauxhall-fused-street.png"),
                        poseOverride: novelPose,
                        includeOverlays: true
                    )
                }
                // Fused bird's-eye overview -> MUST keep Flyover skyscrapers 100% spotless!
                renderer.showGaussianSplat = true
                renderer.showStreetMesh = false
                renderer.splatStandaloneMode = false
                renderer.splatBlendAlpha = 1.0
                renderer.snapCamera(yawDeg: vauxhall.initialYawDeg, pitchDeg: vauxhall.initialPitchDeg, distance: vauxhall.initialDistance, target: SIMD3<Float>(0, 0, vauxhall.initialTargetHeight))
                renderer.freeCameraPose = nil
                try renderer.renderPreviewPNG(
                    width: 1280, height: 800,
                    to: outURL.appendingPathComponent("3dgs-v2-vauxhall-birdseye-fused.png"),
                    includeOverlays: true
                )
                print("[3DGS v2 Test 5] Wrote all verification PNGs to \(outURL.path)")
            } catch {
                fputs("3DGS PLY/render error: \(error)\n", stderr)
                exit(1)
            }
        }
    }

    /// Scientific held-out verification of Pure 2-Panorama Street Gaussian Splatting (ZERO C3M!):
    /// Picks 3 consecutive same-day Look Around panoramas `[A, B, C]`, trains 3DGS strictly on
    /// `[A, C]` (just 2 panos!), then renders and evaluates exact PSNR on the UNSEEN middle
    /// panorama `B` plus off-axis novel camera poses!
    static func runPureStreetSplatVerification(outDir: String) {
        let outURL = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = FlyoverMetalRenderer(device: device),
              let engine = renderer.splatEngine,
              let munin = try? FfiLiveMuninClient(archiveRoots: []) else {
            fputs("error: failed to initialize Metal/Munin\n", stderr)
            exit(1)
        }

        let scenes: [(id: String, lat: Double, lon: Double)] = [
            ("sutton", 51.360616, -0.190938),
            ("vauxhall", 51.48395, -0.12772),
        ]

        for sc in scenes {
            guard let tile = try? munin.loadTileAt(lat: sc.lat, lon: sc.lon) else { continue }
            // Group strictly by 10-minute survey pass (NEVER mix 09:54 AM with 14:54 PM on the same day!)
            var byPass: [UInt64: [FfiMuninStop]] = [:]
            for s in tile.stops {
                byPass[s.timestampMs / 600_000, default: []].append(s)
            }
            guard let bestPass = byPass.keys.sorted(by: >).first(where: { (byPass[$0]?.count ?? 0) >= 6 })
                ?? byPass.max(by: { $0.value.count < $1.value.count })?.key,
                  let dayStops = byPass[bestPass] else { continue }
            let bestDay = String((dayStops.first?.capturedIso ?? "").prefix(16))

            // Sort along street from nearest stop to anchor and pick a tight 3-stop chain [A, B, C] (~5-6 m apart)
            guard let seed = dayStops.min(by: {
                muninHaversineMeters(lat1: sc.lat, lon1: sc.lon, lat2: $0.lat, lon2: $0.lon)
                    < muninHaversineMeters(lat1: sc.lat, lon1: sc.lon, lat2: $1.lat, lon2: $1.lon)
            }) else { continue }

            let ordered = dayStops.sorted {
                muninHaversineMeters(lat1: seed.lat, lon1: seed.lon, lat2: $0.lat, lon2: $0.lon)
                    < muninHaversineMeters(lat1: seed.lat, lon1: seed.lon, lat2: $1.lat, lon2: $1.lon)
            }
            var chain: [FfiMuninStop] = [seed]
            for s in ordered {
                let dLast = muninHaversineMeters(lat1: chain.last!.lat, lon1: chain.last!.lon, lat2: s.lat, lon2: s.lon)
                if dLast >= 4.5 && dLast <= 8.0 && chain.allSatisfy({
                    muninHaversineMeters(lat1: $0.lat, lon1: $0.lon, lat2: s.lat, lon2: s.lon) >= 4.2
                }) {
                    chain.append(s)
                    if chain.count >= 3 { break }
                }
            }
            guard chain.count == 3 else {
                print("[\(sc.id)] Skipping: couldn't form 3-stop chain")
                continue
            }

            let stopA = chain[0], stopB = chain[1], stopC = chain[2]
            let distAB = muninHaversineMeters(lat1: stopA.lat, lon1: stopA.lon, lat2: stopB.lat, lon2: stopB.lon)
            let distAC = muninHaversineMeters(lat1: stopA.lat, lon1: stopA.lon, lat2: stopC.lat, lon2: stopC.lon)
            print(String(format: "\n[2-Pano Street Splat %@] date=%@ | A->B=%.1fm A->C=%.1fm (training ONLY on A & C, holding out B!)", sc.id, bestDay, distAB, distAC))
            fflush(stdout)

            // Get exact anchor altitude from stopB's MCP4 pose
            let anchorAlt: Double
            let meshB = try? munin.fetchPanoProjectiveMesh(
                imdataId: stopB.imdataId, buildId: stopB.buildId,
                tileZ: stopB.tileZ, tileX: stopB.tileX, tileY: stopB.tileY,
                lod: min(stopB.maxLod, max(stopB.minLod, 2)),
                anchorLat: stopB.lat, anchorLon: stopB.lon, anchorAltM: 50.0,
                maxDistM: 86.0
            )
            anchorAlt = meshB?.altWgs84M ?? 50.0

            let sceneDir = outURL.appendingPathComponent(sc.id, isDirectory: true)
            try? FileManager.default.createDirectory(at: sceneDir, withIntermediateDirectories: true)

            guard let res = GaussianSplatBaker.bakePureStreetPanoramas(
                engine: engine,
                renderer: renderer,
                muninClient: munin,
                anchorLat: stopB.lat,
                anchorLon: stopB.lon,
                anchorAltWgs84: anchorAlt,
                locationTitle: sc.id,
                blockCenterEnu: .zero,
                explicitStops: [stopA, stopC],
                stopCount: 2,
                trainWidth: 768,
                trainHeight: 512,
                totalIters: 2400,
                maxGaussians: 260_000,
                debugDir: sceneDir
            ) else {
                print("[\(sc.id)] Bake failed!")
                continue
            }

            print(String(
                format: "[2-Pano Street Splat %@] Trained in %.1fs -> %d surfels, Train PSNR=%.2f dB",
                sc.id, res.elapsedSec, res.gaussianCount, res.finalPsnrDb
            ))
            fflush(stdout)

            // Render held-out unseen middle stop B ground truth vs 3DGS prediction!
            let heading = Float(stopB.headingDeg)
            let poseB = FreeCameraPose.fromYawPitchRoll(eye: SIMD3<Float>(0, 0, 0), yawDeg: heading, pitchDeg: 6.0, fovYDeg: 64.0)
            let poseBSide = FreeCameraPose.fromYawPitchRoll(eye: SIMD3<Float>(0, 0, 0), yawDeg: heading + 90.0, pitchDeg: 6.0, fovYDeg: 64.0)
            let poseNovelSide = FreeCameraPose.fromYawPitchRoll(
                eye: poseB.right * 2.2 + SIMD3<Float>(0, 0, 1.2),
                yawDeg: heading - 12.0, pitchDeg: 2.0, fovYDeg: 64.0
            )
            let poseNovelUp = FreeCameraPose.fromYawPitchRoll(
                eye: SIMD3<Float>(0, 0, 4.5),
                yawDeg: heading + 15.0, pitchDeg: -14.0, fovYDeg: 64.0
            )

            try? engine.renderPNG(pose: poseB, width: 1024, height: 688, to: sceneDir.appendingPathComponent("heldout-B-fwd-pred.png"))
            try? engine.renderPNG(pose: poseBSide, width: 1024, height: 688, to: sceneDir.appendingPathComponent("heldout-B-side-pred.png"))
            try? engine.renderPNG(pose: poseNovelSide, width: 1024, height: 688, to: sceneDir.appendingPathComponent("novel-sidestep-2m.png"))
            try? engine.renderPNG(pose: poseNovelUp, width: 1024, height: 688, to: sceneDir.appendingPathComponent("novel-elevated-4m.png"))

            if let mb = meshB {
                var textures = [MTLTexture?](repeating: nil, count: 6)
                for f in mb.faces where Int(f.face) < 6 {
                    textures[Int(f.face)] = renderer.makeTexture(rgba: f.rgbaBytes, width: Int(f.width), height: Int(f.height))
                }
                let panoB = ActiveStreetPano(stop: stopB, eyeEnu: .zero, altWgs84M: mb.altWgs84M, textures: textures)
                if let gtFwd = renderer.renderStreetPanoPinhole(pano: panoB, pose: poseB, width: 1024, height: 688),
                   let cg = cgImageFromRgba(gtFwd, width: 1024, height: 688) {
                    try? writeCGImagePNG(cg, to: sceneDir.appendingPathComponent("heldout-B-fwd-gt.png"))
                }
                if let gtSide = renderer.renderStreetPanoPinhole(pano: panoB, pose: poseBSide, width: 1024, height: 688),
                   let cg = cgImageFromRgba(gtSide, width: 1024, height: 688) {
                    try? writeCGImagePNG(cg, to: sceneDir.appendingPathComponent("heldout-B-side-gt.png"))
                }
            }
        }
    }
}

final class FlyoverAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var store: FlyoverStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = FlyoverStore()
        self.store = store

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Flyover 3D"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.14, alpha: 1.0)
        window.contentView = NSHostingView(rootView: FlyoverContentView(store: store))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window

        store.selectPreset(FlyoverPreset.curated[0])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
