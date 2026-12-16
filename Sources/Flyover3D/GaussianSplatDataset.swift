import CoreGraphics
import CoreVideo
import Foundation
import HoverCalendarKit
import Metal
import Vision
import simd

struct GSBakeConfig {
    /// Spatial radius around `centerEnu` to collect street-level Look Around stops (meters).
    var streetRadiusM: Float = 95.0
    /// Minimum horizontal spacing between harvested Look Around stops (meters).
    var stopSpacingM: Float = 6.5
    /// Maximum number of Look Around stops (same survey date!) to harvest.
    var maxStops: Int = 18
    /// Pinhole training image dimensions (16-pixel aligned).
    var trainWidth: Int = 640
    var trainHeight: Int = 448
    /// Total 3DGS optimization iterations.
    var totalIters: Int = 3600
    /// Maximum Gaussian budget during adaptive density control.
    var maxGaussians: Int = 450_000
    /// Preferred Look Around HEIC LOD (`2` = 2208×1872 crispest, `3` = 1104×936 fast).
    var preferredLod: UInt32 = 2
    /// Optional debug output directory for initial target/prediction sanity PNGs & per-iter telemetry.
    var debugDir: URL? = nil
}

struct GSBakeProgress {
    let stage: String
    let fraction: Double
    let iter: Int
    let totalIters: Int
    let psnrDb: Float
    let gaussianCount: Int
}

struct GSBakeResult {
    let streetStopCount: Int
    let streetViewCount: Int
    let aerialViewCount: Int
    let surveyDate: String
    let gaussianCount: Int
    let finalPsnrDb: Float
    let elapsedSec: Double
    let sampleStreetPose: FreeCameraPose?
    let sampleMidPose: FreeCameraPose
    let sampleBirdsEyePose: FreeCameraPose
}

/// Zero-COLMAP multi-view dataset harvester & progressive trainer fusing Apple Look Around
/// street-level panoramas (`style=57` + `MCP4` + `HEIC`) with Apple Flyover 3D (`C3M`) aerial views
/// into a single photorealistic Street-to-Sky 3D Gaussian Splat cloud.
final class GaussianSplatBaker {
    /// Harvest consistent same-day Look Around street views + multi-altitude Flyover aerial views,
    /// seed georeferenced 3D Gaussians from `C3M + MCP4`, fit a sky dome, and train the Metal 3DGS engine.
    static func bakeBlock(
        engine: GaussianSplatEngine,
        renderer: FlyoverMetalRenderer,
        muninClient: FfiLiveMuninClient?,
        anchorLat: Double,
        anchorLon: Double,
        anchorAltWgs84: Double,
        locationTitle: String,
        blockCenterEnu: SIMD3<Float>,
        minUp: Float,
        maxUp: Float,
        config: GSBakeConfig = GSBakeConfig(),
        shouldCancel: @escaping () -> Bool = { false },
        onProgress: @escaping (GSBakeProgress) -> Void = { _ in }
    ) -> GSBakeResult? {
        let tStart = CFAbsoluteTimeGetCurrent()
        let w = config.trainWidth
        let h = config.trainHeight

        onProgress(GSBakeProgress(
            stage: "Discovering temporally consistent Look Around stops…",
            fraction: 0.02, iter: 0, totalIters: config.totalIters, psnrDb: 0, gaussianCount: 0
        ))

        // 1. Discover & filter Look Around stops around blockCenterEnu to ONE consistent survey date!
        let centerLla = flyoverEnuToLla(
            anchorLat: anchorLat, anchorLon: anchorLon, anchorAltM: anchorAltWgs84,
            east: Double(blockCenterEnu.x), north: Double(blockCenterEnu.y), up: Double(blockCenterEnu.z)
        )
        var chosenStops: [FfiMuninStop] = []
        var chosenDate = "Flyover-only"

        if let muninClient {
            let centerTile = muninLatlonToTile(lat: centerLla.lat, lon: centerLla.lon, zoom: 17)
            var coords: [FfiMuninTileCoord] = []
            for dx in -1...1 {
                for dy in -1...1 {
                    let tx = Int64(centerTile.x) + Int64(dx)
                    let ty = Int64(centerTile.y) + Int64(dy)
                    if tx >= 0 && ty >= 0 {
                        coords.append(FfiMuninTileCoord(z: 17, x: UInt32(tx), y: UInt32(ty)))
                    }
                }
            }
            let tiles = muninClient.loadTilesBatch(coords: coords)
            let allStops = tiles.flatMap(\.stops)

            // Keep stops inside searchRadius (min 150 m) so we always find a dense multi-stop survey pass!
            let searchRadius = max(config.streetRadiusM, 150.0)
            var byDate: [String: [(stop: FfiMuninStop, enu: SIMD2<Float>, dist: Float)]] = [:]
            for s in allStops {
                let enu = flyoverLlaToEnu(
                    anchorLat: anchorLat, anchorLon: anchorLon, anchorAltM: anchorAltWgs84,
                    lat: s.lat, lon: s.lon, altM: anchorAltWgs84
                )
                let p2 = SIMD2<Float>(enu.east, enu.north)
                let dist = hypot(enu.east - blockCenterEnu.x, enu.north - blockCenterEnu.y)
                if dist <= searchRadius {
                    let day = String(s.capturedIso.prefix(10))
                    byDate[day, default: []].append((s, p2, dist))
                }
            }

            // Evaluate well-spaced corridor stops per survey date so we NEVER accidentally pick a date
            // that has 15 duplicate stops at one junction and collapses to only 5 spaced stops!
            func selectCorridor(
                from group: [(stop: FfiMuninStop, enu: SIMD2<Float>, dist: Float)],
                spacing: Float
            ) -> [FfiMuninStop] {
                guard let seedStop = group.min(by: { $0.dist < $1.dist }) else { return [] }
                let corridorRanked = group.sorted {
                    length($0.enu - seedStop.enu) < length($1.enu - seedStop.enu)
                }
                var selectedEnus: [SIMD2<Float>] = []
                var out: [FfiMuninStop] = []
                for item in corridorRanked {
                    if selectedEnus.allSatisfy({ length($0 - item.enu) >= spacing }) {
                        selectedEnus.append(item.enu)
                        out.append(item.stop)
                        if out.count >= config.maxStops { break }
                    }
                }
                return out
            }

            let sortedDates = byDate.keys.sorted(by: >)
            var spacedByDate: [String: [FfiMuninStop]] = [:]
            for d in sortedDates {
                if let g = byDate[d] {
                    spacedByDate[d] = selectCorridor(from: g, spacing: config.stopSpacingM)
                }
            }
            if let richRecent = sortedDates.first(where: { (spacedByDate[$0]?.count ?? 0) >= min(10, config.maxStops) }) {
                chosenDate = richRecent
                chosenStops = spacedByDate[richRecent] ?? []
            } else if let richest = spacedByDate.max(by: { $0.value.count < $1.value.count })?.key {
                chosenDate = richest
                chosenStops = spacedByDate[richest] ?? []
                if chosenStops.count < min(10, config.maxStops), let g = byDate[richest] {
                    chosenStops = selectCorridor(from: g, spacing: config.stopSpacingM * 0.6)
                }
            }
        }

        if shouldCancel() { return nil }

        // 2. Fetch Look Around MCP4 + HEIC bundles & render crisp rectilinear pinhole street views!
        var streetViews: [GSTrainingView] = []
        var streetCameraEyes: [SIMD3<Float>] = []
        var streetSeedPositions: [SIMD3<Float>] = []
        var streetSeedColors: [SIMD3<Float>] = []
        var streetBuildingStats = RunningColorStats()
        var skyAccum = SkyDomeAccumulator(width: 96, height: 24)
        var sampleStreetPose: FreeCameraPose?
        var streetAltSum: Float = 0
        var streetAltCount: Int = 0

        if let muninClient, !chosenStops.isEmpty {
            let totalStops = chosenStops.count
            // Fetch bundles concurrently (4 threads so we stay polite to CDN + fast on disk cache)
            let bundlesLock = NSLock()
            var bundles: [(stop: FfiMuninStop, bundle: FfiMuninSplatBundle)] = []
            var fetchedCount = 0

            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 4
            for stop in chosenStops {
                queue.addOperation {
                    if shouldCancel() { return }
                    let lod = min(stop.maxLod, max(stop.minLod, config.preferredLod))
                    if let b = try? muninClient.fetchPanoSplatBundle(
                        imdataId: stop.imdataId,
                        buildId: stop.buildId,
                        tileZ: stop.tileZ,
                        tileX: stop.tileX,
                        tileY: stop.tileY,
                        lod: lod,
                        calibrations: stop.faces,
                        anchorLat: anchorLat,
                        anchorLon: anchorLon,
                        anchorAltM: anchorAltWgs84,
                        maxDistM: 52.0
                    ) {
                        bundlesLock.lock()
                        bundles.append((stop, b))
                        fetchedCount += 1
                        let done = fetchedCount
                        bundlesLock.unlock()
                        onProgress(GSBakeProgress(
                            stage: "Fetching Look Around \(chosenDate) (\(done)/\(totalStops) stops)…",
                            fraction: 0.04 + 0.14 * Double(done) / Double(max(totalStops, 1)),
                            iter: 0, totalIters: config.totalIters, psnrDb: 0, gaussianCount: 0
                        ))
                    }
                }
            }
            queue.waitUntilAllOperationsAreFinished()
            if shouldCancel() { return nil }

            // Sort deterministically by stop id
            bundles.sort { $0.stop.imdataId < $1.stop.imdataId }

            for (idx, item) in bundles.enumerated() {
                if shouldCancel() { return nil }
                let stop = item.stop
                let bundle = item.bundle
                let eye = SIMD3<Float>(bundle.eyeEnu.east, bundle.eyeEnu.north, bundle.eyeEnu.up)
                streetCameraEyes.append(eye)
                streetAltSum += eye.z
                streetAltCount += 1

                // Collect MCP4 3D street surface points colored from HEIC
                let pCount = Int(bundle.pointCount)
                if pCount > 0,
                   bundle.pointsEnuBytes.count >= pCount * 12,
                   bundle.pointsRgbBytes.count >= pCount * 3 {
                    bundle.pointsEnuBytes.withUnsafeBytes { pRaw in
                        bundle.pointsRgbBytes.withUnsafeBytes { cRaw in
                            guard let pBase = pRaw.baseAddress?.assumingMemoryBound(to: Float.self),
                                  let cBase = cRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for pi in 0..<pCount {
                                let pos = SIMD3<Float>(pBase[pi * 3], pBase[pi * 3 + 1], pBase[pi * 3 + 2])
                                let col = SIMD3<Float>(
                                    Float(cBase[pi * 3]) / 255.0,
                                    Float(cBase[pi * 3 + 1]) / 255.0,
                                    Float(cBase[pi * 3 + 2]) / 255.0
                                )
                                streetSeedPositions.append(pos)
                                streetSeedColors.append(col)
                            }
                        }
                    }
                }

                // Upload stop's cleaned MCP4 triangle mesh for exact per-pixel depth & open-sky supervision!
                var stopDepthMeshes: [(pos: MTLBuffer, idx: MTLBuffer, indexCount: Int, eye: SIMD3<Float>)] = []
                if bundle.meshVertexCount > 0, bundle.meshTriangleCount > 0,
                   let pBuf = bundle.meshPositionsEnuBytes.withUnsafeBytes({ raw -> MTLBuffer? in
                       guard let base = raw.baseAddress, !bundle.meshPositionsEnuBytes.isEmpty else { return nil }
                       return engine.device.makeBuffer(bytes: base, length: bundle.meshPositionsEnuBytes.count, options: .storageModeShared)
                   }),
                   let iBuf = bundle.meshIndicesBytes.withUnsafeBytes({ raw -> MTLBuffer? in
                       guard let base = raw.baseAddress, !bundle.meshIndicesBytes.isEmpty else { return nil }
                       return engine.device.makeBuffer(bytes: base, length: bundle.meshIndicesBytes.count, options: .storageModeShared)
                   }) {
                    stopDepthMeshes.append((pBuf, iBuf, Int(bundle.meshTriangleCount) * 3, eye))
                }

                // Upload stop's 6 faces to Metal temporarily to render 6 undistorted pinhole views!
                var textures = [MTLTexture?](repeating: nil, count: 6)
                for f in bundle.faces where Int(f.face) < 6 {
                    textures[Int(f.face)] = renderer.makeTexture(
                        rgba: f.rgbaBytes, width: Int(f.width), height: Int(f.height)
                    )
                }
                let pano = ActiveStreetPano(
                    stop: stop, eyeEnu: eye, altWgs84M: bundle.altWgs84M, textures: textures
                )

                let baseYaw = Float(stop.headingDeg)
                let viewSpecs: [(yaw: Float, pitch: Float, fovY: Float)] = [
                    (baseYaw +   0,  9.0, 64.0),
                    (baseYaw +  90,  9.0, 64.0),
                    (baseYaw + 180,  9.0, 64.0),
                    (baseYaw + 270,  9.0, 64.0),
                    (baseYaw +  45, 36.0, 68.0),
                    (baseYaw + 225, 36.0, 68.0),
                ]
                if idx == bundles.count / 2 || sampleStreetPose == nil {
                    sampleStreetPose = FreeCameraPose.fromYawPitchRoll(
                        eye: eye, yawDeg: baseYaw, pitchDeg: 10.0, fovYDeg: 62.0
                    )
                }

                for spec in viewSpecs {
                    let pose = FreeCameraPose.fromYawPitchRoll(
                        eye: eye, yawDeg: spec.yaw, pitchDeg: spec.pitch, fovYDeg: spec.fovY
                    )
                    guard let rgba = renderer.renderStreetPanoPinhole(
                        pano: pano, pose: pose, width: w, height: h
                    ) else { continue }

                    // Rasterize exact MCP4 metric depth AND clean car-free C3M G-buffer for this camera!
                    // Using C3M + MCP4 jointly solves BOTH bugs that broke v2 3DGS:
                    //   1) Masks moving red buses/cars/vans/barriers where MCP4 sticks >1.35 m in front of empty C3M
                    //   2) Marks open sky ONLY where BOTH MCP4 and C3M miss (never destroying glass buildings >54 m!)
                    let mcp4Depth = renderer.renderMcp4DepthMap(
                        meshes: stopDepthMeshes, pose: pose, width: w, height: h
                    )
                    let c3mGb = renderer.renderGBuffer(
                        pose: pose, width: w, height: h, modeOverride: .photogrammetry
                    )

                    let fovYRad = pose.fovYDeg * .pi / 180.0
                    let fy = Float(h) / (2.0 * tan(fovYRad * 0.5))
                    let fx = fy
                    let cx = Float(w) * 0.5
                    let cy = Float(h) * 0.5

                    var targetFloats = [SIMD4<Float>](repeating: .zero, count: w * h)
                    var targetDepths = [Float](repeating: 0.0, count: w * h)
                    let carPitchSin = sin(Float(-38.0) * .pi / 180.0)
                    // Run Apple Neural Engine person segmentation on horizontal street views to mask out
                    // moving pedestrians/crowds (e.g. Westminster Bridge) so they never bake into floaters!
                    let personMask = spec.pitch < 20.0 ? Self.segmentPeopleMask(rgba: rgba, width: w, height: h) : nil

                    rgba.withUnsafeBytes { raw in
                        let bytes = raw.bindMemory(to: UInt8.self)
                        let processPixels: (UnsafePointer<Float>?) -> Void = { c3mXyz in
                            for py in 0..<h {
                                let ry = (Float(py) + 0.5 - cy) / fy
                                for px in 0..<w {
                                    let rx = (Float(px) + 0.5 - cx) / fx
                                    let dir = normalize(pose.forward + rx * pose.right - ry * pose.up)
                                    let pIdx = py * w + px
                                    let r = Float(bytes[pIdx * 4 + 0]) / 255.0
                                    let g = Float(bytes[pIdx * 4 + 1]) / 255.0
                                    let b = Float(bytes[pIdx * 4 + 2]) / 255.0
                                    let isPerson = (personMask != nil && personMask![pIdx] > 96)
                                    let zM = (mcp4Depth != nil && pIdx < mcp4Depth!.count) ? mcp4Depth![pIdx] : 0.0

                                    var c3mHit = false
                                    var c3mZCam: Float = 0.0
                                    if let xyz = c3mXyz, xyz[pIdx * 4 + 3] > 0.5 {
                                        c3mHit = true
                                        let wp = SIMD3<Float>(xyz[pIdx * 4], xyz[pIdx * 4 + 1], xyz[pIdx * 4 + 2])
                                        c3mZCam = dot(wp - pose.eye, pose.forward)
                                    }

                                    if dir.z < carPitchSin || isPerson {
                                        targetFloats[pIdx] = SIMD4<Float>(r, g, b, 0.0)
                                        targetDepths[pIdx] = 0.0
                                    } else if zM > 0.8 && zM < 54.0 {
                                        // Check if MCP4 hit a transient bus/car/van/barrier sitting in front of empty C3M!
                                        let cosFwd = max(dot(dir, pose.forward), 0.15)
                                        let hitZ = pose.eye.z + dir.z * (zM / cosFwd)
                                        let isGreen = (g > r + 0.025 && g > b + 0.035)
                                        let isVehicleBlocker = !isGreen && c3mHit && c3mZCam > 1.0
                                            && hitZ >= pose.eye.z - 1.70 && hitZ <= pose.eye.z + 2.95
                                            && (zM < c3mZCam - 1.35)
                                        if isVehicleBlocker {
                                            targetFloats[pIdx] = SIMD4<Float>(r, g, b, 0.0)
                                            targetDepths[pIdx] = 0.0
                                        } else {
                                            // Real static MCP4 street facade/road/tree surface -> supervise RGB + metric depth!
                                            targetFloats[pIdx] = SIMD4<Float>(r, g, b, 1.0)
                                            targetDepths[pIdx] = zM
                                            if (pIdx % 37 == 0) && dir.z > -0.15 && dir.z < 0.28 {
                                                streetBuildingStats.add(SIMD3<Float>(r, g, b))
                                            }
                                        }
                                    } else if !c3mHit && zM <= 0.0 && dir.z > 0.05 {
                                        // Confirmed open sky by BOTH MCP4 and C3M -> drive alpha -> 0 (zero sky floaters!)
                                        targetFloats[pIdx] = SIMD4<Float>(r, g, b, 1.0)
                                        targetDepths[pIdx] = -1.0
                                        if dir.z > 0.14 && (px % 4 == 0) && (py % 4 == 0) {
                                            skyAccum.add(dir: dir, rgb: SIMD3<Float>(r, g, b))
                                        }
                                    } else {
                                        // Distant facade >54 m or glass window missing from MCP4 -> leave unsupervised!
                                        targetFloats[pIdx] = SIMD4<Float>(r, g, b, 0.0)
                                        targetDepths[pIdx] = 0.0
                                    }
                                }
                            }
                        }
                        if let gb = c3mGb, gb.worldXyzBytes.count >= w * h * 16 {
                            gb.worldXyzBytes.withUnsafeBytes { xRaw in
                                processPixels(xRaw.baseAddress?.assumingMemoryBound(to: Float.self))
                            }
                        } else {
                            processPixels(nil)
                        }
                    }

                    if let tgtBuf = engine.device.makeBuffer(
                        bytes: targetFloats,
                        length: targetFloats.count * MemoryLayout<SIMD4<Float>>.stride,
                        options: .storageModeShared
                    ) {
                        let depBuf = engine.device.makeBuffer(
                            bytes: targetDepths,
                            length: targetDepths.count * MemoryLayout<Float>.stride,
                            options: .storageModeShared
                        )
                        streetViews.append(GSTrainingView(
                            pose: pose, width: w, height: h,
                            targetBuffer: tgtBuf,
                            targetDepthBuffer: depBuf,
                            lossWeight: 1.0,
                            isStreetView: true
                        ))
                    }
                }
            }
        }

        if shouldCancel() { return nil }

        // Fit & upload panoramic Look Around sky dome (falls back cleanly to analytical sky if none)
        let skyDomeRgb = skyAccum.finalize()
        if !skyDomeRgb.isEmpty {
            engine.setSkyDome(width: skyAccum.width, height: skyAccum.height, rgb: skyDomeRgb)
        } else {
            engine.setSkyDome(width: 0, height: 0, rgb: [])
        }

        onProgress(GSBakeProgress(
            stage: "Rendering multi-altitude Flyover aerial views & seeding 3D point cloud…",
            fraction: 0.22, iter: 0, totalIters: config.totalIters, psnrDb: 0, gaussianCount: 0
        ))

        // 3. Center the street corridor accurately around the harvested Look Around stops.
        //    Only fall back to Flyover aerial views if there is ZERO Look Around coverage (e.g. Yosemite),
        //    so urban 3DGS NEVER fights cross-year Flyover lighting or overwrites crisp Flyover skyscrapers!
        let groundZ: Float = streetAltCount > 0 ? (streetAltSum / Float(streetAltCount)) : (minUp + 12.0)
        let ringCenter: SIMD3<Float>
        if !streetCameraEyes.isEmpty {
            var sum = SIMD3<Float>.zero
            for e in streetCameraEyes { sum += e }
            ringCenter = sum / Float(streetCameraEyes.count)
        } else {
            ringCenter = SIMD3<Float>(blockCenterEnu.x, blockCenterEnu.y, groundZ)
        }
        let heightSpan = max(35.0, maxUp - groundZ)

        var aerialCandidatePoses: [FreeCameraPose] = []
        var rawAerialCaptures: [(pose: FreeCameraPose, gb: MetalGBufferCapture)] = []
        var aerialBuildingStats = RunningColorStats()

        if streetViews.isEmpty {
            let rings: [(radius: Float, altAboveGround: Float, count: Int, targetZOff: Float, fov: Float)] = [
                (config.streetRadiusM * 0.95, min(65.0, heightSpan * 0.45 + 22.0),  12, 18.0, 56.0),
                (config.streetRadiusM * 1.45, min(145.0, heightSpan * 0.85 + 45.0), 12, 24.0, 52.0),
                (config.streetRadiusM * 1.65, min(280.0, heightSpan * 1.35 + 95.0),  8, 12.0, 50.0),
                (config.streetRadiusM * 0.55, min(320.0, heightSpan * 1.50 + 120.0), 4,  0.0, 56.0),
            ]
            for (rIdx, ring) in rings.enumerated() {
                for i in 0..<ring.count {
                    let ang = (Float(i) + Float(rIdx) * 0.37) * (2.0 * .pi / Float(ring.count))
                    let eye = SIMD3<Float>(
                        ringCenter.x + cos(ang) * ring.radius,
                        ringCenter.y + sin(ang) * ring.radius,
                        ringCenter.z + ring.altAboveGround
                    )
                    let target = SIMD3<Float>(ringCenter.x, ringCenter.y, ringCenter.z + ring.targetZOff)
                    let fwd = normalize(target - eye)
                    let right = normalize(cross(fwd, SIMD3<Float>(0, 0, 1)))
                    let up = cross(right, fwd)
                    aerialCandidatePoses.append(FreeCameraPose(
                        eye: eye, forward: fwd, right: right, up: up, fovYDeg: ring.fov
                    ))
                }
            }

            for pose in aerialCandidatePoses {
                if shouldCancel() { return nil }
                guard let gb = renderer.renderGBuffer(pose: pose, width: w, height: h, modeOverride: .photogrammetry),
                      gb.validFraction >= 0.25, gb.nearDepthP25 >= 16.0 else {
                    continue
                }
                rawAerialCaptures.append((pose, gb))
                gb.rgba.withUnsafeBytes { cRaw in
                    gb.worldXyzBytes.withUnsafeBytes { xRaw in
                        let cb = cRaw.bindMemory(to: UInt8.self)
                        let xf = xRaw.bindMemory(to: Float.self)
                        let total = w * h
                        for p in stride(from: 0, to: total, by: 41) {
                            if xf[p * 4 + 3] > 0.5 {
                                aerialBuildingStats.add(SIMD3<Float>(
                                    Float(cb[p * 4]) / 255.0,
                                    Float(cb[p * 4 + 1]) / 255.0,
                                    Float(cb[p * 4 + 2]) / 255.0
                                ))
                            }
                        }
                    }
                }
            }
        }

        // Affine color-match Flyover aerial views to the Look Around pass's exposure & white balance!
        var colorGain = SIMD3<Float>(1, 1, 1)
        var colorBias = SIMD3<Float>(0, 0, 0)
        if streetBuildingStats.count > 200 && aerialBuildingStats.count > 200 {
            let sMean = streetBuildingStats.mean
            let sStd = streetBuildingStats.std
            let aMean = aerialBuildingStats.mean
            let aStd = aerialBuildingStats.std
            for c in 0..<3 {
                let g = max(0.76, min(1.32, sStd[c] / max(aStd[c], 0.04)))
                let b = max(-0.12, min(0.12, sMean[c] - g * aMean[c]))
                // Blend 65% toward Look Around tone so Flyover stays natural while seamlessly matching streets
                colorGain[c] = 1.0 + 0.65 * (g - 1.0)
                colorBias[c] = 0.65 * b
            }
        }

        // Build aerial GPU training buffers AND voxel-deduplicated city-block initial Gaussian seeds!
        var aerialViews: [GSTrainingView] = []
        var voxelMap: [Int64: (posSum: SIMD3<Float>, colSum: SIMD3<Float>, count: Int, scale: Float)] = [:]
        voxelMap.reserveCapacity(180_000)

        func addVoxelSeed(pos: SIMD3<Float>, rgb: SIMD3<Float>, voxelSize: Float, scale: Float, tier: Int64) {
            let gx = Int64(floor(pos.x / voxelSize))
            let gy = Int64(floor(pos.y / voxelSize))
            let gz = Int64(floor(pos.z / voxelSize))
            // Collision-resistant spatial hash with tier tag
            let h1 = (gx &* 73856093) ^ (gy &* 19349663) ^ (gz &* 83492791) ^ (tier &* 2654435761)
            if var cur = voxelMap[h1] {
                cur.posSum += pos
                cur.colSum += rgb
                cur.count += 1
                voxelMap[h1] = cur
            } else {
                voxelMap[h1] = (pos, rgb, 1, scale)
            }
        }

        // Dense clean street-level MCP4 seeds at 0.34 m spacing so facades start crisp right on the walls!
        var streetVoxelMap: [Int64: (posSum: SIMD3<Float>, colSum: SIMD3<Float>, count: Int, scale: Float)] = [:]
        streetVoxelMap.reserveCapacity(90_000)
        for i in 0..<streetSeedPositions.count {
            let p = streetSeedPositions[i]
            let c = streetSeedColors[i]
            let gx = Int64(floor(p.x / 0.34))
            let gy = Int64(floor(p.y / 0.34))
            let gz = Int64(floor(p.z / 0.34))
            let h1 = (gx &* 73856093) ^ (gy &* 19349663) ^ (gz &* 83492791)
            if var cur = streetVoxelMap[h1] {
                cur.posSum += p; cur.colSum += c; cur.count += 1
                streetVoxelMap[h1] = cur
            } else {
                streetVoxelMap[h1] = (p, c, 1, 0.19)
            }
        }

        let coreR = config.streetRadiusM * 1.45
        let outerR = config.streetRadiusM * 2.80

        for item in rawAerialCaptures {
            let gb = item.gb
            let pose = item.pose
            var targetFloats = [SIMD4<Float>](repeating: .zero, count: w * h)

            gb.rgba.withUnsafeBytes { cRaw in
                gb.worldXyzBytes.withUnsafeBytes { xRaw in
                    let cb = cRaw.bindMemory(to: UInt8.self)
                    let xf = xRaw.bindMemory(to: Float.self)
                    let total = w * h
                    for p in 0..<total {
                        let isSurf = xf[p * 4 + 3] > 0.5
                        let rawR = Float(cb[p * 4 + 0]) / 255.0
                        let rawG = Float(cb[p * 4 + 1]) / 255.0
                        let rawB = Float(cb[p * 4 + 2]) / 255.0
                        if isSurf {
                            let r = max(0, min(1, rawR * colorGain.x + colorBias.x))
                            let g = max(0, min(1, rawG * colorGain.y + colorBias.y))
                            let b = max(0, min(1, rawB * colorGain.z + colorBias.z))
                            targetFloats[p] = SIMD4<Float>(r, g, b, 1.0)

                            if p % 3 == 0 {
                                let wp = SIMD3<Float>(xf[p * 4], xf[p * 4 + 1], xf[p * 4 + 2])
                                let dHoriz = hypot(wp.x - ringCenter.x, wp.y - ringCenter.y)
                                if dHoriz <= coreR {
                                    addVoxelSeed(pos: wp, rgb: SIMD3<Float>(r, g, b), voxelSize: 0.65, scale: 0.45, tier: 2)
                                } else if dHoriz <= outerR {
                                    addVoxelSeed(pos: wp, rgb: SIMD3<Float>(r, g, b), voxelSize: 1.80, scale: 1.25, tier: 3)
                                }
                            }
                        } else {
                            // Sky pixel in Flyover aerial view -> match our sky dome (mask=1 so floaters get penalized!)
                            let py = p / w
                            let px = p % w
                            let fovYRad = pose.fovYDeg * .pi / 180.0
                            let fy = Float(h) / (2.0 * tan(fovYRad * 0.5))
                            let rx = (Float(px) + 0.5 - Float(w) * 0.5) / fy
                            let ry = (Float(py) + 0.5 - Float(h) * 0.5) / fy
                            let dir = normalize(pose.forward + rx * pose.right - ry * pose.up)
                            let skyC = skyAccum.sample(dir: dir, fallback: SIMD3<Float>(rawR, rawG, rawB))
                            targetFloats[p] = SIMD4<Float>(skyC.x, skyC.y, skyC.z, 1.0)
                        }
                    }
                }
            }

            if let tgtBuf = engine.device.makeBuffer(
                bytes: targetFloats,
                length: targetFloats.count * MemoryLayout<SIMD4<Float>>.stride,
                options: .storageModeShared
            ) {
                aerialViews.append(GSTrainingView(
                    pose: pose, width: w, height: h,
                    targetBuffer: tgtBuf,
                    targetDepthBuffer: nil,
                    lossWeight: 1.0,
                    isStreetView: false
                ))
            }
        }

        let allViewsEmpty = streetViews.isEmpty && aerialViews.isEmpty
        guard !allViewsEmpty, (!streetVoxelMap.isEmpty || !voxelMap.isEmpty) else { return nil }

        // Keep ALL fine street MCP4 seeds (and aerial seeds ONLY in Flyover-only fallback mode!)
        var seeds: [GSSeedPoint] = []
        seeds.reserveCapacity(streetVoxelMap.count + (streetViews.isEmpty ? 95_000 : 0))
        for entry in streetVoxelMap.values {
            let inv = 1.0 / Float(entry.count)
            seeds.append(GSSeedPoint(
                position: entry.posSum * inv,
                colorRgb: entry.colSum * inv,
                initialScale: entry.scale
            ))
        }
        if streetViews.isEmpty {
            let targetAerialSeeds = 95_000
            let keepProb = Double(targetAerialSeeds) / Double(max(voxelMap.count, 1))
            var accum = 0.0
            for entry in voxelMap.values {
                accum += keepProb
                if accum >= 1.0 {
                    accum -= 1.0
                    let inv = 1.0 / Float(entry.count)
                    seeds.append(GSSeedPoint(
                        position: entry.posSum * inv,
                        colorRgb: entry.colSum * inv,
                        initialScale: entry.scale
                    ))
                }
            }
        }

        engine.anchorLat = anchorLat
        engine.anchorLon = anchorLon
        engine.anchorAltWgs84 = anchorAltWgs84
        engine.locationTitle = locationTitle
        engine.blockCenterEnu = ringCenter
        engine.blockRadiusM = config.streetRadiusM
        // Pure diffuse SH0 guarantees ZERO novel-view sign-flip black blotches on 1D street corridors!
        engine.activeShDegree = 0
        engine.initialize(from: seeds, initialOpacity: 0.24)

        if let dbg = config.debugDir {
            if let sv = streetViews.first {
                try? engine.renderPNG(pose: sv.pose, width: w, height: h, to: dbg.appendingPathComponent("debug-street0-pred0.png"))
                engine.debugInspectLastForward(width: w, height: h, label: "street0")
                Self.writeTargetBufferPNG(sv.targetBuffer, width: w, height: h, to: dbg.appendingPathComponent("debug-street0-tgt.png"))
            }
            if let av = aerialViews.first {
                try? engine.renderPNG(pose: av.pose, width: w, height: h, to: dbg.appendingPathComponent("debug-aerial0-pred0.png"))
                engine.debugInspectLastForward(width: w, height: h, label: "aerial0")
                Self.writeTargetBufferPNG(av.targetBuffer, width: w, height: h, to: dbg.appendingPathComponent("debug-aerial0-tgt.png"))
            }
        }

        let sceneExtent = max(80.0, config.streetRadiusM * 2.0)

        onProgress(GSBakeProgress(
            stage: "Training 3D Gaussian Splats (\(seeds.count.formatted()) initial Gaussians, \(streetViews.count) street + \(aerialViews.count) aerial views)…",
            fraction: 0.25, iter: 0, totalIters: config.totalIters, psnrDb: 0, gaussianCount: seeds.count
        ))

        // 4. Differentiable 3DGS Training Loop on M1 Max GPU!
        var rng: UInt64 = 0x5EED_CAFE_BABE_1337
        func nextRand() -> UInt64 {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return rng
        }

        var smoothPsnr: Float = 16.0
        let totalIters = config.totalIters
        let densifyStopIter = Int(Double(totalIters) * 0.78)

        for iter in 1...totalIters {
            if shouldCancel() { return nil }

            // 72% Look Around street photography, 28% Flyover aerial/bird's-eye supervision!
            let useStreet: Bool
            if streetViews.isEmpty {
                useStreet = false
            } else if aerialViews.isEmpty {
                useStreet = true
            } else {
                useStreet = (nextRand() % 100) < 72
            }

            let view: GSTrainingView
            if useStreet {
                view = streetViews[Int(nextRand() % UInt64(streetViews.count))]
            } else {
                view = aerialViews[Int(nextRand() % UInt64(aerialViews.count))]
            }

            let tIter = CFAbsoluteTimeGetCurrent()
            let metrics = engine.trainStep(
                view: view,
                iter: iter,
                totalIters: totalIters,
                sceneExtent: sceneExtent
            )
            let msIter = (CFAbsoluteTimeGetCurrent() - tIter) * 1000.0
            smoothPsnr = (iter == 1) ? metrics.psnrDb : (0.94 * smoothPsnr + 0.06 * metrics.psnrDb)

            if config.debugDir != nil && (iter <= 5 || iter == 20 || iter == 50 || iter % 100 == 0) {
                print(String(
                    format: "    [iter %4d] %@ K=%7d  L1=%.4f  DSSIM=%.4f  PSNR=%.2f dB  N=%d  (%.1f ms)",
                    iter, useStreet ? "STR" : "AIR", metrics.intersections,
                    metrics.l1Loss, metrics.dssimLoss, metrics.psnrDb, metrics.gaussianCount, msIter
                ))
                fflush(stdout)
            }

            // Adaptive density control every 150 iters: split blurry street blobs (>22 cm), clone fine
            // street detail, AND carve empty air within 2.2 m of every Look Around car eye (zero lens floaters!)
            if iter >= 200 && iter <= densifyStopIter && iter % 150 == 0 {
                let dRes = engine.densifyAndPrune(
                    sceneExtent: sceneExtent,
                    gradThreshold: 0.00009,
                    splitScaleMeters: 0.22,
                    minOpacity: 0.008,
                    maxGaussians: config.maxGaussians,
                    allowGrowth: true,
                    clearCameraEyes: streetCameraEyes,
                    clearRadiusM: 2.6
                )
                if config.debugDir != nil {
                    print("    [densify @\(iter)] pruned=\(dRes.pruned) cloned=\(dRes.cloned) split=\(dRes.split) -> N=\(engine.gaussianCount)")
                    fflush(stdout)
                }
            }
            // Single early gentle opacity reset to dissolve floating sky/air wisps, then pure monotonic polish!
            if iter == 700 {
                engine.resetOpacities(maxAlpha: 0.14)
            }
            // Final cleanup prune before polish iterations
            if iter == totalIters - 200 {
                _ = engine.densifyAndPrune(
                    sceneExtent: sceneExtent,
                    gradThreshold: 999.0,
                    splitScaleMeters: 999.0,
                    minOpacity: 0.015,
                    maxGaussians: config.maxGaussians,
                    allowGrowth: false,
                    clearCameraEyes: streetCameraEyes,
                    clearRadiusM: 2.6
                )
            }

            if iter % 40 == 0 || iter == totalIters {
                let frac = 0.25 + 0.73 * Double(iter) / Double(totalIters)
                onProgress(GSBakeProgress(
                    stage: String(
                        format: "Training 3DGS %d/%d · %.1f dB · %@ Gaussians",
                        iter, totalIters, smoothPsnr, engine.gaussianCount.formatted()
                    ),
                    fraction: frac,
                    iter: iter,
                    totalIters: totalIters,
                    psnrDb: smoothPsnr,
                    gaussianCount: engine.gaussianCount
                ))
            }
        }

        // Compute true validation PSNR across a representative subset of street & aerial views
        var evalPsnrSum: Float = 0
        var evalCount = 0
        for v in streetViews.prefix(6) {
            evalPsnrSum += engine.evaluateExactPSNR(view: v)
            evalCount += 1
        }
        for v in aerialViews.prefix(4) {
            evalPsnrSum += engine.evaluateExactPSNR(view: v)
            evalCount += 1
        }
        let finalPsnr = evalCount > 0 ? (evalPsnrSum / Float(evalCount)) : smoothPsnr
        let elapsed = CFAbsoluteTimeGetCurrent() - tStart

        let sampleMid = aerialCandidatePoses.first ?? FreeCameraPose.fromYawPitchRoll(
            eye: ringCenter + SIMD3<Float>(85, -85, 65), yawDeg: 315, pitchDeg: -28, fovYDeg: 54
        )
        let sampleBirds = aerialCandidatePoses.last ?? FreeCameraPose.fromYawPitchRoll(
            eye: ringCenter + SIMD3<Float>(0, -140, 220), yawDeg: 0, pitchDeg: -56, fovYDeg: 54
        )

        onProgress(GSBakeProgress(
            stage: String(
                format: "3DGS Ready · %.1f dB · %@ Gaussians (%.1fs)",
                finalPsnr, engine.gaussianCount.formatted(), elapsed
            ),
            fraction: 1.0,
            iter: totalIters,
            totalIters: totalIters,
            psnrDb: finalPsnr,
            gaussianCount: engine.gaussianCount
        ))

        return GSBakeResult(
            streetStopCount: chosenStops.count,
            streetViewCount: streetViews.count,
            aerialViewCount: aerialViews.count,
            surveyDate: chosenDate,
            gaussianCount: engine.gaussianCount,
            finalPsnrDb: finalPsnr,
            elapsedSec: elapsed,
            sampleStreetPose: sampleStreetPose,
            sampleMidPose: sampleMid,
            sampleBirdsEyePose: sampleBirds
        )
    }

    private static func writeTargetBufferPNG(_ buf: MTLBuffer, width: Int, height: Int, to url: URL) {
        let src = buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: width * height)
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let c = src[i]
            let m: Float = c.w >= 0.5 ? 1.0 : 0.25
            rgba[i * 4 + 0] = UInt8(max(0, min(255, Int(round(c.x * m * 255.0)))))
            rgba[i * 4 + 1] = UInt8(max(0, min(255, Int(round(c.y * m * 255.0)))))
            rgba[i * 4 + 2] = UInt8(max(0, min(255, Int(round(c.z * m * 255.0)))))
            rgba[i * 4 + 3] = 255
        }
        if let cg = cgImageFromRgba(Data(rgba), width: width, height: height) {
            try? writeCGImagePNG(cg, to: url)
        }
    }

    /// Uses macOS built-in Apple Neural Engine `VNGeneratePersonSegmentationRequest` to detect
    /// pedestrians/crowds in street-level Look Around images (`>96` = person pixel to mask out).
    private static func segmentPeopleMask(rgba: Data, width: Int, height: Int) -> [UInt8]? {
        guard let cg = cgImageFromRgba(rgba, width: width, height: height) else { return nil }
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = .fast
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return nil
        }
        guard let obs = req.results?.first else { return nil }
        let pb = obs.pixelBuffer
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let mw = CVPixelBufferGetWidth(pb)
        let mh = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self),
              mw > 0, mh > 0 else { return nil }

        var out = [UInt8](repeating: 0, count: width * height)
        for py in 0..<height {
            let sy = min(mh - 1, (py * mh) / height)
            for px in 0..<width {
                let sx = min(mw - 1, (px * mw) / width)
                out[py * width + px] = base[sy * bpr + sx]
            }
        }
        return out
    }
}

// ---------------- Internal Color & Sky Helpers ----------------

private struct RunningColorStats {
    var sum: SIMD3<Double> = .zero
    var sumSq: SIMD3<Double> = .zero
    var count: Int = 0

    mutating func add(_ rgb: SIMD3<Float>) {
        let d = SIMD3<Double>(Double(rgb.x), Double(rgb.y), Double(rgb.z))
        sum += d
        sumSq += d * d
        count += 1
    }

    var mean: SIMD3<Float> {
        let inv = 1.0 / Double(max(count, 1))
        return SIMD3<Float>(Float(sum.x * inv), Float(sum.y * inv), Float(sum.z * inv))
    }

    var std: SIMD3<Float> {
        let inv = 1.0 / Double(max(count, 1))
        let m = sum * inv
        let v = simd_max(SIMD3<Double>(repeating: 1e-6), sumSq * inv - m * m)
        return SIMD3<Float>(Float(sqrt(v.x)), Float(sqrt(v.y)), Float(sqrt(v.z)))
    }
}

private struct SkyDomeAccumulator {
    let width: Int
    let height: Int
    var sumRgb: [SIMD3<Float>]
    var counts: [Float]
    var finalRgb: [Float] = []

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        self.sumRgb = [SIMD3<Float>](repeating: .zero, count: width * height)
        self.counts = [Float](repeating: 0, count: width * height)
    }

    mutating func add(dir: SIMD3<Float>, rgb: SIMD3<Float>) {
        let az = atan2(dir.x, dir.y)
        var u = az / (2.0 * .pi)
        if u < 0 { u += 1.0 }
        let el = asin(max(-1, min(1, dir.z)))
        let v = max(0, min(1, 0.5 - el / .pi))
        let x = min(width - 1, max(0, Int(u * Float(width - 1))))
        let y = min(height - 1, max(0, Int(v * Float(height - 1))))
        let idx = y * width + x
        sumRgb[idx] += rgb
        counts[idx] += 1.0
    }

    mutating func finalize() -> [Float] {
        var totalSamples: Float = 0
        for c in counts { totalSamples += c }
        guard totalSamples > 50 else { return [] }

        // Average per bin, then fill empty rows by elevation average & light 3x3 smoothing
        var grid = [SIMD3<Float>](repeating: .zero, count: width * height)
        var valid = [Bool](repeating: false, count: width * height)
        var globalSkySum: SIMD3<Float> = .zero
        var globalSkyN: Float = 0

        for i in 0..<(width * height) {
            if counts[i] > 0 {
                let c = sumRgb[i] / counts[i]
                grid[i] = c
                valid[i] = true
                globalSkySum += c
                globalSkyN += 1
            }
        }
        let defaultSky = globalSkyN > 0 ? (globalSkySum / globalSkyN) : SIMD3<Float>(0.55, 0.72, 0.90)

        for y in 0..<height {
            var rowSum: SIMD3<Float> = .zero
            var rowN: Float = 0
            for x in 0..<width where valid[y * width + x] {
                rowSum += grid[y * width + x]
                rowN += 1
            }
            let rowFallback: SIMD3<Float>
            if rowN > 0 {
                rowFallback = rowSum / rowN
            } else {
                // Below horizon or zenith gap: smooth analytical blend toward defaultSky
                let el = (0.5 - Float(y) / Float(max(height - 1, 1))) * .pi
                rowFallback = el >= 0 ? defaultSky : SIMD3<Float>(0.38, 0.44, 0.52)
            }
            for x in 0..<width where !valid[y * width + x] {
                grid[y * width + x] = rowFallback
            }
        }

        // 2 passes of periodic horizontal + clamped vertical 3x3 smoothing
        for _ in 0..<2 {
            var next = grid
            for y in 0..<height {
                for x in 0..<width {
                    var acc: SIMD3<Float> = .zero
                    var wSum: Float = 0
                    for dy in -1...1 {
                        let yy = max(0, min(height - 1, y + dy))
                        for dx in -1...1 {
                            let xx = (x + dx + width) % width
                            let w: Float = (dx == 0 && dy == 0) ? 4.0 : 1.0
                            acc += grid[yy * width + xx] * w
                            wSum += w
                        }
                    }
                    next[y * width + x] = acc / wSum
                }
            }
            grid = next
        }

        var flat = [Float](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            flat[i * 3 + 0] = grid[i].x
            flat[i * 3 + 1] = grid[i].y
            flat[i * 3 + 2] = grid[i].z
        }
        finalRgb = flat
        return flat
    }

    func sample(dir: SIMD3<Float>, fallback: SIMD3<Float>) -> SIMD3<Float> {
        guard finalRgb.count >= width * height * 3 else { return fallback }
        let az = atan2(dir.x, dir.y)
        var u = az / (2.0 * .pi)
        if u < 0 { u += 1.0 }
        let el = asin(max(-1, min(1, dir.z)))
        let v = max(0, min(1, 0.5 - el / .pi))
        let x = min(width - 1, max(0, Int(u * Float(width - 1))))
        let y = min(height - 1, max(0, Int(v * Float(height - 1))))
        let base = (y * width + x) * 3
        return SIMD3<Float>(finalRgb[base], finalRgb[base + 1], finalRgb[base + 2])
    }
}
