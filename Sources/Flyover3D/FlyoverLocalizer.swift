import CoreGraphics
import Foundation
import HoverCalendarKit
import Vision
import simd

struct SweepViewEntry {
    let pose: FreeCameraPose
    let featurePrint: VNFeaturePrintObservation
}

struct ManualLandmarkPair: Identifiable {
    let id = UUID()
    /// Normalized `(0..1, 0..1)` top-left coordinates on the query photo.
    var photoNormX: Double
    var photoNormY: Double
    /// Exact 3D ENU coordinate picked from the Metal World-XYZ G-buffer.
    var worldEnu: SIMD3<Float>?
}

struct LocalizationResult {
    let pose: FreeCameraPose
    let solved: FfiSolvedCameraPose
    let methodDescription: String
    let estimatedFloor: Int?
    let elapsedMs: Int
}

final class FlyoverLocalizer {
    private var cachedRevision: UInt64 = 0
    private var sweepBank: [SweepViewEntry] = []

    static func computeFeaturePrint(for cgImage: CGImage) -> VNFeaturePrintObservation? {
        let req = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([req])
            return req.results?.first as? VNFeaturePrintObservation
        } catch {
            return nil
        }
    }

    static func extractRgba(from cgImage: CGImage, targetWidth: Int, targetHeight: Int) -> Data? {
        var rgba = Data(count: targetWidth * targetHeight * 4)
        let ok = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: targetWidth,
                      height: targetHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: targetWidth * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            return true
        }
        return ok ? rgba : nil
    }

    /// Build or reuse a multi-altitude synthetic 3D camera bank for the loaded Flyover city.
    /// Everything stays strictly in RAM (zero SSD writes).
    func ensureSweepBank(
        renderer: FlyoverMetalRenderer,
        sceneRevision: UInt64,
        minUp: Float,
        maxUp: Float,
        aspect: Float,
        onProgress: ((String) -> Void)? = nil
    ) -> [SweepViewEntry] {
        if cachedRevision == sceneRevision && !sweepBank.isEmpty {
            return sweepBank
        }

        let w = 384
        let h = max(192, Int(round(Float(w) / max(0.5, min(2.2, aspect)))))
        let relief = max(maxUp - minUp, 60.0)
        // Sample clear viewpoints across mid-rise, high-rise, and penthouse skyline altitudes
        let altitudes: [Float] = [
            minUp + min(65.0, relief * 0.28),
            minUp + min(140.0, relief * 0.52),
            minUp + min(220.0, relief * 0.78),
        ]
        let ringRadii: [Float] = [190.0, 290.0]
        let ringAngles: [Float] = [0, 45, 90, 135, 180, 225, 270, 315]

        var poses: [FreeCameraPose] = []
        for alt in altitudes {
            for radius in ringRadii {
                for deg in ringAngles {
                    let rad = deg * .pi / 180.0
                    let eye = SIMD3<Float>(sin(rad) * radius, cos(rad) * radius, alt)
                    let inwardYaw = (deg + 180).truncatingRemainder(dividingBy: 360)
                    let pitch: Float = alt > minUp + 160 ? -12 : -4
                    poses.append(FreeCameraPose.fromYawPitchRoll(
                        eye: eye,
                        yawDeg: inwardYaw,
                        pitchDeg: pitch,
                        fovYDeg: 48
                    ))
                }
            }
        }

        var entries: [SweepViewEntry] = []
        entries.reserveCapacity(poses.count)
        for (idx, pose) in poses.enumerated() {
            if idx % 12 == 0 {
                onProgress?("Indexing 3D city views (\(idx)/\(poses.count))…")
            }
            guard let gb = renderer.renderGBuffer(pose: pose, width: w, height: h, modeOverride: .photogrammetry),
                  gb.validFraction >= 0.25,
                  gb.nearDepthP25 >= 22.0,
                  let fp = Self.computeFeaturePrint(for: gb.cgImage) else {
                continue
            }
            entries.append(SweepViewEntry(pose: pose, featurePrint: fp))
        }

        cachedRevision = sceneRevision
        sweepBank = entries
        return entries
    }

    /// Full automatic 2-Stage 6-DoF localization:
    /// Stage 1: Apple Vision neural feature-print coarse retrieval over multi-altitude Metal sweep.
    /// Stage 2: Dual-target Metal RGB + World-XYZ G-buffer -> Rust ZNCC + RANSAC PnP + LM -> 1 iterative re-render.
    func localizeAutomatically(
        queryImage: CGImage,
        renderer: FlyoverMetalRenderer,
        sceneRevision: UInt64,
        anchorLat: Double,
        anchorLon: Double,
        anchorAltWgs84: Double,
        minUp: Float,
        maxUp: Float,
        fovHintDeg: Double? = nil,
        onProgress: ((String) -> Void)? = nil
    ) -> Result<LocalizationResult, Error> {
        let start = CFAbsoluteTimeGetCurrent()
        let qAspect = Float(queryImage.width) / Float(max(queryImage.height, 1))
        let matchW = 560
        let matchH = max(240, Int(round(Float(matchW) / max(0.5, min(2.2, qAspect)))))

        guard let queryFP = Self.computeFeaturePrint(for: queryImage),
              let queryRgba = Self.extractRgba(from: queryImage, targetWidth: matchW, targetHeight: matchH) else {
            return .failure(NSError(domain: "FlyoverLocalizer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Could not compute Vision feature print for query image"
            ]))
        }

        // Stage 1: Coarse multi-altitude neural search
        let bank = ensureSweepBank(
            renderer: renderer,
            sceneRevision: sceneRevision,
            minUp: minUp,
            maxUp: maxUp,
            aspect: qAspect,
            onProgress: onProgress
        )
        guard !bank.isEmpty else {
            return .failure(NSError(domain: "FlyoverLocalizer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "No 3D Flyover geometry loaded to match against"
            ]))
        }

        var scored: [(Float, SweepViewEntry)] = []
        scored.reserveCapacity(bank.count)
        for entry in bank {
            var dist: Float = .greatestFiniteMagnitude
            if (try? queryFP.computeDistance(&dist, to: entry.featurePrint)) != nil {
                scored.append((dist, entry))
            }
        }
        scored.sort { $0.0 < $1.0 }
        let topCandidates = Array(scored.prefix(8))

        // Stage 2: Exact 6-DoF World-XYZ matching + Rust RANSAC PnP
        onProgress?("Matching 2D–3D skyline keypoints across top \(topCandidates.count) viewpoints…")
        var bestSolved: FfiSolvedCameraPose?
        var bestScore: Double = -1e9

        func evaluateCandidate(pose: FreeCameraPose, threshPx: Double) -> FfiSolvedCameraPose? {
            guard let gb = renderer.renderGBuffer(pose: pose, width: matchW, height: matchH, modeOverride: .photogrammetry),
                  gb.validFraction >= 0.15 else {
                return nil
            }
            return try? flyoverMatchAndSolvePnp(
                queryRgba: queryRgba,
                queryWidth: UInt32(matchW),
                queryHeight: UInt32(matchH),
                renderRgba: gb.rgba,
                renderWorldXyzBytes: gb.worldXyzBytes,
                renderWidth: UInt32(matchW),
                renderHeight: UInt32(matchH),
                anchorLat: anchorLat,
                anchorLon: anchorLon,
                anchorAltM: anchorAltWgs84,
                fovYDegHint: fovHintDeg,
                refineFocal: fovHintDeg == nil,
                inlierThreshPx: threshPx
            )
        }

        for (_, cand) in topCandidates {
            if let solved = evaluateCandidate(pose: cand.pose, threshPx: 9.0) {
                let distFromCenter = hypot(solved.eyeEast, solved.eyeNorth)
                guard distFromCenter < 3500.0, solved.eyeUp > -120.0, solved.eyeUp < 1500.0 else { continue }
                let score = Double(solved.inlierCount) * 10.0 - solved.reprojRmsePx * 2.0
                if score > bestScore {
                    bestScore = score
                    bestSolved = solved
                }
            }
        }

        guard var solved = bestSolved else {
            // Fall back to coarse Vision winner if exact keypoint match had too few inliers
            if let coarse = topCandidates.first?.1 {
                let lla = flyoverEnuToLla(
                    anchorLat: anchorLat,
                    anchorLon: anchorLon,
                    anchorAltM: anchorAltWgs84,
                    east: Double(coarse.pose.eye.x),
                    north: Double(coarse.pose.eye.y),
                    up: Double(coarse.pose.eye.z)
                )
                let fallbackSolved = FfiSolvedCameraPose(
                    eyeEast: Double(coarse.pose.eye.x),
                    eyeNorth: Double(coarse.pose.eye.y),
                    eyeUp: Double(coarse.pose.eye.z),
                    forwardEast: Double(coarse.pose.forward.x),
                    forwardNorth: Double(coarse.pose.forward.y),
                    forwardUp: Double(coarse.pose.forward.z),
                    rightEast: Double(coarse.pose.right.x),
                    rightNorth: Double(coarse.pose.right.y),
                    rightUp: Double(coarse.pose.right.z),
                    upEast: Double(coarse.pose.up.x),
                    upNorth: Double(coarse.pose.up.y),
                    upUp: Double(coarse.pose.up.z),
                    lat: lla.lat,
                    lon: lla.lon,
                    altWgs84M: lla.altWgs84M,
                    yawDeg: Double(coarse.pose.yawDeg),
                    pitchDeg: Double(coarse.pose.pitchDeg),
                    rollDeg: 0.0,
                    fovYDeg: Double(coarse.pose.fovYDeg),
                    focalPx: Double(matchH) * 0.5 / tan(Double(coarse.pose.fovYDeg) * .pi / 360.0),
                    inlierCount: 0,
                    totalCorrespondences: 0,
                    reprojRmsePx: 0.0,
                    inlierIndices: []
                )
                let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                let floorEst = Self.estimateFloor(aboveGroundMeters: Double(coarse.pose.eye.z - minUp))
                return .success(LocalizationResult(
                    pose: coarse.pose,
                    solved: fallbackSolved,
                    methodDescription: "Stage 1 Vision Coarse Match (use 4-Point Pin Mode for exact PnP lock)",
                    estimatedFloor: floorEst,
                    elapsedMs: ms
                ))
            }
            return .failure(NSError(domain: "FlyoverLocalizer", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Could not localize photo in current 3D scene"
            ]))
        }

        // Stage 2B: 1 iterative Render-and-Compare pass from the solved pose to lock tightly!
        onProgress?("Refining 6-DoF pose via iterative Metal re-render…")
        let iterPose = Self.freePose(from: solved)
        if let refined = evaluateCandidate(pose: iterPose, threshPx: 5.0),
           refined.inlierCount >= max(6, solved.inlierCount / 2),
           refined.reprojRmsePx <= solved.reprojRmsePx + 1.5 {
            solved = refined
        }

        let finalPose = Self.freePose(from: solved)
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        let floorEst = Self.estimateFloor(aboveGroundMeters: solved.eyeUp - Double(minUp))
        return .success(LocalizationResult(
            pose: finalPose,
            solved: solved,
            methodDescription: "Stage 1 Vision + Stage 2 World-XYZ RANSAC PnP (\(solved.inlierCount)/\(solved.totalCorrespondences) inliers, RMSE \(String(format: "%.2f", solved.reprojRmsePx)) px)",
            estimatedFloor: floorEst,
            elapsedMs: ms
        ))
    }

    /// Solve exact 6-DoF pose from >= 4 manually picked `(photo, 3D World-XYZ)` correspondences.
    func solveFromManualPairs(
        pairs: [ManualLandmarkPair],
        queryImage: CGImage,
        anchorLat: Double,
        anchorLon: Double,
        anchorAltWgs84: Double,
        minUp: Float,
        fovHintDeg: Double? = nil
    ) -> Result<LocalizationResult, Error> {
        let start = CFAbsoluteTimeGetCurrent()
        let w = Double(queryImage.width)
        let h = Double(queryImage.height)
        let corrs: [FfiCorrespondence2D3d] = pairs.compactMap { pair in
            guard let wp = pair.worldEnu else { return nil }
            return FfiCorrespondence2D3d(
                pixelX: pair.photoNormX * w,
                pixelY: pair.photoNormY * h,
                worldEast: Double(wp.x),
                worldNorth: Double(wp.y),
                worldUp: Double(wp.z)
            )
        }
        guard corrs.count >= 4 else {
            return .failure(NSError(domain: "FlyoverLocalizer", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Pick at least 4 matching photo + 3D points (currently \(corrs.count))"
            ]))
        }
        do {
            let solved = try flyoverSolveCameraPosePnp(
                correspondences: corrs,
                anchorLat: anchorLat,
                anchorLon: anchorLon,
                anchorAltM: anchorAltWgs84,
                imageWidth: w,
                imageHeight: h,
                fovYDegHint: fovHintDeg,
                refineFocal: fovHintDeg == nil && corrs.count >= 5,
                inlierThreshPx: max(8.0, w * 0.015)
            )
            let pose = Self.freePose(from: solved)
            let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            let floorEst = Self.estimateFloor(aboveGroundMeters: solved.eyeUp - Double(minUp))
            return .success(LocalizationResult(
                pose: pose,
                solved: solved,
                methodDescription: "Manual 2D–3D PnP (\(solved.inlierCount)/\(solved.totalCorrespondences) inliers, RMSE \(String(format: "%.2f", solved.reprojRmsePx)) px)",
                estimatedFloor: floorEst,
                elapsedMs: ms
            ))
        } catch {
            return .failure(error)
        }
    }

    static func freePose(from solved: FfiSolvedCameraPose) -> FreeCameraPose {
        FreeCameraPose(
            eye: SIMD3<Float>(Float(solved.eyeEast), Float(solved.eyeNorth), Float(solved.eyeUp)),
            forward: normalize(SIMD3<Float>(Float(solved.forwardEast), Float(solved.forwardNorth), Float(solved.forwardUp))),
            right: normalize(SIMD3<Float>(Float(solved.rightEast), Float(solved.rightNorth), Float(solved.rightUp))),
            up: normalize(SIMD3<Float>(Float(solved.upEast), Float(solved.upNorth), Float(solved.upUp))),
            fovYDeg: Float(solved.fovYDeg)
        )
    }

    static func estimateFloor(aboveGroundMeters: Double) -> Int? {
        guard aboveGroundMeters >= 4.0, aboveGroundMeters <= 500.0 else { return nil }
        return max(1, Int(round(aboveGroundMeters / 3.4)) + 1)
    }
}
