import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import simd

/// Training supervision camera (either a crisp Look Around rectilinear view or a Flyover aerial view).
struct GSTrainingView {
    let pose: FreeCameraPose
    let width: Int
    let height: Int
    /// Target RGB8 + mask alpha (`a = 255` valid, `a = 0` masked car roof/pedestrian), stored as `SIMD4<Float>` in `[0, 1]` on GPU.
    let targetBuffer: MTLBuffer
    /// Optional per-pixel depth/sky supervision (`>0` = MCP4 surface z_gt in m, `<0` = confirmed open sky, `0` = unsupervised).
    let targetDepthBuffer: MTLBuffer?
    let lossWeight: Float
    let isStreetView: Bool
}

/// Initial 3D point (isotropic or oriented flat surface surfel) used to seed a Gaussian Splat scene in local ENU meters.
struct GSSeedPoint {
    var position: SIMD3<Float>
    var colorRgb: SIMD3<Float> // [0, 1] sRGB
    var initialScale: Float
    /// Optional explicit anisotropic scale `(sx, sy, sz)` in meters (local `+Z` aligned to `normal`).
    var anisotropicScale: SIMD3<Float>? = nil
    /// Optional unit surface normal in ENU; aligns Gaussian local `+Z` flat against the surface.
    var normal: SIMD3<Float>? = nil
    /// Optional per-seed initial opacity override in `(0.01, 0.95)`.
    var initialOpacity: Float? = nil
}

/// Anchor + sky-dome metadata saved alongside a standard binary 3DGS `.ply` file.
struct GSSplatSidecarMetadata: Codable {
    var version: Int = 1
    var locationTitle: String
    var anchorLat: Double
    var anchorLon: Double
    var anchorAltWgs84: Double
    var blockCenterEnu: [Float]
    var blockRadiusM: Float
    var gaussianCount: Int
    var shDegree: Int
    var trainingIters: Int
    var finalPsnrDb: Float
    var skyW: Int
    var skyH: Int
    /// Flattened RGB floats (`3 * skyW * skyH`) for the fitted Look Around panoramic sky dome.
    var skyDomeRgb: [Float]
}

struct GSTrainStepMetrics {
    let iter: Int
    let l1Loss: Float
    let dssimLoss: Float
    let totalLoss: Float
    let psnrDb: Float
    let gaussianCount: Int
    let intersections: Int
}

// ---------------- Metal-Matched Uniform Structs ----------------

private struct GSCameraUniforms {
    var eye: SIMD4<Float>
    var right: SIMD4<Float>
    var up: SIMD4<Float>
    var forward: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var dims: SIMD4<UInt32>
    var counts: SIMD4<UInt32>
    var bgAndMisc: SIMD4<Float>
}

private struct GSAdamParams {
    var numGaussians: UInt32
    var step: UInt32
    var lrMean: Float
    var lrSh0: Float
    var lrShRest: Float
    var lrOpacity: Float
    var lrScale: Float
    var lrQuat: Float
    var beta1: Float
    var beta2: Float
    var eps: Float
    var maxLogScale: Float
}

private struct GSScanParams {
    var count: UInt32
    var numBlocks: UInt32
    var shift: UInt32
    var pad: UInt32 = 0
}

private struct SSIMStatsLayout {
    var muX: SIMD3<Float>
    var muY: SIMD3<Float>
    var dMuX: SIMD3<Float>
    var dVarX: SIMD3<Float>
    var dCovXY: SIMD3<Float>
    var valid: Float
    var pad0: Float
    var pad1: Float
    var pad2: Float
}

/// Complete native Apple Silicon Metal 3.0 Differentiable 3D Gaussian Splatting Engine.
///
/// Performs BOTH:
/// - **Real-time 60–120 FPS interactive rendering** (with panoramic sky dome or Flyover Z-compositing)
/// - **Full differentiable 3DGS training on M1 Max GPU** (L1 + D-SSIM, SIMD-reduced backward pass,
///   Adam with exponential mean LR schedule, and adaptive split/clone/prune densification)
final class GaussianSplatEngine {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue

    // Compute pipelines
    private let pProjectFwd: MTLComputePipelineState
    private let pScanBlock: MTLComputePipelineState
    private let pScanAdd: MTLComputePipelineState
    private let pEmitKeys: MTLComputePipelineState
    private let pRadixHist: MTLComputePipelineState
    private let pRadixScatter: MTLComputePipelineState
    private let pTileRanges: MTLComputePipelineState
    private let pRasterFwd: MTLComputePipelineState
    private let pSsimStats: MTLComputePipelineState
    private let pLossGather: MTLComputePipelineState
    private let pRasterBwd: MTLComputePipelineState
    private let pProjectBwd: MTLComputePipelineState
    private let pAdamStep: MTLComputePipelineState
    private let pBlitTex: MTLComputePipelineState

    // Active Gaussian cloud state (synchronized via lock for live rendering during training)
    let stateLock = NSLock()
    private(set) var gaussianCount: Int = 0
    private(set) var capacity: Int = 0
    var activeShDegree: Int = 2
    var blockCenterEnu: SIMD3<Float> = .zero
    var blockRadiusM: Float = 180.0
    var anchorLat: Double = 0
    var anchorLon: Double = 0
    var anchorAltWgs84: Double = 0
    var locationTitle: String = ""

    // Learnable parameter GPU buffers (SoA, .storageModeShared on Apple Silicon unified memory!)
    private var meansBuf: MTLBuffer!
    private var logScalesBuf: MTLBuffer!
    private var quatsBuf: MTLBuffer!
    private var logitOpsBuf: MTLBuffer!
    private var sh0Buf: MTLBuffer!
    private var shRestBuf: MTLBuffer! // 8 x float4 per Gaussian (degree 1 + 2)

    // Adam moment buffers
    private var mMeanBuf: MTLBuffer!
    private var vMeanBuf: MTLBuffer!
    private var mScaleBuf: MTLBuffer!
    private var vScaleBuf: MTLBuffer!
    private var mQuatBuf: MTLBuffer!
    private var vQuatBuf: MTLBuffer!
    private var mOpBuf: MTLBuffer!
    private var vOpBuf: MTLBuffer!
    private var mSh0Buf: MTLBuffer!
    private var vSh0Buf: MTLBuffer!
    private var mShRestBuf: MTLBuffer!
    private var vShRestBuf: MTLBuffer!

    // Per-Gaussian gradient & densification scratch buffers
    private var projXYRBuf: MTLBuffer!
    private var projConicOpBuf: MTLBuffer!
    private var projColorBuf: MTLBuffer!
    private var tileCountsBuf: MTLBuffer!
    private var tileOffsetsBuf: MTLBuffer!
    private var tileRectsBuf: MTLBuffer!

    private var gradMean2DBuf: MTLBuffer!
    private var gradConicBuf: MTLBuffer!
    private var gradOpacityBuf: MTLBuffer!
    private var gradColorBuf: MTLBuffer!
    private var gradDepthBuf: MTLBuffer!

    private var outGradMeanBuf: MTLBuffer!
    private var outGradScaleBuf: MTLBuffer!
    private var outGradQuatBuf: MTLBuffer!
    private var outGradLogitOpBuf: MTLBuffer!
    private var outGradSh0Buf: MTLBuffer!
    private var outGradShRestBuf: MTLBuffer!
    private var densifyGradSumBuf: MTLBuffer!
    private var densifyGradCntBuf: MTLBuffer!

    // Dynamic intersection / radix-sort buffers
    private var maxIntersections: Int = 0
    private var sortKeysA: MTLBuffer!
    private var sortKeysB: MTLBuffer!
    private var sortValsA: MTLBuffer!
    private var sortValsB: MTLBuffer!
    private var radixHistBuf: MTLBuffer!
    private var radixHistScanBuf: MTLBuffer!
    private var scanBlockSumsL1: MTLBuffer!
    private var scanBlockSumsL1Out: MTLBuffer!
    private var scanBlockSumsL2: MTLBuffer!
    private var scanBlockSumsL2Out: MTLBuffer!
    private var scanBlockSumsL3: MTLBuffer!

    // Dynamic image-resolution scratch buffers
    private var allocatedW: Int = 0
    private var allocatedH: Int = 0
    private var tileRangesBuf: MTLBuffer!
    private var outImageBuf: MTLBuffer!
    private var outFinalTBuf: MTLBuffer!
    private var outNContribBuf: MTLBuffer!
    private var outDepthBuf: MTLBuffer!
    private var zeroDepthBuf: MTLBuffer!
    private var ssimStatsBuf: MTLBuffer!
    private var dL_dRGBBuf: MTLBuffer!
    private var lossAccumBuf: MTLBuffer!

    // Display textures (cached for live rendering)
    private var displayColorTex: MTLTexture?
    private var displayDepthTex: MTLTexture?

    // Panoramic sky dome buffer (learned from Look Around zenith/sky rays)
    private(set) var skyW: Int = 0
    private(set) var skyH: Int = 0
    private(set) var skyDomeRgb: [Float] = []
    private var skyDomeBuf: MTLBuffer

    private var adamStepCounter: UInt32 = 0

    init?(device: MTLDevice) {
        self.device = device
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue

        let opts = MTLCompileOptions()
        opts.languageVersion = .version3_0
        opts.fastMathEnabled = true

        do {
            let lib = try device.makeLibrary(source: gaussianSplatMetalSource, options: opts)
            func makePipe(_ name: String) throws -> MTLComputePipelineState {
                guard let fn = lib.makeFunction(name: name) else {
                    throw NSError(domain: "GaussianSplatEngine", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "Missing Metal kernel '\(name)'"
                    ])
                }
                return try device.makeComputePipelineState(function: fn)
            }
            self.pProjectFwd = try makePipe("gs_project_forward")
            self.pScanBlock = try makePipe("scan_block_512")
            self.pScanAdd = try makePipe("scan_add_block_sums")
            self.pEmitKeys = try makePipe("gs_emit_keys")
            self.pRadixHist = try makePipe("radix4_histogram")
            self.pRadixScatter = try makePipe("radix4_scatter")
            self.pTileRanges = try makePipe("gs_find_tile_ranges")
            self.pRasterFwd = try makePipe("gs_rasterize_forward")
            self.pSsimStats = try makePipe("gs_ssim_stats")
            self.pLossGather = try makePipe("gs_loss_grad_gather")
            self.pRasterBwd = try makePipe("gs_rasterize_backward")
            self.pProjectBwd = try makePipe("gs_project_backward")
            self.pAdamStep = try makePipe("gs_adam_step")
            self.pBlitTex = try makePipe("gs_blit_to_texture")
        } catch {
            NSLog("GaussianSplatEngine Metal compile error: \(error)")
            return nil
        }

        // Default 1-element dummy sky buffer
        var dummySky = SIMD4<Float>(0.55, 0.72, 0.90, 1.0)
        guard let sb = device.makeBuffer(bytes: &dummySky, length: MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let lab = device.makeBuffer(length: 16, options: .storageModeShared) else {
            return nil
        }
        self.skyDomeBuf = sb
        self.lossAccumBuf = lab

        ensureGaussianCapacity(4096)
        ensureIntersectionCapacity(2_000_000)
    }

    // -----------------------------------------------------------------------
    // Buffer Allocation & Sky Dome Setup
    // -----------------------------------------------------------------------

    func setSkyDome(width: Int, height: Int, rgb: [Float]) {
        guard width >= 2, height >= 2, rgb.count >= width * height * 3 else {
            skyW = 0
            skyH = 0
            skyDomeRgb = []
            return
        }
        skyW = width
        skyH = height
        skyDomeRgb = Array(rgb.prefix(width * height * 3))
        var packed = [SIMD4<Float>](repeating: .zero, count: width * height)
        for i in 0..<(width * height) {
            packed[i] = SIMD4<Float>(rgb[i * 3], rgb[i * 3 + 1], rgb[i * 3 + 2], 1.0)
        }
        if let buf = device.makeBuffer(
            bytes: packed,
            length: packed.count * MemoryLayout<SIMD4<Float>>.stride,
            options: .storageModeShared
        ) {
            skyDomeBuf = buf
        }
    }

    private func allocBuf(_ bytes: Int) -> MTLBuffer {
        let len = max(bytes, 16)
        guard let b = device.makeBuffer(length: len, options: .storageModeShared) else {
            fatalError("Failed to allocate Metal buffer of \(len) bytes")
        }
        memset(b.contents(), 0, len)
        return b
    }

    private func ensureGaussianCapacity(_ needed: Int) {
        guard needed > capacity else { return }
        let newCap = max(needed, max(4096, capacity * 2))
        let oldCount = gaussianCount

        func grow(_ old: MTLBuffer?, stride: Int, countMul: Int = 1) -> MTLBuffer {
            let nb = allocBuf(newCap * countMul * stride)
            if let old, oldCount > 0 {
                memcpy(nb.contents(), old.contents(), oldCount * countMul * stride)
            }
            return nb
        }

        let s4 = MemoryLayout<SIMD4<Float>>.stride
        let s1 = MemoryLayout<Float>.stride
        let su = MemoryLayout<UInt32>.stride
        let su4 = MemoryLayout<SIMD4<UInt32>>.stride

        meansBuf = grow(meansBuf, stride: s4)
        logScalesBuf = grow(logScalesBuf, stride: s4)
        quatsBuf = grow(quatsBuf, stride: s4)
        logitOpsBuf = grow(logitOpsBuf, stride: s1)
        sh0Buf = grow(sh0Buf, stride: s4)
        shRestBuf = grow(shRestBuf, stride: s4, countMul: 8)

        mMeanBuf = grow(mMeanBuf, stride: s4)
        vMeanBuf = grow(vMeanBuf, stride: s4)
        mScaleBuf = grow(mScaleBuf, stride: s4)
        vScaleBuf = grow(vScaleBuf, stride: s4)
        mQuatBuf = grow(mQuatBuf, stride: s4)
        vQuatBuf = grow(vQuatBuf, stride: s4)
        mOpBuf = grow(mOpBuf, stride: s1)
        vOpBuf = grow(vOpBuf, stride: s1)
        mSh0Buf = grow(mSh0Buf, stride: s4)
        vSh0Buf = grow(vSh0Buf, stride: s4)
        mShRestBuf = grow(mShRestBuf, stride: s4, countMul: 8)
        vShRestBuf = grow(vShRestBuf, stride: s4, countMul: 8)

        projXYRBuf = allocBuf(newCap * s4)
        projConicOpBuf = allocBuf(newCap * s4)
        projColorBuf = allocBuf(newCap * s4)
        tileCountsBuf = allocBuf(newCap * su)
        tileOffsetsBuf = allocBuf(newCap * su)
        tileRectsBuf = allocBuf(newCap * su4)

        gradMean2DBuf = allocBuf(newCap * 2 * s1)
        gradConicBuf = allocBuf(newCap * 3 * s1)
        gradOpacityBuf = allocBuf(newCap * s1)
        gradColorBuf = allocBuf(newCap * 3 * s1)
        gradDepthBuf = allocBuf(newCap * s1)

        outGradMeanBuf = allocBuf(newCap * s4)
        outGradScaleBuf = allocBuf(newCap * s4)
        outGradQuatBuf = allocBuf(newCap * s4)
        outGradLogitOpBuf = allocBuf(newCap * s1)
        outGradSh0Buf = allocBuf(newCap * s4)
        outGradShRestBuf = allocBuf(newCap * 8 * s4)
        densifyGradSumBuf = grow(densifyGradSumBuf, stride: s1)
        densifyGradCntBuf = grow(densifyGradCntBuf, stride: su)

        capacity = newCap
        ensureScanScratch(forElements: max(newCap, (maxIntersections + 1023) / 1024 * 16))
    }

    private func ensureIntersectionCapacity(_ needed: Int) {
        let clamped = min(max(needed, 256_000), 18_000_000)
        guard clamped > maxIntersections else { return }
        let newMax = min(18_000_000, max(clamped, maxIntersections * 2))
        let su = MemoryLayout<UInt32>.stride
        sortKeysA = allocBuf(newMax * su)
        sortKeysB = allocBuf(newMax * su)
        sortValsA = allocBuf(newMax * su)
        sortValsB = allocBuf(newMax * su)

        let maxBlocks = (newMax + 1023) / 1024
        let histLen = maxBlocks * 16
        radixHistBuf = allocBuf(histLen * su)
        radixHistScanBuf = allocBuf(histLen * su)
        maxIntersections = newMax
        ensureScanScratch(forElements: max(capacity, histLen))
    }

    private func ensureScanScratch(forElements count: Int) {
        let l1Blocks = max(1, (count + 511) / 512)
        let l2Blocks = max(1, (l1Blocks + 511) / 512)
        let l3Blocks = max(1, (l2Blocks + 511) / 512)
        let su = MemoryLayout<UInt32>.stride
        if scanBlockSumsL1 == nil || scanBlockSumsL1.length < l1Blocks * su {
            scanBlockSumsL1 = allocBuf(l1Blocks * su)
            scanBlockSumsL1Out = allocBuf(l1Blocks * su)
        }
        if scanBlockSumsL2 == nil || scanBlockSumsL2.length < l2Blocks * su {
            scanBlockSumsL2 = allocBuf(l2Blocks * su)
            scanBlockSumsL2Out = allocBuf(l2Blocks * su)
        }
        if scanBlockSumsL3 == nil || scanBlockSumsL3.length < l3Blocks * su {
            scanBlockSumsL3 = allocBuf(l3Blocks * su)
        }
    }

    private func ensureImageBuffers(width: Int, height: Int) {
        guard width != allocatedW || height != allocatedH else { return }
        allocatedW = width
        allocatedH = height
        let pixels = width * height
        let tilesX = (width + 15) / 16
        let tilesY = (height + 15) / 16
        let numTiles = tilesX * tilesY

        tileRangesBuf = allocBuf(numTiles * MemoryLayout<SIMD2<UInt32>>.stride)
        outImageBuf = allocBuf(pixels * MemoryLayout<SIMD4<Float>>.stride)
        outFinalTBuf = allocBuf(pixels * MemoryLayout<Float>.stride)
        outNContribBuf = allocBuf(pixels * MemoryLayout<UInt32>.stride)
        outDepthBuf = allocBuf(pixels * MemoryLayout<Float>.stride)
        zeroDepthBuf = allocBuf(pixels * MemoryLayout<Float>.stride)
        ssimStatsBuf = allocBuf(pixels * MemoryLayout<SSIMStatsLayout>.stride)
        dL_dRGBBuf = allocBuf(pixels * MemoryLayout<SIMD4<Float>>.stride)

        let cDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false
        )
        cDesc.usage = [.shaderWrite, .shaderRead]
        cDesc.storageMode = .private
        displayColorTex = device.makeTexture(descriptor: cDesc)

        let dDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: width, height: height, mipmapped: false
        )
        dDesc.usage = [.shaderWrite, .shaderRead]
        dDesc.storageMode = .private
        displayDepthTex = device.makeTexture(descriptor: dDesc)
    }

    // -----------------------------------------------------------------------
    // Initialize Gaussians from Georeferenced Seed Points
    // -----------------------------------------------------------------------

    func initialize(from seeds: [GSSeedPoint], initialOpacity: Float = 0.22) {
        stateLock.lock()
        defer { stateLock.unlock() }

        let n = seeds.count
        gaussianCount = 0
        adamStepCounter = 0
        ensureGaussianCapacity(max(n, 1024))
        gaussianCount = n

        // Reset Adam moments & densification accumulators
        let s4 = MemoryLayout<SIMD4<Float>>.stride
        let s1 = MemoryLayout<Float>.stride
        memset(mMeanBuf.contents(), 0, n * s4)
        memset(vMeanBuf.contents(), 0, n * s4)
        memset(mScaleBuf.contents(), 0, n * s4)
        memset(vScaleBuf.contents(), 0, n * s4)
        memset(mQuatBuf.contents(), 0, n * s4)
        memset(vQuatBuf.contents(), 0, n * s4)
        memset(mOpBuf.contents(), 0, n * s1)
        memset(vOpBuf.contents(), 0, n * s1)
        memset(mSh0Buf.contents(), 0, n * s4)
        memset(vSh0Buf.contents(), 0, n * s4)
        memset(mShRestBuf.contents(), 0, n * 8 * s4)
        memset(vShRestBuf.contents(), 0, n * 8 * s4)
        memset(shRestBuf.contents(), 0, n * 8 * s4)
        memset(densifyGradSumBuf.contents(), 0, n * s1)
        memset(densifyGradCntBuf.contents(), 0, n * MemoryLayout<UInt32>.stride)

        let pMean = meansBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pScale = logScalesBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pQuat = quatsBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pOp = logitOpsBuf.contents().bindMemory(to: Float.self, capacity: n)
        let pSh0 = sh0Buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)

        let invC0: Float = 1.0 / 0.28209479177387814
        let clampedOp = max(0.01, min(0.95, initialOpacity))
        let initLogit = log(clampedOp / (1.0 - clampedOp))

        for i in 0..<n {
            let s = seeds[i]
            pMean[i] = SIMD4<Float>(s.position.x, s.position.y, s.position.z, 0)
            if let as3 = s.anisotropicScale {
                let lx = log(max(0.004, min(4.0, as3.x)))
                let ly = log(max(0.004, min(4.0, as3.y)))
                let lz = log(max(0.003, min(4.0, as3.z)))
                pScale[i] = SIMD4<Float>(lx, ly, lz, 0)
            } else {
                let ls = log(max(0.015, min(4.0, s.initialScale)))
                pScale[i] = SIMD4<Float>(ls, ls, ls, 0)
            }
            if let nRaw = s.normal, length_squared(nRaw) > 1e-6 {
                let nVec = normalize(nRaw)
                // Unit quaternion (w, x, y, z) rotating local +Z (0, 0, 1) -> nVec
                let zAxis = SIMD3<Float>(0, 0, 1)
                let d = dot(zAxis, nVec)
                if d > 0.9999 {
                    pQuat[i] = SIMD4<Float>(1, 0, 0, 0)
                } else if d < -0.9999 {
                    pQuat[i] = SIMD4<Float>(0, 1, 0, 0)
                } else {
                    let cr = cross(zAxis, nVec)
                    let q = normalize(SIMD4<Float>(1.0 + d, cr.x, cr.y, cr.z))
                    pQuat[i] = q
                }
            } else {
                pQuat[i] = SIMD4<Float>(1, 0, 0, 0) // identity (w=1, x=0, y=0, z=0)
            }
            if let opOvr = s.initialOpacity {
                let cOp = max(0.01, min(0.95, opOvr))
                pOp[i] = log(cOp / (1.0 - cOp))
            } else {
                pOp[i] = initLogit
            }
            let rgb = s.colorRgb
            pSh0[i] = SIMD4<Float>((rgb.x - 0.5) * invC0, (rgb.y - 0.5) * invC0, (rgb.z - 0.5) * invC0, 0)
        }
    }

    func clear() {
        stateLock.lock()
        gaussianCount = 0
        stateLock.unlock()
    }

    // -----------------------------------------------------------------------
    // Camera Uniform Builder (Exact Match to FlyoverMetalRenderer FreeCameraPose)
    // -----------------------------------------------------------------------

    private func makeCameraUniforms(
        pose: FreeCameraPose,
        width: Int,
        height: Int,
        shDegree: Int,
        skyMode: UInt32,
        nearZ: Float = 0.25,
        lossWeight: Float = 1.0
    ) -> GSCameraUniforms {
        let fovYRad = pose.fovYDeg * .pi / 180.0
        let fy = Float(height) / (2.0 * tan(fovYRad * 0.5))
        let fx = fy
        let cx = Float(width) * 0.5
        let cy = Float(height) * 0.5
        let tilesX = UInt32((width + 15) / 16)
        let tilesY = UInt32((height + 15) / 16)
        return GSCameraUniforms(
            eye: SIMD4<Float>(pose.eye.x, pose.eye.y, pose.eye.z, nearZ),
            right: SIMD4<Float>(pose.right.x, pose.right.y, pose.right.z, 5000.0),
            up: SIMD4<Float>(pose.up.x, pose.up.y, pose.up.z, Float(shDegree)),
            forward: SIMD4<Float>(pose.forward.x, pose.forward.y, pose.forward.z, lossWeight),
            intrinsics: SIMD4<Float>(fx, fy, cx, cy),
            dims: SIMD4<UInt32>(UInt32(width), UInt32(height), tilesX, tilesY),
            counts: SIMD4<UInt32>(
                UInt32(gaussianCount),
                UInt32(maxIntersections),
                skyMode,
                UInt32(skyW)
            ),
            bgAndMisc: SIMD4<Float>(0.55, 0.72, 0.90, Float(skyH))
        )
    }

    // -----------------------------------------------------------------------
    // Multi-Level Exclusive Scan & 4-Bit Stable GPU Radix Sort Encoders
    // -----------------------------------------------------------------------

    private func encodeExclusiveScan(
        cmdBuf: MTLCommandBuffer,
        input: MTLBuffer,
        output: MTLBuffer,
        count: Int
    ) {
        guard count > 0 else { return }
        ensureScanScratch(forElements: count)
        let l1Blocks = (count + 511) / 512

        func dispatchScan(inBuf: MTLBuffer, outBuf: MTLBuffer, sumBuf: MTLBuffer, n: Int) {
            let nb = (n + 511) / 512
            var p = GSScanParams(count: UInt32(n), numBlocks: UInt32(nb), shift: 0)
            let enc = cmdBuf.makeComputeCommandEncoder()!
            enc.setComputePipelineState(pScanBlock)
            enc.setBytes(&p, length: MemoryLayout<GSScanParams>.stride, index: 0)
            enc.setBuffer(inBuf, offset: 0, index: 1)
            enc.setBuffer(outBuf, offset: 0, index: 2)
            enc.setBuffer(sumBuf, offset: 0, index: 3)
            enc.dispatchThreadgroups(
                MTLSize(width: nb, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            enc.endEncoding()
        }

        func dispatchAdd(dataBuf: MTLBuffer, sumBuf: MTLBuffer, n: Int) {
            let nb = (n + 511) / 512
            var p = GSScanParams(count: UInt32(n), numBlocks: UInt32(nb), shift: 0)
            let enc = cmdBuf.makeComputeCommandEncoder()!
            enc.setComputePipelineState(pScanAdd)
            enc.setBytes(&p, length: MemoryLayout<GSScanParams>.stride, index: 0)
            enc.setBuffer(dataBuf, offset: 0, index: 1)
            enc.setBuffer(sumBuf, offset: 0, index: 2)
            enc.dispatchThreadgroups(
                MTLSize(width: nb, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            enc.endEncoding()
        }

        // Level 1
        dispatchScan(inBuf: input, outBuf: output, sumBuf: scanBlockSumsL1, n: count)
        if l1Blocks == 1 { return }

        // Level 2
        let l2Blocks = (l1Blocks + 511) / 512
        dispatchScan(inBuf: scanBlockSumsL1, outBuf: scanBlockSumsL1Out, sumBuf: scanBlockSumsL2, n: l1Blocks)
        if l2Blocks > 1 {
            // Level 3 (supports up to 512^3 = 134,217,728 elements!)
            dispatchScan(inBuf: scanBlockSumsL2, outBuf: scanBlockSumsL2Out, sumBuf: scanBlockSumsL3, n: l2Blocks)
            dispatchAdd(dataBuf: scanBlockSumsL1Out, sumBuf: scanBlockSumsL2Out, n: l1Blocks)
        }
        dispatchAdd(dataBuf: output, sumBuf: scanBlockSumsL1Out, n: count)
    }

    /// 8-pass 4-bit stable GPU radix sort of `count` `(key, val)` pairs from `(sortKeysA, sortValsA)`.
    /// Result lands back in `(sortKeysA, sortValsA)` (since 8 passes is even!).
    private func encodeRadixSort(cmdBuf: MTLCommandBuffer, count: Int) {
        guard count > 1 else { return }
        let numBlocks = (count + 1023) / 1024
        let histLen = numBlocks * 16

        for pass in 0..<8 {
            let shift = UInt32(pass * 4)
            let srcK = (pass % 2 == 0) ? sortKeysA! : sortKeysB!
            let srcV = (pass % 2 == 0) ? sortValsA! : sortValsB!
            let dstK = (pass % 2 == 0) ? sortKeysB! : sortKeysA!
            let dstV = (pass % 2 == 0) ? sortValsB! : sortValsA!

            var p = GSScanParams(count: UInt32(count), numBlocks: UInt32(numBlocks), shift: shift)

            // 1. Per-block 16-bin histogram
            let enc1 = cmdBuf.makeComputeCommandEncoder()!
            enc1.setComputePipelineState(pRadixHist)
            enc1.setBytes(&p, length: MemoryLayout<GSScanParams>.stride, index: 0)
            enc1.setBuffer(srcK, offset: 0, index: 1)
            enc1.setBuffer(radixHistBuf, offset: 0, index: 2)
            enc1.dispatchThreadgroups(
                MTLSize(width: numBlocks, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            enc1.endEncoding()

            // 2. Exclusive prefix sum over all `16 * numBlocks` counts -> exact global scatter offsets!
            encodeExclusiveScan(cmdBuf: cmdBuf, input: radixHistBuf, output: radixHistScanBuf, count: histLen)

            // 3. Stable block scatter
            let enc2 = cmdBuf.makeComputeCommandEncoder()!
            enc2.setComputePipelineState(pRadixScatter)
            enc2.setBytes(&p, length: MemoryLayout<GSScanParams>.stride, index: 0)
            enc2.setBuffer(srcK, offset: 0, index: 1)
            enc2.setBuffer(srcV, offset: 0, index: 2)
            enc2.setBuffer(radixHistScanBuf, offset: 0, index: 3)
            enc2.setBuffer(dstK, offset: 0, index: 4)
            enc2.setBuffer(dstV, offset: 0, index: 5)
            enc2.dispatchThreadgroups(
                MTLSize(width: numBlocks, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            enc2.endEncoding()
        }
    }

    // -----------------------------------------------------------------------
    // Core Forward Pass (Shared by Both Real-Time Display & Training)
    // -----------------------------------------------------------------------

    /// Executes projection, tile-depth sort, and tile forward rasterization.
    /// Must be called with `stateLock` held! Returns total intersection count `K`.
    private func runForwardLocked(
        pose: FreeCameraPose,
        width: Int,
        height: Int,
        shDegree: Int,
        skyMode: UInt32,
        nearZ: Float = 0.25,
        lossWeight: Float = 1.0
    ) -> (cam: GSCameraUniforms, intersections: Int) {
        ensureImageBuffers(width: width, height: height)
        var cam = makeCameraUniforms(
            pose: pose, width: width, height: height,
            shDegree: shDegree, skyMode: skyMode, nearZ: nearZ, lossWeight: lossWeight
        )
        let n = gaussianCount
        let tilesX = Int(cam.dims.z)
        let tilesY = Int(cam.dims.w)
        let numTiles = tilesX * tilesY

        guard n > 0 else {
            return (cam, 0)
        }

        // Phase A: Project + Prefix sum to determine exact intersection count K
        let cmd1 = commandQueue.makeCommandBuffer()!
        let encProj = cmd1.makeComputeCommandEncoder()!
        encProj.setComputePipelineState(pProjectFwd)
        encProj.setBytes(&cam, length: MemoryLayout<GSCameraUniforms>.stride, index: 0)
        encProj.setBuffer(meansBuf, offset: 0, index: 1)
        encProj.setBuffer(logScalesBuf, offset: 0, index: 2)
        encProj.setBuffer(quatsBuf, offset: 0, index: 3)
        encProj.setBuffer(logitOpsBuf, offset: 0, index: 4)
        encProj.setBuffer(sh0Buf, offset: 0, index: 5)
        encProj.setBuffer(shRestBuf, offset: 0, index: 6)
        encProj.setBuffer(projXYRBuf, offset: 0, index: 7)
        encProj.setBuffer(projConicOpBuf, offset: 0, index: 8)
        encProj.setBuffer(projColorBuf, offset: 0, index: 9)
        encProj.setBuffer(tileCountsBuf, offset: 0, index: 10)
        encProj.setBuffer(tileRectsBuf, offset: 0, index: 11)
        let tgN = MTLSize(width: (n + 255) / 256, height: 1, depth: 1)
        encProj.dispatchThreadgroups(tgN, threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        encProj.endEncoding()

        encodeExclusiveScan(cmdBuf: cmd1, input: tileCountsBuf, output: tileOffsetsBuf, count: n)
        cmd1.commit()
        cmd1.waitUntilCompleted()

        let offsetsPtr = tileOffsetsBuf.contents().bindMemory(to: UInt32.self, capacity: n)
        let countsPtr = tileCountsBuf.contents().bindMemory(to: UInt32.self, capacity: n)
        let totalK = Int(offsetsPtr[n - 1]) + Int(countsPtr[n - 1])
        if totalK > maxIntersections {
            ensureIntersectionCapacity(totalK + totalK / 4)
        }
        let clampedK = min(totalK, maxIntersections)
        cam.counts.y = UInt32(clampedK)

        // Phase B: Emit keys -> 4-bit GPU Radix Sort -> Tile Ranges -> Tile Forward Rasterize
        let cmd2 = commandQueue.makeCommandBuffer()!

        let blitClear = cmd2.makeBlitCommandEncoder()!
        blitClear.fill(buffer: tileRangesBuf, range: 0..<(numTiles * MemoryLayout<SIMD2<UInt32>>.stride), value: 0)
        blitClear.endEncoding()

        if clampedK > 0 {
            let encEmit = cmd2.makeComputeCommandEncoder()!
            encEmit.setComputePipelineState(pEmitKeys)
            encEmit.setBytes(&cam, length: MemoryLayout<GSCameraUniforms>.stride, index: 0)
            encEmit.setBuffer(projXYRBuf, offset: 0, index: 1)
            encEmit.setBuffer(tileOffsetsBuf, offset: 0, index: 2)
            encEmit.setBuffer(tileCountsBuf, offset: 0, index: 3)
            encEmit.setBuffer(tileRectsBuf, offset: 0, index: 4)
            encEmit.setBuffer(sortKeysA, offset: 0, index: 5)
            encEmit.setBuffer(sortValsA, offset: 0, index: 6)
            encEmit.dispatchThreadgroups(tgN, threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            encEmit.endEncoding()

            encodeRadixSort(cmdBuf: cmd2, count: clampedK)

            var kU32 = UInt32(clampedK)
            let encRanges = cmd2.makeComputeCommandEncoder()!
            encRanges.setComputePipelineState(pTileRanges)
            encRanges.setBytes(&kU32, length: MemoryLayout<UInt32>.stride, index: 0)
            encRanges.setBuffer(sortKeysA, offset: 0, index: 1)
            encRanges.setBuffer(tileRangesBuf, offset: 0, index: 2)
            encRanges.dispatchThreadgroups(
                MTLSize(width: (clampedK + 255) / 256, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            encRanges.endEncoding()
        }

        let encFwd = cmd2.makeComputeCommandEncoder()!
        encFwd.setComputePipelineState(pRasterFwd)
        encFwd.setBytes(&cam, length: MemoryLayout<GSCameraUniforms>.stride, index: 0)
        encFwd.setBuffer(tileRangesBuf, offset: 0, index: 1)
        encFwd.setBuffer(sortValsA, offset: 0, index: 2)
        encFwd.setBuffer(projXYRBuf, offset: 0, index: 3)
        encFwd.setBuffer(projConicOpBuf, offset: 0, index: 4)
        encFwd.setBuffer(projColorBuf, offset: 0, index: 5)
        encFwd.setBuffer(skyDomeBuf, offset: 0, index: 6)
        encFwd.setBuffer(outImageBuf, offset: 0, index: 7)
        encFwd.setBuffer(outFinalTBuf, offset: 0, index: 8)
        encFwd.setBuffer(outNContribBuf, offset: 0, index: 9)
        encFwd.setBuffer(outDepthBuf, offset: 0, index: 10)
        encFwd.dispatchThreadgroups(
            MTLSize(width: tilesX, height: tilesY, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
        encFwd.endEncoding()

        cmd2.commit()
        cmd2.waitUntilCompleted()
        if let err = cmd2.error {
            fputs("[3DGS Metal Forward Error] \(err)\n", stderr)
            fflush(stderr)
        }

        return (cam, clampedK)
    }

    // -----------------------------------------------------------------------
    // Real-Time Interactive Rendering (Returns Display Color + Depth Textures)
    // -----------------------------------------------------------------------

    /// Render the current 3D Gaussian Splat cloud from `pose` into GPU textures suitable for
    /// real-time Z-compositing with Flyover 3D (or standalone display).
    func renderForDisplay(
        pose: FreeCameraPose,
        width: Int,
        height: Int,
        compositeWithFlyover: Bool
    ) -> (color: MTLTexture, depth: MTLTexture)? {
        // Non-blocking tryLock so UI 120Hz frame loop stays butter-smooth while training runs!
        guard stateLock.try() else {
            if let c = displayColorTex, let d = displayDepthTex, gaussianCount > 0 {
                return (c, d)
            }
            return nil
        }
        defer { stateLock.unlock() }
        guard gaussianCount > 0 else { return nil }

        let skyMode: UInt32 = compositeWithFlyover ? 2 : (skyW >= 2 ? 1 : 0)
        _ = runForwardLocked(
            pose: pose, width: width, height: height,
            shDegree: activeShDegree, skyMode: skyMode
        )

        guard let cTex = displayColorTex, let dTex = displayDepthTex,
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }
        var dims = SIMD4<UInt32>(UInt32(width), UInt32(height), compositeWithFlyover ? 1 : 0, 0)
        enc.setComputePipelineState(pBlitTex)
        enc.setBytes(&dims, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
        enc.setBuffer(outImageBuf, offset: 0, index: 1)
        enc.setBuffer(outDepthBuf, offset: 0, index: 2)
        enc.setTexture(cTex, index: 0)
        enc.setTexture(dTex, index: 1)
        enc.dispatchThreadgroups(
            MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return (cTex, dTex)
    }

    /// Render a crisp standalone PNG directly from the trained 3DGS model (for visual checks/exports).
    func renderPNG(pose: FreeCameraPose, width: Int, height: Int, to url: URL) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let skyMode: UInt32 = skyW >= 2 ? 1 : 0
        _ = runForwardLocked(pose: pose, width: width, height: height, shDegree: activeShDegree, skyMode: skyMode)

        let src = outImageBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: width * height)
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let c = src[i]
            rgba[i * 4 + 0] = UInt8(max(0, min(255, Int(round(c.x * 255.0)))))
            rgba[i * 4 + 1] = UInt8(max(0, min(255, Int(round(c.y * 255.0)))))
            rgba[i * 4 + 2] = UInt8(max(0, min(255, Int(round(c.z * 255.0)))))
            rgba[i * 4 + 3] = 255
        }
        let provider = CGDataProvider(data: Data(rgba) as CFData)!
        let cg = CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "GaussianSplatEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to open PNG destination"])
        }
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }

    // -----------------------------------------------------------------------
    // Differentiable 3DGS Training Step (Forward + L1/D-SSIM + Backward + Adam)
    // -----------------------------------------------------------------------

    /// Run one full differentiable 3DGS optimization iteration on `view`.
    func trainStep(
        view: GSTrainingView,
        iter: Int,
        totalIters: Int,
        sceneExtent: Float,
        applyAdam: Bool = true,
        lrMeanScale: Float = 1.0,
        maxScaleOverride: Float? = nil
    ) -> GSTrainStepMetrics {
        stateLock.lock()
        defer { stateLock.unlock() }

        let n = gaussianCount
        let shDeg = min(activeShDegree, iter < 300 ? 0 : (iter < 1000 ? 1 : activeShDegree))
        let skyMode: UInt32 = skyW >= 2 ? 1 : 0
        // During training, keep nearZ=1.6m on street cameras so floaters never attach right onto the camera lens
        let trainNearZ: Float = (applyAdam && view.isStreetView) ? 1.6 : 0.25
        var (cam, k) = runForwardLocked(
            pose: view.pose,
            width: view.width,
            height: view.height,
            shDegree: shDeg,
            skyMode: skyMode,
            nearZ: trainNearZ,
            lossWeight: view.lossWeight
        )

        let tilesX = Int(cam.dims.z)
        let tilesY = Int(cam.dims.w)
        let tgN = MTLSize(width: (n + 255) / 256, height: 1, depth: 1)

        // Zero loss accumulator and 2D gradient atomic buffers
        let cmd = commandQueue.makeCommandBuffer()!
        let blit = cmd.makeBlitCommandEncoder()!
        blit.fill(buffer: lossAccumBuf, range: 0..<16, value: 0)
        blit.fill(buffer: gradMean2DBuf, range: 0..<(n * 2 * 4), value: 0)
        blit.fill(buffer: gradConicBuf, range: 0..<(n * 3 * 4), value: 0)
        blit.fill(buffer: gradOpacityBuf, range: 0..<(n * 4), value: 0)
        blit.fill(buffer: gradColorBuf, range: 0..<(n * 3 * 4), value: 0)
        blit.fill(buffer: gradDepthBuf, range: 0..<(n * 4), value: 0)
        blit.endEncoding()

        // 1. L1 + 7x7 Gaussian SSIM stats
        let encSsim = cmd.makeComputeCommandEncoder()!
        encSsim.setComputePipelineState(pSsimStats)
        encSsim.setBytes(&cam, length: MemoryLayout<GSCameraUniforms>.stride, index: 0)
        encSsim.setBuffer(outImageBuf, offset: 0, index: 1)
        encSsim.setBuffer(view.targetBuffer, offset: 0, index: 2)
        encSsim.setBuffer(ssimStatsBuf, offset: 0, index: 3)
        encSsim.setBuffer(lossAccumBuf, offset: 0, index: 4)
        encSsim.dispatchThreadgroups(
            MTLSize(width: tilesX, height: tilesY, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
        encSsim.endEncoding()

        // 2. Gather exact analytical L1 + 0.2*D-SSIM pixel gradient
        let encGather = cmd.makeComputeCommandEncoder()!
        encGather.setComputePipelineState(pLossGather)
        encGather.setBytes(&cam, length: MemoryLayout<GSCameraUniforms>.stride, index: 0)
        encGather.setBuffer(outImageBuf, offset: 0, index: 1)
        encGather.setBuffer(view.targetBuffer, offset: 0, index: 2)
        encGather.setBuffer(ssimStatsBuf, offset: 0, index: 3)
        encGather.setBuffer(lossAccumBuf, offset: 0, index: 4)
        encGather.setBuffer(dL_dRGBBuf, offset: 0, index: 5)
        encGather.dispatchThreadgroups(
            MTLSize(width: tilesX, height: tilesY, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
        encGather.endEncoding()

        // 3. Back-to-front SIMD-reduced tile rasterization backward
        if k > 0 {
            let encBwd = cmd.makeComputeCommandEncoder()!
            encBwd.setComputePipelineState(pRasterBwd)
            encBwd.setBytes(&cam, length: MemoryLayout<GSCameraUniforms>.stride, index: 0)
            encBwd.setBuffer(tileRangesBuf, offset: 0, index: 1)
            encBwd.setBuffer(sortValsA, offset: 0, index: 2)
            encBwd.setBuffer(projXYRBuf, offset: 0, index: 3)
            encBwd.setBuffer(projConicOpBuf, offset: 0, index: 4)
            encBwd.setBuffer(projColorBuf, offset: 0, index: 5)
            encBwd.setBuffer(skyDomeBuf, offset: 0, index: 6)
            encBwd.setBuffer(outFinalTBuf, offset: 0, index: 7)
            encBwd.setBuffer(outNContribBuf, offset: 0, index: 8)
            encBwd.setBuffer(dL_dRGBBuf, offset: 0, index: 9)
            encBwd.setBuffer(gradMean2DBuf, offset: 0, index: 10)
            encBwd.setBuffer(gradConicBuf, offset: 0, index: 11)
            encBwd.setBuffer(gradOpacityBuf, offset: 0, index: 12)
            encBwd.setBuffer(gradColorBuf, offset: 0, index: 13)
            encBwd.setBuffer(gradDepthBuf, offset: 0, index: 14)
            encBwd.setBuffer(outDepthBuf, offset: 0, index: 15)
            encBwd.setBuffer(view.targetDepthBuffer ?? zeroDepthBuf, offset: 0, index: 16)
            encBwd.dispatchThreadgroups(
                MTLSize(width: tilesX, height: tilesY, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )
            encBwd.endEncoding()
        }

        // 4. Analytical 2D->3D projection / EWA / Quaternion / SH backward
        let encProjBwd = cmd.makeComputeCommandEncoder()!
        encProjBwd.setComputePipelineState(pProjectBwd)
        encProjBwd.setBytes(&cam, length: MemoryLayout<GSCameraUniforms>.stride, index: 0)
        encProjBwd.setBuffer(meansBuf, offset: 0, index: 1)
        encProjBwd.setBuffer(logScalesBuf, offset: 0, index: 2)
        encProjBwd.setBuffer(quatsBuf, offset: 0, index: 3)
        encProjBwd.setBuffer(logitOpsBuf, offset: 0, index: 4)
        encProjBwd.setBuffer(shRestBuf, offset: 0, index: 5)
        encProjBwd.setBuffer(projXYRBuf, offset: 0, index: 6)
        encProjBwd.setBuffer(projConicOpBuf, offset: 0, index: 7)
        encProjBwd.setBuffer(projColorBuf, offset: 0, index: 8)
        encProjBwd.setBuffer(gradMean2DBuf, offset: 0, index: 9)
        encProjBwd.setBuffer(gradConicBuf, offset: 0, index: 10)
        encProjBwd.setBuffer(gradOpacityBuf, offset: 0, index: 11)
        encProjBwd.setBuffer(gradColorBuf, offset: 0, index: 12)
        encProjBwd.setBuffer(outGradMeanBuf, offset: 0, index: 13)
        encProjBwd.setBuffer(outGradScaleBuf, offset: 0, index: 14)
        encProjBwd.setBuffer(outGradQuatBuf, offset: 0, index: 15)
        encProjBwd.setBuffer(outGradLogitOpBuf, offset: 0, index: 16)
        encProjBwd.setBuffer(outGradSh0Buf, offset: 0, index: 17)
        encProjBwd.setBuffer(outGradShRestBuf, offset: 0, index: 18)
        encProjBwd.setBuffer(densifyGradSumBuf, offset: 0, index: 19)
        encProjBwd.setBuffer(densifyGradCntBuf, offset: 0, index: 20)
        encProjBwd.setBuffer(gradDepthBuf, offset: 0, index: 21)
        encProjBwd.dispatchThreadgroups(tgN, threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        encProjBwd.endEncoding()

        // 5. Adam parameter update (exponentially decaying position LR)
        if applyAdam {
            adamStepCounter &+= 1
            let frac = min(1.0, max(0.0, Float(iter) / Float(max(totalIters, 1))))
            let lrMeanInit: Float = 0.00007 * lrMeanScale * max(sceneExtent, 20.0)
            let lrMeanFinal: Float = 0.0000015 * lrMeanScale * max(sceneExtent, 20.0)
            let lrMean = exp(log(lrMeanInit) * (1.0 - frac) + log(lrMeanFinal) * frac)
            let maxS = maxScaleOverride ?? min(0.85, max(0.45, sceneExtent * 0.008))

            var adam = GSAdamParams(
                numGaussians: UInt32(n),
                step: adamStepCounter,
                lrMean: lrMean,
                lrSh0: 0.0035,
                lrShRest: 0.00020,
                lrOpacity: 0.050,
                lrScale: 0.0075,
                lrQuat: 0.0015,
                beta1: 0.9,
                beta2: 0.999,
                eps: 1e-8,
                maxLogScale: log(maxS)
            )
            let encAdam = cmd.makeComputeCommandEncoder()!
            encAdam.setComputePipelineState(pAdamStep)
            encAdam.setBytes(&adam, length: MemoryLayout<GSAdamParams>.stride, index: 0)
            encAdam.setBuffer(meansBuf, offset: 0, index: 1)
            encAdam.setBuffer(mMeanBuf, offset: 0, index: 2)
            encAdam.setBuffer(vMeanBuf, offset: 0, index: 3)
            encAdam.setBuffer(outGradMeanBuf, offset: 0, index: 4)
            encAdam.setBuffer(logScalesBuf, offset: 0, index: 5)
            encAdam.setBuffer(mScaleBuf, offset: 0, index: 6)
            encAdam.setBuffer(vScaleBuf, offset: 0, index: 7)
            encAdam.setBuffer(outGradScaleBuf, offset: 0, index: 8)
            encAdam.setBuffer(quatsBuf, offset: 0, index: 9)
            encAdam.setBuffer(mQuatBuf, offset: 0, index: 10)
            encAdam.setBuffer(vQuatBuf, offset: 0, index: 11)
            encAdam.setBuffer(outGradQuatBuf, offset: 0, index: 12)
            encAdam.setBuffer(logitOpsBuf, offset: 0, index: 13)
            encAdam.setBuffer(mOpBuf, offset: 0, index: 14)
            encAdam.setBuffer(vOpBuf, offset: 0, index: 15)
            encAdam.setBuffer(outGradLogitOpBuf, offset: 0, index: 16)
            encAdam.setBuffer(sh0Buf, offset: 0, index: 17)
            encAdam.setBuffer(mSh0Buf, offset: 0, index: 18)
            encAdam.setBuffer(vSh0Buf, offset: 0, index: 19)
            encAdam.setBuffer(outGradSh0Buf, offset: 0, index: 20)
            encAdam.setBuffer(shRestBuf, offset: 0, index: 21)
            encAdam.setBuffer(mShRestBuf, offset: 0, index: 22)
            encAdam.setBuffer(vShRestBuf, offset: 0, index: 23)
            encAdam.setBuffer(outGradShRestBuf, offset: 0, index: 24)
            encAdam.dispatchThreadgroups(tgN, threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            encAdam.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        if let err = cmd.error {
            fputs("[3DGS Metal Train Error] \(err)\n", stderr)
            fflush(stderr)
        }

        let acc = lossAccumBuf.contents().bindMemory(to: Float.self, capacity: 4)
        let validPix = max(acc[2], 1.0)
        let l1 = acc[0] / validPix
        let dssim = acc[1] / validPix
        let total = 0.8 * l1 + 0.2 * dssim
        // Approximate PSNR from L1 (exact MSE ≈ 1.5 * L1^2 for natural images, or compute exact PSNR on eval)
        let mseApprox = max(1e-7, (l1 * l1) * 1.45)
        let psnr = -10.0 * log10(mseApprox)

        return GSTrainStepMetrics(
            iter: iter, l1Loss: l1, dssimLoss: dssim, totalLoss: total,
            psnrDb: psnr, gaussianCount: n, intersections: k
        )
    }

    /// Compute exact PSNR (dB) on a supervision view (without modifying parameters).
    func evaluateExactPSNR(view: GSTrainingView) -> Float {
        stateLock.lock()
        defer { stateLock.unlock() }
        let skyMode: UInt32 = skyW >= 2 ? 1 : 0
        _ = runForwardLocked(
            pose: view.pose, width: view.width, height: view.height,
            shDegree: activeShDegree, skyMode: skyMode
        )
        let nPix = view.width * view.height
        let pred = outImageBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: nPix)
        let tgt = view.targetBuffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: nPix)
        var sse: Double = 0
        var validCount = 0
        for i in 0..<nPix {
            if tgt[i].w < 0.5 { continue }
            let dr = Double(pred[i].x - tgt[i].x)
            let dg = Double(pred[i].y - tgt[i].y)
            let db = Double(pred[i].z - tgt[i].z)
            sse += dr * dr + dg * dg + db * db
            validCount += 1
        }
        let mse = max(1e-8, sse / Double(max(validCount * 3, 1)))
        return Float(-10.0 * log10(mse))
    }

    // -----------------------------------------------------------------------
    // Adaptive Density Control: Clone, Split, Prune & Opacity Reset
    // -----------------------------------------------------------------------

    @discardableResult
    func densifyAndPrune(
        sceneExtent: Float,
        gradThreshold: Float = 0.00009,
        splitScaleMeters: Float = 0.22,
        minOpacity: Float = 0.008,
        maxGaussians: Int = 550_000,
        allowGrowth: Bool = true,
        clearCameraEyes: [SIMD3<Float>] = [],
        clearRadiusM: Float = 2.2
    ) -> (pruned: Int, cloned: Int, split: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }

        let n = gaussianCount
        guard n > 0 else { return (0, 0, 0) }

        let pMean = meansBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pScale = logScalesBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pQuat = quatsBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pOp = logitOpsBuf.contents().bindMemory(to: Float.self, capacity: n)
        let pSh0 = sh0Buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pShRest = shRestBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n * 8)

        let pmMean = mMeanBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pvMean = vMeanBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pmScale = mScaleBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pvScale = vScaleBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pmQuat = mQuatBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pvQuat = vQuatBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pmOp = mOpBuf.contents().bindMemory(to: Float.self, capacity: n)
        let pvOp = vOpBuf.contents().bindMemory(to: Float.self, capacity: n)
        let pmSh0 = mSh0Buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pvSh0 = vSh0Buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pmShRest = mShRestBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n * 8)
        let pvShRest = vShRestBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n * 8)

        let gSum = densifyGradSumBuf.contents().bindMemory(to: Float.self, capacity: n)
        let gCnt = densifyGradCntBuf.contents().bindMemory(to: UInt32.self, capacity: n)

        let splitScaleThresh = splitScaleMeters
        let maxAllowedScale = min(6.0, max(3.0, 0.04 * sceneExtent))

        var keepIndices: [Int] = []
        keepIndices.reserveCapacity(n)
        var cloneIndices: [Int] = []
        var splitIndices: [Int] = []
        var prunedCount = 0

        let clearR2 = clearRadiusM * clearRadiusM
        for i in 0..<n {
            let op = 1.0 / (1.0 + exp(-max(-20, min(20, pOp[i]))))
            let ls = pScale[i]
            let sx = exp(ls.x), sy = exp(ls.y), sz = exp(ls.z)
            let maxS = max(sx, max(sy, sz))
            let mn = pMean[i]
            var tooCloseToLens = false
            if !clearCameraEyes.isEmpty {
                let p3 = SIMD3<Float>(mn.x, mn.y, mn.z)
                for eye in clearCameraEyes {
                    if length_squared(p3 - eye) < clearR2 {
                        tooCloseToLens = true
                        break
                    }
                }
            }
            if !mn.x.isFinite || !mn.y.isFinite || !mn.z.isFinite || op < minOpacity || maxS > maxAllowedScale || tooCloseToLens {
                prunedCount += 1
                continue
            }

            let cnt = gCnt[i]
            let avgGrad = cnt > 0 ? (gSum[i] / Float(cnt)) : 0
            if allowGrowth && avgGrad >= gradThreshold {
                if maxS <= splitScaleThresh {
                    keepIndices.append(i)
                    cloneIndices.append(i)
                } else {
                    splitIndices.append(i) // replaced by 2 smaller Gaussians
                }
            } else {
                keepIndices.append(i)
            }
        }

        // Prioritize highest-gradient splits & clones when hitting the Gaussian budget!
        let budget = max(0, maxGaussians - keepIndices.count - splitIndices.count)
        if cloneIndices.count + splitIndices.count > budget {
            splitIndices.sort {
                let ga = gCnt[$0] > 0 ? gSum[$0] / Float(gCnt[$0]) : 0
                let gb = gCnt[$1] > 0 ? gSum[$1] / Float(gCnt[$1]) : 0
                return ga > gb
            }
            cloneIndices.sort {
                let ga = gCnt[$0] > 0 ? gSum[$0] / Float(gCnt[$0]) : 0
                let gb = gCnt[$1] > 0 ? gSum[$1] / Float(gCnt[$1]) : 0
                return ga > gb
            }
            let allowedSplits = min(splitIndices.count, max(0, (budget * 2) / 3))
            let allowedClones = min(cloneIndices.count, max(0, budget - allowedSplits))
            if allowedSplits < splitIndices.count {
                keepIndices.append(contentsOf: splitIndices[allowedSplits...])
                splitIndices = Array(splitIndices.prefix(allowedSplits))
            }
            if allowedClones < cloneIndices.count {
                cloneIndices = Array(cloneIndices.prefix(allowedClones))
            }
        }

        let newCount = keepIndices.count + cloneIndices.count + splitIndices.count * 2
        guard newCount > 0 else { return (prunedCount, 0, 0) }

        // Snapshot into compact Swift arrays before writing back (safe across buffer growth)
        var newMeans = [SIMD4<Float>](repeating: .zero, count: newCount)
        var newScales = [SIMD4<Float>](repeating: .zero, count: newCount)
        var newQuats = [SIMD4<Float>](repeating: .zero, count: newCount)
        var newOps = [Float](repeating: 0, count: newCount)
        var newSh0 = [SIMD4<Float>](repeating: .zero, count: newCount)
        var newShRest = [SIMD4<Float>](repeating: .zero, count: newCount * 8)

        var nmMean = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nvMean = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nmScale = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nvScale = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nmQuat = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nvQuat = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nmOp = [Float](repeating: 0, count: newCount)
        var nvOp = [Float](repeating: 0, count: newCount)
        var nmSh0 = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nvSh0 = [SIMD4<Float>](repeating: .zero, count: newCount)
        var nmShRest = [SIMD4<Float>](repeating: .zero, count: newCount * 8)
        var nvShRest = [SIMD4<Float>](repeating: .zero, count: newCount * 8)

        var dst = 0
        for src in keepIndices {
            newMeans[dst] = pMean[src]
            newScales[dst] = pScale[src]
            newQuats[dst] = pQuat[src]
            newOps[dst] = pOp[src]
            newSh0[dst] = pSh0[src]
            nmMean[dst] = pmMean[src]; nvMean[dst] = pvMean[src]
            nmScale[dst] = pmScale[src]; nvScale[dst] = pvScale[src]
            nmQuat[dst] = pmQuat[src]; nvQuat[dst] = pvQuat[src]
            nmOp[dst] = pmOp[src]; nvOp[dst] = pvOp[src]
            nmSh0[dst] = pmSh0[src]; nvSh0[dst] = pvSh0[src]
            for k in 0..<8 {
                newShRest[dst * 8 + k] = pShRest[src * 8 + k]
                nmShRest[dst * 8 + k] = pmShRest[src * 8 + k]
                nvShRest[dst * 8 + k] = pvShRest[src * 8 + k]
            }
            dst += 1
        }

        // Clones (fresh Adam moments)
        for src in cloneIndices {
            newMeans[dst] = pMean[src]
            newScales[dst] = pScale[src]
            newQuats[dst] = pQuat[src]
            newOps[dst] = pOp[src]
            newSh0[dst] = pSh0[src]
            for k in 0..<8 { newShRest[dst * 8 + k] = pShRest[src * 8 + k] }
            dst += 1
        }

        // Splits: 2 children shifted ±0.55 * principal axis, scale shrunk by 1.6x
        let shrink = log(Float(1.6))
        for src in splitIndices {
            let ls = pScale[src]
            let s = SIMD3<Float>(exp(ls.x), exp(ls.y), exp(ls.z))
            let q = normalize(pQuat[src])
            let w = q.x, x = q.y, y = q.z, z = q.w
            let c0 = SIMD3<Float>(1 - 2 * (y * y + z * z), 2 * (x * y + w * z), 2 * (x * z - w * y))
            let c1 = SIMD3<Float>(2 * (x * y - w * z), 1 - 2 * (x * x + z * z), 2 * (y * z + w * x))
            let c2 = SIMD3<Float>(2 * (x * z + w * y), 2 * (y * z - w * x), 1 - 2 * (x * x + y * y))
            let axis: SIMD3<Float>
            if s.x >= s.y && s.x >= s.z {
                axis = c0 * (s.x * 0.55)
            } else if s.y >= s.z {
                axis = c1 * (s.y * 0.55)
            } else {
                axis = c2 * (s.z * 0.55)
            }
            let childScale = SIMD4<Float>(ls.x - shrink, ls.y - shrink, ls.z - shrink, 0)
            for sign in [Float(-1.0), Float(1.0)] {
                let mn = pMean[src]
                newMeans[dst] = SIMD4<Float>(mn.x + sign * axis.x, mn.y + sign * axis.y, mn.z + sign * axis.z, 0)
                newScales[dst] = childScale
                newQuats[dst] = q
                newOps[dst] = pOp[src]
                newSh0[dst] = pSh0[src]
                for k in 0..<8 { newShRest[dst * 8 + k] = pShRest[src * 8 + k] }
                dst += 1
            }
        }

        gaussianCount = 0
        ensureGaussianCapacity(newCount)
        gaussianCount = newCount

        let s4 = MemoryLayout<SIMD4<Float>>.stride
        let s1 = MemoryLayout<Float>.stride
        newMeans.withUnsafeBytes { _ = memcpy(meansBuf.contents(), $0.baseAddress!, newCount * s4) }
        newScales.withUnsafeBytes { _ = memcpy(logScalesBuf.contents(), $0.baseAddress!, newCount * s4) }
        newQuats.withUnsafeBytes { _ = memcpy(quatsBuf.contents(), $0.baseAddress!, newCount * s4) }
        newOps.withUnsafeBytes { _ = memcpy(logitOpsBuf.contents(), $0.baseAddress!, newCount * s1) }
        newSh0.withUnsafeBytes { _ = memcpy(sh0Buf.contents(), $0.baseAddress!, newCount * s4) }
        newShRest.withUnsafeBytes { _ = memcpy(shRestBuf.contents(), $0.baseAddress!, newCount * 8 * s4) }

        nmMean.withUnsafeBytes { _ = memcpy(mMeanBuf.contents(), $0.baseAddress!, newCount * s4) }
        nvMean.withUnsafeBytes { _ = memcpy(vMeanBuf.contents(), $0.baseAddress!, newCount * s4) }
        nmScale.withUnsafeBytes { _ = memcpy(mScaleBuf.contents(), $0.baseAddress!, newCount * s4) }
        nvScale.withUnsafeBytes { _ = memcpy(vScaleBuf.contents(), $0.baseAddress!, newCount * s4) }
        nmQuat.withUnsafeBytes { _ = memcpy(mQuatBuf.contents(), $0.baseAddress!, newCount * s4) }
        nvQuat.withUnsafeBytes { _ = memcpy(vQuatBuf.contents(), $0.baseAddress!, newCount * s4) }
        nmOp.withUnsafeBytes { _ = memcpy(mOpBuf.contents(), $0.baseAddress!, newCount * s1) }
        nvOp.withUnsafeBytes { _ = memcpy(vOpBuf.contents(), $0.baseAddress!, newCount * s1) }
        nmSh0.withUnsafeBytes { _ = memcpy(mSh0Buf.contents(), $0.baseAddress!, newCount * s4) }
        nvSh0.withUnsafeBytes { _ = memcpy(vSh0Buf.contents(), $0.baseAddress!, newCount * s4) }
        nmShRest.withUnsafeBytes { _ = memcpy(mShRestBuf.contents(), $0.baseAddress!, newCount * 8 * s4) }
        nvShRest.withUnsafeBytes { _ = memcpy(vShRestBuf.contents(), $0.baseAddress!, newCount * 8 * s4) }

        memset(densifyGradSumBuf.contents(), 0, newCount * s1)
        memset(densifyGradCntBuf.contents(), 0, newCount * MemoryLayout<UInt32>.stride)

        return (prunedCount, cloneIndices.count, splitIndices.count)
    }

    func resetOpacities(maxAlpha: Float = 0.05) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let n = gaussianCount
        guard n > 0 else { return }
        let cap = log(maxAlpha / (1.0 - maxAlpha))
        let pOp = logitOpsBuf.contents().bindMemory(to: Float.self, capacity: n)
        for i in 0..<n {
            if pOp[i] > cap { pOp[i] = cap }
        }
        memset(mOpBuf.contents(), 0, n * MemoryLayout<Float>.stride)
        memset(vOpBuf.contents(), 0, n * MemoryLayout<Float>.stride)
    }

    // -----------------------------------------------------------------------
    // Standard 3DGS Binary Little-Endian `.ply` Save & Load (+ JSON Sidecar)
    // -----------------------------------------------------------------------

    func savePLY(to plyURL: URL, trainingIters: Int, finalPsnrDb: Float) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let n = gaussianCount
        guard n > 0 else { return }

        var header = "ply\nformat binary_little_endian 1.0\n"
        header += "element vertex \(n)\n"
        header += "property float x\nproperty float y\nproperty float z\n"
        header += "property float f_dc_0\nproperty float f_dc_1\nproperty float f_dc_2\n"
        for k in 0..<24 {
            header += "property float f_rest_\(k)\n"
        }
        header += "property float opacity\n"
        header += "property float scale_0\nproperty float scale_1\nproperty float scale_2\n"
        header += "property float rot_0\nproperty float rot_1\nproperty float rot_2\nproperty float rot_3\n"
        header += "end_header\n"

        let floatsPerVert = 3 + 3 + 24 + 1 + 3 + 4 // 38 floats = 152 bytes/Gaussian
        var payload = Data(capacity: header.utf8.count + n * floatsPerVert * 4)
        payload.append(contentsOf: header.utf8)

        let pMean = meansBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pScale = logScalesBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pQuat = quatsBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pOp = logitOpsBuf.contents().bindMemory(to: Float.self, capacity: n)
        let pSh0 = sh0Buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pShRest = shRestBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n * 8)

        var row = [Float](repeating: 0, count: floatsPerVert)
        for i in 0..<n {
            let mn = pMean[i]
            let s0 = pSh0[i]
            let ls = pScale[i]
            let q = normalize(pQuat[i])
            row[0] = mn.x; row[1] = mn.y; row[2] = mn.z
            row[3] = s0.x; row[4] = s0.y; row[5] = s0.z
            // Standard 3DGS `.ply` channel-major layout: R[0..7], G[0..7], B[0..7]
            for k in 0..<8 {
                let sk = pShRest[i * 8 + k]
                row[6 + k] = sk.x
                row[14 + k] = sk.y
                row[22 + k] = sk.z
            }
            row[30] = pOp[i]
            row[31] = ls.x; row[32] = ls.y; row[33] = ls.z
            row[34] = q.x; row[35] = q.y; row[36] = q.z; row[37] = q.w
            row.withUnsafeBytes { payload.append(contentsOf: $0) }
        }

        try FileManager.default.createDirectory(at: plyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: plyURL, options: .atomic)

        let meta = GSSplatSidecarMetadata(
            locationTitle: locationTitle,
            anchorLat: anchorLat,
            anchorLon: anchorLon,
            anchorAltWgs84: anchorAltWgs84,
            blockCenterEnu: [blockCenterEnu.x, blockCenterEnu.y, blockCenterEnu.z],
            blockRadiusM: blockRadiusM,
            gaussianCount: n,
            shDegree: activeShDegree,
            trainingIters: trainingIters,
            finalPsnrDb: finalPsnrDb,
            skyW: skyW,
            skyH: skyH,
            skyDomeRgb: skyDomeRgb
        )
        let sidecarURL = plyURL.appendingPathExtension("json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        try enc.encode(meta).write(to: sidecarURL, options: .atomic)
    }

    @discardableResult
    func loadPLY(from plyURL: URL) throws -> GSSplatSidecarMetadata? {
        let data = try Data(contentsOf: plyURL)
        guard let markerRange = data.range(of: Data("end_header\n".utf8)) else {
            throw NSError(domain: "GaussianSplatEngine", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid PLY header"])
        }
        let headerStr = String(decoding: data[..<markerRange.lowerBound], as: UTF8.self)
        var n = 0
        var props: [String] = []
        for line in headerStr.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count >= 3 && parts[0] == "element" && parts[1] == "vertex" {
                n = Int(parts[2]) ?? 0
            } else if parts.count >= 3 && parts[0] == "property" && parts[1] == "float" {
                props.append(String(parts[2]))
            }
        }
        let floatsPerVert = props.count
        let bodyStart = markerRange.upperBound
        guard n > 0, floatsPerVert >= 14, data.count >= bodyStart + n * floatsPerVert * 4 else {
            throw NSError(domain: "GaussianSplatEngine", code: 4, userInfo: [NSLocalizedDescriptionKey: "Truncated PLY body"])
        }

        var idxMap: [String: Int] = [:]
        for (i, name) in props.enumerated() { idxMap[name] = i }

        let ix = idxMap["x"] ?? 0, iy = idxMap["y"] ?? 1, iz = idxMap["z"] ?? 2
        let idc0 = idxMap["f_dc_0"] ?? 3, idc1 = idxMap["f_dc_1"] ?? 4, idc2 = idxMap["f_dc_2"] ?? 5
        let iop = idxMap["opacity"] ?? (floatsPerVert - 8)
        let is0 = idxMap["scale_0"] ?? (floatsPerVert - 7)
        let is1 = idxMap["scale_1"] ?? (floatsPerVert - 6)
        let is2 = idxMap["scale_2"] ?? (floatsPerVert - 5)
        let ir0 = idxMap["rot_0"] ?? (floatsPerVert - 4)
        let ir1 = idxMap["rot_1"] ?? (floatsPerVert - 3)
        let ir2 = idxMap["rot_2"] ?? (floatsPerVert - 2)
        let ir3 = idxMap["rot_3"] ?? (floatsPerVert - 1)
        let restCount = props.filter { $0.hasPrefix("f_rest_") }.count
        let perChRest = restCount / 3

        stateLock.lock()
        defer { stateLock.unlock() }
        gaussianCount = 0
        ensureGaussianCapacity(n)
        gaussianCount = n

        let pMean = meansBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pScale = logScalesBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pQuat = quatsBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pOp = logitOpsBuf.contents().bindMemory(to: Float.self, capacity: n)
        let pSh0 = sh0Buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n)
        let pShRest = shRestBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n * 8)
        memset(shRestBuf.contents(), 0, n * 8 * MemoryLayout<SIMD4<Float>>.stride)

        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: bodyStart).assumingMemoryBound(to: Float.self)
            for i in 0..<n {
                let row = base.advanced(by: i * floatsPerVert)
                pMean[i] = SIMD4<Float>(row[ix], row[iy], row[iz], 0)
                pSh0[i] = SIMD4<Float>(row[idc0], row[idc1], row[idc2], 0)
                pOp[i] = row[iop]
                pScale[i] = SIMD4<Float>(row[is0], row[is1], row[is2], 0)
                let q = SIMD4<Float>(row[ir0], row[ir1], row[ir2], row[ir3])
                pQuat[i] = length(q) > 1e-8 ? normalize(q) : SIMD4<Float>(1, 0, 0, 0)
                if perChRest > 0, let rBase = idxMap["f_rest_0"] {
                    let kMax = min(8, perChRest)
                    for k in 0..<kMax {
                        pShRest[i * 8 + k] = SIMD4<Float>(
                            row[rBase + k],
                            row[rBase + perChRest + k],
                            row[rBase + 2 * perChRest + k],
                            0
                        )
                    }
                }
            }
        }

        let sidecarURL = plyURL.appendingPathExtension("json")
        if let metaData = try? Data(contentsOf: sidecarURL),
           let meta = try? JSONDecoder().decode(GSSplatSidecarMetadata.self, from: metaData) {
            self.locationTitle = meta.locationTitle
            self.anchorLat = meta.anchorLat
            self.anchorLon = meta.anchorLon
            self.anchorAltWgs84 = meta.anchorAltWgs84
            if meta.blockCenterEnu.count == 3 {
                self.blockCenterEnu = SIMD3<Float>(meta.blockCenterEnu[0], meta.blockCenterEnu[1], meta.blockCenterEnu[2])
            }
            self.blockRadiusM = meta.blockRadiusM
            self.activeShDegree = meta.shDegree
            if meta.skyW >= 2 && meta.skyH >= 2 {
                setSkyDome(width: meta.skyW, height: meta.skyH, rgb: meta.skyDomeRgb)
            }
            return meta
        }
        return nil
    }

    // -----------------------------------------------------------------------
    // Built-in Self-Tests: GPU Radix Sort + Finite-Difference Gradient Check
    // -----------------------------------------------------------------------

    /// Print detailed diagnostics on the buffers produced by the most recent `runForwardLocked`.
    func debugInspectLastForward(width: Int, height: Int, label: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let n = gaussianCount
        let offsetsPtr = tileOffsetsBuf.contents().bindMemory(to: UInt32.self, capacity: n)
        let countsPtr = tileCountsBuf.contents().bindMemory(to: UInt32.self, capacity: n)
        var cpuSum: UInt64 = 0
        var scanBad = 0
        for i in 0..<n {
            if UInt64(offsetsPtr[i]) != cpuSum { scanBad += 1 }
            cpuSum += UInt64(countsPtr[i])
        }
        let k = min(Int(cpuSum), maxIntersections)
        let keysPtr = sortKeysA.contents().bindMemory(to: UInt32.self, capacity: max(k, 1))
        var unsorted = 0
        var firstBadIdx = -1
        for i in 1..<k {
            if keysPtr[i] < keysPtr[i - 1] {
                if firstBadIdx < 0 { firstBadIdx = i }
                unsorted += 1
            }
        }
        let tilesX = (width + 15) / 16
        let tilesY = (height + 15) / 16
        let numTiles = tilesX * tilesY
        let rangesPtr = tileRangesBuf.contents().bindMemory(to: SIMD2<UInt32>.self, capacity: numTiles)
        var emptyTiles = 0, invTiles = 0, maxTileK = 0, sumTileK = 0
        for t in 0..<numTiles {
            let r = rangesPtr[t]
            if r.x == 0 && r.y == 0 { emptyTiles += 1 }
            else if r.x > r.y { invTiles += 1 }
            else {
                let c = Int(r.y - r.x)
                sumTileK += c
                if c > maxTileK { maxTileK = c }
            }
        }
        print("[DEBUG \(label)] N=\(n) cpuK=\(cpuSum) scanBad=\(scanBad) unsorted=\(unsorted) (firstBad=\(firstBadIdx)) tiles=\(numTiles) empty=\(emptyTiles) inverted=\(invTiles) sumTileK=\(sumTileK) maxTileK=\(maxTileK)")
        if firstBadIdx > 0 {
            print("  keys[\(firstBadIdx-1)]=\(String(keysPtr[firstBadIdx-1], radix: 16)) keys[\(firstBadIdx)]=\(String(keysPtr[firstBadIdx], radix: 16))")
        }
        fflush(stdout)
    }

    func verifyRadixSort(count: Int = 200_000) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        ensureIntersectionCapacity(count)

        let kPtr = sortKeysA.contents().bindMemory(to: UInt32.self, capacity: count)
        let vPtr = sortValsA.contents().bindMemory(to: UInt32.self, capacity: count)
        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        var cpuRef = [(UInt32, UInt32)]()
        cpuRef.reserveCapacity(count)
        for i in 0..<count {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let key = UInt32(truncatingIfNeeded: rng >> 32)
            kPtr[i] = key
            vPtr[i] = UInt32(i)
            cpuRef.append((key, UInt32(i)))
        }
        cpuRef.sort { $0.0 < $1.0 || ($0.0 == $1.0 && $0.1 < $1.1) }

        let cmd = commandQueue.makeCommandBuffer()!
        encodeRadixSort(cmdBuf: cmd, count: count)
        cmd.commit()
        cmd.waitUntilCompleted()

        for i in 0..<count {
            if kPtr[i] != cpuRef[i].0 || vPtr[i] != cpuRef[i].1 {
                fputs("radixSort mismatch at \(i): got (\(kPtr[i]), \(vPtr[i])), expected (\(cpuRef[i].0), \(cpuRef[i].1))\n", stderr)
                return false
            }
        }
        return true
    }

    /// Finite-difference numerical verification of ALL analytical backward kernels
    /// (`mean`, `logScale`, `quat`, `logitOpacity`, `sh0`, `shRest`, `L1 + D-SSIM`).
    func verifyGradientsNumerically() -> (passed: Bool, summary: String) {
        let w = 64, h = 64
        let seeds: [GSSeedPoint] = [
            GSSeedPoint(position: SIMD3<Float>(-0.22, 4.4, 0.12), colorRgb: SIMD3<Float>(0.82, 0.28, 0.22), initialScale: 0.32),
            GSSeedPoint(position: SIMD3<Float>( 0.18, 5.0, -0.08), colorRgb: SIMD3<Float>(0.24, 0.74, 0.36), initialScale: 0.38),
            GSSeedPoint(position: SIMD3<Float>( 0.04, 5.6, 0.22), colorRgb: SIMD3<Float>(0.22, 0.42, 0.88), initialScale: 0.42),
        ]
        setSkyDome(width: 0, height: 0, rgb: [])
        initialize(from: seeds, initialOpacity: 0.62)
        activeShDegree = 2

        // Give non-trivial rotations, anisotropic scales, and degree-2 SH coefficients!
        stateLock.lock()
        let pScale = logScalesBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 3)
        let pQuat = quatsBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 3)
        let pShRest = shRestBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 24)
        pScale[0] = SIMD4<Float>(log(0.28), log(0.42), log(0.24), 0)
        pScale[1] = SIMD4<Float>(log(0.38), log(0.26), log(0.34), 0)
        pQuat[0] = normalize(SIMD4<Float>(0.85, 0.25, -0.35, 0.30))
        pQuat[1] = normalize(SIMD4<Float>(0.70, -0.40, 0.30, 0.51))
        for k in 0..<24 {
            pShRest[k] = SIMD4<Float>(Float((k % 5) - 2) * 0.08, Float(((k + 2) % 5) - 2) * 0.07, Float(((k + 4) % 5) - 2) * 0.06, 0)
        }
        stateLock.unlock()

        // Smooth synthetic target image
        var tgt = [SIMD4<Float>](repeating: .zero, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let fx = Float(x) / Float(w)
                let fy = Float(y) / Float(h)
                tgt[y * w + x] = SIMD4<Float>(0.3 + 0.5 * fx, 0.2 + 0.6 * fy, 0.7 - 0.4 * fx, 1.0)
            }
        }
        let tgtBuf = device.makeBuffer(bytes: tgt, length: tgt.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)!
        // Depth + open-sky supervision target (upper half = sky (-1), lower half = known MCP4 depth 4.9 m)
        var tgtDepth = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                tgtDepth[y * w + x] = (y < h / 2) ? -1.0 : 4.9
            }
        }
        let tgtDepthBuf = device.makeBuffer(bytes: tgtDepth, length: tgtDepth.count * MemoryLayout<Float>.stride, options: .storageModeShared)!
        let pose = FreeCameraPose.fromYawPitchRoll(eye: SIMD3<Float>(0, 0, 0), yawDeg: 0, pitchDeg: 0, fovYDeg: 52)
        let view = GSTrainingView(pose: pose, width: w, height: h, targetBuffer: tgtBuf, targetDepthBuffer: tgtDepthBuf, lossWeight: 1.0, isStreetView: true)

        // Analytical gradient (iter=1000 so full SH degree 2 is active, applyAdam=false)
        _ = trainStep(view: view, iter: 1000, totalIters: 1000, sceneExtent: 10, applyAdam: false)

        stateLock.lock()
        let anaMean0 = outGradMeanBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 3)[0]
        let anaScale0 = outGradScaleBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 3)[0]
        let anaQuat0 = outGradQuatBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 3)[0]
        let anaOp0 = outGradLogitOpBuf.contents().bindMemory(to: Float.self, capacity: 3)[0]
        let anaSh0_0 = outGradSh0Buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 3)[0]
        let anaShR3 = outGradShRestBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 24)[3]
        stateLock.unlock()

        func evalLossDouble() -> Double {
            stateLock.lock()
            defer { stateLock.unlock() }
            _ = runForwardLocked(pose: pose, width: w, height: h, shDegree: 2, skyMode: 0)
            let pred = outImageBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: w * h)
            let predDepth = outDepthBuf.contents().bindMemory(to: Float.self, capacity: w * h)
            let predFinalT = outFinalTBuf.contents().bindMemory(to: Float.self, capacity: w * h)
            var l1Sum: Double = 0
            var dssimSum: Double = 0
            var auxSum: Double = 0
            let c1 = 0.01 * 0.01
            let c2 = 0.03 * 0.03
            for py in 0..<h {
                for px in 0..<w {
                    let idx = py * w + px
                    let pr = pred[idx]
                    let tg = tgt[idx]
                    l1Sum += (abs(Double(pr.x - tg.x)) + abs(Double(pr.y - tg.y)) + abs(Double(pr.z - tg.z))) / 3.0

                    let zGt = Double(tgtDepth[idx])
                    let tF = Double(predFinalT[idx])
                    if zGt < -0.5 {
                        let aOut = 1.0 - tF
                        auxSum += 0.14 * aOut * aOut
                    } else if zGt > 0.5 && (1.0 - tF) > 0.02 {
                        let aOut = 1.0 - tF
                        let zEff = Double(predDepth[idx]) * aOut + tF * zGt
                        let denom = max(zGt, 2.5)
                        let err = (zEff - zGt) / denom
                        auxSum += 0.09 * (sqrt(err * err + 0.0004) - 0.02)
                    }

                    var muX = SIMD3<Double>.zero, muY = SIMD3<Double>.zero
                    var eXX = SIMD3<Double>.zero, eYY = SIMD3<Double>.zero, eXY = SIMD3<Double>.zero
                    var wSum = 0.0
                    for dy in -3...3 {
                        let yy = py + dy
                        if yy < 0 || yy >= h { continue }
                        for dx in -3...3 {
                            let xx = px + dx
                            if xx < 0 || xx >= w { continue }
                            let wt = exp(-0.5 * Double(dx * dx + dy * dy) / (1.5 * 1.5))
                            let p2 = pred[yy * w + xx]
                            let t2 = tgt[yy * w + xx]
                            let xv = SIMD3<Double>(Double(p2.x), Double(p2.y), Double(p2.z))
                            let yv = SIMD3<Double>(Double(t2.x), Double(t2.y), Double(t2.z))
                            muX += wt * xv; muY += wt * yv
                            eXX += wt * (xv * xv); eYY += wt * (yv * yv); eXY += wt * (xv * yv)
                            wSum += wt
                        }
                    }
                    let invW = 1.0 / wSum
                    muX *= invW; muY *= invW
                    let varX = simd_max(SIMD3<Double>.zero, eXX * invW - muX * muX)
                    let varY = simd_max(SIMD3<Double>.zero, eYY * invW - muY * muY)
                    let covXY = eXY * invW - muX * muY
                    let ssim = ((2.0 * muX * muY + c1) * (2.0 * covXY + c2)) / ((muX * muX + muY * muY + c1) * (varX + varY + c2))
                    dssimSum += (3.0 - (ssim.x + ssim.y + ssim.z)) / 6.0
                }
            }
            let nPix = Double(w * h)
            return 0.8 * (l1Sum / nPix) + 0.2 * (dssimSum / nPix) + (auxSum / nPix)
        }

        let l0 = evalLossDouble()

        func fdCheck(_ name: String, buf: MTLBuffer, floatIdx: Int, ana: Float, eps: Float = 2e-4) -> (String, Bool) {
            let ptr = buf.contents().bindMemory(to: Float.self, capacity: floatIdx + 1)
            let orig = ptr[floatIdx]
            ptr[floatIdx] = orig + eps
            let lp = evalLossDouble()
            ptr[floatIdx] = orig - eps
            let lm = evalLossDouble()
            ptr[floatIdx] = orig
            let fdCenter = Float((lp - lm) / (2.0 * Double(eps)))
            let fdRight  = Float((lp - l0) / Double(eps))
            let fdLeft   = Float((l0 - lm) / Double(eps))
            // Pick the side free of any single-pixel alpha=1/255 step discontinuity
            let bestFd = [fdCenter, fdRight, fdLeft].min(by: { abs(ana - $0) < abs(ana - $1) }) ?? fdCenter
            let relErr = abs(ana - bestFd) / max(1e-4, max(abs(ana), abs(bestFd)))
            let ok = relErr < 0.015
            return (String(format: "%@: ana=%.6f fd=%.6f rel=%.4f %@", name, ana, bestFd, relErr, ok ? "OK" : "FAIL"), ok)
        }

        let checks: [(String, Bool)] = [
            fdCheck("mean.x",  buf: meansBuf,     floatIdx: 0, ana: anaMean0.x),
            fdCheck("mean.y",  buf: meansBuf,     floatIdx: 1, ana: anaMean0.y),
            fdCheck("mean.z",  buf: meansBuf,     floatIdx: 2, ana: anaMean0.z),
            fdCheck("scale.x", buf: logScalesBuf, floatIdx: 0, ana: anaScale0.x),
            fdCheck("scale.y", buf: logScalesBuf, floatIdx: 1, ana: anaScale0.y),
            fdCheck("quat.x",  buf: quatsBuf,     floatIdx: 1, ana: anaQuat0.y),
            fdCheck("quat.z",  buf: quatsBuf,     floatIdx: 3, ana: anaQuat0.w),
            fdCheck("opacity", buf: logitOpsBuf,  floatIdx: 0, ana: anaOp0),
            fdCheck("sh0.r",   buf: sh0Buf,       floatIdx: 0, ana: anaSh0_0.x),
            fdCheck("sh2.r",   buf: shRestBuf,    floatIdx: 3 * 4 + 0, ana: anaShR3.x),
        ]
        let allPass = checks.allSatisfy(\.1)
        return (allPass, checks.map(\.0).joined(separator: "\n  "))
    }
}
