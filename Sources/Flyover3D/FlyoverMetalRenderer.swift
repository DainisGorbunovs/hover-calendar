import AppKit
import CoreGraphics
import Foundation
import HoverCalendarKit
import Metal
import MetalKit
import SwiftUI
import simd

private let flyoverMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct SceneUniforms {
    float4x4 viewProj;
    float4x4 invViewProj;
    float4 cameraPosAndFog;     // xyz = eye ENU, w = fog density
    float4 sunDirAndMode;       // xyz = unit sun dir, w = renderMode (0=3D, 1=4D-h, 2=Wire, 3=Elev)
    float4 elevRangeAndSlice;   // x = minUp, y = maxUp, z = hSlice (0,1,2..), w = wirePass (0 or 1)
    float4 viewportSize;        // x = width, y = height, z = time, w = unused
};

// ---------------- Full-screen Atmospheric Sky Dome ----------------

struct SkyOut {
    float4 position [[position]];
    float2 ndc;
};

vertex SkyOut sky_vertex(uint vid [[vertex_id]]) {
    float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    SkyOut out;
    out.ndc = positions[vid];
    out.position = float4(positions[vid], 0.9999, 1.0);
    return out;
}

static inline float3 skyColorForDir(float3 dir, float3 sunDir) {
    float up = clamp(dir.z, -1.0, 1.0);
    float3 zenith  = float3(0.11, 0.28, 0.56);
    float3 midSky  = float3(0.36, 0.60, 0.87);
    float3 horizon = float3(0.76, 0.85, 0.93);
    float3 mistLow = float3(0.46, 0.56, 0.68);
    float3 nadir   = float3(0.20, 0.26, 0.34);

    float3 col;
    if (up >= 0.0) {
        float t1 = smoothstep(0.0, 0.22, up);
        float t2 = smoothstep(0.18, 0.85, up);
        col = mix(horizon, midSky, t1);
        col = mix(col, zenith, t2);
    } else {
        float tg1 = smoothstep(0.0, -0.32, up);
        float tg2 = smoothstep(-0.28, -0.85, up);
        col = mix(horizon * 0.92, mistLow, tg1);
        col = mix(col, nadir, tg2);
    }

    float sunCos = max(dot(dir, sunDir), 0.0);
    float sunHalo = pow(sunCos, 18.0) * 0.22;
    float sunDisc = pow(sunCos, 420.0) * 0.85;
    col += float3(1.0, 0.93, 0.80) * (sunHalo + sunDisc) * smoothstep(-0.08, 0.06, up);
    return col;
}

fragment float4 sky_fragment(SkyOut in [[stage_in]], constant SceneUniforms& u [[buffer(0)]]) {
    float4 nearClip = float4(in.ndc.x, in.ndc.y, 0.0, 1.0);
    float4 farClip  = float4(in.ndc.x, in.ndc.y, 1.0, 1.0);
    float4 pNear = u.invViewProj * nearClip;
    float4 pFar  = u.invViewProj * farClip;
    float3 wNear = pNear.xyz / max(abs(pNear.w), 1e-6);
    float3 wFar  = pFar.xyz  / max(abs(pFar.w),  1e-6);
    float3 dir = normalize(wFar - wNear);
    float3 col = skyColorForDir(dir, normalize(u.sunDirAndMode.xyz));
    return float4(col, 1.0);
}

// ---------------- Flyover 3D Photogrammetry Mesh ----------------

struct MeshOut {
    float4 position [[position]];
    float3 worldPos;
    float3 normal;
    float2 uv;
};

vertex MeshOut mesh_vertex(
    uint vid [[vertex_id]],
    const device packed_float3* positions [[buffer(0)]],
    const device packed_float3* normals   [[buffer(1)]],
    const device packed_float2* uvs       [[buffer(2)]],
    constant SceneUniforms& u             [[buffer(3)]]
) {
    float3 p = float3(positions[vid]);
    float3 n = float3(normals[vid]);
    MeshOut out;
    out.position = u.viewProj * float4(p, 1.0);
    out.worldPos = p;
    out.normal = n;
    out.uv = float2(uvs[vid]);
    return out;
}

static inline float3 elevationRamp(float t) {
    t = clamp(t, 0.0, 1.0);
    float3 c0 = float3(0.10, 0.21, 0.48); // low ground / river
    float3 c1 = float3(0.14, 0.62, 0.68); // mid-rise
    float3 c2 = float3(0.55, 0.82, 0.36); // tall buildings
    float3 c3 = float3(0.98, 0.72, 0.18); // skyscraper shafts
    float3 c4 = float3(0.95, 0.26, 0.32); // spire peaks
    if (t < 0.25) return mix(c0, c1, t / 0.25);
    if (t < 0.50) return mix(c1, c2, (t - 0.25) / 0.25);
    if (t < 0.75) return mix(c2, c3, (t - 0.50) / 0.25);
    return mix(c3, c4, (t - 0.75) / 0.25);
}

fragment float4 mesh_fragment(
    MeshOut in [[stage_in]],
    constant SceneUniforms& u [[buffer(0)]],
    texture2d<float> atlasTex [[texture(0)]],
    sampler atlasSamp [[sampler(0)]]
) {
    int mode = int(round(u.sunDirAndMode.w));
    int hSlice = int(round(u.elevRangeAndSlice.z));
    bool isWirePass = u.elevRangeAndSlice.w > 0.5;

    float3 N = normalize(in.normal);
    float3 sunDir = normalize(u.sunDirAndMode.xyz);
    float3 viewVec = in.worldPos - u.cameraPosAndFog.xyz;
    float dist = length(viewVec);
    float3 viewDir = viewVec / max(dist, 1e-4);

    if (isWirePass) {
        float3 wireCol = (hSlice == 0)
            ? float3(0.28, 0.86, 1.00)
            : (hSlice == 1 ? float3(1.00, 0.72, 0.22) : float3(1.00, 0.36, 0.72));
        float fade = exp(-dist * 0.00045);
        return float4(wireCol, 0.72 * fade + 0.15);
    }

    float3 texSrgb = atlasTex.sample(atlasSamp, clamp(in.uv, 0.001, 0.999)).rgb;
    float3 texLin = pow(max(texSrgb, 0.0), float3(2.2));

    float ndl = max(dot(N, sunDir), 0.0);
    float hemi = 0.5 + 0.5 * clamp(N.z, -1.0, 1.0);
    // Preserve baked aerial daylight while giving crisp 3D relief shading
    float3 light = mix(float3(0.82, 0.87, 0.95), float3(1.05, 1.04, 1.00), hemi) * (0.85 + 0.25 * ndl);

    float3 shadedLin;
    if (mode == 0) {
        shadedLin = texLin * light;
    } else if (mode == 1) {
        // 4D Octree X-Ray: vividly distinguish h=0 ground vs h=1 / h>=2 skyscraper slices
        float lum = dot(texLin, float3(0.2126, 0.7152, 0.0722));
        float3 sliceTint = (hSlice == 0)
            ? float3(0.20, 0.44, 0.78)
            : (hSlice == 1 ? float3(1.00, 0.54, 0.08) : float3(0.96, 0.18, 0.56));
        float3 base = mix(sliceTint * (0.45 + 0.75 * sqrt(max(lum, 0.01))), texLin * sliceTint * 1.4, 0.35);
        shadedLin = base * (0.75 + 0.40 * ndl);
    } else if (mode == 2) {
        // Darkened base beneath wireframe pass
        float lum = dot(texLin, float3(0.2126, 0.7152, 0.0722));
        shadedLin = float3(0.05, 0.08, 0.13) + texLin * 0.16 + float3(0.06, 0.10, 0.16) * (ndl * 0.5 + lum * 0.25);
    } else {
        // Elevation colormap
        float t = (in.worldPos.z - u.elevRangeAndSlice.x) / max(u.elevRangeAndSlice.y - u.elevRangeAndSlice.x, 1.0);
        float3 ramp = pow(elevationRamp(t), float3(2.2));
        float lum = dot(texLin, float3(0.2126, 0.7152, 0.0722));
        shadedLin = ramp * (0.62 + 0.35 * sqrt(max(lum, 0.01))) * (0.76 + 0.35 * ndl);
    }

    // Subtle atmospheric aerial perspective toward horizon sky
    float fogAmount = 1.0 - exp(-dist * u.cameraPosAndFog.w);
    fogAmount = clamp(fogAmount * 0.85, 0.0, 0.82);
    float3 fogSkySrgb = skyColorForDir(normalize(float3(viewDir.x, viewDir.y, max(viewDir.z, 0.02))), sunDir);
    float3 fogSkyLin = pow(max(fogSkySrgb, 0.0), float3(2.2));

    float3 outLin = mix(shadedLin, fogSkyLin, fogAmount);
    float3 outSrgb = pow(max(outLin, 0.0), float3(1.0 / 2.2));
    return float4(outSrgb, 1.0);
}
"""

private struct SceneUniforms {
    var viewProj: simd_float4x4
    var invViewProj: simd_float4x4
    var cameraPosAndFog: SIMD4<Float>
    var sunDirAndMode: SIMD4<Float>
    var elevRangeAndSlice: SIMD4<Float>
    var viewportSize: SIMD4<Float>
}

private struct GPUSubmesh {
    let materialIndex: UInt32
    let posBuffer: MTLBuffer
    let normBuffer: MTLBuffer
    let uvBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
}

private struct GPUTile {
    let key: FfiFlyoverTileKey
    let submeshes: [GPUSubmesh]
    let textures: [UInt32: MTLTexture]
}

final class FlyoverMetalRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let skyPipeline: MTLRenderPipelineState
    private let meshPipeline: MTLRenderPipelineState
    private let wirePipeline: MTLRenderPipelineState
    private let skyDepthState: MTLDepthStencilState
    private let meshDepthState: MTLDepthStencilState
    private let wireDepthState: MTLDepthStencilState
    private let sampler: MTLSamplerState
    private let fallbackTexture: MTLTexture

    private var gpuTiles: [GPUTile] = []
    private var uploadedRevision: UInt64 = 0
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()

    // Live state synced from FlyoverStore on main thread
    var renderMode: FlyoverRenderMode = .photogrammetry
    var heightFilter: FlyoverHeightFilter = .all
    var autoOrbit: Bool = false
    var sunAzimuthDeg: Float = 215
    var sunElevationDeg: Float = 42
    var minUpMeters: Float = 0
    var maxUpMeters: Float = 150

    // Smoothed camera state
    var targetYawDeg: Float = 35
    var targetPitchDeg: Float = 30
    var targetDistance: Float = 380
    var targetFocusEnu: SIMD3<Float> = SIMD3<Float>(0, 0, 50)

    var smoothYawDeg: Float = 35
    var smoothPitchDeg: Float = 30
    var smoothDistance: Float = 380
    var smoothFocusEnu: SIMD3<Float> = SIMD3<Float>(0, 0, 50)

    var onCameraSync: ((Float, Float, Float, SIMD3<Float>) -> Void)?

    init?(device: MTLDevice) {
        self.device = device
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue

        do {
            let lib = try device.makeLibrary(source: flyoverMetalShaderSource, options: nil)

            let skyDesc = MTLRenderPipelineDescriptor()
            skyDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            skyDesc.fragmentFunction = lib.makeFunction(name: "sky_fragment")
            skyDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            skyDesc.depthAttachmentPixelFormat = .depth32Float
            self.skyPipeline = try device.makeRenderPipelineState(descriptor: skyDesc)

            let meshDesc = MTLRenderPipelineDescriptor()
            meshDesc.vertexFunction = lib.makeFunction(name: "mesh_vertex")
            meshDesc.fragmentFunction = lib.makeFunction(name: "mesh_fragment")
            meshDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            meshDesc.depthAttachmentPixelFormat = .depth32Float
            self.meshPipeline = try device.makeRenderPipelineState(descriptor: meshDesc)

            let wireDesc = MTLRenderPipelineDescriptor()
            wireDesc.vertexFunction = lib.makeFunction(name: "mesh_vertex")
            wireDesc.fragmentFunction = lib.makeFunction(name: "mesh_fragment")
            wireDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            wireDesc.colorAttachments[0].isBlendingEnabled = true
            wireDesc.colorAttachments[0].rgbBlendOperation = .add
            wireDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            wireDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            wireDesc.depthAttachmentPixelFormat = .depth32Float
            self.wirePipeline = try device.makeRenderPipelineState(descriptor: wireDesc)
        } catch {
            NSLog("FlyoverMetalRenderer shader compile failed: \(error)")
            return nil
        }

        let skyD = MTLDepthStencilDescriptor()
        skyD.depthCompareFunction = .always
        skyD.isDepthWriteEnabled = false
        guard let sd = device.makeDepthStencilState(descriptor: skyD) else { return nil }
        self.skyDepthState = sd

        let meshD = MTLDepthStencilDescriptor()
        meshD.depthCompareFunction = .less
        meshD.isDepthWriteEnabled = true
        guard let md = device.makeDepthStencilState(descriptor: meshD) else { return nil }
        self.meshDepthState = md

        let wireD = MTLDepthStencilDescriptor()
        wireD.depthCompareFunction = .lessEqual
        wireD.isDepthWriteEnabled = false
        guard let wd = device.makeDepthStencilState(descriptor: wireD) else { return nil }
        self.wireDepthState = wd

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .linear
        sampDesc.maxAnisotropy = 8
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        guard let s = device.makeSamplerState(descriptor: sampDesc) else { return nil }
        self.sampler = s

        let fbDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 2, height: 2, mipmapped: false
        )
        fbDesc.usage = .shaderRead
        guard let fb = device.makeTexture(descriptor: fbDesc) else { return nil }
        let gray: [UInt8] = [
            190, 195, 205, 255, 190, 195, 205, 255,
            190, 195, 205, 255, 190, 195, 205, 255,
        ]
        fb.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: gray, bytesPerRow: 8)
        self.fallbackTexture = fb

        super.init()
    }

    func snapCamera(yawDeg: Float, pitchDeg: Float, distance: Float, target: SIMD3<Float>) {
        targetYawDeg = yawDeg
        targetPitchDeg = pitchDeg
        targetDistance = distance
        targetFocusEnu = target
        smoothYawDeg = yawDeg
        smoothPitchDeg = pitchDeg
        smoothDistance = distance
        smoothFocusEnu = target
    }

    func uploadTilesIfNeeded(_ tiles: [FfiFlyoverTileMesh], revision: UInt64) {
        guard revision != uploadedRevision else { return }
        uploadedRevision = revision

        var uploaded: [GPUTile] = []
        uploaded.reserveCapacity(tiles.count)

        let mipCmdBuf = commandQueue.makeCommandBuffer()
        let blit = mipCmdBuf?.makeBlitCommandEncoder()

        for tile in tiles {
            var texMap: [UInt32: MTLTexture] = [:]
            for atlas in tile.atlases {
                let w = Int(atlas.width)
                let h = Int(atlas.height)
                guard w > 0, h > 0, atlas.rgbaBytes.count >= w * h * 4 else { continue }
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .managed
                guard let tex = device.makeTexture(descriptor: desc) else { continue }
                atlas.rgbaBytes.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        tex.replace(
                            region: MTLRegionMake2D(0, 0, w, h),
                            mipmapLevel: 0,
                            withBytes: base,
                            bytesPerRow: w * 4
                        )
                    }
                }
                blit?.generateMipmaps(for: tex)
                texMap[atlas.index] = tex
            }

            var subs: [GPUSubmesh] = []
            for sub in tile.submeshes {
                guard sub.vertexCount > 0, sub.triangleCount > 0 else { continue }
                guard let posBuf = makeBuffer(from: sub.positionsEnuBytes),
                      let normBuf = makeBuffer(from: sub.normalsEnuBytes),
                      let uvBuf = makeBuffer(from: sub.uvsMetalBytes),
                      let idxBuf = makeBuffer(from: sub.indicesBytes) else {
                    continue
                }
                subs.append(GPUSubmesh(
                    materialIndex: sub.materialIndex,
                    posBuffer: posBuf,
                    normBuffer: normBuf,
                    uvBuffer: uvBuf,
                    indexBuffer: idxBuf,
                    indexCount: Int(sub.triangleCount) * 3
                ))
            }

            if !subs.isEmpty {
                uploaded.append(GPUTile(key: tile.key, submeshes: subs, textures: texMap))
            }
        }

        blit?.endEncoding()
        mipCmdBuf?.commit()
        self.gpuTiles = uploaded
    }

    private func makeBuffer(from data: Data) -> MTLBuffer? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: data.count, options: .storageModeShared)
        }
    }

    private func computeMatrices(aspect: Float) -> (simd_float4x4, simd_float4x4, SIMD3<Float>) {
        let yaw = smoothYawDeg * .pi / 180.0
        let pitch = max(4.0, min(86.0, smoothPitchDeg)) * .pi / 180.0
        let dist = max(25.0, min(6000.0, smoothDistance))

        let fwdH = SIMD3<Float>(sin(yaw), cos(yaw), 0)
        let eye = smoothFocusEnu
            - fwdH * (dist * cos(pitch))
            + SIMD3<Float>(0, 0, dist * sin(pitch))

        let view = lookAt(eye: eye, target: smoothFocusEnu, up: SIMD3<Float>(0, 0, 1))
        let nearZ = max(1.0, dist * 0.008)
        let farZ = max(8000.0, dist * 20.0)
        let proj = perspectiveMetal(fovYRad: 48.0 * .pi / 180.0, aspect: max(aspect, 0.2), near: nearZ, far: farZ)
        let vp = proj * view
        return (vp, vp.inverse, eye)
    }

    private func encodeScene(
        encoder: MTLRenderCommandEncoder,
        width: Float,
        height: Float
    ) {
        let aspect = width / max(height, 1.0)
        let (vp, invVp, eye) = computeMatrices(aspect: aspect)

        let az = sunAzimuthDeg * .pi / 180.0
        let el = sunElevationDeg * .pi / 180.0
        let sunDir = normalize(SIMD3<Float>(
            cos(el) * sin(az),
            cos(el) * cos(az),
            sin(el)
        ))
        let fogDensity: Float = renderMode == .wireframe ? 0.00018 : 0.00028

        var u = SceneUniforms(
            viewProj: vp,
            invViewProj: invVp,
            cameraPosAndFog: SIMD4<Float>(eye.x, eye.y, eye.z, fogDensity),
            sunDirAndMode: SIMD4<Float>(sunDir.x, sunDir.y, sunDir.z, Float(renderMode.rawValue)),
            elevRangeAndSlice: SIMD4<Float>(minUpMeters, maxUpMeters, 0, 0),
            viewportSize: SIMD4<Float>(width, height, 0, 0)
        )

        // 1. Atmospheric sky dome
        encoder.setRenderPipelineState(skyPipeline)
        encoder.setDepthStencilState(skyDepthState)
        encoder.setCullMode(.none)
        encoder.setFragmentBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        // 2. Textured 3D photogrammetry pass
        encoder.setRenderPipelineState(meshPipeline)
        encoder.setDepthStencilState(meshDepthState)
        encoder.setCullMode(.none)
        encoder.setTriangleFillMode(.fill)
        encoder.setFragmentSamplerState(sampler, index: 0)

        for tile in gpuTiles {
            if !matchesHeightFilter(tile.key.h) { continue }
            u.elevRangeAndSlice.z = Float(tile.key.h)
            u.elevRangeAndSlice.w = 0.0
            encoder.setVertexBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 3)
            encoder.setFragmentBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 0)

            for sub in tile.submeshes {
                let tex = tile.textures[sub.materialIndex] ?? tile.textures.values.first ?? fallbackTexture
                encoder.setVertexBuffer(sub.posBuffer, offset: 0, index: 0)
                encoder.setVertexBuffer(sub.normBuffer, offset: 0, index: 1)
                encoder.setVertexBuffer(sub.uvBuffer, offset: 0, index: 2)
                encoder.setFragmentTexture(tex, index: 0)
                encoder.drawIndexedPrimitives(
                    type: .triangle,
                    indexCount: sub.indexCount,
                    indexType: .uint32,
                    indexBuffer: sub.indexBuffer,
                    indexBufferOffset: 0
                )
            }
        }

        // 3. Optional Edgebreaker wireframe overlay pass
        if renderMode == .wireframe {
            encoder.setRenderPipelineState(wirePipeline)
            encoder.setDepthStencilState(wireDepthState)
            encoder.setTriangleFillMode(.lines)
            encoder.setDepthBias(-1.5, slopeScale: -1.5, clamp: -0.002)

            for tile in gpuTiles {
                if !matchesHeightFilter(tile.key.h) { continue }
                u.elevRangeAndSlice.z = Float(tile.key.h)
                u.elevRangeAndSlice.w = 1.0
                encoder.setVertexBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 3)
                encoder.setFragmentBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 0)

                for sub in tile.submeshes {
                    encoder.setVertexBuffer(sub.posBuffer, offset: 0, index: 0)
                    encoder.setVertexBuffer(sub.normBuffer, offset: 0, index: 1)
                    encoder.setVertexBuffer(sub.uvBuffer, offset: 0, index: 2)
                    encoder.drawIndexedPrimitives(
                        type: .triangle,
                        indexCount: sub.indexCount,
                        indexType: .uint32,
                        indexBuffer: sub.indexBuffer,
                        indexBufferOffset: 0
                    )
                }
            }
            encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
            encoder.setTriangleFillMode(.fill)
        }
    }

    private func matchesHeightFilter(_ h: UInt32) -> Bool {
        switch heightFilter {
        case .all: return true
        case .groundOnly: return h == 0
        case .skyscrapersOnly: return h > 0
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastFrameTime, 1.0 / 240.0), 0.1))
        lastFrameTime = now

        if autoOrbit {
            targetYawDeg += 8.0 * dt
            if targetYawDeg > 360 { targetYawDeg -= 360 }
        }

        // Exponential critically-smooth camera damping
        let alpha = 1.0 - exp(-dt * 18.0)
        smoothYawDeg += (targetYawDeg - smoothYawDeg) * alpha
        smoothPitchDeg += (targetPitchDeg - smoothPitchDeg) * alpha
        smoothDistance += (targetDistance - smoothDistance) * alpha
        smoothFocusEnu += (targetFocusEnu - smoothFocusEnu) * alpha

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
            return
        }

        let sz = view.drawableSize
        encodeScene(encoder: encoder, width: Float(sz.width), height: Float(sz.height))
        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    /// Headless offscreen PNG renderer for automated visual verification (`--render-preview`).
    func renderPreviewPNG(width: Int, height: Int, to url: URL) throws {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .managed

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: width, height: height, mipmapped: false
        )
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private

        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            throw NSError(domain: "Flyover3D", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate offscreen Metal targets"])
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.08, green: 0.12, blue: 0.20, alpha: 1.0)
        pass.depthAttachment.texture = depthTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
            throw NSError(domain: "Flyover3D", code: 2)
        }
        encodeScene(encoder: enc, width: Float(width), height: Float(height))
        enc.endEncoding()

        if let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.synchronize(resource: colorTex)
            blit.endEncoding()
        }
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        colorTex.getBytes(&bgra, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        // Swizzle BGRA -> RGBA
        var rgba = [UInt8](repeating: 0, count: bgra.count)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            rgba[i]     = bgra[i + 2]
            rgba[i + 1] = bgra[i + 1]
            rgba[i + 2] = bgra[i]
            rgba[i + 3] = 255
        }

        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw NSError(domain: "Flyover3D", code: 3)
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "Flyover3D", code: 4)
        }
        try png.write(to: url)
    }
}

private func lookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
    let f = normalize(target - eye)
    let r = normalize(cross(f, up))
    let u = cross(r, f)
    return simd_float4x4(columns: (
        SIMD4<Float>(r.x, u.x, -f.x, 0),
        SIMD4<Float>(r.y, u.y, -f.y, 0),
        SIMD4<Float>(r.z, u.z, -f.z, 0),
        SIMD4<Float>(-dot(r, eye), -dot(u, eye), dot(f, eye), 1)
    ))
}

private func perspectiveMetal(fovYRad: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
    let ys = 1.0 / tan(fovYRad * 0.5)
    let xs = ys / aspect
    let zs = far / (near - far)
    let zw = (near * far) / (near - far)
    return simd_float4x4(columns: (
        SIMD4<Float>(xs, 0, 0, 0),
        SIMD4<Float>(0, ys, 0, 0),
        SIMD4<Float>(0, 0, zs, -1),
        SIMD4<Float>(0, 0, zw, 0)
    ))
}

// ---------------- Interactive MTKView Host ----------------

final class FlyoverMTKView: MTKView {
    weak var flyoverRenderer: FlyoverMetalRenderer?
    weak var store: FlyoverStore?
    private var lastDrag: NSPoint?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        lastDrag = convert(event.locationInWindow, from: nil)
        if let store, store.autoOrbit {
            store.autoOrbit = false
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        lastDrag = convert(event.locationInWindow, from: nil)
        if let store, store.autoOrbit {
            store.autoOrbit = false
        }
    }

    override func mouseDragged(with event: NSEvent) {
        handleDrag(event: event, forcePan: event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option))
    }

    override func rightMouseDragged(with event: NSEvent) {
        handleDrag(event: event, forcePan: true)
    }

    private func handleDrag(event: NSEvent, forcePan: Bool) {
        guard let renderer = flyoverRenderer else { return }
        let pt = convert(event.locationInWindow, from: nil)
        defer { lastDrag = pt }
        guard let prev = lastDrag else { return }
        let dx = Float(pt.x - prev.x)
        let dy = Float(pt.y - prev.y)

        if forcePan {
            let yaw = renderer.targetYawDeg * .pi / 180.0
            let fwd = SIMD3<Float>(sin(yaw), cos(yaw), 0)
            let right = SIMD3<Float>(cos(yaw), -sin(yaw), 0)
            let scale = renderer.targetDistance * 0.0022
            renderer.targetFocusEnu -= right * (dx * scale)
            renderer.targetFocusEnu -= fwd * (dy * scale)
        } else {
            renderer.targetYawDeg += dx * 0.35
            renderer.targetPitchDeg = max(6.0, min(85.0, renderer.targetPitchDeg - dy * 0.30))
        }
        syncBackToStore()
    }

    override func scrollWheel(with event: NSEvent) {
        guard let renderer = flyoverRenderer else { return }
        let factor = exp(-Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06))
        renderer.targetDistance = max(30.0, min(5000.0, renderer.targetDistance * factor))
        syncBackToStore()
    }

    override func magnify(with event: NSEvent) {
        guard let renderer = flyoverRenderer else { return }
        let factor = exp(-Float(event.magnification) * 1.4)
        renderer.targetDistance = max(30.0, min(5000.0, renderer.targetDistance * factor))
        syncBackToStore()
    }

    override func keyDown(with event: NSEvent) {
        guard let renderer = flyoverRenderer, let store else {
            super.keyDown(with: event)
            return
        }
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let yaw = renderer.targetYawDeg * .pi / 180.0
        let fwd = SIMD3<Float>(sin(yaw), cos(yaw), 0)
        let right = SIMD3<Float>(cos(yaw), -sin(yaw), 0)
        let step = max(8.0, renderer.targetDistance * 0.09)

        switch ch {
        case "w":
            renderer.targetFocusEnu += fwd * step
        case "s":
            renderer.targetFocusEnu -= fwd * step
        case "d":
            renderer.targetFocusEnu += right * step
        case "a":
            renderer.targetFocusEnu -= right * step
        case "e":
            renderer.targetFocusEnu.z += step * 0.5
        case "q":
            renderer.targetFocusEnu.z = max(-20, renderer.targetFocusEnu.z - step * 0.5)
        case "r":
            store.resetCamera()
            renderer.snapCamera(
                yawDeg: store.cameraYawDeg,
                pitchDeg: store.cameraPitchDeg,
                distance: store.cameraDistance,
                target: store.cameraTargetEnu
            )
            return
        case " ":
            store.autoOrbit.toggle()
            return
        case "1":
            store.renderMode = .photogrammetry
            return
        case "2":
            store.renderMode = .xrayOctree
            return
        case "3":
            store.renderMode = .wireframe
            return
        case "4":
            store.renderMode = .elevation
            return
        case "h":
            let nextRaw = (store.heightFilter.rawValue + 1) % FlyoverHeightFilter.allCases.count
            store.heightFilter = FlyoverHeightFilter(rawValue: nextRaw) ?? .all
            return
        case "m":
            store.showMapSidebar.toggle()
            return
        default:
            super.keyDown(with: event)
            return
        }
        syncBackToStore()
    }

    private func syncBackToStore() {
        guard let renderer = flyoverRenderer, let store else { return }
        store.cameraYawDeg = renderer.targetYawDeg
        store.cameraPitchDeg = renderer.targetPitchDeg
        store.cameraDistance = renderer.targetDistance
        store.cameraTargetEnu = renderer.targetFocusEnu
    }
}

struct FlyoverMetalViewport: NSViewRepresentable {
    @ObservedObject var store: FlyoverStore

    final class Coordinator {
        var renderer: FlyoverMetalRenderer?
        var lastAnchorLat: Double = .nan
        var lastAnchorLon: Double = .nan
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FlyoverMTKView {
        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = FlyoverMetalRenderer(device: device) else {
            return FlyoverMTKView()
        }
        let view = FlyoverMTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColor(red: 0.08, green: 0.12, blue: 0.20, alpha: 1.0)
        view.preferredFramesPerSecond = 120
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.delegate = renderer
        view.flyoverRenderer = renderer
        view.store = store

        renderer.snapCamera(
            yawDeg: store.cameraYawDeg,
            pitchDeg: store.cameraPitchDeg,
            distance: store.cameraDistance,
            target: store.cameraTargetEnu
        )
        context.coordinator.renderer = renderer
        context.coordinator.lastAnchorLat = store.anchorLat
        context.coordinator.lastAnchorLon = store.anchorLon
        return view
    }

    func updateNSView(_ view: FlyoverMTKView, context: Context) {
        guard let renderer = context.coordinator.renderer else { return }
        view.store = store
        renderer.renderMode = store.renderMode
        renderer.heightFilter = store.heightFilter
        renderer.autoOrbit = store.autoOrbit
        renderer.sunAzimuthDeg = store.sunAzimuthDeg
        renderer.sunElevationDeg = store.sunElevationDeg

        let span = store.elevationSpanMeters
        renderer.minUpMeters = span.0
        renderer.maxUpMeters = span.1

        // Snap camera when switching cities/presets
        if context.coordinator.lastAnchorLat != store.anchorLat
            || context.coordinator.lastAnchorLon != store.anchorLon {
            context.coordinator.lastAnchorLat = store.anchorLat
            context.coordinator.lastAnchorLon = store.anchorLon
            renderer.snapCamera(
                yawDeg: store.cameraYawDeg,
                pitchDeg: store.cameraPitchDeg,
                distance: store.cameraDistance,
                target: store.cameraTargetEnu
            )
        }

        renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
    }
}
