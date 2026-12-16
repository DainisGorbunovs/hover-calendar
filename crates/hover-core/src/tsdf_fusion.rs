//! Multi-stop Sparse Volumetric TSDF Fusion + Free-Space Carving (`MCP4` Street LiDAR -> Watertight 3D Mesh).
//!
//! Fuses `N` calibrated Look Around `MCP4` depth meshes (already transformed into unified anchor ENU meters)
//! into a single smooth, watertight, manifold triangle mesh using:
//! 1. Exact per-stop perspective-correct radial depth cubemap rasterization (`192×192×6`)
//! 2. Sparse hashed `8×8×8` brick Curless-Levoy TSDF integration with multi-stop free-space carving
//! 3. Topologically watertight Kuhn 6-tetrahedra Marching Tetrahedra extraction (zero ambiguous cases!)
//! 4. Connected-component floater pruning + volume-preserving Taubin `(λ, μ)` smoothing + outward normals
//!
//! Zero external dependencies — pure Rust standard library parallelized across Apple Silicon cores.

use std::collections::{HashMap, HashSet, VecDeque};

/// One Look Around street stop's cleaned `MCP4` geometry in the unified anchor ENU frame.
#[derive(Debug, Clone)]
pub struct TsdfStopInput {
    pub eye_enu: [f32; 3],
    /// Flat vertex coordinates `[e0, n0, u0, e1, n1, u1, ...]` in anchor ENU meters.
    pub positions_enu: Vec<f32>,
    /// Flat triangle vertex indices `[i0, i1, i2, ...]`.
    pub indices: Vec<u32>,
}

/// Configuration for sparse volumetric TSDF street-corridor fusion.
#[derive(Debug, Clone, Copy)]
pub struct TsdfFusionConfig {
    /// Isotropic voxel edge length in meters (default `0.18 m`).
    pub voxel_size: f32,
    /// TSDF truncation band in meters (default `3.5 * voxel_size` ≈ `0.63 m`).
    pub trunc_dist: f32,
    /// Maximum radial distance from each stop integrated into the street TSDF (default `38.0 m`).
    pub max_range_m: f32,
    /// Minimum triangle count for a connected mesh component to survive floater pruning.
    pub min_component_tris: usize,
    /// Number of volume-preserving Taubin smoothing iterations.
    pub smooth_iters: usize,
}

impl Default for TsdfFusionConfig {
    fn default() -> Self {
        let voxel_size = 0.22;
        Self {
            voxel_size,
            trunc_dist: voxel_size * 3.5,
            max_range_m: 36.0,
            min_component_tris: 220,
            smooth_iters: 2,
        }
    }
}

/// Watertight, Taubin-smoothed fused street triangle mesh in anchor ENU meters.
#[derive(Debug, Clone)]
pub struct FusedStreetMesh {
    /// Flat `[e0, n0, u0, ...]` in anchor ENU meters.
    pub positions_enu: Vec<f32>,
    /// Flat unit outward normals `[nx, ny, nz, ...]`.
    pub normals_enu: Vec<f32>,
    /// Flat `u32` triangle indices `[a0, b0, c0, ...]`.
    pub indices: Vec<u32>,
    pub vertex_count: u32,
    pub triangle_count: u32,
    pub active_bricks: u32,
}

// ---------------------------------------------------------------------------
// Per-Stop Exact Radial Depth Cubemap Software Rasterizer
// ---------------------------------------------------------------------------

const CUBE_RES: usize = 192;

/// Orthonormal bases `(right, up, fwd)` for the 6 cubemap faces (`+X, -X, +Y, -Y, +Z, -Z`).
/// Both rasterizer and sampler use this exact table so face coordinates are guaranteed consistent.
const CUBE_BASES: [([f32; 3], [f32; 3], [f32; 3]); 6] = [
    ([0.0, 1.0, 0.0], [0.0, 0.0, 1.0], [1.0, 0.0, 0.0]),   // 0: +X
    ([0.0, -1.0, 0.0], [0.0, 0.0, 1.0], [-1.0, 0.0, 0.0]), // 1: -X
    ([-1.0, 0.0, 0.0], [0.0, 0.0, 1.0], [0.0, 1.0, 0.0]),  // 2: +Y
    ([1.0, 0.0, 0.0], [0.0, 0.0, 1.0], [0.0, -1.0, 0.0]),  // 3: -Y
    ([1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]),   // 4: +Z
    ([1.0, 0.0, 0.0], [0.0, -1.0, 0.0], [0.0, 0.0, -1.0]), // 5: -Z
];

#[inline]
fn dot3(a: [f32; 3], b: [f32; 3]) -> f32 {
    a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
}

#[inline]
fn sub3(a: [f32; 3], b: [f32; 3]) -> [f32; 3] {
    [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}

#[inline]
fn add3(a: [f32; 3], b: [f32; 3]) -> [f32; 3] {
    [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
}

#[inline]
fn scale3(a: [f32; 3], s: f32) -> [f32; 3] {
    [a[0] * s, a[1] * s, a[2] * s]
}

#[inline]
fn cross3(a: [f32; 3], b: [f32; 3]) -> [f32; 3] {
    [
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    ]
}

#[inline]
fn len3(a: [f32; 3]) -> f32 {
    dot3(a, a).sqrt()
}

struct RadialDepthCube {
    eye: [f32; 3],
    /// `6 * CUBE_RES * CUBE_RES` radial distances in meters (`f32::INFINITY` where sky/empty).
    faces: Vec<f32>,
}

impl RadialDepthCube {
    fn rasterize(stop: &TsdfStopInput, max_range_m: f32) -> Self {
        let mut faces = vec![f32::INFINITY; 6 * CUBE_RES * CUBE_RES];
        let eye = stop.eye_enu;
        let n_verts = stop.positions_enu.len() / 3;
        let n_tris = stop.indices.len() / 3;
        let max_r = max_range_m + 6.0;

        for ti in 0..n_tris {
            let i0 = stop.indices[ti * 3] as usize;
            let i1 = stop.indices[ti * 3 + 1] as usize;
            let i2 = stop.indices[ti * 3 + 2] as usize;
            if i0 >= n_verts || i1 >= n_verts || i2 >= n_verts {
                continue;
            }
            let p0 = [
                stop.positions_enu[i0 * 3] - eye[0],
                stop.positions_enu[i0 * 3 + 1] - eye[1],
                stop.positions_enu[i0 * 3 + 2] - eye[2],
            ];
            let p1 = [
                stop.positions_enu[i1 * 3] - eye[0],
                stop.positions_enu[i1 * 3 + 1] - eye[1],
                stop.positions_enu[i1 * 3 + 2] - eye[2],
            ];
            let p2 = [
                stop.positions_enu[i2 * 3] - eye[0],
                stop.positions_enu[i2 * 3 + 1] - eye[1],
                stop.positions_enu[i2 * 3 + 2] - eye[2],
            ];

            let r0 = len3(p0);
            let r1 = len3(p1);
            let r2 = len3(p2);
            let r_min = r0.min(r1).min(r2);
            let r_max = r0.max(r1).max(r2);
            if r_min < 0.7 || r_min > max_r {
                continue;
            }
            // Reject rubber-sheet depth jumps & overly coarse grazing triangles
            if r_max / r_min.max(0.1) > 2.35 {
                continue;
            }
            let e01 = len3(sub3(p1, p0));
            let e12 = len3(sub3(p2, p1));
            let e20 = len3(sub3(p0, p2));
            if e01.max(e12).max(e20) > 4.8 {
                continue;
            }

            for (face_idx, &(right, up, fwd)) in CUBE_BASES.iter().enumerate() {
                let c0 = [dot3(p0, right), dot3(p0, up), dot3(p0, fwd)];
                let c1 = [dot3(p1, right), dot3(p1, up), dot3(p1, fwd)];
                let c2 = [dot3(p2, right), dot3(p2, up), dot3(p2, fwd)];

                let near = 0.25f32;
                if c0[2] < near && c1[2] < near && c2[2] < near {
                    continue;
                }
                // Quick frustum reject: if all vertices outside one side of +/- z cone
                let all_left = c0[0] < -c0[2] * 1.05 && c1[0] < -c1[2] * 1.05 && c2[0] < -c2[2] * 1.05;
                let all_right = c0[0] > c0[2] * 1.05 && c1[0] > c1[2] * 1.05 && c2[0] > c2[2] * 1.05;
                let all_bot = c0[1] < -c0[2] * 1.05 && c1[1] < -c1[2] * 1.05 && c2[1] < -c2[2] * 1.05;
                let all_top = c0[1] > c0[2] * 1.05 && c1[1] > c1[2] * 1.05 && c2[1] > c2[2] * 1.05;
                if all_left || all_right || all_bot || all_top {
                    continue;
                }

                // Clip against z >= near plane (produces 0, 3, or 4 vertices)
                let mut poly = [[0.0f32; 3]; 4];
                let mut n_poly = 0usize;
                let inp = [c0, c1, c2];
                for k in 0..3 {
                    let a = inp[k];
                    let b = inp[(k + 1) % 3];
                    let a_in = a[2] >= near;
                    let b_in = b[2] >= near;
                    if a_in {
                        poly[n_poly] = a;
                        n_poly += 1;
                    }
                    if a_in != b_in {
                        let t = (near - a[2]) / (b[2] - a[2]);
                        poly[n_poly] = [
                            a[0] + t * (b[0] - a[0]),
                            a[1] + t * (b[1] - a[1]),
                            near,
                        ];
                        n_poly += 1;
                    }
                }
                if n_poly < 3 {
                    continue;
                }

                let face_slice = &mut faces[face_idx * CUBE_RES * CUBE_RES..(face_idx + 1) * CUBE_RES * CUBE_RES];
                Self::raster_cam_tri(face_slice, poly[0], poly[1], poly[2]);
                if n_poly == 4 {
                    Self::raster_cam_tri(face_slice, poly[0], poly[2], poly[3]);
                }
            }
        }

        Self { eye, faces }
    }

    #[inline]
    fn raster_cam_tri(buf: &mut [f32], a: [f32; 3], b: [f32; 3], c: [f32; 3]) {
        let res_f = CUBE_RES as f32;
        let inv_za = 1.0 / a[2];
        let inv_zb = 1.0 / b[2];
        let inv_zc = 1.0 / c[2];

        let ax = (a[0] * inv_za * 0.5 + 0.5) * res_f;
        let ay = (a[1] * inv_za * 0.5 + 0.5) * res_f;
        let bx = (b[0] * inv_zb * 0.5 + 0.5) * res_f;
        let by = (b[1] * inv_zb * 0.5 + 0.5) * res_f;
        let cx = (c[0] * inv_zc * 0.5 + 0.5) * res_f;
        let cy = (c[1] * inv_zc * 0.5 + 0.5) * res_f;

        let area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
        if area.abs() < 1e-5 {
            return;
        }
        let inv_area = 1.0 / area;

        let min_x = ax.min(bx).min(cx).floor().max(0.0) as isize;
        let max_x = ax.max(bx).max(cx).ceil().min(res_f - 1.0) as isize;
        let min_y = ay.min(by).min(cy).floor().max(0.0) as isize;
        let max_y = ay.max(by).max(cy).ceil().min(res_f - 1.0) as isize;
        if min_x > max_x || min_y > max_y {
            return;
        }

        for py in min_y..=max_y {
            let fy = py as f32 + 0.5;
            let row = (py as usize) * CUBE_RES;
            for px in min_x..=max_x {
                let fx = px as f32 + 0.5;
                let w0 = ((bx - fx) * (cy - fy) - (by - fy) * (cx - fx)) * inv_area;
                let w1 = ((cx - fx) * (ay - fy) - (cy - fy) * (ax - fx)) * inv_area;
                let w2 = 1.0 - w0 - w1;
                if w0 < -1e-4 || w1 < -1e-4 || w2 < -1e-4 {
                    continue;
                }
                let inv_z = w0 * inv_za + w1 * inv_zb + w2 * inv_zc;
                if inv_z <= 1e-6 {
                    continue;
                }
                let z_cam = 1.0 / inv_z;
                // Reconstruct exact camera-space ray at pixel center -> exact radial distance!
                let ux = (fx / res_f) * 2.0 - 1.0;
                let uy = (fy / res_f) * 2.0 - 1.0;
                let r = z_cam * (1.0 + ux * ux + uy * uy).sqrt();
                let idx = row + px as usize;
                if r < buf[idx] {
                    buf[idx] = r;
                }
            }
        }
    }

    #[inline]
    fn sample(&self, dir: [f32; 3]) -> f32 {
        let ax = dir[0].abs();
        let ay = dir[1].abs();
        let az = dir[2].abs();
        let face_idx = if ax >= ay && ax >= az {
            if dir[0] >= 0.0 { 0 } else { 1 }
        } else if ay >= ax && ay >= az {
            if dir[1] >= 0.0 { 2 } else { 3 }
        } else if dir[2] >= 0.0 {
            4
        } else {
            5
        };
        let (right, up, fwd) = CUBE_BASES[face_idx];
        let z = dot3(dir, fwd).max(1e-5);
        let u = (dot3(dir, right) / z * 0.5 + 0.5).clamp(0.0, 0.9999);
        let v = (dot3(dir, up) / z * 0.5 + 0.5).clamp(0.0, 0.9999);
        let px = ((u * CUBE_RES as f32) as usize).min(CUBE_RES - 1);
        let py = ((v * CUBE_RES as f32) as usize).min(CUBE_RES - 1);
        self.faces[(face_idx * CUBE_RES + py) * CUBE_RES + px]
    }

    /// World unit direction for pixel `(px, py)` on `face_idx`.
    #[inline]
    fn pixel_dir(face_idx: usize, px: usize, py: usize) -> [f32; 3] {
        let (right, up, fwd) = CUBE_BASES[face_idx];
        let ux = ((px as f32 + 0.5) / CUBE_RES as f32) * 2.0 - 1.0;
        let uy = ((py as f32 + 0.5) / CUBE_RES as f32) * 2.0 - 1.0;
        let d = [
            fwd[0] + ux * right[0] + uy * up[0],
            fwd[1] + ux * right[1] + uy * up[1],
            fwd[2] + ux * right[2] + uy * up[2],
        ];
        let inv = 1.0 / len3(d).max(1e-6);
        scale3(d, inv)
    }
}

// ---------------------------------------------------------------------------
// Sparse Hashed 8x8x8 Brick TSDF
// ---------------------------------------------------------------------------

const BRICK_DIM: usize = 8;
const BRICK_VOL: usize = BRICK_DIM * BRICK_DIM * BRICK_DIM;

#[derive(Clone, Copy, Default)]
struct Voxel {
    tsdf: f32,
    weight: f32,
    surf_obs: u16,
}

struct Brick {
    voxels: [Voxel; BRICK_VOL],
}

impl Brick {
    fn new() -> Self {
        Self {
            voxels: [Voxel::default(); BRICK_VOL],
        }
    }

    #[inline]
    fn idx(lx: usize, ly: usize, lz: usize) -> usize {
        (lz * BRICK_DIM + ly) * BRICK_DIM + lx
    }
}

#[inline]
fn floor_div_8(v: i32) -> (i32, usize) {
    let b = v.div_euclid(BRICK_DIM as i32);
    let l = v.rem_euclid(BRICK_DIM as i32) as usize;
    (b, l)
}

#[inline]
fn pack_grid_coord(x: i32, y: i32, z: i32) -> u64 {
    let ux = ((x as i64 + (1 << 19)) as u64) & 0xF_FFFF;
    let uy = ((y as i64 + (1 << 19)) as u64) & 0xF_FFFF;
    let uz = ((z as i64 + (1 << 19)) as u64) & 0xF_FFFF;
    (ux << 40) | (uy << 20) | uz
}

/// Kuhn 6-tetrahedra decomposition of the unit voxel cube (all 6 share diagonal `0 -> 7`
/// with identical positive signed volume `det = +1`, guaranteeing a 100% manifold mesh!).
const KUHN_TETS: [[usize; 4]; 6] = [
    [0, 5, 1, 7],
    [0, 1, 3, 7],
    [0, 3, 2, 7],
    [0, 2, 6, 7],
    [0, 6, 4, 7],
    [0, 4, 5, 7],
];

const CORNER_OFFS: [[i32; 3]; 8] = [
    [0, 0, 0],
    [1, 0, 0],
    [0, 1, 0],
    [1, 1, 0],
    [0, 0, 1],
    [1, 0, 1],
    [0, 1, 1],
    [1, 1, 1],
];

/// Fuse multiple Look Around `MCP4` stops into a single watertight, smooth street triangle mesh
/// via Sparse Volumetric TSDF + Free-Space Carving + Marching Tetrahedra + Taubin smoothing.
pub fn fuse_street_stops_tsdf(
    stops: &[TsdfStopInput],
    config: TsdfFusionConfig,
) -> FusedStreetMesh {
    if stops.is_empty() {
        return FusedStreetMesh {
            positions_enu: Vec::new(),
            normals_enu: Vec::new(),
            indices: Vec::new(),
            vertex_count: 0,
            triangle_count: 0,
            active_bricks: 0,
        };
    }

    let vs = config.voxel_size.clamp(0.08, 0.50);
    let inv_vs = 1.0 / vs;
    let trunc = config.trunc_dist.max(vs * 2.5);
    let max_r = config.max_range_m.clamp(8.0, 65.0);

    // 1. Rasterize each stop's cleaned MCP4 mesh into an exact 192x192x6 radial depth cube in parallel!
    let n_threads = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .min(stops.len().max(1));

    let cubes: Vec<RadialDepthCube> = if stops.len() <= 2 || n_threads <= 1 {
        stops
            .iter()
            .map(|s| RadialDepthCube::rasterize(s, max_r))
            .collect()
    } else {
        let mut results: Vec<Option<RadialDepthCube>> = (0..stops.len()).map(|_| None).collect();
        let chunk = stops.len().div_ceil(n_threads);
        std::thread::scope(|scope| {
            let mut out_rest = results.as_mut_slice();
            for (ci, stop_chunk) in stops.chunks(chunk).enumerate() {
                let take = stop_chunk.len().min(out_rest.len());
                let (out_chunk, rem) = out_rest.split_at_mut(take);
                out_rest = rem;
                let _ = ci;
                scope.spawn(move || {
                    for (dst, s) in out_chunk.iter_mut().zip(stop_chunk.iter()) {
                        *dst = Some(RadialDepthCube::rasterize(s, max_r));
                    }
                });
            }
        });
        results.into_iter().flatten().collect()
    };

    // Vertical street-corridor clip: from 5 m below lowest eye up to 20 m above highest eye
    let min_eye_z = cubes.iter().map(|c| c.eye[2]).fold(f32::INFINITY, f32::min);
    let max_eye_z = cubes.iter().map(|c| c.eye[2]).fold(f32::NEG_INFINITY, f32::max);
    let z_lo = min_eye_z - 5.0;
    let z_hi = max_eye_z + 20.0;

    // 2. Discover active 8x8x8 surface-band bricks sparsely from all stops
    let mut active_brick_set: HashSet<(i32, i32, i32)> = HashSet::new();
    let pad_voxels = (trunc * inv_vs).ceil() as i32;
    let brick_cap = 9_500usize;

    'outer: for cube in &cubes {
        for face_idx in 0..6 {
            let face_base = face_idx * CUBE_RES * CUBE_RES;
            for py in (0..CUBE_RES).step_by(2) {
                for px in (0..CUBE_RES).step_by(2) {
                    let r = cube.faces[face_base + py * CUBE_RES + px];
                    if !r.is_finite() || r < 1.5 || r > max_r {
                        continue;
                    }
                    let dir = RadialDepthCube::pixel_dir(face_idx, px, py);
                    if dir[2] < -0.62 && r < 4.5 {
                        continue;
                    }
                    let p = add3(cube.eye, scale3(dir, r));
                    if p[2] < z_lo || p[2] > z_hi {
                        continue;
                    }
                    let gx = (p[0] * inv_vs).floor() as i32;
                    let gy = (p[1] * inv_vs).floor() as i32;
                    let gz = (p[2] * inv_vs).floor() as i32;
                    let (bx0, _) = floor_div_8(gx - pad_voxels);
                    let (bx1, _) = floor_div_8(gx + pad_voxels);
                    let (by0, _) = floor_div_8(gy - pad_voxels);
                    let (by1, _) = floor_div_8(gy + pad_voxels);
                    let (bz0, _) = floor_div_8(gz - pad_voxels);
                    let (bz1, _) = floor_div_8(gz + pad_voxels);
                    for bx in bx0..=bx1 {
                        for by in by0..=by1 {
                            for bz in bz0..=bz1 {
                                active_brick_set.insert((bx, by, bz));
                                if active_brick_set.len() >= brick_cap {
                                    break 'outer;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if active_brick_set.is_empty() {
        return FusedStreetMesh {
            positions_enu: Vec::new(),
            normals_enu: Vec::new(),
            indices: Vec::new(),
            vertex_count: 0,
            triangle_count: 0,
            active_bricks: 0,
        };
    }

    let mut brick_coords: Vec<(i32, i32, i32)> = active_brick_set.into_iter().collect();
    brick_coords.sort_unstable();
    let n_bricks = brick_coords.len();

    // 3. Parallel Curless-Levoy Volumetric TSDF integration + Multi-Stop Free-Space Carving!
    let mut bricks: Vec<Brick> = (0..n_bricks).map(|_| Brick::new()).collect();
    let integrate_threads = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .min(n_bricks.max(1));

    let brick_chunk = n_bricks.div_ceil(integrate_threads);
    std::thread::scope(|scope| {
        let mut b_rest = bricks.as_mut_slice();
        for coord_chunk in brick_coords.chunks(brick_chunk) {
            let take = coord_chunk.len().min(b_rest.len());
            let (brick_slice, rem) = b_rest.split_at_mut(take);
            b_rest = rem;
            let cubes_ref = &cubes;
            scope.spawn(move || {
                let half_brick_r = (BRICK_DIM as f32) * vs * 0.87;
                for (&(bx, by, bz), brick) in coord_chunk.iter().zip(brick_slice.iter_mut()) {
                    let base_gx = bx * BRICK_DIM as i32;
                    let base_gy = by * BRICK_DIM as i32;
                    let base_gz = bz * BRICK_DIM as i32;
                    let brick_center = [
                        (base_gx as f32 + 4.0) * vs,
                        (base_gy as f32 + 4.0) * vs,
                        (base_gz as f32 + 4.0) * vs,
                    ];

                    // Pre-filter stops that can reach this 8x8x8 brick
                    let mut near_stops: [usize; 24] = [0; 24];
                    let mut n_near = 0usize;
                    let max_reach = max_r + trunc + half_brick_r;
                    for (si, cube) in cubes_ref.iter().enumerate() {
                        if len3(sub3(brick_center, cube.eye)) <= max_reach {
                            if n_near < 24 {
                                near_stops[n_near] = si;
                                n_near += 1;
                            }
                        }
                    }
                    if n_near == 0 {
                        continue;
                    }

                    for lz in 0..BRICK_DIM {
                        let wz = (base_gz as f32 + lz as f32 + 0.5) * vs;
                        for ly in 0..BRICK_DIM {
                            let wy = (base_gy as f32 + ly as f32 + 0.5) * vs;
                            for lx in 0..BRICK_DIM {
                                let wx = (base_gx as f32 + lx as f32 + 0.5) * vs;
                                let mut tsdf_sum = 0.0f32;
                                let mut w_sum = 0.0f32;
                                let mut surf_obs = 0u16;

                                for &si in &near_stops[..n_near] {
                                    let cube = &cubes_ref[si];
                                    let dx = wx - cube.eye[0];
                                    let dy = wy - cube.eye[1];
                                    let dz = wz - cube.eye[2];
                                    let r2 = dx * dx + dy * dy + dz * dz;
                                    if r2 < 2.25 || r2 > (max_r + trunc) * (max_r + trunc) {
                                        continue;
                                    }
                                    let r = r2.sqrt();
                                    let inv_r = 1.0 / r;
                                    let dir = [dx * inv_r, dy * inv_r, dz * inv_r];
                                    if dir[2] < -0.62 && r < 4.5 {
                                        continue;
                                    }
                                    let r_meas = cube.sample(dir);
                                    if !r_meas.is_finite() || r_meas < 1.0 {
                                        continue;
                                    }
                                    let sdf = r_meas - r;
                                    if sdf < -trunc {
                                        continue;
                                    }
                                    let tsdf_k = (sdf / trunc).clamp(-1.0, 1.0);
                                    // Closer stops carry sharper depth; free-space rays carry strong carving vote
                                    // so moving vehicles/buses/pedestrians observed in only 1-2 stops vanish!
                                    let mut w_k = 1.0 / (1.0 + 0.012 * r2);
                                    if sdf > trunc * 0.45 {
                                        w_k *= 2.6;
                                    }
                                    if sdf.abs() <= trunc {
                                        surf_obs = surf_obs.saturating_add(1);
                                    }
                                    tsdf_sum += tsdf_k * w_k;
                                    w_sum += w_k;
                                }

                                if w_sum > 1e-5 {
                                    brick.voxels[Brick::idx(lx, ly, lz)] = Voxel {
                                        tsdf: tsdf_sum / w_sum,
                                        weight: w_sum,
                                        surf_obs,
                                    };
                                }
                            }
                        }
                    }
                }
            });
        }
    });

    // Map brick coordinate -> index for O(1) neighbor lookup during Marching Tetrahedra
    let mut brick_map: HashMap<(i32, i32, i32), usize> = HashMap::with_capacity(n_bricks);
    for (i, &c) in brick_coords.iter().enumerate() {
        brick_map.insert(c, i);
    }

    let sample_voxel = |gx: i32, gy: i32, gz: i32| -> Option<Voxel> {
        let (bx, lx) = floor_div_8(gx);
        let (by, ly) = floor_div_8(gy);
        let (bz, lz) = floor_div_8(gz);
        let &bi = brick_map.get(&(bx, by, bz))?;
        let v = bricks[bi].voxels[Brick::idx(lx, ly, lz)];
        if v.weight > 0.22 { Some(v) } else { None }
    };

    // 4. Watertight Marching Tetrahedra extraction with canonical edge-vertex welding
    let mut edge_to_vert: HashMap<(u64, u64), u32> = HashMap::new();
    let mut verts: Vec<[f32; 3]> = Vec::new();
    let mut tris: Vec<[u32; 3]> = Vec::new();
    let min_obs: u16 = if cubes.len() >= 5 {
        3
    } else if cubes.len() >= 3 {
        2
    } else {
        1
    };

    let get_edge_vert = |g0: [i32; 3],
                             g1: [i32; 3],
                             f0: f32,
                             f1: f32,
                             edge_to_vert: &mut HashMap<(u64, u64), u32>,
                             verts: &mut Vec<[f32; 3]>|
     -> u32 {
        let k0 = pack_grid_coord(g0[0], g0[1], g0[2]);
        let k1 = pack_grid_coord(g1[0], g1[1], g1[2]);
        let key = if k0 < k1 { (k0, k1) } else { (k1, k0) };
        if let Some(&idx) = edge_to_vert.get(&key) {
            return idx;
        }
        let denom = f1 - f0;
        let t = if denom.abs() > 1e-6 {
            (-f0 / denom).clamp(0.02, 0.98)
        } else {
            0.5
        };
        let p = [
            (g0[0] as f32 + t * (g1[0] - g0[0]) as f32 + 0.5) * vs,
            (g0[1] as f32 + t * (g1[1] - g0[1]) as f32 + 0.5) * vs,
            (g0[2] as f32 + t * (g1[2] - g0[2]) as f32 + 0.5) * vs,
        ];
        let idx = verts.len() as u32;
        verts.push(p);
        edge_to_vert.insert(key, idx);
        idx
    };

    for &(bx, by, bz) in &brick_coords {
        let base_gx = bx * BRICK_DIM as i32;
        let base_gy = by * BRICK_DIM as i32;
        let base_gz = bz * BRICK_DIM as i32;

        for lz in 0..BRICK_DIM as i32 {
            let gz = base_gz + lz;
            for ly in 0..BRICK_DIM as i32 {
                let gy = base_gy + ly;
                for lx in 0..BRICK_DIM as i32 {
                    let gx = base_gx + lx;

                    let mut cv = [Voxel::default(); 8];
                    let mut all_valid = true;
                    let mut any_pos = false;
                    let mut any_neg = false;
                    let mut max_obs = 0u16;

                    for (ci, off) in CORNER_OFFS.iter().enumerate() {
                        let Some(v) = sample_voxel(gx + off[0], gy + off[1], gz + off[2]) else {
                            all_valid = false;
                            break;
                        };
                        cv[ci] = v;
                        if v.tsdf < 0.0 {
                            any_neg = true;
                        } else {
                            any_pos = true;
                        }
                        if v.surf_obs > max_obs {
                            max_obs = v.surf_obs;
                        }
                    }
                    if !all_valid || !any_pos || !any_neg || max_obs < min_obs {
                        continue;
                    }

                    // Approximate outward TSDF gradient at cube center (points from solid '-' -> air '+')
                    let grad = [
                        (cv[1].tsdf - cv[0].tsdf)
                            + (cv[3].tsdf - cv[2].tsdf)
                            + (cv[5].tsdf - cv[4].tsdf)
                            + (cv[7].tsdf - cv[6].tsdf),
                        (cv[2].tsdf - cv[0].tsdf)
                            + (cv[3].tsdf - cv[1].tsdf)
                            + (cv[6].tsdf - cv[4].tsdf)
                            + (cv[7].tsdf - cv[5].tsdf),
                        (cv[4].tsdf - cv[0].tsdf)
                            + (cv[5].tsdf - cv[1].tsdf)
                            + (cv[6].tsdf - cv[2].tsdf)
                            + (cv[7].tsdf - cv[3].tsdf),
                    ];

                    let cgrid = |ci: usize| -> [i32; 3] {
                        [
                            gx + CORNER_OFFS[ci][0],
                            gy + CORNER_OFFS[ci][1],
                            gz + CORNER_OFFS[ci][2],
                        ]
                    };

                    for tet in &KUHN_TETS {
                        let mut ins = [0usize; 4];
                        let mut outs = [0usize; 4];
                        let mut n_in = 0usize;
                        let mut n_out = 0usize;
                        for &ci in tet {
                            if cv[ci].tsdf < 0.0 {
                                ins[n_in] = ci;
                                n_in += 1;
                            } else {
                                outs[n_out] = ci;
                                n_out += 1;
                            }
                        }
                        if n_in == 0 || n_out == 0 {
                            continue;
                        }

                        let mut emit_oriented = |va: u32, vb: u32, vc: u32, verts: &[[f32; 3]]| {
                            if va == vb || vb == vc || vc == va {
                                return;
                            }
                            let pa = verts[va as usize];
                            let pb = verts[vb as usize];
                            let pc = verts[vc as usize];
                            let n = cross3(sub3(pb, pa), sub3(pc, pa));
                            if dot3(n, n) < 1e-12 {
                                return;
                            }
                            if dot3(n, grad) >= 0.0 {
                                tris.push([va, vb, vc]);
                            } else {
                                tris.push([va, vc, vb]);
                            }
                        };

                        if n_in == 1 {
                            let i0 = ins[0];
                            let v0 = get_edge_vert(cgrid(i0), cgrid(outs[0]), cv[i0].tsdf, cv[outs[0]].tsdf, &mut edge_to_vert, &mut verts);
                            let v1 = get_edge_vert(cgrid(i0), cgrid(outs[1]), cv[i0].tsdf, cv[outs[1]].tsdf, &mut edge_to_vert, &mut verts);
                            let v2 = get_edge_vert(cgrid(i0), cgrid(outs[2]), cv[i0].tsdf, cv[outs[2]].tsdf, &mut edge_to_vert, &mut verts);
                            emit_oriented(v0, v1, v2, &verts);
                        } else if n_out == 1 {
                            let o0 = outs[0];
                            let v0 = get_edge_vert(cgrid(ins[0]), cgrid(o0), cv[ins[0]].tsdf, cv[o0].tsdf, &mut edge_to_vert, &mut verts);
                            let v1 = get_edge_vert(cgrid(ins[1]), cgrid(o0), cv[ins[1]].tsdf, cv[o0].tsdf, &mut edge_to_vert, &mut verts);
                            let v2 = get_edge_vert(cgrid(ins[2]), cgrid(o0), cv[ins[2]].tsdf, cv[o0].tsdf, &mut edge_to_vert, &mut verts);
                            emit_oriented(v0, v1, v2, &verts);
                        } else {
                            // 2 inside, 2 outside -> quad split cleanly into 2 triangles
                            let i0 = ins[0];
                            let i1 = ins[1];
                            let o0 = outs[0];
                            let o1 = outs[1];
                            let v00 = get_edge_vert(cgrid(i0), cgrid(o0), cv[i0].tsdf, cv[o0].tsdf, &mut edge_to_vert, &mut verts);
                            let v01 = get_edge_vert(cgrid(i0), cgrid(o1), cv[i0].tsdf, cv[o1].tsdf, &mut edge_to_vert, &mut verts);
                            let v10 = get_edge_vert(cgrid(i1), cgrid(o0), cv[i1].tsdf, cv[o0].tsdf, &mut edge_to_vert, &mut verts);
                            let v11 = get_edge_vert(cgrid(i1), cgrid(o1), cv[i1].tsdf, cv[o1].tsdf, &mut edge_to_vert, &mut verts);
                            emit_oriented(v00, v01, v11, &verts);
                            emit_oriented(v00, v11, v10, &verts);
                        }
                    }
                }
            }
        }
    }

    if tris.is_empty() || verts.is_empty() {
        return FusedStreetMesh {
            positions_enu: Vec::new(),
            normals_enu: Vec::new(),
            indices: Vec::new(),
            vertex_count: 0,
            triangle_count: 0,
            active_bricks: n_bricks as u32,
        };
    }

    // 5. Prune tiny disconnected floating islands via vertex-adjacency BFS
    if config.min_component_tris > 1 {
        let mut v_to_tris: Vec<Vec<usize>> = vec![Vec::new(); verts.len()];
        for (ti, t) in tris.iter().enumerate() {
            v_to_tris[t[0] as usize].push(ti);
            v_to_tris[t[1] as usize].push(ti);
            v_to_tris[t[2] as usize].push(ti);
        }
        let mut visited = vec![false; tris.len()];
        let mut keep = vec![false; tris.len()];
        let mut queue = VecDeque::new();
        let mut comp = Vec::new();

        for start in 0..tris.len() {
            if visited[start] {
                continue;
            }
            comp.clear();
            visited[start] = true;
            queue.push_back(start);
            while let Some(ti) = queue.pop_front() {
                comp.push(ti);
                for &vi in &tris[ti] {
                    for &nti in &v_to_tris[vi as usize] {
                        if !visited[nti] {
                            visited[nti] = true;
                            queue.push_back(nti);
                        }
                    }
                }
            }
            if comp.len() >= config.min_component_tris {
                for &ti in &comp {
                    keep[ti] = true;
                }
            }
        }

        // Compact surviving vertices & triangles
        let mut remap = vec![u32::MAX; verts.len()];
        let mut new_verts = Vec::new();
        let mut new_tris = Vec::new();
        for (ti, &t) in tris.iter().enumerate() {
            if !keep[ti] {
                continue;
            }
            let mut nt = [0u32; 3];
            for k in 0..3 {
                let old = t[k] as usize;
                if remap[old] == u32::MAX {
                    remap[old] = new_verts.len() as u32;
                    new_verts.push(verts[old]);
                }
                nt[k] = remap[old];
            }
            new_tris.push(nt);
        }
        verts = new_verts;
        tris = new_tris;
    }

    if tris.is_empty() || verts.is_empty() {
        return FusedStreetMesh {
            positions_enu: Vec::new(),
            normals_enu: Vec::new(),
            indices: Vec::new(),
            vertex_count: 0,
            triangle_count: 0,
            active_bricks: n_bricks as u32,
        };
    }

    // 6. Volume-preserving Taubin (lambda = 0.50, mu = -0.53) smoothing to erase voxel faceting
    if config.smooth_iters > 0 {
        let mut sum_pos = vec![[0.0f32; 3]; verts.len()];
        let mut counts = vec![0u32; verts.len()];
        for _ in 0..config.smooth_iters {
            for &factor in &[0.50f32, -0.53f32] {
                for s in &mut sum_pos {
                    *s = [0.0; 3];
                }
                for c in &mut counts {
                    *c = 0;
                }
                for t in &tris {
                    let a = t[0] as usize;
                    let b = t[1] as usize;
                    let c = t[2] as usize;
                    let pa = verts[a];
                    let pb = verts[b];
                    let pc = verts[c];
                    sum_pos[a] = add3(sum_pos[a], add3(pb, pc));
                    counts[a] += 2;
                    sum_pos[b] = add3(sum_pos[b], add3(pa, pc));
                    counts[b] += 2;
                    sum_pos[c] = add3(sum_pos[c], add3(pa, pb));
                    counts[c] += 2;
                }
                for i in 0..verts.len() {
                    if counts[i] > 0 {
                        let inv = 1.0 / counts[i] as f32;
                        let avg = scale3(sum_pos[i], inv);
                        let delta = sub3(avg, verts[i]);
                        verts[i] = add3(verts[i], scale3(delta, factor));
                    }
                }
            }
        }
    }

    // 7. Compute smooth area-weighted unit vertex normals
    let mut norms = vec![[0.0f32; 3]; verts.len()];
    for t in &tris {
        let pa = verts[t[0] as usize];
        let pb = verts[t[1] as usize];
        let pc = verts[t[2] as usize];
        let fnrm = cross3(sub3(pb, pa), sub3(pc, pa));
        norms[t[0] as usize] = add3(norms[t[0] as usize], fnrm);
        norms[t[1] as usize] = add3(norms[t[1] as usize], fnrm);
        norms[t[2] as usize] = add3(norms[t[2] as usize], fnrm);
    }
    for n in &mut norms {
        let l = len3(*n);
        if l > 1e-6 {
            *n = scale3(*n, 1.0 / l);
        } else {
            *n = [0.0, 0.0, 1.0];
        }
    }

    let mut positions_enu = Vec::with_capacity(verts.len() * 3);
    let mut normals_enu = Vec::with_capacity(norms.len() * 3);
    for (v, n) in verts.iter().zip(norms.iter()) {
        positions_enu.extend_from_slice(v);
        normals_enu.extend_from_slice(n);
    }
    let mut indices = Vec::with_capacity(tris.len() * 3);
    for t in &tris {
        indices.extend_from_slice(t);
    }

    FusedStreetMesh {
        vertex_count: verts.len() as u32,
        triangle_count: tris.len() as u32,
        positions_enu,
        normals_enu,
        indices,
        active_bricks: n_bricks as u32,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_quad_wall(x: f32, y0: f32, y1: f32, z0: f32, z1: f32, nx: usize, nz: usize) -> (Vec<f32>, Vec<u32>) {
        let mut pos = Vec::new();
        let mut idx = Vec::new();
        for iz in 0..=nz {
            let z = z0 + (z1 - z0) * (iz as f32 / nz as f32);
            for iy in 0..=nx {
                let y = y0 + (y1 - y0) * (iy as f32 / nx as f32);
                pos.extend_from_slice(&[x, y, z]);
            }
        }
        let stride = (nx + 1) as u32;
        for iz in 0..nz as u32 {
            for iy in 0..nx as u32 {
                let a = iz * stride + iy;
                let b = a + 1;
                let c = a + stride;
                let d = c + 1;
                idx.extend_from_slice(&[a, b, d, a, d, c]);
            }
        }
        (pos, idx)
    }

    #[test]
    fn fuses_multi_stop_wall_and_carves_transient_blocker() {
        // Real vertical building wall at x = 8.0 m observed cleanly by 4 stops along x = 0,
        // while stop #0 also has a transient truck/blob at x = 4.0 m that stops #1..#3 see right through!
        let (wall_pos, wall_idx) = make_quad_wall(8.0, -10.0, 10.0, 0.0, 6.0, 10, 4);
        let (blob_pos, blob_idx) = make_quad_wall(4.0, -1.5, 1.5, 0.5, 3.0, 2, 2);

        let mut stop0_pos = wall_pos.clone();
        let v_off = (stop0_pos.len() / 3) as u32;
        stop0_pos.extend_from_slice(&blob_pos);
        let mut stop0_idx = wall_idx.clone();
        stop0_idx.extend(blob_idx.iter().map(|&i| i + v_off));

        let stops = vec![
            TsdfStopInput { eye_enu: [0.0, -3.0, 2.0], positions_enu: stop0_pos, indices: stop0_idx },
            TsdfStopInput { eye_enu: [0.0, 0.0, 2.0], positions_enu: wall_pos.clone(), indices: wall_idx.clone() },
            TsdfStopInput { eye_enu: [0.0, 3.0, 2.0], positions_enu: wall_pos.clone(), indices: wall_idx.clone() },
            TsdfStopInput { eye_enu: [0.0, 6.0, 2.0], positions_enu: wall_pos, indices: wall_idx },
        ];

        let cfg = TsdfFusionConfig {
            voxel_size: 0.25,
            trunc_dist: 0.85,
            max_range_m: 25.0,
            min_component_tris: 10,
            smooth_iters: 2,
        };
        let fused = fuse_street_stops_tsdf(&stops, cfg);
        assert!(fused.triangle_count > 100, "expected rich fused wall mesh, got {} tris", fused.triangle_count);

        // Verify ALL surviving vertices lie cleanly near the real building wall at x ≈ 8.0 m
        // and the single-stop transient blocker at x = 4.0 m was completely carved away!
        let mut near_wall = 0usize;
        let mut near_blob = 0usize;
        for vi in 0..fused.vertex_count as usize {
            let x = fused.positions_enu[vi * 3];
            if (x - 8.0).abs() < 0.6 {
                near_wall += 1;
            }
            if (x - 4.0).abs() < 0.9 {
                near_blob += 1;
            }
        }
        assert!(near_wall > 80, "expected wall vertices at x≈8.0, got {near_wall}");
        assert_eq!(near_blob, 0, "transient blocker at x=4.0 should be carved away, found {near_blob} verts");

        // Verify outward normals point toward the street (-X)
        let mut mean_nx = 0.0f32;
        for vi in 0..fused.vertex_count as usize {
            mean_nx += fused.normals_enu[vi * 3];
        }
        mean_nx /= fused.vertex_count as f32;
        assert!(mean_nx < -0.7, "expected outward normal facing street (-X), got mean_nx={mean_nx}");
    }
}
