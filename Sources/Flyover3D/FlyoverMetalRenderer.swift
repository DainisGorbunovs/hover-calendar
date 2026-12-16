import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import HoverCalendarKit
import Metal
import MetalKit
import SwiftUI
import Vision
import simd

/// Exact 6-DoF camera pose in local ENU coordinates (`+X=East, +Y=North, +Z=Up`).
struct FreeCameraPose: Equatable {
    var eye: SIMD3<Float>
    var forward: SIMD3<Float>
    var right: SIMD3<Float>
    var up: SIMD3<Float>
    var fovYDeg: Float

    static func fromYawPitchRoll(
        eye: SIMD3<Float>,
        yawDeg: Float,
        pitchDeg: Float,
        rollDeg: Float = 0,
        fovYDeg: Float = 48
    ) -> FreeCameraPose {
        let yaw = yawDeg * .pi / 180.0
        let pitch = pitchDeg * .pi / 180.0
        let roll = rollDeg * .pi / 180.0
        let fwd = normalize(SIMD3<Float>(
            sin(yaw) * cos(pitch),
            cos(yaw) * cos(pitch),
            sin(pitch)
        ))
        let worldUp = SIMD3<Float>(0, 0, 1)
        let right0 = normalize(cross(fwd, worldUp))
        let up0 = cross(right0, fwd)
        let right = normalize(right0 * cos(roll) + up0 * sin(roll))
        let up = normalize(up0 * cos(roll) - right0 * sin(roll))
        return FreeCameraPose(eye: eye, forward: fwd, right: right, up: up, fovYDeg: fovYDeg)
    }

    var yawDeg: Float {
        var y = atan2(forward.x, forward.y) * 180.0 / .pi
        if y < 0 { y += 360 }
        return y
    }

    var pitchDeg: Float {
        asin(max(-1, min(1, forward.z))) * 180.0 / .pi
    }
}

/// 3D street-level Look Around capture orb draped into the Flyover ENU coordinate frame.
struct StreetCaptureNode: Identifiable {
    let id: UInt64
    let stop: FfiMuninStop
    let positionEnu: SIMD3<Float>
    let colorRgb: SIMD3<Float>
}

/// Decoded Look Around panorama textures + calibration uploaded for live overlay in Flyover 3D.
struct ActiveStreetPano {
    let stop: FfiMuninStop
    let eyeEnu: SIMD3<Float>
    let altWgs84M: Double
    let textures: [MTLTexture?]
}

/// Dual-target offscreen render result (RGB + exact per-pixel ENU World-XYZ).
struct MetalGBufferCapture {
    let width: Int
    let height: Int
    /// Top-down RGBA8 bytes (`4 * width * height`).
    let rgba: Data
    /// Top-down little-endian `SIMD4<Float>` (`[E, N, U, valid]`, `16 * width * height` bytes).
    let worldXyzBytes: Data
    let validFraction: Float
    /// 25th-percentile distance (meters) from camera eye to visible surfaces (rejects cameras stuck inside buildings).
    let nearDepthP25: Float
    let cgImage: CGImage
}

private let flyoverMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct SceneUniforms {
    float4x4 viewProj;
    float4x4 invViewProj;
    float4 cameraPosAndFog;     // xyz = eye ENU, w = fog density
    float4 sunDirAndMode;       // xyz = unit sun dir, w = renderMode (0=3D, 1=4D-h, 2=Wire, 3=Elev)
    float4 elevRangeAndSlice;   // x = minUp, y = maxUp, z = hSlice (0,1,2..), w = wirePass (0 or 1)
    float4 viewportSize;        // x = width, y = height, z = overlayAlpha, w = aspect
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
    float3 c0 = float3(0.10, 0.21, 0.48);
    float3 c1 = float3(0.14, 0.62, 0.68);
    float3 c2 = float3(0.55, 0.82, 0.36);
    float3 c3 = float3(0.98, 0.72, 0.18);
    float3 c4 = float3(0.95, 0.26, 0.32);
    if (t < 0.25) return mix(c0, c1, t / 0.25);
    if (t < 0.50) return mix(c1, c2, (t - 0.25) / 0.25);
    if (t < 0.75) return mix(c2, c3, (t - 0.50) / 0.25);
    return mix(c3, c4, (t - 0.75) / 0.25);
}

static inline float4 shadeMeshFragment(
    MeshOut in,
    constant SceneUniforms& u,
    texture2d<float> atlasTex,
    sampler atlasSamp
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
    float3 light = mix(float3(0.82, 0.87, 0.95), float3(1.05, 1.04, 1.00), hemi) * (0.85 + 0.25 * ndl);

    float3 shadedLin;
    if (mode == 0) {
        shadedLin = texLin * light;
    } else if (mode == 1) {
        float lum = dot(texLin, float3(0.2126, 0.7152, 0.0722));
        float3 sliceTint = (hSlice == 0)
            ? float3(0.20, 0.44, 0.78)
            : (hSlice == 1 ? float3(1.00, 0.54, 0.08) : float3(0.96, 0.18, 0.56));
        float3 base = mix(sliceTint * (0.45 + 0.75 * sqrt(max(lum, 0.01))), texLin * sliceTint * 1.4, 0.35);
        shadedLin = base * (0.75 + 0.40 * ndl);
    } else if (mode == 2) {
        float lum = dot(texLin, float3(0.2126, 0.7152, 0.0722));
        shadedLin = float3(0.05, 0.08, 0.13) + texLin * 0.16 + float3(0.06, 0.10, 0.16) * (ndl * 0.5 + lum * 0.25);
    } else {
        float t = (in.worldPos.z - u.elevRangeAndSlice.x) / max(u.elevRangeAndSlice.y - u.elevRangeAndSlice.x, 1.0);
        float3 ramp = pow(elevationRamp(t), float3(2.2));
        float lum = dot(texLin, float3(0.2126, 0.7152, 0.0722));
        shadedLin = ramp * (0.62 + 0.35 * sqrt(max(lum, 0.01))) * (0.76 + 0.35 * ndl);
    }

    float fogAmount = 1.0 - exp(-dist * u.cameraPosAndFog.w);
    fogAmount = clamp(fogAmount * 0.85, 0.0, 0.82);
    float3 fogSkySrgb = skyColorForDir(normalize(float3(viewDir.x, viewDir.y, max(viewDir.z, 0.02))), sunDir);
    float3 fogSkyLin = pow(max(fogSkySrgb, 0.0), float3(2.2));

    float3 outLin = mix(shadedLin, fogSkyLin, fogAmount);
    float3 outSrgb = pow(max(outLin, 0.0), float3(1.0 / 2.2));
    return float4(outSrgb, 1.0);
}

fragment float4 mesh_fragment(
    MeshOut in [[stage_in]],
    constant SceneUniforms& u [[buffer(0)]],
    texture2d<float> atlasTex [[texture(0)]],
    sampler atlasSamp [[sampler(0)]]
) {
    return shadeMeshFragment(in, u, atlasTex, atlasSamp);
}

// ---------------- Watertight 4K Projective Street Re-Texturing + Free-Space Carving + TSDF Fused Street ----------------

struct StreetProjUniforms {
    float4 meta;       // x = global facade blend (0..1), y = active stop count (0..8), z = ground street blend (0..1), w = carveEnable (0 or 1)
    float4 aerialTone; // xyz = linear RGB exposure/WB gain matching C3M z20 to Look Around, w = unused
    float4 stopEye[8]; // xyz = stop eye ENU, w = proximity boost
    float4 stopGain[8];// xyz = per-stop linear RGB exposure equalization gain, w = unused
};

static inline float4 sampleDualDepth(
    int k,
    float3 dir,
    sampler nearestSamp,
    texturecube<float> d0, texturecube<float> d1, texturecube<float> d2, texturecube<float> d3,
    texturecube<float> d4, texturecube<float> d5, texturecube<float> d6, texturecube<float> d7
) {
    if (k == 0) return d0.sample(nearestSamp, dir);
    if (k == 1) return d1.sample(nearestSamp, dir);
    if (k == 2) return d2.sample(nearestSamp, dir);
    if (k == 3) return d3.sample(nearestSamp, dir);
    if (k == 4) return d4.sample(nearestSamp, dir);
    if (k == 5) return d5.sample(nearestSamp, dir);
    if (k == 6) return d6.sample(nearestSamp, dir);
    return d7.sample(nearestSamp, dir);
}

static inline float sampleSingleDepth(
    int k,
    float3 dir,
    sampler nearestSamp,
    texturecube<float> m0, texturecube<float> m1, texturecube<float> m2, texturecube<float> m3,
    texturecube<float> m4, texturecube<float> m5, texturecube<float> m6, texturecube<float> m7
) {
    if (k == 0) return m0.sample(nearestSamp, dir).r;
    if (k == 1) return m1.sample(nearestSamp, dir).r;
    if (k == 2) return m2.sample(nearestSamp, dir).r;
    if (k == 3) return m3.sample(nearestSamp, dir).r;
    if (k == 4) return m4.sample(nearestSamp, dir).r;
    if (k == 5) return m5.sample(nearestSamp, dir).r;
    if (k == 6) return m6.sample(nearestSamp, dir).r;
    return m7.sample(nearestSamp, dir).r;
}

static inline float4 sampleColorCube(
    int k,
    float3 dir,
    sampler atlasSamp,
    texturecube<float> c0, texturecube<float> c1, texturecube<float> c2, texturecube<float> c3,
    texturecube<float> c4, texturecube<float> c5, texturecube<float> c6, texturecube<float> c7
) {
    if (k == 0) return c0.sample(atlasSamp, dir);
    if (k == 1) return c1.sample(atlasSamp, dir);
    if (k == 2) return c2.sample(atlasSamp, dir);
    if (k == 3) return c3.sample(atlasSamp, dir);
    if (k == 4) return c4.sample(atlasSamp, dir);
    if (k == 5) return c5.sample(atlasSamp, dir);
    if (k == 6) return c6.sample(atlasSamp, dir);
    return c7.sample(atlasSamp, dir);
}

static inline void resolveConsensusColor(
    int candCount,
    thread const float3* candCol,
    thread const float*  candW,
    float3 fallbackSrgb,
    bool   hasFallbackColor,
    float  ulrSharpness,
    thread float3& outRgb,
    thread float&  outW
) {
    outRgb = float3(0.0);
    outW   = 0.0;
    if (candCount >= 3) {
        float agree[8];
        float bestAgree = 0.0;
        for (int i = 0; i < candCount; ++i) {
            float a = 0.0;
            for (int j = 0; j < candCount; ++j) {
                if (i == j) continue;
                float3 dc = candCol[i] - candCol[j];
                a += exp(-dot(dc, dc) * 16.0);
            }
            agree[i] = a;
            bestAgree = max(bestAgree, a);
        }
        float inlierW[8];
        float maxInlierW = 0.0;
        for (int i = 0; i < candCount; ++i) {
            float rel = agree[i] / max(bestAgree, 1e-4);
            float wCons = smoothstep(0.26, 0.76, rel);
            inlierW[i] = candW[i] * wCons;
            maxInlierW = max(maxInlierW, inlierW[i]);
        }
        if (maxInlierW > 1e-7) {
            // Unstructured Lumigraph sharpening: among consensus inliers, strongly favor the
            // closest, best-aligned stop so street details stay razor-sharp without ghosting!
            for (int i = 0; i < candCount; ++i) {
                if (inlierW[i] <= 1e-7) continue;
                float wi = pow(inlierW[i] / maxInlierW, ulrSharpness) * maxInlierW;
                outRgb += candCol[i] * wi;
                outW   += wi;
            }
        }
    } else if (candCount == 2) {
        float3 d01 = candCol[0] - candCol[1];
        float w0 = candW[0];
        float w1 = candW[1];
        if (hasFallbackColor && dot(d01, d01) > 0.14) {
            float3 e0 = candCol[0] - fallbackSrgb;
            float3 e1 = candCol[1] - fallbackSrgb;
            w0 *= exp(-dot(e0, e0) * 6.0);
            w1 *= exp(-dot(e1, e1) * 6.0);
        }
        float maxW = max(w0, w1);
        if (maxW > 1e-7) {
            float s0 = pow(w0 / maxW, ulrSharpness) * maxW;
            float s1 = pow(w1 / maxW, ulrSharpness) * maxW;
            outRgb = candCol[0] * s0 + candCol[1] * s1;
            outW   = s0 + s1;
        }
    } else if (candCount == 1) {
        outRgb = candCol[0] * candW[0];
        outW   = candW[0];
    }
}

fragment float4 mesh_projective_fragment(
    MeshOut in [[stage_in]],
    constant SceneUniforms& u           [[buffer(0)]],
    constant StreetProjUniforms& sp     [[buffer(1)]],
    texture2d<float> atlasTex           [[texture(0)]],
    texturecube<float> colorCube0       [[texture(1)]],
    texturecube<float> colorCube1       [[texture(2)]],
    texturecube<float> colorCube2       [[texture(3)]],
    texturecube<float> colorCube3       [[texture(4)]],
    texturecube<float> colorCube4       [[texture(5)]],
    texturecube<float> colorCube5       [[texture(6)]],
    texturecube<float> colorCube6       [[texture(7)]],
    texturecube<float> colorCube7       [[texture(8)]],
    texturecube<float> depthCube0       [[texture(9)]],
    texturecube<float> depthCube1       [[texture(10)]],
    texturecube<float> depthCube2       [[texture(11)]],
    texturecube<float> depthCube3       [[texture(12)]],
    texturecube<float> depthCube4       [[texture(13)]],
    texturecube<float> depthCube5       [[texture(14)]],
    texturecube<float> depthCube6       [[texture(15)]],
    texturecube<float> depthCube7       [[texture(16)]],
    sampler atlasSamp                   [[sampler(0)]],
    sampler nearestSamp                 [[sampler(1)]]
) {
    float3 N = normalize(in.normal);
    float3 sunDir = normalize(u.sunDirAndMode.xyz);
    float3 viewVec = in.worldPos - u.cameraPosAndFog.xyz;
    float dist = length(viewVec);
    float3 viewDir = viewVec / max(dist, 1e-4);

    // Orient double-sided C3M triangles toward live viewer for consistent lighting & projection
    if (dot(N, -viewDir) < 0.0) {
        N = -N;
    }

    float3 texSrgb = atlasTex.sample(atlasSamp, clamp(in.uv, 0.001, 0.999)).rgb;
    float3 texLin = pow(max(texSrgb, 0.0), float3(2.2));
    float ndl = max(dot(N, sunDir), 0.0);
    float hemi = 0.5 + 0.5 * clamp(N.z, -1.0, 1.0);
    float3 light = mix(float3(0.82, 0.87, 0.95), float3(1.05, 1.04, 1.00), hemi) * (0.85 + 0.25 * ndl);
    float3 shadedLin = texLin * light;

    bool isC3mTree = (texSrgb.g > texSrgb.r + 0.018 && texSrgb.g > texSrgb.b + 0.032)
                  || (texSrgb.g > 0.12 && texSrgb.g > texSrgb.r * 1.07 && texSrgb.g > texSrgb.b * 1.14);

    int stopCount = int(round(sp.meta.y));
    if (stopCount > 0 && sp.meta.x > 0.005) {
        // Stage 3: Harmonize aerial C3M z20 white balance & exposure smoothly to Look Around daylight!
        shadedLin *= mix(float3(1.0), sp.aerialTone.rgb, sp.meta.x * 0.85);

        float3 candCol[8];
        float  candW[8];
        int    candCount = 0;
        float  maxConf = 0.0;

        // Stage 2: Multi-Stop Free-Space + Sky-Backed Tree Carving (carves fake C3M tree icebergs!)
        int   carveVotes = 0;
        int   skyCarveVotes = 0;
        int   solidVotes = 0;
        float nearestEyeZ = sp.stopEye[0].z;

        for (int k = 0; k < 8; ++k) {
            if (k >= stopCount) break;
            float3 eyeK = sp.stopEye[k].xyz;
            float3 d = in.worldPos - eyeK;
            float r = length(d);
            if (r < 1.2 || r > 84.0) continue;
            float3 rayEnu = d / r;

            // Sample Dual-Depth + Dynamic Mask Cube:
            //   .r = carved C3M occlusion, .g = MCP4 real-world depth,
            //   .b = staticKeepOnC3m (0 on buses/cars/vans/crowds/poles), .a = staticKeepMoving
            float4 dDual = sampleDualDepth(
                k, rayEnu, nearestSamp,
                depthCube0, depthCube1, depthCube2, depthCube3,
                depthCube4, depthCube5, depthCube6, depthCube7
            );
            float rC3mOcc = dDual.r;
            float rMcp4   = dDual.g;
            float dynKeep = dDual.b;

            // Accumulate free-space carving votes above road floor (never carve flat asphalt!)
            if (sp.meta.w > 0.5 && r >= 1.5 && r <= 42.0 && rayEnu.z > -0.28 && in.worldPos.z > eyeK.z - 1.35) {
                float solidTol = isC3mTree ? 0.85 : 1.35;
                float carveMargin = isC3mTree ? 0.85 : 1.15;
                if (rMcp4 > 1.5) {
                    if (abs(r - rMcp4) <= solidTol) {
                        solidVotes++;
                    } else if (r < rMcp4 - carveMargin) {
                        carveVotes++;
                    }
                } else if (isC3mTree && rayEnu.z > -0.06 && r <= 30.0) {
                    // Open-sky / non-foliage free-space witness: catches protruding C3M tree prisms
                    // sticking into open sky or in front of distant skyscrapers where MCP4 has no hit!
                    float4 probeCol = sampleColorCube(
                        k, rayEnu, atlasSamp,
                        colorCube0, colorCube1, colorCube2, colorCube3,
                        colorCube4, colorCube5, colorCube6, colorCube7
                    );
                    if (probeCol.a > 0.5) {
                        bool seesGreenLeaves = (probeCol.g > probeCol.r + 0.022 && probeCol.g > probeCol.b + 0.030);
                        if (!seesGreenLeaves) {
                            skyCarveVotes++;
                            carveVotes++;
                        }
                    }
                }
            }

            // Reject dynamic foreground vehicles/buses/crowds baked into depthCube.b!
            if (dynKeep < 0.45) continue;
            float wDyn = smoothstep(0.45, 0.90, dynKeep);

            // 1. Surface class & facing-normal gate:
            //    Keep spotless car-free & pedestrian-free z20 aerial pavement on flat horizontal
            //    roads & sidewalks (N.z > 0.78), while projecting crisp 4K street photography onto
            //    every building wall, glass lobby, stone fence, curb face, and stair riser!
            bool isGround = (N.z > 0.78 && in.worldPos.z < eyeK.z - 0.35);
            if (isGround && (sp.meta.z < 0.01 || r > 12.0)) continue;

            float facing = dot(N, -rayEnu);
            float minFace = isGround ? 0.28 : 0.14;
            if (facing < minFace) continue;

            // 2. Skip Look Around capture car footprint directly beneath stop mast
            if (rayEnu.z < -0.68 && r < 3.6) continue;

            // 3a. Reject surfaces hidden behind another building from stop_k's viewpoint
            float occBias = isGround ? max(1.0, 0.08 * r) : max(2.0, 0.07 * r);
            if (r > rC3mOcc + occBias) continue;

            // 3b. Reject foreground blockers, open sky, & cross-year construction mismatches
            if (rMcp4 < 0.8) continue;
            float depthDiff = abs(r - rMcp4);
            float maxDiff = isGround ? max(0.85, 0.10 * r) : max(4.2, 0.24 * r);
            if (depthDiff > maxDiff) continue;
            float wDepth = 1.0 - smoothstep(maxDiff * 0.42, maxDiff, depthDiff);

            // 3c. Silhouette-edge guard: sample ±0.55° horizontal tangent in depthCube
            float3 horizTan = normalize(float3(-rayEnu.y, rayEnu.x, 0.0) + float3(1e-5, 0.0, 0.0));
            float4 dL = sampleDualDepth(
                k, normalize(rayEnu - horizTan * 0.0095), nearestSamp,
                depthCube0, depthCube1, depthCube2, depthCube3,
                depthCube4, depthCube5, depthCube6, depthCube7
            );
            float4 dR = sampleDualDepth(
                k, normalize(rayEnu + horizTan * 0.0095), nearestSamp,
                depthCube0, depthCube1, depthCube2, depthCube3,
                depthCube4, depthCube5, depthCube6, depthCube7
            );
            float wEdge = 1.0;
            if (min(dL.r, dR.r) < r - max(3.5, 0.18 * r)) wEdge *= 0.25;
            if (dL.g < 0.8 || dR.g < 0.8) wEdge *= 0.35;
            if (min(dL.b, dR.b) < 0.45) wEdge *= 0.35;

            // 4. Sample hardware-mipmapped 4K Look Around cubemap (alpha = Vision person + car mask!)
            float4 sCol = sampleColorCube(
                k, rayEnu, atlasSamp,
                colorCube0, colorCube1, colorCube2, colorCube3,
                colorCube4, colorCube5, colorCube6, colorCube7
            );
            if (sCol.a < 0.68) continue;
            float wMask = smoothstep(0.68, 0.96, sCol.a) * wDyn;

            // Per-stop exposure & white-balance equalization so seams between sunlit/shaded stops vanish!
            float3 eqLin = pow(max(sCol.rgb, 0.0), float3(2.2)) * sp.stopGain[k].rgb;
            float3 eqSrgb = clamp(pow(max(eqLin, 0.0), float3(1.0 / 2.2)), 0.0, 1.0);

            // 4b. Chromatic-consistency guard against car-free C3M z20:
            //     Even when Apple stripped a passing red London bus from MCP4 depth, its bright red
            //     hue contradicts the white/grey/blue-glass C3M building behind it -> reject cleanly!
            float3 c3mChroma  = texSrgb - float3(dot(texSrgb, float3(0.299, 0.587, 0.114)));
            float3 candChroma = eqSrgb  - float3(dot(eqSrgb,  float3(0.299, 0.587, 0.114)));
            float chromaDiff  = length(candChroma - c3mChroma);
            float wChroma     = 1.0 - smoothstep(0.14, 0.25, chromaDiff);
            if (wChroma < 0.02) continue;

            // 5. Prevent bright overcast/blue sky between branches from projecting onto green C3M tree crowns
            if (isC3mTree) {
                float sMax = max(eqSrgb.r, max(eqSrgb.g, eqSrgb.b));
                float sMin = min(eqSrgb.r, min(eqSrgb.g, eqSrgb.b));
                float sSat = sMax - sMin;
                float sLum = dot(eqSrgb, float3(0.299, 0.587, 0.114));
                if ((sLum > 0.56 && sSat < 0.24) || (eqSrgb.b > eqSrgb.r + 0.07 && eqSrgb.b > 0.42)) continue;
            }

            float wFace  = isGround ? smoothstep(0.28, 0.48, facing) : smoothstep(0.14, 0.38, facing);
            float wRange = isGround
                ? (1.0 - smoothstep(7.0, 12.0, r)) * sp.meta.z
                : (1.0 - smoothstep(52.0, 82.0, r));
            float wTree  = isC3mTree ? 0.45 : 1.0;
            float align  = max(0.0, dot(viewDir, rayEnu));
            float wView  = 0.15 + 0.85 * pow(align, 4.0);
            float wDist  = 1.0 / (1.0 + 0.015 * r * r);
            float w = sp.stopEye[k].w * wDist * wFace * wRange * wDepth * wEdge * wMask * wChroma * wView;

            if (w > 1e-6 && candCount < 8) {
                candCol[candCount] = eqSrgb;
                candW[candCount]   = w;
                candCount++;
                maxConf = max(maxConf, wFace * wRange * wDepth * wEdge * wMask * wChroma * wTree);
            }
        }

        // Execute multi-stop free-space carve strictly on fake protruding C3M tree prisms (up to +15 m)!
        // Never carve architectural stone/glass walls -> guarantees ZERO sky holes in buildings!
        if (sp.meta.w > 0.5 && solidVotes == 0 && isC3mTree) {
            bool carveTreePrism = (in.worldPos.z < nearestEyeZ + 15.0) && (carveVotes >= 2);
            if (carveTreePrism) {
                discard_fragment();
            }
        }

        float3 projRgb;
        float  projW;
        resolveConsensusColor(candCount, candCol, candW, texSrgb, true, 1.65, projRgb, projW);

        if (projW > 1e-5) {
            float3 streetSrgb = clamp(projRgb / projW, 0.0, 1.0);
            float3 streetLin = pow(max(streetSrgb, 0.0), float3(2.2));
            float blend = clamp(maxConf * sp.meta.x, 0.0, 1.0);
            shadedLin = mix(shadedLin, streetLin, blend);
        }
    }

    float fogAmount = 1.0 - exp(-dist * u.cameraPosAndFog.w);
    fogAmount = clamp(fogAmount * 0.85, 0.0, 0.82);
    float3 fogSkySrgb = skyColorForDir(normalize(float3(viewDir.x, viewDir.y, max(viewDir.z, 0.02))), sunDir);
    float3 fogSkyLin = pow(max(fogSkySrgb, 0.0), float3(2.2));

    float3 outLin = mix(shadedLin, fogSkyLin, fogAmount);
    float3 outSrgb = pow(max(outLin, 0.0), float3(1.0 / 2.2));
    return float4(outSrgb, 1.0);
}

// ---------------- Watertight Sparse-TSDF Fused Street Mesh Pass ----------------

struct FusedStreetOut {
    float4 position [[position]];
    float3 worldPos;
    float3 normal;
};

vertex FusedStreetOut fused_street_vertex(
    uint vid [[vertex_id]],
    const device packed_float3* positions [[buffer(0)]],
    const device packed_float3* normals   [[buffer(1)]],
    constant SceneUniforms& u             [[buffer(2)]]
) {
    float3 p = float3(positions[vid]);
    FusedStreetOut o;
    o.position = u.viewProj * float4(p, 1.0);
    o.worldPos = p;
    o.normal = float3(normals[vid]);
    return o;
}

fragment float4 fused_street_fragment(
    FusedStreetOut in [[stage_in]],
    constant SceneUniforms& u           [[buffer(0)]],
    constant StreetProjUniforms& sp     [[buffer(1)]],
    texturecube<float> colorCube0       [[texture(1)]],
    texturecube<float> colorCube1       [[texture(2)]],
    texturecube<float> colorCube2       [[texture(3)]],
    texturecube<float> colorCube3       [[texture(4)]],
    texturecube<float> colorCube4       [[texture(5)]],
    texturecube<float> colorCube5       [[texture(6)]],
    texturecube<float> colorCube6       [[texture(7)]],
    texturecube<float> colorCube7       [[texture(8)]],
    texturecube<float> depthCube0       [[texture(9)]],
    texturecube<float> depthCube1       [[texture(10)]],
    texturecube<float> depthCube2       [[texture(11)]],
    texturecube<float> depthCube3       [[texture(12)]],
    texturecube<float> depthCube4       [[texture(13)]],
    texturecube<float> depthCube5       [[texture(14)]],
    texturecube<float> depthCube6       [[texture(15)]],
    texturecube<float> depthCube7       [[texture(16)]],
    sampler atlasSamp                   [[sampler(0)]],
    sampler nearestSamp                 [[sampler(1)]]
) {
    int stopCount = int(round(sp.meta.y));
    if (stopCount <= 0 || sp.meta.x <= 0.05) discard_fragment();

    float3 N = normalize(in.normal);
    float3 sunDir = normalize(u.sunDirAndMode.xyz);
    float3 viewVec = in.worldPos - u.cameraPosAndFog.xyz;
    float dist = length(viewVec);
    float3 viewDir = viewVec / max(dist, 1e-4);
    if (dot(N, -viewDir) < 0.0) {
        N = -N;
    }

    float3 candCol[8];
    float  candW[8];
    int    candCount = 0;

    for (int k = 0; k < 8; ++k) {
        if (k >= stopCount) break;
        float3 eyeK = sp.stopEye[k].xyz;
        float3 d = in.worldPos - eyeK;
        float r = length(d);
        if (r < 1.2 || r > 42.0) continue;
        float3 rayEnu = d / r;

        bool isGround = (N.z > 0.65 && in.worldPos.z < eyeK.z - 0.30);
        if (isGround && (sp.meta.z < 0.02 || r > 24.0)) continue;

        float facing = dot(N, -rayEnu);
        float minFace = isGround ? 0.10 : 0.12;
        if (facing < minFace) continue;
        if (rayEnu.z < -0.68 && r < 3.6) continue;

        float4 dDual = sampleDualDepth(
            k, rayEnu, nearestSamp,
            depthCube0, depthCube1, depthCube2, depthCube3,
            depthCube4, depthCube5, depthCube6, depthCube7
        );
        float rMcp4 = dDual.g;
        float dynKeep = dDual.a; // moving-traffic + road-lane vehicle mask (safe inside carved tree gaps!)
        if (rMcp4 < 0.8 || dynKeep < 0.45) continue;
        float depthDiff = abs(r - rMcp4);
        float maxDiff = isGround ? max(1.35, 0.15 * r) : max(2.2, 0.16 * r);
        if (depthDiff > maxDiff) continue;

        float4 sCol = sampleColorCube(
            k, rayEnu, atlasSamp,
            colorCube0, colorCube1, colorCube2, colorCube3,
            colorCube4, colorCube5, colorCube6, colorCube7
        );
        if (sCol.a < 0.72) continue;

        float3 eqLin = pow(max(sCol.rgb, 0.0), float3(2.2)) * sp.stopGain[k].rgb;
        float3 eqSrgb = clamp(pow(max(eqLin, 0.0), float3(1.0 / 2.2)), 0.0, 1.0);

        // Suppress overcast & blue sky-through-branches snow on upper TSDF foliage/edges
        float3 horizTan = normalize(float3(-rayEnu.y, rayEnu.x, 0.0) + float3(1e-5, 0.0, 0.0));
        float4 dL = sampleDualDepth(
            k, normalize(rayEnu - horizTan * 0.011), nearestSamp,
            depthCube0, depthCube1, depthCube2, depthCube3,
            depthCube4, depthCube5, depthCube6, depthCube7
        );
        float4 dR = sampleDualDepth(
            k, normalize(rayEnu + horizTan * 0.011), nearestSamp,
            depthCube0, depthCube1, depthCube2, depthCube3,
            depthCube4, depthCube5, depthCube6, depthCube7
        );
        if ((dL.g < 0.8 || dR.g < 0.8) && in.worldPos.z > eyeK.z + 1.4) {
            float sMax = max(eqSrgb.r, max(eqSrgb.g, eqSrgb.b));
            float sMin = min(eqSrgb.r, min(eqSrgb.g, eqSrgb.b));
            float sLum = dot(eqSrgb, float3(0.299, 0.587, 0.114));
            if ((sLum > 0.58 && (sMax - sMin) < 0.22) || (eqSrgb.b > eqSrgb.r + 0.07 && eqSrgb.b > 0.42)) continue;
        }

        float wDepth = 1.0 - smoothstep(maxDiff * 0.4, maxDiff, depthDiff);
        float wFace  = smoothstep(minFace, minFace + 0.22, facing);
        float wRange = 1.0 - smoothstep(24.0, 40.0, r);
        float wMask  = smoothstep(0.72, 0.96, sCol.a) * smoothstep(0.45, 0.90, dynKeep);
        float align  = max(0.0, dot(viewDir, rayEnu));
        float wView  = 0.08 + 0.92 * pow(align, 6.0);
        float wDist  = 1.0 / (1.0 + 0.016 * r * r);
        float w = sp.stopEye[k].w * wDist * wFace * wRange * wDepth * wMask * wView;
        if (w > 1e-6 && candCount < 8) {
            candCol[candCount] = eqSrgb;
            candW[candCount]   = w;
            candCount++;
        }
    }

    float3 projRgb;
    float  projW;
    resolveConsensusColor(candCount, candCol, candW, float3(0.5), false, 2.2, projRgb, projW);
    if (projW <= 1e-5) discard_fragment();

    float3 streetSrgb = clamp(projRgb / projW, 0.0, 1.0);
    // Reject residual bright overcast or blue sky fringe on upper fused canopy shells
    if (in.worldPos.z > sp.stopEye[0].z + 2.2) {
        float lum = dot(streetSrgb, float3(0.299, 0.587, 0.114));
        float sat = max(streetSrgb.r, max(streetSrgb.g, streetSrgb.b)) - min(streetSrgb.r, min(streetSrgb.g, streetSrgb.b));
        if ((lum > 0.78 && sat < 0.10) || (streetSrgb.b > streetSrgb.r + 0.08 && streetSrgb.b > 0.48)) discard_fragment();
    }
    float3 shadedLin = pow(max(streetSrgb, 0.0), float3(2.2));

    float fogAmount = 1.0 - exp(-dist * u.cameraPosAndFog.w);
    fogAmount = clamp(fogAmount * 0.85, 0.0, 0.82);
    float3 fogSkySrgb = skyColorForDir(normalize(float3(viewDir.x, viewDir.y, max(viewDir.z, 0.02))), sunDir);
    float3 fogSkyLin = pow(max(fogSkySrgb, 0.0), float3(2.2));
    float3 outLin = mix(shadedLin, fogSkyLin, fogAmount);
    return float4(pow(max(outLin, 0.0), float3(1.0 / 2.2)), 1.0);
}

// ---------------- Dual-Target G-Buffer (Color + Exact ENU World-XYZ) ----------------

struct GBufferOut {
    float4 color    [[color(0)]];
    float4 worldXyz [[color(1)]];
};

fragment GBufferOut gbuffer_sky_fragment(SkyOut in [[stage_in]], constant SceneUniforms& u [[buffer(0)]]) {
    float4 nearClip = float4(in.ndc.x, in.ndc.y, 0.0, 1.0);
    float4 farClip  = float4(in.ndc.x, in.ndc.y, 1.0, 1.0);
    float4 pNear = u.invViewProj * nearClip;
    float4 pFar  = u.invViewProj * farClip;
    float3 wNear = pNear.xyz / max(abs(pNear.w), 1e-6);
    float3 wFar  = pFar.xyz  / max(abs(pFar.w),  1e-6);
    float3 dir = normalize(wFar - wNear);
    GBufferOut o;
    o.color = float4(skyColorForDir(dir, normalize(u.sunDirAndMode.xyz)), 1.0);
    o.worldXyz = float4(0.0, 0.0, 0.0, 0.0);
    return o;
}

fragment GBufferOut gbuffer_mesh_fragment(
    MeshOut in [[stage_in]],
    constant SceneUniforms& u [[buffer(0)]],
    texture2d<float> atlasTex [[texture(0)]],
    sampler atlasSamp [[sampler(0)]]
) {
    GBufferOut o;
    o.color = shadeMeshFragment(in, u, atlasTex, atlasSamp);
    o.worldXyz = float4(in.worldPos, 1.0);
    return o;
}

// ---------------- 3D Look Around Street Capture Orbs ----------------

struct OrbInstance {
    float4 posAndSize; // xyz = ENU position, w = point size px
    float4 color;      // rgb + alpha
};

struct OrbOut {
    float4 position [[position]];
    float pointSize [[point_size]];
    float4 color;
};

vertex OrbOut orb_vertex(
    uint vid [[vertex_id]],
    const device OrbInstance* orbs [[buffer(0)]],
    constant SceneUniforms& u      [[buffer(1)]]
) {
    OrbInstance orb = orbs[vid];
    OrbOut o;
    float4 clip = u.viewProj * float4(orb.posAndSize.xyz, 1.0);
    o.position = clip;
    float dist = max(length(orb.posAndSize.xyz - u.cameraPosAndFog.xyz), 15.0);
    o.pointSize = clamp(orb.posAndSize.w * (620.0 / dist), 11.0, 30.0);
    o.color = float4(orb.color.rgb, orb.color.a * u.viewportSize.z);
    return o;
}

fragment float4 orb_fragment(OrbOut in [[stage_in]], float2 pcoord [[point_coord]]) {
    float2 d = pcoord * 2.0 - 1.0;
    float r2 = dot(d, d);
    if (r2 > 1.0) discard_fragment();
    float r = sqrt(r2);
    // Crisp dark rim -> bright white ring -> vivid color core for high contrast on both bright roofs & dark asphalt
    float core = 1.0 - smoothstep(0.0, 0.56, r);
    float whiteRing = smoothstep(0.50, 0.64, r) * (1.0 - smoothstep(0.72, 0.84, r));
    float darkRim = smoothstep(0.78, 0.92, r);
    float3 col = mix(in.color.rgb, float3(1.0), core * 0.35 + whiteRing * 0.92);
    col = mix(col, float3(0.04, 0.08, 0.14), darkRim * 0.85);
    float alpha = (1.0 - smoothstep(0.86, 1.0, r)) * in.color.a;
    return float4(col, alpha);
}

// ---------------- Live Look Around Panorama Blend Overlay ----------------

struct FaceShaderParams {
    float4 right;
    float4 up;
    float4 forward;
    float4 lens; // (invFovS, invFovH, cyRad, valid)
};

struct StreetPanoUniforms {
    float4 enuToRig0;
    float4 enuToRig1;
    float4 enuToRig2;
    FaceShaderParams face[6];
    float4x4 invViewProj;
    float4 blendMeta; // x = alpha, y = valid
};

static inline float4 sampleStreetFace(
    texture2d<float> tex,
    sampler s,
    float3 rayRig,
    FaceShaderParams fp,
    int idx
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
    if (u < 0.0 || u > 1.0 || v < 0.0 || v > 1.0) return float4(0.0);

    float marginU = (idx == 0 || idx == 2) ? 0.032 : 0.045;
    float marginV = (idx < 4) ? 0.045 : 0.065;
    float wx = smoothstep(0.0, marginU, min(u, 1.0 - u));
    float wy = smoothstep(0.0, marginV, min(v, 1.0 - v));
    float w = max(wx * wy, 1e-4);
    if (idx >= 4) w *= 0.28;
    float3 col = tex.sample(s, float2(u, v)).rgb;
    return float4(col * w, w);
}

fragment float4 street_pano_fragment(
    SkyOut in [[stage_in]],
    constant StreetPanoUniforms& pu [[buffer(0)]],
    texture2d<float> f0 [[texture(0)]],
    texture2d<float> f1 [[texture(1)]],
    texture2d<float> f2 [[texture(2)]],
    texture2d<float> f3 [[texture(3)]],
    texture2d<float> f4 [[texture(4)]],
    texture2d<float> f5 [[texture(5)]],
    sampler s [[sampler(0)]]
) {
    if (pu.blendMeta.y < 0.5 || pu.blendMeta.x <= 0.001) discard_fragment();
    float4 pNear = pu.invViewProj * float4(in.ndc.x, in.ndc.y, 0.0, 1.0);
    float4 pFar  = pu.invViewProj * float4(in.ndc.x, in.ndc.y, 1.0, 1.0);
    float3 rayEnu = normalize(pFar.xyz / max(abs(pFar.w), 1e-6) - pNear.xyz / max(abs(pNear.w), 1e-6));
    float3 rayRig = normalize(float3(
        dot(pu.enuToRig0.xyz, rayEnu),
        dot(pu.enuToRig1.xyz, rayEnu),
        dot(pu.enuToRig2.xyz, rayEnu)
    ));
    float4 acc = float4(0.0);
    acc += sampleStreetFace(f0, s, rayRig, pu.face[0], 0);
    acc += sampleStreetFace(f1, s, rayRig, pu.face[1], 1);
    acc += sampleStreetFace(f2, s, rayRig, pu.face[2], 2);
    acc += sampleStreetFace(f3, s, rayRig, pu.face[3], 3);
    acc += sampleStreetFace(f4, s, rayRig, pu.face[4], 4);
    acc += sampleStreetFace(f5, s, rayRig, pu.face[5], 5);
    if (acc.w <= 1e-4) discard_fragment();
    return float4(acc.rgb / acc.w, pu.blendMeta.x);
}

// ---------------- Query Photo Verification Overlay ----------------

struct PhotoOverlayUniforms {
    float4 uvScaleOffset; // xy = scale, zw = offset (aspect-fit)
    float4 alphaMeta;     // x = alpha
};

fragment float4 photo_overlay_fragment(
    SkyOut in [[stage_in]],
    constant PhotoOverlayUniforms& pu [[buffer(0)]],
    texture2d<float> photoTex [[texture(0)]],
    sampler s [[sampler(0)]]
) {
    float2 screenUv = float2(in.ndc.x * 0.5 + 0.5, 0.5 - in.ndc.y * 0.5);
    float2 uv = (screenUv - pu.uvScaleOffset.zw) / max(pu.uvScaleOffset.xy, float2(1e-4));
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) discard_fragment();
    float3 col = photoTex.sample(s, uv).rgb;
    return float4(col, pu.alphaMeta.x);
}

// ---------------- 360° Cubemap Color & Dual-Depth (C3M + MCP4) Baking Shaders ----------------

static inline void accumStreetFaceAlpha(
    texture2d<float> tex,
    sampler s,
    float3 rayRig,
    FaceShaderParams fp,
    int idx,
    thread float3& colAcc,
    thread float&  alphaAcc,
    thread float&  wAcc
) {
    if (fp.lens.w < 0.5) return;
    float3 df = float3(
        dot(fp.right.xyz, rayRig),
        dot(fp.up.xyz, rayRig),
        dot(fp.forward.xyz, rayRig)
    );
    float az = atan2(df.x, df.z);
    float el = asin(clamp(df.y, -1.0, 1.0));
    float u = 0.5 + az * fp.lens.x;
    float v = 0.5 - (el - fp.lens.z) * fp.lens.y;
    if (u < 0.0 || u > 1.0 || v < 0.0 || v > 1.0) return;

    float marginU = (idx == 0 || idx == 2) ? 0.032 : 0.045;
    float marginV = (idx < 4) ? 0.045 : 0.065;
    float wx = smoothstep(0.0, marginU, min(u, 1.0 - u));
    float wy = smoothstep(0.0, marginV, min(v, 1.0 - v));
    float w = max(wx * wy, 1e-4);
    if (idx >= 4) w *= 0.28;
    float4 tc = tex.sample(s, float2(u, v));
    colAcc   += tc.rgb * w;
    alphaAcc += tc.a   * w;
    wAcc     += w;
}

fragment float4 cube_pano_bake_fragment(
    SkyOut in [[stage_in]],
    constant StreetPanoUniforms& pu [[buffer(0)]],
    texture2d<float> f0 [[texture(0)]],
    texture2d<float> f1 [[texture(1)]],
    texture2d<float> f2 [[texture(2)]],
    texture2d<float> f3 [[texture(3)]],
    texture2d<float> f4 [[texture(4)]],
    texture2d<float> f5 [[texture(5)]],
    sampler s [[sampler(0)]]
) {
    float4 pNear = pu.invViewProj * float4(in.ndc.x, in.ndc.y, 0.0, 1.0);
    float4 pFar  = pu.invViewProj * float4(in.ndc.x, in.ndc.y, 1.0, 1.0);
    float3 rayEnu = normalize(pFar.xyz / max(abs(pFar.w), 1e-6) - pNear.xyz / max(abs(pNear.w), 1e-6));
    float3 rayRig = normalize(float3(
        dot(pu.enuToRig0.xyz, rayEnu),
        dot(pu.enuToRig1.xyz, rayEnu),
        dot(pu.enuToRig2.xyz, rayEnu)
    ));
    float3 colAcc = float3(0.0);
    float  alphaAcc = 0.0;
    float  wAcc = 0.0;
    accumStreetFaceAlpha(f0, s, rayRig, pu.face[0], 0, colAcc, alphaAcc, wAcc);
    accumStreetFaceAlpha(f1, s, rayRig, pu.face[1], 1, colAcc, alphaAcc, wAcc);
    accumStreetFaceAlpha(f2, s, rayRig, pu.face[2], 2, colAcc, alphaAcc, wAcc);
    accumStreetFaceAlpha(f3, s, rayRig, pu.face[3], 3, colAcc, alphaAcc, wAcc);
    accumStreetFaceAlpha(f4, s, rayRig, pu.face[4], 4, colAcc, alphaAcc, wAcc);
    accumStreetFaceAlpha(f5, s, rayRig, pu.face[5], 5, colAcc, alphaAcc, wAcc);
    if (wAcc <= 1e-4) return float4(0.0, 0.0, 0.0, 0.0);
    // Smoothly mask out ONLY the Look Around survey car roof directly below the camera mast,
    // while keeping nearby pavement crisp and unpremultiplied RGB intact!
    float carMask = smoothstep(-0.78, -0.65, rayEnu.z);
    float visAlpha = clamp(alphaAcc / wAcc, 0.0, 1.0) * carMask;
    return float4(clamp(colAcc / wAcc, 0.0, 1.0), visAlpha);
}

struct RadialDepthUniforms {
    float4x4 viewProj;
    float4   eyeAndMinR; // xyz = stop eye ENU, w = minimum valid radius (m)
    float4   carveMeta;  // x = carveStopCount (0..8), y = enableCarve (0 or 1), z = nearestEyeZ
    float4   carveEye[8];// xyz = nearby stop eyes for shadow-cube free-space carving
};

struct RadialDepthOut {
    float4 position [[position]];
    float3 relPos;
    float3 worldPos;
};

vertex RadialDepthOut radial_depth_vertex(
    uint vid [[vertex_id]],
    const device packed_float3* positions [[buffer(0)]],
    constant RadialDepthUniforms& u       [[buffer(1)]]
) {
    float3 p = float3(positions[vid]);
    RadialDepthOut o;
    o.position = u.viewProj * float4(p, 1.0);
    o.relPos = p - u.eyeAndMinR.xyz;
    o.worldPos = p;
    return o;
}

fragment float4 radial_depth_c3m_fragment(
    RadialDepthOut in [[stage_in]],
    constant RadialDepthUniforms& u [[buffer(0)]],
    texturecube<float> mcp4Cube0    [[texture(0)]],
    texturecube<float> mcp4Cube1    [[texture(1)]],
    texturecube<float> mcp4Cube2    [[texture(2)]],
    texturecube<float> mcp4Cube3    [[texture(3)]],
    texturecube<float> mcp4Cube4    [[texture(4)]],
    texturecube<float> mcp4Cube5    [[texture(5)]],
    texturecube<float> mcp4Cube6    [[texture(6)]],
    texturecube<float> mcp4Cube7    [[texture(7)]],
    sampler nearestSamp             [[sampler(0)]]
) {
    float rDist = length(in.relPos);
    if (rDist < u.eyeAndMinR.w) discard_fragment();

    // Carve only low roadside tree-curtain blockers (< +4.2 m) where 3+ street stops see > 2.4 m straight through
    int cCount = int(round(u.carveMeta.x));
    if (u.carveMeta.y > 0.5 && cCount >= 3 && in.worldPos.z < u.carveMeta.z + 4.2) {
        int solidVotes = 0;
        int strongCarve = 0;
        for (int k = 0; k < 8; ++k) {
            if (k >= cCount) break;
            float3 eyeK = u.carveEye[k].xyz;
            float3 dk = in.worldPos - eyeK;
            float rk = length(dk);
            if (rk < 1.5 || rk > 34.0) continue;
            float3 dirK = dk / rk;
            if (dirK.z < -0.28 || in.worldPos.z <= eyeK.z - 1.35) continue;
            float rM = sampleSingleDepth(
                k, dirK, nearestSamp,
                mcp4Cube0, mcp4Cube1, mcp4Cube2, mcp4Cube3,
                mcp4Cube4, mcp4Cube5, mcp4Cube6, mcp4Cube7
            );
            if (rM > 1.5) {
                if (abs(rk - rM) <= 1.5) solidVotes++;
                else if (rk < rM - 2.4) strongCarve++;
            }
        }
        if (solidVotes == 0 && strongCarve >= 3) {
            discard_fragment();
        }
    }
    return float4(rDist, 0.0, 0.0, 1.0);
}

fragment float4 radial_depth_mcp4_fragment(
    RadialDepthOut in [[stage_in]],
    constant RadialDepthUniforms& u [[buffer(0)]]
) {
    float rDist = length(in.relPos);
    if (rDist < u.eyeAndMinR.w || rDist > 88.0) discard_fragment();
    return float4(0.0, rDist, 0.0, 1.0);
}

fragment float4 radial_depth_mcp4_single_fragment(
    RadialDepthOut in [[stage_in]],
    constant RadialDepthUniforms& u [[buffer(0)]]
) {
    float rDist = length(in.relPos);
    if (rDist < u.eyeAndMinR.w || rDist > 88.0) discard_fragment();
    return float4(rDist, 0.0, 0.0, 1.0);
}

// ---------------- Multi-Stop Geometric Dynamic Vehicle / Bus / Crowd Mask Pass ----------------

struct DynamicMaskUniforms {
    float4x4 invViewProj;
    float4   selfEyeAndCount; // xyz = self stop eye ENU, w = neighbor count (0..8)
    float4   neighborEye[8];  // xyz = neighbor stop eye ENU, w = valid
};

fragment float4 dynamic_mask_detect_fragment(
    SkyOut in [[stage_in]],
    constant DynamicMaskUniforms& dm [[buffer(0)]],
    texturecube<float> selfDepthCube [[texture(0)]],
    texturecube<float> selfColorCube [[texture(1)]],
    texturecube<float> mcp4Cube0     [[texture(2)]],
    texturecube<float> mcp4Cube1     [[texture(3)]],
    texturecube<float> mcp4Cube2     [[texture(4)]],
    texturecube<float> mcp4Cube3     [[texture(5)]],
    texturecube<float> mcp4Cube4     [[texture(6)]],
    texturecube<float> mcp4Cube5     [[texture(7)]],
    texturecube<float> mcp4Cube6     [[texture(8)]],
    texturecube<float> mcp4Cube7     [[texture(9)]],
    sampler nearestSamp              [[sampler(0)]],
    sampler linearSamp               [[sampler(1)]]
) {
    float4 pNear = dm.invViewProj * float4(in.ndc.x, in.ndc.y, 0.0, 1.0);
    float4 pFar  = dm.invViewProj * float4(in.ndc.x, in.ndc.y, 1.0, 1.0);
    float3 rayEnu = normalize(pFar.xyz / max(abs(pFar.w), 1e-6) - pNear.xyz / max(abs(pNear.w), 1e-6));

    float4 col = selfColorCube.sample(linearSamp, rayEnu);
    // Vision person masks in colorCube.a are ALREADY dilated; don't re-dilate them by another 1.6°
    // or close-up walls/doors behind a pedestrian lose their neighboring-stop backup!

    float2 dSelf = selfDepthCube.sample(nearestSamp, rayEnu).rg;
    float rC3m = dSelf.r;
    float rMcp4 = dSelf.g;
    if (rMcp4 < 0.8 || rMcp4 > 46.0) {
        return float4(1.0, 1.0, 0.0, 1.0);
    }

    float3 selfEye = dm.selfEyeAndCount.xyz;
    float3 P = selfEye + rayEnu * rMcp4;
    // Double-decker buses are ~4.4 m tall (~selfEye.z + 2.1 m); road surface is ~selfEye.z - 2.3 m
    if (P.z > selfEye.z + 2.85 || P.z < selfEye.z - 1.65) {
        return float4(1.0, 1.0, 0.0, 1.0);
    }

    bool isGreenFoliage = (col.g > col.r + 0.025 && col.g > col.b + 0.035);

    int nCount = int(round(dm.selfEyeAndCount.w));
    int passThrough = 0;
    int staticVotes = 0;
    float minRoadDist = length(P.xy - selfEye.xy);

    for (int j = 0; j < 8; ++j) {
        if (j >= nCount) break;
        float3 eyeJ = dm.neighborEye[j].xyz;
        minRoadDist = min(minRoadDist, length(P.xy - eyeJ.xy));
        if (length(eyeJ - selfEye) < 2.2) continue;

        float3 dj = P - eyeJ;
        float rj = length(dj);
        if (rj < 1.5 || rj > 46.0) continue;
        float3 dirj = dj / rj;
        float rMj = sampleSingleDepth(
            j, dirj, nearestSamp,
            mcp4Cube0, mcp4Cube1, mcp4Cube2, mcp4Cube3,
            mcp4Cube4, mcp4Cube5, mcp4Cube6, mcp4Cube7
        );
        if (rMj > 1.2) {
            if (abs(rj - rMj) <= 0.95) {
                staticVotes++;
            } else if (rj < rMj - 1.35) {
                passThrough++;
            }
        }
    }

    bool hasC3m = (rC3m < 9000.0);
    bool inFrontOfC3m = hasC3m && (rMcp4 < rC3m - 1.45);

    // 1. Moving vehicle/crowd witnessed as empty air by 2+ independent neighboring stops
    //    (prevents single-stop glass reflections or close-up recessed doorways from false-masking!)
    bool isMoving = (passThrough >= 2 && staticVotes == 0)
                 || (inFrontOfC3m && passThrough >= 2 && staticVotes <= 1);
    // 2. Stationary vehicle strictly inside the driven lane (< 2.6 m of a stop centerline)
    //    sticking >1.35 m in front of empty car-free C3M z20!
    bool isRoadVehicle = !isGreenFoliage && (minRoadDist < 2.6) && hasC3m && (rMcp4 < rC3m - 1.35);

    float keepStatic = (isMoving || isRoadVehicle) ? 0.0 : 1.0;
    return float4(keepStatic, keepStatic, 0.0, 1.0);
}

fragment float4 dynamic_mask_dilate_fragment(
    SkyOut in [[stage_in]],
    constant DynamicMaskUniforms& dm [[buffer(0)]],
    texturecube<float> rawMaskCube   [[texture(0)]],
    sampler linearSamp               [[sampler(0)]]
) {
    float4 pNear = dm.invViewProj * float4(in.ndc.x, in.ndc.y, 0.0, 1.0);
    float4 pFar  = dm.invViewProj * float4(in.ndc.x, in.ndc.y, 1.0, 1.0);
    float3 rayEnu = normalize(pFar.xyz / max(abs(pFar.w), 1e-6) - pNear.xyz / max(abs(pNear.w), 1e-6));

    float3 refUp = (abs(rayEnu.z) < 0.92) ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    float3 t1 = normalize(cross(rayEnu, refUp));
    float3 t2 = cross(t1, rayEnu);

    // 1.6° seamless 3D cubemap dilation around vehicles/buses/pedestrians so mirrors, roofs & shadows never halo!
    float2 minKeep = rawMaskCube.sample(linearSamp, rayEnu).rg;
    const float rad = 0.028;
    const float2 offsets[12] = {
        float2( 1.0,  0.0), float2(-1.0,  0.0), float2( 0.0,  1.0), float2( 0.0, -1.0),
        float2( 0.71, 0.71), float2(-0.71, 0.71), float2( 0.71,-0.71), float2(-0.71,-0.71),
        float2( 0.5,  0.0), float2(-0.5,  0.0), float2( 0.0,  0.5), float2( 0.0, -0.5)
    };
    for (int i = 0; i < 12; ++i) {
        float3 dir = normalize(rayEnu + (offsets[i].x * rad) * t1 + (offsets[i].y * rad) * t2);
        minKeep = min(minKeep, rawMaskCube.sample(linearSamp, dir).rg);
    }
    // Written into depthCube (.b = keepOnC3m, .a = keepMoving) via writeMask = [.blue, .alpha]
    return float4(0.0, 0.0, minKeep.x, minKeep.y);
}

// ---------------- MCP4 Pinhole Depth Map (used by 3DGS depth & open-sky supervision) ----------------

struct MCP4DepthUniforms {
    float4x4 viewProj;
    float4 camEye;
    float4 camForward;
    float4 stopEye; // xyz = stop eye ENU, w = maxDistM
};

struct MCP4DepthOut {
    float4 position [[position]];
    float  zCam;
    float  rStop;
};

vertex MCP4DepthOut mcp4_depth_vertex(
    uint vid [[vertex_id]],
    const device packed_float3* positions [[buffer(0)]],
    constant MCP4DepthUniforms& u         [[buffer(1)]]
) {
    float3 p = float3(positions[vid]);
    MCP4DepthOut o;
    o.position = u.viewProj * float4(p, 1.0);
    o.zCam = dot(p - u.camEye.xyz, u.camForward.xyz);
    o.rStop = length(p - u.stopEye.xyz);
    return o;
}

fragment float4 mcp4_depth_fragment(MCP4DepthOut in [[stage_in]]) {
    if (in.zCam <= 0.1) discard_fragment();
    float rangeFade = 1.0 - smoothstep(38.0, 56.0, in.rStop);
    return float4(in.zCam, rangeFade, 0.0, 1.0);
}

struct SplatCompositeOut {
    float4 color [[color(0)]];
    float  depth [[depth(any)]];
};

// ---------------- 3D Gaussian Splat Z-Composite Pass ----------------

struct SplatCompositeUniforms {
    float4 meta; // x = alphaScale, y = nearZ, z = farZ, w = standalone (0=Z-composite over Flyover, 1=standalone)
    float4 split; // x = splitX (0..1; pixels right of splitX show Flyover when splitEnabled > 0.5), y = splitEnabled
};

fragment SplatCompositeOut splat_composite_fragment(
    SkyOut in [[stage_in]],
    constant SplatCompositeUniforms& su [[buffer(0)]],
    texture2d<float> splatColorTex [[texture(0)]],
    texture2d<float> splatDepthTex [[texture(1)]],
    sampler colorSamp [[sampler(0)]],
    sampler depthSamp [[sampler(1)]]
) {
    float2 uv = float2(in.ndc.x * 0.5 + 0.5, 0.5 - in.ndc.y * 0.5);
    if (su.split.y > 0.5 && uv.x > su.split.x) {
        discard_fragment();
    }
    float4 sc = splatColorTex.sample(colorSamp, uv);
    // Point-sample r32Float depth so edge pixels NEVER interpolate depth with 0.0 background!
    float zCam = splatDepthTex.sample(depthSamp, uv).r;

    SplatCompositeOut o;
    if (su.meta.w > 0.5) {
        // Standalone photorealistic 3DGS + fitted Look Around sky dome
        o.color = float4(sc.rgb, 1.0);
        o.depth = 0.0001;
        return o;
    }

    // Discard low-alpha wispy floaters & un-premultiply cleanly so edges never halo dark!
    if (sc.a < 0.42 || zCam <= 0.08) {
        discard_fragment();
    }
    float nearZ = su.meta.y;
    float farZ  = su.meta.z;
    float zBiased = max(nearZ + 0.05, zCam - 0.18);
    float ndcZ = (farZ / (farZ - nearZ)) - (nearZ * farZ) / ((farZ - nearZ) * zBiased);
    float3 rgb = clamp(sc.rgb / max(sc.a, 1e-4), 0.0, 1.0);
    o.color = float4(rgb, clamp(sc.a * su.meta.x, 0.0, 1.0));
    o.depth = clamp(ndcZ, 0.0, 0.9999);
    return o;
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

private struct OrbInstance {
    var posAndSize: SIMD4<Float>
    var color: SIMD4<Float>
}

private struct FaceShaderParams {
    var right: SIMD4<Float>
    var up: SIMD4<Float>
    var forward: SIMD4<Float>
    var lens: SIMD4<Float>

    static let empty = FaceShaderParams(
        right: SIMD4<Float>(1, 0, 0, 0),
        up: SIMD4<Float>(0, 1, 0, 0),
        forward: SIMD4<Float>(0, 0, 1, 0),
        lens: SIMD4<Float>(0, 0, 0, 0)
    )
}

private struct StreetPanoUniforms {
    var enuToRig0: SIMD4<Float>
    var enuToRig1: SIMD4<Float>
    var enuToRig2: SIMD4<Float>
    var face0: FaceShaderParams
    var face1: FaceShaderParams
    var face2: FaceShaderParams
    var face3: FaceShaderParams
    var face4: FaceShaderParams
    var face5: FaceShaderParams
    var invViewProj: simd_float4x4
    var blendMeta: SIMD4<Float>
}

private struct PhotoOverlayUniforms {
    var uvScaleOffset: SIMD4<Float>
    var alphaMeta: SIMD4<Float>
}

private struct SplatCompositeUniforms {
    var meta: SIMD4<Float>
    var split: SIMD4<Float>
}

private struct StreetProjUniforms {
    var meta: SIMD4<Float>
    var aerialTone: SIMD4<Float>
    var stopEye0: SIMD4<Float>
    var stopEye1: SIMD4<Float>
    var stopEye2: SIMD4<Float>
    var stopEye3: SIMD4<Float>
    var stopEye4: SIMD4<Float>
    var stopEye5: SIMD4<Float>
    var stopEye6: SIMD4<Float>
    var stopEye7: SIMD4<Float>
    var stopGain0: SIMD4<Float>
    var stopGain1: SIMD4<Float>
    var stopGain2: SIMD4<Float>
    var stopGain3: SIMD4<Float>
    var stopGain4: SIMD4<Float>
    var stopGain5: SIMD4<Float>
    var stopGain6: SIMD4<Float>
    var stopGain7: SIMD4<Float>
}

private struct DynamicMaskUniforms {
    var invViewProj: simd_float4x4
    var selfEyeAndCount: SIMD4<Float>
    var neighborEye0: SIMD4<Float>
    var neighborEye1: SIMD4<Float>
    var neighborEye2: SIMD4<Float>
    var neighborEye3: SIMD4<Float>
    var neighborEye4: SIMD4<Float>
    var neighborEye5: SIMD4<Float>
    var neighborEye6: SIMD4<Float>
    var neighborEye7: SIMD4<Float>
}

private struct RadialDepthUniforms {
    var viewProj: simd_float4x4
    var eyeAndMinR: SIMD4<Float>
    var carveMeta: SIMD4<Float>
    var carveEye0: SIMD4<Float>
    var carveEye1: SIMD4<Float>
    var carveEye2: SIMD4<Float>
    var carveEye3: SIMD4<Float>
    var carveEye4: SIMD4<Float>
    var carveEye5: SIMD4<Float>
    var carveEye6: SIMD4<Float>
    var carveEye7: SIMD4<Float>

    static func plain(viewProj: simd_float4x4, eye: SIMD3<Float>, minR: Float) -> RadialDepthUniforms {
        RadialDepthUniforms(
            viewProj: viewProj,
            eyeAndMinR: SIMD4<Float>(eye.x, eye.y, eye.z, minR),
            carveMeta: .zero,
            carveEye0: .zero, carveEye1: .zero, carveEye2: .zero, carveEye3: .zero,
            carveEye4: .zero, carveEye5: .zero, carveEye6: .zero, carveEye7: .zero
        )
    }
}

private struct GPUFusedStreetMesh {
    let posBuffer: MTLBuffer
    let normBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
    let triangleCount: Int
}

private struct MCP4DepthUniforms {
    var viewProj: simd_float4x4
    var camEye: SIMD4<Float>
    var camForward: SIMD4<Float>
    var stopEye: SIMD4<Float>
}

/// GPU-baked 360° 4K Look Around cubemap + dual-depth (`C3M` carved occlusion + `MCP4` real-world depth)
/// projector used to re-texture watertight Flyover `C3M` 3D buildings & fused TSDF street geometry at 120 FPS!
struct GPUStreetMeshStop {
    let imdataId: UInt64
    let stop: FfiMuninStop
    let eyeEnu: SIMD3<Float>
    let lod: UInt32
    let colorCube: MTLTexture   // 1024x1024x6 (LOD 3) or 1536x1536x6 (LOD 2) mipmapped 4K cubemap
    let depthCube: MTLTexture   // 512x512x6 .rg32Float (.r = carved C3M+TSDF occlusion, .g = MCP4 depth)
    let mcp4Cube: MTLTexture    // 256x256x6 .r32Float read-only MCP4 depth for hazard-free shadow carving
    let posBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
    let rawPositionsBytes: Data // kept for background Rust Sparse-TSDF volumetric street mesh fusion
    let rawIndicesBytes: Data
    let meanFacadeLinRgb: SIMD3<Float>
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
    private let gbufferSkyPipeline: MTLRenderPipelineState
    private let gbufferMeshPipeline: MTLRenderPipelineState
    private let orbPipeline: MTLRenderPipelineState
    private let streetPanoPipeline: MTLRenderPipelineState
    private let photoOverlayPipeline: MTLRenderPipelineState
    private let splatCompositePipeline: MTLRenderPipelineState
    private let mcp4DepthPipeline: MTLRenderPipelineState
    private let projectiveMeshPipeline: MTLRenderPipelineState
    private let fusedStreetPipeline: MTLRenderPipelineState
    private let cubePanoBakePipeline: MTLRenderPipelineState
    private let radialDepthC3mPipeline: MTLRenderPipelineState
    private let radialDepthMcp4Pipeline: MTLRenderPipelineState
    private let radialDepthMcp4SinglePipeline: MTLRenderPipelineState
    private let dynamicMaskDetectPipeline: MTLRenderPipelineState
    private let dynamicMaskDilatePipeline: MTLRenderPipelineState

    /// Shared native Metal 3D Gaussian Splatting engine (rendering & GPU training).
    let splatEngine: GaussianSplatEngine?

    private let skyDepthState: MTLDepthStencilState
    private let meshDepthState: MTLDepthStencilState
    private let c3mMarkStencilDepthState: MTLDepthStencilState
    private let fusedFillStencilDepthState: MTLDepthStencilState
    private let wireDepthState: MTLDepthStencilState
    private let sampler: MTLSamplerState
    private let linearSampler: MTLSamplerState
    private let nearestSampler: MTLSamplerState
    private let fallbackTexture: MTLTexture
    private let fallbackColorCube: MTLTexture
    private let fallbackDepthCube: MTLTexture
    private let fallbackSingleDepthCube: MTLTexture

    // Instant Watertight 4K Projective Street-to-Sky Cubemaps + Sparse-TSDF Fused Street Mesh
    private var streetMeshStops: [UInt64: GPUStreetMeshStop] = [:]
    private var fusedStreetMesh: GPUFusedStreetMesh?
    private var cubeBakeDepthTex: MTLTexture?
    private var tempDynamicMaskCube: MTLTexture?
    private var aerialMeanLinRgb: SIMD3<Float> = SIMD3<Float>(0.28, 0.28, 0.28)
    var showStreetMesh: Bool = true
    var currentStreetMeshStopCount: Int { streetMeshStops.count }
    var fusedStreetTriangleCount: Int { fusedStreetMesh?.triangleCount ?? 0 }

    private var gpuTiles: [GPUTile] = []
    private var uploadedRevision: UInt64 = 0
    private var streetOrbBuffer: MTLBuffer?
    private var streetOrbCount: Int = 0
    private var streetNodesSnapshot: [StreetCaptureNode] = []
    private var uploadedStreetRevision: UInt64 = 0
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()

    // Live state synced from FlyoverStore on main thread
    var renderMode: FlyoverRenderMode = .photogrammetry
    var heightFilter: FlyoverHeightFilter = .all
    var autoOrbit: Bool = false
    var showStreetNodes: Bool = true
    var sunAzimuthDeg: Float = 215
    var sunElevationDeg: Float = 42
    var minUpMeters: Float = 0
    var maxUpMeters: Float = 150

    // Orbit camera state
    var targetYawDeg: Float = 35
    var targetPitchDeg: Float = 30
    var targetDistance: Float = 380
    var targetFocusEnu: SIMD3<Float> = SIMD3<Float>(0, 0, 50)

    var smoothYawDeg: Float = 35
    var smoothPitchDeg: Float = 30
    var smoothDistance: Float = 380
    var smoothFocusEnu: SIMD3<Float> = SIMD3<Float>(0, 0, 50)

    // Optional explicit 6-DoF camera pose (used in Street View mode and Solved Photo Localization mode)
    var freeCameraPose: FreeCameraPose?

    // Live Look Around 360° panorama overlay (when inside a street capture node)
    var activeStreetPano: ActiveStreetPano?
    var streetOverlayAlpha: Float = 0.0

    // Query photo overlay (when verifying a solved 6-DoF localization)
    var queryPhotoTexture: MTLTexture?
    var queryPhotoAspect: Float = 1.5
    var queryPhotoAlpha: Float = 0.0

    // Live 3D Gaussian Splatting display & seamless Street-to-Sky Free-Fly state
    var showGaussianSplat: Bool = true
    var splatStandaloneMode: Bool = false
    var splatBlendAlpha: Float = 1.0
    var splatSplitEnabled: Bool = false
    var splatSplitPosition: Float = 0.55
    var freeFlyActive: Bool = false
    var heldMoveKeys: Set<String> = []
    var shiftBoostHeld: Bool = false
    var freeFlyVelocity: SIMD3<Float> = .zero
    private var cachedSplatTextures: (color: MTLTexture, depth: MTLTexture)?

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
            skyDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            skyDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.skyPipeline = try device.makeRenderPipelineState(descriptor: skyDesc)

            let meshDesc = MTLRenderPipelineDescriptor()
            meshDesc.vertexFunction = lib.makeFunction(name: "mesh_vertex")
            meshDesc.fragmentFunction = lib.makeFunction(name: "mesh_fragment")
            meshDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            meshDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            meshDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.meshPipeline = try device.makeRenderPipelineState(descriptor: meshDesc)

            let wireDesc = MTLRenderPipelineDescriptor()
            wireDesc.vertexFunction = lib.makeFunction(name: "mesh_vertex")
            wireDesc.fragmentFunction = lib.makeFunction(name: "mesh_fragment")
            wireDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            wireDesc.colorAttachments[0].isBlendingEnabled = true
            wireDesc.colorAttachments[0].rgbBlendOperation = .add
            wireDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            wireDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            wireDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            wireDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.wirePipeline = try device.makeRenderPipelineState(descriptor: wireDesc)

            let gSkyDesc = MTLRenderPipelineDescriptor()
            gSkyDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            gSkyDesc.fragmentFunction = lib.makeFunction(name: "gbuffer_sky_fragment")
            gSkyDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            gSkyDesc.colorAttachments[1].pixelFormat = .rgba32Float
            gSkyDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            gSkyDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.gbufferSkyPipeline = try device.makeRenderPipelineState(descriptor: gSkyDesc)

            let gMeshDesc = MTLRenderPipelineDescriptor()
            gMeshDesc.vertexFunction = lib.makeFunction(name: "mesh_vertex")
            gMeshDesc.fragmentFunction = lib.makeFunction(name: "gbuffer_mesh_fragment")
            gMeshDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            gMeshDesc.colorAttachments[1].pixelFormat = .rgba32Float
            gMeshDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            gMeshDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.gbufferMeshPipeline = try device.makeRenderPipelineState(descriptor: gMeshDesc)

            let orbDesc = MTLRenderPipelineDescriptor()
            orbDesc.vertexFunction = lib.makeFunction(name: "orb_vertex")
            orbDesc.fragmentFunction = lib.makeFunction(name: "orb_fragment")
            orbDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            orbDesc.colorAttachments[0].isBlendingEnabled = true
            orbDesc.colorAttachments[0].rgbBlendOperation = .add
            orbDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            orbDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            orbDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            orbDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.orbPipeline = try device.makeRenderPipelineState(descriptor: orbDesc)

            let panoDesc = MTLRenderPipelineDescriptor()
            panoDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            panoDesc.fragmentFunction = lib.makeFunction(name: "street_pano_fragment")
            panoDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            panoDesc.colorAttachments[0].isBlendingEnabled = true
            panoDesc.colorAttachments[0].rgbBlendOperation = .add
            panoDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            panoDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            panoDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            panoDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.streetPanoPipeline = try device.makeRenderPipelineState(descriptor: panoDesc)

            let photoDesc = MTLRenderPipelineDescriptor()
            photoDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            photoDesc.fragmentFunction = lib.makeFunction(name: "photo_overlay_fragment")
            photoDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            photoDesc.colorAttachments[0].isBlendingEnabled = true
            photoDesc.colorAttachments[0].rgbBlendOperation = .add
            photoDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            photoDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            photoDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            photoDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.photoOverlayPipeline = try device.makeRenderPipelineState(descriptor: photoDesc)

            let splatDesc = MTLRenderPipelineDescriptor()
            splatDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            splatDesc.fragmentFunction = lib.makeFunction(name: "splat_composite_fragment")
            splatDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            splatDesc.colorAttachments[0].isBlendingEnabled = true
            splatDesc.colorAttachments[0].rgbBlendOperation = .add
            splatDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            splatDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            splatDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            splatDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.splatCompositePipeline = try device.makeRenderPipelineState(descriptor: splatDesc)

            let mDepthDesc = MTLRenderPipelineDescriptor()
            mDepthDesc.vertexFunction = lib.makeFunction(name: "mcp4_depth_vertex")
            mDepthDesc.fragmentFunction = lib.makeFunction(name: "mcp4_depth_fragment")
            mDepthDesc.colorAttachments[0].pixelFormat = .rg32Float
            mDepthDesc.depthAttachmentPixelFormat = .depth32Float
            self.mcp4DepthPipeline = try device.makeRenderPipelineState(descriptor: mDepthDesc)

            let projMeshDesc = MTLRenderPipelineDescriptor()
            projMeshDesc.vertexFunction = lib.makeFunction(name: "mesh_vertex")
            projMeshDesc.fragmentFunction = lib.makeFunction(name: "mesh_projective_fragment")
            projMeshDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            projMeshDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            projMeshDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.projectiveMeshPipeline = try device.makeRenderPipelineState(descriptor: projMeshDesc)

            let fusedDesc = MTLRenderPipelineDescriptor()
            fusedDesc.vertexFunction = lib.makeFunction(name: "fused_street_vertex")
            fusedDesc.fragmentFunction = lib.makeFunction(name: "fused_street_fragment")
            fusedDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            fusedDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            fusedDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.fusedStreetPipeline = try device.makeRenderPipelineState(descriptor: fusedDesc)

            let cubeBakeDesc = MTLRenderPipelineDescriptor()
            cubeBakeDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            cubeBakeDesc.fragmentFunction = lib.makeFunction(name: "cube_pano_bake_fragment")
            cubeBakeDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
            self.cubePanoBakePipeline = try device.makeRenderPipelineState(descriptor: cubeBakeDesc)

            let rdC3mDesc = MTLRenderPipelineDescriptor()
            rdC3mDesc.vertexFunction = lib.makeFunction(name: "radial_depth_vertex")
            rdC3mDesc.fragmentFunction = lib.makeFunction(name: "radial_depth_c3m_fragment")
            rdC3mDesc.colorAttachments[0].pixelFormat = .rgba16Float
            rdC3mDesc.colorAttachments[0].writeMask = [.red]
            rdC3mDesc.depthAttachmentPixelFormat = .depth32Float
            self.radialDepthC3mPipeline = try device.makeRenderPipelineState(descriptor: rdC3mDesc)

            let rdMcp4Desc = MTLRenderPipelineDescriptor()
            rdMcp4Desc.vertexFunction = lib.makeFunction(name: "radial_depth_vertex")
            rdMcp4Desc.fragmentFunction = lib.makeFunction(name: "radial_depth_mcp4_fragment")
            rdMcp4Desc.colorAttachments[0].pixelFormat = .rgba16Float
            rdMcp4Desc.colorAttachments[0].writeMask = [.green]
            rdMcp4Desc.depthAttachmentPixelFormat = .depth32Float
            self.radialDepthMcp4Pipeline = try device.makeRenderPipelineState(descriptor: rdMcp4Desc)

            let rdMcp4SDesc = MTLRenderPipelineDescriptor()
            rdMcp4SDesc.vertexFunction = lib.makeFunction(name: "radial_depth_vertex")
            rdMcp4SDesc.fragmentFunction = lib.makeFunction(name: "radial_depth_mcp4_single_fragment")
            rdMcp4SDesc.colorAttachments[0].pixelFormat = .r32Float
            rdMcp4SDesc.depthAttachmentPixelFormat = .depth32Float
            self.radialDepthMcp4SinglePipeline = try device.makeRenderPipelineState(descriptor: rdMcp4SDesc)

            let dynDetectDesc = MTLRenderPipelineDescriptor()
            dynDetectDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            dynDetectDesc.fragmentFunction = lib.makeFunction(name: "dynamic_mask_detect_fragment")
            dynDetectDesc.colorAttachments[0].pixelFormat = .rg8Unorm
            self.dynamicMaskDetectPipeline = try device.makeRenderPipelineState(descriptor: dynDetectDesc)

            let dynDilateDesc = MTLRenderPipelineDescriptor()
            dynDilateDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            dynDilateDesc.fragmentFunction = lib.makeFunction(name: "dynamic_mask_dilate_fragment")
            dynDilateDesc.colorAttachments[0].pixelFormat = .rgba16Float
            dynDilateDesc.colorAttachments[0].writeMask = [.blue, .alpha]
            self.dynamicMaskDilatePipeline = try device.makeRenderPipelineState(descriptor: dynDilateDesc)
        } catch {
            NSLog("FlyoverMetalRenderer shader compile failed: \(error)")
            return nil
        }

        self.splatEngine = GaussianSplatEngine(device: device)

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

        // Marks stencil = 1 on every surviving C3M z20 surface (carved tree curtains leave stencil = 0!)
        let markSt = MTLStencilDescriptor()
        markSt.stencilCompareFunction = .always
        markSt.stencilFailureOperation = .keep
        markSt.depthFailureOperation = .keep
        markSt.depthStencilPassOperation = .replace
        markSt.readMask = 0xFF
        markSt.writeMask = 0xFF
        let c3mMarkD = MTLDepthStencilDescriptor()
        c3mMarkD.depthCompareFunction = .less
        c3mMarkD.isDepthWriteEnabled = true
        c3mMarkD.frontFaceStencil = markSt
        c3mMarkD.backFaceStencil = markSt
        guard let cmd = device.makeDepthStencilState(descriptor: c3mMarkD) else { return nil }
        self.c3mMarkStencilDepthState = cmd

        // Renders watertight TSDF fused street geometry ONLY where C3M was carved or absent (stencil == 0)
        // so half-cars stuck in traffic or road barriers NEVER poke through spotless z20 asphalt!
        let fillSt = MTLStencilDescriptor()
        fillSt.stencilCompareFunction = .equal
        fillSt.stencilFailureOperation = .keep
        fillSt.depthFailureOperation = .keep
        fillSt.depthStencilPassOperation = .keep
        fillSt.readMask = 0xFF
        fillSt.writeMask = 0x00
        let fusedFillD = MTLDepthStencilDescriptor()
        fusedFillD.depthCompareFunction = .less
        fusedFillD.isDepthWriteEnabled = true
        fusedFillD.frontFaceStencil = fillSt
        fusedFillD.backFaceStencil = fillSt
        guard let ffd = device.makeDepthStencilState(descriptor: fusedFillD) else { return nil }
        self.fusedFillStencilDepthState = ffd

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

        let linDesc = MTLSamplerDescriptor()
        linDesc.minFilter = .linear
        linDesc.magFilter = .linear
        linDesc.sAddressMode = .clampToEdge
        linDesc.tAddressMode = .clampToEdge
        guard let ls = device.makeSamplerState(descriptor: linDesc) else { return nil }
        self.linearSampler = ls

        let nearDesc = MTLSamplerDescriptor()
        nearDesc.minFilter = .nearest
        nearDesc.magFilter = .nearest
        nearDesc.sAddressMode = .clampToEdge
        nearDesc.tAddressMode = .clampToEdge
        guard let ns = device.makeSamplerState(descriptor: nearDesc) else { return nil }
        self.nearestSampler = ns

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

        let fbCubeDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba8Unorm, size: 2, mipmapped: false)
        fbCubeDesc.usage = .shaderRead
        guard let fbCube = device.makeTexture(descriptor: fbCubeDesc) else { return nil }
        let zeroRgba = [UInt8](repeating: 0, count: 2 * 2 * 4)
        for sl in 0..<6 {
            fbCube.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, slice: sl, withBytes: zeroRgba, bytesPerRow: 8, bytesPerImage: 16)
        }
        self.fallbackColorCube = fbCube

        let fbDepthCubeDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba16Float, size: 2, mipmapped: false)
        fbDepthCubeDesc.usage = .shaderRead
        guard let fbDCube = device.makeTexture(descriptor: fbDepthCubeDesc) else { return nil }
        let hFar = Float16(10000.0).bitPattern
        let hZero = Float16(0.0).bitPattern
        let hOne = Float16(1.0).bitPattern
        let zeroRgba16: [UInt16] = [
            hFar, hZero, hOne, hOne,  hFar, hZero, hOne, hOne,
            hFar, hZero, hOne, hOne,  hFar, hZero, hOne, hOne,
        ]
        for sl in 0..<6 {
            zeroRgba16.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    fbDCube.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, slice: sl, withBytes: base, bytesPerRow: 16, bytesPerImage: 32)
                }
            }
        }
        self.fallbackDepthCube = fbDCube

        let fbSingleDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .r32Float, size: 2, mipmapped: false)
        fbSingleDesc.usage = .shaderRead
        guard let fbSCube = device.makeTexture(descriptor: fbSingleDesc) else { return nil }
        let zeroF = [Float](repeating: 0.0, count: 4)
        for sl in 0..<6 {
            zeroF.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    fbSCube.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, slice: sl, withBytes: base, bytesPerRow: 8, bytesPerImage: 16)
                }
            }
        }
        self.fallbackSingleDepthCube = fbSCube

        super.init()
    }

    func snapCamera(yawDeg: Float, pitchDeg: Float, distance: Float, target: SIMD3<Float>) {
        freeCameraPose = nil
        targetYawDeg = yawDeg
        targetPitchDeg = pitchDeg
        targetDistance = distance
        targetFocusEnu = target
        smoothYawDeg = yawDeg
        smoothPitchDeg = pitchDeg
        smoothDistance = distance
        smoothFocusEnu = target
    }

    func uploadQueryPhoto(cgImage: CGImage?) {
        guard let cgImage else {
            queryPhotoTexture = nil
            return
        }
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false
        )
        desc.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: desc) else { return }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: rgba, bytesPerRow: w * 4)
        queryPhotoTexture = tex
        queryPhotoAspect = Float(w) / Float(h)
    }

    func makeTexture(rgba: Data, width: Int, height: Int, mipmapped: Bool = false) -> MTLTexture? {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: mipmapped
        )
        desc.usage = .shaderRead
        if mipmapped {
            desc.storageMode = .managed
        }
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgba.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width * 4
                )
            }
        }
        if mipmapped, let cmd = commandQueue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cmd.commit()
        }
        return tex
    }

    // -----------------------------------------------------------------------
    // Instant Watertight 4K Projective Cubemap + Dual-Depth (C3M + MCP4) Baker
    // -----------------------------------------------------------------------

    /// Exact Metal `MTLTextureType.typeCube` face bases (`slice 0..5`: `+X, -X, +Y, -Y, +Z, -Z`).
    private static let cubeFaceBases: [(fwd: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>)] = [
        (SIMD3( 1,  0,  0), SIMD3( 0,  0, -1), SIMD3(0,  1,  0)), // +X
        (SIMD3(-1,  0,  0), SIMD3( 0,  0,  1), SIMD3(0,  1,  0)), // -X
        (SIMD3( 0,  1,  0), SIMD3( 1,  0,  0), SIMD3(0,  0, -1)), // +Y
        (SIMD3( 0, -1,  0), SIMD3( 1,  0,  0), SIMD3(0,  0,  1)), // -Y
        (SIMD3( 0,  0,  1), SIMD3( 1,  0,  0), SIMD3(0,  1,  0)), // +Z
        (SIMD3( 0,  0, -1), SIMD3(-1,  0,  0), SIMD3(0,  1,  0)), // -Z
    ]

    func clearStreetMeshStops() {
        streetMeshStops.removeAll()
        fusedStreetMesh = nil
    }

    func loadedStreetMeshLod(for imdataId: UInt64) -> UInt32? {
        streetMeshStops[imdataId]?.lod
    }

    var loadedStreetMeshIds: Set<UInt64> {
        Set(streetMeshStops.keys)
    }

    func currentTsdfStopInputs() -> [FfiTsdfStopInput] {
        streetMeshStops.values.map { s in
            FfiTsdfStopInput(
                eyeEnu: FfiEnuPoint(east: s.eyeEnu.x, north: s.eyeEnu.y, up: s.eyeEnu.z),
                positionsEnuBytes: s.rawPositionsBytes,
                indicesBytes: s.rawIndicesBytes
            )
        }
    }

    func uploadFusedStreetMesh(_ fused: FfiFusedStreetMesh) {
        guard fused.vertexCount > 0, fused.triangleCount > 0,
              let pBuf = makeBuffer(from: fused.positionsEnuBytes),
              let nBuf = makeBuffer(from: fused.normalsEnuBytes),
              let iBuf = makeBuffer(from: fused.indicesBytes) else {
            fusedStreetMesh = nil
            return
        }
        fusedStreetMesh = GPUFusedStreetMesh(
            posBuffer: pBuf,
            normBuffer: nBuf,
            indexBuffer: iBuf,
            indexCount: Int(fused.triangleCount) * 3,
            triangleCount: Int(fused.triangleCount)
        )
        rebakeAllC3mShadowCubes()
    }

    private static func sampleNeutralLinearMean(rgba: Data, width: Int, height: Int, yFracLo: Double, yFracHi: Double) -> SIMD3<Float>? {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return nil }
        let y0 = max(0, Int(Double(height) * yFracLo))
        let y1 = min(height, Int(Double(height) * yFracHi))
        let step = max(4, min(width, height) / 48)
        var sum = SIMD3<Double>.zero
        var count = 0
        rgba.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in stride(from: y0, to: y1, by: step) {
                for x in stride(from: 0, to: width, by: step) {
                    let off = (y * width + x) * 4
                    let r = Double(ptr[off]) / 255.0
                    let g = Double(ptr[off + 1]) / 255.0
                    let b = Double(ptr[off + 2]) / 255.0
                    let lum = 0.299 * r + 0.587 * g + 0.114 * b
                    // Skip pitch black, blown-out sky, & pure green foliage/grass
                    if lum < 0.12 || lum > 0.84 { continue }
                    if g > r + 0.05 && g > b + 0.06 { continue }
                    sum += SIMD3<Double>(pow(r, 2.2), pow(g, 2.2), pow(b, 2.2))
                    count += 1
                }
            }
        }
        guard count >= 12 else { return nil }
        let inv = 1.0 / Double(count)
        return SIMD3<Float>(Float(sum.x * inv), Float(sum.y * inv), Float(sum.z * inv))
    }

    private func computeAerialToneGain(for stops: [(stop: GPUStreetMeshStop, dist: Float)]) -> SIMD4<Float> {
        guard !stops.isEmpty else { return SIMD4<Float>(1, 1, 1, 1) }
        var sMean = SIMD3<Float>.zero
        for item in stops {
            sMean += item.stop.meanFacadeLinRgb
        }
        sMean /= Float(stops.count)
        let aMean = simd_max(aerialMeanLinRgb, SIMD3<Float>(repeating: 0.06))
        func gain(_ s: Float, _ a: Float) -> Float {
            max(0.78, min(1.30, pow(max(s, 0.06) / a, 0.50)))
        }
        return SIMD4<Float>(gain(sMean.x, aMean.x), gain(sMean.y, aMean.y), gain(sMean.z, aMean.z), 1.0)
    }

    private func ensureCubeBakeDepthTex(size: Int) -> MTLTexture? {
        if let existing = cubeBakeDepthTex, existing.width == size {
            return existing
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: size, height: size, mipmapped: false
        )
        d.usage = .renderTarget
        d.storageMode = .private
        cubeBakeDepthTex = device.makeTexture(descriptor: d)
        return cubeBakeDepthTex
    }

    private func bakeMcp4SingleCube(
        cmdBuf: MTLCommandBuffer,
        mcp4Cube: MTLTexture,
        eyeEnu: SIMD3<Float>,
        mcp4Pos: MTLBuffer,
        mcp4Idx: MTLBuffer,
        mcp4IndexCount: Int
    ) {
        let size = mcp4Cube.width
        guard let zTex = ensureCubeBakeDepthTex(size: size) else { return }
        let proj = perspectiveMetal(fovYRad: .pi * 0.5, aspect: 1.0, near: 0.6, far: 300.0)
        for slice in 0..<6 {
            let b = Self.cubeFaceBases[slice]
            let view = viewMatrix(eye: eyeEnu, right: b.right, up: b.up, forward: b.fwd)
            let vp = proj * view
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = mcp4Cube
            pass.colorAttachments[0].slice = slice
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
            pass.depthAttachment.texture = zTex
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare
            pass.depthAttachment.clearDepth = 1.0
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
                enc.setRenderPipelineState(radialDepthMcp4SinglePipeline)
                enc.setDepthStencilState(meshDepthState)
                enc.setCullMode(.none)
                var du = RadialDepthUniforms.plain(viewProj: vp, eye: eyeEnu, minR: 0.8)
                enc.setVertexBuffer(mcp4Pos, offset: 0, index: 0)
                enc.setVertexBytes(&du, length: MemoryLayout<RadialDepthUniforms>.stride, index: 1)
                enc.setFragmentBytes(&du, length: MemoryLayout<RadialDepthUniforms>.stride, index: 0)
                enc.drawIndexedPrimitives(
                    type: .triangle,
                    indexCount: mcp4IndexCount,
                    indexType: .uint32,
                    indexBuffer: mcp4Idx,
                    indexBufferOffset: 0
                )
                enc.endEncoding()
            }
        }
    }

    private func ensureTempDynamicMaskCube() -> MTLTexture? {
        if let existing = tempDynamicMaskCube {
            return existing
        }
        let d = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rg8Unorm, size: 256, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        tempDynamicMaskCube = device.makeTexture(descriptor: d)
        return tempDynamicMaskCube
    }

    private func bakeDualDepthCube(
        cmdBuf: MTLCommandBuffer,
        depthCube: MTLTexture,
        colorCube: MTLTexture,
        eyeEnu: SIMD3<Float>,
        mcp4Pos: MTLBuffer,
        mcp4Idx: MTLBuffer,
        mcp4IndexCount: Int,
        carveStops: [GPUStreetMeshStop]
    ) {
        let size = depthCube.width
        guard let zTex = ensureCubeBakeDepthTex(size: size) else { return }
        let proj = perspectiveMetal(fovYRad: .pi * 0.5, aspect: 1.0, near: 0.6, far: 300.0)

        var cEyes = [SIMD4<Float>](repeating: .zero, count: 8)
        let nCarve = min(8, carveStops.count)
        for i in 0..<nCarve {
            let e = carveStops[i].eyeEnu
            cEyes[i] = SIMD4<Float>(e.x, e.y, e.z, 1.0)
        }

        for slice in 0..<6 {
            let b = Self.cubeFaceBases[slice]
            let view = viewMatrix(eye: eyeEnu, right: b.right, up: b.up, forward: b.fwd)
            let vp = proj * view

            // Pass 1: Bake carved C3M radial occlusion distance into .r (init .b/.a = 1.0 staticKeep)
            let c3mPass = MTLRenderPassDescriptor()
            c3mPass.colorAttachments[0].texture = depthCube
            c3mPass.colorAttachments[0].slice = slice
            c3mPass.colorAttachments[0].loadAction = .clear
            c3mPass.colorAttachments[0].storeAction = .store
            c3mPass.colorAttachments[0].clearColor = MTLClearColor(red: 10000.0, green: 0.0, blue: 1.0, alpha: 1.0)
            c3mPass.depthAttachment.texture = zTex
            c3mPass.depthAttachment.loadAction = .clear
            c3mPass.depthAttachment.storeAction = .dontCare
            c3mPass.depthAttachment.clearDepth = 1.0

            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: c3mPass) {
                enc.setRenderPipelineState(radialDepthC3mPipeline)
                enc.setDepthStencilState(meshDepthState)
                enc.setCullMode(.none)
                var du = RadialDepthUniforms(
                    viewProj: vp,
                    eyeAndMinR: SIMD4<Float>(eyeEnu.x, eyeEnu.y, eyeEnu.z, 2.2),
                    carveMeta: SIMD4<Float>(Float(nCarve), nCarve >= 2 ? 1.0 : 0.0, eyeEnu.z, 0.0),
                    carveEye0: cEyes[0], carveEye1: cEyes[1], carveEye2: cEyes[2], carveEye3: cEyes[3],
                    carveEye4: cEyes[4], carveEye5: cEyes[5], carveEye6: cEyes[6], carveEye7: cEyes[7]
                )
                enc.setVertexBytes(&du, length: MemoryLayout<RadialDepthUniforms>.stride, index: 1)
                enc.setFragmentBytes(&du, length: MemoryLayout<RadialDepthUniforms>.stride, index: 0)
                for i in 0..<8 {
                    let mTex = (i < nCarve) ? carveStops[i].mcp4Cube : fallbackSingleDepthCube
                    enc.setFragmentTexture(mTex, index: i)
                }
                enc.setFragmentSamplerState(nearestSampler, index: 0)
                for tile in gpuTiles {
                    for sub in tile.submeshes {
                        enc.setVertexBuffer(sub.posBuffer, offset: 0, index: 0)
                        enc.drawIndexedPrimitives(
                            type: .triangle,
                            indexCount: sub.indexCount,
                            indexType: .uint32,
                            indexBuffer: sub.indexBuffer,
                            indexBufferOffset: 0
                        )
                    }
                }
                enc.endEncoding()
            }

            // Pass 2: Bake MCP4 real-world Look Around radial depth into .g (preserving .r, .b, .a!)
            let mcp4Pass = MTLRenderPassDescriptor()
            mcp4Pass.colorAttachments[0].texture = depthCube
            mcp4Pass.colorAttachments[0].slice = slice
            mcp4Pass.colorAttachments[0].loadAction = .load
            mcp4Pass.colorAttachments[0].storeAction = .store
            mcp4Pass.depthAttachment.texture = zTex
            mcp4Pass.depthAttachment.loadAction = .clear
            mcp4Pass.depthAttachment.storeAction = .dontCare
            mcp4Pass.depthAttachment.clearDepth = 1.0

            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: mcp4Pass) {
                enc.setRenderPipelineState(radialDepthMcp4Pipeline)
                enc.setDepthStencilState(meshDepthState)
                enc.setCullMode(.none)
                var du = RadialDepthUniforms.plain(viewProj: vp, eye: eyeEnu, minR: 0.8)
                enc.setVertexBuffer(mcp4Pos, offset: 0, index: 0)
                enc.setVertexBytes(&du, length: MemoryLayout<RadialDepthUniforms>.stride, index: 1)
                enc.setFragmentBytes(&du, length: MemoryLayout<RadialDepthUniforms>.stride, index: 0)
                enc.drawIndexedPrimitives(
                    type: .triangle,
                    indexCount: mcp4IndexCount,
                    indexType: .uint32,
                    indexBuffer: mcp4Idx,
                    indexBufferOffset: 0
                )
                enc.endEncoding()
            }
        }

        // Pass 3a & 3b: Multi-stop geometric dynamic vehicle / red-bus / crowd masking + 1.6° seamless 3D dilation!
        guard let rawMaskCube = ensureTempDynamicMaskCube() else { return }
        let unitProj = perspectiveMetal(fovYRad: .pi * 0.5, aspect: 1.0, near: 0.5, far: 100.0)
        for slice in 0..<6 {
            let b = Self.cubeFaceBases[slice]
            let view = viewMatrix(eye: .zero, right: b.right, up: b.up, forward: b.fwd)
            let invVp = (unitProj * view).inverse
            var dmu = DynamicMaskUniforms(
                invViewProj: invVp,
                selfEyeAndCount: SIMD4<Float>(eyeEnu.x, eyeEnu.y, eyeEnu.z, Float(nCarve)),
                neighborEye0: cEyes[0], neighborEye1: cEyes[1], neighborEye2: cEyes[2], neighborEye3: cEyes[3],
                neighborEye4: cEyes[4], neighborEye5: cEyes[5], neighborEye6: cEyes[6], neighborEye7: cEyes[7]
            )
            let detPass = MTLRenderPassDescriptor()
            detPass.colorAttachments[0].texture = rawMaskCube
            detPass.colorAttachments[0].slice = slice
            detPass.colorAttachments[0].loadAction = .clear
            detPass.colorAttachments[0].storeAction = .store
            detPass.colorAttachments[0].clearColor = MTLClearColor(red: 1.0, green: 1.0, blue: 0.0, alpha: 1.0)
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: detPass) {
                enc.setRenderPipelineState(dynamicMaskDetectPipeline)
                enc.setFragmentBytes(&dmu, length: MemoryLayout<DynamicMaskUniforms>.stride, index: 0)
                enc.setFragmentTexture(depthCube, index: 0)
                enc.setFragmentTexture(colorCube, index: 1)
                for i in 0..<8 {
                    let mTex = (i < nCarve) ? carveStops[i].mcp4Cube : fallbackSingleDepthCube
                    enc.setFragmentTexture(mTex, index: 2 + i)
                }
                enc.setFragmentSamplerState(nearestSampler, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }
        for slice in 0..<6 {
            let b = Self.cubeFaceBases[slice]
            let view = viewMatrix(eye: .zero, right: b.right, up: b.up, forward: b.fwd)
            let invVp = (unitProj * view).inverse
            var dmu = DynamicMaskUniforms(
                invViewProj: invVp,
                selfEyeAndCount: SIMD4<Float>(eyeEnu.x, eyeEnu.y, eyeEnu.z, Float(nCarve)),
                neighborEye0: cEyes[0], neighborEye1: cEyes[1], neighborEye2: cEyes[2], neighborEye3: cEyes[3],
                neighborEye4: cEyes[4], neighborEye5: cEyes[5], neighborEye6: cEyes[6], neighborEye7: cEyes[7]
            )
            let dilPass = MTLRenderPassDescriptor()
            dilPass.colorAttachments[0].texture = depthCube
            dilPass.colorAttachments[0].slice = slice
            dilPass.colorAttachments[0].loadAction = .load
            dilPass.colorAttachments[0].storeAction = .store
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: dilPass) {
                enc.setRenderPipelineState(dynamicMaskDilatePipeline)
                enc.setFragmentBytes(&dmu, length: MemoryLayout<DynamicMaskUniforms>.stride, index: 0)
                enc.setFragmentTexture(rawMaskCube, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }
    }

    func rebakeAllC3mShadowCubes() {
        guard !streetMeshStops.isEmpty, !gpuTiles.isEmpty,
              let cmdBuf = commandQueue.makeCommandBuffer() else { return }
        let allStops = Array(streetMeshStops.values)
        for s in allStops {
            let nearby = allStops
                .sorted { length_squared($0.eyeEnu - s.eyeEnu) < length_squared($1.eyeEnu - s.eyeEnu) }
                .prefix(8)
            bakeDualDepthCube(
                cmdBuf: cmdBuf,
                depthCube: s.depthCube,
                colorCube: s.colorCube,
                eyeEnu: s.eyeEnu,
                mcp4Pos: s.posBuffer,
                mcp4Idx: s.indexBuffer,
                mcp4IndexCount: s.indexCount,
                carveStops: Array(nearby)
            )
        }
        cmdBuf.commit()
    }

    /// Uses Apple Neural Engine `VNGeneratePersonSegmentationRequest` off-main-thread to clear the
    /// RGBA alpha channel on walking tourists/pedestrians in horizontal Look Around faces (`face 0..3`),
    /// dilated by 5 matte pixels so adjacent street stops seamlessly inpaint empty walls & sidewalks!
    static func maskPedestriansInFaces(_ faces: [FfiMuninDecodedFace]) -> [UInt32: Data] {
        var out: [UInt32: Data] = [:]
        for f in faces {
            let w = Int(f.width)
            let h = Int(f.height)
            guard f.face < 4, w > 0, h > 0, f.rgbaBytes.count >= w * h * 4,
                  let cg = cgImageFromRgba(f.rgbaBytes, width: w, height: h) else {
                out[f.face] = f.rgbaBytes
                continue
            }
            let req = VNGeneratePersonSegmentationRequest()
            req.qualityLevel = .balanced
            req.outputPixelFormat = kCVPixelFormatType_OneComponent8
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            do {
                try handler.perform([req])
            } catch {
                out[f.face] = f.rgbaBytes
                continue
            }
            guard let pb = req.results?.first?.pixelBuffer else {
                out[f.face] = f.rgbaBytes
                continue
            }
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let mw = CVPixelBufferGetWidth(pb)
            let mh = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            var rawMask = [UInt8](repeating: 0, count: mw * mh)
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self), mw > 0, mh > 0 {
                for y in 0..<mh {
                    memcpy(&rawMask[y * mw], base.advanced(by: y * bpr), mw)
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)

            // Quick check: skip pixel copy entirely if zero person pixels detected on this face!
            if !rawMask.contains(where: { $0 > 48 }) {
                out[f.face] = f.rgbaBytes
                continue
            }

            // Fast separable 1D box-max dilation (radius = 6 matte pixels) so shoulders/hair never halo
            let rad = 6
            var tmp = [UInt8](repeating: 0, count: mw * mh)
            for y in 0..<mh {
                let row = y * mw
                for x in 0..<mw {
                    var m: UInt8 = 0
                    let x0 = max(0, x - rad), x1 = min(mw - 1, x + rad)
                    for xx in x0...x1 {
                        let v = rawMask[row + xx]
                        if v > m { m = v }
                    }
                    tmp[row + x] = m
                }
            }
            var dil = [UInt8](repeating: 0, count: mw * mh)
            for y in 0..<mh {
                let y0 = max(0, y - rad), y1 = min(mh - 1, y + rad)
                for x in 0..<mw {
                    var m: UInt8 = 0
                    for yy in y0...y1 {
                        let v = tmp[yy * mw + x]
                        if v > m { m = v }
                    }
                    dil[y * mw + x] = m
                }
            }

            var rgba = [UInt8](f.rgbaBytes)
            for py in 0..<h {
                let sy = min(mh - 1, (py * mh) / h)
                let mRow = sy * mw
                let pRow = py * w
                for px in 0..<w {
                    let sx = min(mw - 1, (px * mw) / w)
                    let pVal = dil[mRow + sx]
                    if pVal > 32 {
                        rgba[(pRow + px) * 4 + 3] = 255 &- pVal
                    }
                }
            }
            out[f.face] = Data(rgba)
        }
        return out
    }

    func upsertStreetMeshStop(
        stop: FfiMuninStop,
        mesh: FfiMuninProjectiveMesh,
        lod: UInt32,
        cameraEye: SIMD3<Float>,
        maskedFaces: [UInt32: Data]? = nil,
        maxResidentStops: Int = 12
    ) {
        guard mesh.vertexCount > 0, mesh.triangleCount > 0,
              let posBuf = makeBuffer(from: mesh.positionsEnuBytes),
              let idxBuf = makeBuffer(from: mesh.indicesBytes) else {
            return
        }

        // Upload the 6 raw (or Vision pedestrian-masked) HEIC faces briefly so GPU can bake a seamless 4K cubemap (< 2 ms!)
        var tempFaces = [MTLTexture?](repeating: nil, count: 6)
        var facadeMeanAcc = SIMD3<Float>.zero
        var facadeMeanCnt = 0
        for f in mesh.faces where Int(f.face) < 6 {
            let bytes = maskedFaces?[f.face] ?? f.rgbaBytes
            tempFaces[Int(f.face)] = makeTexture(rgba: bytes, width: Int(f.width), height: Int(f.height))
            if f.face < 4, let m = Self.sampleNeutralLinearMean(rgba: f.rgbaBytes, width: Int(f.width), height: Int(f.height), yFracLo: 0.25, yFracHi: 0.65) {
                facadeMeanAcc += m
                facadeMeanCnt += 1
            }
        }
        let meanFacadeLin = facadeMeanCnt > 0 ? (facadeMeanAcc / Float(facadeMeanCnt)) : SIMD3<Float>(0.28, 0.28, 0.28)
        let eyeEnu = SIMD3<Float>(mesh.eyeEnu.east, mesh.eyeEnu.north, mesh.eyeEnu.up)
        let pano = ActiveStreetPano(stop: stop, eyeEnu: eyeEnu, altWgs84M: mesh.altWgs84M, textures: tempFaces)

        let cubeSize = (lod <= 2) ? 1536 : 1024
        let cDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba8Unorm, size: cubeSize, mipmapped: true)
        cDesc.usage = [.renderTarget, .shaderRead]
        cDesc.storageMode = .private

        let dDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba16Float, size: 512, mipmapped: false)
        dDesc.usage = [.renderTarget, .shaderRead]
        dDesc.storageMode = .private

        let mDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .r32Float, size: 256, mipmapped: false)
        mDesc.usage = [.renderTarget, .shaderRead]
        mDesc.storageMode = .private

        guard let colorCube = device.makeTexture(descriptor: cDesc),
              let depthCube = device.makeTexture(descriptor: dDesc),
              let mcp4Cube = device.makeTexture(descriptor: mDesc),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return
        }

        // 1. Bake calibrated 6-face Look Around HEIC -> seamless 360° mipmapped color cubemap
        let proj = perspectiveMetal(fovYRad: .pi * 0.5, aspect: 1.0, near: 0.5, far: 100.0)
        for slice in 0..<6 {
            let b = Self.cubeFaceBases[slice]
            let view = viewMatrix(eye: .zero, right: b.right, up: b.up, forward: b.fwd)
            let invVp = (proj * view).inverse
            var pu = buildStreetPanoUniforms(pano: pano, invViewProj: invVp, alpha: 1.0)

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colorCube
            pass.colorAttachments[0].slice = slice
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
                enc.setRenderPipelineState(cubePanoBakePipeline)
                enc.setFragmentBytes(&pu, length: MemoryLayout<StreetPanoUniforms>.stride, index: 0)
                for fi in 0..<6 {
                    enc.setFragmentTexture(tempFaces[fi] ?? fallbackTexture, index: fi)
                }
                enc.setFragmentSamplerState(linearSampler, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }
        if let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: colorCube)
            blit.endEncoding()
        }

        // 2a. Bake read-only 256x256x6 MCP4 radial depth cube (used by multi-stop C3M shadow carving!)
        let idxCount = Int(mesh.triangleCount) * 3
        bakeMcp4SingleCube(
            cmdBuf: cmdBuf,
            mcp4Cube: mcp4Cube,
            eyeEnu: eyeEnu,
            mcp4Pos: posBuf,
            mcp4Idx: idxBuf,
            mcp4IndexCount: idxCount
        )

        // 2b. Bake 512x512x6 Dual-Depth Cube (.r = carved C3M+TSDF shadow occlusion, .g = MCP4 real-world depth)
        let nearbyExisting = streetMeshStops.values
            .sorted { length_squared($0.eyeEnu - eyeEnu) < length_squared($1.eyeEnu - eyeEnu) }
            .prefix(8)
        bakeDualDepthCube(
            cmdBuf: cmdBuf,
            depthCube: depthCube,
            colorCube: colorCube,
            eyeEnu: eyeEnu,
            mcp4Pos: posBuf,
            mcp4Idx: idxBuf,
            mcp4IndexCount: idxCount,
            carveStops: Array(nearbyExisting)
        )
        cmdBuf.commit()

        let gpuStop = GPUStreetMeshStop(
            imdataId: stop.imdataId,
            stop: stop,
            eyeEnu: eyeEnu,
            lod: lod,
            colorCube: colorCube,
            depthCube: depthCube,
            mcp4Cube: mcp4Cube,
            posBuffer: posBuf,
            indexBuffer: idxBuf,
            indexCount: idxCount,
            rawPositionsBytes: mesh.positionsEnuBytes,
            rawIndicesBytes: mesh.indicesBytes,
            meanFacadeLinRgb: meanFacadeLin
        )
        streetMeshStops[stop.imdataId] = gpuStop

        // Evict furthest stops beyond resident budget (12 stops covers ~180 m of street!)
        while streetMeshStops.count > maxResidentStops {
            if let farthest = streetMeshStops.values.max(by: {
                length_squared($0.eyeEnu - cameraEye) < length_squared($1.eyeEnu - cameraEye)
            }) {
                streetMeshStops.removeValue(forKey: farthest.imdataId)
            } else {
                break
            }
        }
    }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0.0, min(1.0, (x - edge0) / max(abs(edge1 - edge0), 1e-5) * (edge1 >= edge0 ? 1.0 : -1.0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Rasterize one or more cleaned `MCP4` triangle meshes from an exact pinhole `pose` into a
    /// per-pixel camera-Z depth map (`meters`, `0.0` where no mesh covers the pixel).
    /// Used by the 3DGS baker for exact per-pixel depth & open-sky supervision!
    func renderMcp4DepthMap(
        meshes: [(pos: MTLBuffer, idx: MTLBuffer, indexCount: Int, eye: SIMD3<Float>)],
        pose: FreeCameraPose,
        width: Int,
        height: Int
    ) -> [Float]? {
        guard !meshes.isEmpty, width > 0, height > 0 else { return nil }
        let dDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg32Float, width: width, height: height, mipmapped: false
        )
        dDesc.usage = [.renderTarget, .shaderRead]
        dDesc.storageMode = .managed

        let zDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: width, height: height, mipmapped: false
        )
        zDesc.usage = .renderTarget
        zDesc.storageMode = .private

        guard let outTex = device.makeTexture(descriptor: dDesc),
              let zTex = device.makeTexture(descriptor: zDesc),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        pass.depthAttachment.texture = zTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0

        let aspect = Float(width) / max(Float(height), 1.0)
        let (vp, _) = computeMatrices(pose: pose, aspect: aspect)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        enc.setRenderPipelineState(mcp4DepthPipeline)
        enc.setDepthStencilState(meshDepthState)
        enc.setCullMode(.none)
        for m in meshes {
            var du = MCP4DepthUniforms(
                viewProj: vp,
                camEye: SIMD4<Float>(pose.eye.x, pose.eye.y, pose.eye.z, 0),
                camForward: SIMD4<Float>(pose.forward.x, pose.forward.y, pose.forward.z, 0),
                stopEye: SIMD4<Float>(m.eye.x, m.eye.y, m.eye.z, 60.0)
            )
            enc.setVertexBuffer(m.pos, offset: 0, index: 0)
            enc.setVertexBytes(&du, length: MemoryLayout<MCP4DepthUniforms>.stride, index: 1)
            enc.drawIndexedPrimitives(
                type: .triangle,
                indexCount: m.indexCount,
                indexType: .uint32,
                indexBuffer: m.idx,
                indexBufferOffset: 0
            )
        }
        enc.endEncoding()
        if let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.synchronize(resource: outTex)
            blit.endEncoding()
        }
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        var rg = [SIMD2<Float>](repeating: .zero, count: width * height)
        outTex.getBytes(
            &rg,
            bytesPerRow: width * MemoryLayout<SIMD2<Float>>.stride,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        return rg.map(\.x)
    }

    func uploadStreetNodesIfNeeded(_ nodes: [StreetCaptureNode], revision: UInt64) {
        guard revision != uploadedStreetRevision else { return }
        uploadedStreetRevision = revision
        streetNodesSnapshot = nodes
        guard !nodes.isEmpty else {
            streetOrbBuffer = nil
            streetOrbCount = 0
            return
        }
        let instances = nodes.map { node in
            OrbInstance(
                posAndSize: SIMD4<Float>(node.positionEnu.x, node.positionEnu.y, node.positionEnu.z, 11.0),
                color: SIMD4<Float>(node.colorRgb.x, node.colorRgb.y, node.colorRgb.z, 0.92)
            )
        }
        streetOrbBuffer = device.makeBuffer(
            bytes: instances,
            length: MemoryLayout<OrbInstance>.stride * instances.count,
            options: .storageModeShared
        )
        streetOrbCount = instances.count
    }

    func uploadTilesIfNeeded(_ tiles: [FfiFlyoverTileMesh], revision: UInt64) {
        guard revision != uploadedRevision else { return }
        uploadedRevision = revision

        var uploaded: [GPUTile] = []
        uploaded.reserveCapacity(tiles.count)

        let mipCmdBuf = commandQueue.makeCommandBuffer()
        let blit = mipCmdBuf?.makeBlitCommandEncoder()
        var aerialMeanAcc = SIMD3<Float>.zero
        var aerialMeanCnt = 0

        for tile in tiles {
            var texMap: [UInt32: MTLTexture] = [:]
            for atlas in tile.atlases {
                let w = Int(atlas.width)
                let h = Int(atlas.height)
                guard w > 0, h > 0, atlas.rgbaBytes.count >= w * h * 4 else { continue }
                if aerialMeanCnt < 24, let m = Self.sampleNeutralLinearMean(rgba: atlas.rgbaBytes, width: w, height: h, yFracLo: 0.0, yFracHi: 1.0) {
                    aerialMeanAcc += m
                    aerialMeanCnt += 1
                }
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
        if aerialMeanCnt > 0 {
            self.aerialMeanLinRgb = aerialMeanAcc / Float(aerialMeanCnt)
        }
        self.gpuTiles = uploaded
        rebakeAllC3mShadowCubes()
    }

    private func makeBuffer(from data: Data) -> MTLBuffer? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: data.count, options: .storageModeShared)
        }
    }

    func currentEffectiveCameraPose() -> FreeCameraPose {
        if let free = freeCameraPose {
            return free
        }
        let yaw = smoothYawDeg * .pi / 180.0
        let pitch = max(4.0, min(86.0, smoothPitchDeg)) * .pi / 180.0
        let dist = max(25.0, min(6000.0, smoothDistance))
        let fwdH = SIMD3<Float>(sin(yaw), cos(yaw), 0)
        let eye = smoothFocusEnu - fwdH * (dist * cos(pitch)) + SIMD3<Float>(0, 0, dist * sin(pitch))
        let fwd = normalize(smoothFocusEnu - eye)
        let right = normalize(cross(fwd, SIMD3<Float>(0, 0, 1)))
        let up = cross(right, fwd)
        return FreeCameraPose(eye: eye, forward: fwd, right: right, up: up, fovYDeg: 48.0)
    }

    private func computeMatrices(pose: FreeCameraPose, aspect: Float) -> (simd_float4x4, simd_float4x4) {
        let view = viewMatrix(eye: pose.eye, right: pose.right, up: pose.up, forward: pose.forward)
        let nearZ: Float = 0.8
        let farZ: Float = 12_000.0
        let proj = perspectiveMetal(
            fovYRad: pose.fovYDeg * .pi / 180.0,
            aspect: max(aspect, 0.2),
            near: nearZ,
            far: farZ
        )
        let vp = proj * view
        return (vp, vp.inverse)
    }

    /// Hit-test the closest visible 3D Look Around capture orb under a view-space click point.
    func hitTestStreetNode(at viewPoint: CGPoint, viewSize: CGSize) -> StreetCaptureNode? {
        guard showStreetNodes, freeCameraPose == nil, !streetNodesSnapshot.isEmpty else { return nil }
        let w = Float(viewSize.width)
        let h = Float(viewSize.height)
        guard w > 1, h > 1 else { return nil }
        let pose = currentEffectiveCameraPose()
        let (vp, _) = computeMatrices(pose: pose, aspect: w / h)

        // NSView mouse coords have origin at bottom-left -> convert to NDC
        let clickX = Float(viewPoint.x)
        let clickY = Float(viewPoint.y)

        var bestNode: StreetCaptureNode?
        var bestDistSq: Float = 18.0 * 18.0
        for node in streetNodesSnapshot {
            let clip = vp * SIMD4<Float>(node.positionEnu.x, node.positionEnu.y, node.positionEnu.z, 1.0)
            if clip.w <= 1.0 { continue }
            let ndc = SIMD3<Float>(clip.x, clip.y, clip.z) / clip.w
            if ndc.z < 0 || ndc.z > 1 || abs(ndc.x) > 1.05 || abs(ndc.y) > 1.05 { continue }
            let sx = (ndc.x * 0.5 + 0.5) * w
            let sy = (ndc.y * 0.5 + 0.5) * h
            let d2 = (sx - clickX) * (sx - clickX) + (sy - clickY) * (sy - clickY)
            if d2 < bestDistSq {
                bestDistSq = d2
                bestNode = node
            }
        }
        return bestNode
    }

    /// Pick the exact 3D ENU world coordinate under a normalized top-left screen coordinate `(nx, ny)` in `[0, 1]`.
    func pickWorldPoint(normalizedTopLeftX nx: Float, normalizedTopLeftY ny: Float, aspect: Float) -> SIMD3<Float>? {
        let w = 640
        let h = max(240, Int(round(Float(w) / max(aspect, 0.3))))
        let pose = currentEffectiveCameraPose()
        guard let gb = renderGBuffer(pose: pose, width: w, height: h, modeOverride: .photogrammetry) else {
            return nil
        }
        let px = max(0, min(w - 1, Int(round(nx * Float(w - 1)))))
        let py = max(0, min(h - 1, Int(round(ny * Float(h - 1)))))
        let off = (py * w + px) * 16
        guard off + 16 <= gb.worldXyzBytes.count else { return nil }
        return gb.worldXyzBytes.withUnsafeBytes { raw in
            let v = raw.load(fromByteOffset: off, as: SIMD4<Float>.self)
            return v.w > 0.5 ? SIMD3<Float>(v.x, v.y, v.z) : nil
        }
    }

    private func buildStreetPanoUniforms(
        pano: ActiveStreetPano,
        invViewProj: simd_float4x4,
        alpha: Float
    ) -> StreetPanoUniforms {
        let m = pano.stop.enuToRig
        let r0 = m.count == 9 ? SIMD4<Float>(m[0], m[1], m[2], 0) : SIMD4<Float>(1, 0, 0, 0)
        let r1 = m.count == 9 ? SIMD4<Float>(m[3], m[4], m[5], 0) : SIMD4<Float>(0, 1, 0, 0)
        let r2 = m.count == 9 ? SIMD4<Float>(m[6], m[7], m[8], 0) : SIMD4<Float>(0, 0, 1, 0)

        func makeFace(_ idx: Int) -> FaceShaderParams {
            guard idx < pano.textures.count, pano.textures[idx] != nil,
                  !pano.stop.faces.isEmpty else { return .empty }
            let cal = pano.stop.faces.first(where: { Int($0.index) == idx })
                ?? pano.stop.faces[min(idx, pano.stop.faces.count - 1)]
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
            let rightR = rightY * cos(r) - upP * sin(r)
            let upR = upP * cos(r) + rightY * sin(r)
            return FaceShaderParams(
                right: SIMD4<Float>(Float(rightR.x), Float(rightR.y), Float(rightR.z), 0),
                up: SIMD4<Float>(Float(upR.x), Float(upR.y), Float(upR.z), 0),
                forward: SIMD4<Float>(Float(fwdP.x), Float(fwdP.y), Float(fwdP.z), 0),
                lens: SIMD4<Float>(Float(1.0 / fovS), Float(1.0 / fovH), Float(cy), 1.0)
            )
        }

        let anyTex = pano.textures.contains(where: { $0 != nil })
        return StreetPanoUniforms(
            enuToRig0: r0,
            enuToRig1: r1,
            enuToRig2: r2,
            face0: makeFace(0),
            face1: makeFace(1),
            face2: makeFace(2),
            face3: makeFace(3),
            face4: makeFace(4),
            face5: makeFace(5),
            invViewProj: invViewProj,
            blendMeta: SIMD4<Float>(alpha, anyTex ? 1.0 : 0.0, 0, 0)
        )
    }

    private func encodeScene(
        encoder: MTLRenderCommandEncoder,
        pose: FreeCameraPose,
        width: Float,
        height: Float,
        gbuffer: Bool,
        modeOverride: FlyoverRenderMode? = nil,
        includeOverlays: Bool = true
    ) {
        let aspect = width / max(height, 1.0)
        let (vp, invVp) = computeMatrices(pose: pose, aspect: aspect)
        let mode = modeOverride ?? renderMode

        let az = sunAzimuthDeg * .pi / 180.0
        let el = sunElevationDeg * .pi / 180.0
        let sunDir = normalize(SIMD3<Float>(cos(el) * sin(az), cos(el) * cos(az), sin(el)))
        let fogDensity: Float = gbuffer ? 0.00010 : (mode == .wireframe ? 0.00018 : 0.00026)

        var u = SceneUniforms(
            viewProj: vp,
            invViewProj: invVp,
            cameraPosAndFog: SIMD4<Float>(pose.eye.x, pose.eye.y, pose.eye.z, fogDensity),
            sunDirAndMode: SIMD4<Float>(sunDir.x, sunDir.y, sunDir.z, Float(mode.rawValue)),
            elevRangeAndSlice: SIMD4<Float>(minUpMeters, maxUpMeters, 0, 0),
            viewportSize: SIMD4<Float>(width, height, 0, aspect)
        )

        // 1. Atmospheric sky dome
        encoder.setRenderPipelineState(gbuffer ? gbufferSkyPipeline : skyPipeline)
        encoder.setDepthStencilState(skyDepthState)
        encoder.setCullMode(.none)
        encoder.setFragmentBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        // 2. Textured 3D photogrammetry mesh pass (with live 8-stop 4K Look Around cubemap re-texturing!)
        var useProjective4K = false
        var activeProjStops: [(stop: GPUStreetMeshStop, dist: Float)] = []
        var projBlend: Float = 0.0
        var groundBlend: Float = 0.0
        if !gbuffer, includeOverlays, mode == .photogrammetry, showStreetMesh,
           !splatStandaloneMode, !streetMeshStops.isEmpty {
            let lookAhead = pose.eye + pose.forward * 18.0
            let allStops = streetMeshStops.values.map {
                (
                    stop: $0,
                    distEye: length($0.eyeEnu - pose.eye),
                    distLook: length($0.eyeEnu - lookAhead),
                    horiz: hypot($0.eyeEnu.x - pose.eye.x, $0.eyeEnu.y - pose.eye.y)
                )
            }
            let nearby = allStops.filter { $0.horiz <= 165.0 }
            if let closest = nearby.min(by: { $0.distEye < $1.distEye }) {
                let altAboveRoad = pose.eye.z - closest.stop.eyeEnu.z
                let altFade = 1.0 - Self.smoothstep(75.0, 150.0, altAboveRoad)
                let distFade = 1.0 - Self.smoothstep(115.0, 165.0, closest.horiz)
                projBlend = altFade * distFade
                // Keep spotless car-free & pedestrian-free z20 aerial pavement on flat horizontal
                // roads & sidewalks (groundBlend = 0.0), while vertical facades, curbs, steps, and
                // shopfronts get full 4K Look Around re-texturing seamlessly up to 75–150 m!
                groundBlend = 0.0
                if projBlend > 0.005 {
                    // Always include the stop nearest the viewer, then fill remaining 7 slots down the viewer's gaze!
                    var picked: [(stop: GPUStreetMeshStop, dist: Float)] = [(closest.stop, closest.distEye)]
                    for item in nearby.sorted(by: { $0.distLook < $1.distLook }) {
                        if item.stop.imdataId == closest.stop.imdataId { continue }
                        picked.append((item.stop, item.distEye))
                        if picked.count >= 8 { break }
                    }
                    activeProjStops = picked
                    useProjective4K = true
                }
            }
        }

        var cachedSpu: StreetProjUniforms?
        if useProjective4K {
            encoder.setRenderPipelineState(projectiveMeshPipeline)
            var eyes = [SIMD4<Float>](repeating: .zero, count: 8)
            var gains = [SIMD4<Float>](repeating: SIMD4<Float>(1, 1, 1, 1), count: 8)
            // Compute weighted reference facade exposure anchored smoothly on the closest stop
            var refLin = SIMD3<Float>.zero
            var refW: Float = 0.0
            for (i, item) in activeProjStops.enumerated() where i < 8 {
                let w: Float = (i == 0) ? 2.5 : 1.0
                refLin += item.stop.meanFacadeLinRgb * w
                refW += w
            }
            refLin = refW > 0 ? simd_max(refLin / refW, SIMD3<Float>(repeating: 0.06)) : SIMD3<Float>(repeating: 0.25)

            for (i, item) in activeProjStops.enumerated() where i < 8 {
                let e = item.stop.eyeEnu
                let prox = 1.0 / (1.0 + 0.006 * item.dist * item.dist)
                eyes[i] = SIMD4<Float>(e.x, e.y, e.z, prox)
                let m = simd_max(item.stop.meanFacadeLinRgb, SIMD3<Float>(repeating: 0.06))
                let gx = max(0.76, min(1.30, pow(refLin.x / m.x, 0.60)))
                let gy = max(0.76, min(1.30, pow(refLin.y / m.y, 0.60)))
                let gz = max(0.76, min(1.30, pow(refLin.z / m.z, 0.60)))
                gains[i] = SIMD4<Float>(gx, gy, gz, 1.0)
            }
            let carveEnable: Float = (activeProjStops.count >= 2 && projBlend > 0.15) ? 1.0 : 0.0
            let toneGain = computeAerialToneGain(for: activeProjStops)
            var spu = StreetProjUniforms(
                meta: SIMD4<Float>(projBlend, Float(activeProjStops.count), groundBlend, carveEnable),
                aerialTone: toneGain,
                stopEye0: eyes[0],
                stopEye1: eyes[1],
                stopEye2: eyes[2],
                stopEye3: eyes[3],
                stopEye4: eyes[4],
                stopEye5: eyes[5],
                stopEye6: eyes[6],
                stopEye7: eyes[7],
                stopGain0: gains[0],
                stopGain1: gains[1],
                stopGain2: gains[2],
                stopGain3: gains[3],
                stopGain4: gains[4],
                stopGain5: gains[5],
                stopGain6: gains[6],
                stopGain7: gains[7]
            )
            cachedSpu = spu
            encoder.setFragmentBytes(&spu, length: MemoryLayout<StreetProjUniforms>.stride, index: 1)
            for i in 0..<8 {
                let cCube = (i < activeProjStops.count) ? activeProjStops[i].stop.colorCube : fallbackColorCube
                let dCube = (i < activeProjStops.count) ? activeProjStops[i].stop.depthCube : fallbackDepthCube
                encoder.setFragmentTexture(cCube, index: 1 + i)
                encoder.setFragmentTexture(dCube, index: 9 + i)
            }
            encoder.setFragmentSamplerState(nearestSampler, index: 1)
        } else {
            encoder.setRenderPipelineState(gbuffer ? gbufferMeshPipeline : meshPipeline)
        }
        if useProjective4K {
            encoder.setDepthStencilState(c3mMarkStencilDepthState)
            encoder.setStencilReferenceValue(1)
        } else {
            encoder.setDepthStencilState(meshDepthState)
        }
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

        // 2.2. Stencil-masked Watertight Sparse-TSDF Fused Street Mesh pass (stencil == 0):
        //      Fills ONLY carved under-tree cavities & gaps where C3M was absent — NEVER pokes
        //      half-cars or floating traffic scraps through intact z20 asphalt roads!
        let altAboveStreet = activeProjStops.first.map { pose.eye.z - $0.stop.eyeEnu.z } ?? 100.0
        if useProjective4K, altAboveStreet < 26.0, var spu = cachedSpu, let fused = fusedStreetMesh, fused.indexCount > 0 {
            encoder.setRenderPipelineState(fusedStreetPipeline)
            encoder.setDepthStencilState(fusedFillStencilDepthState)
            encoder.setStencilReferenceValue(0)
            encoder.setDepthBias(2.0, slopeScale: 2.0, clamp: 0.002)
            encoder.setVertexBuffer(fused.posBuffer, offset: 0, index: 0)
            encoder.setVertexBuffer(fused.normBuffer, offset: 0, index: 1)
            encoder.setVertexBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 2)
            encoder.setFragmentBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&spu, length: MemoryLayout<StreetProjUniforms>.stride, index: 1)
            for i in 0..<8 {
                let cCube = (i < activeProjStops.count) ? activeProjStops[i].stop.colorCube : fallbackColorCube
                let dCube = (i < activeProjStops.count) ? activeProjStops[i].stop.depthCube : fallbackDepthCube
                encoder.setFragmentTexture(cCube, index: 1 + i)
                encoder.setFragmentTexture(dCube, index: 9 + i)
            }
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.setFragmentSamplerState(nearestSampler, index: 1)
            encoder.drawIndexedPrimitives(
                type: .triangle,
                indexCount: fused.indexCount,
                indexType: .uint32,
                indexBuffer: fused.indexBuffer,
                indexBufferOffset: 0
            )
            encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
        }

        if gbuffer { return }

        // 2.5. Native 3D Gaussian Splat Z-composite pass (street-corridor altitude-faded so bird's-eye Flyover stays crisp!)
        if includeOverlays, showGaussianSplat, splatBlendAlpha > 0.01, let splatTex = cachedSplatTextures {
            var effAlpha = splatBlendAlpha
            if !splatStandaloneMode && !splatSplitEnabled, let gs = splatEngine {
                let altAboveBlock = pose.eye.z - gs.blockCenterEnu.z
                let distHoriz = hypot(pose.eye.x - gs.blockCenterEnu.x, pose.eye.y - gs.blockCenterEnu.y)
                let altFade = 1.0 - Self.smoothstep(45.0, 95.0, altAboveBlock)
                let distFade = 1.0 - Self.smoothstep(95.0, 165.0, distHoriz)
                effAlpha *= altFade * distFade
            }
            if effAlpha > 0.01 {
                var su = SplatCompositeUniforms(
                    meta: SIMD4<Float>(effAlpha, 0.8, 12_000.0, splatStandaloneMode ? 1.0 : 0.0),
                    split: SIMD4<Float>(splatSplitPosition, splatSplitEnabled ? 1.0 : 0.0, 0, 0)
                )
                encoder.setRenderPipelineState(splatCompositePipeline)
                encoder.setDepthStencilState(splatStandaloneMode ? skyDepthState : meshDepthState)
                encoder.setFragmentBytes(&su, length: MemoryLayout<SplatCompositeUniforms>.stride, index: 0)
                encoder.setFragmentTexture(splatTex.color, index: 0)
                encoder.setFragmentTexture(splatTex.depth, index: 1)
                encoder.setFragmentSamplerState(linearSampler, index: 0)
                encoder.setFragmentSamplerState(nearestSampler, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        }

        // 3. Optional Edgebreaker wireframe overlay pass
        if mode == .wireframe {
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

        guard includeOverlays else { return }

        // 4. 3D Look Around street capture orbs draped along the roads (when in aerial mode)
        if showStreetNodes, freeCameraPose == nil, let orbBuf = streetOrbBuffer, streetOrbCount > 0 {
            encoder.setRenderPipelineState(orbPipeline)
            encoder.setVertexBuffer(orbBuf, offset: 0, index: 0)

            // Pass 4a: subtle x-ray glimpse through tall buildings so street trails remain readable in canyons
            u.viewportSize.z = 0.24
            encoder.setDepthStencilState(skyDepthState)
            encoder.setVertexBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: streetOrbCount)

            // Pass 4b: crisp full-brightness depth-tested orbs directly on visible road surfaces
            u.viewportSize.z = 1.0
            encoder.setDepthStencilState(wireDepthState)
            encoder.setVertexBytes(&u, length: MemoryLayout<SceneUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: streetOrbCount)
        }

        // 5. Live Look Around 360° panorama overlay blended in locked ENU sync
        if let pano = activeStreetPano, streetOverlayAlpha > 0.005 {
            var pu = buildStreetPanoUniforms(pano: pano, invViewProj: invVp, alpha: streetOverlayAlpha)
            encoder.setRenderPipelineState(streetPanoPipeline)
            encoder.setDepthStencilState(skyDepthState)
            encoder.setFragmentBytes(&pu, length: MemoryLayout<StreetPanoUniforms>.stride, index: 0)
            for i in 0..<6 {
                let tex = (i < pano.textures.count ? pano.textures[i] : nil) ?? fallbackTexture
                encoder.setFragmentTexture(tex, index: i)
            }
            encoder.setFragmentSamplerState(linearSampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        // 6. Query photo verification overlay (when viewing a solved 6-DoF localization)
        if let photoTex = queryPhotoTexture, queryPhotoAlpha > 0.005 {
            let vpAspect = aspect
            let scaleX: Float
            let scaleY: Float
            if queryPhotoAspect > vpAspect {
                scaleX = 1.0
                scaleY = vpAspect / queryPhotoAspect
            } else {
                scaleX = queryPhotoAspect / vpAspect
                scaleY = 1.0
            }
            var pu = PhotoOverlayUniforms(
                uvScaleOffset: SIMD4<Float>(scaleX, scaleY, (1.0 - scaleX) * 0.5, (1.0 - scaleY) * 0.5),
                alphaMeta: SIMD4<Float>(queryPhotoAlpha, 0, 0, 0)
            )
            encoder.setRenderPipelineState(photoOverlayPipeline)
            encoder.setDepthStencilState(skyDepthState)
            encoder.setFragmentBytes(&pu, length: MemoryLayout<PhotoOverlayUniforms>.stride, index: 0)
            encoder.setFragmentTexture(photoTex, index: 0)
            encoder.setFragmentSamplerState(linearSampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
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

        // Smooth continuous 6-DoF Street-to-Sky Free-Fly physics (1.7 m sidewalk <-> 1,000 m bird's-eye!)
        if freeFlyActive, var free = freeCameraPose {
            var moveDir = SIMD3<Float>(0, 0, 0)
            if heldMoveKeys.contains("w") || heldMoveKeys.contains("up") { moveDir += free.forward }
            if heldMoveKeys.contains("s") || heldMoveKeys.contains("down") { moveDir -= free.forward }
            if heldMoveKeys.contains("d") || heldMoveKeys.contains("right") { moveDir += free.right }
            if heldMoveKeys.contains("a") || heldMoveKeys.contains("left") { moveDir -= free.right }
            if heldMoveKeys.contains("e") || heldMoveKeys.contains(" ") { moveDir += SIMD3<Float>(0, 0, 1) }
            if heldMoveKeys.contains("q") || heldMoveKeys.contains("c") { moveDir -= SIMD3<Float>(0, 0, 1) }

            let altAboveGround = max(0.0, free.eye.z - minUpMeters)
            let baseSpeed = max(5.5, min(160.0, 6.5 + altAboveGround * 0.42))
            let targetSpeed = shiftBoostHeld ? (baseSpeed * 3.0) : baseSpeed
            let targetVel = (length(moveDir) > 1e-4) ? (normalize(moveDir) * targetSpeed) : .zero
            let accel = 1.0 - exp(-dt * 12.0)
            freeFlyVelocity += (targetVel - freeFlyVelocity) * accel
            if length(freeFlyVelocity) > 0.02 {
                free.eye += freeFlyVelocity * dt
                free.eye.z = max(minUpMeters - 25.0, min(minUpMeters + 2200.0, free.eye.z))
                freeCameraPose = free
            }
        } else {
            freeFlyVelocity = .zero
            if autoOrbit && freeCameraPose == nil {
                targetYawDeg += 8.0 * dt
                if targetYawDeg > 360 { targetYawDeg -= 360 }
            }
            let alpha = 1.0 - exp(-dt * 18.0)
            smoothYawDeg += (targetYawDeg - smoothYawDeg) * alpha
            smoothPitchDeg += (targetPitchDeg - smoothPitchDeg) * alpha
            smoothDistance += (targetDistance - smoothDistance) * alpha
            smoothFocusEnu += (targetFocusEnu - smoothFocusEnu) * alpha
        }

        let sz = view.drawableSize
        let pose = currentEffectiveCameraPose()

        // Render 3D Gaussian Splats on GPU compute queue ONLY when visible (skip at high bird's-eye altitude!)
        let shouldRenderSplat: Bool = {
            guard showGaussianSplat, splatBlendAlpha > 0.01, let gs = splatEngine, gs.gaussianCount > 0 else {
                return false
            }
            if splatStandaloneMode || splatSplitEnabled { return true }
            let altAboveBlock = pose.eye.z - gs.blockCenterEnu.z
            let distHoriz = hypot(pose.eye.x - gs.blockCenterEnu.x, pose.eye.y - gs.blockCenterEnu.y)
            return altAboveBlock < 96.0 && distHoriz < 168.0
        }()
        if shouldRenderSplat, let gs = splatEngine {
            let maxDim: Float = 1152.0
            let aspect = max(0.2, Float(sz.width) / max(Float(sz.height), 1.0))
            let gsW: Int
            let gsH: Int
            if aspect >= 1.0 {
                gsW = max(256, min(Int(sz.width), Int(maxDim)) & ~15)
                gsH = max(160, Int(round(Float(gsW) / aspect)) & ~15)
            } else {
                gsH = max(256, min(Int(sz.height), Int(maxDim)) & ~15)
                gsW = max(160, Int(round(Float(gsH) * aspect)) & ~15)
            }
            cachedSplatTextures = gs.renderForDisplay(
                pose: pose,
                width: gsW,
                height: gsH,
                compositeWithFlyover: !splatStandaloneMode
            )
        } else {
            cachedSplatTextures = nil
        }

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
            return
        }

        encodeScene(encoder: encoder, pose: pose, width: Float(sz.width), height: Float(sz.height), gbuffer: false)
        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    /// Render a single undistorted pinhole perspective view directly from a Look Around 6-face panorama
    /// using our exact `streetPanoPipeline` shader (zero coordinate drift against Flyover 3D!).
    func renderStreetPanoPinhole(
        pano: ActiveStreetPano,
        pose: FreeCameraPose,
        width: Int,
        height: Int
    ) -> Data? {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .managed

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float_stencil8, width: width, height: height, mipmapped: false
        )
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private

        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.45, green: 0.65, blue: 0.88, alpha: 1.0)
        pass.depthAttachment.texture = depthTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0
        pass.stencilAttachment.texture = depthTex
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare
        pass.stencilAttachment.clearStencil = 0

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        let aspect = Float(width) / max(Float(height), 1.0)
        let (_, invVp) = computeMatrices(pose: pose, aspect: aspect)
        var pu = buildStreetPanoUniforms(pano: pano, invViewProj: invVp, alpha: 1.0)
        enc.setRenderPipelineState(streetPanoPipeline)
        enc.setDepthStencilState(skyDepthState)
        enc.setFragmentBytes(&pu, length: MemoryLayout<StreetPanoUniforms>.stride, index: 0)
        for i in 0..<6 {
            let tex = (i < pano.textures.count ? pano.textures[i] : nil) ?? fallbackTexture
            enc.setFragmentTexture(tex, index: i)
        }
        enc.setFragmentSamplerState(linearSampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        if let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.synchronize(resource: colorTex)
            blit.endEncoding()
        }
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        colorTex.getBytes(&bgra, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var rgba = [UInt8](repeating: 255, count: bgra.count)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            rgba[i]     = bgra[i + 2]
            rgba[i + 1] = bgra[i + 1]
            rgba[i + 2] = bgra[i]
            rgba[i + 3] = 255
        }
        return Data(rgba)
    }

    /// Dual-target offscreen Metal render returning BOTH RGB and exact per-pixel ENU World-XYZ (`rgba32Float`).
    func renderGBuffer(
        pose: FreeCameraPose,
        width: Int,
        height: Int,
        modeOverride: FlyoverRenderMode? = .photogrammetry
    ) -> MetalGBufferCapture? {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .managed

        let xyzDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false
        )
        xyzDesc.usage = [.renderTarget, .shaderRead]
        xyzDesc.storageMode = .managed

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float_stencil8, width: width, height: height, mipmapped: false
        )
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private

        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let xyzTex = device.makeTexture(descriptor: xyzDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.08, green: 0.12, blue: 0.20, alpha: 1.0)

        pass.colorAttachments[1].texture = xyzTex
        pass.colorAttachments[1].loadAction = .clear
        pass.colorAttachments[1].storeAction = .store
        pass.colorAttachments[1].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        pass.depthAttachment.texture = depthTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0
        pass.stencilAttachment.texture = depthTex
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare
        pass.stencilAttachment.clearStencil = 0

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encodeScene(
            encoder: enc,
            pose: pose,
            width: Float(width),
            height: Float(height),
            gbuffer: true,
            modeOverride: modeOverride,
            includeOverlays: false
        )
        enc.endEncoding()

        if let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.synchronize(resource: colorTex)
            blit.synchronize(resource: xyzTex)
            blit.endEncoding()
        }
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        colorTex.getBytes(&bgra, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var rgba = [UInt8](repeating: 0, count: bgra.count)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            rgba[i]     = bgra[i + 2]
            rgba[i + 1] = bgra[i + 1]
            rgba[i + 2] = bgra[i]
            rgba[i + 3] = 255
        }

        var xyzData = Data(count: width * height * 16)
        xyzData.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                xyzTex.getBytes(base, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }

        var validCount = 0
        var sampledDepths: [Float] = []
        sampledDepths.reserveCapacity(1024)
        let stridePixels = max(1, (width * height) / 1024)
        xyzData.withUnsafeBytes { ptr in
            let floats = ptr.bindMemory(to: Float.self)
            let totalPix = width * height
            for p in 0..<totalPix {
                let base = p * 4
                if floats[base + 3] > 0.5 {
                    validCount += 1
                    if p % stridePixels == 0 {
                        let d = length(SIMD3<Float>(floats[base], floats[base + 1], floats[base + 2]) - pose.eye)
                        if d.isFinite { sampledDepths.append(d) }
                    }
                }
            }
        }
        sampledDepths.sort()
        let p25Depth = sampledDepths.isEmpty ? 0 : sampledDepths[sampledDepths.count / 4]
        let validFrac = Float(validCount) / Float(max(width * height, 1))

        let rgbaData = Data(rgba)
        guard let cg = cgImageFromRgba(rgbaData, width: width, height: height) else { return nil }
        return MetalGBufferCapture(
            width: width,
            height: height,
            rgba: rgbaData,
            worldXyzBytes: xyzData,
            validFraction: validFrac,
            nearDepthP25: p25Depth,
            cgImage: cg
        )
    }

    /// Headless offscreen PNG renderer (supports current overlays including Look Around & Query Photo!).
    func renderPreviewPNG(
        width: Int,
        height: Int,
        to url: URL,
        poseOverride: FreeCameraPose? = nil,
        includeOverlays: Bool = true
    ) throws {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .managed

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float_stencil8, width: width, height: height, mipmapped: false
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
        pass.stencilAttachment.texture = depthTex
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare
        pass.stencilAttachment.clearStencil = 0

        let pose = poseOverride ?? currentEffectiveCameraPose()
        if includeOverlays, showGaussianSplat, splatBlendAlpha > 0.01, let gs = splatEngine, gs.gaussianCount > 0 {
            cachedSplatTextures = gs.renderForDisplay(
                pose: pose,
                width: width,
                height: height,
                compositeWithFlyover: !splatStandaloneMode
            )
        } else {
            cachedSplatTextures = nil
        }

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
            throw NSError(domain: "Flyover3D", code: 2)
        }
        encodeScene(
            encoder: enc,
            pose: pose,
            width: Float(width),
            height: Float(height),
            gbuffer: false,
            includeOverlays: includeOverlays
        )
        enc.endEncoding()

        if let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.synchronize(resource: colorTex)
            blit.endEncoding()
        }
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        colorTex.getBytes(&bgra, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var rgba = [UInt8](repeating: 0, count: bgra.count)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            rgba[i]     = bgra[i + 2]
            rgba[i + 1] = bgra[i + 1]
            rgba[i + 2] = bgra[i]
            rgba[i + 3] = 255
        }
        guard let cg = cgImageFromRgba(Data(rgba), width: width, height: height) else {
            throw NSError(domain: "Flyover3D", code: 3)
        }
        try writeCGImagePNG(cg, to: url)
    }
}

func cgImageFromRgba(_ rgba: Data, width: Int, height: Int) -> CGImage? {
    guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
    return CGImage(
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
    )
}

func writeCGImagePNG(_ cgImage: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: cgImage)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "Flyover3D", code: 4, userInfo: [NSLocalizedDescriptionKey: "PNG encode failed"])
    }
    try png.write(to: url)
}

private func viewMatrix(
    eye: SIMD3<Float>,
    right: SIMD3<Float>,
    up: SIMD3<Float>,
    forward: SIMD3<Float>
) -> simd_float4x4 {
    simd_float4x4(columns: (
        SIMD4<Float>(right.x, up.x, -forward.x, 0),
        SIMD4<Float>(right.y, up.y, -forward.y, 0),
        SIMD4<Float>(right.z, up.z, -forward.z, 0),
        SIMD4<Float>(-dot(right, eye), -dot(up, eye), dot(forward, eye), 1)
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
    private var dragDownPoint: NSPoint?
    private var didDrag: Bool = false
    private var keyDownMonitor: Any?
    private var keyUpMonitor: Any?
    private var flagsMonitor: Any?

    override var acceptsFirstResponder: Bool { true }

    deinit {
        removeKeyMonitors()
    }

    private func removeKeyMonitors() {
        if let m = keyDownMonitor { NSEvent.removeMonitor(m); keyDownMonitor = nil }
        if let m = keyUpMonitor { NSEvent.removeMonitor(m); keyUpMonitor = nil }
        if let m = flagsMonitor { NSEvent.removeMonitor(m); flagsMonitor = nil }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeKeyMonitors()
            flyoverRenderer?.heldMoveKeys.removeAll()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let win = window else { return }
        DispatchQueue.main.async { [weak self, weak win] in
            guard let self, let win else { return }
            win.makeFirstResponder(self)
        }
        if keyDownMonitor == nil {
            keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let myWindow = self.window, event.window === myWindow else {
                    return event
                }
                if myWindow.firstResponder is NSTextView {
                    return event
                }
                let mods = event.modifierFlags.intersection([.command, .control, .option])
                if !mods.isEmpty {
                    return event
                }
                return self.handleShortcutKey(event) ? nil : event
            }
        }
        if keyUpMonitor == nil {
            keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                guard let self, let renderer = self.flyoverRenderer else { return event }
                if let token = Self.movementKeyToken(event) {
                    renderer.heldMoveKeys.remove(token)
                }
                return event
            }
        }
        if flagsMonitor == nil {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                self?.flyoverRenderer?.shiftBoostHeld = event.modifierFlags.contains(.shift)
                return event
            }
        }
    }

    private static func movementKeyToken(_ event: NSEvent) -> String? {
        switch event.keyCode {
        case 126: return "up"
        case 125: return "down"
        case 123: return "left"
        case 124: return "right"
        default: break
        }
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if ["w", "a", "s", "d", "q", "e", "c", " "].contains(ch) {
            return ch
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        lastDrag = pt
        dragDownPoint = pt
        didDrag = false
        if let store, store.autoOrbit {
            store.autoOrbit = false
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragDownPoint = nil }
        guard !didDrag, let renderer = flyoverRenderer, let store else { return }
        let pt = convert(event.locationInWindow, from: nil)

        // Manual 3D landmark picking mode (for 4-point Locate Photo precision solver)
        if store.isPicking3DLandmark {
            let nx = Float(pt.x / max(bounds.width, 1))
            let ny = Float(1.0 - pt.y / max(bounds.height, 1))
            let aspect = Float(bounds.width / max(bounds.height, 1))
            if let worldPt = renderer.pickWorldPoint(normalizedTopLeftX: nx, normalizedTopLeftY: ny, aspect: aspect) {
                store.recordPicked3DLandmark(worldPt)
            }
            return
        }

        // Click on any 3D Look Around street orb -> drop directly into 4K Street <-> Sky Free-Fly!
        if let hit = renderer.hitTestStreetNode(at: pt, viewSize: bounds.size) {
            store.flyToStreetNode(hit)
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
        guard let renderer = flyoverRenderer, let store else { return }
        let pt = convert(event.locationInWindow, from: nil)
        defer { lastDrag = pt }
        guard let prev = lastDrag else { return }
        let dx = Float(pt.x - prev.x)
        let dy = Float(pt.y - prev.y)
        if let down = dragDownPoint, hypot(pt.x - down.x, pt.y - down.y) > 4.0 {
            didDrag = true
        }

        // In Street View / Free-Fly / Localized Camera mode: drag rotates head smoothly in 360°
        if let free = renderer.freeCameraPose {
            if forcePan && renderer.freeFlyActive {
                let altAbove = max(0.0, free.eye.z - renderer.minUpMeters)
                let panScale = max(0.08, min(1.8, 0.08 + altAbove * 0.004))
                var moved = free
                moved.eye -= free.right * (dx * panScale)
                moved.eye -= free.up * (dy * panScale)
                renderer.freeCameraPose = moved
                return
            }
            let newYaw = free.yawDeg - dx * 0.25
            let newPitch = max(-85.0, min(85.0, free.pitchDeg - dy * 0.22))
            let updated = FreeCameraPose.fromYawPitchRoll(
                eye: free.eye, yawDeg: newYaw, pitchDeg: newPitch, fovYDeg: free.fovYDeg
            )
            renderer.freeCameraPose = updated
            if !renderer.freeFlyActive {
                store.freeCameraPose = updated
            }
            return
        }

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
        guard let renderer = flyoverRenderer, let store else { return }
        if var free = renderer.freeCameraPose {
            if renderer.freeFlyActive && !event.modifierFlags.contains(.option) {
                // In Street-to-Sky Free-Fly mode: scroll glides smoothly forward/backward along gaze!
                let altAbove = max(0.0, free.eye.z - renderer.minUpMeters)
                let stepScale = max(0.25, min(6.0, 0.35 + altAbove * 0.025))
                let delta = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.14 : 1.1)
                free.eye += free.forward * (delta * stepScale)
                free.eye.z = max(renderer.minUpMeters - 25.0, min(renderer.minUpMeters + 2200.0, free.eye.z))
                renderer.freeCameraPose = free
                return
            }
            // Scroll adjusts FOV in street/localized mode; scrolling far out exits back to aerial!
            let delta = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.12 : 1.0)
            let nextFov = free.fovYDeg - delta
            if nextFov > 92.0 && store.activeStreetPano != nil {
                store.exitStreetView()
                return
            }
            free.fovYDeg = max(20.0, min(88.0, nextFov))
            renderer.freeCameraPose = free
            if !renderer.freeFlyActive {
                store.freeCameraPose = free
            }
            return
        }
        let factor = exp(-Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06))
        renderer.targetDistance = max(12.0, min(5000.0, renderer.targetDistance * factor))
        syncBackToStore()
    }

    override func magnify(with event: NSEvent) {
        guard let renderer = flyoverRenderer, let store else { return }
        if var free = renderer.freeCameraPose {
            free.fovYDeg = max(20.0, min(88.0, free.fovYDeg * exp(-Float(event.magnification) * 0.8)))
            renderer.freeCameraPose = free
            store.freeCameraPose = free
            return
        }
        let factor = exp(-Float(event.magnification) * 1.4)
        renderer.targetDistance = max(30.0, min(5000.0, renderer.targetDistance * factor))
        syncBackToStore()
    }

    override func keyDown(with event: NSEvent) {
        if !handleShortcutKey(event) {
            super.keyDown(with: event)
        }
    }

    @discardableResult
    private func handleShortcutKey(_ event: NSEvent) -> Bool {
        guard let renderer = flyoverRenderer, let store else { return false }
        if event.keyCode == 53 { // Escape exits street view / free-fly / localization overlay
            renderer.heldMoveKeys.removeAll()
            if store.activeStreetPano != nil {
                store.exitStreetView()
                return true
            }
            if store.freeFlyMode {
                store.exitFreeFlyMode()
                return true
            }
            if store.freeCameraPose != nil {
                store.clearLocalizationOverlay()
                return true
            }
            if store.isPicking3DLandmark {
                store.isPicking3DLandmark = false
                store.pendingManualPairIndex = nil
                return true
            }
            return false
        }

        // If standing inside a 360° Photo stop and pressing WASD/arrows/E/Q, glide straight into Free-Fly!
        if store.activeStreetPano != nil, let moveTok = Self.movementKeyToken(event) {
            let curPose = renderer.currentEffectiveCameraPose()
            store.enterFreeFlyMode(pose: curPose)
            renderer.freeFlyActive = true
            renderer.heldMoveKeys.insert(moveTok)
            renderer.shiftBoostHeld = event.modifierFlags.contains(.shift)
            return true
        }

        // Smooth held-key 6-DoF movement when Free-Fly is active!
        if renderer.freeFlyActive, let moveTok = Self.movementKeyToken(event) {
            renderer.heldMoveKeys.insert(moveTok)
            renderer.shiftBoostHeld = event.modifierFlags.contains(.shift)
            return true
        }

        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let yaw = renderer.targetYawDeg * .pi / 180.0
        let fwd = SIMD3<Float>(sin(yaw), cos(yaw), 0)
        let right = SIMD3<Float>(cos(yaw), -sin(yaw), 0)
        let step = max(8.0, renderer.targetDistance * 0.09)

        switch ch {
        case "f":
            renderer.heldMoveKeys.removeAll()
            store.toggleFreeFlyMode()
            return true
        case "g":
            store.toggleGaussianSplatDisplay()
            return true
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
            renderer.heldMoveKeys.removeAll()
            store.exitFreeFlyMode()
            store.exitStreetView()
            store.clearLocalizationOverlay()
            store.resetCamera()
            renderer.snapCamera(
                yawDeg: store.cameraYawDeg,
                pitchDeg: store.cameraPitchDeg,
                distance: store.cameraDistance,
                target: store.cameraTargetEnu
            )
            return true
        case " ":
            store.autoOrbit.toggle()
            return true
        case "1": store.renderMode = .photogrammetry; return true
        case "2": store.renderMode = .xrayOctree; return true
        case "3": store.renderMode = .wireframe; return true
        case "4": store.renderMode = .elevation; return true
        case "h":
            let nextRaw = (store.heightFilter.rawValue + 1) % FlyoverHeightFilter.allCases.count
            store.heightFilter = FlyoverHeightFilter(rawValue: nextRaw) ?? .all
            return true
        case "l":
            store.toggleStreetNodesWithNotice()
            return true
        case "m":
            store.showMapSidebar.toggle()
            return true
        default:
            return false
        }
        syncBackToStore()
        return true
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
        var lastPhotoRevision: UInt64 = 0
        var lastFreeCameraRev: UInt64 = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FlyoverMTKView {
        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = FlyoverMetalRenderer(device: device) else {
            return FlyoverMTKView()
        }
        let view = FlyoverMTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float_stencil8
        view.clearStencil = 0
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
        store.attachRenderer(renderer)
        return view
    }

    func updateNSView(_ view: FlyoverMTKView, context: Context) {
        guard let renderer = context.coordinator.renderer else { return }
        view.store = store
        renderer.renderMode = store.renderMode
        renderer.heightFilter = store.heightFilter
        renderer.autoOrbit = store.autoOrbit
        renderer.showStreetNodes = store.showStreetNodes
        renderer.sunAzimuthDeg = store.sunAzimuthDeg
        renderer.sunElevationDeg = store.sunElevationDeg
        renderer.freeFlyActive = store.freeFlyMode
        renderer.showStreetMesh = store.showStreetMesh
        renderer.showGaussianSplat = store.showGaussianSplat
        renderer.splatStandaloneMode = store.splatStandaloneMode
        renderer.splatBlendAlpha = store.splatBlendAlpha
        renderer.splatSplitEnabled = store.splatSplitEnabled
        renderer.splatSplitPosition = store.splatSplitPosition
        if context.coordinator.lastFreeCameraRev != store.freeCameraRevision {
            context.coordinator.lastFreeCameraRev = store.freeCameraRevision
            renderer.freeCameraPose = store.freeCameraPose
        }
        renderer.activeStreetPano = store.activeStreetPano
        renderer.streetOverlayAlpha = store.streetOverlayAlpha
        renderer.queryPhotoAlpha = store.queryPhotoOverlayAlpha

        if context.coordinator.lastPhotoRevision != store.queryPhotoRevision {
            context.coordinator.lastPhotoRevision = store.queryPhotoRevision
            renderer.uploadQueryPhoto(cgImage: store.queryPhotoImage)
        }

        let span = store.elevationSpanMeters
        renderer.minUpMeters = span.0
        renderer.maxUpMeters = span.1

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
        renderer.uploadStreetNodesIfNeeded(store.streetNodes, revision: store.streetNodesRevision)
    }
}
