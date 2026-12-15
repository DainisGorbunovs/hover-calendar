import CoreGraphics
import Foundation
import ImageIO
import Metal
import MetalKit
import UniformTypeIdentifiers
import simd

/// GPU uniform layout shared with the Metal fragment shader (strictly 16-byte aligned).
struct FaceShaderParams {
    var right: SIMD4<Float>
    var up: SIMD4<Float>
    var forward: SIMD4<Float>
    /// `(1 / fov_s_rad, 1 / fov_h_rad, cy_rad, valid ? 1 : 0)`
    var lens: SIMD4<Float>

    static let empty = FaceShaderParams(
        right: SIMD4<Float>(1, 0, 0, 0),
        up: SIMD4<Float>(0, 1, 0, 0),
        forward: SIMD4<Float>(0, 0, 1, 0),
        lens: SIMD4<Float>(0, 0, 0, 0)
    )
}

struct PanoSlotUniforms {
    var enuToRig0: SIMD4<Float>
    var enuToRig1: SIMD4<Float>
    var enuToRig2: SIMD4<Float>
    var face0: FaceShaderParams
    var face1: FaceShaderParams
    var face2: FaceShaderParams
    var face3: FaceShaderParams
    var face4: FaceShaderParams
    var face5: FaceShaderParams
    /// `(hasTextures ? 1 : 0, 0, 0, 0)`
    var meta: SIMD4<Float>

    static let empty = PanoSlotUniforms(
        enuToRig0: SIMD4<Float>(1, 0, 0, 0),
        enuToRig1: SIMD4<Float>(0, 1, 0, 0),
        enuToRig2: SIMD4<Float>(0, 0, 1, 0),
        face0: .empty,
        face1: .empty,
        face2: .empty,
        face3: .empty,
        face4: .empty,
        face5: .empty,
        meta: SIMD4<Float>(0, 0, 0, 0)
    )
}

struct LookAroundUniforms {
    var camFwd: SIMD4<Float>
    var camRight: SIMD4<Float>
    var camUp: SIMD4<Float>
    /// `(tanHalfH, tanHalfV, splitX, blendFactor)`
    var viewParams: SIMD4<Float>
    /// `(splitEnabled, debugSeams, aspect, glideScale)`
    var flags: SIMD4<Float>
    /// 3D road-plane hover target `(east, north, groundZ, alpha)` in meters relative to camera.
    var walkTarget: SIMD4<Float>
    /// `(discRadiusMeters, hasSnappedStop ? 1 : 0, 0, 0)`
    var walkMeta: SIMD4<Float>
    var slotA: PanoSlotUniforms
    var slotB: PanoSlotUniforms
}

final class LookAroundPanoramaRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let placeholderTexture: MTLTexture

    var camera = LookAroundCamera()
    var primarySlot: LoadedPanoSlot?
    var secondarySlot: LoadedPanoSlot?

    /// Cross-fade factor in `[0, 1]` when `splitCompare == false` (`0` = primary, `1` = secondary).
    var crossFade: Float = 0.0
    /// Subtle perspective push factor (`1.0` = neutral, `< 1.0` = zooming smoothly forward during walk).
    var glideZoomScale: Float = 1.0
    /// When true, renders `secondarySlot` on the left of `splitPosition` and `primarySlot` on the right.
    var splitCompare: Bool = false
    /// Normalized screen X `[0.06, 0.94]` of the split-screen Time Travel curtain.
    var splitPosition: Float = 0.5
    /// Highlights asymmetric cubemap face boundaries & colors for geometric inspection.
    var debugSeams: Bool = false
    /// Active 3D road-surface hover disc target.
    var walkHoverTarget: WalkHoverTarget?

    /// Called before each VSync frame to advance smooth inertia / glide cross-fade animations.
    var onFrameTick: ((CFTimeInterval) -> Bool)?

    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else {
            return nil
        }
        self.device = device
        self.commandQueue = queue

        do {
            let library = try device.makeLibrary(source: Self.metalShaderSource, options: nil)
            guard
                let vertexFn = library.makeFunction(name: "lookaround_vertex"),
                let fragmentFn = library.makeFunction(name: "lookaround_fragment")
            else {
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
            self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("LookAroundPanoramaRenderer shader compile error: \(error)")
            return nil
        }

        let td = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb,
            width: 1,
            height: 1,
            mipmapped: false
        )
        td.usage = [.shaderRead]
        guard let placeholder = device.makeTexture(descriptor: td) else {
            return nil
        }
        var pixel: [UInt8] = [14, 18, 26, 255]
        placeholder.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            withBytes: &pixel,
            bytesPerRow: 4
        )
        self.placeholderTexture = placeholder
        super.init()
    }

    func makeTexture(width: Int, height: Int, rgbaBytes: Data) -> MTLTexture? {
        guard width > 0, height > 0, rgbaBytes.count >= width * height * 4 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb,
            width: width,
            height: height,
            mipmapped: true
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgbaBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: width * 4
            )
        }
        if let cmd = commandQueue.makeCommandBuffer(),
           let blit = cmd.makeBlitCommandEncoder()
        {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cmd.commit()
        }
        return tex
    }

    /// Immediately re-render whenever the drawable resizes (e.g. closing/opening map sidebar or
    /// resizing window) so CAMetalLayer never stretches a stale texture.
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        if view.isPaused {
            view.draw()
        }
    }

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastFrameTime, 1.0 / 240.0), 0.05)
        lastFrameTime = now

        if let tick = onFrameTick {
            let keepGoing = tick(dt)
            if !keepGoing && !view.isPaused {
                view.isPaused = true
            }
        }

        guard
            let drawable = view.currentDrawable,
            let rpd = view.currentRenderPassDescriptor,
            let cmd = commandQueue.makeCommandBuffer()
        else {
            return
        }

        let size = view.drawableSize
        encodeDraw(
            commandBuffer: cmd,
            renderPassDescriptor: rpd,
            width: max(Double(size.width), 1.0),
            height: max(Double(size.height), 1.0)
        )
        cmd.present(drawable)
        cmd.commit()
    }

    /// Diagonal-locked optical tangents: keeps 1:1 natural 35mm-style proportions across both
    /// narrow split-screen and wide full-window aspect ratios without corner stretch.
    static func viewTangents(fovDeg: Double, width: Double, height: Double) -> (tanHalfH: Double, tanHalfV: Double) {
        let w = max(width, 1.0)
        let h = max(height, 1.0)
        let diag = hypot(w, h)
        let tanHalfDiag = tan(fovDeg * 0.5 * .pi / 180.0)
        return (tanHalfDiag * (w / diag), tanHalfDiag * (h / diag))
    }

    /// Unit 3D world-ENU ray `(East, North, Up)` passing through `point` (in view coordinates,
    /// bottom-left origin as returned by `NSView.convert(_:from:)`).
    func rayEnuForPoint(point: CGPoint, viewSize: CGSize) -> SIMD3<Double> {
        let w = max(Double(viewSize.width), 1.0)
        let h = max(Double(viewSize.height), 1.0)
        let ndcX = (Double(point.x) / w) * 2.0 - 1.0
        let ndcY = (Double(point.y) / h) * 2.0 - 1.0
        let (tanHalfH, tanHalfV) = Self.viewTangents(fovDeg: camera.fovDeg, width: w, height: h)

        let hRad = camera.headingDeg * .pi / 180.0
        let pRad = camera.pitchDeg * .pi / 180.0
        let fwd = SIMD3<Double>(sin(hRad) * cos(pRad), cos(hRad) * cos(pRad), sin(pRad))
        let right = SIMD3<Double>(cos(hRad), -sin(hRad), 0.0)
        let up = SIMD3<Double>(-sin(hRad) * sin(pRad), -cos(hRad) * sin(pRad), cos(pRad))

        return simd_normalize(fwd + ndcX * tanHalfH * right + ndcY * tanHalfV * up)
    }

    /// Headless Metal offscreen PNG renderer for automated visual verification.
    func renderOffscreenPNG(width: Int, height: Int, to url: URL) -> Bool {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .managed
        guard
            let target = device.makeTexture(descriptor: desc),
            let cmd = commandQueue.makeCommandBuffer()
        else {
            return false
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 1.0)

        encodeDraw(
            commandBuffer: cmd,
            renderPassDescriptor: rpd,
            width: Double(width),
            height: Double(height)
        )
        if let blit = cmd.makeBlitCommandEncoder() {
            blit.synchronize(resource: target)
            blit.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()

        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(
            &bgra,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard
            let ctx = CGContext(
                data: &bgra,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ),
            let cgImage = ctx.makeImage(),
            let dest = CGImageDestinationCreateWithURL(
                url as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    private func encodeDraw(
        commandBuffer: MTLCommandBuffer,
        renderPassDescriptor: MTLRenderPassDescriptor,
        width: Double,
        height: Double
    ) {
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return
        }
        var uniforms = buildUniforms(width: width, height: height)
        enc.setRenderPipelineState(pipelineState)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<LookAroundUniforms>.stride, index: 0)

        for i in 0..<6 {
            let texA = primarySlot?.textures[i] ?? placeholderTexture
            let texB = secondarySlot?.textures[i] ?? placeholderTexture
            enc.setFragmentTexture(texA, index: i)
            enc.setFragmentTexture(texB, index: 6 + i)
        }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func buildUniforms(width: Double, height: Double) -> LookAroundUniforms {
        let h = camera.headingDeg * .pi / 180.0
        let p = camera.pitchDeg * .pi / 180.0
        let aspect = max(width / max(height, 1.0), 0.1)
        let effectiveFov = camera.fovDeg * Double(glideZoomScale)
        let (tanHalfH, tanHalfV) = Self.viewTangents(fovDeg: effectiveFov, width: width, height: height)

        let fwd = SIMD4<Float>(
            Float(sin(h) * cos(p)),
            Float(cos(h) * cos(p)),
            Float(sin(p)),
            0
        )
        let right = SIMD4<Float>(
            Float(cos(h)),
            Float(-sin(h)),
            0,
            0
        )
        let up = SIMD4<Float>(
            Float(-sin(h) * sin(p)),
            Float(-cos(h) * sin(p)),
            Float(cos(p)),
            0
        )

        let slotA = Self.buildSlotUniforms(primarySlot)
        let slotB = Self.buildSlotUniforms(secondarySlot)
        let useSplit: Float = (splitCompare && secondarySlot != nil) ? 1.0 : 0.0
        let blend: Float = (secondarySlot != nil) ? crossFade : 0.0

        let walkVec: SIMD4<Float>
        let walkMeta: SIMD4<Float>
        if let hover = walkHoverTarget, !splitCompare {
            let r = Float(min(max(0.58 + hover.hitDistanceMeters * 0.028, 0.65), 2.85))
            walkVec = SIMD4<Float>(hover.enuOffset.x, hover.enuOffset.y, hover.enuOffset.z, 1.0)
            walkMeta = SIMD4<Float>(r, hover.stop != nil ? 1.0 : 0.0, 0, 0)
        } else {
            walkVec = SIMD4<Float>(0, 0, -2.65, 0.0)
            walkMeta = SIMD4<Float>(1.0, 0.0, 0, 0)
        }

        return LookAroundUniforms(
            camFwd: fwd,
            camRight: right,
            camUp: up,
            viewParams: SIMD4<Float>(Float(tanHalfH), Float(tanHalfV), splitPosition, blend),
            flags: SIMD4<Float>(useSplit, debugSeams ? 1.0 : 0.0, Float(aspect), glideZoomScale),
            walkTarget: walkVec,
            walkMeta: walkMeta,
            slotA: slotA,
            slotB: slotB
        )
    }

    private static func buildSlotUniforms(_ slot: LoadedPanoSlot?) -> PanoSlotUniforms {
        guard let slot else { return .empty }
        let m = slot.stop.enuToRig
        let r0: SIMD4<Float>
        let r1: SIMD4<Float>
        let r2: SIMD4<Float>
        if m.count == 9 {
            r0 = SIMD4<Float>(m[0], m[1], m[2], 0)
            r1 = SIMD4<Float>(m[3], m[4], m[5], 0)
            r2 = SIMD4<Float>(m[6], m[7], m[8], 0)
        } else {
            r0 = SIMD4<Float>(1, 0, 0, 0)
            r1 = SIMD4<Float>(0, 1, 0, 0)
            r2 = SIMD4<Float>(0, 0, 1, 0)
        }

        func makeFace(_ idx: Int) -> FaceShaderParams {
            guard idx < slot.textures.count, slot.textures[idx] != nil else {
                return .empty
            }
            let cal = slot.stop.faces.first(where: { Int($0.index) == idx })
                ?? slot.stop.faces[min(idx, max(0, slot.stop.faces.count - 1))]
            let fovS = cal.fovSDeg * .pi / 180.0
            let fovH = cal.fovHDeg * .pi / 180.0
            let cy = cal.cyDeg * .pi / 180.0
            guard fovS > 0.01, fovH > 0.01 else { return .empty }

            let y = cal.yawDeg * .pi / 180.0
            let p = cal.pitchDeg * .pi / 180.0
            let r = cal.rollDeg * .pi / 180.0

            let fwdY = SIMD3<Double>(sin(y), 0.0, cos(y))
            let rightY = SIMD3<Double>(cos(y), 0.0, -sin(y))
            let upY = SIMD3<Double>(0.0, 1.0, 0.0)

            let fwdP = fwdY * cos(p) + upY * sin(p)
            let upP = upY * cos(p) - fwdY * sin(p)
            let rightP = rightY

            let rightR = rightP * cos(r) - upP * sin(r)
            let upR = upP * cos(r) + rightP * sin(r)
            let fwdR = fwdP

            return FaceShaderParams(
                right: SIMD4<Float>(Float(rightR.x), Float(rightR.y), Float(rightR.z), 0),
                up: SIMD4<Float>(Float(upR.x), Float(upR.y), Float(upR.z), 0),
                forward: SIMD4<Float>(Float(fwdR.x), Float(fwdR.y), Float(fwdR.z), 0),
                lens: SIMD4<Float>(Float(1.0 / fovS), Float(1.0 / fovH), Float(cy), 1.0)
            )
        }

        let anyTex = slot.textures.contains(where: { $0 != nil })
        return PanoSlotUniforms(
            enuToRig0: r0,
            enuToRig1: r1,
            enuToRig2: r2,
            face0: makeFace(0),
            face1: makeFace(1),
            face2: makeFace(2),
            face3: makeFace(3),
            face4: makeFace(4),
            face5: makeFace(5),
            meta: SIMD4<Float>(anyTex ? 1.0 : 0.0, 0, 0, 0)
        )
    }

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct FaceShaderParams {
        float4 right;
        float4 up;
        float4 forward;
        float4 lens; // (invFovS, invFovH, cyRad, valid)
    };

    struct PanoSlotUniforms {
        float4 enuToRig0;
        float4 enuToRig1;
        float4 enuToRig2;
        FaceShaderParams face[6];
        float4 meta; // (hasTextures, 0, 0, 0)
    };

    struct LookAroundUniforms {
        float4 camFwd;
        float4 camRight;
        float4 camUp;
        float4 viewParams; // (tanHalfH, tanHalfV, splitX, blendFactor)
        float4 flags;      // (splitEnabled, debugSeams, aspect, glideScale)
        float4 walkTarget; // (east, north, groundZ, alpha)
        float4 walkMeta;   // (discRadiusMeters, snappedStop, 0, 0)
        PanoSlotUniforms slotA;
        PanoSlotUniforms slotB;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut lookaround_vertex(uint vid [[vertex_id]]) {
        const float2 pos[3] = {
            float2(-1.0, -1.0),
            float2( 3.0, -1.0),
            float2(-1.0,  3.0)
        };
        const float2 uv[3] = {
            float2(0.0,  1.0),
            float2(2.0,  1.0),
            float2(0.0, -1.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = uv[vid];
        return out;
    }

    static inline float3 faceDebugTint(int idx) {
        switch (idx) {
            case 0: return float3(0.20, 0.72, 1.00);
            case 1: return float3(1.00, 0.62, 0.18);
            case 2: return float3(0.32, 0.92, 0.52);
            case 3: return float3(0.95, 0.36, 0.78);
            case 4: return float3(0.55, 0.65, 1.00);
            default: return float3(1.00, 0.88, 0.25);
        }
    }

    static inline float4 sampleFace(
        texture2d<float> tex,
        sampler s,
        float3 rayRig,
        FaceShaderParams fp,
        int idx,
        bool debugSeams,
        thread float &seamEdge
    ) {
        if (fp.lens.w < 0.5) return float4(0.0);

        float3 df = float3(
            dot(fp.right.xyz, rayRig),
            dot(fp.up.xyz, rayRig),
            dot(fp.forward.xyz, rayRig)
        );
        float az = atan2(df.x, df.z);
        float el = asin(clamp(df.y, -1.0, 1.0));
        float u = 0.5 + az * fp.lens.x;
        float v = 0.5 - (el - fp.lens.z) * fp.lens.y;

        if (u < 0.0 || u > 1.0 || v < 0.0 || v > 1.0) {
            return float4(0.0);
        }

        float marginU = (idx == 0 || idx == 2) ? 0.032 : 0.045;
        float marginV = (idx < 4) ? 0.045 : 0.065;
        float wx = smoothstep(0.0, marginU, min(u, 1.0 - u));
        float wy = smoothstep(0.0, marginV, min(v, 1.0 - v));
        float w = max(wx * wy, 1e-4);

        if (idx >= 4) {
            w *= 0.28;
        }

        float3 col = tex.sample(s, float2(u, v)).rgb;
        if (debugSeams) {
            float border = min(min(u, 1.0 - u), min(v, 1.0 - v));
            if (border < 0.008) {
                seamEdge = max(seamEdge, 1.0 - border / 0.008);
            }
            col = mix(col, faceDebugTint(idx), 0.18);
        }
        return float4(col * w, w);
    }

    static inline float3 samplePano(
        PanoSlotUniforms slot,
        float3 rayEnu,
        texture2d<float> f0,
        texture2d<float> f1,
        texture2d<float> f2,
        texture2d<float> f3,
        texture2d<float> f4,
        texture2d<float> f5,
        sampler s,
        bool debugSeams
    ) {
        if (slot.meta.x < 0.5) {
            float sky = smoothstep(-0.2, 0.65, rayEnu.z);
            return mix(float3(0.04, 0.05, 0.08), float3(0.09, 0.14, 0.22), sky);
        }

        float3 rayRig = normalize(float3(
            dot(slot.enuToRig0.xyz, rayEnu),
            dot(slot.enuToRig1.xyz, rayEnu),
            dot(slot.enuToRig2.xyz, rayEnu)
        ));

        float seamEdge = 0.0;
        float4 acc = float4(0.0);
        acc += sampleFace(f0, s, rayRig, slot.face[0], 0, debugSeams, seamEdge);
        acc += sampleFace(f1, s, rayRig, slot.face[1], 1, debugSeams, seamEdge);
        acc += sampleFace(f2, s, rayRig, slot.face[2], 2, debugSeams, seamEdge);
        acc += sampleFace(f3, s, rayRig, slot.face[3], 3, debugSeams, seamEdge);
        acc += sampleFace(f4, s, rayRig, slot.face[4], 4, debugSeams, seamEdge);
        acc += sampleFace(f5, s, rayRig, slot.face[5], 5, debugSeams, seamEdge);

        float3 rgb = (acc.w > 1e-6) ? (acc.rgb / acc.w) : float3(0.04, 0.05, 0.07);
        if (debugSeams && seamEdge > 0.01) {
            rgb = mix(rgb, float3(1.0, 0.95, 0.35), seamEdge * 0.85);
        }
        return rgb;
    }

    fragment float4 lookaround_fragment(
        VertexOut in [[stage_in]],
        constant LookAroundUniforms &u [[buffer(0)]],
        texture2d<float> a0 [[texture(0)]],
        texture2d<float> a1 [[texture(1)]],
        texture2d<float> a2 [[texture(2)]],
        texture2d<float> a3 [[texture(3)]],
        texture2d<float> a4 [[texture(4)]],
        texture2d<float> a5 [[texture(5)]],
        texture2d<float> b0 [[texture(6)]],
        texture2d<float> b1 [[texture(7)]],
        texture2d<float> b2 [[texture(8)]],
        texture2d<float> b3 [[texture(9)]],
        texture2d<float> b4 [[texture(10)]],
        texture2d<float> b5 [[texture(11)]]
    ) {
        constexpr sampler linearSampler(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear,
            mip_filter::linear
        );

        float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
        float3 rayEnu = normalize(
            u.camFwd.xyz
            + ndc.x * u.viewParams.x * u.camRight.xyz
            + ndc.y * u.viewParams.y * u.camUp.xyz
        );

        bool debugSeams = u.flags.y > 0.5;
        bool splitMode = u.flags.x > 0.5;
        float splitX = u.viewParams.z;
        float blend = u.viewParams.w;

        float3 color;
        if (splitMode) {
            if (in.uv.x < splitX) {
                color = samplePano(u.slotB, rayEnu, b0, b1, b2, b3, b4, b5, linearSampler, debugSeams);
            } else {
                color = samplePano(u.slotA, rayEnu, a0, a1, a2, a3, a4, a5, linearSampler, debugSeams);
            }
            float distPx = abs(in.uv.x - splitX);
            if (distPx < 0.0018) {
                color = mix(color, float3(1.0, 1.0, 1.0), 0.92);
            }
        } else if (blend > 0.001 && u.slotB.meta.x > 0.5) {
            float3 colA = samplePano(u.slotA, rayEnu, a0, a1, a2, a3, a4, a5, linearSampler, debugSeams);
            float3 colB = samplePano(u.slotB, rayEnu, b0, b1, b2, b3, b4, b5, linearSampler, debugSeams);
            color = mix(colA, colB, clamp(blend, 0.0, 1.0));
        } else {
            color = samplePano(u.slotA, rayEnu, a0, a1, a2, a3, a4, a5, linearSampler, debugSeams);
        }

        // Apple Maps-style 3D perspective road-plane hover disc (MuninOverlayRenderLayer).
        if (u.walkTarget.w > 0.01 && rayEnu.z < -0.008) {
            float t = clamp(u.walkTarget.z / rayEnu.z, 0.5, 260.0);
            float2 hitXY = rayEnu.xy * t;
            float d = length(hitXY - u.walkTarget.xy);
            float r = max(u.walkMeta.x, 0.5);
            // Compute screen-space derivative before distance branch and clamp to prevent horizon quad spikes.
            float aa = clamp(fwidth(d) * 1.25, r * 0.035, r * 0.22);
            if (t > 1.2 && t < 220.0 && d < r * 2.2) {
                float fill = (1.0 - smoothstep(r - aa, r + aa, d)) * 0.24;
                float ringWidth = max(r * 0.11, aa * 1.35);
                float ring = (1.0 - smoothstep(ringWidth * 0.5, ringWidth + aa, abs(d - r))) * 0.88;
                float centerDot = (1.0 - smoothstep(r * 0.16, r * 0.16 + aa, d)) * 0.45;
                float shadow = (1.0 - smoothstep(ringWidth * 0.8, ringWidth * 2.2 + aa, abs(d - r))) * 0.28;

                float3 tint = (u.walkMeta.y > 0.5) ? float3(1.0, 1.0, 1.0) : float3(0.45, 0.88, 1.0);
                color = mix(color, float3(0.0, 0.0, 0.0), shadow * u.walkTarget.w);
                float overlayAlpha = clamp((fill + ring + centerDot) * u.walkTarget.w, 0.0, 0.92);
                color = mix(color, tint, overlayAlpha);
            }
        }

        return float4(color, 1.0);
    }
    """
}
