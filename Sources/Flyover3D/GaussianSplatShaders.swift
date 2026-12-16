import Foundation

/// Pure Metal 3.0 compute & composite shaders for native Apple Silicon 3D Gaussian Splatting:
/// - EWA 3D→2D Gaussian covariance projection + degree-2 Spherical Harmonics
/// - Multi-level Blelloch exclusive prefix sum + 4-bit stable GPU radix sort (15b tile + 17b log-depth)
/// - 16×16 threadgroup-batched front-to-back alpha compositing with panoramic sky dome & depth export
/// - Exact 7×7 L1 + D-SSIM perceptual loss & analytical gradient gather
/// - SIMD-reduced back-to-front per-tile backward pass (Metal 3.0 hardware `atomic_float`)
/// - Exact analytical projection / EWA Jacobian / quaternion / scale / SH backward pass
/// - Per-parameter Adam optimizer with exponential mean LR schedule + Flyover Z-composite shader
let gaussianSplatMetalSource = """
#include <metal_stdlib>
using namespace metal;

// ---------------- Shared Uniform Structs (16-byte aligned) ----------------

struct GSCameraUniforms {
    float4 eye;            // xyz = ENU meters, w = nearZ
    float4 right;          // xyz = unit right ENU, w = farZ
    float4 up;             // xyz = unit up ENU, w = shDegree (0, 1, or 2)
    float4 forward;        // xyz = unit forward ENU, w = lossWeight
    float4 intrinsics;     // x = fx, y = fy, z = cx, w = cy
    uint4  dims;           // x = width, y = height, z = tilesX, w = tilesY
    uint4  counts;         // x = numGaussians, y = maxIntersections, z = hasSkyDome, w = skyW
    float4 bgAndMisc;      // xyz = fallback bg rgb, w = skyH
};

struct GSAdamParams {
    uint   numGaussians;
    uint   step;
    float  lrMean;
    float  lrSh0;
    float  lrShRest;
    float  lrOpacity;
    float  lrScale;
    float  lrQuat;
    float  beta1;
    float  beta2;
    float  eps;
    float  maxLogScale;
};

struct GSScanParams {
    uint count;
    uint numBlocks;
    uint shift;
    uint pad;
};

// ---------------- Spherical Harmonics Degree 2 Helpers ----------------

constant float SH_C0 = 0.28209479177387814f;
constant float SH_C1 = 0.4886025119029199f;
constant float SH_C2_0 = 1.0925484305920792f;
constant float SH_C2_1 = -1.0925484305920792f;
constant float SH_C2_2 = 0.31539156525252005f;
constant float SH_C2_3 = -1.0925484305920792f;
constant float SH_C2_4 = 0.5462742152960396f;

static inline float3 sampleSkyDome(
    float3 dir,
    const device float4* skyDome,
    uint hasSkyDome,
    uint skyW,
    uint skyH,
    float3 fallbackBg
) {
    if (hasSkyDome == 2) {
        return float3(0.0f); // premultiplied transparent background for live Flyover Z-compositing
    }
    if (hasSkyDome == 0 || skyW < 2 || skyH < 2) {
        // Clean analytical sky gradient fallback
        float up = clamp(dir.z, -1.0f, 1.0f);
        float3 horizon = float3(0.76f, 0.85f, 0.93f);
        float3 zenith  = float3(0.14f, 0.34f, 0.64f);
        float3 ground  = fallbackBg;
        if (up >= 0.0f) {
            return mix(horizon, zenith, smoothstep(0.0f, 0.75f, up));
        }
        return mix(horizon * 0.85f, ground, smoothstep(0.0f, -0.5f, up));
    }
    float az = atan2(dir.x, dir.y); // [-pi, pi]
    float u = fract(az / (2.0f * M_PI_F) + 1.0f);
    float el = asin(clamp(dir.z, -1.0f, 1.0f)); // [-pi/2, pi/2]
    float v = clamp(0.5f - el / M_PI_F, 0.0f, 1.0f);

    float fx = u * float(skyW - 1);
    float fy = v * float(skyH - 1);
    uint x0 = min(uint(fx), skyW - 1);
    uint y0 = min(uint(fy), skyH - 1);
    uint x1 = (x0 + 1) % skyW;
    uint y1 = min(y0 + 1, skyH - 1);
    float tx = fx - float(x0);
    float ty = fy - float(y0);

    float3 c00 = skyDome[y0 * skyW + x0].xyz;
    float3 c10 = skyDome[y0 * skyW + x1].xyz;
    float3 c01 = skyDome[y1 * skyW + x0].xyz;
    float3 c11 = skyDome[y1 * skyW + x1].xyz;
    return mix(mix(c00, c10, tx), mix(c01, c11, tx), ty);
}

static inline float3x3 quatToRot(float4 q) {
    // q = (w, x, y, z) stored as (q.x, q.y, q.z, q.w)
    float w = q.x, x = q.y, y = q.z, z = q.w;
    float3 c0 = float3(1.0f - 2.0f * (y * y + z * z), 2.0f * (x * y + w * z),        2.0f * (x * z - w * y));
    float3 c1 = float3(2.0f * (x * y - w * z),        1.0f - 2.0f * (x * x + z * z), 2.0f * (y * z + w * x));
    float3 c2 = float3(2.0f * (x * z + w * y),        2.0f * (y * z - w * x),        1.0f - 2.0f * (x * x + y * y));
    return float3x3(c0, c1, c2);
}

static inline float sigmoidf(float x) {
    return 1.0f / (1.0f + exp(-clamp(x, -20.0f, 20.0f)));
}

static inline void atomicAddFloat(device float* ptr, float val) {
    if (val == 0.0f || !isfinite(val)) return;
    atomic_fetch_add_explicit((device atomic_float*)ptr, val, memory_order_relaxed);
}

// ===========================================================================
// 1. FORWARD PROJECTION: 3D Gaussians -> 2D Screen Conics + Tile Counts
// ===========================================================================

kernel void gs_project_forward(
    uint gid [[thread_position_in_grid]],
    constant GSCameraUniforms& cam      [[buffer(0)]],
    const device float4* means          [[buffer(1)]],
    const device float4* logScales      [[buffer(2)]],
    const device float4* quats          [[buffer(3)]],
    const device float*  logitOpacities [[buffer(4)]],
    const device float4* sh0            [[buffer(5)]],
    const device float4* shRest         [[buffer(6)]],
    device float4*       projXYR        [[buffer(7)]],  // (mx, my, zc, radius_px)
    device float4*       projConicOp    [[buffer(8)]],  // (ca, cb, cc, opacity)
    device float4*       projColor      [[buffer(9)]],  // (r, g, b, clampMask)
    device uint*         tileCounts     [[buffer(10)]],
    device uint4*        tileRects      [[buffer(11)]]  // (tx0, ty0, tx1, ty1)
) {
    uint N = cam.counts.x;
    if (gid >= N) return;

    tileCounts[gid] = 0;
    projXYR[gid] = float4(0.0f);
    projConicOp[gid] = float4(0.0f);
    projColor[gid] = float4(0.0f);
    tileRects[gid] = uint4(0);

    float3 mean = means[gid].xyz;
    float3 d = mean - cam.eye.xyz;
    float3 rAxis = cam.right.xyz;
    float3 dAxis = -cam.up.xyz;      // +Y down in OpenCV/image space (det = +1)
    float3 fAxis = cam.forward.xyz;

    float xc = dot(d, rAxis);
    float yc = dot(d, dAxis);
    float zc = dot(d, fAxis);

    float nearZ = cam.eye.w;
    float farZ  = cam.right.w;
    if (zc <= nearZ || zc >= farZ) return;

    float opacity = sigmoidf(logitOpacities[gid]);
    if (opacity < (1.0f / 255.0f)) return;

    float fx = cam.intrinsics.x;
    float fy = cam.intrinsics.y;
    float cx = cam.intrinsics.z;
    float cy = cam.intrinsics.w;
    float W = float(cam.dims.x);
    float H = float(cam.dims.y);

    float invZ = 1.0f / zc;
    float mx = fx * xc * invZ + cx;
    float my = fy * yc * invZ + cy;

    // Clamp tangent ratios for EWA Jacobian stability (Kerbl et al.)
    float limX = 1.3f * (0.5f * W / fx);
    float limY = 1.3f * (0.5f * H / fy);
    float tx = clamp(xc * invZ, -limX, limX) * zc;
    float ty = clamp(yc * invZ, -limY, limY) * zc;

    // T = J * W_cam (2x3 rows t0, t1 in world ENU)
    float j00 = fx * invZ;
    float j02 = -fx * tx * invZ * invZ;
    float j11 = fy * invZ;
    float j12 = -fy * ty * invZ * invZ;

    float3 t0 = j00 * rAxis + j02 * fAxis;
    float3 t1 = j11 * dAxis + j12 * fAxis;

    // M = R(q_norm) * diag(exp(logScale))
    float4 qRaw = quats[gid];
    float qLen = max(length(qRaw), 1e-8f);
    float3x3 R = quatToRot(qRaw / qLen);
    float3 s = exp(clamp(logScales[gid].xyz, -9.0f, 3.5f));
    float3 m0 = R[0] * s.x;
    float3 m1 = R[1] * s.y;
    float3 m2 = R[2] * s.z;

    // A = T * M (2x3): rows a0, a1
    float3 a0 = float3(dot(t0, m0), dot(t0, m1), dot(t0, m2));
    float3 a1 = float3(dot(t1, m0), dot(t1, m1), dot(t1, m2));

    // Sigma_2D = A * A^T + 0.3 * I
    float cov00 = dot(a0, a0) + 0.3f;
    float cov01 = dot(a0, a1);
    float cov11 = dot(a1, a1) + 0.3f;

    float det = cov00 * cov11 - cov01 * cov01;
    if (det <= 1e-6f) return;

    float invDet = 1.0f / det;
    float ca =  cov11 * invDet;
    float cb = -cov01 * invDet;
    float cc =  cov00 * invDet;

    // 3.33-sigma bounding radius so alpha = opacity * exp(-0.5 * 3.33^2) < 1/255 at tile boundary (zero square clipping!)
    float mid = 0.5f * (cov00 + cov11);
    float disc = sqrt(max(0.1f, mid * mid - det));
    float lambdaMax = mid + disc;
    float radius = ceil(3.33f * sqrt(max(lambdaMax, 0.1f)));
    radius = min(radius, max(W, H));

    int tilesX = int(cam.dims.z);
    int tilesY = int(cam.dims.w);
    int tx0 = max(0, min(tilesX, int(floor((mx - radius) / 16.0f))));
    int ty0 = max(0, min(tilesY, int(floor((my - radius) / 16.0f))));
    int tx1 = max(0, min(tilesX, int(floor((mx + radius) / 16.0f)) + 1));
    int ty1 = max(0, min(tilesY, int(floor((my + radius) / 16.0f)) + 1));

    if (tx1 <= tx0 || ty1 <= ty0) return;

    // Evaluate SH color (degree 0, 1, or 2) with bounded directional delta so sparse/unseen
    // angles can NEVER flip negative into pitch-black blotches!
    float3 baseRgb = 0.5f + SH_C0 * sh0[gid].xyz;
    float3 shDelta = float3(0.0f);
    int shDeg = int(round(cam.up.w));
    if (shDeg >= 1) {
        float dLen = max(length(d), 1e-8f);
        float3 dir = d / dLen;
        float x = dir.x, y = dir.y, z = dir.z;
        uint base = gid * 8;
        shDelta += SH_C1 * (-y * shRest[base + 0].xyz + z * shRest[base + 1].xyz - x * shRest[base + 2].xyz);
        if (shDeg >= 2) {
            float xx = x * x, yy = y * y, zz = z * z;
            shDelta += SH_C2_0 * (x * y) * shRest[base + 3].xyz
                     + SH_C2_1 * (y * z) * shRest[base + 4].xyz
                     + SH_C2_2 * (2.0f * zz - xx - yy) * shRest[base + 5].xyz
                     + SH_C2_3 * (x * z) * shRest[base + 6].xyz
                     + SH_C2_4 * (xx - yy) * shRest[base + 7].xyz;
        }
    }
    float3 rgb = baseRgb + clamp(shDelta, float3(-0.22f), float3(0.22f));
    uint clampMask = 0;
    if (rgb.x < 0.0f) { rgb.x = 0.0f; clampMask |= 1u; }
    if (rgb.y < 0.0f) { rgb.y = 0.0f; clampMask |= 2u; }
    if (rgb.z < 0.0f) { rgb.z = 0.0f; clampMask |= 4u; }

    projXYR[gid] = float4(mx, my, zc, radius);
    projConicOp[gid] = float4(ca, cb, cc, opacity);
    projColor[gid] = float4(rgb, float(clampMask));
    tileRects[gid] = uint4(uint(tx0), uint(ty0), uint(tx1), uint(ty1));
    tileCounts[gid] = uint((tx1 - tx0) * (ty1 - ty0));
}

// ===========================================================================
// 2. MULTI-LEVEL EXCLUSIVE PREFIX SUM (512 elements per 256-thread block)
// ===========================================================================

kernel void scan_block_512(
    uint tid [[thread_position_in_threadgroup]],
    uint bid [[threadgroup_position_in_grid]],
    constant GSScanParams& p [[buffer(0)]],
    const device uint* input [[buffer(1)]],
    device uint* output      [[buffer(2)]],
    device uint* blockSums   [[buffer(3)]]
) {
    threadgroup uint temp[512];
    uint base = bid * 512;
    uint i0 = base + tid;
    uint i1 = base + tid + 256;

    temp[tid]       = (i0 < p.count) ? input[i0] : 0u;
    temp[tid + 256] = (i1 < p.count) ? input[i1] : 0u;

    uint offset = 1;
    for (uint d = 256; d > 0; d >>= 1) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid < d) {
            uint ai = offset * (2 * tid + 1) - 1;
            uint bi = offset * (2 * tid + 2) - 1;
            temp[bi] += temp[ai];
        }
        offset <<= 1;
    }

    if (tid == 0) {
        blockSums[bid] = temp[511];
        temp[511] = 0;
    }

    for (uint d = 1; d < 512; d <<= 1) {
        offset >>= 1;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid < d) {
            uint ai = offset * (2 * tid + 1) - 1;
            uint bi = offset * (2 * tid + 2) - 1;
            uint t = temp[ai];
            temp[ai] = temp[bi];
            temp[bi] += t;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (i0 < p.count) output[i0] = temp[tid];
    if (i1 < p.count) output[i1] = temp[tid + 256];
}

kernel void scan_add_block_sums(
    uint tid [[thread_position_in_threadgroup]],
    uint bid [[threadgroup_position_in_grid]],
    constant GSScanParams& p     [[buffer(0)]],
    device uint* data            [[buffer(1)]],
    const device uint* blockSums [[buffer(2)]]
) {
    uint addVal = blockSums[bid];
    uint base = bid * 512;
    uint i0 = base + tid;
    uint i1 = base + tid + 256;
    if (i0 < p.count) data[i0] += addVal;
    if (i1 < p.count) data[i1] += addVal;
}

// ===========================================================================
// 3. EMIT TILE-DEPTH SORT KEYS & 4-BIT STABLE GPU RADIX SORT
// ===========================================================================

kernel void gs_emit_keys(
    uint gid [[thread_position_in_grid]],
    constant GSCameraUniforms& cam [[buffer(0)]],
    const device float4* projXYR   [[buffer(1)]],
    const device uint*   offsets   [[buffer(2)]],
    const device uint*   counts    [[buffer(3)]],
    const device uint4*  tileRects [[buffer(4)]],
    device uint*         outKeys   [[buffer(5)]],
    device uint*         outVals   [[buffer(6)]]
) {
    uint N = cam.counts.x;
    if (gid >= N) return;
    uint cnt = counts[gid];
    if (cnt == 0) return;

    uint maxK = cam.counts.y;
    uint off = offsets[gid];
    if (off >= maxK) return;

    uint4 rect = tileRects[gid];
    uint tilesX = cam.dims.z;
    float zc = projXYR[gid].z;
    float nearZ = cam.eye.w;
    float farZ  = cam.right.w;
    float normLog = clamp(log(max(zc, nearZ) / nearZ) / log(farZ / nearZ), 0.0f, 1.0f);
    uint depth17 = min(131071u, uint(normLog * 131071.0f));

    uint cursor = off;
    for (uint ty = rect.y; ty < rect.w; ++ty) {
        for (uint tx = rect.x; tx < rect.z; ++tx) {
            if (cursor >= maxK) return;
            uint tileId = min(32767u, ty * tilesX + tx);
            outKeys[cursor] = (tileId << 17) | depth17;
            outVals[cursor] = gid;
            cursor++;
        }
    }
}

// 4-bit radix (16 buckets), 256 threads x 4 items = 1024 items per block
kernel void radix4_histogram(
    uint tid [[thread_position_in_threadgroup]],
    uint bid [[threadgroup_position_in_grid]],
    constant GSScanParams& p [[buffer(0)]],
    const device uint* keys  [[buffer(1)]],
    device uint* blockHist   [[buffer(2)]]  // [bin * numBlocks + bid]
) {
    threadgroup atomic_uint localHist[16];
    if (tid < 16) atomic_store_explicit(&localHist[tid], 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint base = bid * 1024 + tid * 4;
    for (uint j = 0; j < 4; ++j) {
        uint idx = base + j;
        if (idx < p.count) {
            uint d = (keys[idx] >> p.shift) & 0xFu;
            atomic_fetch_add_explicit(&localHist[d], 1u, memory_order_relaxed);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid < 16) {
        blockHist[tid * p.numBlocks + bid] = atomic_load_explicit(&localHist[tid], memory_order_relaxed);
    }
}

kernel void radix4_scatter(
    uint tid [[thread_position_in_threadgroup]],
    uint bid [[threadgroup_position_in_grid]],
    constant GSScanParams& p         [[buffer(0)]],
    const device uint* inKeys        [[buffer(1)]],
    const device uint* inVals        [[buffer(2)]],
    const device uint* globalOffsets [[buffer(3)]],  // exclusive scan of blockHist
    device uint*       outKeys       [[buffer(4)]],
    device uint*       outVals       [[buffer(5)]]
) {
    // 16 bins x 256 threads x 2 bytes = 8 KB threadgroup memory (100% stable, zero bank races)
    threadgroup ushort tgScan[16][256];

    uint base = bid * 1024 + tid * 4;
    uint k[4];
    uint v[4];
    uint d[4];
    bool valid[4];
    ushort localC[16];
    for (uint b = 0; b < 16; ++b) localC[b] = 0;

    for (uint j = 0; j < 4; ++j) {
        uint idx = base + j;
        if (idx < p.count) {
            valid[j] = true;
            k[j] = inKeys[idx];
            v[j] = inVals[idx];
            d[j] = (k[j] >> p.shift) & 0xFu;
            localC[d[j]] += 1;
        } else {
            valid[j] = false;
            k[j] = 0;
            v[j] = 0;
            d[j] = 0;
        }
    }

    for (uint b = 0; b < 16; ++b) {
        tgScan[b][tid] = localC[b];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Blelloch exclusive scan over tid in [0..255] for each of the 16 bins
    uint off = 1;
    for (uint stride = 128; stride > 0; stride >>= 1) {
        if (tid < stride) {
            uint ai = off * (2 * tid + 1) - 1;
            uint bi = off * (2 * tid + 2) - 1;
            for (uint b = 0; b < 16; ++b) {
                tgScan[b][bi] += tgScan[b][ai];
            }
        }
        off <<= 1;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (tid == 0) {
        for (uint b = 0; b < 16; ++b) tgScan[b][255] = 0;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint stride = 1; stride < 256; stride <<= 1) {
        off >>= 1;
        if (tid < stride) {
            uint ai = off * (2 * tid + 1) - 1;
            uint bi = off * (2 * tid + 2) - 1;
            for (uint b = 0; b < 16; ++b) {
                ushort t = tgScan[b][ai];
                tgScan[b][ai] = tgScan[b][bi];
                tgScan[b][bi] += t;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    uint dstPos[16];
    for (uint b = 0; b < 16; ++b) {
        dstPos[b] = globalOffsets[b * p.numBlocks + bid] + uint(tgScan[b][tid]);
    }
    for (uint j = 0; j < 4; ++j) {
        if (valid[j]) {
            uint bin = d[j];
            uint outIdx = dstPos[bin]++;
            outKeys[outIdx] = k[j];
            outVals[outIdx] = v[j];
        }
    }
}

kernel void gs_find_tile_ranges(
    uint gid [[thread_position_in_grid]],
    constant uint& numIntersections [[buffer(0)]],
    const device uint* sortedKeys   [[buffer(1)]],
    device uint*       tileRanges   [[buffer(2)]]  // scalar uint pairs [start, end] to avoid 64-bit uint2 RMW race!
) {
    if (gid >= numIntersections) return;
    uint tile = sortedKeys[gid] >> 17;
    if (gid == 0) {
        tileRanges[tile * 2 + 0] = 0;
    } else {
        uint prevTile = sortedKeys[gid - 1] >> 17;
        if (tile != prevTile) {
            tileRanges[prevTile * 2 + 1] = gid;
            tileRanges[tile * 2 + 0] = gid;
        }
    }
    if (gid == numIntersections - 1) {
        tileRanges[tile * 2 + 1] = numIntersections;
    }
}

// ===========================================================================
// 4. TILE-BASED FORWARD RASTERIZATION (16x16 threads per screen tile)
// ===========================================================================

kernel void gs_rasterize_forward(
    uint2 tgid     [[threadgroup_position_in_grid]],
    uint2 ltid     [[thread_position_in_threadgroup]],
    uint  lidx     [[thread_index_in_threadgroup]],
    uint  simdLane [[thread_index_in_simdgroup]],
    constant GSCameraUniforms& cam   [[buffer(0)]],
    const device uint2*  tileRanges  [[buffer(1)]],
    const device uint*   sortedVals  [[buffer(2)]],
    const device float4* projXYR     [[buffer(3)]],
    const device float4* projConicOp [[buffer(4)]],
    const device float4* projColor   [[buffer(5)]],
    const device float4* skyDome     [[buffer(6)]],
    device float4*       outImage    [[buffer(7)]],  // rgb = final color, a = alpha (1 - T)
    device float*        outFinalT   [[buffer(8)]],  // T_final
    device uint*         outNContrib [[buffer(9)]],  // number of Gaussians evaluated before saturation
    device float*        outDepth    [[buffer(10)]]  // expected z_cam depth (0 if transparent)
) {
    uint W = cam.dims.x;
    uint H = cam.dims.y;
    uint px = tgid.x * 16 + ltid.x;
    uint py = tgid.y * 16 + ltid.y;
    bool inside = (px < W && py < H);

    uint tileId = tgid.y * cam.dims.z + tgid.x;
    uint2 range = tileRanges[tileId];

    float2 pxf = float2(float(px) + 0.5f, float(py) + 0.5f);

    threadgroup float4 shXYR[256];
    threadgroup float4 shConicOp[256];
    threadgroup float3 shCol[256];
    threadgroup atomic_uint tgAnyAlive;

    float3 accumColor = float3(0.0f);
    float  accumDepth = 0.0f;
    float  T = 1.0f;
    uint   lastContrib = 0;
    bool   done = !inside;

    uint count = (range.y > range.x) ? (range.y - range.x) : 0u;
    uint numBatches = (count + 255u) / 256u;

    for (uint b = 0; b < numBatches; ++b) {
        if (lidx == 0) atomic_store_explicit(&tgAnyAlive, 0u, memory_order_relaxed);
        uint batchStart = range.x + b * 256u;
        uint batchEnd = min(range.y, batchStart + 256u);
        uint batchSize = batchEnd - batchStart;

        if (lidx < batchSize) {
            uint g = sortedVals[batchStart + lidx];
            shXYR[lidx] = projXYR[g];
            shConicOp[lidx] = projConicOp[g];
            shCol[lidx] = projColor[g].xyz;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (!done) {
            for (uint j = 0; j < batchSize; ++j) {
                float2 d = pxf - shXYR[j].xy;
                float4 co = shConicOp[j];
                float power = -0.5f * (co.x * d.x * d.x + co.z * d.y * d.y) - co.y * d.x * d.y;
                if (power > 0.0f) continue;
                float alpha = min(0.99f, co.w * exp(power));
                if (alpha < (1.0f / 255.0f)) continue;

                float nextT = T * (1.0f - alpha);
                if (nextT < 0.0001f) {
                    done = true;
                    break;
                }
                float w = alpha * T;
                accumColor += w * shCol[j];
                accumDepth += w * shXYR[j].z;
                T = nextT;
                lastContrib = b * 256u + j + 1u;
            }
        }
        bool laneAlive = simd_any(!done);
        if (simdLane == 0 && laneAlive) {
            atomic_store_explicit(&tgAnyAlive, 1u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (atomic_load_explicit(&tgAnyAlive, memory_order_relaxed) == 0u) {
            break;
        }
    }

    if (inside) {
        // Compute world ray direction for panoramic sky dome background
        float rx = (pxf.x - cam.intrinsics.z) / cam.intrinsics.x;
        float ry = (pxf.y - cam.intrinsics.w) / cam.intrinsics.y;
        float3 rayDir = normalize(cam.forward.xyz + rx * cam.right.xyz - ry * cam.up.xyz);
        float3 bg = sampleSkyDome(
            rayDir, skyDome, cam.counts.z, cam.counts.w, uint(cam.bgAndMisc.w), cam.bgAndMisc.xyz
        );

        uint pixIdx = py * W + px;
        float alphaOut = 1.0f - T;
        outImage[pixIdx] = float4(accumColor + T * bg, alphaOut);
        outFinalT[pixIdx] = T;
        outNContrib[pixIdx] = lastContrib;
        outDepth[pixIdx] = (alphaOut > 0.02f) ? (accumDepth / alphaOut) : 0.0f;
    }
}

// ===========================================================================
// 5. EXACT L1 + 0.2 * D-SSIM LOSS & ANALYTICAL PIXEL GRADIENT (2 PASSES)
// ===========================================================================

struct SSIMStats {
    float3 muX;
    float3 muY;
    float3 dMuX;
    float3 dVarX;
    float3 dCovXY;
    float  valid;
};

kernel void gs_ssim_stats(
    uint2 gid      [[thread_position_in_grid]],
    uint  simdLane [[thread_index_in_simdgroup]],
    constant GSCameraUniforms& cam [[buffer(0)]],
    const device float4* pred      [[buffer(1)]],
    const device float4* target    [[buffer(2)]], // rgb = target, a = mask (1 valid, 0 ignore)
    device SSIMStats*    statsOut  [[buffer(3)]],
    device float*        lossAccum [[buffer(4)]]  // [0]=l1Sum, [1]=dssimSum, [2]=validPixels
) {
    uint W = cam.dims.x;
    uint H = cam.dims.y;
    bool inBounds = (gid.x < W && gid.y < H);
    uint idx = inBounds ? (gid.y * W + gid.x) : 0u;

    float l1 = 0.0f;
    float dssim = 0.0f;
    float vFlag = 0.0f;

    if (inBounds) {
        float4 tgt = target[idx];
        if (tgt.a < 0.5f) {
            SSIMStats empty;
            empty.muX = float3(0.0f);
            empty.muY = float3(0.0f);
            empty.dMuX = float3(0.0f);
            empty.dVarX = float3(0.0f);
            empty.dCovXY = float3(0.0f);
            empty.valid = 0.0f;
            statsOut[idx] = empty;
        } else {
            // 7x7 Gaussian-weighted SSIM window (sigma = 1.5)
            float3 muX = float3(0.0f);
            float3 muY = float3(0.0f);
            float3 eXX = float3(0.0f);
            float3 eYY = float3(0.0f);
            float3 eXY = float3(0.0f);
            float  wSum = 0.0f;

            int cx = int(gid.x);
            int cy = int(gid.y);
            for (int dy = -3; dy <= 3; ++dy) {
                int yy = cy + dy;
                if (yy < 0 || yy >= int(H)) continue;
                for (int dx = -3; dx <= 3; ++dx) {
                    int xx = cx + dx;
                    if (xx < 0 || xx >= int(W)) continue;
                    float w = exp(-0.5f * float(dx * dx + dy * dy) / (1.5f * 1.5f));
                    float3 x = pred[uint(yy) * W + uint(xx)].xyz;
                    float3 y = target[uint(yy) * W + uint(xx)].xyz;
                    muX += w * x;
                    muY += w * y;
                    eXX += w * (x * x);
                    eYY += w * (y * y);
                    eXY += w * (x * y);
                    wSum += w;
                }
            }
            float invW = 1.0f / max(wSum, 1e-6f);
            muX *= invW;
            muY *= invW;
            float3 varX  = max(float3(0.0f), eXX * invW - muX * muX);
            float3 varY  = max(float3(0.0f), eYY * invW - muY * muY);
            float3 covXY = eXY * invW - muX * muY;

            const float C1 = 0.01f * 0.01f;
            const float C2 = 0.03f * 0.03f;

            float3 num1 = 2.0f * muX * muY + C1;
            float3 num2 = 2.0f * covXY + C2;
            float3 den1 = muX * muX + muY * muY + C1;
            float3 den2 = varX + varY + C2;

            float3 ssim = (num1 * num2) / (den1 * den2);

            float3 dSSIM_dmuX  = (2.0f * muY * num2 * den1 - 2.0f * muX * num1 * num2) / (den1 * den1 * den2);
            float3 dSSIM_dvarX = -(num1 * num2) / (den1 * den2 * den2);
            float3 dSSIM_dcov  = (2.0f * num1) / (den1 * den2);

            SSIMStats st;
            st.muX = muX;
            st.muY = muY;
            st.dMuX = dSSIM_dmuX;
            st.dVarX = dSSIM_dvarX;
            st.dCovXY = dSSIM_dcov;
            st.valid = invW;
            statsOut[idx] = st;

            float3 diff = abs(pred[idx].xyz - tgt.xyz);
            l1 = (diff.x + diff.y + diff.z) / 3.0f;
            dssim = (3.0f - (ssim.x + ssim.y + ssim.z)) / 6.0f;
            vFlag = 1.0f;
        }
    }

    // 32-lane SIMD reduction cuts global atomic traffic on lossAccum by 32x
    float sL1 = simd_sum(l1);
    float sDS = simd_sum(dssim);
    float sVF = simd_sum(vFlag);
    if (simdLane == 0 && sVF > 0.0f) {
        atomicAddFloat(&lossAccum[0], sL1);
        atomicAddFloat(&lossAccum[1], sDS);
        atomicAddFloat(&lossAccum[2], sVF);
    }
}

kernel void gs_loss_grad_gather(
    uint2 gid [[thread_position_in_grid]],
    constant GSCameraUniforms& cam  [[buffer(0)]],
    const device float4*    pred    [[buffer(1)]],
    const device float4*    target  [[buffer(2)]],
    const device SSIMStats* stats   [[buffer(3)]],
    const device float*     lossAcc [[buffer(4)]],
    device float4*          dL_dRGB [[buffer(5)]]
) {
    uint W = cam.dims.x;
    uint H = cam.dims.y;
    if (gid.x >= W || gid.y >= H) return;
    uint idx = gid.y * W + gid.x;

    float validPix = max(lossAcc[2], 1.0f);
    float lossScale = cam.forward.w / (3.0f * validPix);

    // 0.8 * L1 gradient
    float4 pr = pred[idx];
    float4 tg = target[idx];
    float3 gL1 = float3(0.0f);
    if (tg.a >= 0.5f) {
        float3 diff = pr.xyz - tg.xyz;
        gL1 = float3(
            (diff.x > 0.0f) ? 1.0f : ((diff.x < 0.0f) ? -1.0f : 0.0f),
            (diff.y > 0.0f) ? 1.0f : ((diff.y < 0.0f) ? -1.0f : 0.0f),
            (diff.z > 0.0f) ? 1.0f : ((diff.z < 0.0f) ? -1.0f : 0.0f)
        ) * (0.8f * lossScale);
    }

    // 0.2 * D-SSIM exact neighborhood gather: d((1 - SSIM)/2)/dx_p = -0.5 * sum_q dSSIM(q)/dx_p
    float3 gSSIM = float3(0.0f);
    int px = int(gid.x);
    int py = int(gid.y);
    float3 xp = pr.xyz;
    float3 yp = tg.xyz;

    // Only gather over interior neighbors (clamp boundary effect is negligible and fast)
    for (int dy = -3; dy <= 3; ++dy) {
        int qy = py + dy;
        if (qy < 0 || qy >= int(H)) continue;
        for (int dx = -3; dx <= 3; ++dx) {
            int qx = px + dx;
            if (qx < 0 || qx >= int(W)) continue;
            SSIMStats st = stats[uint(qy) * W + uint(qx)];
            if (st.valid <= 0.0f) continue;
            float w = exp(-0.5f * float(dx * dx + dy * dy) / (1.5f * 1.5f)) * st.valid;
            float3 dSSIM_dxp = w * (
                st.dMuX
                + 2.0f * (xp - st.muX) * st.dVarX
                + (yp - st.muY) * st.dCovXY
            );
            gSSIM += dSSIM_dxp;
        }
    }
    // d(0.2 * (1 - SSIM) / 2)/dx = -0.1 * dSSIM/dx
    float3 totalGrad = gL1 - (0.1f * lossScale) * gSSIM;
    dL_dRGB[idx] = float4(totalGrad, 0.0f);
}

// ===========================================================================
// 6. TILE-BASED BACK-TO-FRONT BACKWARD PASS (SIMD-REDUCED ATOMICS)
// ===========================================================================

kernel void gs_rasterize_backward(
    uint2 tgid     [[threadgroup_position_in_grid]],
    uint2 ltid     [[thread_position_in_threadgroup]],
    uint  lidx     [[thread_index_in_threadgroup]],
    uint  simdLane [[thread_index_in_simdgroup]],
    constant GSCameraUniforms& cam   [[buffer(0)]],
    const device uint2*  tileRanges  [[buffer(1)]],
    const device uint*   sortedVals  [[buffer(2)]],
    const device float4* projXYR     [[buffer(3)]],
    const device float4* projConicOp [[buffer(4)]],
    const device float4* projColor   [[buffer(5)]],
    const device float4* skyDome     [[buffer(6)]],
    const device float*  finalTBuf   [[buffer(7)]],
    const device uint*   nContribBuf [[buffer(8)]],
    const device float4* dL_dRGBBuf  [[buffer(9)]],
    device float*        gradMean2D  [[buffer(10)]], // 2 * N floats
    device float*        gradConic   [[buffer(11)]], // 3 * N floats
    device float*        gradOpacity [[buffer(12)]], // 1 * N floats
    device float*        gradColor   [[buffer(13)]], // 3 * N floats
    device float*        gradDepth   [[buffer(14)]], // 1 * N floats (exact MCP4 metric depth supervision)
    const device float*  outDepthBuf [[buffer(15)]], // forward expected depth per pixel
    const device float*  targetDepth [[buffer(16)]]  // >0 = MCP4 surface z_gt (m), <0 = confirmed open sky, 0 = unsupervised
) {
    uint W = cam.dims.x;
    uint H = cam.dims.y;
    uint px = tgid.x * 16 + ltid.x;
    uint py = tgid.y * 16 + ltid.y;
    bool inside = (px < W && py < H);

    uint tileId = tgid.y * cam.dims.z + tgid.x;
    uint2 range = tileRanges[tileId];
    uint count = (range.y > range.x) ? (range.y - range.x) : 0u;
    if (count == 0) return;

    float2 pxf = float2(float(px) + 0.5f, float(py) + 0.5f);
    float  T_final = 1.0f;
    uint   lastContrib = 0;
    float3 dL_dpix = float3(0.0f);
    float3 bg = float3(0.0f);
    float  dL_dT_sky = 0.0f;
    float  gZ = 0.0f;
    float  zGt = 0.0f;

    if (inside) {
        uint pixIdx = py * W + px;
        T_final = finalTBuf[pixIdx];
        lastContrib = nContribBuf[pixIdx];
        dL_dpix = dL_dRGBBuf[pixIdx].xyz;
        float rx = (pxf.x - cam.intrinsics.z) / cam.intrinsics.x;
        float ry = (pxf.y - cam.intrinsics.w) / cam.intrinsics.y;
        float3 rayDir = normalize(cam.forward.xyz + rx * cam.right.xyz - ry * cam.up.xyz);
        bg = sampleSkyDome(
            rayDir, skyDome, cam.counts.z, cam.counts.w, uint(cam.bgAndMisc.w), cam.bgAndMisc.xyz
        );

        zGt = targetDepth[pixIdx];
        float invPix = cam.forward.w / max(float(W * H), 1.0f);
        if (zGt < -0.5f) {
            // Confirmed open-sky pixel: drive accumulated opacity (1 - T_final)^2 -> 0 (zero sky floaters!)
            dL_dT_sky = -2.0f * (0.14f * invPix) * (1.0f - T_final);
        } else if (zGt > 0.5f) {
            float alphaOut = 1.0f - T_final;
            if (alphaOut > 0.02f) {
                float accumDepth = outDepthBuf[pixIdx] * alphaOut;
                float zEff = accumDepth + T_final * zGt;
                float denom = max(zGt, 2.5f);
                float err = (zEff - zGt) / denom;
                gZ = ((0.09f * invPix) / denom) * (err / sqrt(err * err + 0.0004f));
            }
        }
    }

    float  T = T_final;
    float3 accumRec = float3(0.0f); // suffix color sum: sum_{k > j} alpha_k * T_k / T_{j+1} * c_k
    float  accumZRec = 0.0f;        // suffix depth sum: sum_{k > j} alpha_k * T_k / T_{j+1} * z_k
    float  lastAlpha = 0.0f;
    float3 lastColor = float3(0.0f);
    float  lastZ = 0.0f;

    threadgroup uint   shGid[256];
    threadgroup float3 shXYDepth[256];
    threadgroup float4 shConicOp[256];
    threadgroup float3 shCol[256];
    threadgroup atomic_uint tgMaxContrib;

    if (lidx == 0) atomic_store_explicit(&tgMaxContrib, 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint simdMaxC = simd_max(inside ? lastContrib : 0u);
    if (simdLane == 0 && simdMaxC > 0u) {
        atomic_fetch_max_explicit(&tgMaxContrib, simdMaxC, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint effectiveCount = min(count, atomic_load_explicit(&tgMaxContrib, memory_order_relaxed));
    if (effectiveCount == 0u) return;

    uint effectiveEnd = range.x + effectiveCount;
    uint numBatches = (effectiveCount + 255u) / 256u;

    for (int b = int(numBatches) - 1; b >= 0; --b) {
        uint batchStart = range.x + uint(b) * 256u;
        uint batchEnd = min(effectiveEnd, batchStart + 256u);
        uint batchSize = batchEnd - batchStart;

        if (lidx < batchSize) {
            uint g = sortedVals[batchStart + lidx];
            shGid[lidx] = g;
            shXYDepth[lidx] = projXYR[g].xyz;
            shConicOp[lidx] = projConicOp[g];
            shCol[lidx] = projColor[g].xyz;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (int j = int(batchSize) - 1; j >= 0; --j) {
            uint globalIdx = uint(b) * 256u + uint(j) + 1u;

            float dmx = 0.0f, dmy = 0.0f;
            float dca = 0.0f, dcb = 0.0f, dcc = 0.0f;
            float dop = 0.0f;
            float dr = 0.0f, dg = 0.0f, db = 0.0f;
            float dz = 0.0f;
            bool active = false;

            if (inside && globalIdx <= lastContrib) {
                float2 d = pxf - shXYDepth[j].xy;
                float4 co = shConicOp[j];
                float power = -0.5f * (co.x * d.x * d.x + co.z * d.y * d.y) - co.y * d.x * d.y;
                if (power <= 0.0f) {
                    float G = exp(power);
                    float rawAlpha = co.w * G;
                    float alpha = min(0.99f, rawAlpha);
                    if (alpha >= (1.0f / 255.0f)) {
                        active = true;
                        float3 col = shCol[j];
                        float  zg = shXYDepth[j].z;

                        // Exact back-to-front T reconstruction
                        T = T / max(1.0f - alpha, 1e-6f);
                        float dCh_dColor = alpha * T;

                        dr = dCh_dColor * dL_dpix.x;
                        dg = dCh_dColor * dL_dpix.y;
                        db = dCh_dColor * dL_dpix.z;
                        dz = dCh_dColor * gZ;

                        accumRec  = lastAlpha * lastColor + (1.0f - lastAlpha) * accumRec;
                        accumZRec = lastAlpha * lastZ     + (1.0f - lastAlpha) * accumZRec;
                        lastAlpha = alpha;
                        lastColor = col;
                        lastZ     = zg;

                        float tRatio = T_final / max(1.0f - alpha, 1e-6f);
                        // Exact dL/d(alpha) including sky dome, open-sky alpha penalty, and MCP4 metric depth loss!
                        float dL_dAlpha = dot(dL_dpix, T * (col - accumRec) - tRatio * bg)
                                        - dL_dT_sky * tRatio
                                        + gZ * (T * (zg - accumZRec) - tRatio * zGt);

                        if (rawAlpha < 0.99f) {
                            dop = dL_dAlpha * G;
                            float dL_dPower = dL_dAlpha * alpha;
                            // power = -0.5*(ca*dx^2 + cc*dy^2) - cb*dx*dy
                            dca = dL_dPower * (-0.5f * d.x * d.x);
                            dcb = dL_dPower * (-d.x * d.y);
                            dcc = dL_dPower * (-0.5f * d.y * d.y);
                            // d = px - mx -> d(power)/d(mx) = ca*dx + cb*dy
                            dmx = dL_dPower * (co.x * d.x + co.y * d.y);
                            dmy = dL_dPower * (co.y * d.x + co.z * d.y);
                        }
                    }
                }
            }

            // 32-lane SIMD reduction cuts global atomic contention by 32x on M1 Max
            if (simd_any(active)) {
                float s_dmx = simd_sum(dmx);
                float s_dmy = simd_sum(dmy);
                float s_dca = simd_sum(dca);
                float s_dcb = simd_sum(dcb);
                float s_dcc = simd_sum(dcc);
                float s_dop = simd_sum(dop);
                float s_dr  = simd_sum(dr);
                float s_dg  = simd_sum(dg);
                float s_db  = simd_sum(db);
                float s_dz  = simd_sum(dz);

                if (simdLane == 0) {
                    uint g = shGid[j];
                    atomicAddFloat(&gradMean2D[g * 2 + 0], s_dmx);
                    atomicAddFloat(&gradMean2D[g * 2 + 1], s_dmy);
                    atomicAddFloat(&gradConic[g * 3 + 0],  s_dca);
                    atomicAddFloat(&gradConic[g * 3 + 1],  s_dcb);
                    atomicAddFloat(&gradConic[g * 3 + 2],  s_dcc);
                    atomicAddFloat(&gradOpacity[g],        s_dop);
                    atomicAddFloat(&gradColor[g * 3 + 0],  s_dr);
                    atomicAddFloat(&gradColor[g * 3 + 1],  s_dg);
                    atomicAddFloat(&gradColor[g * 3 + 2],  s_db);
                    if (s_dz != 0.0f) {
                        atomicAddFloat(&gradDepth[g], s_dz);
                    }
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
}

// ===========================================================================
// 7. ANALYTICAL PROJECTION BACKWARD: 2D Grads -> 3D Mean, Scale, Quat, SH
// ===========================================================================

kernel void gs_project_backward(
    uint gid [[thread_position_in_grid]],
    constant GSCameraUniforms& cam      [[buffer(0)]],
    const device float4* means          [[buffer(1)]],
    const device float4* logScales      [[buffer(2)]],
    const device float4* quats          [[buffer(3)]],
    const device float*  logitOpacities [[buffer(4)]],
    const device float4* shRest         [[buffer(5)]],
    const device float4* projXYR        [[buffer(6)]],
    const device float4* projConicOp    [[buffer(7)]],
    const device float4* projColor      [[buffer(8)]],
    const device float*  gradMean2D     [[buffer(9)]],
    const device float*  gradConic      [[buffer(10)]],
    const device float*  gradOpacity    [[buffer(11)]],
    const device float*  gradColor      [[buffer(12)]],
    device float4*       outGradMean    [[buffer(13)]],
    device float4*       outGradScale   [[buffer(14)]],
    device float4*       outGradQuat    [[buffer(15)]],
    device float*        outGradLogitOp [[buffer(16)]],
    device float4*       outGradSh0     [[buffer(17)]],
    device float4*       outGradShRest  [[buffer(18)]],
    device float*        densifyGradSum [[buffer(19)]],
    device uint*         densifyGradCnt [[buffer(20)]],
    const device float*  gradDepth      [[buffer(21)]]
) {
    uint N = cam.counts.x;
    if (gid >= N) return;

    outGradMean[gid] = float4(0.0f);
    outGradScale[gid] = float4(0.0f);
    outGradQuat[gid] = float4(0.0f);
    outGradLogitOp[gid] = 0.0f;
    outGradSh0[gid] = float4(0.0f);
    uint shBase = gid * 8;
    for (uint k = 0; k < 8; ++k) outGradShRest[shBase + k] = float4(0.0f);

    if (projXYR[gid].w <= 0.0f) return;

    float dmx = gradMean2D[gid * 2 + 0];
    float dmy = gradMean2D[gid * 2 + 1];
    float dca = gradConic[gid * 3 + 0];
    float dcb = gradConic[gid * 3 + 1];
    float dcc = gradConic[gid * 3 + 2];
    float dop = gradOpacity[gid];
    float3 dRGB = float3(gradColor[gid * 3 + 0], gradColor[gid * 3 + 1], gradColor[gid * 3 + 2]);

    // Record NDC screen-space position gradient norm for adaptive clone/split densification
    if (dmx != 0.0f || dmy != 0.0f) {
        float ndcGx = dmx * (float(cam.dims.x) * 0.5f);
        float ndcGy = dmy * (float(cam.dims.y) * 0.5f);
        densifyGradSum[gid] += sqrt(ndcGx * ndcGx + ndcGy * ndcGy);
        densifyGradCnt[gid] += 1u;
    }

    // 1. Opacity sigmoid derivative
    float op = projConicOp[gid].w;
    outGradLogitOp[gid] = dop * op * (1.0f - op);

    // 2. SH color backward (+ ray direction derivative into mean)
    uint clampMask = uint(round(projColor[gid].w));
    if ((clampMask & 1u) != 0u) dRGB.x = 0.0f;
    if ((clampMask & 2u) != 0u) dRGB.y = 0.0f;
    if ((clampMask & 4u) != 0u) dRGB.z = 0.0f;

    outGradSh0[gid] = float4(SH_C0 * dRGB, 0.0f);

    float3 mean = means[gid].xyz;
    float3 d = mean - cam.eye.xyz;
    float3 dMeanFromSH = float3(0.0f);
    int shDeg = int(round(cam.up.w));
    if (shDeg >= 1) {
        float dLen = max(length(d), 1e-8f);
        float3 dir = d / dLen;
        float x = dir.x, y = dir.y, z = dir.z;

        outGradShRest[shBase + 0] = float4(-SH_C1 * y * dRGB, 0.0f);
        outGradShRest[shBase + 1] = float4( SH_C1 * z * dRGB, 0.0f);
        outGradShRest[shBase + 2] = float4(-SH_C1 * x * dRGB, 0.0f);

        float3 dDir = float3(
            -SH_C1 * dot(dRGB, shRest[shBase + 2].xyz),
            -SH_C1 * dot(dRGB, shRest[shBase + 0].xyz),
             SH_C1 * dot(dRGB, shRest[shBase + 1].xyz)
        );

        if (shDeg >= 2) {
            float xx = x * x, yy = y * y, zz = z * z;
            float3 s3 = shRest[shBase + 3].xyz;
            float3 s4 = shRest[shBase + 4].xyz;
            float3 s5 = shRest[shBase + 5].xyz;
            float3 s6 = shRest[shBase + 6].xyz;
            float3 s7 = shRest[shBase + 7].xyz;

            outGradShRest[shBase + 3] = float4(SH_C2_0 * (x * y) * dRGB, 0.0f);
            outGradShRest[shBase + 4] = float4(SH_C2_1 * (y * z) * dRGB, 0.0f);
            outGradShRest[shBase + 5] = float4(SH_C2_2 * (2.0f * zz - xx - yy) * dRGB, 0.0f);
            outGradShRest[shBase + 6] = float4(SH_C2_3 * (x * z) * dRGB, 0.0f);
            outGradShRest[shBase + 7] = float4(SH_C2_4 * (xx - yy) * dRGB, 0.0f);

            float c3 = dot(dRGB, s3) * SH_C2_0;
            float c4 = dot(dRGB, s4) * SH_C2_1;
            float c5 = dot(dRGB, s5) * SH_C2_2;
            float c6 = dot(dRGB, s6) * SH_C2_3;
            float c7 = dot(dRGB, s7) * SH_C2_4;

            dDir.x += c3 * y - 2.0f * c5 * x + c6 * z + 2.0f * c7 * x;
            dDir.y += c3 * x + c4 * z - 2.0f * c5 * y - 2.0f * c7 * y;
            dDir.z += c4 * y + 4.0f * c5 * z + c6 * x;
        }
        dMeanFromSH = (dDir - dot(dir, dDir) * dir) / dLen;
    }

    // 3. Inverse 2x2 conic -> Sigma_2D symmetric matrix gradient G = -Conic * M * Conic
    float ca = projConicOp[gid].x;
    float cb = projConicOp[gid].y;
    float cc = projConicOp[gid].z;

    float m00 = dca;
    float m01 = 0.5f * dcb;
    float m11 = dcc;

    // P = Conic * M
    float p00 = ca * m00 + cb * m01;
    float p01 = ca * m01 + cb * m11;
    float p10 = cb * m00 + cc * m01;
    float p11 = cb * m01 + cc * m11;

    // G = -P * Conic (symmetric 2x2)
    float g00 = -(p00 * ca + p01 * cb);
    float g01 = -(p00 * cb + p01 * cc);
    float g11 = -(p10 * cb + p11 * cc);

    // Recompute T, M, A = T * M
    float3 rAxis = cam.right.xyz;
    float3 dAxis = -cam.up.xyz;
    float3 fAxis = cam.forward.xyz;

    float xc = dot(d, rAxis);
    float yc = dot(d, dAxis);
    float zc = dot(d, fAxis);
    float invZ = 1.0f / zc;
    float invZ2 = invZ * invZ;

    float fx = cam.intrinsics.x;
    float fy = cam.intrinsics.y;
    float W = float(cam.dims.x);
    float H = float(cam.dims.y);

    float limX = 1.3f * (0.5f * W / fx);
    float limY = 1.3f * (0.5f * H / fy);
    float rx = xc * invZ;
    float ry = yc * invZ;
    bool clampedX = (rx < -limX || rx > limX);
    bool clampedY = (ry < -limY || ry > limY);
    float tx = clamp(rx, -limX, limX) * zc;
    float ty = clamp(ry, -limY, limY) * zc;

    float j00 = fx * invZ;
    float j02 = -fx * tx * invZ2;
    float j11 = fy * invZ;
    float j12 = -fy * ty * invZ2;

    float3 t0 = j00 * rAxis + j02 * fAxis;
    float3 t1 = j11 * dAxis + j12 * fAxis;

    float4 qRaw = quats[gid];
    float qLen = max(length(qRaw), 1e-8f);
    float4 q = qRaw / qLen;
    float3x3 R = quatToRot(q);
    float3 rawLS = logScales[gid].xyz;
    float3 s = exp(clamp(rawLS, -9.0f, 3.5f));
    float3 m0 = R[0] * s.x;
    float3 m1 = R[1] * s.y;
    float3 m2 = R[2] * s.z;

    float3 a0 = float3(dot(t0, m0), dot(t0, m1), dot(t0, m2));
    float3 a1 = float3(dot(t1, m0), dot(t1, m1), dot(t1, m2));

    // dL/dA = 2 * G * A (rows da0, da1)
    float3 da0 = 2.0f * (g00 * a0 + g01 * a1);
    float3 da1 = 2.0f * (g01 * a0 + g11 * a1);

    // dL/dM = T^T * dA (columns dm0, dm1, dm2)
    float3 dm0 = t0 * da0.x + t1 * da1.x;
    float3 dm1 = t0 * da0.y + t1 * da1.y;
    float3 dm2 = t0 * da0.z + t1 * da1.z;

    // Scale gradients (respecting clamp range)
    float dlsx = (rawLS.x > -9.0f && rawLS.x < 3.5f) ? (s.x * dot(R[0], dm0)) : 0.0f;
    float dlsy = (rawLS.y > -9.0f && rawLS.y < 3.5f) ? (s.y * dot(R[1], dm1)) : 0.0f;
    float dlsz = (rawLS.z > -9.0f && rawLS.z < 3.5f) ? (s.z * dot(R[2], dm2)) : 0.0f;
    outGradScale[gid] = float4(dlsx, dlsy, dlsz, 0.0f);

    // Rotation matrix gradient dR (columns dr0, dr1, dr2) -> unit quaternion gradient dq
    float3 dr0 = s.x * dm0;
    float3 dr1 = s.y * dm1;
    float3 dr2 = s.z * dm2;

    float qw = q.x, qx = q.y, qy = q.z, qz = q.w;
    // R[col][row]:
    // c0 = (1-2(yy+zz), 2(xy+wz),   2(xz-wy))
    // c1 = (2(xy-wz),   1-2(xx+zz), 2(yz+wx))
    // c2 = (2(xz+wy),   2(yz-wx),   1-2(xx+yy))
    float dqw = 2.0f * (
         qz * dr0.y - qy * dr0.z
       - qz * dr1.x + qx * dr1.z
       + qy * dr2.x - qx * dr2.y
    );
    float dqx = 2.0f * (
         qy * dr0.y + qz * dr0.z
       + qy * dr1.x - 2.0f * qx * dr1.y + qw * dr1.z
       + qz * dr2.x - qw * dr2.y - 2.0f * qx * dr2.z
    );
    float dqy = 2.0f * (
        -2.0f * qy * dr0.x + qx * dr0.y - qw * dr0.z
       + qx * dr1.x + qz * dr1.z
       + qw * dr2.x + qz * dr2.y - 2.0f * qy * dr2.z
    );
    float dqz = 2.0f * (
        -2.0f * qz * dr0.x + qw * dr0.y + qx * dr0.z
       - qw * dr1.x - 2.0f * qz * dr1.y + qy * dr1.z
       + qx * dr2.x + qy * dr2.y
    );
    float4 dqUnit = float4(dqw, dqx, dqy, dqz);
    float4 dqRaw = (dqUnit - dot(q, dqUnit) * q) / qLen;
    outGradQuat[gid] = dqRaw;

    // dL/dT = dA * M^T (rows dt0, dt1 in world ENU)
    float3 dt0 = da0.x * m0 + da0.y * m1 + da0.z * m2;
    float3 dt1 = da1.x * m0 + da1.y * m1 + da1.z * m2;

    // dL/dJ entries from T = J * W_cam
    float dj00 = dot(dt0, rAxis);
    float dj02 = dot(dt0, fAxis);
    float dj11 = dot(dt1, dAxis);
    float dj12 = dot(dt1, fAxis);

    // Camera-space (xc, yc, zc) gradient from both mean2D projection and EWA Jacobian J
    float dxc = dmx * fx * invZ;
    float dyc = dmy * fy * invZ;
    float dzc = -dmx * fx * xc * invZ2 - dmy * fy * yc * invZ2;

    // J = [[fx/z, 0, -fx*tx/z^2], [0, fy/z, -fy*ty/z^2]]
    // Note: if unclamped, tx = xc -> j02 = -fx * xc / z^2 -> d(j02)/dxc = -fx/z^2, d(j02)/dzc = +2*fx*xc/z^3
    //       if clamped,   tx = ±limX * z -> j02 = ∓fx * limX / z -> d(j02)/dxc = 0, d(j02)/dzc = +fx*tx/z^3
    dzc += dj00 * (-fx * invZ2) + dj11 * (-fy * invZ2);
    if (!clampedX) {
        dxc += dj02 * (-fx * invZ2);
        dzc += dj02 * (2.0f * fx * tx * invZ2 * invZ);
    } else {
        dzc += dj02 * (fx * tx * invZ2 * invZ);
    }
    if (!clampedY) {
        dyc += dj12 * (-fy * invZ2);
        dzc += dj12 * (2.0f * fy * ty * invZ2 * invZ);
    } else {
        dzc += dj12 * (fy * ty * invZ2 * invZ);
    }

    dzc += gradDepth[gid];
    float3 dMeanWorld = dxc * rAxis + dyc * dAxis + dzc * fAxis + dMeanFromSH;
    outGradMean[gid] = float4(dMeanWorld, 0.0f);
}

// ===========================================================================
// 8. ADAM OPTIMIZER STEP (1 thread per Gaussian)
// ===========================================================================

static inline float adamScalar(
    float param,
    float grad,
    thread float& m,
    thread float& v,
    float lr,
    float b1,
    float b2,
    float eps,
    float bc1,
    float bc2
) {
    if (!isfinite(grad)) return param;
    float g = clamp(grad, -50.0f, 50.0f);
    float mNew = b1 * m + (1.0f - b1) * g;
    float vNew = b2 * v + (1.0f - b2) * g * g;
    m = mNew;
    v = vNew;
    float mHat = mNew / bc1;
    float vHat = vNew / bc2;
    return param - lr * mHat / (sqrt(vHat) + eps);
}

static inline float4 adamVec3(
    float4 param,
    float4 grad,
    device float4& mDev,
    device float4& vDev,
    float lr,
    float b1,
    float b2,
    float eps,
    float bc1,
    float bc2
) {
    float4 m = mDev;
    float4 v = vDev;
    float mx = m.x, my = m.y, mz = m.z;
    float vx = v.x, vy = v.y, vz = v.z;
    float4 out = param;
    out.x = adamScalar(param.x, grad.x, mx, vx, lr, b1, b2, eps, bc1, bc2);
    out.y = adamScalar(param.y, grad.y, my, vy, lr, b1, b2, eps, bc1, bc2);
    out.z = adamScalar(param.z, grad.z, mz, vz, lr, b1, b2, eps, bc1, bc2);
    mDev = float4(mx, my, mz, 0.0f);
    vDev = float4(vx, vy, vz, 0.0f);
    return out;
}

static inline float4 adamVec4(
    float4 param,
    float4 grad,
    device float4& mDev,
    device float4& vDev,
    float lr,
    float b1,
    float b2,
    float eps,
    float bc1,
    float bc2
) {
    float4 m = mDev;
    float4 v = vDev;
    float mx = m.x, my = m.y, mz = m.z, mw = m.w;
    float vx = v.x, vy = v.y, vz = v.z, vw = v.w;
    float4 out = param;
    out.x = adamScalar(param.x, grad.x, mx, vx, lr, b1, b2, eps, bc1, bc2);
    out.y = adamScalar(param.y, grad.y, my, vy, lr, b1, b2, eps, bc1, bc2);
    out.z = adamScalar(param.z, grad.z, mz, vz, lr, b1, b2, eps, bc1, bc2);
    out.w = adamScalar(param.w, grad.w, mw, vw, lr, b1, b2, eps, bc1, bc2);
    mDev = float4(mx, my, mz, mw);
    vDev = float4(vx, vy, vz, vw);
    return out;
}

kernel void gs_adam_step(
    uint gid [[thread_position_in_grid]],
    constant GSAdamParams& p [[buffer(0)]],
    device float4* means     [[buffer(1)]],
    device float4* mMean     [[buffer(2)]],
    device float4* vMean     [[buffer(3)]],
    const device float4* gMean [[buffer(4)]],

    device float4* logScales [[buffer(5)]],
    device float4* mScale    [[buffer(6)]],
    device float4* vScale    [[buffer(7)]],
    const device float4* gScale [[buffer(8)]],

    device float4* quats     [[buffer(9)]],
    device float4* mQuat     [[buffer(10)]],
    device float4* vQuat     [[buffer(11)]],
    const device float4* gQuat [[buffer(12)]],

    device float*  logitOps  [[buffer(13)]],
    device float*  mOp       [[buffer(14)]],
    device float*  vOp       [[buffer(15)]],
    const device float* gOp  [[buffer(16)]],

    device float4* sh0       [[buffer(17)]],
    device float4* mSh0      [[buffer(18)]],
    device float4* vSh0      [[buffer(19)]],
    const device float4* gSh0 [[buffer(20)]],

    device float4* shRest    [[buffer(21)]],
    device float4* mShRest   [[buffer(22)]],
    device float4* vShRest   [[buffer(23)]],
    const device float4* gShRest [[buffer(24)]]
) {
    if (gid >= p.numGaussians) return;
    float t = float(max(p.step, 1u));
    float bc1 = 1.0f - pow(p.beta1, t);
    float bc2 = 1.0f - pow(p.beta2, t);

    // Mean
    means[gid] = adamVec3(means[gid], gMean[gid], mMean[gid], vMean[gid], p.lrMean, p.beta1, p.beta2, p.eps, bc1, bc2);

    // Log-Scale pancake surfel regularization:
    //   - Keep the 2 largest in-plane axes within 3.2:1 (ELIMINATES 100% of spiky needle splats!)
    //   - Allow ONLY the smallest normal axis to flatten up to 25:1 for crisp surface-aligned surfels!
    float4 ls = adamVec3(logScales[gid], gScale[gid], mScale[gid], vScale[gid], p.lrScale, p.beta1, p.beta2, p.eps, bc1, bc2);
    float3 c = clamp(ls.xyz, -6.2f, p.maxLogScale);
    float lsMax = max(c.x, max(c.y, c.z));
    float lsMin = min(c.x, min(c.y, c.z));
    float lsMid = c.x + c.y + c.z - lsMax - lsMin;
    float midFloor = lsMax - 1.163151f; // ln(3.2) -> max in-plane aspect 3.2:1 (ZERO needles!)
    float minFloor = lsMax - 3.218876f; // ln(25)  -> flat pancake thickness allowed
    if (c.x <= c.y && c.x <= c.z) {
        c.x = max(c.x, minFloor);
        c.y = max(c.y, midFloor);
        c.z = max(c.z, midFloor);
    } else if (c.y <= c.x && c.y <= c.z) {
        c.y = max(c.y, minFloor);
        c.x = max(c.x, midFloor);
        c.z = max(c.z, midFloor);
    } else {
        c.z = max(c.z, minFloor);
        c.x = max(c.x, midFloor);
        c.y = max(c.y, midFloor);
    }
    logScales[gid] = float4(c, 0.0f);

    // Quaternion (renormalized)
    float4 q = adamVec4(quats[gid], gQuat[gid], mQuat[gid], vQuat[gid], p.lrQuat, p.beta1, p.beta2, p.eps, bc1, bc2);
    float qLen = length(q);
    quats[gid] = (qLen > 1e-8f) ? (q / qLen) : float4(1.0f, 0.0f, 0.0f, 0.0f);

    // Opacity logit
    float mo = mOp[gid], vo = vOp[gid];
    logitOps[gid] = clamp(
        adamScalar(logitOps[gid], gOp[gid], mo, vo, p.lrOpacity, p.beta1, p.beta2, p.eps, bc1, bc2),
        -10.0f, 10.0f
    );
    mOp[gid] = mo;
    vOp[gid] = vo;

    // SH0
    sh0[gid] = adamVec3(sh0[gid], gSh0[gid], mSh0[gid], vSh0[gid], p.lrSh0, p.beta1, p.beta2, p.eps, bc1, bc2);

    // SH rest (8 higher-order degree-1/2 coefficients)
    uint base = gid * 8;
    for (uint k = 0; k < 8; ++k) {
        shRest[base + k] = adamVec3(
            shRest[base + k], gShRest[base + k], mShRest[base + k], vShRest[base + k],
            p.lrShRest, p.beta1, p.beta2, p.eps, bc1, bc2
        );
    }
}

// ===========================================================================
// 9. BLIT FLOAT4 RENDER BUFFER TO DISPLAY TEXTURE (FOR LIVE COMPOSITING)
// ===========================================================================

kernel void gs_blit_to_texture(
    uint2 gid [[thread_position_in_grid]],
    constant uint4& dims            [[buffer(0)]], // x=W, y=H, z=compositeWithFlyover (0 or 1), w=0
    const device float4* srcImage   [[buffer(1)]],
    const device float*  srcDepth   [[buffer(2)]],
    texture2d<float, access::write> outColor [[texture(0)]],
    texture2d<float, access::write> outDepth [[texture(1)]]
) {
    if (gid.x >= dims.x || gid.y >= dims.y) return;
    uint idx = gid.y * dims.x + gid.x;
    float4 c = srcImage[idx];
    float3 rgb = clamp(c.rgb, 0.0f, 1.0f);
    // When compositing over Flyover skyline, pass alpha = (1 - T); standalone outputs alpha = 1
    float a = (dims.z != 0) ? clamp(c.a, 0.0f, 1.0f) : 1.0f;
    outColor.write(float4(rgb, a), gid);
    outDepth.write(float4(srcDepth[idx], 0.0f, 0.0f, 1.0f), gid);
}
"""
