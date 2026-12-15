//! Full Apple Look Around (`MCP4`) 3D depth mesh decoder:
//! - 14-chapter `MCP4` container (`kind=5` `la_data`, `kind=1` 6 per-face `CHNK` meshes)
//! - Per-chapter decompression (Raw, zlib, macOS `libcompression` LZMA / LZFSE)
//! - Rossignac Spirale Reversi Edgebreaker connectivity (`MC_CHUNK_EB_CONNECTIVITY`, type 4)
//! - Per-triangle material IDs (`MC_CHUNK_EB_FACE_ATTRIBUTES`, type 5)
//! - Parallelogram-predicted camera-ray vertices (`MC_CHUNK_EB_VERTICES_CAM`, type 9)
//! - Analytical spherical/pinhole/orthographic unprojection → WGS-84 ECEF → local ENU meters
//! - Wavefront `.obj` and `.ply` (3DGS / MeshLab / Blender ready) writers

use flate2::read::ZlibDecoder;
use std::io::Read;
use std::path::Path;

use crate::munin::{FaceCalibration, Mcp4Pose, ecef_to_lla};

/// A single cubemap face's decoded 3D triangle mesh in local East-North-Up meters
/// relative to the panorama's `la_data` WGS-84 origin.
#[derive(Debug, Clone)]
pub struct Mcp4FaceMesh {
    pub face_id: u32,
    /// Row-major 4×4 local-to-ECEF rigid matrix from `MC_CHUNK_MESH`.
    pub mat4_local_to_ecef: [f64; 16],
    /// Metric 3D vertices `[east, north, up]` in meters relative to `Mcp4Mesh::origin_ecef`.
    pub vertices_enu: Vec<[f32; 3]>,
    /// 0-based triangle vertex indices within this face (`[i0, i1, i2]`).
    pub triangles: Vec<[u32; 3]>,
    /// Optional per-triangle material/surface attribute IDs (`chunk_type == 5`).
    pub material_ids: Vec<i32>,
}

/// Complete decoded 6-face `MCP4` 3D depth scene for a Look Around panorama.
#[derive(Debug, Clone)]
pub struct Mcp4Mesh {
    pub pose: Mcp4Pose,
    pub origin_ecef: [f64; 3],
    pub faces: Vec<Mcp4FaceMesh>,
}

impl Mcp4Mesh {
    pub fn total_vertices(&self) -> usize {
        self.faces.iter().map(|f| f.vertices_enu.len()).sum()
    }

    pub fn total_triangles(&self) -> usize {
        self.faces.iter().map(|f| f.triangles.len()).sum()
    }

    /// Flatten all faces into contiguous GPU/FFI-ready arrays:
    /// - `positions_enu`: `[e0, n0, u0, e1, n1, u1, ...]` (`3 * V` floats)
    /// - `indices`: `[a0, b0, c0, ...]` (`3 * T` u32s)
    /// - `vertex_face_ids`: face index `0..5` for each vertex (`V` u32s)
    pub fn flattened_enu(&self) -> (Vec<f32>, Vec<u32>, Vec<u32>) {
        let total_v = self.total_vertices();
        let total_t = self.total_triangles();
        let mut positions = Vec::with_capacity(total_v * 3);
        let mut indices = Vec::with_capacity(total_t * 3);
        let mut face_ids = Vec::with_capacity(total_v);
        let mut base = 0u32;
        for f in &self.faces {
            for v in &f.vertices_enu {
                positions.extend_from_slice(v);
                face_ids.push(f.face_id);
            }
            for tri in &f.triangles {
                indices.push(base + tri[0]);
                indices.push(base + tri[1]);
                indices.push(base + tri[2]);
            }
            base += f.vertices_enu.len() as u32;
        }
        (positions, indices, face_ids)
    }

    /// Write the full 6-face metric ENU triangle mesh as a Wavefront `.obj` file.
    pub fn write_obj(&self, path: &Path) -> Result<(), String> {
        use std::fmt::Write;
        let mut s = String::with_capacity(self.total_vertices() * 32 + self.total_triangles() * 24);
        let _ = writeln!(
            s,
            "# Apple Look Around MCP4 3D Depth Mesh (local ENU meters)"
        );
        let _ = writeln!(
            s,
            "# panoId={} lat={:.7} lon={:.7} alt={:.2}m verts={} tris={}",
            self.pose.pano_id,
            self.pose.lat,
            self.pose.lon,
            self.pose.alt,
            self.total_vertices(),
            self.total_triangles()
        );
        let mut v_offset = 1usize;
        for face in &self.faces {
            let _ = writeln!(s, "g face_{}", face.face_id);
            for v in &face.vertices_enu {
                let _ = writeln!(s, "v {:.4} {:.4} {:.4}", v[0], v[1], v[2]);
            }
            for t in &face.triangles {
                let _ = writeln!(
                    s,
                    "f {} {} {}",
                    v_offset + t[0] as usize,
                    v_offset + t[1] as usize,
                    v_offset + t[2] as usize
                );
            }
            v_offset += face.vertices_enu.len();
        }
        std::fs::write(path, s).map_err(|e| format!("write obj {}: {e}", path.display()))
    }

    /// Write the full 6-face metric ENU mesh (plus optional per-vertex RGB colors) as an ASCII
    /// `.ply` file suitable for 3D Gaussian Splatting initialization, CloudCompare, or Blender.
    pub fn write_ply(&self, path: &Path, vertex_colors: Option<&[[u8; 3]]>) -> Result<(), String> {
        use std::fmt::Write;
        let (positions, indices, _face_ids) = self.flattened_enu();
        let n_verts = positions.len() / 3;
        let n_tris = indices.len() / 3;
        let has_colors = vertex_colors.is_some_and(|c| c.len() == n_verts);

        let mut s = String::with_capacity(n_verts * 40 + n_tris * 24 + 512);
        let _ = writeln!(s, "ply");
        let _ = writeln!(s, "format ascii 1.0");
        let _ = writeln!(
            s,
            "comment Apple Look Around MCP4 ENU meters panoId={} lat={:.7} lon={:.7} alt={:.2}",
            self.pose.pano_id, self.pose.lat, self.pose.lon, self.pose.alt
        );
        let _ = writeln!(s, "element vertex {n_verts}");
        let _ = writeln!(s, "property float x");
        let _ = writeln!(s, "property float y");
        let _ = writeln!(s, "property float z");
        if has_colors {
            let _ = writeln!(s, "property uchar red");
            let _ = writeln!(s, "property uchar green");
            let _ = writeln!(s, "property uchar blue");
        }
        let _ = writeln!(s, "element face {n_tris}");
        let _ = writeln!(s, "property list uchar int vertex_indices");
        let _ = writeln!(s, "end_header");

        for i in 0..n_verts {
            let x = positions[i * 3];
            let y = positions[i * 3 + 1];
            let z = positions[i * 3 + 2];
            if has_colors {
                let rgb = vertex_colors.unwrap()[i];
                let _ = writeln!(s, "{x:.4} {y:.4} {z:.4} {} {} {}", rgb[0], rgb[1], rgb[2]);
            } else {
                let _ = writeln!(s, "{x:.4} {y:.4} {z:.4}");
            }
        }
        for i in 0..n_tris {
            let _ = writeln!(
                s,
                "3 {} {} {}",
                indices[i * 3],
                indices[i * 3 + 1],
                indices[i * 3 + 2]
            );
        }
        std::fs::write(path, s).map_err(|e| format!("write ply {}: {e}", path.display()))
    }

    /// Sample RGB vertex colors for all flattened vertices directly from decoded cubemap face
    /// RGBA images (`(face_idx, width, height, rgba_slice)`) using the panorama's exact
    /// `face0_mat4` ECEF orientation and per-face spherical equirectangular lens calibration.
    pub fn sample_vertex_colors(
        &self,
        face_images: &[(u32, u32, u32, &[u8])],
        calibrations: &[FaceCalibration],
    ) -> Vec<[u8; 3]> {
        let lat_r = self.pose.lat.to_radians();
        let lon_r = self.pose.lon.to_radians();
        let e_ax = [-lon_r.sin(), lon_r.cos(), 0.0];
        let n_ax = [
            -lat_r.sin() * lon_r.cos(),
            -lat_r.sin() * lon_r.sin(),
            lat_r.cos(),
        ];
        let u_ax = [
            lat_r.cos() * lon_r.cos(),
            lat_r.cos() * lon_r.sin(),
            lat_r.sin(),
        ];
        let dot3 = |a: [f64; 3], b: [f64; 3]| a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
        let to_enu = |c: [f64; 3]| [dot3(c, e_ax), dot3(c, n_ax), dot3(c, u_ax)];

        let m = self.pose.face0_mat4;
        let fwd_enu = to_enu([m[0], m[4], m[8]]);
        let right_enu = to_enu([m[1], m[5], m[9]]);
        let up_enu = {
            let d = to_enu([m[2], m[6], m[10]]);
            [-d[0], -d[1], -d[2]]
        };

        let mut colors = Vec::with_capacity(self.total_vertices());
        for face in &self.faces {
            let img = face_images.iter().find(|&&(fi, _, _, _)| fi == face.face_id);
            let cal = calibrations.iter().find(|c| c.index == face.face_id);
            let Some(&(_, w, h, rgba)) = img else {
                colors.extend(std::iter::repeat_n([180u8, 185, 195], face.vertices_enu.len()));
                continue;
            };
            let Some(cal) = cal else {
                colors.extend(std::iter::repeat_n([180u8, 185, 195], face.vertices_enu.len()));
                continue;
            };
            let fov_s = cal.fov_s_deg.to_radians();
            let fov_h = cal.fov_h_deg.to_radians();
            let cy = cal.cy_deg.to_radians();
            let y = cal.yaw_deg.to_radians();
            let p = cal.pitch_deg.to_radians();
            let r = cal.roll_deg.to_radians();

            let fwd_y = [y.sin(), 0.0, y.cos()];
            let right_y = [y.cos(), 0.0, -y.sin()];
            let up_y = [0.0, 1.0, 0.0];

            let fwd_p = [
                fwd_y[0] * p.cos() + up_y[0] * p.sin(),
                fwd_y[1] * p.cos() + up_y[1] * p.sin(),
                fwd_y[2] * p.cos() + up_y[2] * p.sin(),
            ];
            let up_p = [
                up_y[0] * p.cos() - fwd_y[0] * p.sin(),
                up_y[1] * p.cos() - fwd_y[1] * p.sin(),
                up_y[2] * p.cos() - fwd_y[2] * p.sin(),
            ];
            let right_p = right_y;

            let right_r = [
                right_p[0] * r.cos() - up_p[0] * r.sin(),
                right_p[1] * r.cos() - up_p[1] * r.sin(),
                right_p[2] * r.cos() - up_p[2] * r.sin(),
            ];
            let up_r = [
                up_p[0] * r.cos() + right_p[0] * r.sin(),
                up_p[1] * r.cos() + right_p[1] * r.sin(),
                up_p[2] * r.cos() + right_p[2] * r.sin(),
            ];
            let fwd_r = fwd_p;

            for v in &face.vertices_enu {
                let len = ((v[0] as f64).powi(2) + (v[1] as f64).powi(2) + (v[2] as f64).powi(2))
                    .sqrt()
                    .max(1e-6);
                let dir_enu = [v[0] as f64 / len, v[1] as f64 / len, v[2] as f64 / len];
                let d_rig = [
                    dot3(dir_enu, right_enu),
                    dot3(dir_enu, up_enu),
                    dot3(dir_enu, fwd_enu),
                ];
                let fx = dot3(d_rig, right_r);
                let fy = dot3(d_rig, up_r).clamp(-1.0, 1.0);
                let fz = dot3(d_rig, fwd_r);
                let u = (0.5 + fx.atan2(fz) / fov_s).clamp(0.0, 1.0);
                let vv = (0.5 - (fy.asin() - cy) / fov_h).clamp(0.0, 1.0);
                let px = ((u * (w.saturating_sub(1)) as f64).round() as usize).min(w as usize - 1);
                let py =
                    ((vv * (h.saturating_sub(1)) as f64).round() as usize).min(h as usize - 1);
                let off = (py * w as usize + px) * 4;
                if off + 3 < rgba.len() {
                    colors.push([rgba[off], rgba[off + 1], rgba[off + 2]]);
                } else {
                    colors.push([180, 185, 195]);
                }
            }
        }
        colors
    }

    /// Sample colored 3D surface points (vertices + triangle centroids within `max_dist_m` of the
    /// panorama origin) transformed accurately into an arbitrary target `EnuFrame` (for 3D Gaussian
    /// Splatting initialization directly aligned with Flyover `C3M` photogrammetry).
    ///
    /// Returns packed `(positions_enu, colors_rgb)` where each vertex is `[e, n, u]` meters and
    /// `[r, g, b]` in `0..=255`.
    pub fn sample_surface_points_in_frame(
        &self,
        face_images: &[(u32, u32, u32, &[u8])],
        calibrations: &[FaceCalibration],
        target_frame: &crate::flyover::EnuFrame,
        max_dist_m: f32,
    ) -> (Vec<[f32; 3]>, Vec<[u8; 3]>) {
        let local_frame = crate::flyover::EnuFrame::from_lla(
            self.pose.lat,
            self.pose.lon,
            self.pose.alt,
        );
        let vert_colors = self.sample_vertex_colors(face_images, calibrations);
        let max_d2 = max_dist_m * max_dist_m;

        let mut out_pos = Vec::with_capacity(self.total_vertices() + self.total_triangles());
        let mut out_col = Vec::with_capacity(self.total_vertices() + self.total_triangles());

        let mut v_cursor = 0usize;
        for face in &self.faces {
            let n = face.vertices_enu.len();
            let f_colors = &vert_colors[v_cursor..v_cursor + n];
            v_cursor += n;

            // Convert face vertices into target ENU frame
            let mut target_verts = Vec::with_capacity(n);
            let mut valid = vec![false; n];
            for (i, v) in face.vertices_enu.iter().enumerate() {
                let d2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
                // Skip very close car-roof hits (<2.0 m) and sky dome far shells (>max_dist_m)
                if d2 < 4.0 || d2 > max_d2 || v[2] < -12.0 {
                    target_verts.push([0.0f32; 3]);
                    continue;
                }
                let ecef = local_frame.enu_to_ecef([v[0] as f64, v[1] as f64, v[2] as f64]);
                let pt = target_frame.ecef_to_enu(ecef);
                target_verts.push(pt);
                valid[i] = true;
                out_pos.push(pt);
                out_col.push(f_colors[i]);
            }

            // Also add triangle centroids so large flat road/facade faces have denser 3DGS coverage
            for tri in &face.triangles {
                let i0 = tri[0] as usize;
                let i1 = tri[1] as usize;
                let i2 = tri[2] as usize;
                if i0 >= n || i1 >= n || i2 >= n || !valid[i0] || !valid[i1] || !valid[i2] {
                    continue;
                }
                let p0 = target_verts[i0];
                let p1 = target_verts[i1];
                let p2 = target_verts[i2];
                let c0 = f_colors[i0];
                let c1 = f_colors[i1];
                let c2 = f_colors[i2];
                out_pos.push([
                    (p0[0] + p1[0] + p2[0]) / 3.0,
                    (p0[1] + p1[1] + p2[1]) / 3.0,
                    (p0[2] + p1[2] + p2[2]) / 3.0,
                ]);
                out_col.push([
                    ((c0[0] as u16 + c1[0] as u16 + c2[0] as u16) / 3) as u8,
                    ((c0[1] as u16 + c1[1] as u16 + c2[1] as u16) / 3) as u8,
                    ((c0[2] as u16 + c1[2] as u16 + c2[2] as u16) / 3) as u8,
                ]);
            }
        }
        (out_pos, out_col)
    }

    /// Build a clean, depth-discontinuity-filtered 3D triangle mesh in an arbitrary target
    /// `EnuFrame` for real-time Multi-View Projective Texturing (Apple Maps / Unstructured
    /// Lumigraph Street-to-Sky rendering) AND per-pixel 3DGS depth supervision.
    ///
    /// Drops sky proxy shells (`r > max_dist_m`), capture-car roof hits directly beneath the
    /// camera, and stretched grazing "rubber-sheet" depth-cliff triangles so real building
    /// facades, curbs, roads, and street signs project at full 4K HEIC sharpness with zero streaks.
    ///
    /// Returns `(positions_enu, normals_enu, indices)` where every normal points back toward the
    /// capture camera eye for clean view-angle weighting.
    pub fn build_projective_mesh_in_frame(
        &self,
        target_frame: &crate::flyover::EnuFrame,
        max_dist_m: f32,
    ) -> (Vec<[f32; 3]>, Vec<[f32; 3]>, Vec<u32>) {
        let local_frame = crate::flyover::EnuFrame::from_lla(
            self.pose.lat,
            self.pose.lon,
            self.pose.alt,
        );
        let eye_target = target_frame.lla_to_enu(self.pose.lat, self.pose.lon, self.pose.alt);

        let mut out_pos: Vec<[f32; 3]> = Vec::with_capacity(self.total_vertices());
        let mut out_norm_acc: Vec<[f32; 3]> = Vec::with_capacity(self.total_vertices());
        let mut out_indices: Vec<u32> = Vec::with_capacity(self.total_triangles() * 3);

        for face in &self.faces {
            let n = face.vertices_enu.len();
            if n == 0 {
                continue;
            }
            let mut target_verts = Vec::with_capacity(n);
            let mut radii = Vec::with_capacity(n);
            for v in &face.vertices_enu {
                let r = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).sqrt();
                radii.push(r);
                if r.is_finite() && r > 0.3 && r <= max_dist_m {
                    let ecef = local_frame.enu_to_ecef([v[0] as f64, v[1] as f64, v[2] as f64]);
                    target_verts.push(target_frame.ecef_to_enu(ecef));
                } else {
                    target_verts.push([0.0f32; 3]);
                }
            }

            let mut remap: Vec<u32> = vec![u32::MAX; n];

            for tri in &face.triangles {
                let i0 = tri[0] as usize;
                let i1 = tri[1] as usize;
                let i2 = tri[2] as usize;
                if i0 >= n || i1 >= n || i2 >= n {
                    continue;
                }
                let r0 = radii[i0];
                let r1 = radii[i1];
                let r2 = radii[i2];
                let r_min = r0.min(r1).min(r2);
                let r_max = r0.max(r1).max(r2);

                // Drop sky proxy shells, invalid depths, and near-lens artifacts
                if !r_min.is_finite() || !r_max.is_finite() || r_min < 1.1 || r_max > max_dist_m {
                    continue;
                }

                let v0 = face.vertices_enu[i0];
                let v1 = face.vertices_enu[i1];
                let v2 = face.vertices_enu[i2];

                // Drop capture-car roof directly beneath the camera rig
                let c = [
                    (v0[0] + v1[0] + v2[0]) / 3.0,
                    (v0[1] + v1[1] + v2[1]) / 3.0,
                    (v0[2] + v1[2] + v2[2]) / 3.0,
                ];
                let c_len = (c[0] * c[0] + c[1] * c[1] + c[2] * c[2]).sqrt().max(1e-5);
                if r_min < 2.9 && (c[2] / c_len) < -0.58 {
                    continue;
                }

                // Filter only extreme foreground-to-background depth-cliff spikes so glass windows
                // and mullions stay 100% solid with zero missing-pane holes!
                let ratio = r_max / r_min.max(0.5);
                if ratio > 3.8 {
                    continue;
                }

                let e1 = [v1[0] - v0[0], v1[1] - v0[1], v1[2] - v0[2]];
                let e2 = [v2[0] - v0[0], v2[1] - v0[1], v2[2] - v0[2]];
                let cr = [
                    e1[1] * e2[2] - e1[2] * e2[1],
                    e1[2] * e2[0] - e1[0] * e2[2],
                    e1[0] * e2[1] - e1[1] * e2[0],
                ];
                let cr_len = (cr[0] * cr[0] + cr[1] * cr[1] + cr[2] * cr[2]).sqrt();
                if cr_len < 1e-6 {
                    continue;
                }
                let n_local = [cr[0] / cr_len, cr[1] / cr_len, cr[2] / cr_len];
                let c_dir = [c[0] / c_len, c[1] / c_len, c[2] / c_len];
                let dot_view =
                    (n_local[0] * c_dir[0] + n_local[1] * c_dir[1] + n_local[2] * c_dir[2]).abs();

                let rel_jump = (r_max - r_min) / r_min.max(1.5);
                if rel_jump > 1.6 && dot_view < 0.04 {
                    continue;
                }

                // Compute area-weighted normal in target ENU frame
                let p0 = target_verts[i0];
                let p1 = target_verts[i1];
                let p2 = target_verts[i2];
                let te1 = [p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2]];
                let te2 = [p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2]];
                let mut tn = [
                    te1[1] * te2[2] - te1[2] * te2[1],
                    te1[2] * te2[0] - te1[0] * te2[2],
                    te1[0] * te2[1] - te1[1] * te2[0],
                ];
                let tc = [
                    (p0[0] + p1[0] + p2[0]) / 3.0 - eye_target[0],
                    (p0[1] + p1[1] + p2[1]) / 3.0 - eye_target[1],
                    (p0[2] + p1[2] + p2[2]) / 3.0 - eye_target[2],
                ];
                if tn[0] * tc[0] + tn[1] * tc[1] + tn[2] * tc[2] > 0.0 {
                    tn = [-tn[0], -tn[1], -tn[2]];
                }

                let mut map_vert = |local_idx: usize| -> u32 {
                    if remap[local_idx] == u32::MAX {
                        let new_idx = out_pos.len() as u32;
                        remap[local_idx] = new_idx;
                        out_pos.push(target_verts[local_idx]);
                        out_norm_acc.push([0.0f32; 3]);
                    }
                    let idx = remap[local_idx] as usize;
                    out_norm_acc[idx][0] += tn[0];
                    out_norm_acc[idx][1] += tn[1];
                    out_norm_acc[idx][2] += tn[2];
                    remap[local_idx]
                };

                let o0 = map_vert(i0);
                let o1 = map_vert(i1);
                let o2 = map_vert(i2);
                out_indices.push(o0);
                out_indices.push(o1);
                out_indices.push(o2);
            }
        }

        let mut out_norm = Vec::with_capacity(out_norm_acc.len());
        for (i, n_acc) in out_norm_acc.into_iter().enumerate() {
            let len = (n_acc[0] * n_acc[0] + n_acc[1] * n_acc[1] + n_acc[2] * n_acc[2]).sqrt();
            if len > 1e-6 {
                out_norm.push([n_acc[0] / len, n_acc[1] / len, n_acc[2] / len]);
            } else {
                let d = [
                    eye_target[0] - out_pos[i][0],
                    eye_target[1] - out_pos[i][1],
                    eye_target[2] - out_pos[i][2],
                ];
                let dl = (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).sqrt().max(1e-5);
                out_norm.push([d[0] / dl, d[1] / dl, d[2] / dl]);
            }
        }

        (out_pos, out_norm, out_indices)
    }
}

// ---------------------------------------------------------------------------
// macOS libcompression bindings (LZFSE 0x801 + LZMA 0x306)
// ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
mod macos_codec {
    use std::ffi::c_void;

    const COMPRESSION_LZMA: u32 = 0x306;
    const COMPRESSION_LZFSE: u32 = 0x801;

    #[link(name = "compression")]
    unsafe extern "C" {
        fn compression_decode_buffer(
            dst_buffer: *mut u8,
            dst_size: usize,
            src_buffer: *const u8,
            src_size: usize,
            scratch_buffer: *mut c_void,
            algorithm: u32,
        ) -> usize;
    }

    fn decode_alg(src: &[u8], expected_uncompressed: usize, alg: u32) -> Option<Vec<u8>> {
        let cap = expected_uncompressed.saturating_add(1024).max(65536);
        let mut dst = vec![0u8; cap];
        let written = unsafe {
            compression_decode_buffer(
                dst.as_mut_ptr(),
                dst.len(),
                src.as_ptr(),
                src.len(),
                std::ptr::null_mut(),
                alg,
            )
        };
        if written == 0 {
            return None;
        }
        dst.truncate(written);
        Some(dst)
    }

    pub fn decode_lzfse(src: &[u8], expected_uncompressed: usize) -> Option<Vec<u8>> {
        decode_alg(src, expected_uncompressed, COMPRESSION_LZFSE)
    }

    pub fn decode_lzma(src: &[u8], expected_uncompressed: usize) -> Option<Vec<u8>> {
        decode_alg(src, expected_uncompressed, COMPRESSION_LZMA)
    }
}

fn decompress_chapter(ch: &[u8]) -> Option<Vec<u8>> {
    let &codec = ch.first()?;
    match codec {
        0 => Some(ch[1..].to_vec()),
        1 => {
            if ch.len() < 5 {
                return None;
            }
            let expected = u32::from_le_bytes(ch[1..5].try_into().ok()?) as usize;
            let mut dec = ZlibDecoder::new(&ch[5..]);
            let mut out = Vec::with_capacity(expected);
            dec.read_to_end(&mut out).ok()?;
            Some(out)
        }
        #[cfg(target_os = "macos")]
        2 => {
            if ch.len() < 5 {
                return None;
            }
            let expected = u32::from_le_bytes(ch[1..5].try_into().ok()?) as usize;
            macos_codec::decode_lzma(&ch[5..], expected)
        }
        #[cfg(target_os = "macos")]
        3 => {
            if ch.len() < 5 {
                return None;
            }
            let expected = u32::from_le_bytes(ch[1..5].try_into().ok()?) as usize;
            macos_codec::decode_lzfse(&ch[5..], expected)
        }
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Low-level MCP4 / CHNK readers & Rossignac Edgebreaker + Parallelogram codec
// ---------------------------------------------------------------------------

pub(crate) fn decode_tiny_big_with_len(buf: &[u8], mut pos: usize, count: usize) -> Option<(Vec<i32>, usize)> {
    let start = pos;
    if pos + 4 + count > buf.len() {
        return None;
    }
    let bias = i32::from_le_bytes(buf[pos..pos + 4].try_into().ok()?);
    pos += 4;
    let tiny = &buf[pos..pos + count];
    pos += count;
    let n_esc = tiny.iter().filter(|&&b| b == 0xff).count();
    if pos + n_esc * 4 > buf.len() {
        return None;
    }
    let mut big_pos = pos;
    let mut out = Vec::with_capacity(count);
    for &b in tiny {
        if b == 0xff {
            let v = i32::from_le_bytes(buf[big_pos..big_pos + 4].try_into().ok()?);
            big_pos += 4;
            out.push(v);
        } else {
            out.push(b as i32 - bias);
        }
    }
    Some((out, big_pos - start))
}

#[inline]
fn corner_next(c: i32) -> i32 {
    (c / 3) * 3 + (c + 1) % 3
}

#[inline]
fn corner_prev(c: i32) -> i32 {
    (c / 3) * 3 + (c + 2) % 3
}

#[inline]
fn link_opp(o_tab: &mut [i32], a: i32, b: i32) {
    if a >= 0 {
        o_tab[a as usize] = b;
    }
    if b >= 0 {
        o_tab[b as usize] = a;
    }
}

fn zip_corner(start_c: i32, vertex_id: i32, v_tab: &mut [i32], o_tab: &mut [i32]) {
    let mut cur = start_c;
    let mut prev_cur = corner_prev(cur);
    let mut opp = o_tab[prev_cur as usize];
    while opp >= 0 && opp != start_c {
        v_tab[corner_next(cur) as usize] = vertex_id;
        cur = opp;
        prev_cur = corner_prev(cur);
        opp = o_tab[prev_cur as usize];
    }
    v_tab[corner_next(cur) as usize] = vertex_id;
    link_opp(o_tab, prev_cur, start_c);
}

fn label_boundary_loop(mut c: i32, v: &mut i32, v_tab: &mut [i32], o_tab: &[i32]) {
    loop {
        v_tab[corner_next(c) as usize] = *v;
        let mut p = corner_prev(c);
        let mut o = o_tab[p as usize];
        while o >= 0 {
            v_tab[corner_next(o) as usize] = *v;
            p = corner_prev(o);
            o = o_tab[p as usize];
        }
        *v -= 1;
        c = p;
        if v_tab[corner_next(c) as usize] != -1 {
            break;
        }
    }
}

/// Exact port of VectorKit's `_mc_edgebreaker_decompress` (Rossignac Spirale Reversi).
fn decompress_edgebreaker(
    clers: &[u8],
    handles: &[u8],
    expected_tris: usize,
    expected_verts: usize,
) -> Option<Vec<[u32; 3]>> {
    if handles.len() < 12 {
        return None;
    }
    let num_eb_tris = i32::from_le_bytes(handles[0..4].try_into().ok()?);
    if num_eb_tris < 0 {
        return None;
    }
    let nt = num_eb_tris as usize;
    let mut v_tab = vec![-1i32; nt * 3];
    let mut o_tab = vec![-1i32; nt * 3];

    let mut hpos = 4usize;
    while handles.len() - hpos >= 16 {
        let a = i32::from_le_bytes(handles[hpos..hpos + 4].try_into().ok()?);
        let b = i32::from_le_bytes(handles[hpos + 4..hpos + 8].try_into().ok()?);
        hpos += 8;
        if a >= 0 && (a as usize) < o_tab.len() {
            o_tab[a as usize] = b;
        }
        if b >= 0 && (b as usize) < o_tab.len() {
            o_tab[b as usize] = a;
        }
    }
    if hpos + 8 > handles.len() {
        return None;
    }
    let num_eb_verts = i32::from_le_bytes(handles[hpos..hpos + 4].try_into().ok()?);
    let num_open_comps = i32::from_le_bytes(handles[hpos + 4..hpos + 8].try_into().ok()?);
    if num_eb_verts < 0 || num_open_comps < 0 {
        return None;
    }

    let mut starts = vec![0i32; nt.max(1)];
    let mut ops = vec![0u8; nt * 3 + 1];
    let mut pos = 0usize;
    if num_open_comps == 0 && nt > 0 {
        ops[0] = b'P';
        pos = 1;
    }

    let mut s_depth = 0i32;
    let mut comp_count = 0i32;
    let mut cpos = 0usize;
    while pos < nt {
        if cpos >= clers.len() {
            ops[pos] = 0;
            pos += 1;
            continue;
        }
        let ch = clers[cpos];
        cpos += 1;
        let t_idx = pos;
        ops[pos] = ch;
        pos += 1;
        if ch == b'E' {
            if s_depth < 1 {
                comp_count += 1;
                if pos < nt {
                    if comp_count < num_open_comps {
                        starts[comp_count as usize] = pos as i32;
                    } else {
                        ops[pos] = b'P';
                        pos += 1;
                    }
                }
            } else {
                s_depth -= 1;
            }
        } else if ch == b'S' && o_tab[t_idx * 3 + 2] == -1 {
            s_depth += 1;
        }
    }

    let mut stack = vec![0i32; nt * 3];
    let mut sp = 0usize;
    let mut v = num_eb_verts - 1;
    let mut comp = comp_count;
    let mut open_left = num_open_comps;
    let mut t = pos as i32 - 1;

    while comp > 0 {
        comp -= 1;
        let mut prev_c = -1i32;
        loop {
            if comp < open_left && (comp < 0 || t < starts[comp as usize]) {
                break;
            }
            if t < 0 {
                break;
            }
            let ch = ops[t as usize];
            let c0 = 3 * t;
            let c1 = c0 + 1;
            let c2 = c0 + 2;
            match ch {
                b'C' => {
                    link_opp(&mut o_tab, prev_c, c1);
                    zip_corner(c2, v, &mut v_tab, &mut o_tab);
                    v -= 1;
                }
                b'E' => {
                    if prev_c >= 1 {
                        stack[sp] = prev_c;
                        sp += 1;
                    }
                }
                b'L' => {
                    link_opp(&mut o_tab, prev_c, c1);
                }
                b'R' => {
                    link_opp(&mut o_tab, prev_c, c2);
                }
                b'P' => {
                    link_opp(&mut o_tab, prev_c, c0);
                    zip_corner(c1, v - 2, &mut v_tab, &mut o_tab);
                    zip_corner(c2, v - 1, &mut v_tab, &mut o_tab);
                    zip_corner(c0, v, &mut v_tab, &mut o_tab);
                    v -= 3;
                    comp -= 1;
                }
                b'S' => {
                    link_opp(&mut o_tab, prev_c, c1);
                    let opp = o_tab[c2 as usize];
                    if opp == -1 {
                        if sp == 0 {
                            return None;
                        }
                        sp -= 1;
                        let popped = stack[sp];
                        link_opp(&mut o_tab, c2, popped);
                    } else if opp <= -2 {
                        let target = -opp;
                        link_opp(&mut o_tab, c2, target);
                        let mut cur = c2;
                        let boundary_c = loop {
                            let nc = corner_next(cur);
                            let o = o_tab[nc as usize];
                            if o < 0 {
                                break nc;
                            }
                            cur = o;
                        };
                        let mut walk_c = corner_next(boundary_c);
                        let start_b = loop {
                            let nc = corner_next(walk_c);
                            let o = o_tab[nc as usize];
                            if o < 0 {
                                break nc;
                            }
                            walk_c = o;
                        };
                        label_boundary_loop(start_b, &mut v, &mut v_tab, &o_tab);
                    }
                }
                _ => {}
            }
            prev_c = c0;
            t -= 1;
        }
        if open_left != 0 {
            let s_c = 3 * starts[comp as usize];
            let mut walk_c = corner_prev(s_c);
            let start_b = loop {
                let nc = corner_next(walk_c);
                let o = o_tab[nc as usize];
                if o < 0 {
                    break nc;
                }
                walk_c = o;
            };
            label_boundary_loop(start_b, &mut v, &mut v_tab, &o_tab);
            open_left -= 1;
        }
    }

    if v != -1 || expected_tris > nt {
        return None;
    }

    let mut tris = Vec::with_capacity(expected_tris);
    for i in 0..expected_tris {
        let a = v_tab[i * 3];
        let b = v_tab[i * 3 + 1];
        let c = v_tab[i * 3 + 2];
        if a < 0
            || b < 0
            || c < 0
            || a as usize >= expected_verts
            || b as usize >= expected_verts
            || c as usize >= expected_verts
        {
            return None;
        }
        tris.push([a as u32, b as u32, c as u32]);
    }
    Some(tris)
}

/// Exact port of `_mc_create_corner_table(..., allow_nonmanifold=1)`.
fn create_corner_table(tris: &[[u32; 3]], num_verts: usize) -> Vec<i32> {
    let n_corners = tris.len() * 3;
    let mut opp = vec![-1i32; n_corners];
    let mut head = vec![-1i32; num_verts];
    let mut next_edge = vec![-1i32; n_corners];

    let tri_vert = |c: i32| -> u32 { tris[(c / 3) as usize][(c % 3) as usize] };

    for (ti, tri) in tris.iter().enumerate() {
        let base = (ti * 3) as i32;
        for local_e in 0..3 {
            let c_start = base + local_e as i32;
            let v_from = tri[local_e] as usize;
            let v_to = tri[(local_e + 1) % 3] as usize;

            // Search for opposite directed half-edge (v_to -> v_from) in head[v_to].
            let mut prev_node = -1i32;
            let mut cur = head[v_to];
            let mut matched = -1i32;
            while cur != -1 {
                let end_v = tri_vert(corner_next(cur)) as usize;
                if end_v == v_from {
                    matched = cur;
                    if prev_node == -1 {
                        head[v_to] = next_edge[cur as usize];
                    } else {
                        next_edge[prev_node as usize] = next_edge[cur as usize];
                    }
                    break;
                }
                prev_node = cur;
                cur = next_edge[cur as usize];
            }

            if matched != -1 {
                let opp_a = corner_prev(c_start);
                let opp_b = corner_prev(matched);
                opp[opp_a as usize] = opp_b;
                opp[opp_b as usize] = opp_a;
            } else {
                next_edge[c_start as usize] = head[v_from];
                head[v_from] = c_start;
            }
        }
    }
    opp
}

/// Exact port of `_mc_encode_decode_predictive(..., stride=3, decode=1)`.
fn decode_predictive_vec3(tris: &[[u32; 3]], residuals: &[[i32; 3]]) -> Vec<[i32; 3]> {
    let num_verts = residuals.len();
    let num_tris = tris.len();
    if num_tris == 0 {
        return residuals.to_vec();
    }
    let opp = create_corner_table(tris, num_verts);
    let mut visited_face = vec![false; num_tris];
    let mut visited_vert = vec![false; num_verts];
    let mut decoded = vec![[0i32; 3]; num_verts];
    let mut stack: Vec<i32> = Vec::with_capacity(num_tris * 3);
    let mut scan = 0usize;

    let tri_vert = |c: i32| -> usize { tris[(c / 3) as usize][(c % 3) as usize] as usize };

    loop {
        if stack.is_empty() {
            while scan < num_tris && visited_face[scan] {
                scan += 1;
            }
            if scan >= num_tris {
                break;
            }
            visited_face[scan] = true;
            stack.push((scan * 3) as i32);
        }

        let entry_c = stack.pop().unwrap();
        let f = (entry_c / 3) as usize;
        let mut pred_opp = opp[entry_c as usize];
        if pred_opp >= 0 && !visited_face[(pred_opp / 3) as usize] {
            pred_opp = -1;
        }

        // Push unvisited adjacent faces in corner order 0, 1, 2 (exact match to _mc_mesh_face_walker_next).
        for k in 0..3 {
            let nb = opp[f * 3 + k];
            if nb >= 0 {
                let nb_f = (nb / 3) as usize;
                if !visited_face[nb_f] {
                    visited_face[nb_f] = true;
                    stack.push(nb);
                }
            }
        }

        let mut c = entry_c;
        for _ in 0..3 {
            let vi = tri_vert(c);
            if !visited_vert[vi] {
                visited_vert[vi] = true;
                if pred_opp == -1 {
                    decoded[vi] = residuals[vi];
                } else {
                    let v_opp = tri_vert(pred_opp);
                    let v_n1 = tri_vert(corner_next(pred_opp));
                    let v_n2 = tri_vert(corner_prev(pred_opp));
                    for k in 0..3 {
                        let pred = decoded[v_n1][k]
                            .wrapping_add(decoded[v_n2][k])
                            .wrapping_sub(decoded[v_opp][k]);
                        decoded[vi][k] = pred.wrapping_add(residuals[vi][k]);
                    }
                }
            }
            c = corner_next(c);
        }
    }

    for vi in 0..num_verts {
        if !visited_vert[vi] {
            decoded[vi] = residuals[vi];
        }
    }
    decoded
}

fn mat4_mul_row_major(a: &[f64; 16], b: &[f64; 16]) -> [f64; 16] {
    let mut out = [0.0f64; 16];
    for r in 0..4 {
        for c in 0..4 {
            out[r * 4 + c] = a[r * 4] * b[c]
                + a[r * 4 + 1] * b[4 + c]
                + a[r * 4 + 2] * b[8 + c]
                + a[r * 4 + 3] * b[12 + c];
        }
    }
    out
}

fn read_mat4(buf: &[u8], off: usize) -> Option<[f64; 16]> {
    if off + 128 > buf.len() {
        return None;
    }
    let mut m = [0.0f64; 16];
    for (i, slot) in m.iter_mut().enumerate() {
        let s = off + i * 8;
        *slot = f64::from_le_bytes(buf[s..s + 8].try_into().ok()?);
    }
    Some(m)
}

fn camera_unproject_to_local(
    u: f64,
    v: f64,
    inv_d: f64,
    m_comb: &[f64; 16],
    proj_type: u16,
    params: [f64; 4],
) -> Option<[f64; 3]> {
    let (cam_x, cam_y, cam_z) = match proj_type {
        1 => {
            // Spherical equirectangular (standard Look Around rig).
            let r = 1.0 / inv_d;
            let phi = (u - params[2]) / params[0];
            let theta = (v - params[3]) / params[1];
            let (st, ct) = theta.sin_cos();
            let (sp, cp) = phi.sin_cos();
            let cy = st * r;
            let horiz = ct * r;
            (horiz * sp, cy, horiz * cp)
        }
        0 => {
            if inv_d <= 0.0 {
                return None;
            }
            let r = 1.0 / inv_d;
            ((u * r) / params[0], (v * r) / params[1], r)
        }
        3 => {
            if inv_d <= 0.0 {
                return None;
            }
            let r = 1.0 / inv_d;
            (u / params[0], v / params[1], r)
        }
        _ => return None,
    };

    let dx = cam_x - m_comb[3];
    let dy = cam_y - m_comb[7];
    let dz = cam_z - m_comb[11];
    let lx = m_comb[0] * dx + m_comb[4] * dy + m_comb[8] * dz;
    let ly = m_comb[1] * dx + m_comb[5] * dy + m_comb[9] * dz;
    let lz = m_comb[2] * dx + m_comb[6] * dy + m_comb[10] * dz;
    Some([lx, ly, lz])
}

fn decode_face_chnk_stream(
    dec: &[u8],
    origin_ecef: [f64; 3],
    lat_deg: f64,
    lon_deg: f64,
) -> Option<Mcp4FaceMesh> {
    let mut pos = 0usize;
    let mut face_id = 0u32;
    let mut m_mesh = [0.0f64; 16];
    let mut num_verts = 0usize;
    let mut num_tris = 0usize;
    let mut have_header = false;

    let mut triangles: Vec<[u32; 3]> = Vec::new();
    let mut material_ids: Vec<i32> = Vec::new();
    let mut vertices_enu: Vec<[f32; 3]> = Vec::new();

    let lat_r = lat_deg.to_radians();
    let lon_r = lon_deg.to_radians();
    let e_axis = [-lon_r.sin(), lon_r.cos(), 0.0];
    let n_axis = [
        -lat_r.sin() * lon_r.cos(),
        -lat_r.sin() * lon_r.sin(),
        lat_r.cos(),
    ];
    let u_axis = [
        lat_r.cos() * lon_r.cos(),
        lat_r.cos() * lon_r.sin(),
        lat_r.sin(),
    ];

    while pos + 22 <= dec.len() {
        if &dec[pos..pos + 4] != b"CHNK" {
            break;
        }
        let ver = u16::from_le_bytes(dec[pos + 4..pos + 6].try_into().ok()?);
        if ver > 1 {
            break;
        }
        let chunk_type = u32::from_le_bytes(dec[pos + 6..pos + 10].try_into().ok()?);
        let payload_len = u64::from_le_bytes(dec[pos + 14..pos + 22].try_into().ok()?) as usize;
        let payload_start = pos + 22;
        if payload_start + payload_len > dec.len() {
            break;
        }
        let p = &dec[payload_start..payload_start + payload_len];
        pos = payload_start + payload_len;

        match chunk_type {
            0 => {
                // MC_CHUNK_MESH
                if p.len() < 8 + 128 + 8 {
                    return None;
                }
                face_id = u64::from_le_bytes(p[0..8].try_into().ok()?) as u32;
                m_mesh = read_mat4(p, 8)?;
                num_verts = u32::from_le_bytes(p[136..140].try_into().ok()?) as usize;
                num_tris = u32::from_le_bytes(p[140..144].try_into().ok()?) as usize;
                have_header = true;
            }
            4 => {
                // MC_CHUNK_EB_CONNECTIVITY
                if !have_header || p.len() < 24 {
                    return None;
                }
                let eb_tris = u32::from_le_bytes(p[0..4].try_into().ok()?) as usize;
                let eb_verts = u32::from_le_bytes(p[4..8].try_into().ok()?) as usize;
                let clers_len = u64::from_le_bytes(p[8..16].try_into().ok()?) as usize;
                let handles_len = u64::from_le_bytes(p[16..24].try_into().ok()?) as usize;
                if eb_tris != num_tris
                    || eb_verts != num_verts
                    || 24 + clers_len + handles_len > p.len()
                {
                    return None;
                }
                let clers = &p[24..24 + clers_len];
                let handles = &p[24 + clers_len..24 + clers_len + handles_len];
                triangles = decompress_edgebreaker(clers, handles, num_tris, num_verts)?;
            }
            5 => {
                // MC_CHUNK_EB_FACE_ATTRIBUTES (material IDs)
                if p.len() >= 4 {
                    let count = u32::from_le_bytes(p[0..4].try_into().ok()?) as usize;
                    if count == num_tris
                        && let Some((mats, _)) = decode_tiny_big_with_len(p, 4, count)
                    {
                        material_ids = mats;
                    }
                }
            }
            9 => {
                // MC_CHUNK_EB_VERTICES_CAM
                // Layout: u32 nv, f32 scale_xy, f32 scale_z, f32 max_depth, u16 ver0,
                // mat4 M_cam (128B), u16 proj_ver0, u16 proj_type, 4x f64 proj_params (32B),
                // tiny_big(3 * nv)
                if !have_header || p.len() < 0xb6 {
                    return None;
                }
                let nv = u32::from_le_bytes(p[0..4].try_into().ok()?) as usize;
                if nv != num_verts {
                    return None;
                }
                let scale_xy = f32::from_le_bytes(p[4..8].try_into().ok()?);
                let scale_z = f32::from_le_bytes(p[8..12].try_into().ok()?);
                let max_depth = f32::from_le_bytes(p[12..16].try_into().ok()?);
                let cam_ver = u16::from_le_bytes(p[16..18].try_into().ok()?);
                if cam_ver != 0 {
                    return None;
                }
                let m_cam = read_mat4(p, 18)?;
                let proj_ver = u16::from_le_bytes(p[146..148].try_into().ok()?);
                if proj_ver != 0 {
                    return None;
                }
                let proj_type = u16::from_le_bytes(p[148..150].try_into().ok()?);
                let mut proj_params = [0.0f64; 4];
                for (i, slot) in proj_params.iter_mut().enumerate() {
                    let s = 150 + i * 8;
                    *slot = f64::from_le_bytes(p[s..s + 8].try_into().ok()?);
                }

                let (raw_soa, _) = decode_tiny_big_with_len(p, 182, nv * 3)?;
                let mut residuals = Vec::with_capacity(nv);
                for i in 0..nv {
                    residuals.push([raw_soa[i], raw_soa[nv + i], raw_soa[2 * nv + i]]);
                }
                let decoded_q = decode_predictive_vec3(&triangles, &residuals);

                let m_comb = mat4_mul_row_major(&m_cam, &m_mesh);
                let min_inv_depth = 1.0f32 / max_depth;

                vertices_enu = Vec::with_capacity(nv);
                for q in decoded_q {
                    let u = (scale_xy * q[0] as f32) as f64;
                    let v = (scale_xy * q[1] as f32) as f64;
                    let inv_d = (scale_z * q[2] as f32).max(min_inv_depth) as f64;
                    let local = camera_unproject_to_local(u, v, inv_d, &m_comb, proj_type, proj_params)?;
                    // Local -> WGS-84 ECEF via M_mesh
                    let ex = m_mesh[0] * local[0] + m_mesh[1] * local[1] + m_mesh[2] * local[2] + m_mesh[3];
                    let ey = m_mesh[4] * local[0] + m_mesh[5] * local[1] + m_mesh[6] * local[2] + m_mesh[7];
                    let ez = m_mesh[8] * local[0] + m_mesh[9] * local[1] + m_mesh[10] * local[2] + m_mesh[11];
                    // ECEF delta -> local ENU meters
                    let dx = ex - origin_ecef[0];
                    let dy = ey - origin_ecef[1];
                    let dz = ez - origin_ecef[2];
                    let east = e_axis[0] * dx + e_axis[1] * dy + e_axis[2] * dz;
                    let north = n_axis[0] * dx + n_axis[1] * dy + n_axis[2] * dz;
                    let up = u_axis[0] * dx + u_axis[1] * dy + u_axis[2] * dz;
                    vertices_enu.push([east as f32, north as f32, up as f32]);
                }
            }
            _ => {
                // Chunk types 10 (UV_MODEL), 11 (POSTPROCESS), etc.
            }
        }
    }

    if !have_header || vertices_enu.len() != num_verts || triangles.len() != num_tris {
        return None;
    }

    Some(Mcp4FaceMesh {
        face_id,
        mat4_local_to_ecef: m_mesh,
        vertices_enu,
        triangles,
        material_ids,
    })
}

/// Decode a complete `MCP4` payload (`la_data` pose + all 6 Edgebreaker 3D triangle meshes).
pub fn parse_mcp4_mesh(data: &[u8]) -> Option<Mcp4Mesh> {
    if data.len() < 8 || &data[0..4] != b"MCP4" {
        return None;
    }
    let chapter_count = u16::from_le_bytes([data[6], data[7]]) as usize;
    if 8 + chapter_count * 10 > data.len() {
        return None;
    }

    let mut pano_id = 0u64;
    let mut origin_ecef = None;
    let mut lla = (0.0, 0.0, 0.0);
    let mut azimuth_curve = Vec::new();
    let mut mesh_chapters: Vec<&[u8]> = Vec::new();

    for ci in 0..chapter_count {
        let base = 8 + ci * 10;
        let kind = u16::from_le_bytes([data[base], data[base + 1]]);
        let off = u32::from_le_bytes(data[base + 2..base + 6].try_into().ok()?) as usize;
        let len = u32::from_le_bytes(data[base + 6..base + 10].try_into().ok()?) as usize;
        if off + len > data.len() {
            continue;
        }
        let ch = &data[off..off + len];
        if kind == 5 && ch.len() >= 40 {
            pano_id = u64::from_le_bytes(ch[2..10].try_into().ok()?);
            let ex = f64::from_le_bytes(ch[10..18].try_into().ok()?);
            let ey = f64::from_le_bytes(ch[18..26].try_into().ok()?);
            let ez = f64::from_le_bytes(ch[26..34].try_into().ok()?);
            origin_ecef = Some([ex, ey, ez]);
            lla = ecef_to_lla(ex, ey, ez);
            let scale = f32::from_le_bytes(ch[34..38].try_into().ok()?);
            let az_n = u16::from_le_bytes(ch[38..40].try_into().ok()?) as usize;
            if let Some((deltas, _)) = decode_tiny_big_with_len(ch, 40, az_n) {
                let mut acc = 0i32;
                azimuth_curve.reserve(deltas.len());
                for d in deltas {
                    acc = acc.saturating_add(d);
                    azimuth_curve.push(acc as f32 * scale);
                }
            }
        } else if kind == 1 {
            mesh_chapters.push(ch);
        }
    }

    let origin_ecef = origin_ecef?;
    let mut faces = Vec::with_capacity(mesh_chapters.len());
    let mut face0_mat4 = None;
    for ch in mesh_chapters {
        let dec = decompress_chapter(ch)?;
        let face = decode_face_chnk_stream(&dec, origin_ecef, lla.0, lla.1)?;
        if face.face_id == 0 {
            face0_mat4 = Some(face.mat4_local_to_ecef);
        }
        faces.push(face);
    }
    faces.sort_by_key(|f| f.face_id);

    Some(Mcp4Mesh {
        pose: Mcp4Pose {
            pano_id,
            lat: lla.0,
            lon: lla.1,
            alt: lla.2,
            azimuth_curve,
            face0_mat4: face0_mat4.or_else(|| faces.first().map(|f| f.mat4_local_to_ecef))?,
        },
        origin_ecef,
        faces,
    })
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn decodes_sutton_and_fetcham_edgebreaker_meshes_exact() {
        let repo = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .to_path_buf();

        // Sutton 2026 (#963 in GhidraRS notebook: 5,901 verts / 11,311 tris exact!)
        let sutton_path =
            repo.join("tools/look-around/17_65466_43670/13061436854452084163/mesh.mcp4");
        if let Ok(bytes) = std::fs::read(&sutton_path) {
            let mesh = parse_mcp4_mesh(&bytes).expect("decode Sutton 2026 MCP4 mesh");
            assert_eq!(mesh.pose.pano_id, 13061436854452084163);
            assert_eq!(mesh.faces.len(), 6);
            let counts: Vec<(u32, usize, usize)> = mesh
                .faces
                .iter()
                .map(|f| (f.face_id, f.vertices_enu.len(), f.triangles.len()))
                .collect();
            assert_eq!(
                counts,
                vec![
                    (0, 1560, 3039),
                    (1, 862, 1661),
                    (2, 1642, 3197),
                    (3, 798, 1510),
                    (4, 133, 222),
                    (5, 906, 1682),
                ]
            );
            assert_eq!(mesh.total_vertices(), 5901);
            assert_eq!(mesh.total_triangles(), 11311);

            // Geometric sanity:
            // - Ground face (5) vertices must sit below the camera car roof (~ -2.5m median).
            let mut ground_z: Vec<f32> = mesh.faces[5].vertices_enu.iter().map(|v| v[2]).collect();
            ground_z.sort_by(|a, b| a.total_cmp(b));
            let ground_med = ground_z[ground_z.len() / 2];
            assert!(
                (-4.0..-1.0).contains(&ground_med),
                "expected road surface ~ -2.5m below camera, got median up = {ground_med:.2}m"
            );

            // - Sky face (4) vertices must sit well above the camera.
            let sky_min_z = mesh.faces[4]
                .vertices_enu
                .iter()
                .map(|v| v[2])
                .fold(f32::INFINITY, f32::min);
            assert!(
                sky_min_z > 5.0,
                "expected sky face well above camera, got min up = {sky_min_z:.2}m"
            );

            // - All coordinates finite and within Look Around sky-dome range (max_depth ≈ 1000m).
            for f in &mesh.faces {
                let mut r_min = f32::INFINITY;
                let mut r_max = 0.0f32;
                for v in &f.vertices_enu {
                    let r = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).sqrt();
                    assert!(
                        r.is_finite() && r > 0.2 && r < 1050.0,
                        "bad vertex {:?} (r={r}) on face {}",
                        v,
                        f.face_id
                    );
                    r_min = r_min.min(r);
                    r_max = r_max.max(r);
                }
                eprintln!(
                    "Sutton 2026 face {}: {}v / {}t, r=[{:.2}m .. {:.2}m]",
                    f.face_id,
                    f.vertices_enu.len(),
                    f.triangles.len(),
                    r_min,
                    r_max
                );
            }

            // - Verify each face's mean vertex direction aligns with its rig axis in ENU!
            // Face 0 = Forward, 1 = Right, 2 = Back, 3 = Left, 4 = Up, 5 = Down.
            let m = mesh.pose.face0_mat4;
            let lat_r = mesh.pose.lat.to_radians();
            let lon_r = mesh.pose.lon.to_radians();
            let e_ax = [-lon_r.sin(), lon_r.cos(), 0.0];
            let n_ax = [-lat_r.sin() * lon_r.cos(), -lat_r.sin() * lon_r.sin(), lat_r.cos()];
            let u_ax = [lat_r.cos() * lon_r.cos(), lat_r.cos() * lon_r.sin(), lat_r.sin()];
            let to_enu = |c: [f64; 3]| -> [f64; 3] {
                [
                    c[0] * e_ax[0] + c[1] * e_ax[1] + c[2] * e_ax[2],
                    c[0] * n_ax[0] + c[1] * n_ax[1] + c[2] * n_ax[2],
                    c[0] * u_ax[0] + c[1] * u_ax[1] + c[2] * u_ax[2],
                ]
            };
            let fwd = to_enu([m[0], m[4], m[8]]);
            let right = to_enu([m[1], m[5], m[9]]);
            let down = to_enu([m[2], m[6], m[10]]);
            let expected_dirs = [
                fwd,
                right,
                [-fwd[0], -fwd[1], -fwd[2]],
                [-right[0], -right[1], -right[2]],
                [-down[0], -down[1], -down[2]],
                down,
            ];
            for (fi, f) in mesh.faces.iter().enumerate() {
                let mut sum = [0.0f64; 3];
                for v in &f.vertices_enu {
                    let r = ((v[0] as f64).powi(2) + (v[1] as f64).powi(2) + (v[2] as f64).powi(2)).sqrt();
                    sum[0] += v[0] as f64 / r;
                    sum[1] += v[1] as f64 / r;
                    sum[2] += v[2] as f64 / r;
                }
                let n = f.vertices_enu.len() as f64;
                let mean = [sum[0] / n, sum[1] / n, sum[2] / n];
                let d = mean[0] * expected_dirs[fi][0]
                    + mean[1] * expected_dirs[fi][1]
                    + mean[2] * expected_dirs[fi][2];
                eprintln!("  face {fi}: alignment dot with rig axis = {d:.3}");
                assert!(d > 0.55, "face {fi} misaligned with rig axis: dot={d:.3}");
            }
        }

        // Also decode Sutton 2019 & Fetcham local fixtures + every cached MCP4 mesh on disk.
        let mut checked = 0usize;
        for rel in [
            "tools/look-around/17_65466_43670/7834326478505029379/mesh.mcp4",
            "tools/look-around/17_65418_43712/10437524704392870793/mesh.mcp4",
        ] {
            let p = repo.join(rel);
            if let Ok(bytes) = std::fs::read(&p) {
                let mesh = parse_mcp4_mesh(&bytes).unwrap_or_else(|| panic!("failed on {rel}"));
                assert_eq!(mesh.faces.len(), 6);
                assert!(mesh.total_vertices() > 1000);
                assert!(mesh.total_triangles() > 2000);
                checked += 1;
            }
        }
        if let Some(cache_root) = dirs::cache_dir() {
            let panos_dir = cache_root.join("local.lookaround.app/MuninCache/panos");
            if let Ok(entries) = std::fs::read_dir(panos_dir) {
                for entry in entries.flatten() {
                    let p = entry.path().join("mesh.mcp4");
                    if let Ok(bytes) = std::fs::read(&p) {
                        let mesh = parse_mcp4_mesh(&bytes)
                            .unwrap_or_else(|| panic!("failed to decode cached {}", p.display()));
                        assert_eq!(mesh.faces.len(), 6);
                        assert!(mesh.total_vertices() > 100);
                        assert!(mesh.total_triangles() > 100);
                        checked += 1;
                    }
                }
            }
        }
        eprintln!("Verified {checked} additional real MCP4 Edgebreaker meshes cleanly!");
    }

    #[test]
    fn projective_mesh_filters_rubber_sheet_and_sky_triangles() {
        let pose = Mcp4Pose {
            pano_id: 1,
            lat: 51.484,
            lon: -0.128,
            alt: 55.0,
            azimuth_curve: vec![],
            face0_mat4: [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        };
        let frame = crate::flyover::EnuFrame::from_lla(pose.lat, pose.lon, pose.alt);
        let mesh = Mcp4Mesh {
            pose,
            origin_ecef: [0.0; 3],
            faces: vec![Mcp4FaceMesh {
                face_id: 0,
                mat4_local_to_ecef: [0.0; 16],
                vertices_enu: vec![
                    // Real vertical facade triangle at ~10 m north
                    [-2.0, 10.0, 0.0],
                    [ 2.0, 10.0, 0.0],
                    [ 0.0, 10.0, 4.0],
                    // Rubber-sheet stretched triangle connecting foreground (3 m) to background (25 m)
                    [ 0.0,  3.0, 0.0],
                    [ 0.2,  3.0, 2.0],
                    [ 0.1, 25.0, 1.0],
                    // Far sky proxy triangle at 180 m
                    [-10.0, 180.0, 40.0],
                    [ 10.0, 180.0, 40.0],
                    [  0.0, 180.0, 60.0],
                ],
                triangles: vec![[0, 1, 2], [3, 4, 5], [6, 7, 8]],
                material_ids: vec![],
            }],
        };

        let (pos, norm, idx) = mesh.build_projective_mesh_in_frame(&frame, 60.0);
        assert_eq!(idx.len(), 3, "only the real facade triangle should survive");
        assert_eq!(pos.len(), 3);
        assert_eq!(norm.len(), 3);
        // Outward normal of the north wall at y=+10 should point back toward origin (ny < -0.95)
        for n in &norm {
            assert!(n[1] < -0.95, "expected normal facing capture eye, got {:?}", n);
        }
    }
}
