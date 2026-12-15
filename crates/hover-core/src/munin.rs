//! Apple Maps Look Around ("Munin") metadata, calibration, offline archive reader,
//! and live progressive HEIC streaming client.
//!
//! Shared between the `hover-tools` CLI and the native SwiftUI + Metal `Look Around` viewer.
//! Zero external subprocesses; uses only vetted workspace crates and built-in macOS frameworks.

use crate::satellite::{SECRET_A, SECRET_B, decode_jpeg_rgba, satellite_access_key};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use chrono::{DateTime, SecondsFormat, Utc};
use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256, Sha512};
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::runtime::Runtime;
use url::form_urlencoded;

pub const GSPE76: &str = "gspe76-ssl.ls.apple.com";
pub const GSPE72: &str = "gspe72-ssl.ls.apple.com";
pub const UA: &str = "19G82";
/// Sub-tile quantisation of `GEOPDOrientedTilePosition` x/y/yaw/pitch/roll (2¹⁴ units).
pub const TP_UNITS: f64 = 16384.0;
pub const DEFAULT_TTL_SECS: u64 = 3900;
pub const MUNIN_TILE_ZOOM: u32 = 17;

// ---------------------------------------------------------------------------
// GeoServices auth: header-routed HMAC (style=57) + accessKey AES (mnn_us)
// ---------------------------------------------------------------------------

/// Textbook HMAC-SHA256 (avoids adding an unvetted `hmac` crate).
pub fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    let mut key_block = if key.len() > 64 {
        Sha256::digest(key).to_vec()
    } else {
        key.to_vec()
    };
    key_block.resize(64, 0);
    let ipad: Vec<u8> = key_block.iter().map(|b| b ^ 0x36).collect();
    let opad: Vec<u8> = key_block.iter().map(|b| b ^ 0x5c).collect();

    let mut inner = Sha256::new();
    inner.update(&ipad);
    inner.update(msg);
    let inner_digest = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(&opad);
    outer.update(inner_digest);
    outer.finalize().into()
}

/// Deterministic `Maps-Auth-Token` for `style=57` metadata tiles (`v="0"`).
pub fn style57_auth_token() -> String {
    let key = Sha512::digest(format!("{SECRET_A}{SECRET_B}").as_bytes());
    BASE64.encode(hmac_sha256(&key, b"0"))
}

/// 20-digit zero-padded `imdataId` sharded into five 4-digit path segments.
pub fn pano_segments(imdata_id: u64) -> String {
    let s = format!("{imdata_id:020}");
    s.as_bytes()
        .chunks(4)
        .map(|c| std::str::from_utf8(c).unwrap_or("?"))
        .collect::<Vec<_>>()
        .join("/")
}

pub fn face_path(imdata_id: u64, build_id: u64, face: u32, lod: u32) -> String {
    format!(
        "/mnn_us/{}/{build_id:010}/t/{face}/{lod}",
        pano_segments(imdata_id)
    )
}

pub fn mesh_path(imdata_id: u64, build_id: u64) -> String {
    format!("/mnn_us/{}/{build_id:010}/m/0", pano_segments(imdata_id))
}

pub fn signed_mnn_url(path: &str, ttl_secs: u64) -> String {
    let ak = satellite_access_key(path, ttl_secs);
    let encoded: String = form_urlencoded::byte_serialize(ak.as_bytes()).collect();
    format!("https://{GSPE72}{path}?accessKey={encoded}")
}

pub fn iso_timestamp(ms: u64) -> String {
    DateTime::<Utc>::from_timestamp(ms as i64 / 1000, ((ms % 1000) * 1_000_000) as u32)
        .map(|dt| dt.to_rfc3339_opts(SecondsFormat::Secs, true))
        .unwrap_or_else(|| format!("{ms}"))
}

// ---------------------------------------------------------------------------
// Minimal protobuf wire reader (GEOPDGroundMetadataTile)
// ---------------------------------------------------------------------------

struct Pb<'a> {
    b: &'a [u8],
    pos: usize,
}

impl<'a> Pb<'a> {
    fn new(b: &'a [u8]) -> Self {
        Self { b, pos: 0 }
    }

    fn eof(&self) -> bool {
        self.pos >= self.b.len()
    }

    fn varint(&mut self) -> Result<u64, String> {
        let mut result: u64 = 0;
        let mut shift = 0;
        loop {
            let byte = *self
                .b
                .get(self.pos)
                .ok_or_else(|| format!("truncated varint at {}", self.pos))?;
            self.pos += 1;
            result |= ((byte & 0x7f) as u64) << shift;
            if byte & 0x80 == 0 {
                return Ok(result);
            }
            shift += 7;
            if shift > 63 {
                return Err("overlong varint".to_string());
            }
        }
    }

    fn tag(&mut self) -> Result<(u32, u32), String> {
        let t = self.varint()?;
        Ok(((t >> 3) as u32, (t & 7) as u32))
    }

    fn bytes(&mut self) -> Result<&'a [u8], String> {
        let n = self.varint()? as usize;
        let end = self
            .pos
            .checked_add(n)
            .ok_or_else(|| "length overflow".to_string())?;
        if end > self.b.len() {
            return Err(format!(
                "truncated length-delimited field ({end} > {})",
                self.b.len()
            ));
        }
        let s = &self.b[self.pos..end];
        self.pos = end;
        Ok(s)
    }

    fn fixed64(&mut self) -> Result<f64, String> {
        let end = self
            .pos
            .checked_add(8)
            .filter(|e| *e <= self.b.len())
            .ok_or_else(|| "truncated fixed64".to_string())?;
        let v = f64::from_le_bytes(self.b[self.pos..end].try_into().unwrap());
        self.pos = end;
        Ok(v)
    }

    fn skip(&mut self, wt: u32) -> Result<(), String> {
        match wt {
            0 => {
                self.varint()?;
            }
            1 => {
                self.pos = self.pos.saturating_add(8);
            }
            2 => {
                self.bytes()?;
            }
            5 => {
                self.pos = self.pos.saturating_add(4);
            }
            _ => return Err(format!("unsupported wire type {wt}")),
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Decoded style=57 metadata structures
// ---------------------------------------------------------------------------

/// One calibrated asymmetric-frustum camera profile from `GEOPDCameraMetadata`.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct CameraProfile {
    pub index: u64,
    /// Horizontal FOV in radians (`fovS`).
    pub fov_s: f64,
    /// Vertical FOV in radians (`fovH`).
    pub fov_h: f64,
    /// Vertical optical-center shift in radians (`cy`).
    pub cy: f64,
    /// Face Euler orientation relative to the rig (radians).
    pub yaw: f64,
    pub pitch: f64,
    pub roll: f64,
}

impl CameraProfile {
    /// Fallback calibration when an older exported manifest lacked per-face frustums.
    pub fn default_for_face(face: u32, high_fov_rig: bool) -> Self {
        let (fov_h_deg, cy_deg) = if high_fov_rig {
            (105.0, 17.5)
        } else {
            (92.5, 15.75)
        };
        let (fov_s_deg, fov_h_deg, cy_deg, yaw_deg, pitch_deg, roll_deg): (
            f64,
            f64,
            f64,
            f64,
            f64,
            f64,
        ) = match face {
            0 => (123.75, fov_h_deg, cy_deg, 0.0, 0.0, 0.0),
            1 => (67.5, fov_h_deg, cy_deg, 90.0, 0.0, 0.0),
            2 => (123.75, fov_h_deg, cy_deg, 180.0, 0.0, 0.0),
            3 => (67.5, fov_h_deg, cy_deg, -90.0, 0.0, 0.0),
            4 => (60.0, 60.0, 0.0, 0.0, 90.0, -180.0),
            5 => (122.0, 130.0, 0.0, 180.0, -90.0, 0.0),
            _ => (90.0, 90.0, 0.0, 0.0, 0.0, 0.0),
        };
        Self {
            index: face as u64,
            fov_s: fov_s_deg.to_radians(),
            fov_h: fov_h_deg.to_radians(),
            cy: cy_deg.to_radians(),
            yaw: yaw_deg.to_radians(),
            pitch: pitch_deg.to_radians(),
            roll: roll_deg.to_radians(),
        }
    }
}

/// Raw capture stop record from `GEOPDPhotoPosition`.
#[derive(Debug, Clone, Serialize)]
pub struct Pano {
    pub imdata_id: u64,
    pub timestamp_ms: u64,
    pub build_table_index: u64,
    pub camera_indexes: Vec<u64>,
    pub tp_x: u64,
    pub tp_y: u64,
    pub tp_alt: u64,
    pub tp_yaw: u64,
    pub tp_pitch: u64,
    pub tp_roll: u64,
}

#[derive(Debug, Clone, Serialize)]
pub struct BuildTable {
    pub build_id: u64,
    pub min_lod: u64,
    pub max_lod: u64,
    pub face_count: u64,
}

#[derive(Debug, Default, Clone)]
pub struct MetadataTile {
    pub panos: Vec<Pano>,
    pub build_tables: Vec<BuildTable>,
    /// Preserved in protobuf wire order so `Pano::camera_indexes` indexes directly into it.
    pub cameras: Vec<CameraProfile>,
}

impl MetadataTile {
    /// Resolve the calibrated `CameraProfile` for `face` of `pano`.
    ///
    /// `GEOPDPhotoPosition.cameraMetadataIndexs` stores direct 0-based indices into
    /// `GEOPDGroundMetadataTile.cameraMetadataTables` (which contains 6 profiles per rig/build).
    pub fn camera_profile_for(&self, pano: &Pano, face: u32) -> CameraProfile {
        if let Some(&ci) = pano.camera_indexes.get(face as usize)
            && let Some(&prof) = self.cameras.get(ci as usize)
            && prof.fov_s > 0.0
            && prof.fov_h > 0.0
        {
            return prof;
        }
        if let Some(&prof) = self.cameras.iter().find(|c| c.index == face as u64)
            && prof.fov_s > 0.0
            && prof.fov_h > 0.0
        {
            return prof;
        }
        CameraProfile::default_for_face(face, false)
    }

    pub fn build_table_for(&self, pano: &Pano) -> Option<&BuildTable> {
        self.build_tables
            .get(pano.build_table_index as usize)
            .or_else(|| self.build_tables.first())
    }
}

fn parse_photo_position(b: &[u8]) -> Result<Pano, String> {
    let mut p = Pano {
        imdata_id: 0,
        timestamp_ms: 0,
        build_table_index: 0,
        camera_indexes: Vec::new(),
        tp_x: 0,
        tp_y: 0,
        tp_alt: 0,
        tp_yaw: 0,
        tp_pitch: 0,
        tp_roll: 0,
    };
    let mut pb = Pb::new(b);
    while !pb.eof() {
        let (f, wt) = pb.tag()?;
        match (f, wt) {
            (1, 0) => p.imdata_id = pb.varint()?,
            (5, 0) => p.timestamp_ms = pb.varint()?,
            (7, 0) => p.build_table_index = pb.varint()?,
            (9, 0) => p.camera_indexes.push(pb.varint()?),
            (9, 2) => {
                // Packed repeated uint32 support just in case newer tiles pack field 9.
                let mut packed = Pb::new(pb.bytes()?);
                while !packed.eof() {
                    p.camera_indexes.push(packed.varint()?);
                }
            }
            (10, 2) => {
                let mut tp = Pb::new(pb.bytes()?);
                while !tp.eof() {
                    let (tf, twt) = tp.tag()?;
                    match (tf, twt) {
                        (1, 0) => p.tp_x = tp.varint()?,
                        (2, 0) => p.tp_y = tp.varint()?,
                        (3, 0) => p.tp_alt = tp.varint()?,
                        (4, 0) => p.tp_yaw = tp.varint()?,
                        (5, 0) => p.tp_pitch = tp.varint()?,
                        (6, 0) => p.tp_roll = tp.varint()?,
                        _ => tp.skip(twt)?,
                    }
                }
            }
            _ => pb.skip(wt)?,
        }
    }
    Ok(p)
}

fn parse_camera_metadata(b: &[u8]) -> Result<CameraProfile, String> {
    let mut c = CameraProfile {
        index: 0,
        fov_s: 0.0,
        fov_h: 0.0,
        cy: 0.0,
        yaw: 0.0,
        pitch: 0.0,
        roll: 0.0,
    };
    let mut pb = Pb::new(b);
    while !pb.eof() {
        let (f, wt) = pb.tag()?;
        match (f, wt) {
            (1, 0) => c.index = pb.varint()?,
            (4, 2) => {
                let mut lens = Pb::new(pb.bytes()?);
                while !lens.eof() {
                    let (lf, lwt) = lens.tag()?;
                    match (lf, lwt) {
                        (2, 1) => c.fov_s = lens.fixed64()?,
                        (3, 1) => c.fov_h = lens.fixed64()?,
                        (8, 1) => c.cy = lens.fixed64()?,
                        _ => lens.skip(lwt)?,
                    }
                }
            }
            (5, 2) => {
                let mut ori = Pb::new(pb.bytes()?);
                while !ori.eof() {
                    let (of, owt) = ori.tag()?;
                    match (of, owt) {
                        (4, 1) => c.yaw = ori.fixed64()?,
                        (5, 1) => c.pitch = ori.fixed64()?,
                        (6, 1) => c.roll = ori.fixed64()?,
                        _ => ori.skip(owt)?,
                    }
                }
            }
            _ => pb.skip(wt)?,
        }
    }
    Ok(c)
}

pub fn parse_metadata(data: &[u8]) -> Result<MetadataTile, String> {
    let mut md = MetadataTile::default();
    let mut pb = Pb::new(data);
    while !pb.eof() {
        let (f, wt) = pb.tag()?;
        match (f, wt) {
            (1, 2) => md.panos.push(parse_photo_position(pb.bytes()?)?),
            (4, 2) => {
                let mut bt = Pb::new(pb.bytes()?);
                let mut table = BuildTable {
                    build_id: 0,
                    min_lod: 0,
                    max_lod: 0,
                    face_count: 0,
                };
                while !bt.eof() {
                    let (bf, bwt) = bt.tag()?;
                    match (bf, bwt) {
                        (3, 0) => table.build_id = bt.varint()?,
                        (5, 0) => table.min_lod = bt.varint()?,
                        (9, 0) => table.face_count = bt.varint()?,
                        (10, 0) => table.max_lod = bt.varint()?,
                        _ => bt.skip(bwt)?,
                    }
                }
                md.build_tables.push(table);
            }
            (5, 2) => md.cameras.push(parse_camera_metadata(pb.bytes()?)?),
            _ => pb.skip(wt)?,
        }
    }
    Ok(md)
}

// ---------------------------------------------------------------------------
// Geocoding, Orientation, and Geodesic Helpers
// ---------------------------------------------------------------------------

pub fn mercator_inv(y_frac: f64) -> f64 {
    let t = std::f64::consts::PI * (1.0 - 2.0 * y_frac);
    t.sinh().atan().to_degrees()
}

pub fn geocode(tp_x: u64, tp_y: u64, z: u32, tx: u64, ty: u64) -> (f64, f64) {
    let span = 2f64.powi(z as i32);
    let lon = (tx as f64 + tp_x as f64 / TP_UNITS) / span * 360.0 - 180.0;
    let y_frac = (ty as f64 + 1.0 - tp_y as f64 / TP_UNITS) / span;
    (mercator_inv(y_frac), lon)
}

pub fn latlon_to_tile(lat: f64, lon: f64, z: u32) -> (u32, u32) {
    let n = 2f64.powi(z as i32);
    let x = (((lon + 180.0) / 360.0 * n).floor()).clamp(0.0, n - 1.0) as u32;
    let lat_rad = lat.clamp(-85.0511, 85.0511).to_radians();
    let y_frac =
        (1.0 - (std::f64::consts::FRAC_PI_4 + lat_rad / 2.0).tan().ln() / std::f64::consts::PI)
            / 2.0;
    let y = (y_frac * n).floor().clamp(0.0, n - 1.0) as u32;
    (x, y)
}

pub fn haversine_meters(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    let r = 6_371_000.0;
    let dlat = (lat2 - lat1).to_radians();
    let dlon = (lon2 - lon1).to_radians();
    let a = (dlat / 2.0).sin().powi(2)
        + lat1.to_radians().cos() * lat2.to_radians().cos() * (dlon / 2.0).sin().powi(2);
    2.0 * r * a.sqrt().asin()
}

/// Forward compass bearing in degrees `[0, 360)` (0 = North, 90 = East).
pub fn bearing_degrees(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    let p1 = lat1.to_radians();
    let p2 = lat2.to_radians();
    let dl = (lon2 - lon1).to_radians();
    let y = dl.sin() * p2.cos();
    let x = p1.cos() * p2.sin() - p1.sin() * p2.cos() * dl.cos();
    y.atan2(x).to_degrees().rem_euclid(360.0)
}

/// Orientation of a Look Around panorama rig in local ENU (East-North-Up) coordinates.
///
/// Decoded from `GEOPDOrientedTilePosition` raw 14-bit quantised angles `(yaw, pitch, roll)` and
/// verified against Apple's ground-truth `MCP4` 4×4 local-to-ECEF camera matrices.
#[derive(Debug, Clone, Copy)]
pub struct RigOrientation {
    /// True-North compass heading (degrees, `[0, 360)`) that Face 0 points toward.
    pub heading_deg: f64,
    /// Pitch tilt of the rig (degrees, positive = nose up).
    pub pitch_deg: f64,
    /// Roll tilt of the rig (degrees, positive = right wing down).
    pub roll_deg: f64,
    /// Row-major 3×3 matrix mapping a world ENU direction `(E, N, U)` into the panorama's local
    /// rig frame `(right, up, forward)` where Face 0 looks along `+forward` (`+z`), `+right` (`+x`),
    /// `+up` (`+y`).
    pub enu_to_rig: [f32; 9],
}

/// Convert `GEOPDOrientedTilePosition` raw 14-bit quantised `(tp_yaw, tp_pitch, tp_roll)` at
/// WGS-84 `(lat, lon)` into exact ENU orientation.
///
/// Verified to `< 0.001` (`~0.02°`, the 14-bit quantization floor) against Apple's ground-truth
/// `MCP4` 4×4 local-to-ECEF camera matrices:
///
///   `R_rig_frd_to_ecef = Rz(yaw) * Ry(pitch) * Rx(roll)`
///
/// where columns `(0, 1, 2)` are the panorama rig's `(Forward, Right, Down)` axes in WGS-84 ECEF.
/// Projecting those columns into the local ENU frame at `(lat, lon)` yields exact true-North
/// heading and automatic gravity-level horizon compensation even on sloped roads.
pub fn decode_rig_orientation(
    lat: f64,
    lon: f64,
    tp_yaw: u64,
    tp_pitch: u64,
    tp_roll: u64,
) -> RigOrientation {
    let a = (tp_yaw as f64 / TP_UNITS) * std::f64::consts::TAU;
    let b = (tp_pitch as f64 / TP_UNITS) * std::f64::consts::TAU;
    let c = (tp_roll as f64 / TP_UNITS) * std::f64::consts::TAU;

    let (sa, ca) = a.sin_cos();
    let (sb, cb) = b.sin_cos();
    let (sc, cc) = c.sin_cos();

    // R = Rz(a) * Ry(b) * Rx(c), columns = [forward_ecef, right_ecef, down_ecef].
    let fwd_ecef = [ca * cb, sa * cb, -sb];
    let right_ecef = [ca * sb * sc - sa * cc, sa * sb * sc + ca * cc, cb * sc];
    let down_ecef = [ca * sb * cc + sa * sc, sa * sb * cc - ca * sc, cb * cc];

    let lat_r = lat.to_radians();
    let lon_r = lon.to_radians();
    let e = [-lon_r.sin(), lon_r.cos(), 0.0];
    let n = [
        -lat_r.sin() * lon_r.cos(),
        -lat_r.sin() * lon_r.sin(),
        lat_r.cos(),
    ];
    let u = [
        lat_r.cos() * lon_r.cos(),
        lat_r.cos() * lon_r.sin(),
        lat_r.sin(),
    ];
    let to_enu = |v: [f64; 3]| [dot3(v, e), dot3(v, n), dot3(v, u)];

    let fwd_enu = to_enu(fwd_ecef);
    let right_enu = to_enu(right_ecef);
    let down_enu = to_enu(down_ecef);
    let up_enu = [-down_enu[0], -down_enu[1], -down_enu[2]];

    let heading_deg = fwd_enu[0].atan2(fwd_enu[1]).to_degrees().rem_euclid(360.0);
    let pitch_deg = fwd_enu[2].clamp(-1.0, 1.0).asin().to_degrees();
    let roll_deg = (-right_enu[2]).atan2(up_enu[2]).to_degrees();

    // Row-major 3×3 matrix mapping world ENU `(E, N, U)` → rig `(right, up, forward)` where
    // Face 0 looks along `+z` (forward), `+x` is right (Face 1), and `+y` is up (Face 4).
    RigOrientation {
        heading_deg,
        pitch_deg,
        roll_deg,
        enu_to_rig: [
            right_enu[0] as f32,
            right_enu[1] as f32,
            right_enu[2] as f32,
            up_enu[0] as f32,
            up_enu[1] as f32,
            up_enu[2] as f32,
            fwd_enu[0] as f32,
            fwd_enu[1] as f32,
            fwd_enu[2] as f32,
        ],
    }
}

fn dot3(a: [f64; 3], b: [f64; 3]) -> f64 {
    a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
}

/// Construct `RigOrientation` from compass heading (0°=N, 90°=E), pitch (+up), roll (+cw).
pub fn rig_orientation_from_heading_pitch_roll(
    heading_deg: f64,
    pitch_deg: f64,
    roll_deg: f64,
) -> RigOrientation {
    let h = heading_deg.to_radians();
    let p = pitch_deg.to_radians();
    let r = roll_deg.to_radians();

    // Basis vectors of the rig expressed in world ENU `(East, North, Up)`:
    // At heading=0 (North), pitch=0, roll=0:
    //   forward_enu = (0, 1, 0)  [North]
    //   right_enu   = (1, 0, 0)  [East]
    //   up_enu      = (0, 0, 1)  [Up]
    // Rotate clockwise around Up by heading `h`:
    let fwd_h = [h.sin(), h.cos(), 0.0];
    let right_h = [h.cos(), -h.sin(), 0.0];
    let up_h = [0.0, 0.0, 1.0];

    // Apply pitch around `right_h` (positive pitch raises forward toward up):
    let fwd_p = add3(scale3(fwd_h, p.cos()), scale3(up_h, p.sin()));
    let up_p = add3(scale3(up_h, p.cos()), scale3(fwd_h, -p.sin()));

    // Apply roll around `fwd_p` (positive roll tilts right down toward -up):
    let right_r = add3(scale3(right_h, r.cos()), scale3(up_p, -r.sin()));
    let up_r = add3(scale3(up_p, r.cos()), scale3(right_h, r.sin()));

    // Rows of `enu_to_rig` are [right_r, up_r, fwd_p] so `enu_to_rig * v_enu = (dot(right, v), dot(up, v), dot(fwd, v))`.
    RigOrientation {
        heading_deg: heading_deg.rem_euclid(360.0),
        pitch_deg,
        roll_deg,
        enu_to_rig: [
            right_r[0] as f32,
            right_r[1] as f32,
            right_r[2] as f32,
            up_r[0] as f32,
            up_r[1] as f32,
            up_r[2] as f32,
            fwd_p[0] as f32,
            fwd_p[1] as f32,
            fwd_p[2] as f32,
        ],
    }
}

fn scale3(v: [f64; 3], s: f64) -> [f64; 3] {
    [v[0] * s, v[1] * s, v[2] * s]
}

fn add3(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
}

// ---------------------------------------------------------------------------
// MCP4 3D Depth Mesh header & ground-truth ECEF pose extractor (macOS LZFSE)
// ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
mod macos_compression {
    use std::ffi::c_void;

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

    pub fn decode_lzfse(src: &[u8], expected_uncompressed: usize) -> Option<Vec<u8>> {
        let cap = expected_uncompressed.saturating_add(1024).max(65536);
        let mut dst = vec![0u8; cap];
        let written = unsafe {
            compression_decode_buffer(
                dst.as_mut_ptr(),
                dst.len(),
                src.as_ptr(),
                src.len(),
                std::ptr::null_mut(),
                COMPRESSION_LZFSE,
            )
        };
        if written == 0 {
            return None;
        }
        dst.truncate(written);
        Some(dst)
    }
}

/// Decoded MCP4 face-0 ground-truth pose + `la_data` 180-azimuth ground curve.
#[derive(Debug, Clone)]
pub struct Mcp4Pose {
    pub pano_id: u64,
    pub lat: f64,
    pub lon: f64,
    pub alt: f64,
    /// 180-bin (2° azimuth) radial curve from `la_data` (`kind=5`).
    pub azimuth_curve: Vec<f32>,
    /// 4×4 double matrix from `MC_CHUNK_MESH` (face 0), stored in wire order (16 doubles).
    pub face0_mat4: [f64; 16],
}

fn decode_tiny_big(buf: &[u8], mut pos: usize, count: usize) -> Option<Vec<i32>> {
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
    Some(out)
}

pub fn ecef_to_lla(x: f64, y: f64, z: f64) -> (f64, f64, f64) {
    let a = 6378137.0_f64;
    let f = 1.0 / 298.257223563;
    let e2 = 2.0 * f - f * f;
    let lon = y.atan2(x);
    let p = x.hypot(y);
    let mut lat = (z / (p * (1.0 - e2))).atan();
    let mut h = 0.0;
    for _ in 0..8 {
        let n = a / (1.0 - e2 * lat.sin().powi(2)).sqrt();
        h = p / lat.cos() - n;
        lat = (z / (p * (1.0 - e2 * n / (n + h)))).atan();
    }
    (lat.to_degrees(), lon.to_degrees(), h)
}

#[cfg(target_os = "macos")]
pub fn parse_mcp4_pose(data: &[u8]) -> Option<Mcp4Pose> {
    if data.len() < 8 || &data[0..4] != b"MCP4" {
        return None;
    }
    let chapter_count = u16::from_le_bytes([data[6], data[7]]) as usize;
    if 8 + chapter_count * 10 > data.len() {
        return None;
    }
    let mut pano_id = 0u64;
    let mut lla = (0.0, 0.0, 0.0);
    let mut azimuth_curve = Vec::new();
    let mut face0_mat4 = None;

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
            lla = ecef_to_lla(ex, ey, ez);
            let scale = f32::from_le_bytes(ch[34..38].try_into().ok()?);
            let az_n = u16::from_le_bytes(ch[38..40].try_into().ok()?) as usize;
            if let Some(deltas) = decode_tiny_big(ch, 40, az_n) {
                let mut acc = 0i32;
                azimuth_curve.reserve(deltas.len());
                for d in deltas {
                    acc = acc.saturating_add(d);
                    azimuth_curve.push(acc as f32 * scale);
                }
            }
        } else if kind == 1 && ch.len() > 5 && ch[0] == 3 {
            let uncomp = u32::from_le_bytes(ch[1..5].try_into().ok()?) as usize;
            if let Some(dec) = macos_compression::decode_lzfse(&ch[5..], uncomp)
                && dec.len() >= 22 + 8 + 128
                && &dec[0..4] == b"CHNK"
            {
                let face_id = u64::from_le_bytes(dec[22..30].try_into().ok()?);
                if face_id == 0 {
                    let mut m = [0.0f64; 16];
                    for (i, slot) in m.iter_mut().enumerate() {
                        let s = 30 + i * 8;
                        *slot = f64::from_le_bytes(dec[s..s + 8].try_into().ok()?);
                    }
                    face0_mat4 = Some(m);
                }
            }
        }
    }

    Some(Mcp4Pose {
        pano_id,
        lat: lla.0,
        lon: lla.1,
        alt: lla.2,
        azimuth_curve,
        face0_mat4: face0_mat4?,
    })
}

// ---------------------------------------------------------------------------
// High-level Viewer Data Model (shared across Offline & Live Streaming)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct FaceCalibration {
    pub index: u32,
    pub fov_s_deg: f64,
    pub fov_h_deg: f64,
    pub cy_deg: f64,
    pub yaw_deg: f64,
    pub pitch_deg: f64,
    pub roll_deg: f64,
}

impl From<CameraProfile> for FaceCalibration {
    fn from(c: CameraProfile) -> Self {
        Self {
            index: c.index as u32,
            fov_s_deg: c.fov_s.to_degrees(),
            fov_h_deg: c.fov_h.to_degrees(),
            cy_deg: c.cy.to_degrees(),
            yaw_deg: c.yaw.to_degrees(),
            pitch_deg: c.pitch.to_degrees(),
            roll_deg: c.roll.to_degrees(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct MuninStop {
    pub imdata_id: u64,
    pub build_id: u64,
    pub timestamp_ms: u64,
    pub captured_iso: String,
    pub tile_z: u32,
    pub tile_x: u32,
    pub tile_y: u32,
    pub lat: f64,
    pub lon: f64,
    pub heading_deg: f64,
    pub pitch_deg: f64,
    pub roll_deg: f64,
    /// Row-major 3×3 `enu_to_rig` matrix (9 floats).
    pub enu_to_rig: Vec<f32>,
    pub min_lod: u32,
    pub max_lod: u32,
    pub faces: Vec<FaceCalibration>,
    /// True when at least one LOD of all 6 faces is already stored locally on disk.
    pub has_local_imagery: bool,
}

#[derive(Debug, Clone)]
pub struct MuninTileData {
    pub z: u32,
    pub x: u32,
    pub y: u32,
    pub stops: Vec<MuninStop>,
}

#[derive(Debug, Clone)]
pub struct MuninDecodedFace {
    pub face: u32,
    pub lod: u32,
    pub width: u32,
    pub height: u32,
    /// Top-down RGBA8 sRGB bytes (`4 * width * height`).
    pub rgba_bytes: Vec<u8>,
    pub from_cache: bool,
}

// ---------------------------------------------------------------------------
// Offline export manifest reader (`tools/look-around/<z>_<x>_<y>/`)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct DiskFaceManifest {
    index: u32,
    height: Option<usize>,
    file: String,
    jpeg: Option<String>,
    fov_s_deg: f64,
    fov_h_deg: f64,
    cy_deg: f64,
    yaw_deg: f64,
    pitch_deg: f64,
    roll_deg: f64,
}

#[derive(Deserialize)]
struct DiskPanoManifest {
    imdata_id: u64,
    build_id: u64,
    imagery_timestamp: String,
    tile: [u32; 3],
    lat: f64,
    lon: f64,
    tile_position_raw: [u64; 6],
    lod: u32,
    faces: Vec<DiskFaceManifest>,
}

#[derive(Deserialize)]
struct DiskTileJson {
    tile: [u32; 3],
    #[serde(default)]
    build_tables: Vec<DiskBuildTable>,
    #[serde(default)]
    photo_positions: Vec<DiskPhotoPosition>,
}

#[derive(Deserialize)]
struct DiskBuildTable {
    build_id: u64,
    min_lod: u64,
    max_lod: u64,
}

#[derive(Deserialize)]
struct DiskPhotoPosition {
    imdata_id: u64,
    timestamp_ms: u64,
    lat: f64,
    lon: f64,
}

fn parse_iso_to_ms(iso: &str) -> u64 {
    DateTime::parse_from_rfc3339(iso)
        .map(|dt| dt.timestamp_millis().max(0) as u64)
        .unwrap_or(0)
}

/// Scan a local `tools/look-around/` archive directory for exported tiles & panoramas.
pub fn scan_local_archive(root: &Path) -> Vec<MuninTileData> {
    let Ok(entries) = std::fs::read_dir(root) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let tile_dir = entry.path();
        if !tile_dir.is_dir() {
            continue;
        }
        let exported: Vec<DiskPanoManifest> = std::fs::read_to_string(tile_dir.join("exported.json"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        let tile_json: Option<DiskTileJson> = std::fs::read_to_string(tile_dir.join("tile.json"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok());

        let (z, x, y) = if let Some(ref tj) = tile_json {
            (tj.tile[0], tj.tile[1], tj.tile[2])
        } else if let Some(first) = exported.first() {
            (first.tile[0], first.tile[1], first.tile[2])
        } else {
            continue;
        };

        let mut stops_by_id: HashMap<u64, MuninStop> = HashMap::new();

        // Populate all metadata stops from `tile.json` first (note: older tile.json dumps lack
        // build_table_index / orientation, so live-loading the style=57 tile enriches them).
        if let Some(ref tj) = tile_json {
            let default_bt = tj.build_tables.first();
            let build_id = default_bt.map_or(0, |b| b.build_id);
            let min_lod = default_bt.map_or(2, |b| b.min_lod as u32);
            let max_lod = default_bt.map_or(7, |b| b.max_lod as u32);
            let default_faces: Vec<FaceCalibration> = (0..6)
                .map(|f| CameraProfile::default_for_face(f, false).into())
                .collect();
            for pp in &tj.photo_positions {
                let ori = rig_orientation_from_heading_pitch_roll(0.0, 0.0, 0.0);
                stops_by_id.insert(
                    pp.imdata_id,
                    MuninStop {
                        imdata_id: pp.imdata_id,
                        build_id,
                        timestamp_ms: pp.timestamp_ms,
                        captured_iso: iso_timestamp(pp.timestamp_ms),
                        tile_z: z,
                        tile_x: x,
                        tile_y: y,
                        lat: pp.lat,
                        lon: pp.lon,
                        heading_deg: ori.heading_deg,
                        pitch_deg: ori.pitch_deg,
                        roll_deg: ori.roll_deg,
                        enu_to_rig: ori.enu_to_rig.to_vec(),
                        min_lod,
                        max_lod,
                        faces: default_faces.clone(),
                        has_local_imagery: false,
                    },
                );
            }
        }

        // Overlay full exported manifests (exact orientation, build_id, local HEIC/JPEG files).
        for exp in exported {
            let high_fov_rig = exp
                .faces
                .iter()
                .find(|f| f.index == 0)
                .and_then(|f| f.height)
                .is_some_and(|h| h >= 1800);
            let ori = decode_rig_orientation(
                exp.lat,
                exp.lon,
                exp.tile_position_raw[3],
                exp.tile_position_raw[4],
                exp.tile_position_raw[5],
            );
            let mut faces = Vec::with_capacity(6);
            for f_idx in 0..6u32 {
                if let Some(df) = exp.faces.iter().find(|f| f.index == f_idx)
                    && df.fov_s_deg > 1.0
                    && df.fov_h_deg > 1.0
                {
                    faces.push(FaceCalibration {
                        index: df.index,
                        fov_s_deg: df.fov_s_deg,
                        fov_h_deg: df.fov_h_deg,
                        cy_deg: df.cy_deg,
                        yaw_deg: df.yaw_deg,
                        pitch_deg: df.pitch_deg,
                        roll_deg: df.roll_deg,
                    });
                } else {
                    faces.push(CameraProfile::default_for_face(f_idx, high_fov_rig).into());
                }
            }
            let pano_dir = tile_dir.join(exp.imdata_id.to_string());
            let has_local = exp.faces.len() == 6
                && exp.faces.iter().all(|f| {
                    pano_dir.join(&f.file).is_file()
                        || f.jpeg.as_ref().is_some_and(|j| pano_dir.join(j).is_file())
                });
            let ts = parse_iso_to_ms(&exp.imagery_timestamp);
            stops_by_id.insert(
                exp.imdata_id,
                MuninStop {
                    imdata_id: exp.imdata_id,
                    build_id: exp.build_id,
                    timestamp_ms: ts,
                    captured_iso: exp.imagery_timestamp,
                    tile_z: z,
                    tile_x: x,
                    tile_y: y,
                    lat: exp.lat,
                    lon: exp.lon,
                    heading_deg: ori.heading_deg,
                    pitch_deg: ori.pitch_deg,
                    roll_deg: ori.roll_deg,
                    enu_to_rig: ori.enu_to_rig.to_vec(),
                    min_lod: exp.lod,
                    max_lod: 7,
                    faces,
                    has_local_imagery: has_local,
                },
            );
        }

        let mut stops: Vec<MuninStop> = stops_by_id.into_values().collect();
        stops.sort_by(|a, b| {
            b.has_local_imagery
                .cmp(&a.has_local_imagery)
                .then_with(|| b.timestamp_ms.cmp(&a.timestamp_ms))
                .then_with(|| a.imdata_id.cmp(&b.imdata_id))
        });
        out.push(MuninTileData { z, x, y, stops });
    }
    out.sort_by_key(|t| (t.z, t.x, t.y));
    out
}

// ---------------------------------------------------------------------------
// Live + Disk-Cached Look Around Client
// ---------------------------------------------------------------------------

pub struct LiveMuninClient {
    runtime: Runtime,
    http: reqwest::Client,
    cache_dir: PathBuf,
    archive_roots: Mutex<Vec<PathBuf>>,
    tile_mem_cache: Mutex<HashMap<(u32, u32, u32), Arc<MetadataTile>>>,
}

impl LiveMuninClient {
    pub fn new(archive_roots: Vec<PathBuf>) -> Result<Self, String> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .map_err(|e| format!("tokio init failed: {e}"))?;
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(20))
            .pool_max_idle_per_host(20)
            .build()
            .map_err(|e| format!("http client init failed: {e}"))?;
        let cache_dir = default_munin_cache_dir();
        let _ = std::fs::create_dir_all(cache_dir.join("tiles"));
        let _ = std::fs::create_dir_all(cache_dir.join("panos"));
        Ok(Self {
            runtime,
            http,
            cache_dir,
            archive_roots: Mutex::new(archive_roots),
            tile_mem_cache: Mutex::new(HashMap::new()),
        })
    }

    pub fn add_archive_root(&self, root: PathBuf) {
        let mut guard = self.archive_roots.lock().unwrap();
        if !guard.contains(&root) {
            guard.push(root);
        }
    }

    pub fn scan_archives(&self) -> Vec<MuninTileData> {
        let roots = self.archive_roots.lock().unwrap().clone();
        let mut by_tile: HashMap<(u32, u32, u32), MuninTileData> = HashMap::new();
        for root in &roots {
            for td in scan_local_archive(root) {
                by_tile.entry((td.z, td.x, td.y)).or_insert(td);
            }
        }
        let mut list: Vec<MuninTileData> = by_tile.into_values().collect();
        list.sort_by_key(|t| (t.z, t.x, t.y));
        list
    }

    /// Fetch (or load from disk cache) the `style=57` metadata tile for `(z, x, y)`.
    pub fn load_tile(&self, z: u32, x: u32, y: u32) -> Result<MuninTileData, String> {
        let md = self.get_or_fetch_metadata_tile(z, x, y)?;
        let roots = self.archive_roots.lock().unwrap().clone();
        let cached_dirs = self.cached_pano_dir_names();
        Ok(self.build_tile_data(z, x, y, &md, &roots, &cached_dirs))
    }

    pub fn load_tile_at(&self, lat: f64, lon: f64) -> Result<MuninTileData, String> {
        let (x, y) = latlon_to_tile(lat, lon, MUNIN_TILE_ZOOM);
        self.load_tile(MUNIN_TILE_ZOOM, x, y)
    }

    /// Fetch (or load from memory/disk cache) a batch of `style=57` metadata tiles concurrently.
    ///
    /// Returns decoded `MuninTileData` for every tile that has Look Around coverage; empty or
    /// 404 tiles (parks, rivers, uncovered regions) are silently omitted and cached as empty in
    /// memory so subsequent map pans never re-query them.
    pub fn load_tiles_batch(&self, coords: &[(u32, u32, u32)]) -> Vec<MuninTileData> {
        let roots = self.archive_roots.lock().unwrap().clone();
        let cache_dir = self.cache_dir.clone();
        let http = self.http.clone();

        // Filter out already-known empty tiles; reuse already-cached tiles immediately.
        let mut to_fetch = Vec::new();
        let mut ready: Vec<(u32, u32, u32, Arc<MetadataTile>)> = Vec::new();
        {
            let mem = self.tile_mem_cache.lock().unwrap();
            for &(z, x, y) in coords {
                if let Some(entry) = mem.get(&(z, x, y)) {
                    if !entry.panos.is_empty() {
                        ready.push((z, x, y, entry.clone()));
                    }
                } else {
                    to_fetch.push((z, x, y));
                }
            }
        }

        if !to_fetch.is_empty() {
            let fetched: Vec<(u32, u32, u32, Option<MetadataTile>)> =
                self.runtime.block_on(async move {
                    let sem = Arc::new(tokio::sync::Semaphore::new(16));
                    let mut set = tokio::task::JoinSet::new();
                    for (z, x, y) in to_fetch {
                        let sem = sem.clone();
                        let http = http.clone();
                        let cache_dir = cache_dir.clone();
                        set.spawn(async move {
                            let _permit = sem.acquire_owned().await.ok();
                            let disk_path =
                                cache_dir.join("tiles").join(format!("{z}_{x}_{y}.pb"));
                            let raw = if let Ok(bytes) = std::fs::read(&disk_path)
                                && !bytes.is_empty()
                            {
                                Some(bytes)
                            } else if let Ok(bytes) = fetch_style57_bytes(&http, z, x, y).await {
                                if !bytes.is_empty() {
                                    write_atomic_once(&disk_path, &bytes);
                                    Some(bytes)
                                } else {
                                    None
                                }
                            } else {
                                None
                            };
                            let parsed = raw.and_then(|b| parse_metadata(&b).ok());
                            (z, x, y, parsed)
                        });
                    }
                    let mut results = Vec::new();
                    while let Some(res) = set.join_next().await {
                        if let Ok(item) = res {
                            results.push(item);
                        }
                    }
                    results
                });

            let mut mem = self.tile_mem_cache.lock().unwrap();
            for (z, x, y, parsed) in fetched {
                match parsed {
                    Some(md) if !md.panos.is_empty() => {
                        let arc = Arc::new(md);
                        mem.insert((z, x, y), arc.clone());
                        ready.push((z, x, y, arc));
                    }
                    _ => {
                        // Cache negative result in memory so panning back never re-queries.
                        mem.insert((z, x, y), Arc::new(MetadataTile::default()));
                    }
                }
            }
        }

        let cached_dirs = self.cached_pano_dir_names();
        let mut out = Vec::with_capacity(ready.len());
        for (z, x, y, md) in ready {
            out.push(self.build_tile_data(z, x, y, &md, &roots, &cached_dirs));
        }
        out
    }

    fn build_tile_data(
        &self,
        z: u32,
        x: u32,
        y: u32,
        md: &MetadataTile,
        roots: &[PathBuf],
        cached_dirs: &HashSet<String>,
    ) -> MuninTileData {
        let local_ids = self.collect_local_pano_ids(z, x, y, roots);
        let mut stops = Vec::with_capacity(md.panos.len());
        for p in &md.panos {
            let (lat, lon) = geocode(p.tp_x, p.tp_y, z, x as u64, y as u64);
            let bt = md.build_table_for(p);
            let build_id = bt.map_or(0, |b| b.build_id);
            let min_lod = bt.map_or(2, |b| b.min_lod as u32);
            let max_lod = bt.map_or(7, |b| b.max_lod as u32);
            let ori = decode_rig_orientation(lat, lon, p.tp_yaw, p.tp_pitch, p.tp_roll);
            let faces: Vec<FaceCalibration> = (0..6)
                .map(|f| md.camera_profile_for(p, f).into())
                .collect();
            let has_local = local_ids.contains(&p.imdata_id)
                || (!cached_dirs.is_empty()
                    && cached_dirs.contains(&format!("{}_{}", p.imdata_id, build_id))
                    && self.has_cached_pano(p.imdata_id, build_id, min_lod));
            stops.push(MuninStop {
                imdata_id: p.imdata_id,
                build_id,
                timestamp_ms: p.timestamp_ms,
                captured_iso: iso_timestamp(p.timestamp_ms),
                tile_z: z,
                tile_x: x,
                tile_y: y,
                lat,
                lon,
                heading_deg: ori.heading_deg,
                pitch_deg: ori.pitch_deg,
                roll_deg: ori.roll_deg,
                enu_to_rig: ori.enu_to_rig.to_vec(),
                min_lod,
                max_lod,
                faces,
                has_local_imagery: has_local,
            });
        }
        stops.sort_by(|a, b| {
            b.timestamp_ms
                .cmp(&a.timestamp_ms)
                .then_with(|| a.imdata_id.cmp(&b.imdata_id))
        });
        MuninTileData { z, x, y, stops }
    }

    /// Fetch and decode all 6 cubemap faces for a panorama at `lod` concurrently.
    ///
    /// Checks offline `tools/look-around/` folders first, then the persistent disk cache under
    /// `~/Library/Caches/local.lookaround.app/MuninCache/panos/`, and finally streams freshly
    /// signed HEIC faces from `gspe72-ssl.ls.apple.com` (saving them write-once to disk cache).
    pub fn fetch_pano_faces(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
        lod: u32,
    ) -> Result<Vec<MuninDecodedFace>, String> {
        let roots = self.archive_roots.lock().unwrap().clone();
        let cache_dir = self.cache_dir.clone();
        let http = self.http.clone();

        self.runtime.block_on(async move {
            let mut set = tokio::task::JoinSet::new();
            for face in 0..6u32 {
                let http = http.clone();
                let cache_dir = cache_dir.clone();
                let roots = roots.clone();
                set.spawn(async move {
                    fetch_and_decode_face(
                        &http, &cache_dir, &roots, imdata_id, build_id, tile_z, tile_x, tile_y,
                        face, lod,
                    )
                    .await
                });
            }
            let mut decoded = Vec::with_capacity(6);
            while let Some(res) = set.join_next().await {
                match res {
                    Ok(Ok(face_img)) => decoded.push(face_img),
                    Ok(Err(e)) => return Err(e),
                    Err(e) => return Err(format!("face task panicked: {e}")),
                }
            }
            decoded.sort_by_key(|f| f.face);
            Ok(decoded)
        })
    }

    fn fetch_pano_mesh_raw(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
    ) -> Result<Vec<u8>, String> {
        let roots = self.archive_roots.lock().unwrap().clone();
        let cache_dir = self.cache_dir.clone();
        let http = self.http.clone();

        self.runtime.block_on(async move {
            for root in &roots {
                let p = root
                    .join(format!("{tile_z}_{tile_x}_{tile_y}"))
                    .join(imdata_id.to_string())
                    .join("mesh.mcp4");
                if let Ok(b) = std::fs::read(&p)
                    && b.starts_with(b"MCP4")
                {
                    return Ok(b);
                }
            }
            let cache_path = cache_dir
                .join("panos")
                .join(format!("{imdata_id}_{build_id}"))
                .join("mesh.mcp4");
            if let Ok(b) = std::fs::read(&cache_path)
                && b.starts_with(b"MCP4")
            {
                return Ok(b);
            }
            if build_id == 0 {
                return Err(format!("missing build_id for mesh {imdata_id}"));
            }
            let path = mesh_path(imdata_id, build_id);
            let b = fetch_signed_bytes(&http, &path, DEFAULT_TTL_SECS).await?;
            if b.starts_with(b"MCP4") {
                write_atomic_once(&cache_path, &b);
            }
            Ok(b)
        })
    }

    /// Fetch (or load from local archive / disk cache) and decode the `MCP4` depth metadata
    /// (`la_data` WGS-84 origin, altitude, 180-azimuth curve) for a panorama.
    pub fn fetch_pano_mesh_info(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
    ) -> Result<Mcp4Pose, String> {
        let bytes = self.fetch_pano_mesh_raw(imdata_id, build_id, tile_z, tile_x, tile_y)?;
        #[cfg(target_os = "macos")]
        {
            parse_mcp4_pose(&bytes).ok_or_else(|| "failed to decode MCP4 mesh".to_string())
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = bytes;
            Err("MCP4 LZFSE decoding requires macOS".to_string())
        }
    }

    /// Fetch (or load from local archive / disk cache) and decode the full 6-face `MCP4`
    /// `CHNK` Edgebreaker 3D triangle mesh in metric local ENU coordinates.
    pub fn fetch_pano_mesh(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
    ) -> Result<crate::mcp4_mesh::Mcp4Mesh, String> {
        let bytes = self.fetch_pano_mesh_raw(imdata_id, build_id, tile_z, tile_x, tile_y)?;
        crate::mcp4_mesh::parse_mcp4_mesh(&bytes)
            .ok_or_else(|| "failed to decode MCP4 Edgebreaker 3D mesh".to_string())
    }

    /// Export a panorama's decoded `MCP4` 3D mesh as both Wavefront `.obj` and RGB-colored
    /// `.ply` (vertex colors sampled from the decoded cubemap faces at `lod`) into `out_dir`.
    /// Returns the written `.ply` path.
    #[allow(clippy::too_many_arguments)]
    pub fn export_pano_mesh_files(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
        lod: u32,
        calibrations: &[FaceCalibration],
        out_dir: &Path,
    ) -> Result<PathBuf, String> {
        let mesh = self.fetch_pano_mesh(imdata_id, build_id, tile_z, tile_x, tile_y)?;
        let decoded_faces = self
            .fetch_pano_faces(imdata_id, build_id, tile_z, tile_x, tile_y, lod)
            .ok();
        let colors = decoded_faces.as_ref().map(|faces| {
            let refs: Vec<(u32, u32, u32, &[u8])> = faces
                .iter()
                .map(|f| (f.face, f.width, f.height, f.rgba_bytes.as_slice()))
                .collect();
            mesh.sample_vertex_colors(&refs, calibrations)
        });
        std::fs::create_dir_all(out_dir)
            .map_err(|e| format!("create {}: {e}", out_dir.display()))?;
        let stem = format!("lookaround_{imdata_id}");
        let obj_path = out_dir.join(format!("{stem}.obj"));
        let ply_path = out_dir.join(format!("{stem}.ply"));
        mesh.write_obj(&obj_path)?;
        mesh.write_ply(&ply_path, colors.as_deref())?;
        Ok(ply_path)
    }

    fn get_or_fetch_metadata_tile(
        &self,
        z: u32,
        x: u32,
        y: u32,
    ) -> Result<Arc<MetadataTile>, String> {
        if let Some(cached) = self.tile_mem_cache.lock().unwrap().get(&(z, x, y)).cloned() {
            if cached.panos.is_empty() {
                return Err(format!("No Look Around coverage in tile {z}/{x}/{y}"));
            }
            return Ok(cached);
        }
        let disk_path = self.cache_dir.join("tiles").join(format!("{z}_{x}_{y}.pb"));
        let raw = if let Ok(bytes) = std::fs::read(&disk_path)
            && !bytes.is_empty()
        {
            bytes
        } else {
            let http = self.http.clone();
            let bytes = self
                .runtime
                .block_on(async move { fetch_style57_bytes(&http, z, x, y).await })?;
            write_atomic_once(&disk_path, &bytes);
            bytes
        };
        let parsed = Arc::new(parse_metadata(&raw)?);
        if parsed.panos.is_empty() {
            return Err(format!("No Look Around coverage in tile {z}/{x}/{y}"));
        }
        self.tile_mem_cache
            .lock()
            .unwrap()
            .insert((z, x, y), parsed.clone());
        Ok(parsed)
    }

    fn collect_local_pano_ids(
        &self,
        z: u32,
        x: u32,
        y: u32,
        roots: &[PathBuf],
    ) -> HashSet<u64> {
        let mut ids = HashSet::new();
        for root in roots {
            let tile_dir = root.join(format!("{z}_{x}_{y}"));
            let Ok(entries) = std::fs::read_dir(tile_dir) else {
                continue;
            };
            for entry in entries.flatten() {
                if let Some(name) = entry.file_name().to_str()
                    && let Ok(id) = name.parse::<u64>()
                    && entry.path().is_dir()
                {
                    ids.insert(id);
                }
            }
        }
        ids
    }

    fn cached_pano_dir_names(&self) -> HashSet<String> {
        let mut names = HashSet::new();
        let Ok(entries) = std::fs::read_dir(self.cache_dir.join("panos")) else {
            return names;
        };
        for entry in entries.flatten() {
            if let Some(s) = entry.file_name().to_str() {
                names.insert(s.to_owned());
            }
        }
        names
    }

    fn has_cached_pano(&self, imdata_id: u64, build_id: u64, lod: u32) -> bool {
        let dir = self
            .cache_dir
            .join("panos")
            .join(format!("{imdata_id}_{build_id}"));
        (0..6).all(|f| dir.join(format!("face{f}_lod{lod}.heic")).is_file())
    }
}

fn default_munin_cache_dir() -> PathBuf {
    dirs::cache_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("local.lookaround.app")
        .join("MuninCache")
}

fn write_atomic_once(path: &Path, bytes: &[u8]) {
    if path.exists() {
        return;
    }
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension(format!("tmp.{}", rand::random::<u32>()));
    if std::fs::write(&tmp, bytes).is_ok() {
        let _ = std::fs::rename(&tmp, path);
    }
}

#[allow(clippy::too_many_arguments)]
async fn fetch_and_decode_face(
    client: &reqwest::Client,
    cache_dir: &Path,
    roots: &[PathBuf],
    imdata_id: u64,
    build_id: u64,
    tile_z: u32,
    tile_x: u32,
    tile_y: u32,
    face: u32,
    lod: u32,
) -> Result<MuninDecodedFace, String> {
    let heic_name = format!("face{face}_lod{lod}.heic");
    let jpg_name = format!("face{face}_lod{lod}.jpg");

    // 1. Check offline exported archives first (supports full offline viewing).
    for root in roots {
        let pano_dir = root
            .join(format!("{tile_z}_{tile_x}_{tile_y}"))
            .join(imdata_id.to_string());
        for candidate in [&heic_name, &jpg_name] {
            let p = pano_dir.join(candidate);
            if let Ok(bytes) = std::fs::read(&p)
                && !bytes.is_empty()
                && let Some((rgba, w, h)) = decode_jpeg_rgba(&bytes)
            {
                return Ok(MuninDecodedFace {
                    face,
                    lod,
                    width: w as u32,
                    height: h as u32,
                    rgba_bytes: rgba,
                    from_cache: true,
                });
            }
        }
    }

    // 2. Check persistent disk cache.
    let cache_path = cache_dir
        .join("panos")
        .join(format!("{imdata_id}_{build_id}"))
        .join(&heic_name);
    if let Ok(bytes) = std::fs::read(&cache_path)
        && !bytes.is_empty()
        && let Some((rgba, w, h)) = decode_jpeg_rgba(&bytes)
    {
        return Ok(MuninDecodedFace {
            face,
            lod,
            width: w as u32,
            height: h as u32,
            rgba_bytes: rgba,
            from_cache: true,
        });
    }

    // 3. Stream freshly signed HEIC from Apple's Look Around CDN.
    if build_id == 0 {
        return Err(format!("missing build_id for pano {imdata_id}"));
    }
    let path = face_path(imdata_id, build_id, face, lod);
    let bytes = fetch_signed_bytes(client, &path, DEFAULT_TTL_SECS).await?;
    let (rgba, w, h) = decode_jpeg_rgba(&bytes)
        .ok_or_else(|| format!("ImageIO failed to decode face {face} LOD {lod}"))?;
    write_atomic_once(&cache_path, &bytes);
    Ok(MuninDecodedFace {
        face,
        lod,
        width: w as u32,
        height: h as u32,
        rgba_bytes: rgba,
        from_cache: false,
    })
}

pub async fn fetch_style57_bytes(
    client: &reqwest::Client,
    z: u32,
    x: u32,
    y: u32,
) -> Result<Vec<u8>, String> {
    let url = format!("https://{GSPE76}/api/tile");
    let token = style57_auth_token();
    let mut last_err = String::new();
    for attempt in 0..3 {
        let req = client
            .get(&url)
            .header("User-Agent", UA)
            .header("Accept", "*/*")
            .header("Accept-Language", "en-US,en;q=0.9")
            .header("Accept-Encoding", "gzip")
            .header("Maps-Tile-Style", "style=57&size=2&scale=0&v=0&preflight=2")
            .header("Maps-Tile-X", x.to_string())
            .header("Maps-Tile-Z", z.to_string())
            .header("Maps-Tile-Y", y.to_string())
            .header("Maps-Auth-Token", &token);
        match req.send().await {
            Ok(resp) if resp.status().is_success() => {
                let raw = resp.bytes().await.map_err(|e| e.to_string())?;
                let data = if raw.starts_with(&[0x1f, 0x8b]) {
                    let mut dec = GzDecoder::new(raw.as_ref());
                    let mut out = Vec::new();
                    dec.read_to_end(&mut out).map_err(|e| e.to_string())?;
                    out
                } else {
                    raw.to_vec()
                };
                return Ok(data);
            }
            Ok(resp) if resp.status().as_u16() == 404 || resp.status().as_u16() == 204 => {
                return Err(format!("No Look Around coverage in tile {z}/{x}/{y}"));
            }
            Ok(resp) => last_err = format!("HTTP {} for style=57 tile {z}/{x}/{y}", resp.status()),
            Err(e) => last_err = e.to_string(),
        }
        tokio::time::sleep(Duration::from_millis(300 * (attempt + 1))).await;
    }
    Err(last_err)
}

pub async fn fetch_signed_bytes(
    client: &reqwest::Client,
    path: &str,
    ttl_secs: u64,
) -> Result<Vec<u8>, String> {
    let mut last_err = String::new();
    for attempt in 0..3 {
        let url = signed_mnn_url(path, ttl_secs);
        match client
            .get(&url)
            .header("User-Agent", UA)
            .header("Accept", "*/*")
            .header("Accept-Language", "en-US,en;q=0.9")
            .header("Accept-Encoding", "gzip")
            .send()
            .await
        {
            Ok(resp) if resp.status().is_success() => {
                let raw = resp.bytes().await.map_err(|e| e.to_string())?;
                let data = if raw.starts_with(&[0x1f, 0x8b]) {
                    let mut dec = GzDecoder::new(raw.as_ref());
                    let mut out = Vec::new();
                    dec.read_to_end(&mut out).map_err(|e| e.to_string())?;
                    out
                } else {
                    raw.to_vec()
                };
                if !data.is_empty() {
                    return Ok(data);
                }
                last_err = format!("empty body for {path}");
            }
            Ok(resp) => last_err = format!("HTTP {} for {path}", resp.status()),
            Err(e) => last_err = e.to_string(),
        }
        tokio::time::sleep(Duration::from_millis(300 * (attempt + 1))).await;
    }
    Err(last_err)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn style57_token_matches_device_har() {
        assert_eq!(
            style57_auth_token(),
            "w31CPGRO/n7BsFPh8X7kZnFG0LDj9pAuR8nTtH3xhH8="
        );
    }

    #[test]
    fn pano_sharding_and_geocode_match_ground_truth() {
        assert_eq!(pano_segments(10437524704392950832), "1043/7524/7043/9295/0832");
        let (lat, lon) = geocode(4148, 7230, 17, 65418, 43712);
        assert!((lat - 51.288446).abs() < 1e-5);
        assert!((lon - (-0.323401)).abs() < 1e-5);
    }

    #[test]
    fn camera_profile_lookup_indexes_by_position_not_face_field() {
        let mut md = MetadataTile::default();
        // Build 0 (2026, 105°/17.5°) at indices 0..6, Build 1 (2019, 92.5°/15.75°) at indices 6..12.
        for f in 0..6u32 {
            md.cameras.push(CameraProfile::default_for_face(f, true));
        }
        for f in 0..6u32 {
            md.cameras.push(CameraProfile::default_for_face(f, false));
        }
        let pano_2019 = Pano {
            imdata_id: 7834326478505029379,
            timestamp_ms: 1565880135000,
            build_table_index: 1,
            camera_indexes: vec![6, 7, 8, 9, 10, 11],
            tp_x: 5619,
            tp_y: 8038,
            tp_alt: 9319,
            tp_yaw: 1304,
            tp_pitch: 1652,
            tp_roll: 9037,
        };
        let f0 = md.camera_profile_for(&pano_2019, 0);
        assert!((f0.fov_h.to_degrees() - 92.5).abs() < 1e-6);
        assert!((f0.cy.to_degrees() - 15.75).abs() < 1e-6);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn orientation_matches_mcp4_ground_truth_matrices() {
        let repo = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .to_path_buf();
        let cases = [
            (
                "Sutton 2026",
                "tools/look-around/17_65466_43670/13061436854452084163/mesh.mcp4",
                [7890u64, 8018, 9346, 4398, 16172, 9899],
                81.77,
            ),
            (
                "Sutton 2019",
                "tools/look-around/17_65466_43670/7834326478505029379/mesh.mcp4",
                [5619u64, 8038, 9319, 1304, 1652, 9037],
                157.12,
            ),
        ];
        for (label, rel, tp, expected_hdg) in cases {
            let path = repo.join(rel);
            let Ok(bytes) = std::fs::read(&path) else {
                continue;
            };
            let pose = parse_mcp4_pose(&bytes).expect("parse mcp4");
            let ori = decode_rig_orientation(pose.lat, pose.lon, tp[3], tp[4], tp[5]);
            assert!(
                (ori.heading_deg - expected_hdg).abs() < 0.05,
                "{label}: heading {:.3} vs expected {expected_hdg}",
                ori.heading_deg
            );
            // Verify full 3x3 ENU rotation matches MCP4 columns to < 0.001 (~0.05°).
            let lat_r = pose.lat.to_radians();
            let lon_r = pose.lon.to_radians();
            let e = [-lon_r.sin(), lon_r.cos(), 0.0];
            let n = [
                -lat_r.sin() * lon_r.cos(),
                -lat_r.sin() * lon_r.sin(),
                lat_r.cos(),
            ];
            let u = [
                lat_r.cos() * lon_r.cos(),
                lat_r.cos() * lon_r.sin(),
                lat_r.sin(),
            ];
            let m = pose.face0_mat4;
            let c0 = [m[0], m[4], m[8]];
            let c1 = [m[1], m[5], m[9]];
            let c2 = [m[2], m[6], m[10]];
            let fwd_gt = [dot3(c0, e), dot3(c0, n), dot3(c0, u)];
            let right_gt = [dot3(c1, e), dot3(c1, n), dot3(c1, u)];
            let up_gt = [-dot3(c2, e), -dot3(c2, n), -dot3(c2, u)];
            let expected = [
                right_gt[0],
                right_gt[1],
                right_gt[2],
                up_gt[0],
                up_gt[1],
                up_gt[2],
                fwd_gt[0],
                fwd_gt[1],
                fwd_gt[2],
            ];
            for i in 0..9 {
                let diff = (ori.enu_to_rig[i] as f64 - expected[i]).abs();
                assert!(
                    diff < 0.001,
                    "{label}: enu_to_rig[{i}] diff={diff:.5} ({} vs {})",
                    ori.enu_to_rig[i],
                    expected[i]
                );
            }
        }
    }
}
