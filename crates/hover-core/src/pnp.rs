//! Pure-Rust zero-dependency 6-DoF Camera Pose Solver (Grunert P3P + RANSAC +
//! focal-length search + Levenberg–Marquardt Huber nonlinear refinement).
//!
//! Coordinate conventions:
//! - World frame: local ENU meters (`+X = East`, `+Y = North`, `+Z = Up`).
//! - Internal right-handed camera frame (`det(R) = +1`): `+X_c = right`, `+Y_c = down`, `+Z_c = forward`.
//! - Image pixels: `(0, 0)` at top-left, principal point `(width/2, height/2)`:
//!   `u = cx + f * (xc / zc)`, `v = cy + f * (yc / zc)`.

use crate::flyover::EnuFrame;
use serde::{Deserialize, Serialize};

/// One 2D image pixel <-> 3D ENU world-point correspondence.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct Correspondence2D3D {
    /// Query image pixel X (`0 .. image_width`, left to right).
    pub pixel_x: f64,
    /// Query image pixel Y (`0 .. image_height`, top to bottom).
    pub pixel_y: f64,
    /// Matched 3D world point `[east, north, up]` in meters.
    pub world_enu: [f64; 3],
}

/// Solved 6-DoF camera pose + intrinsics in both local ENU and geodetic WGS84 coordinates.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SolvedCameraPose {
    /// Camera optical center `[east, north, up]` in meters relative to scene anchor.
    pub eye_enu: [f64; 3],
    /// Camera unit forward optical axis in ENU.
    pub forward_enu: [f64; 3],
    /// Camera unit right axis in ENU.
    pub right_enu: [f64; 3],
    /// Camera unit up axis in ENU.
    pub up_enu: [f64; 3],
    /// Geodetic WGS84 latitude (degrees).
    pub lat: f64,
    /// Geodetic WGS84 longitude (degrees).
    pub lon: f64,
    /// Geodetic WGS84 ellipsoidal altitude (meters).
    pub alt_wgs84_m: f64,
    /// Compass heading (`0° = North`, `90° = East`, `180° = South`, `270° = West`).
    pub yaw_deg: f64,
    /// Optical pitch angle (`> 0` looking up, `< 0` looking down, `0°` level horizon).
    pub pitch_deg: f64,
    /// Camera roll around optical axis (`0°` level horizon).
    pub roll_deg: f64,
    /// Vertical field of view (degrees).
    pub fov_y_deg: f64,
    /// Focal length in pixels.
    pub focal_px: f64,
    /// Number of RANSAC inlier correspondences within `inlier_thresh_px`.
    pub inlier_count: usize,
    /// Total correspondences supplied.
    pub total_correspondences: usize,
    /// Root-mean-square reprojection error over inliers (pixels).
    pub reproj_rmse_px: f64,
    /// Indices of inlier correspondences.
    pub inlier_indices: Vec<usize>,
}

/// Configuration for RANSAC + LM PnP pose estimation.
#[derive(Debug, Clone, Copy)]
pub struct PnpOptions {
    pub image_width: f64,
    pub image_height: f64,
    /// Optional known vertical FOV (degrees). When `None`, sweeps `[24° .. 78°]`.
    pub fov_y_deg_hint: Option<f64>,
    /// Allow Levenberg–Marquardt to refine focal length alongside 6-DoF pose.
    pub refine_focal: bool,
    /// RANSAC pixel reprojection threshold.
    pub inlier_thresh_px: f64,
    /// Maximum RANSAC iterations per candidate FOV.
    pub max_ransac_iters: usize,
}

impl Default for PnpOptions {
    fn default() -> Self {
        Self {
            image_width: 1024.0,
            image_height: 768.0,
            fov_y_deg_hint: None,
            refine_focal: true,
            inlier_thresh_px: 8.0,
            max_ransac_iters: 1200,
        }
    }
}

// ---------------------------------------------------------------------------
// 3D vector & matrix primitives
// ---------------------------------------------------------------------------

#[inline]
fn dot3(a: [f64; 3], b: [f64; 3]) -> f64 {
    a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
}

#[inline]
fn cross3(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    ]
}

#[inline]
fn sub3(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}

#[inline]
fn add3(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
}

#[inline]
fn scale3(a: [f64; 3], s: f64) -> [f64; 3] {
    [a[0] * s, a[1] * s, a[2] * s]
}

#[inline]
fn norm3(a: [f64; 3]) -> f64 {
    dot3(a, a).sqrt()
}

#[inline]
fn normalize3(a: [f64; 3]) -> Option<[f64; 3]> {
    let n = norm3(a);
    if n > 1e-12 {
        Some([a[0] / n, a[1] / n, a[2] / n])
    } else {
        None
    }
}

/// Row-major right-handed 3×3 matrix `R` (`det = +1`) where row 0 = `right_enu`,
/// row 1 = `down_enu` (`-up_enu`), row 2 = `forward_enu`.
type Mat3 = [[f64; 3]; 3];

#[inline]
fn mat3_mul_vec(m: Mat3, v: [f64; 3]) -> [f64; 3] {
    [dot3(m[0], v), dot3(m[1], v), dot3(m[2], v)]
}

#[inline]
fn mat3_mul(a: Mat3, b: Mat3) -> Mat3 {
    let mut out = [[0.0; 3]; 3];
    for r in 0..3 {
        for c in 0..3 {
            out[r][c] = a[r][0] * b[0][c] + a[r][1] * b[1][c] + a[r][2] * b[2][c];
        }
    }
    out
}

#[inline]
fn mat3_transpose(a: Mat3) -> Mat3 {
    [
        [a[0][0], a[1][0], a[2][0]],
        [a[0][1], a[1][1], a[2][1]],
        [a[0][2], a[1][2], a[2][2]],
    ]
}

/// Rodrigues exponential map `exp([w]×)` for small or arbitrary axis-angle vector `w`.
fn rodrigues(w: [f64; 3]) -> Mat3 {
    let theta = norm3(w);
    if theta < 1e-12 {
        return [
            [1.0, -w[2], w[1]],
            [w[2], 1.0, -w[0]],
            [-w[1], w[0], 1.0],
        ];
    }
    let kx = w[0] / theta;
    let ky = w[1] / theta;
    let kz = w[2] / theta;
    let c = theta.cos();
    let s = theta.sin();
    let t = 1.0 - c;
    [
        [t * kx * kx + c, t * kx * ky - s * kz, t * kx * kz + s * ky],
        [t * kx * ky + s * kz, t * ky * ky + c, t * ky * kz - s * kx],
        [t * kx * kz - s * ky, t * ky * kz + s * kx, t * kz * kz + c],
    ]
}

/// Re-orthonormalize a 3×3 rotation matrix (Gram-Schmidt preserving right-handedness).
fn orthonormalize(r: Mat3) -> Mat3 {
    let r0 = normalize3(r[0]).unwrap_or([1.0, 0.0, 0.0]);
    let r1_raw = sub3(r[1], scale3(r0, dot3(r[1], r0)));
    let r1 = normalize3(r1_raw).unwrap_or([0.0, 1.0, 0.0]);
    let r2 = cross3(r0, r1);
    [r0, r1, r2]
}

/// Project world point `p_enu` through camera `(r_w2c, eye, focal, cx, cy)`.
#[inline]
pub fn project_point_enu(
    r_w2c: Mat3,
    eye: [f64; 3],
    focal_px: f64,
    cx: f64,
    cy: f64,
    p_enu: [f64; 3],
) -> Option<(f64, f64)> {
    let rel = sub3(p_enu, eye);
    let cam = mat3_mul_vec(r_w2c, rel);
    if cam[2] <= 1e-4 {
        return None;
    }
    let u = cx + focal_px * (cam[0] / cam[2]);
    let v = cy + focal_px * (cam[1] / cam[2]);
    Some((u, v))
}

/// Build right-handed `r_w2c` (`[right; down; forward]`, `det = +1`) from compass `yaw_deg`,
/// `pitch_deg` (+up/-down), and `roll_deg`.
pub fn rotation_from_yaw_pitch_roll(yaw_deg: f64, pitch_deg: f64, roll_deg: f64) -> Mat3 {
    let yaw = yaw_deg.to_radians();
    let pitch = pitch_deg.to_radians();
    let roll = roll_deg.to_radians();

    let fwd = [
        yaw.sin() * pitch.cos(),
        yaw.cos() * pitch.cos(),
        pitch.sin(),
    ];
    let world_up = [0.0, 0.0, 1.0];
    let right0 = normalize3(cross3(fwd, world_up)).unwrap_or([1.0, 0.0, 0.0]);
    let up0 = cross3(right0, fwd);

    // Apply roll around optical forward axis
    let right = add3(scale3(right0, roll.cos()), scale3(up0, roll.sin()));
    let up = sub3(scale3(up0, roll.cos()), scale3(right0, roll.sin()));
    let down = [-up[0], -up[1], -up[2]];
    [right, down, fwd]
}

// ---------------------------------------------------------------------------
// Quartic polynomial real-root solver (Ferrari + Newton-Raphson polish)
// ---------------------------------------------------------------------------

fn solve_cubic_one_real(a: f64, b: f64, c: f64) -> f64 {
    // Solve x^3 + a x^2 + b x + c = 0, returning one real root.
    let p = b - a * a / 3.0;
    let q = (2.0 * a * a * a) / 27.0 - (a * b) / 3.0 + c;
    let disc = (q * 0.5) * (q * 0.5) + (p / 3.0) * (p / 3.0) * (p / 3.0);
    let y = if disc >= 0.0 {
        let s = disc.sqrt();
        (-q * 0.5 + s).cbrt() + (-q * 0.5 - s).cbrt()
    } else {
        let r = (-p / 3.0).max(0.0).sqrt();
        let cos_phi = (-q * 0.5 / (r * r * r)).clamp(-1.0, 1.0);
        2.0 * r * (cos_phi.acos() / 3.0).cos()
    };
    y - a / 3.0
}

fn solve_quartic_real_positive(coeffs: [f64; 5]) -> Vec<f64> {
    let [a4, a3, a2, a1, a0] = coeffs;
    if a4.abs() < 1e-14 {
        return Vec::new();
    }
    let b = a3 / a4;
    let c = a2 / a4;
    let d = a1 / a4;
    let e = a0 / a4;

    // Depressed quartic: y^4 + p y^2 + q y + r = 0, where x = y - b/4
    let b2 = b * b;
    let p = c - 0.375 * b2;
    let q = 0.125 * b2 * b - 0.5 * b * c + d;
    let r = -0.011_718_75 * b2 * b2 + 0.0625 * b2 * c - 0.25 * b * d + e;

    let mut raw_roots = Vec::with_capacity(4);
    if q.abs() < 1e-12 {
        // Biquadratic y^4 + p y^2 + r = 0
        let disc = p * p - 4.0 * r;
        if disc >= 0.0 {
            let sd = disc.sqrt();
            for z in [(-p + sd) * 0.5, (-p - sd) * 0.5] {
                if z >= 0.0 {
                    let sy = z.sqrt();
                    raw_roots.push(sy - 0.25 * b);
                    raw_roots.push(-sy - 0.25 * b);
                }
            }
        }
    } else {
        // Resolvent cubic: m^3 + 2p m^2 + (p^2 - 4r) m - q^2 = 0 (solving for m = 2u > 0)
        // Wait: standard Ferrari uses (y^2 + p/2 + u)^2 = 2u y^2 - q y + (u^2 + p u + p^2/4 - r)
        // Setting discriminant of RHS = 0: 8 u^3 + 8 p u^2 + (2 p^2 - 8 r) u - q^2 = 0
        // Dividing by 8: u^3 + p u^2 + (p^2/4 - r) u - q^2/8 = 0.
        // We need a real root u with 2u > 0 (guaranteed since constant term -q^2/8 < 0!).
        let u = solve_cubic_one_real(p, 0.25 * p * p - r, -0.125 * q * q);
        if 2.0 * u > 1e-14 {
            let s = (2.0 * u).sqrt();
            let half_p_plus_u = 0.5 * p + u;
            // Two quadratics: y^2 ± s y + (half_p_plus_u ∓ q / (2s)) = 0
            let t1 = half_p_plus_u - q / (2.0 * s);
            let t2 = half_p_plus_u + q / (2.0 * s);

            let d1 = s * s - 4.0 * t1;
            if d1 >= -1e-10 {
                let sd = d1.max(0.0).sqrt();
                raw_roots.push((-s + sd) * 0.5 - 0.25 * b);
                raw_roots.push((-s - sd) * 0.5 - 0.25 * b);
            }
            let d2 = s * s - 4.0 * t2;
            if d2 >= -1e-10 {
                let sd = d2.max(0.0).sqrt();
                raw_roots.push((s + sd) * 0.5 - 0.25 * b);
                raw_roots.push((s - sd) * 0.5 - 0.25 * b);
            }
        }
    }

    // Polish positive real roots with Newton-Raphson on original quartic
    let mut out = Vec::with_capacity(4);
    for mut x in raw_roots {
        for _ in 0..6 {
            let fx = (((a4 * x + a3) * x + a2) * x + a1) * x + a0;
            let dfx = ((4.0 * a4 * x + 3.0 * a3) * x + 2.0 * a2) * x + a1;
            if dfx.abs() < 1e-15 {
                break;
            }
            x -= fx / dfx;
        }
        if x.is_finite() && x > 1e-9 && !out.iter().any(|&prev: &f64| (prev - x).abs() < 1e-6) {
            out.push(x);
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Minimal Grunert P3P Solver (up to 4 poses from 3 correspondences)
// ---------------------------------------------------------------------------

fn align_three_points(p: [[f64; 3]; 3], q: [[f64; 3]; 3]) -> Option<(Mat3, [f64; 3])> {
    // Build right-handed orthonormal bases from world points p and camera points q.
    let e1 = normalize3(sub3(p[1], p[0]))?;
    let e3 = normalize3(cross3(e1, sub3(p[2], p[0])))?;
    let e2 = cross3(e3, e1);

    let g1 = normalize3(sub3(q[1], q[0]))?;
    let g3 = normalize3(cross3(g1, sub3(q[2], q[0])))?;
    let g2 = cross3(g3, g1);

    // R = [g1 g2 g3] * [e1 e2 e3]^T  (columns are g_k and e_k)
    let g_cols: Mat3 = [
        [g1[0], g2[0], g3[0]],
        [g1[1], g2[1], g3[1]],
        [g1[2], g2[2], g3[2]],
    ];
    let e_rows: Mat3 = [e1, e2, e3];
    let r = mat3_mul(g_cols, e_rows);

    // q_i = R * (p_i - eye)  =>  eye = p_0 - R^T * q_0
    let rt_q0 = mat3_mul_vec(mat3_transpose(r), q[0]);
    let eye = sub3(p[0], rt_q0);
    Some((r, eye))
}

/// Solve Grunert's P3P problem for 3 correspondences at fixed focal length `focal_px`.
/// Returns up to 4 candidate `(r_w2c, eye_enu)` poses.
fn solve_p3p_grunert(
    pts: [Correspondence2D3D; 3],
    focal_px: f64,
    cx: f64,
    cy: f64,
) -> Vec<(Mat3, [f64; 3])> {
    let mut f = [[0.0; 3]; 3];
    for i in 0..3 {
        let Some(ray) = normalize3([
            (pts[i].pixel_x - cx) / focal_px,
            (pts[i].pixel_y - cy) / focal_px,
            1.0,
        ]) else {
            return Vec::new();
        };
        f[i] = ray;
    }

    let p = [pts[0].world_enu, pts[1].world_enu, pts[2].world_enu];
    let a = norm3(sub3(p[1], p[2]));
    let b = norm3(sub3(p[0], p[2]));
    let c = norm3(sub3(p[0], p[1]));
    if a < 1e-4 || b < 1e-4 || c < 1e-4 {
        return Vec::new();
    }

    let ca = dot3(f[1], f[2]);
    let cb = dot3(f[0], f[2]);
    let cg = dot3(f[0], f[1]);

    let a2 = a * a;
    let b2 = b * b;
    let c2 = c * c;
    let k1 = (a2 - c2) / b2;
    let k2 = (a2 + c2) / b2;
    let a2_b2 = a2 / b2;
    let c2_b2 = c2 / b2;

    let poly_a4 = (k1 - 1.0) * (k1 - 1.0) - 4.0 * c2_b2 * ca * ca;
    let poly_a3 = 4.0
        * (k1 * (1.0 - k1) * cb - (1.0 - k2) * ca * cg + 2.0 * c2_b2 * ca * ca * cb);
    let poly_a2 = 2.0
        * (k1 * k1 - 1.0
            + 2.0 * k1 * k1 * cb * cb
            + 2.0 * ((b2 - c2) / b2) * ca * ca
            - 4.0 * k2 * ca * cb * cg
            + 2.0 * ((b2 - a2) / b2) * cg * cg);
    let poly_a1 = 4.0 * (-k1 * (1.0 + k1) * cb + 2.0 * a2_b2 * cg * cg * cb - (1.0 - k2) * ca * cg);
    let poly_a0 = (1.0 + k1) * (1.0 + k1) - 4.0 * a2_b2 * cg * cg;

    let roots = solve_quartic_real_positive([poly_a4, poly_a3, poly_a2, poly_a1, poly_a0]);
    let mut poses = Vec::with_capacity(roots.len());

    for v in roots {
        let denom = 2.0 * (cg - v * ca);
        if denom.abs() < 1e-12 {
            continue;
        }
        let u = ((-1.0 + k1) * v * v - 2.0 * k1 * cb * v + 1.0 + k1) / denom;
        if !u.is_finite() || u <= 1e-9 {
            continue;
        }
        let s1_denom = 1.0 + v * v - 2.0 * v * cb;
        if s1_denom <= 1e-12 {
            continue;
        }
        let s1 = (b2 / s1_denom).sqrt();
        let s2 = u * s1;
        let s3 = v * s1;
        let q = [scale3(f[0], s1), scale3(f[1], s2), scale3(f[2], s3)];
        if let Some(pose) = align_three_points(p, q) {
            poses.push(pose);
        }
    }

    poses
}

// ---------------------------------------------------------------------------
// Dense linear solver (N <= 7) for Levenberg–Marquardt
// ---------------------------------------------------------------------------

fn solve_linear_system<const N: usize>(mut a: [[f64; N]; N], mut b: [f64; N]) -> Option<[f64; N]> {
    for col in 0..N {
        let mut pivot = col;
        let mut max_val = a[col][col].abs();
        for (row, row_vals) in a.iter().enumerate().skip(col + 1) {
            let v = row_vals[col].abs();
            if v > max_val {
                max_val = v;
                pivot = row;
            }
        }
        if max_val < 1e-15 {
            return None;
        }
        if pivot != col {
            a.swap(col, pivot);
            b.swap(col, pivot);
        }
        let diag = a[col][col];
        for row in (col + 1)..N {
            let factor = a[row][col] / diag;
            a[row][col] = 0.0;
            for k in (col + 1)..N {
                a[row][k] -= factor * a[col][k];
            }
            b[row] -= factor * b[col];
        }
    }
    let mut x = [0.0; N];
    for i in (0..N).rev() {
        let mut sum = b[i];
        for k in (i + 1)..N {
            sum -= a[i][k] * x[k];
        }
        x[i] = sum / a[i][i];
    }
    Some(x)
}

/// Levenberg–Marquardt nonlinear refinement over `(eye[3], rot[3], optional log_focal)` using
/// Huber robust weighting (`delta = 4.0 px`).
#[allow(clippy::too_many_arguments)]
fn refine_pose_lm(
    corrs: &[Correspondence2D3D],
    inliers: &[usize],
    mut r: Mat3,
    mut eye: [f64; 3],
    mut focal_px: f64,
    cx: f64,
    cy: f64,
    refine_focal: bool,
    min_focal: f64,
    max_focal: f64,
) -> (Mat3, [f64; 3], f64) {
    let huber_delta = 4.0;
    let mut lambda = 1e-3;

    let cost_of = |r_cur: Mat3, eye_cur: [f64; 3], f_cur: f64| -> f64 {
        let mut total = 0.0;
        for &idx in inliers {
            let c = corrs[idx];
            let Some((u, v)) = project_point_enu(r_cur, eye_cur, f_cur, cx, cy, c.world_enu) else {
                return f64::INFINITY;
            };
            let du = u - c.pixel_x;
            let dv = v - c.pixel_y;
            let err = (du * du + dv * dv).sqrt();
            if err <= huber_delta {
                total += 0.5 * err * err;
            } else {
                total += huber_delta * (err - 0.5 * huber_delta);
            }
        }
        total
    };

    let mut cur_cost = cost_of(r, eye, focal_px);
    if !cur_cost.is_finite() {
        return (r, eye, focal_px);
    }

    for _ in 0..30 {
        let mut jtj = [[0.0f64; 7]; 7];
        let mut jtr = [0.0f64; 7];

        for &idx in inliers {
            let c = corrs[idx];
            let rel = sub3(c.world_enu, eye);
            let cam = mat3_mul_vec(r, rel);
            if cam[2] <= 1e-4 {
                continue;
            }
            let inv_z = 1.0 / cam[2];
            let x_n = cam[0] * inv_z;
            let y_n = cam[1] * inv_z;
            let ru = cx + focal_px * x_n - c.pixel_x;
            let rv = cy + focal_px * y_n - c.pixel_y;
            let err = (ru * ru + rv * rv).sqrt();
            let w = if err > huber_delta {
                huber_delta / err
            } else {
                1.0
            };

            // Analytical Jacobian of (u, v) w.r.t. camera-frame delta:
            //   d_u / d_cam = [f/z, 0, -f*x/z^2]
            //   d_v / d_cam = [0, f/z, -f*y/z^2]
            let du_dc = [focal_px * inv_z, 0.0, -focal_px * x_n * inv_z];
            let dv_dc = [0.0, focal_px * inv_z, -focal_px * y_n * inv_z];

            let mut ju = [0.0; 7];
            let mut jv = [0.0; 7];

            // Params 0..3: eye_enu (d_cam / d_eye_k = -R[:, k])
            for k in 0..3 {
                let dcam_dek = [-r[0][k], -r[1][k], -r[2][k]];
                ju[k] = dot3(du_dc, dcam_dek);
                jv[k] = dot3(dv_dc, dcam_dek);
            }

            // Params 3..6: omega (left perturbation on R: d_cam = omega × cam)
            // d_cam / d_wx = [0, -cz, cy]
            // d_cam / d_wy = [cz, 0, -cx]
            // d_cam / d_wz = [-cy, cx, 0]
            let dcam_dw = [
                [0.0, -cam[2], cam[1]],
                [cam[2], 0.0, -cam[0]],
                [-cam[1], cam[0], 0.0],
            ];
            for k in 0..3 {
                ju[3 + k] = dot3(du_dc, dcam_dw[k]);
                jv[3 + k] = dot3(dv_dc, dcam_dw[k]);
            }

            // Param 6: log(focal_px) => d_f / d(log_f) = f
            if refine_focal {
                ju[6] = focal_px * x_n;
                jv[6] = focal_px * y_n;
            }

            for i in 0..7 {
                jtr[i] += w * (ju[i] * ru + jv[i] * rv);
                for j in 0..7 {
                    jtj[i][j] += w * (ju[i] * ju[j] + jv[i] * jv[j]);
                }
            }
        }

        if !refine_focal {
            jtj[6][6] = 1.0;
            jtr[6] = 0.0;
        }
        for (i, row) in jtj.iter_mut().enumerate() {
            row[i] += lambda * row[i].max(1e-4);
        }
        let rhs = [
            -jtr[0], -jtr[1], -jtr[2], -jtr[3], -jtr[4], -jtr[5], -jtr[6],
        ];

        let Some(step) = solve_linear_system(jtj, rhs) else {
            lambda *= 10.0;
            if lambda > 1e8 {
                break;
            }
            continue;
        };

        let cand_eye = [eye[0] + step[0], eye[1] + step[1], eye[2] + step[2]];
        let cand_r = orthonormalize(mat3_mul(rodrigues([step[3], step[4], step[5]]), r));
        let cand_f = if refine_focal {
            (focal_px * step[6].clamp(-0.35, 0.35).exp()).clamp(min_focal, max_focal)
        } else {
            focal_px
        };

        let cand_cost = cost_of(cand_r, cand_eye, cand_f);
        if cand_cost < cur_cost {
            let rel_imp = (cur_cost - cand_cost) / cur_cost.max(1e-12);
            r = cand_r;
            eye = cand_eye;
            focal_px = cand_f;
            cur_cost = cand_cost;
            lambda = (lambda * 0.3).max(1e-7);
            if rel_imp < 1e-8 {
                break;
            }
        } else {
            lambda *= 5.0;
            if lambda > 1e8 {
                break;
            }
        }
    }

    (r, eye, focal_px)
}

// ---------------------------------------------------------------------------
// Deterministic xorshift64 PRNG (reproducible RANSAC, zero extra deps)
// ---------------------------------------------------------------------------

struct Rng64(u64);

impl Rng64 {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn gen_index(&mut self, upper: usize) -> usize {
        (self.next_u64() as usize) % upper
    }
}

/// Solve full 6-DoF camera pose `(lat, lon, alt_wgs84, yaw, pitch, roll, fov_y)` from
/// 2D–3D correspondences using Grunert P3P inside RANSAC + Levenberg–Marquardt Huber refinement.
pub fn solve_camera_pose_pnp(
    corrs: &[Correspondence2D3D],
    frame: &EnuFrame,
    opts: PnpOptions,
) -> Result<SolvedCameraPose, String> {
    if corrs.len() < 4 {
        return Err(format!(
            "pnp: need at least 4 2D-3D correspondences (got {})",
            corrs.len()
        ));
    }
    if opts.image_width <= 1.0 || opts.image_height <= 1.0 {
        return Err("pnp: invalid image dimensions".into());
    }

    let cx = opts.image_width * 0.5;
    let cy = opts.image_height * 0.5;
    let fov_to_focal = |fov_deg: f64| -> f64 {
        (opts.image_height * 0.5) / (fov_deg.to_radians() * 0.5).tan()
    };
    let min_focal = fov_to_focal(105.0);
    let max_focal = fov_to_focal(12.0);

    let candidate_fovs: Vec<f64> = match opts.fov_y_deg_hint {
        Some(f) => vec![f.clamp(15.0, 100.0)],
        None => vec![28.0, 38.0, 48.0, 60.0, 74.0],
    };

    let thresh_sq = opts.inlier_thresh_px * opts.inlier_thresh_px;
    let n = corrs.len();
    let mut rng = Rng64(0x9E37_79B9_7F4A_7C15 ^ (n as u64).wrapping_mul(0xBF58_476D_1CE4_E5B9));

    let mut best_inliers: Vec<usize> = Vec::new();
    let mut best_score = f64::INFINITY;
    let mut best_pose: Option<(Mat3, [f64; 3], f64)> = None;

    // For small correspondence sets (4..=12), enumerate combinations exhaustively for determinism!
    let exhaustive = n <= 12;

    for &fov_deg in &candidate_fovs {
        let focal = fov_to_focal(fov_deg);

        let mut eval_triple = |i0: usize, i1: usize, i2: usize| {
            let poses = solve_p3p_grunert([corrs[i0], corrs[i1], corrs[i2]], focal, cx, cy);
            for (r, eye) in poses {
                let mut inliers = Vec::new();
                let mut truncated_err = 0.0;
                for (idx, c) in corrs.iter().enumerate() {
                    if let Some((u, v)) = project_point_enu(r, eye, focal, cx, cy, c.world_enu) {
                        let d2 = (u - c.pixel_x).powi(2) + (v - c.pixel_y).powi(2);
                        if d2 <= thresh_sq {
                            inliers.push(idx);
                            truncated_err += d2;
                        } else {
                            truncated_err += thresh_sq;
                        }
                    } else {
                        truncated_err += thresh_sq;
                    }
                }
                if inliers.len() > best_inliers.len()
                    || (inliers.len() == best_inliers.len() && truncated_err < best_score)
                {
                    best_inliers = inliers;
                    best_score = truncated_err;
                    best_pose = Some((r, eye, focal));
                }
            }
        };

        if exhaustive {
            for i0 in 0..n {
                for i1 in (i0 + 1)..n {
                    for i2 in (i1 + 1)..n {
                        eval_triple(i0, i1, i2);
                    }
                }
            }
        } else {
            for _ in 0..opts.max_ransac_iters {
                let i0 = rng.gen_index(n);
                let mut i1 = rng.gen_index(n);
                while i1 == i0 {
                    i1 = rng.gen_index(n);
                }
                let mut i2 = rng.gen_index(n);
                while i2 == i0 || i2 == i1 {
                    i2 = rng.gen_index(n);
                }
                eval_triple(i0, i1, i2);
            }
        }
    }

    let (init_r, init_eye, init_f) = best_pose.ok_or_else(|| {
        "pnp: RANSAC failed to find a geometrically consistent camera pose".to_string()
    })?;
    if best_inliers.len() < 3 {
        return Err("pnp: fewer than 3 inliers found".into());
    }

    // Nonlinear LM refinement over inliers, followed by 1 inlier-recollection + final polish
    let (mut r, mut eye, mut focal) = refine_pose_lm(
        corrs,
        &best_inliers,
        init_r,
        init_eye,
        init_f,
        cx,
        cy,
        opts.refine_focal && best_inliers.len() >= 5,
        min_focal,
        max_focal,
    );

    let mut final_inliers = Vec::new();
    for (idx, c) in corrs.iter().enumerate() {
        if let Some((u, v)) = project_point_enu(r, eye, focal, cx, cy, c.world_enu) {
            let d2 = (u - c.pixel_x).powi(2) + (v - c.pixel_y).powi(2);
            if d2 <= thresh_sq {
                final_inliers.push(idx);
            }
        }
    }
    if final_inliers.len() > best_inliers.len() {
        (r, eye, focal) = refine_pose_lm(
            corrs,
            &final_inliers,
            r,
            eye,
            focal,
            cx,
            cy,
            opts.refine_focal && final_inliers.len() >= 5,
            min_focal,
            max_focal,
        );
    } else if final_inliers.len() < 3 {
        final_inliers = best_inliers;
    }

    let mut sum_sq = 0.0;
    for &idx in &final_inliers {
        let c = corrs[idx];
        if let Some((u, v)) = project_point_enu(r, eye, focal, cx, cy, c.world_enu) {
            sum_sq += (u - c.pixel_x).powi(2) + (v - c.pixel_y).powi(2);
        }
    }
    let rmse = (sum_sq / final_inliers.len().max(1) as f64).sqrt();

    let right = r[0];
    let up = [-r[1][0], -r[1][1], -r[1][2]];
    let fwd = r[2];
    let mut yaw_deg = fwd[0].atan2(fwd[1]).to_degrees();
    if yaw_deg < 0.0 {
        yaw_deg += 360.0;
    }
    let pitch_deg = fwd[2].clamp(-1.0, 1.0).asin().to_degrees();
    let roll_deg = right[2].atan2(up[2]).to_degrees();
    let fov_y_deg = (2.0 * (opts.image_height * 0.5 / focal).atan()).to_degrees();
    let (lat, lon, alt_wgs84_m) = frame.enu_to_lla(eye);

    Ok(SolvedCameraPose {
        eye_enu: eye,
        forward_enu: fwd,
        right_enu: right,
        up_enu: up,
        lat,
        lon,
        alt_wgs84_m,
        yaw_deg,
        pitch_deg,
        roll_deg,
        fov_y_deg,
        focal_px: focal,
        inlier_count: final_inliers.len(),
        total_correspondences: corrs.len(),
        reproj_rmse_px: rmse,
        inlier_indices: final_inliers,
    })
}

// ---------------------------------------------------------------------------
// Zero-dependency architectural keypoint matcher + World-XYZ 2D-to-3D lifter
// ---------------------------------------------------------------------------

struct Keypoint {
    x: usize,
    y: usize,
    /// Zero-mean, unit-norm 9×9 multi-stride patch descriptor (81 dims, invariant to exposure/contrast).
    desc: [f32; 81],
}

fn rgba_to_luma(rgba: &[u8], w: usize, h: usize) -> Vec<f32> {
    let mut gray = vec![0.0f32; w * h];
    for (i, dst) in gray.iter_mut().enumerate() {
        let o = i * 4;
        if o + 2 < rgba.len() {
            *dst = 0.299 * rgba[o] as f32 + 0.587 * rgba[o + 1] as f32 + 0.114 * rgba[o + 2] as f32;
        }
    }
    gray
}

fn box_blur_3x3(src: &[f32], w: usize, h: usize) -> Vec<f32> {
    let mut dst = src.to_vec();
    if w < 3 || h < 3 {
        return dst;
    }
    for y in 1..(h - 1) {
        for x in 1..(w - 1) {
            let mut s = 0.0f32;
            for dy in -1isize..=1 {
                let row = (y as isize + dy) as usize * w;
                s += src[row + x - 1] + src[row + x] + src[row + x + 1];
            }
            dst[y * w + x] = s / 9.0;
        }
    }
    dst
}

/// Extract spatially distributed Shi-Tomasi / Harris architectural corners with exposure-invariant
/// ZNCC patch descriptors (stride 2 over a 17×17 neighborhood = 9×9 samples).
fn extract_keypoints(
    gray: &[f32],
    w: usize,
    h: usize,
    valid_mask: Option<&[bool]>,
    max_points: usize,
) -> Vec<Keypoint> {
    if w < 24 || h < 24 {
        return Vec::new();
    }
    let smooth = box_blur_3x3(gray, w, h);
    let mut ix = vec![0.0f32; w * h];
    let mut iy = vec![0.0f32; w * h];
    for y in 1..(h - 1) {
        for x in 1..(w - 1) {
            ix[y * w + x] = 0.5 * (smooth[y * w + x + 1] - smooth[y * w + x - 1]);
            iy[y * w + x] = 0.5 * (smooth[(y + 1) * w + x] - smooth[(y - 1) * w + x]);
        }
    }

    let margin = 10usize;
    let mut resp = vec![0.0f32; w * h];
    for y in margin..(h - margin) {
        for x in margin..(w - margin) {
            if let Some(mask) = valid_mask
                && !mask[y * w + x]
            {
                continue;
            }
            let mut sxx = 0.0f32;
            let mut syy = 0.0f32;
            let mut sxy = 0.0f32;
            for dy in -2isize..=2 {
                let row = (y as isize + dy) as usize * w;
                for dx in -2isize..=2 {
                    let idx = row + (x as isize + dx) as usize;
                    let gx = ix[idx];
                    let gy = iy[idx];
                    sxx += gx * gx;
                    syy += gy * gy;
                    sxy += gx * gy;
                }
            }
            let det = sxx * syy - sxy * sxy;
            let tr = sxx + syy;
            let r = det - 0.04 * tr * tr;
            if r > 250.0 {
                resp[y * w + x] = r;
            }
        }
    }

    // Non-maximum suppression in 5×5 window
    let mut candidates: Vec<(usize, usize, f32)> = Vec::new();
    for y in (margin + 2)..(h - margin - 2) {
        for x in (margin + 2)..(w - margin - 2) {
            let v = resp[y * w + x];
            if v <= 0.0 {
                continue;
            }
            let mut is_max = true;
            'nms: for dy in -2isize..=2 {
                let row = (y as isize + dy) as usize * w;
                for dx in -2isize..=2 {
                    if dx == 0 && dy == 0 {
                        continue;
                    }
                    if resp[row + (x as isize + dx) as usize] > v {
                        is_max = false;
                        break 'nms;
                    }
                }
            }
            if is_max {
                candidates.push((x, y, v));
            }
        }
    }

    // Sort strongest first and enforce spatial grid distribution so points span the whole skyline
    candidates.sort_by(|a, b| b.2.total_cmp(&a.2));
    let cell = 14usize;
    let gw = w.div_ceil(cell);
    let gh = h.div_ceil(cell);
    let mut cell_count = vec![0u8; gw * gh];
    let mut kps = Vec::with_capacity(max_points);

    for (x, y, _score) in candidates {
        if kps.len() >= max_points {
            break;
        }
        let cid = (y / cell) * gw + (x / cell);
        if cell_count[cid] >= 2 {
            continue;
        }
        // Build 9×9 patch descriptor with stride 2 (17×17 footprint)
        let mut desc = [0.0f32; 81];
        let mut mean = 0.0f32;
        let mut di = 0usize;
        for py in -4isize..=4 {
            let sy = (y as isize + py * 2) as usize * w;
            for px in -4isize..=4 {
                let val = smooth[sy + (x as isize + px * 2) as usize];
                desc[di] = val;
                mean += val;
                di += 1;
            }
        }
        mean /= 81.0;
        let mut norm_sq = 0.0f32;
        for d in &mut desc {
            *d -= mean;
            norm_sq += *d * *d;
        }
        let norm = norm_sq.sqrt();
        if norm < 25.0 {
            continue;
        }
        let inv = 1.0 / norm;
        for d in &mut desc {
            *d *= inv;
        }
        cell_count[cid] += 1;
        kps.push(Keypoint { x, y, desc });
    }

    kps
}

/// Match architectural keypoints between a query image (`query_rgba`) and a Metal Flyover G-buffer
/// render (`render_rgba` + `render_world_xyz` packed `f32x4` `[E, N, U, valid]`), lift matches
/// to exact 3D ENU points, and solve 6-DoF camera pose via RANSAC PnP + LM refinement.
#[allow(clippy::too_many_arguments)]
pub fn match_and_solve_pnp(
    query_rgba: &[u8],
    q_w: usize,
    q_h: usize,
    render_rgba: &[u8],
    render_world_xyz_f32: &[f32],
    r_w: usize,
    r_h: usize,
    frame: &EnuFrame,
    opts: PnpOptions,
) -> Result<SolvedCameraPose, String> {
    if render_world_xyz_f32.len() < r_w * r_h * 4 {
        return Err("match_pnp: world_xyz buffer smaller than render dimensions".into());
    }
    let q_gray = rgba_to_luma(query_rgba, q_w, q_h);
    let r_gray = rgba_to_luma(render_rgba, r_w, r_h);

    let r_valid: Vec<bool> = (0..(r_w * r_h))
        .map(|i| {
            let w_flag = render_world_xyz_f32[i * 4 + 3];
            let ex = render_world_xyz_f32[i * 4];
            let ey = render_world_xyz_f32[i * 4 + 1];
            let ez = render_world_xyz_f32[i * 4 + 2];
            w_flag > 0.5 && ex.is_finite() && ey.is_finite() && ez.is_finite()
        })
        .collect();

    let q_kps = extract_keypoints(&q_gray, q_w, q_h, None, 420);
    let r_kps = extract_keypoints(&r_gray, r_w, r_h, Some(&r_valid), 420);
    if q_kps.len() < 4 || r_kps.len() < 4 {
        return Err(format!(
            "match_pnp: too few architectural keypoints (query={}, render={})",
            q_kps.len(),
            r_kps.len()
        ));
    }

    // Mutual nearest-neighbor ZNCC matching with ratio test
    let mut best_r_for_q = vec![(usize::MAX, -1.0f32, -1.0f32); q_kps.len()];
    let mut best_q_for_r = vec![(usize::MAX, -1.0f32); r_kps.len()];

    for (qi, qk) in q_kps.iter().enumerate() {
        let mut top1 = -1.0f32;
        let mut top2 = -1.0f32;
        let mut top_idx = usize::MAX;
        for (ri, rk) in r_kps.iter().enumerate() {
            let mut dot = 0.0f32;
            for k in 0..81 {
                dot += qk.desc[k] * rk.desc[k];
            }
            if dot > top1 {
                top2 = top1;
                top1 = dot;
                top_idx = ri;
            } else if dot > top2 {
                top2 = dot;
            }
            if dot > best_q_for_r[ri].1 {
                best_q_for_r[ri] = (qi, dot);
            }
        }
        best_r_for_q[qi] = (top_idx, top1, top2);
    }

    let mut corrs = Vec::new();
    for (qi, &(ri, s1, s2)) in best_r_for_q.iter().enumerate() {
        if ri == usize::MAX || s1 < 0.62 {
            continue;
        }
        if best_q_for_r[ri].0 != qi {
            continue;
        }
        // Lowe-style margin on ZNCC similarity
        if s1 - s2 < 0.03 && s1 < 0.88 {
            continue;
        }
        let qk = &q_kps[qi];
        let rk = &r_kps[ri];
        let off = (rk.y * r_w + rk.x) * 4;
        let world_enu = [
            render_world_xyz_f32[off] as f64,
            render_world_xyz_f32[off + 1] as f64,
            render_world_xyz_f32[off + 2] as f64,
        ];
        // Scale query pixel coordinates to opts.image_width / image_height if downscaled
        let sx = opts.image_width / (q_w as f64);
        let sy = opts.image_height / (q_h as f64);
        corrs.push(Correspondence2D3D {
            pixel_x: qk.x as f64 * sx,
            pixel_y: qk.y as f64 * sy,
            world_enu,
        });
    }

    if corrs.len() < 4 {
        return Err(format!(
            "match_pnp: only {} mutual visual matches found (need >= 4)",
            corrs.len()
        ));
    }

    solve_camera_pose_pnp(&corrs, frame, opts)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovers_high_rise_nyc_apartment_pose_with_outliers_and_unknown_fov() {
        // Synthetic 30th-floor Manhattan apartment camera (~110 m up, looking NW at 43° FOV)
        let frame = EnuFrame::from_lla(40.7484, -73.9857, 15.0);
        let true_eye = [180.0, -210.0, 112.0];
        let true_yaw = 318.0; // NW toward Empire State
        let true_pitch = -8.5; // slightly looking down
        let true_roll = 1.4;
        let true_fov = 43.0;
        let w = 1440.0;
        let h = 900.0;
        let true_f = (h * 0.5) / (true_fov * 0.5_f64.to_radians()).tan();
        let true_r = rotation_from_yaw_pitch_roll(true_yaw, true_pitch, true_roll);

        // Generate 40 realistic building landmark vertices spread in 3D + 15 gross outliers (27% outliers)
        let mut rng = Rng64(0x1234_5678_9ABC_DEF0);
        let mut corrs = Vec::new();
        for i in 0..55 {
            let e = -120.0 + ((i * 37) % 240) as f64;
            let n = -80.0 + ((i * 53) % 220) as f64;
            let u = 10.0 + ((i * 29) % 290) as f64;
            let p = [e, n, u];
            if let Some((u_px, v_px)) = project_point_enu(true_r, true_eye, true_f, w * 0.5, h * 0.5, p)
                && u_px > 20.0
                && u_px < w - 20.0
                && v_px > 20.0
                && v_px < h - 20.0
            {
                if i < 40 {
                    // Add sub-pixel noise (±0.5 px)
                    let jx = ((rng.next_u64() % 1000) as f64 / 1000.0 - 0.5) * 1.0;
                    let jy = ((rng.next_u64() % 1000) as f64 / 1000.0 - 0.5) * 1.0;
                    corrs.push(Correspondence2D3D {
                        pixel_x: u_px + jx,
                        pixel_y: v_px + jy,
                        world_enu: p,
                    });
                } else {
                    // Gross outlier mismatch!
                    corrs.push(Correspondence2D3D {
                        pixel_x: (rng.next_u64() % 1400) as f64,
                        pixel_y: (rng.next_u64() % 880) as f64,
                        world_enu: p,
                    });
                }
            }
        }
        assert!(corrs.len() >= 25, "expected enough visible synthetic points");

        let solved = solve_camera_pose_pnp(
            &corrs,
            &frame,
            PnpOptions {
                image_width: w,
                image_height: h,
                fov_y_deg_hint: None, // UNKNOWN focal length!
                refine_focal: true,
                inlier_thresh_px: 6.0,
                max_ransac_iters: 1500,
            },
        )
        .expect("solve pnp");

        let pos_err = norm3(sub3(solved.eye_enu, true_eye));
        assert!(
            pos_err < 1.5,
            "expected < 1.5m position error (got {pos_err:.3}m, solved={:?})",
            solved.eye_enu
        );
        assert!(
            (solved.yaw_deg - true_yaw).abs() < 0.3,
            "yaw err too big: {} vs {true_yaw}",
            solved.yaw_deg
        );
        assert!(
            (solved.pitch_deg - true_pitch).abs() < 0.3,
            "pitch err too big: {} vs {true_pitch}",
            solved.pitch_deg
        );
        assert!(
            (solved.roll_deg - true_roll).abs() < 0.3,
            "roll err too big: {} vs {true_roll}",
            solved.roll_deg
        );
        assert!(
            (solved.fov_y_deg - true_fov).abs() < 0.6,
            "fov err too big: {} vs {true_fov}",
            solved.fov_y_deg
        );
        assert!(solved.reproj_rmse_px < 1.0, "rmse={}", solved.reproj_rmse_px);
    }

    #[test]
    fn recovers_exact_pose_from_minimal_4_manual_points() {
        let frame = EnuFrame::from_lla(51.48395, -0.12772, 46.0);
        let true_eye = [-95.0, -140.0, 65.0];
        let true_r = rotation_from_yaw_pitch_roll(35.0, -12.0, 0.0);
        let w = 1280.0;
        let h = 720.0;
        let f = (h * 0.5) / (48.0_f64.to_radians() * 0.5).tan();

        let pts = [
            [-15.0, 40.0, 12.0],
            [45.0, 80.0, 155.0],
            [-60.0, 90.0, 95.0],
            [10.0, -10.0, 45.0],
        ];
        let corrs: Vec<_> = pts
            .iter()
            .map(|&p| {
                let (u, v) = project_point_enu(true_r, true_eye, f, w * 0.5, h * 0.5, p).unwrap();
                Correspondence2D3D {
                    pixel_x: u,
                    pixel_y: v,
                    world_enu: p,
                }
            })
            .collect();

        let solved = solve_camera_pose_pnp(
            &corrs,
            &frame,
            PnpOptions {
                image_width: w,
                image_height: h,
                fov_y_deg_hint: Some(48.0),
                refine_focal: false,
                inlier_thresh_px: 4.0,
                max_ransac_iters: 200,
            },
        )
        .expect("4-point solve");

        assert!(norm3(sub3(solved.eye_enu, true_eye)) < 1e-4);
        assert!(solved.reproj_rmse_px < 1e-4);
    }
}
