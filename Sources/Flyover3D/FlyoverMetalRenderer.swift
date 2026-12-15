import AppKit
import CoreGraphics
import Foundation
import HoverCalendarKit
import Metal
import MetalKit
import SwiftUI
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

// ---------------- Multi-View Projective 4K MCP4 Street Mesh (Apple Maps ULR) ----------------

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

struct MCP4AccumUniforms {
    float4x4 viewProj;
    float4 camEye;
    float4 camForward;
    float4 stopEye;   // xyz = stop eye ENU, w = proximityWeight
    float4 enuToRig0;
    float4 enuToRig1;
    float4 enuToRig2;
    FaceShaderParams face[6];
};

struct MCP4AccumOut {
    float4 position [[position]];
    float3 worldPos;
    float3 worldNormal;
    float  zCam;
};

vertex MCP4AccumOut mcp4_accum_vertex(
    uint vid [[vertex_id]],
    const device packed_float3* positions [[buffer(0)]],
    const device packed_float3* normals   [[buffer(1)]],
    constant MCP4AccumUniforms& u         [[buffer(2)]]
) {
    float3 p = float3(positions[vid]);
    MCP4AccumOut o;
    o.position = u.viewProj * float4(p, 1.0);
    o.worldPos = p;
    o.worldNormal = float3(normals[vid]);
    o.zCam = dot(p - u.camEye.xyz, u.camForward.xyz);
    return o;
}

struct MCP4StopOut {
    float4 color [[color(0)]]; // rgb = 4K HEIC color, a = radial range fade
    float4 depth [[color(1)]]; // r = camera-Z depth (meters)
};

fragment MCP4StopOut mcp4_stop_fragment(
    MCP4AccumOut in [[stage_in]],
    constant MCP4AccumUniforms& u  [[buffer(0)]],
    texture2d<float> f0            [[texture(0)]],
    texture2d<float> f1            [[texture(1)]],
    texture2d<float> f2            [[texture(2)]],
    texture2d<float> f3            [[texture(3)]],
    texture2d<float> f4            [[texture(4)]],
    texture2d<float> f5            [[texture(5)]],
    sampler s                      [[sampler(0)]]
) {
    if (in.zCam <= 0.1) discard_fragment();
    float3 dStop = in.worldPos - u.stopEye.xyz;
    float rStop = length(dStop);
    if (rStop < 0.45) discard_fragment();
    // Skip capture car's own roof/body directly below the mast while keeping road pavement intact
    if (length(dStop.xy) < 2.5 && dStop.z < -0.15 && dStop.z > -2.05) discard_fragment();
    float3 rayEnu = dStop / rStop;
    // Dynamically reject ONLY extreme non-horizontal depth-cliff slivers as camera moves off-axis
    // NEVER discard horizontal road/sidewalk surfaces (abs(triNorm.z) > 0.45)!
    float camMove = length(u.camEye.xyz - u.stopEye.xyz);
    float minGrazing = smoothstep(1.8, 6.0, camMove) * 0.10;
    if (minGrazing > 0.01) {
        float3 dpdx = dfdx(in.worldPos);
        float3 dpdy = dfdy(in.worldPos);
        float3 cr = cross(dpdx, dpdy);
        float crLen = length(cr);
        if (crLen > 1e-8) {
            float3 triNorm = cr / crLen;
            if (abs(triNorm.z) <= 0.45) {
                float grazing = abs(dot(triNorm, rayEnu));
                if (grazing < minGrazing) discard_fragment();
            }
        }
    }
    float3 rayRig = normalize(float3(
        dot(u.enuToRig0.xyz, rayEnu),
        dot(u.enuToRig1.xyz, rayEnu),
        dot(u.enuToRig2.xyz, rayEnu)
    ));

    float4 acc = float4(0.0);
    acc += sampleStreetFace(f0, s, rayRig, u.face[0], 0);
    acc += sampleStreetFace(f1, s, rayRig, u.face[1], 1);
    acc += sampleStreetFace(f2, s, rayRig, u.face[2], 2);
    acc += sampleStreetFace(f3, s, rayRig, u.face[3], 3);
    acc += sampleStreetFace(f4, s, rayRig, u.face[4], 4);
    acc += sampleStreetFace(f5, s, rayRig, u.face[5], 5);
    if (acc.w <= 1e-4) discard_fragment();

    float3 rgb = clamp(acc.rgb / acc.w, 0.0, 1.0);
    float rangeFade = 1.0 - smoothstep(42.0, 58.0, rStop);
    MCP4StopOut o;
    o.color = float4(rgb, rangeFade);
    o.depth = float4(in.zCam, 0.0, 0.0, 1.0);
    return o;
}

struct MCP4CompositeUniforms {
    float4 meta; // x = streetBlend, y = nearZ, z = farZ, w = stopBMixWeight (0 = Stop A only, 0..1 = smooth 3D morph to Stop B)
};

struct SplatCompositeOut {
    float4 color [[color(0)]];
    float  depth [[depth(any)]];
};

fragment SplatCompositeOut mcp4_composite_fragment(
    SkyOut in [[stage_in]],
    constant MCP4CompositeUniforms& cu [[buffer(0)]],
    texture2d<float> colorA            [[texture(0)]],
    texture2d<float> depthA            [[texture(1)]],
    texture2d<float> colorB            [[texture(2)]],
    texture2d<float> depthB            [[texture(3)]]
) {
    uint2 px = uint2(clamp(in.position.xy, float2(0.0), float2(float(colorA.get_width() - 1), float(colorA.get_height() - 1))));
    float4 cA = colorA.read(px);
    float  zA = depthA.read(px).r;
    bool validA = (cA.a > 0.01 && zA > 0.08 && zA < 1e7);

    float tB = cu.meta.w; // < 0 means no Stop B rendered; >= 0 means Stop B available for blending & hole-fill
    bool validB = false;
    float4 cB = float4(0.0);
    float zB = 1e9;
    if (tB >= 0.0) {
        cB = colorB.read(px);
        zB = depthB.read(px).r;
        validB = (cB.a > 0.01 && zB > 0.08 && zB < 1e7);
    }

    if (!validA && !validB) discard_fragment();

    float3 col;
    float  rangeA;
    float  zOut;
    if (validA && !validB) {
        col = cA.rgb;
        rangeA = cA.a;
        zOut = zA;
    } else if (!validA && validB) {
        col = cB.rgb;
        rangeA = cB.a;
        zOut = zB;
    } else {
        col = mix(cA.rgb, cB.rgb, tB);
        rangeA = max(cA.a, cB.a);
        zOut = mix(zA, zB, tB);
    }

    float alpha = clamp(rangeA * cu.meta.x, 0.0, 1.0);
    if (alpha < 0.01) discard_fragment();

    float nearZ = cu.meta.y;
    float farZ  = cu.meta.z;
    // Recessed glass storefronts/doorways sit 1-3 m behind Flyover's coarse convex-hull building box
    float zBiased = max(nearZ + 0.05, zOut * 0.72 - 2.0);
    float ndcZ = (farZ / (farZ - nearZ)) - (nearZ * farZ) / ((farZ - nearZ) * zBiased);

    SplatCompositeOut o;
    o.color = float4(col, alpha);
    o.depth = clamp(ndcZ, 0.0, 0.9999);
    return o;
}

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

private struct MCP4DepthUniforms {
    var viewProj: simd_float4x4
    var camEye: SIMD4<Float>
    var camForward: SIMD4<Float>
    var stopEye: SIMD4<Float>
}

private struct MCP4AccumUniforms {
    var viewProj: simd_float4x4
    var camEye: SIMD4<Float>
    var camForward: SIMD4<Float>
    var stopEye: SIMD4<Float>
    var enuToRig0: SIMD4<Float>
    var enuToRig1: SIMD4<Float>
    var enuToRig2: SIMD4<Float>
    var face0: FaceShaderParams
    var face1: FaceShaderParams
    var face2: FaceShaderParams
    var face3: FaceShaderParams
    var face4: FaceShaderParams
    var face5: FaceShaderParams
}

private struct MCP4CompositeUniforms {
    var meta: SIMD4<Float>
}

struct GPUStreetMeshStop {
    let imdataId: UInt64
    let stop: FfiMuninStop
    let eyeEnu: SIMD3<Float>
    let lod: UInt32
    let posBuffer: MTLBuffer
    let normBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
    let textures: [MTLTexture?]
    fileprivate let enuToRig0: SIMD4<Float>
    fileprivate let enuToRig1: SIMD4<Float>
    fileprivate let enuToRig2: SIMD4<Float>
    fileprivate let faces: [FaceShaderParams]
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
    private let mcp4AccumPipeline: MTLRenderPipelineState
    private let mcp4CompositePipeline: MTLRenderPipelineState

    /// Shared native Metal 3D Gaussian Splatting engine (rendering & GPU training).
    let splatEngine: GaussianSplatEngine?

    private let skyDepthState: MTLDepthStencilState
    private let meshDepthState: MTLDepthStencilState
    private let wireDepthState: MTLDepthStencilState
    private let sampler: MTLSamplerState
    private let linearSampler: MTLSamplerState
    private let nearestSampler: MTLSamplerState
    private let fallbackTexture: MTLTexture

    // Instant 4K Independent-Depth 2-Stop Projective MCP4 Street World (Apple Maps Style)
    private var streetMeshStops: [UInt64: GPUStreetMeshStop] = [:]
    private var mcp4ColorA: MTLTexture?
    private var mcp4DepthA: MTLTexture?
    private var mcp4ColorB: MTLTexture?
    private var mcp4DepthB: MTLTexture?
    private var mcp4ZBufferTex: MTLTexture?
    private var mcp4TexW: Int = 0
    private var mcp4TexH: Int = 0
    private var activeMcp4Blend: Float = 0.0
    private var activeMcp4MixB: Float = 0.0
    var showStreetMesh: Bool = true
    var currentStreetMeshStopCount: Int { streetMeshStops.count }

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

            let gSkyDesc = MTLRenderPipelineDescriptor()
            gSkyDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            gSkyDesc.fragmentFunction = lib.makeFunction(name: "gbuffer_sky_fragment")
            gSkyDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            gSkyDesc.colorAttachments[1].pixelFormat = .rgba32Float
            gSkyDesc.depthAttachmentPixelFormat = .depth32Float
            self.gbufferSkyPipeline = try device.makeRenderPipelineState(descriptor: gSkyDesc)

            let gMeshDesc = MTLRenderPipelineDescriptor()
            gMeshDesc.vertexFunction = lib.makeFunction(name: "mesh_vertex")
            gMeshDesc.fragmentFunction = lib.makeFunction(name: "gbuffer_mesh_fragment")
            gMeshDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            gMeshDesc.colorAttachments[1].pixelFormat = .rgba32Float
            gMeshDesc.depthAttachmentPixelFormat = .depth32Float
            self.gbufferMeshPipeline = try device.makeRenderPipelineState(descriptor: gMeshDesc)

            let orbDesc = MTLRenderPipelineDescriptor()
            orbDesc.vertexFunction = lib.makeFunction(name: "orb_vertex")
            orbDesc.fragmentFunction = lib.makeFunction(name: "orb_fragment")
            orbDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            orbDesc.colorAttachments[0].isBlendingEnabled = true
            orbDesc.colorAttachments[0].rgbBlendOperation = .add
            orbDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            orbDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            orbDesc.depthAttachmentPixelFormat = .depth32Float
            self.orbPipeline = try device.makeRenderPipelineState(descriptor: orbDesc)

            let panoDesc = MTLRenderPipelineDescriptor()
            panoDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            panoDesc.fragmentFunction = lib.makeFunction(name: "street_pano_fragment")
            panoDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            panoDesc.colorAttachments[0].isBlendingEnabled = true
            panoDesc.colorAttachments[0].rgbBlendOperation = .add
            panoDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            panoDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            panoDesc.depthAttachmentPixelFormat = .depth32Float
            self.streetPanoPipeline = try device.makeRenderPipelineState(descriptor: panoDesc)

            let photoDesc = MTLRenderPipelineDescriptor()
            photoDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            photoDesc.fragmentFunction = lib.makeFunction(name: "photo_overlay_fragment")
            photoDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            photoDesc.colorAttachments[0].isBlendingEnabled = true
            photoDesc.colorAttachments[0].rgbBlendOperation = .add
            photoDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            photoDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            photoDesc.depthAttachmentPixelFormat = .depth32Float
            self.photoOverlayPipeline = try device.makeRenderPipelineState(descriptor: photoDesc)

            let splatDesc = MTLRenderPipelineDescriptor()
            splatDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            splatDesc.fragmentFunction = lib.makeFunction(name: "splat_composite_fragment")
            splatDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            splatDesc.colorAttachments[0].isBlendingEnabled = true
            splatDesc.colorAttachments[0].rgbBlendOperation = .add
            splatDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            splatDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            splatDesc.depthAttachmentPixelFormat = .depth32Float
            self.splatCompositePipeline = try device.makeRenderPipelineState(descriptor: splatDesc)

            let mDepthDesc = MTLRenderPipelineDescriptor()
            mDepthDesc.vertexFunction = lib.makeFunction(name: "mcp4_depth_vertex")
            mDepthDesc.fragmentFunction = lib.makeFunction(name: "mcp4_depth_fragment")
            mDepthDesc.colorAttachments[0].pixelFormat = .rg32Float
            mDepthDesc.depthAttachmentPixelFormat = .depth32Float
            self.mcp4DepthPipeline = try device.makeRenderPipelineState(descriptor: mDepthDesc)

            let mStopDesc = MTLRenderPipelineDescriptor()
            mStopDesc.vertexFunction = lib.makeFunction(name: "mcp4_accum_vertex")
            mStopDesc.fragmentFunction = lib.makeFunction(name: "mcp4_stop_fragment")
            mStopDesc.colorAttachments[0].pixelFormat = .rgba16Float
            mStopDesc.colorAttachments[1].pixelFormat = .r32Float
            mStopDesc.depthAttachmentPixelFormat = .depth32Float
            self.mcp4AccumPipeline = try device.makeRenderPipelineState(descriptor: mStopDesc)

            let mCompDesc = MTLRenderPipelineDescriptor()
            mCompDesc.vertexFunction = lib.makeFunction(name: "sky_vertex")
            mCompDesc.fragmentFunction = lib.makeFunction(name: "mcp4_composite_fragment")
            mCompDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            mCompDesc.colorAttachments[0].isBlendingEnabled = true
            mCompDesc.colorAttachments[0].rgbBlendOperation = .add
            mCompDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            mCompDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            mCompDesc.depthAttachmentPixelFormat = .depth32Float
            self.mcp4CompositePipeline = try device.makeRenderPipelineState(descriptor: mCompDesc)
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
    // Instant 4K Multi-View Projective MCP4 Street Mesh Management (Apple Maps ULR)
    // -----------------------------------------------------------------------

    func clearStreetMeshStops() {
        streetMeshStops.removeAll()
        activeMcp4Blend = 0.0
    }

    func loadedStreetMeshLod(for imdataId: UInt64) -> UInt32? {
        streetMeshStops[imdataId]?.lod
    }

    func upsertStreetMeshStop(
        stop: FfiMuninStop,
        mesh: FfiMuninProjectiveMesh,
        lod: UInt32,
        cameraEye: SIMD3<Float>,
        maxResidentStops: Int = 8
    ) {
        guard mesh.vertexCount > 0, mesh.triangleCount > 0,
              let posBuf = makeBuffer(from: mesh.positionsEnuBytes),
              let normBuf = makeBuffer(from: mesh.normalsEnuBytes),
              let idxBuf = makeBuffer(from: mesh.indicesBytes) else {
            return
        }

        // Batch-generate mipmaps for all 6 calibrated 4K HEIC faces in one command buffer!
        var textures = [MTLTexture?](repeating: nil, count: 6)
        let mipCmd = commandQueue.makeCommandBuffer()
        let blit = mipCmd?.makeBlitCommandEncoder()
        for f in mesh.faces where Int(f.face) < 6 {
            let w = Int(f.width)
            let h = Int(f.height)
            guard w > 0, h > 0, f.rgbaBytes.count >= w * h * 4 else { continue }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true
            )
            desc.usage = .shaderRead
            desc.storageMode = .managed
            guard let tex = device.makeTexture(descriptor: desc) else { continue }
            f.rgbaBytes.withUnsafeBytes { ptr in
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
            textures[Int(f.face)] = tex
        }
        blit?.endEncoding()
        mipCmd?.commit()

        let m = stop.enuToRig
        let r0 = m.count == 9 ? SIMD4<Float>(m[0], m[1], m[2], 0) : SIMD4<Float>(1, 0, 0, 0)
        let r1 = m.count == 9 ? SIMD4<Float>(m[3], m[4], m[5], 0) : SIMD4<Float>(0, 1, 0, 0)
        let r2 = m.count == 9 ? SIMD4<Float>(m[6], m[7], m[8], 0) : SIMD4<Float>(0, 0, 1, 0)

        var faceParams = [FaceShaderParams](repeating: .empty, count: 6)
        for idx in 0..<6 {
            guard textures[idx] != nil, !stop.faces.isEmpty else { continue }
            let cal = stop.faces.first(where: { Int($0.index) == idx })
                ?? stop.faces[min(idx, stop.faces.count - 1)]
            let fovS = cal.fovSDeg * .pi / 180.0
            let fovH = cal.fovHDeg * .pi / 180.0
            let cy = cal.cyDeg * .pi / 180.0
            guard fovS > 0.01, fovH > 0.01 else { continue }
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
            faceParams[idx] = FaceShaderParams(
                right: SIMD4<Float>(Float(rightR.x), Float(rightR.y), Float(rightR.z), 0),
                up: SIMD4<Float>(Float(upR.x), Float(upR.y), Float(upR.z), 0),
                forward: SIMD4<Float>(Float(fwdP.x), Float(fwdP.y), Float(fwdP.z), 0),
                lens: SIMD4<Float>(Float(1.0 / fovS), Float(1.0 / fovH), Float(cy), 1.0)
            )
        }

        let gpuStop = GPUStreetMeshStop(
            imdataId: stop.imdataId,
            stop: stop,
            eyeEnu: SIMD3<Float>(mesh.eyeEnu.east, mesh.eyeEnu.north, mesh.eyeEnu.up),
            lod: lod,
            posBuffer: posBuf,
            normBuffer: normBuf,
            indexBuffer: idxBuf,
            indexCount: Int(mesh.triangleCount) * 3,
            textures: textures,
            enuToRig0: r0,
            enuToRig1: r1,
            enuToRig2: r2,
            faces: faceParams
        )
        streetMeshStops[stop.imdataId] = gpuStop

        // Evict furthest stops beyond resident budget so VRAM stays lean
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

    private func ensureMcp4Targets(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        if mcp4TexW == width && mcp4TexH == height && mcp4ColorA != nil && mcp4ColorB != nil && mcp4ZBufferTex != nil {
            return
        }
        mcp4TexW = width
        mcp4TexH = height

        let cDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false
        )
        cDesc.usage = [.renderTarget, .shaderRead]
        cDesc.storageMode = .private
        mcp4ColorA = device.makeTexture(descriptor: cDesc)
        mcp4ColorB = device.makeTexture(descriptor: cDesc)

        let dDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: width, height: height, mipmapped: false
        )
        dDesc.usage = [.renderTarget, .shaderRead]
        dDesc.storageMode = .private
        mcp4DepthA = device.makeTexture(descriptor: dDesc)
        mcp4DepthB = device.makeTexture(descriptor: dDesc)

        let zDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: width, height: height, mipmapped: false
        )
        zDesc.usage = .renderTarget
        zDesc.storageMode = .private
        mcp4ZBufferTex = device.makeTexture(descriptor: zDesc)
    }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0.0, min(1.0, (x - edge0) / max(abs(edge1 - edge0), 1e-5) * (edge1 >= edge0 ? 1.0 : -1.0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Encode Apple Maps–style Independent-Depth 2-Stop 4K Projective MCP4 passes:
    /// Each stop renders cleanly in its OWN Z-buffer (zero cross-stop shards!), then smoothly
    /// cross-fades as you walk/fly between stops and fades into untouched Flyover above 16 m.
    private func encodeMcp4OffscreenPasses(
        cmdBuf: MTLCommandBuffer,
        pose: FreeCameraPose,
        width: Int,
        height: Int
    ) -> Float {
        activeMcp4MixB = -1.0
        guard showStreetMesh, activeStreetPano == nil, !splatStandaloneMode, !streetMeshStops.isEmpty else {
            return 0.0
        }

        let ranked = streetMeshStops.values
            .map { (stop: $0, dist: length($0.eyeEnu - pose.eye), horiz: hypot($0.eyeEnu.x - pose.eye.x, $0.eyeEnu.y - pose.eye.y)) }
            .filter { $0.horiz <= 92.0 }
            .sorted { $0.dist < $1.dist }

        guard let stopA = ranked.first else { return 0.0 }

        // Seamless Street <-> Bird's-Eye transition: 100% 4K MCP4 below 9 m, smooth cross-fade 9..28 m,
        // 0% above 28 m so Apple Flyover C3M aerial skyline remains 100% untouched!
        let altAboveRoad = pose.eye.z - stopA.stop.eyeEnu.z
        let altFade = 1.0 - Self.smoothstep(9.0, 28.0, altAboveRoad)
        let distFade = 1.0 - Self.smoothstep(44.0, 88.0, stopA.horiz)
        let blend = altFade * distFade
        if blend <= 0.005 { return 0.0 }

        ensureMcp4Targets(width: width, height: height)
        guard let cA = mcp4ColorA, let dA = mcp4DepthA,
              let cB = mcp4ColorB, let dB = mcp4DepthB,
              let zBufTex = mcp4ZBufferTex else {
            return 0.0
        }

        let aspect = Float(width) / max(Float(height), 1.0)
        let (vp, _) = computeMatrices(pose: pose, aspect: aspect)

        func drawSingleStop(_ s: GPUStreetMeshStop, colorTex: MTLTexture, depthTex: MTLTexture) {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colorTex
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[1].texture = depthTex
            pass.colorAttachments[1].loadAction = .clear
            pass.colorAttachments[1].storeAction = .store
            pass.colorAttachments[1].clearColor = MTLClearColor(red: 1e9, green: 0, blue: 0, alpha: 1)
            pass.depthAttachment.texture = zBufTex
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare
            pass.depthAttachment.clearDepth = 1.0

            guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
            enc.setRenderPipelineState(mcp4AccumPipeline)
            enc.setDepthStencilState(meshDepthState)
            enc.setCullMode(.none)
            var au = MCP4AccumUniforms(
                viewProj: vp,
                camEye: SIMD4<Float>(pose.eye.x, pose.eye.y, pose.eye.z, 0),
                camForward: SIMD4<Float>(pose.forward.x, pose.forward.y, pose.forward.z, 0),
                stopEye: SIMD4<Float>(s.eyeEnu.x, s.eyeEnu.y, s.eyeEnu.z, 1.0),
                enuToRig0: s.enuToRig0,
                enuToRig1: s.enuToRig1,
                enuToRig2: s.enuToRig2,
                face0: s.faces[0],
                face1: s.faces[1],
                face2: s.faces[2],
                face3: s.faces[3],
                face4: s.faces[4],
                face5: s.faces[5]
            )
            enc.setVertexBuffer(s.posBuffer, offset: 0, index: 0)
            enc.setVertexBuffer(s.normBuffer, offset: 0, index: 1)
            enc.setVertexBytes(&au, length: MemoryLayout<MCP4AccumUniforms>.stride, index: 2)
            enc.setFragmentBytes(&au, length: MemoryLayout<MCP4AccumUniforms>.stride, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            for fi in 0..<6 {
                enc.setFragmentTexture(s.textures[fi] ?? fallbackTexture, index: fi)
            }
            enc.drawIndexedPrimitives(
                type: .triangle,
                indexCount: s.indexCount,
                indexType: .uint32,
                indexBuffer: s.indexBuffer,
                indexBufferOffset: 0
            )
            enc.endEncoding()
        }

        // Always render closest stop cleanly in its own depth pass
        drawSingleStop(stopA.stop, colorTex: cA, depthTex: dA)

        // Always render 2nd closest stop (when within 65 m) so it seamlessly fills Stop A's car-footprint
        // & corner disocclusions even when tB is near 0, and smoothly cross-fades as you move down the street!
        if ranked.count >= 2 {
            let stopB = ranked[1]
            if stopB.horiz <= 65.0 {
                let wA: Float = 1.0 / pow(max(stopA.dist, 0.35), 3.0)
                let wB: Float = 1.0 / pow(max(stopB.dist, 0.35), 3.0)
                let tB = wB / max(wA + wB, 1e-6)
                drawSingleStop(stopB.stop, colorTex: cB, depthTex: dB)
                activeMcp4MixB = tB
            }
        }

        return blend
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

        // 2. Textured 3D photogrammetry mesh pass
        encoder.setRenderPipelineState(gbuffer ? gbufferMeshPipeline : meshPipeline)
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

        if gbuffer { return }

        // 2.4. Instant 4K Independent-Depth 2-Stop Projective MCP4 Street Mesh composite
        if includeOverlays, activeMcp4Blend > 0.005, !(showGaussianSplat && cachedSplatTextures != nil),
           let cA = mcp4ColorA, let dA = mcp4DepthA, let cB = mcp4ColorB, let dB = mcp4DepthB {
            var cu = MCP4CompositeUniforms(meta: SIMD4<Float>(activeMcp4Blend, 0.8, 12_000.0, activeMcp4MixB))
            encoder.setRenderPipelineState(mcp4CompositePipeline)
            encoder.setDepthStencilState(meshDepthState)
            encoder.setFragmentBytes(&cu, length: MemoryLayout<MCP4CompositeUniforms>.stride, index: 0)
            encoder.setFragmentTexture(cA, index: 0)
            encoder.setFragmentTexture(dA, index: 1)
            encoder.setFragmentTexture(cB, index: 2)
            encoder.setFragmentTexture(dB, index: 3)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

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
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return
        }

        // Run 2-pass offscreen 4K Multi-View Projective MCP4 Street Mesh BEFORE main pass (zero cost at bird's-eye!)
        if cachedSplatTextures == nil {
            activeMcp4Blend = encodeMcp4OffscreenPasses(
                cmdBuf: cmdBuf,
                pose: pose,
                width: max(1, Int(sz.width)),
                height: max(1, Int(sz.height))
            )
        } else {
            activeMcp4Blend = 0.0
        }

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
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
            pixelFormat: .depth32Float, width: width, height: height, mipmapped: false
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
            pixelFormat: .depth32Float, width: width, height: height, mipmapped: false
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
        if includeOverlays && cachedSplatTextures == nil {
            activeMcp4Blend = encodeMcp4OffscreenPasses(cmdBuf: cmdBuf, pose: pose, width: width, height: height)
        } else {
            activeMcp4Blend = 0.0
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
