//! Apple 3D Maps / Flyover (`SPUTNIK_C3M`, `FLYOVER_METADATA`, `SPUTNIK_DSM_GLOBAL`,
//! `RASTER_SATELLITE_NIGHT`) pure-Rust decoder, live HTTPS client, multi-tile ENU stitcher,
//! and `.obj`/`.mtl`/`.png`/`.ply` exporter.
//!
//! Zero unvetted dependencies, zero external subprocesses.
//!
//! Formats implemented (verified against iOS 15.6.1 `VectorKit` & `GeoServices`):
//! - Global Flyover catalog discovery (`gspe35-ssl` `geo_manifest` → `gspe21-ssl` `altitude-XXXX.xml`)
//! - `style=52` `C3MM` v2.1 / v2.2 4D octree manifests (`(z, x, y, h)` + WGS84 altitude envelopes)
//! - `style=15` `C3M\x03` v3.7 3D photogrammetry tiles:
//!   - Block 0: Right-handed UEN (`+X=Up, +Y=East, +Z=North`) → WGS84 ECEF pose
//!   - Block 1: Embedded `512×512` `HEIC` (`0x0d`) / `JPEG` (`0x00`) bin-packed UV texture atlases
//!   - Block 2: 10/11-stream Rossignac Edgebreaker (`~2.1 bits/tri`) + zero-header analytical
//!     inverse-quadratic Huffman + dual-stack seam-aware 3D & UV parallelogram predictor
//! - `style=17` `SPUTNIK_DSM_GLOBAL` lossless 16-bit / 8-bit PNG + 12-byte WGS84 elevation trailer
//! - `style=33` `RASTER_SATELLITE_NIGHT` 8-bit grayscale Earth-at-Night city-lights tiles

use crate::lzma1::decompress_lzma_alone;
use crate::munin::ecef_to_lla;
use crate::satellite::{decode_jpeg_rgba, satellite_access_key};
use flate2::Compression;
use flate2::read::{GzDecoder, ZlibDecoder};
use flate2::write::ZlibEncoder;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::Semaphore;
use url::form_urlencoded;

const TILE_HOST: &str = "gspe11-ssl.ls.apple.com";
const RESOURCE_HOST: &str = "gspe21-ssl.ls.apple.com";
const MANIFEST_URL: &str = "https://gspe35-ssl.ls.apple.com/geo_manifest/dynamic/config?application=geod&application_version=1&country_code=GB&hardware=iPhone12,1&os=ios&os_build=19G82&os_version=15.6.1";
const USER_AGENT: &str = "19G82";
const DEFAULT_ALTITUDE_XML: &str = "altitude-1427.xml";
const DEFAULT_DSM_VERSION: u32 = 32;
const DEFAULT_NIGHT_VERSION: u32 = 4;
const MAX_CONCURRENT_FETCHES: usize = 16;

// WGS84 ellipsoid constants
const WGS84_A: f64 = 6_378_137.0;
const WGS84_F: f64 = 1.0 / 298.257_223_563;
const WGS84_E2: f64 = WGS84_F * (2.0 - WGS84_F);

// ---------------------------------------------------------------------------
// Public data models
// ---------------------------------------------------------------------------

/// A Flyover 3D coverage region parsed from Apple's `altitude-XXXX.xml`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FlyoverRegion {
    pub region_id: u32,
    pub version: u32,
    pub name: String,
    pub center_lat: f64,
    pub center_lon: f64,
    pub radius_m: f64,
    pub min_zoom: u32,
    pub max_zoom: u32,
    /// Optional `z=13` Slippy tile bounding box `(x_min, x_max, y_min, y_max)` derived from
    /// `meta_region="<z> <y_tms_min> <x_min> <y_count> <x_count>"`.
    pub z13_bounds: Option<(u32, u32, u32, u32)>,
}

/// 4D Flyover spatial tile key `(region, version, z, x, y, h)` where `x, y` are standard
/// Web Mercator Slippy coordinates and `h` is the vertical octree altitude slice (`0` = ground,
/// `1+` = tall skyscrapers > ~100 m).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct FlyoverTileKey {
    pub region_id: u32,
    pub version: u32,
    pub z: u32,
    pub x: u32,
    pub y: u32,
    pub h: u32,
}

/// One node entry discovered inside a `C3MM` v2.1 / v2.2 octree manifest.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct C3mmOctreeEntry {
    pub z: u32,
    /// Slippy tile X (`0 .. 2^z`).
    pub x: u32,
    /// Slippy tile Y (`0 .. 2^z`, top-down).
    pub y: u32,
    /// Vertical octree slice (`0` = ground, `1+` = upper skyscrapers).
    pub h: u32,
    /// Raw 16-bit child occupancy bitmask from chunk 1.
    pub child_mask: u16,
    /// Root WGS84 ellipsoidal height bounds (meters), when available.
    pub min_alt_m: f32,
    pub max_alt_m: f32,
}

/// Parsed `C3MM` v2.1 (regional root) or v2.2 (city `z=13` octree) manifest.
#[derive(Debug, Clone)]
pub struct C3mmManifest {
    pub version: u16,
    pub subversion: u16,
    pub root_zoom: u32,
    pub max_zoom: u32,
    pub level_ranges: Vec<(u8, u8)>,
    pub min_alt_m: f32,
    pub max_alt_m: f32,
    pub entries: Vec<C3mmOctreeEntry>,
}

/// Embedded texture atlas from `C3M\x03` Block 1.
#[derive(Debug, Clone)]
pub struct C3mAtlas {
    pub index: u32,
    /// Wire texture format (`0x00` = JPEG, `0x0d` = HEIF/HEIC, etc.).
    pub tex_fmt: u8,
    pub flags: u32,
    /// Raw encoded image bytes (typically `512×512` `ftypheic`).
    pub raw_bytes: Vec<u8>,
}

impl C3mAtlas {
    /// Decode this atlas to top-down RGBA (`4 * width * height` bytes) via macOS `ImageIO`.
    pub fn decode_rgba(&self) -> Option<(Vec<u8>, usize, usize)> {
        decode_jpeg_rgba(&self.raw_bytes)
    }
}

/// Decoded `C3M\x03` v3.7 3D photogrammetry tile.
#[derive(Debug, Clone)]
pub struct C3mTile {
    /// Unit rotation quaternion `(qx, qy, qz, qw)` from local right-handed UEN to WGS84 ECEF.
    pub quat_xyzw: [f64; 4],
    /// Geocentric WGS84 ECEF origin (meters).
    pub origin_ecef: [f64; 3],
    /// Geocentric WGS84 ECEF bounding box `[min_x, min_y, min_z, max_x, max_y, max_z]`.
    pub bbox_ecef: [f64; 6],
    /// Geodetic origin `(lat_deg, lon_deg, alt_wgs84_m)`.
    pub origin_lla: (f64, f64, f64),
    /// Unique 3D vertices in local right-handed UEN (`[up, east, north]` meters).
    pub vertices_uen: Vec<[f32; 3]>,
    /// Unique UV coordinates (`[u, v]` in `[0, 1]`, OpenGL bottom-up `V`).
    pub uvs: Vec<[f32; 2]>,
    /// Per-triangle vertex indices (`[v0, v1, v2]`).
    pub tri_verts: Vec<[u32; 3]>,
    /// Per-triangle UV indices (`[uv0, uv1, uv2]`).
    pub tri_uvs: Vec<[u32; 3]>,
    /// Per-triangle material/atlas index (`0 .. atlases.len()`).
    pub tri_materials: Vec<u32>,
    /// Embedded texture atlases (typically 2 × `512×512` `HEIC`).
    pub atlases: Vec<C3mAtlas>,
}

/// Render-ready per-material submesh in unified local East-North-Up (ENU) meters relative to a
/// scene anchor `(anchor_lat, anchor_lon, anchor_alt_wgs84)`.
#[derive(Debug, Clone)]
pub struct FlyoverSubmeshEnu {
    pub material_index: u32,
    /// Interleaved `[east, north, up]` meters (`3 * V` floats).
    pub positions_enu: Vec<f32>,
    /// Unit vertex normals `[nx, ny, nz]` (`3 * V` floats).
    pub normals_enu: Vec<f32>,
    /// UV coordinates `[u, v_metal]` (`2 * V` floats; `v_metal = 1.0 - v_opengl` for top-left Metal).
    pub uvs_metal: Vec<f32>,
    /// Triangle indices (`3 * T` u32s).
    pub indices: Vec<u32>,
}

/// Decoded `style=17` global WGS84 Digital Surface Model (`256×256` heightfield).
#[derive(Debug, Clone)]
pub struct DsmTile {
    pub width: u32,
    pub height: u32,
    pub bit_depth: u8,
    pub version: u8,
    pub min_elevation_m: f32,
    pub step_m: f32,
    /// WGS84 ellipsoidal heights in meters (`width * height` row-major top-down).
    pub heights_wgs84_m: Vec<f32>,
}

// ---------------------------------------------------------------------------
// Geodesy & Slippy / TMS tile math
// ---------------------------------------------------------------------------

#[inline]
pub fn lat_lon_to_slippy_tile(lat_deg: f64, lon_deg: f64, z: u32) -> (u32, u32) {
    let n = (1u64 << z) as f64;
    let x = (((lon_deg + 180.0) / 360.0) * n)
        .floor()
        .clamp(0.0, n - 1.0) as u32;
    let lat_rad = lat_deg.clamp(-85.051_128_78, 85.051_128_78).to_radians();
    let y = ((1.0 - (lat_rad.tan() + 1.0 / lat_rad.cos()).ln() / std::f64::consts::PI) * 0.5 * n)
        .floor()
        .clamp(0.0, n - 1.0) as u32;
    (x, y)
}

#[inline]
pub fn slippy_tile_center_lat_lon(z: u32, x: u32, y: u32) -> (f64, f64) {
    let n = (1u64 << z) as f64;
    let lon = ((x as f64 + 0.5) / n) * 360.0 - 180.0;
    let merc_y = std::f64::consts::PI * (1.0 - 2.0 * (y as f64 + 0.5) / n);
    let lat = merc_y.sinh().atan().to_degrees();
    (lat, lon)
}

/// Apple's tiled `Reg_z9_<x9>_<y9>` region ID formula: `(1 << 23) | (x_z9 << 9) | y_z9`.
#[inline]
pub fn region_id_for_lat_lon_z9(lat_deg: f64, lon_deg: f64) -> u32 {
    let (x9, y9) = lat_lon_to_slippy_tile(lat_deg, lon_deg, 9);
    (1u32 << 23) | ((x9 & 0x1FF) << 9) | (y9 & 0x1FF)
}

/// Convert geodetic `(lat_deg, lon_deg, alt_wgs84_m)` to WGS84 ECEF meters.
pub fn lla_to_ecef(lat_deg: f64, lon_deg: f64, alt_m: f64) -> [f64; 3] {
    let lat = lat_deg.to_radians();
    let lon = lon_deg.to_radians();
    let sin_lat = lat.sin();
    let cos_lat = lat.cos();
    let sin_lon = lon.sin();
    let cos_lon = lon.cos();
    let n = WGS84_A / (1.0 - WGS84_E2 * sin_lat * sin_lat).sqrt();
    [
        (n + alt_m) * cos_lat * cos_lon,
        (n + alt_m) * cos_lat * sin_lon,
        (n * (1.0 - WGS84_E2) + alt_m) * sin_lat,
    ]
}

/// Rotate vector `v` by unit quaternion `q = [qx, qy, qz, qw]`: `q * v * q^-1`.
#[inline]
pub fn quat_rotate(q: [f64; 4], v: [f64; 3]) -> [f64; 3] {
    let [qx, qy, qz, qw] = q;
    let [vx, vy, vz] = v;
    let tx = 2.0 * (qy * vz - qz * vy);
    let ty = 2.0 * (qz * vx - qx * vz);
    let tz = 2.0 * (qx * vy - qy * vx);
    [
        vx + qw * tx + (qy * tz - qz * ty),
        vy + qw * ty + (qz * tx - qx * tz),
        vz + qw * tz + (qx * ty - qy * tx),
    ]
}

/// Orthonormal ECEF → local East-North-Up (ENU) frame anchored at `(lat_deg, lon_deg, alt_m)`.
#[derive(Debug, Clone, Copy)]
pub struct EnuFrame {
    pub anchor_lla: (f64, f64, f64),
    pub anchor_ecef: [f64; 3],
    pub east_axis: [f64; 3],
    pub north_axis: [f64; 3],
    pub up_axis: [f64; 3],
}

impl EnuFrame {
    pub fn from_lla(lat_deg: f64, lon_deg: f64, alt_m: f64) -> Self {
        let lat = lat_deg.to_radians();
        let lon = lon_deg.to_radians();
        Self {
            anchor_lla: (lat_deg, lon_deg, alt_m),
            anchor_ecef: lla_to_ecef(lat_deg, lon_deg, alt_m),
            east_axis: [-lon.sin(), lon.cos(), 0.0],
            north_axis: [-lat.sin() * lon.cos(), -lat.sin() * lon.sin(), lat.cos()],
            up_axis: [lat.cos() * lon.cos(), lat.cos() * lon.sin(), lat.sin()],
        }
    }

    #[inline]
    pub fn ecef_to_enu(&self, ecef: [f64; 3]) -> [f32; 3] {
        let dx = ecef[0] - self.anchor_ecef[0];
        let dy = ecef[1] - self.anchor_ecef[1];
        let dz = ecef[2] - self.anchor_ecef[2];
        let e = dx * self.east_axis[0] + dy * self.east_axis[1] + dz * self.east_axis[2];
        let n = dx * self.north_axis[0] + dy * self.north_axis[1] + dz * self.north_axis[2];
        let u = dx * self.up_axis[0] + dy * self.up_axis[1] + dz * self.up_axis[2];
        [e as f32, n as f32, u as f32]
    }

    #[inline]
    pub fn enu_to_ecef(&self, enu: [f64; 3]) -> [f64; 3] {
        [
            self.anchor_ecef[0]
                + enu[0] * self.east_axis[0]
                + enu[1] * self.north_axis[0]
                + enu[2] * self.up_axis[0],
            self.anchor_ecef[1]
                + enu[0] * self.east_axis[1]
                + enu[1] * self.north_axis[1]
                + enu[2] * self.up_axis[1],
            self.anchor_ecef[2]
                + enu[0] * self.east_axis[2]
                + enu[1] * self.north_axis[2]
                + enu[2] * self.up_axis[2],
        ]
    }

    #[inline]
    pub fn enu_to_lla(&self, enu: [f64; 3]) -> (f64, f64, f64) {
        let ecef = self.enu_to_ecef(enu);
        ecef_to_lla(ecef[0], ecef[1], ecef[2])
    }

    #[inline]
    pub fn lla_to_enu(&self, lat_deg: f64, lon_deg: f64, alt_m: f64) -> [f32; 3] {
        self.ecef_to_enu(lla_to_ecef(lat_deg, lon_deg, alt_m))
    }
}

impl C3mTile {
    /// Transform all local UEN vertices of this tile into unified WGS84 ECEF meters.
    pub fn vertices_ecef(&self) -> Vec<[f64; 3]> {
        self.vertices_uen
            .iter()
            .map(|&v| {
                let r = quat_rotate(self.quat_xyzw, [v[0] as f64, v[1] as f64, v[2] as f64]);
                [
                    self.origin_ecef[0] + r[0],
                    self.origin_ecef[1] + r[1],
                    self.origin_ecef[2] + r[2],
                ]
            })
            .collect()
    }

    /// Transform this tile into render-ready per-material submeshes in `frame` ENU meters,
    /// splitting vertices cleanly across UV seams and computing smooth area-weighted normals.
    pub fn build_enu_submeshes(&self, frame: &EnuFrame) -> Vec<FlyoverSubmeshEnu> {
        let verts_enu: Vec<[f32; 3]> = self
            .vertices_uen
            .iter()
            .map(|&v| {
                let r = quat_rotate(self.quat_xyzw, [v[0] as f64, v[1] as f64, v[2] as f64]);
                frame.ecef_to_enu([
                    self.origin_ecef[0] + r[0],
                    self.origin_ecef[1] + r[1],
                    self.origin_ecef[2] + r[2],
                ])
            })
            .collect();

        // Compute smooth area-weighted per-unique-vertex normals across all triangles first
        // so UV chart seams don't produce dark hard creases on curved walls/roofs.
        let mut accum_normals = vec![[0.0f64; 3]; verts_enu.len()];
        for tri in &self.tri_verts {
            let i0 = tri[0] as usize;
            let i1 = tri[1] as usize;
            let i2 = tri[2] as usize;
            if i0 >= verts_enu.len() || i1 >= verts_enu.len() || i2 >= verts_enu.len() {
                continue;
            }
            let p0 = verts_enu[i0];
            let p1 = verts_enu[i1];
            let p2 = verts_enu[i2];
            let ax = (p1[0] - p0[0]) as f64;
            let ay = (p1[1] - p0[1]) as f64;
            let az = (p1[2] - p0[2]) as f64;
            let bx = (p2[0] - p0[0]) as f64;
            let by = (p2[1] - p0[1]) as f64;
            let bz = (p2[2] - p0[2]) as f64;
            let nx = ay * bz - az * by;
            let ny = az * bx - ax * bz;
            let nz = ax * by - ay * bx;
            for &idx in &[i0, i1, i2] {
                accum_normals[idx][0] += nx;
                accum_normals[idx][1] += ny;
                accum_normals[idx][2] += nz;
            }
        }
        let unit_normals: Vec<[f32; 3]> = accum_normals
            .into_iter()
            .map(|n| {
                let len = (n[0] * n[0] + n[1] * n[1] + n[2] * n[2]).sqrt();
                if len > 1e-12 {
                    [(n[0] / len) as f32, (n[1] / len) as f32, (n[2] / len) as f32]
                } else {
                    [0.0, 0.0, 1.0]
                }
            })
            .collect();

        type SubmeshBucket = (HashMap<(u32, u32), u32>, FlyoverSubmeshEnu);
        let num_mats = self.atlases.len().max(1);
        let mut buckets: Vec<SubmeshBucket> = (0..num_mats)
            .map(|m| {
                (
                    HashMap::new(),
                    FlyoverSubmeshEnu {
                        material_index: m as u32,
                        positions_enu: Vec::new(),
                        normals_enu: Vec::new(),
                        uvs_metal: Vec::new(),
                        indices: Vec::new(),
                    },
                )
            })
            .collect();

        for (t_idx, (&tv, &tu)) in self.tri_verts.iter().zip(self.tri_uvs.iter()).enumerate() {
            let mat = (*self.tri_materials.get(t_idx).unwrap_or(&0) as usize).min(num_mats - 1);
            let (dedup, sub) = &mut buckets[mat];
            for k in 0..3 {
                let vi = tv[k];
                let ui = tu[k];
                if (vi as usize) >= verts_enu.len() {
                    continue;
                }
                let out_idx = *dedup.entry((vi, ui)).or_insert_with(|| {
                    let idx = (sub.positions_enu.len() / 3) as u32;
                    sub.positions_enu.extend_from_slice(&verts_enu[vi as usize]);
                    sub.normals_enu.extend_from_slice(&unit_normals[vi as usize]);
                    let uv = self.uvs.get(ui as usize).copied().unwrap_or([0.0, 0.0]);
                    // Metal textures have top-left origin; C3M UVs are OpenGL bottom-up.
                    sub.uvs_metal.push(uv[0]);
                    sub.uvs_metal.push(1.0 - uv[1]);
                    idx
                });
                sub.indices.push(out_idx);
            }
        }

        buckets
            .into_iter()
            .map(|(_, sub)| sub)
            .filter(|sub| !sub.indices.is_empty())
            .collect()
    }
}

// ---------------------------------------------------------------------------
// Signed URL builders (reusing GeoServices Mode A AES-256-CBC signer)
// ---------------------------------------------------------------------------

fn sign_tile_path(path_and_query: &str, ttl_secs: u64) -> String {
    let key = satellite_access_key(path_and_query, ttl_secs);
    let encoded_key: String = form_urlencoded::byte_serialize(key.as_bytes()).collect();
    format!("https://{TILE_HOST}{path_and_query}&accessKey={encoded_key}")
}

/// Signed `style=52` (`FLYOVER_METADATA` / `C3MM`) URL.
pub fn signed_c3mm_url(
    region_id: u32,
    version: u32,
    z: u32,
    x: u32,
    y: u32,
    ttl_secs: u64,
) -> String {
    let pq = format!(
        "/tile?style=52&v={version}&region={region_id}&z={z}&x={x}&y={y}&h=0&preflight=2"
    );
    sign_tile_path(&pq, ttl_secs)
}

/// Signed `style=15` (`SPUTNIK_C3M` / `C3M\x03` v3.7) URL.
pub fn signed_c3m_url(key: FlyoverTileKey, ttl_secs: u64) -> String {
    let pq = format!(
        "/tile?style=15&v={}&region={}&z={}&x={}&y={}&h={}&preflight=2",
        key.version, key.region_id, key.z, key.x, key.y, key.h
    );
    sign_tile_path(&pq, ttl_secs)
}

/// Signed `style=17` (`SPUTNIK_DSM_GLOBAL`) URL.
pub fn signed_dsm_url(z: u32, x: u32, y: u32, ttl_secs: u64) -> String {
    let pq = format!(
        "/tile?style=17&size=1&scale=1&v={DEFAULT_DSM_VERSION}&z={z}&x={x}&y={y}&preflight=2"
    );
    sign_tile_path(&pq, ttl_secs)
}

/// Signed `style=33` (`RASTER_SATELLITE_NIGHT`) URL.
pub fn signed_night_url(z: u32, x: u32, y: u32, ttl_secs: u64) -> String {
    let pq = format!(
        "/tile?style=33&size=1&scale=1&v={DEFAULT_NIGHT_VERSION}&z={z}&x={x}&y={y}&preflight=2"
    );
    sign_tile_path(&pq, ttl_secs)
}

// ---------------------------------------------------------------------------
// altitude-XXXX.xml parser (zero external XML crate needed)
// ---------------------------------------------------------------------------

/// Extract the `altitude-<digits>.xml` resource filename from raw `geo_manifest/dynamic/config`
/// protobuf bytes.
pub fn extract_altitude_xml_name(manifest_bytes: &[u8]) -> Option<String> {
    let needle = b"altitude-";
    let mut start = 0;
    while let Some(rel) = manifest_bytes[start..]
        .windows(needle.len())
        .position(|w| w == needle)
    {
        let idx = start + rel;
        let tail = &manifest_bytes[idx..manifest_bytes.len().min(idx + 32)];
        if let Some(end) = tail.windows(4).position(|w| w == b".xml") {
            let name_bytes = &tail[..end + 4];
            if name_bytes
                .iter()
                .all(|&b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
            {
                return String::from_utf8(name_bytes.to_vec()).ok();
            }
        }
        start = idx + needle.len();
    }
    None
}

fn xml_attr<'a>(tag: &'a str, key: &str) -> Option<&'a str> {
    let pattern = format!("{key}=\"");
    let pos = tag.find(&pattern)?;
    let rest = &tag[pos + pattern.len()..];
    let end = rest.find('"')?;
    Some(&rest[..end])
}

/// Parse all Flyover `<trigger region="..." version="..." ...>` definitions from
/// `altitude-XXXX.xml`.
pub fn parse_altitude_xml_regions(xml: &str) -> Vec<FlyoverRegion> {
    let mut regions = Vec::new();
    let mut cursor = 0usize;
    while let Some(rel) = xml[cursor..].find("<trigger ") {
        let start = cursor + rel;
        let Some(end_rel) = xml[start..].find('>') else {
            break;
        };
        let tag = &xml[start..start + end_rel + 1];
        cursor = start + end_rel + 1;

        let Some(region_id) = xml_attr(tag, "region").and_then(|s| s.parse::<u32>().ok()) else {
            continue;
        };
        let Some(version) = xml_attr(tag, "version").and_then(|s| s.parse::<u32>().ok()) else {
            continue;
        };
        if region_id == 0 || version == 0 {
            continue;
        }
        let lat_rad = xml_attr(tag, "latitude")
            .and_then(|s| s.parse::<f64>().ok())
            .unwrap_or(0.0);
        let lon_rad = xml_attr(tag, "longitude")
            .and_then(|s| s.parse::<f64>().ok())
            .unwrap_or(0.0);
        let radius_m = xml_attr(tag, "radius")
            .and_then(|s| s.parse::<f64>().ok())
            .unwrap_or(50_000.0);
        let min_zoom = xml_attr(tag, "level")
            .and_then(|s| s.parse::<u32>().ok())
            .unwrap_or(13);
        let max_zoom = xml_attr(tag, "max_level")
            .and_then(|s| s.parse::<u32>().ok())
            .unwrap_or(20);
        let raw_name = xml_attr(tag, "name").unwrap_or("");
        let name = raw_name
            .replace("&#39;", "")
            .replace("&apos;", "")
            .trim()
            .to_string();

        // meta_region="<z> <y_tms_min> <x_min> <y_count> <x_count>"
        let z13_bounds = xml_attr(tag, "meta_region").and_then(|mr| {
            let nums: Vec<u32> = mr
                .split_whitespace()
                .filter_map(|t| t.parse::<u32>().ok())
                .collect();
            if nums.len() == 5 && nums[0] == 13 && nums[3] > 0 && nums[4] > 0 {
                let y_tms_min = nums[1];
                let x_min = nums[2];
                let y_count = nums[3];
                let x_count = nums[4];
                let max_idx = (1u32 << 13) - 1;
                let y_tms_max = y_tms_min.saturating_add(y_count - 1).min(max_idx);
                let y_slippy_min = max_idx.saturating_sub(y_tms_max);
                let y_slippy_max = max_idx.saturating_sub(y_tms_min);
                let x_max = x_min.saturating_add(x_count - 1).min(max_idx);
                Some((x_min, x_max, y_slippy_min, y_slippy_max))
            } else {
                None
            }
        });

        regions.push(FlyoverRegion {
            region_id,
            version,
            name: if name.is_empty() {
                format!("region_{region_id}")
            } else {
                name
            },
            center_lat: lat_rad.to_degrees(),
            center_lon: lon_rad.to_degrees(),
            radius_m,
            min_zoom,
            max_zoom,
            z13_bounds,
        });
    }
    regions
}

/// Find candidate Flyover regions covering `(lat_deg, lon_deg)`, ranked with modern `Reg_z9_*`
/// tiled regions (`region_id >= 8_388_608`) and tighter bounding boxes first.
pub fn find_regions_for_point(
    regions: &[FlyoverRegion],
    lat_deg: f64,
    lon_deg: f64,
) -> Vec<FlyoverRegion> {
    let (x13, y13) = lat_lon_to_slippy_tile(lat_deg, lon_deg, 13);
    let expected_z9 = region_id_for_lat_lon_z9(lat_deg, lon_deg);
    let mut hits: Vec<(u8, u64, FlyoverRegion)> = Vec::new();

    for r in regions {
        if r.region_id == expected_z9 {
            hits.push((0, 0, r.clone()));
            continue;
        }
        if let Some((xmin, xmax, ymin, ymax)) = r.z13_bounds {
            if x13 >= xmin && x13 <= xmax && y13 >= ymin && y13 <= ymax {
                let area = ((xmax - xmin + 1) as u64) * ((ymax - ymin + 1) as u64);
                let tier = if r.region_id >= (1 << 23) { 1 } else { 2 };
                hits.push((tier, area, r.clone()));
            }
        } else {
            let dlat = (r.center_lat - lat_deg) * 111_320.0;
            let dlon = (r.center_lon - lon_deg) * 111_320.0 * lat_deg.to_radians().cos().abs();
            let dist = (dlat * dlat + dlon * dlon).sqrt();
            if dist <= r.radius_m.min(150_000.0) {
                hits.push((3, dist as u64, r.clone()));
            }
        }
    }

    hits.sort_by_key(|(tier, metric, r)| (*tier, *metric, std::cmp::Reverse(r.version)));
    let mut seen = HashSet::new();
    hits.into_iter()
        .map(|(_, _, r)| r)
        .filter(|r| seen.insert(r.region_id))
        .collect()
}

// ---------------------------------------------------------------------------
// C3MM v2.1 / v2.2 Octree Manifest Parser (`style=52`)
// ---------------------------------------------------------------------------

#[inline]
fn rd_u16(b: &[u8], off: usize) -> Result<u16, String> {
    if off + 2 > b.len() {
        return Err(format!("truncated u16 at {off}"));
    }
    Ok(u16::from_le_bytes([b[off], b[off + 1]]))
}

#[inline]
fn rd_u32(b: &[u8], off: usize) -> Result<u32, String> {
    if off + 4 > b.len() {
        return Err(format!("truncated u32 at {off}"));
    }
    Ok(u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]]))
}

#[inline]
fn rd_i32(b: &[u8], off: usize) -> Result<i32, String> {
    Ok(rd_u32(b, off)? as i32)
}

#[inline]
fn rd_f32(b: &[u8], off: usize) -> Result<f32, String> {
    Ok(f32::from_bits(rd_u32(b, off)?))
}

#[inline]
fn rd_f64(b: &[u8], off: usize) -> Result<f64, String> {
    if off + 8 > b.len() {
        return Err(format!("truncated f64 at {off}"));
    }
    Ok(f64::from_le_bytes(b[off..off + 8].try_into().unwrap()))
}

struct RootDef {
    z: u32,
    y_tms: u32,
    x: u32,
    h: u32,
    min_alt: f32,
    max_alt: f32,
}

/// Walk `C3MM` chunk 1 DFS preorder octree matching `karo::media::buildSubTree` and
/// `C3mmArea::getEntryV2`.
#[allow(clippy::too_many_arguments)]
fn walk_c3mm_subtree(
    masks: &[u16],
    idx: &mut usize,
    z: u32,
    max_z: u32,
    y_tms: u32,
    x: u32,
    h: u32,
    min_alt: f32,
    max_alt: f32,
    out: &mut Vec<C3mmOctreeEntry>,
) {
    if *idx >= masks.len() {
        return;
    }
    let mask = masks[*idx];
    *idx += 1;

    let max_coord = (1u32 << z) - 1;
    let y_slippy = max_coord.saturating_sub(y_tms);
    out.push(C3mmOctreeEntry {
        z,
        x,
        y: y_slippy,
        h,
        child_mask: mask,
        min_alt_m: min_alt,
        max_alt_m: max_alt,
    });

    if z >= max_z {
        return;
    }

    // Verified from C3mmArea::getEntryV2 (0x19330aff0):
    // octant = ((h & 1) << 2) | ((y_tms & 1) << 1) | (x & 1)
    for oct in 0u32..8 {
        if ((mask >> (oct * 2)) & 1) != 0 {
            let dx = oct & 1;
            let dy_tms = (oct >> 1) & 1;
            let dh = (oct >> 2) & 1;
            let cz = z + 1;
            let cx = (x << 1) | dx;
            let cy_tms = (y_tms << 1) | dy_tms;
            let ch = (h << 1) | dh;
            if cz == max_z {
                // Leaf node still occupies 1 entry in masks[]
                let leaf_mask = if *idx < masks.len() {
                    let m = masks[*idx];
                    *idx += 1;
                    m
                } else {
                    0
                };
                let leaf_max = (1u32 << cz) - 1;
                out.push(C3mmOctreeEntry {
                    z: cz,
                    x: cx,
                    y: leaf_max.saturating_sub(cy_tms),
                    h: ch,
                    child_mask: leaf_mask,
                    min_alt_m: min_alt,
                    max_alt_m: max_alt,
                });
            } else {
                walk_c3mm_subtree(
                    masks, idx, cz, max_z, cy_tms, cx, ch, min_alt, max_alt, out,
                );
            }
        }
    }
}

/// Decode a `C3MM` v2.1 (`z=0` regional root) or v2.2 (`z=13` city octree) payload.
pub fn parse_c3mm(raw: &[u8]) -> Result<C3mmManifest, String> {
    if raw.len() < 12 || &raw[..4] != b"C3MM" {
        return Err("c3mm: invalid magic header".into());
    }
    let version = rd_u16(raw, 4)?;
    let subversion = rd_u16(raw, 6)?;
    let num_chunks = rd_u32(raw, 8)? as usize;
    if version != 2 {
        return Err(format!("c3mm: unsupported version {version}.{subversion}"));
    }

    let mut off = 12usize;
    let mut level_ranges = Vec::new();
    let mut root_zoom = 0u32;
    let mut max_zoom = 0u32;
    let mut roots: Vec<RootDef> = Vec::new();
    let mut masks: Vec<u16> = Vec::new();
    let mut global_min_alt = 0.0f32;
    let mut global_max_alt = 0.0f32;

    for _ in 0..num_chunks {
        if off + 10 > raw.len() {
            return Err(format!("c3mm: truncated chunk header at {off}"));
        }
        let chunk_type = raw[off];
        let total_size = rd_u32(raw, off + 1)? as usize;
        let is_lzma = raw[off + 5];
        let uncomp_size = rd_u32(raw, off + 6)? as usize;
        if total_size < 10 || off + total_size > raw.len() {
            return Err(format!(
                "c3mm: invalid chunk size {total_size} at {off} (len={})",
                raw.len()
            ));
        }
        let payload = &raw[off + 10..off + total_size];
        off += total_size;

        let decoded_buf: Vec<u8>;
        let dec: &[u8] = if is_lzma != 0 {
            decoded_buf = decompress_lzma_alone(payload, Some(uncomp_size))?;
            &decoded_buf
        } else {
            payload
        };

        match chunk_type {
            4 => {
                // Level definitions: u8 count, then count * (u8 min_z, u8 max_z)
                if !dec.is_empty() {
                    let cnt = dec[0] as usize;
                    for i in 0..cnt {
                        let p = 1 + i * 2;
                        if p + 2 <= dec.len() {
                            level_ranges.push((dec[p], dec[p + 1]));
                        }
                    }
                }
            }
            0 => {
                // Root list: u8 z, i32 y_tms_base, i32 x_base, u8 max_z, u16 count, count * u32
                if dec.len() < 12 {
                    return Err("c3mm: chunk 0 too short".into());
                }
                root_zoom = dec[0] as u32;
                let y_tms_base = rd_i32(dec, 1)?;
                let x_base = rd_i32(dec, 5)?;
                max_zoom = dec[9] as u32;
                let count = rd_u16(dec, 10)? as usize;
                roots.clear();
                roots.reserve(count);
                for i in 0..count {
                    let p = 12 + i * 4;
                    if p + 4 > dec.len() {
                        break;
                    }
                    let packed = rd_u32(dec, p)?;
                    let y_tms = (y_tms_base + (packed >> 20) as i32).max(0) as u32;
                    let x = (x_base + ((packed >> 8) & 0xfff) as i32).max(0) as u32;
                    let h = packed & 0xff;
                    roots.push(RootDef {
                        z: root_zoom,
                        y_tms,
                        x,
                        h,
                        min_alt: 0.0,
                        max_alt: 0.0,
                    });
                }
            }
            1 => {
                // Octree occupancy bitmasks: u32 node_count, node_count * u16
                if dec.len() >= 4 {
                    let n = rd_u32(dec, 0)? as usize;
                    masks.clear();
                    masks.reserve(n);
                    for i in 0..n {
                        let p = 4 + i * 2;
                        if p + 2 > dec.len() {
                            break;
                        }
                        masks.push(rd_u16(dec, p)?);
                    }
                }
            }
            5 => {
                // Root WGS84 altitudes: f32 min_alt, f32 max_alt, u8 bits, count * (u16 lo, u16 hi)
                if dec.len() >= 9 {
                    global_min_alt = rd_f32(dec, 0)?;
                    global_max_alt = rd_f32(dec, 4)?;
                    let bits = (dec[8] & 0x1f) as u32;
                    let step = (global_max_alt - global_min_alt) / ((1u32 << bits) as f32);
                    for (i, r) in roots.iter_mut().enumerate() {
                        let p = 9 + i * 4;
                        if p + 4 <= dec.len() {
                            let lo = rd_u16(dec, p)? as f32;
                            let hi = rd_u16(dec, p + 2)? as f32;
                            r.min_alt = global_min_alt + lo * step;
                            r.max_alt = global_max_alt - hi * step;
                        }
                    }
                }
            }
            _ => {
                // Chunks 6 (propagated child bounds), 8 (sub-index directory), etc.
            }
        }
    }

    let mut entries = Vec::with_capacity(masks.len().max(roots.len()));
    if !masks.is_empty() {
        let mut cursor = 0usize;
        for r in &roots {
            walk_c3mm_subtree(
                &masks,
                &mut cursor,
                r.z,
                max_zoom,
                r.y_tms,
                r.x,
                r.h,
                r.min_alt,
                r.max_alt,
                &mut entries,
            );
        }
    } else {
        for r in &roots {
            let max_coord = (1u32 << r.z) - 1;
            entries.push(C3mmOctreeEntry {
                z: r.z,
                x: r.x,
                y: max_coord.saturating_sub(r.y_tms),
                h: r.h,
                child_mask: 0,
                min_alt_m: r.min_alt,
                max_alt_m: r.max_alt,
            });
        }
    }

    Ok(C3mmManifest {
        version,
        subversion,
        root_zoom,
        max_zoom,
        level_ranges,
        min_alt_m: global_min_alt,
        max_alt_m: global_max_alt,
        entries,
    })
}

// ---------------------------------------------------------------------------
// C3M\x03 v3.7 Edgebreaker + Analytical Huffman + Parallelogram Decoder
// ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct HuffNode {
    sym: i32, // >= 0 for leaf, -1 for internal
    weight: u32,
    child0: usize, // bit 0 (smaller weight, r = nodes[n-1])
    child1: usize, // bit 1 (larger weight, l = nodes[n-2])
}

struct HuffTrie {
    nodes: Vec<HuffNode>,
    root: usize,
}

/// Synthesize Apple's deterministic inverse-quadratic Huffman tree matching
/// `VectorKit` `_calcHuffmanEncodeTableInt` (`0x1932aca68`).
fn build_huffman_trie(p1: u32, p2: u32, p3: u32, n_sym: u16) -> Result<HuffTrie, String> {
    let n = n_sym as usize;
    if n == 0 {
        return Err("c3m: empty huffman alphabet".into());
    }
    let mut nodes = Vec::with_capacity(n * 2);
    let mut active: Vec<usize> = Vec::with_capacity(n);
    let mut cur = p2;
    for i in 0..n {
        let denom = p3.wrapping_add(cur.wrapping_mul(i as u32));
        let weight = u32::MAX.checked_div(denom).unwrap_or(0);
        nodes.push(HuffNode {
            sym: i as i32,
            weight,
            child0: 0,
            child1: 0,
        });
        active.push(i);
        cur = cur.wrapping_add(p1);
    }

    let mut len = n;
    while len > 1 {
        let r_idx = active[len - 1];
        let l_idx = active[len - 2];
        let w = nodes[l_idx].weight.wrapping_add(nodes[r_idx].weight);
        let p_idx = nodes.len();
        nodes.push(HuffNode {
            sym: -1,
            weight: w,
            child0: r_idx,
            child1: l_idx,
        });
        let mut j = len - 2;
        while j > 0 && nodes[active[j - 1]].weight < w {
            active[j] = active[j - 1];
            j -= 1;
        }
        active[j] = p_idx;
        len -= 1;
    }

    Ok(HuffTrie {
        nodes,
        root: active[0],
    })
}

/// Big-endian 32-bit word MSB-first bit reader matching `_decompress_list`, `_huffmanDecode`,
/// and `_edgebreaker_decompress`.
struct Be32BitReader<'a> {
    buf: &'a [u8],
    word_pos: usize,
    acc: u64,
    bits: u32,
}

impl<'a> Be32BitReader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self {
            buf,
            word_pos: 0,
            acc: 0,
            bits: 0,
        }
    }

    #[inline]
    fn refill(&mut self) {
        let b0 = *self.buf.get(self.word_pos).unwrap_or(&0);
        let b1 = *self.buf.get(self.word_pos + 1).unwrap_or(&0);
        let b2 = *self.buf.get(self.word_pos + 2).unwrap_or(&0);
        let b3 = *self.buf.get(self.word_pos + 3).unwrap_or(&0);
        self.word_pos += 4;
        let word = u32::from_be_bytes([b0, b1, b2, b3]) as u64;
        self.acc |= word << (32 - self.bits);
        self.bits += 32;
    }

    #[inline]
    fn read_bits(&mut self, n: u32) -> u32 {
        if n == 0 {
            return 0;
        }
        if self.bits < n {
            self.refill();
        }
        let val = (self.acc >> (64 - n)) as u32;
        self.acc <<= n;
        self.bits -= n;
        val
    }
}

/// Decode `count` signed `i16` residuals matching `VectorKit` `_huffmanDecode` (`0x1932acf6c`):
/// 1 sign bit first, followed by Huffman magnitude code `[0 .. n_sym)`.
fn huffman_decode_shorts(buf: &[u8], count: usize, trie: &HuffTrie) -> Vec<i16> {
    let mut br = Be32BitReader::new(buf);
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let sgn = br.read_bits(1);
        let mut idx = trie.root;
        while trie.nodes[idx].sym < 0 {
            let b = br.read_bits(1);
            idx = if b != 0 {
                trie.nodes[idx].child1
            } else {
                trie.nodes[idx].child0
            };
        }
        let mag = trie.nodes[idx].sym;
        let v = if sgn != 0 { -mag } else { mag };
        out.push(v as i16);
    }
    out
}

/// Unpack `count` unsigned `width`-bit integers from BE32 stream (`_decompress_list`).
fn decompress_bit_list(buf: &[u8], count: usize, width: u32) -> Vec<i32> {
    let mut br = Be32BitReader::new(buf);
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        out.push(br.read_bits(width) as i32);
    }
    out
}

#[inline]
fn c_next(c: i32) -> i32 {
    (c / 3) * 3 + (c + 1) % 3
}

#[inline]
fn c_prev(c: i32) -> i32 {
    (c / 3) * 3 + (c + 2) % 3
}

#[inline]
fn eb_link_opp(o_tab: &mut [i32], a: i32, b: i32) {
    if a >= 0 && (a as usize) < o_tab.len() {
        o_tab[a as usize] = b;
    }
    if b >= 0 && (b as usize) < o_tab.len() {
        o_tab[b as usize] = a;
    }
}

/// Exact translation of VectorKit `_close_star` (`0x1932a3b68`).
fn eb_close_star(o_tab: &mut [i32], v_tab: &mut [i32], start_c: i32, vert_id: i32) {
    let mut cur = start_c;
    let mut base = (cur / 3) * 3;
    let mut prev_c = base + (cur + 2) % 3;
    let mut opp = o_tab[prev_c as usize];
    while opp >= 0 && opp != start_c {
        v_tab[(base + (cur + 1) % 3) as usize] = vert_id;
        cur = opp;
        base = (cur / 3) * 3;
        prev_c = base + (cur + 2) % 3;
        opp = o_tab[prev_c as usize];
    }
    v_tab[(base + (cur + 1) % 3) as usize] = vert_id;
    eb_link_opp(o_tab, prev_c, start_c);
}

/// Exact translation of VectorKit `_read_boundary` (`0x1932a3c74`).
fn eb_read_boundary(o_tab: &[i32], v_tab: &mut [i32], start_c: i32, cur_v: &mut i32) {
    let mut c = c_next(start_c);
    let mut u: i32;
    loop {
        u = c_next(c);
        c = o_tab[u as usize];
        if c < 0 {
            break;
        }
    }
    loop {
        let base = (u / 3) * 3;
        v_tab[(base + (u + 1) % 3) as usize] = *cur_v;
        u = base + (u + 2) % 3;
        let mut opp = o_tab[u as usize];
        while opp >= 0 {
            let ob = (opp / 3) * 3;
            v_tab[(ob + (opp + 1) % 3) as usize] = *cur_v;
            u = ob + (opp + 2) % 3;
            opp = o_tab[u as usize];
        }
        *cur_v -= 1;
        let check_c = (u / 3) * 3 + (u + 1) % 3;
        if v_tab[check_c as usize] != -1 {
            break;
        }
    }
}

/// Exact translation of VectorKit `_edgebreaker_decompress` (`0x1932a34a0`).
/// Returns `(o_tab, v_tab, n_tris, n_verts)`.
fn edgebreaker_decompress(
    clers_stream: &[u8],
    meta_stream: &[u8],
    s5_bitlen: i32,
) -> Result<(Vec<i32>, Vec<i32>, usize, usize), String> {
    if s5_bitlen < 96 || (s5_bitlen as usize / 8) > meta_stream.len() {
        return Err(format!("c3m: invalid stream[5] bitlen {s5_bitlen}"));
    }
    let mut s5_pos = 0usize;
    let mut rem_bits = s5_bitlen;
    let n_tris = rd_i32(meta_stream, s5_pos)?;
    s5_pos += 4;
    rem_bits -= 32;
    if n_tris < 0 {
        return Err(format!("c3m: negative n_tris {n_tris}"));
    }
    let nt = n_tris as usize;
    let mut o_tab = vec![-1i32; nt * 3];
    let mut v_tab = vec![-1i32; nt * 3];

    while rem_bits > 0x7f {
        let a = rd_i32(meta_stream, s5_pos)?;
        let b = rd_i32(meta_stream, s5_pos + 4)?;
        s5_pos += 8;
        rem_bits -= 64;
        if a >= 0 && (a as usize) < o_tab.len() {
            o_tab[a as usize] = b;
        }
        if b >= 0 && (b as usize) < o_tab.len() {
            o_tab[b as usize] = a;
        }
    }

    let n_verts = rd_i32(meta_stream, s5_pos)?;
    let n_open_comps = rd_i32(meta_stream, s5_pos + 4)?;
    if n_verts < 0 || n_open_comps < 0 {
        return Err(format!(
            "c3m: invalid counts n_verts={n_verts} n_open={n_open_comps}"
        ));
    }

    let mut comp_starts = vec![0i32; nt.max(1)];
    let mut ops = vec![0u8; nt * 3 + 4];
    let mut op_idx = 0usize;
    let mut comp_count = 0i32;

    if n_open_comps == 0 && nt > 0 {
        ops[0] = b'P';
        op_idx = 1;
    }

    let mut br = Be32BitReader::new(clers_stream);
    let mut split_depth = 0i32;
    while op_idx < nt {
        if br.read_bits(1) == 0 {
            ops[op_idx] = b'C';
            op_idx += 1;
        } else {
            match br.read_bits(2) {
                0 => {
                    ops[op_idx] = b'S';
                    let corner_s = op_idx * 3 + 2;
                    if o_tab[corner_s] == -1 {
                        split_depth += 1;
                    }
                    op_idx += 1;
                }
                1 => {
                    ops[op_idx] = b'R';
                    op_idx += 1;
                }
                2 => {
                    ops[op_idx] = b'L';
                    op_idx += 1;
                }
                _ => {
                    ops[op_idx] = b'E';
                    op_idx += 1;
                    if split_depth < 1 {
                        comp_count += 1;
                        if op_idx < nt {
                            if comp_count < n_open_comps {
                                comp_starts[comp_count as usize] = op_idx as i32;
                            } else {
                                ops[op_idx] = b'P';
                                op_idx += 1;
                            }
                        }
                    } else {
                        split_depth -= 1;
                    }
                }
            }
        }
    }

    let mut e_stack = vec![0i32; (op_idx * 3).max(1)];
    let mut stack_top = 0usize;
    let mut cur_v = n_verts - 1;
    let mut t = (op_idx as i32) - 1;
    let mut open_rem = n_open_comps;

    while comp_count > 0 {
        comp_count -= 1;
        let mut last_c: i32 = -1;
        while comp_count >= open_rem || (comp_count >= 0 && t >= comp_starts[comp_count as usize]) {
            if t < 0 {
                break;
            }
            let op = ops[t as usize];
            let base = t * 3;
            match op {
                b'C' => {
                    eb_link_opp(&mut o_tab, last_c, base + 1);
                    let v_assign = cur_v;
                    cur_v -= 1;
                    eb_close_star(&mut o_tab, &mut v_tab, base + 2, v_assign);
                }
                b'L' => {
                    eb_link_opp(&mut o_tab, last_c, base + 1);
                }
                b'R' => {
                    eb_link_opp(&mut o_tab, last_c, base + 2);
                }
                b'S' => {
                    eb_link_opp(&mut o_tab, last_c, base + 1);
                    let c2 = base + 2;
                    let opp = o_tab[c2 as usize];
                    if opp == -1 && stack_top >= 1 {
                        stack_top -= 1;
                        let s = e_stack[stack_top];
                        eb_link_opp(&mut o_tab, c2, s);
                    } else if opp <= -2 {
                        let s = -opp;
                        eb_link_opp(&mut o_tab, c2, s);
                        let mut bc = c2;
                        loop {
                            bc = c_next(bc);
                            let next_o = o_tab[bc as usize];
                            if next_o < 0 {
                                break;
                            }
                            bc = next_o;
                        }
                        eb_read_boundary(&o_tab, &mut v_tab, bc, &mut cur_v);
                    }
                }
                b'E' => {
                    if last_c >= 1 {
                        e_stack[stack_top] = last_c;
                        stack_top += 1;
                    }
                }
                b'P' => {
                    eb_link_opp(&mut o_tab, last_c, base);
                    eb_close_star(&mut o_tab, &mut v_tab, base + 1, cur_v - 2);
                    eb_close_star(&mut o_tab, &mut v_tab, base + 2, cur_v - 1);
                    eb_close_star(&mut o_tab, &mut v_tab, base, cur_v);
                    cur_v -= 3;
                    comp_count -= 1;
                }
                _ => {}
            }
            last_c = base;
            t -= 1;
        }
        if open_rem != 0 {
            let start = comp_starts[comp_count as usize] * 3 + 1;
            eb_read_boundary(&o_tab, &mut v_tab, start, &mut cur_v);
            open_rem -= 1;
        }
    }

    if cur_v != -1 {
        return Err(format!(
            "c3m: edgebreaker vertex counter mismatch (cur_v={cur_v}, expected -1)"
        ));
    }

    Ok((o_tab, v_tab, nt, n_verts as usize))
}

#[inline]
fn unpack_abs_uv(
    raw_uv: &[[i16; 2]],
    out_uv: &mut [[i16; 2]],
    uv_count: &mut usize,
    v_tab: &[i32],
    uv_idx: &mut [i32],
    vert_to_uv: &mut [i32],
    corner: i32,
) {
    let base = (corner / 3) * 3;
    let c_p = base + (corner + 2) % 3;
    let c_n = base + (corner + 1) % 3;

    for &c in &[c_p, corner, c_n] {
        let id = *uv_count;
        if id < raw_uv.len() && id < out_uv.len() {
            out_uv[id] = raw_uv[id];
        }
        *uv_count = id + 1;
        uv_idx[c as usize] = id as i32;
    }
    for &c in &[c_p, corner, c_n] {
        let v = v_tab[c as usize] as usize;
        if v < vert_to_uv.len() {
            vert_to_uv[v] = uv_idx[c as usize];
        }
    }
}

#[inline]
fn unpack_vert_delta(
    raw_xyz: &[[i16; 3]],
    out_xyz: &mut [[i16; 3]],
    o_tab: &[i32],
    v_tab: &[i32],
    vert_visited: &mut [bool],
    corner: i32,
) {
    let v = v_tab[corner as usize] as usize;
    let opp = o_tab[corner as usize];
    let base = (opp / 3) * 3;
    let v_o = v_tab[opp as usize] as usize;
    let v_p = v_tab[(base + (opp + 2) % 3) as usize] as usize;
    let v_n = v_tab[(base + (opp + 1) % 3) as usize] as usize;
    for k in 0..3 {
        out_xyz[v][k] = out_xyz[v_n][k]
            .wrapping_add(out_xyz[v_p][k])
            .wrapping_sub(out_xyz[v_o][k].wrapping_add(raw_xyz[v][k]));
    }
    vert_visited[v] = true;
}

/// Decode a complete `C3M\x03` v3.7 3D photogrammetry tile (`style=15`).
pub fn parse_c3m(raw: &[u8]) -> Result<C3mTile, String> {
    if raw.len() < 6 || &raw[..4] != b"C3M\x03" {
        return Err("c3m: invalid magic header".into());
    }
    let _minor = raw[4];
    let num_blocks = raw[5] as usize;

    let mut quat_xyzw = [0.0f64, 0.0, 0.0, 1.0];
    let mut origin_ecef = [0.0f64; 3];
    let mut bbox_ecef = [0.0f64; 6];
    let mut atlases: Vec<C3mAtlas> = Vec::new();

    struct SubmeshHdr {
        eb_ver: u8,
        huf_a: (u32, u32, u32, u16),
        huf_b: (u32, u32, u32, u16),
        nt_hdr: u32,
        poff: usize,
        psz: usize,
    }
    let mut submesh_hdr: Option<SubmeshHdr> = None;

    let mut off = 6usize;
    for _ in 0..num_blocks {
        if off + 5 > raw.len() {
            return Err(format!("c3m: truncated block header at {off}"));
        }
        let bt = raw[off];
        let bsz = rd_u32(raw, off + 1)? as usize;
        if bsz < 5 || off + bsz > raw.len() {
            return Err(format!("c3m: invalid block size {bsz} at {off}"));
        }
        let body = &raw[off + 5..off + bsz];
        off += bsz;

        match bt {
            0 => {
                // Block 0: u32 hdr_type, 4*f64 quat, 3*f64 origin_ecef, 6*f64 bbox_ecef
                if body.len() < 4 + 13 * 8 {
                    return Err("c3m: block 0 too short".into());
                }
                for (i, dst) in quat_xyzw.iter_mut().enumerate() {
                    *dst = rd_f64(body, 4 + i * 8)?;
                }
                for (i, dst) in origin_ecef.iter_mut().enumerate() {
                    *dst = rd_f64(body, 36 + i * 8)?;
                }
                for (i, dst) in bbox_ecef.iter_mut().enumerate() {
                    *dst = rd_f64(body, 60 + i * 8)?;
                }
            }
            1 => {
                // Block 1: u32 num_mats, num_mats * 16B (<BHBIII)
                if body.len() < 4 {
                    return Err("c3m: block 1 too short".into());
                }
                let num_mats = rd_u32(body, 0)? as usize;
                for m in 0..num_mats {
                    let p = 4 + m * 16;
                    if p + 16 > body.len() {
                        break;
                    }
                    let tex_fmt = body[p + 3];
                    let tex_off = rd_u32(body, p + 4)? as usize;
                    let tex_sz = rd_u32(body, p + 8)? as usize;
                    let flags = rd_u32(body, p + 12)?;
                    let slice = if tex_off + tex_sz <= raw.len() {
                        raw[tex_off..tex_off + tex_sz].to_vec()
                    } else {
                        Vec::new()
                    };
                    atlases.push(C3mAtlas {
                        index: m as u32,
                        tex_fmt,
                        flags,
                        raw_bytes: slice,
                    });
                }
            }
            2 => {
                // Block 2: submesh directory -> Edgebreaker 49B header
                if body.len() < 7 {
                    return Err("c3m: block 2 too short".into());
                }
                let hsz = rd_u16(body, 5)? as usize;
                // `hsz` is inclusive of the 3-byte submesh record prefix (`type: u8, size: u16`)
                if 4 + hsz > body.len() || hsz < 52 {
                    return Err(format!("c3m: invalid block 2 header size {hsz}"));
                }
                let hdr = &body[7..4 + hsz];
                let eb_ver = hdr[0];
                let huf_a = (
                    rd_u32(hdr, 1)?,
                    rd_u32(hdr, 5)?,
                    rd_u32(hdr, 9)?,
                    rd_u16(hdr, 13)?,
                );
                let huf_b = (
                    rd_u32(hdr, 15)?,
                    rd_u32(hdr, 19)?,
                    rd_u32(hdr, 23)?,
                    rd_u16(hdr, 27)?,
                );
                let _nv_hdr = rd_u32(hdr, 29)?;
                let nt_hdr = rd_u32(hdr, 33)?;
                let _nm_s = rd_u32(hdr, 37)?;
                let poff = rd_u32(hdr, 41)? as usize;
                let psz = rd_u32(hdr, 45)? as usize;
                submesh_hdr = Some(SubmeshHdr {
                    eb_ver,
                    huf_a,
                    huf_b,
                    nt_hdr,
                    poff,
                    psz,
                });
            }
            _ => {}
        }
    }

    let sm = submesh_hdr.ok_or_else(|| "c3m: missing Block 2 submesh directory".to_string())?;
    let n_streams = if sm.eb_ver == 3 { 11usize } else { 10usize };
    if sm.poff + n_streams * 12 > raw.len() || sm.poff + sm.psz > raw.len() {
        return Err("c3m: submesh payload out of bounds".into());
    }

    let mut descs = Vec::with_capacity(n_streams);
    for i in 0..n_streams {
        let p = sm.poff + i * 12;
        descs.push((
            rd_u32(raw, p)? as usize,
            rd_u32(raw, p + 4)? as usize,
            rd_u32(raw, p + 8)?,
        ));
    }

    let trie_a = build_huffman_trie(sm.huf_a.0, sm.huf_a.1, sm.huf_a.2, sm.huf_a.3)?;
    let trie_b = build_huffman_trie(sm.huf_b.0, sm.huf_b.1, sm.huf_b.2, sm.huf_b.3)?;

    let mut cur = sm.poff + n_streams * 12;
    let mut streams: Vec<Vec<u8>> = Vec::with_capacity(n_streams);
    let mut uv_shorts: Vec<i16> = Vec::new();
    let mut xyz_shorts: Vec<i16> = Vec::new();

    for (idx, &(usz, csz, codec)) in descs.iter().enumerate() {
        if cur + csz > raw.len() {
            return Err(format!("c3m: stream[{idx}] out of bounds"));
        }
        let ch = &raw[cur..cur + csz];
        cur += csz;
        match codec {
            0 => {
                if idx == 6 {
                    uv_shorts = ch
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|&c| i16::from_le_bytes(c))
                        .collect();
                } else if idx == 7 {
                    xyz_shorts = ch
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|&c| i16::from_le_bytes(c))
                        .collect();
                }
                streams.push(ch.to_vec());
            }
            1 => {
                let dec = decompress_lzma_alone(ch, Some(usz))?;
                if idx == 6 {
                    uv_shorts = dec
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|&c| i16::from_le_bytes(c))
                        .collect();
                } else if idx == 7 {
                    xyz_shorts = dec
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|&c| i16::from_le_bytes(c))
                        .collect();
                }
                streams.push(dec);
            }
            3 => {
                let sh = huffman_decode_shorts(ch, usz / 2, if idx == 7 { &trie_b } else { &trie_a });
                if idx == 6 {
                    uv_shorts = sh;
                } else if idx == 7 {
                    xyz_shorts = sh;
                }
                streams.push(Vec::new());
            }
            other => {
                return Err(format!("c3m: unsupported stream[{idx}] codec {other}"));
            }
        }
    }

    // Parse Stream 0 (62 bytes): quantization parameters & counts (_ppred_decompress header)
    let s0 = &streams[0];
    if s0.len() < 62 {
        return Err(format!("c3m: stream[0] too short ({} B)", s0.len()));
    }
    let s5_bitlen = rd_i32(s0, 0)?;
    let scale = [rd_f64(s0, 4)?, rd_f64(s0, 12)?, rd_f64(s0, 20)?];
    let origin = [rd_f32(s0, 28)?, rd_f32(s0, 32)?, rd_f32(s0, 36)?];
    let uv_bits = s0[40] as u32;
    let num_uvs_alloc = rd_u32(s0, 41)? as usize;
    let _n_boundary_flags = rd_i32(s0, 45)?;
    let n_mat_charts = rd_i32(s0, 49)?;
    let mat_bits = s0[53] as u32;
    let _n_vert_boundary_flags = rd_u32(s0, 54)?;
    let n_seam_edges = rd_i32(s0, 58)?;

    if uv_bits == 0 || mat_bits == 0 || n_mat_charts < 0 || n_seam_edges < 0 {
        return Err("c3m: invalid stream[0] parameters".into());
    }

    // Stage B: Rossignac Edgebreaker connectivity
    let (o_tab, v_tab, n_tris, n_verts) = edgebreaker_decompress(&streams[2], &streams[5], s5_bitlen)?;
    if n_tris as u32 != sm.nt_hdr {
        return Err(format!(
            "c3m: triangle count mismatch (decoded={n_tris}, hdr={})",
            sm.nt_hdr
        ));
    }

    // Stage C: Seam-aware 3D & UV Parallelogram Prediction (_ppred_decompress)
    let mut mat_list = decompress_bit_list(&streams[4], n_mat_charts as usize, mat_bits);
    if n_mat_charts == 1 && n_tris > 1 {
        let m0 = *mat_list.first().unwrap_or(&0);
        mat_list.resize(n_tris, m0);
    }
    let vert_is_seam = decompress_bit_list(&streams[8], n_verts, 1);
    let edge_is_seam = decompress_bit_list(&streams[1], n_seam_edges as usize, 1);

    let raw_xyz: Vec<[i16; 3]> = (0..n_verts)
        .map(|i| {
            [
                *xyz_shorts.get(i * 3).unwrap_or(&0),
                *xyz_shorts.get(i * 3 + 1).unwrap_or(&0),
                *xyz_shorts.get(i * 3 + 2).unwrap_or(&0),
            ]
        })
        .collect();
    let raw_uv: Vec<[i16; 2]> = (0..num_uvs_alloc)
        .map(|i| {
            [
                *uv_shorts.get(i * 2).unwrap_or(&0),
                *uv_shorts.get(i * 2 + 1).unwrap_or(&0),
            ]
        })
        .collect();

    let mut out_xyz = vec![[0i16; 3]; n_verts];
    let mut out_uv = vec![[0i16; 2]; num_uvs_alloc.max(1)];
    let mut uv_idx = vec![0i32; n_tris * 3];
    let mut vert_visited = vec![false; n_verts];
    let mut vert_to_uv = vec![-1i32; n_verts];
    let mut tri_visited = vec![false; n_tris];
    let mut tri_mat = vec![0u32; n_tris];

    let mut chart_stack: Vec<i32> = Vec::with_capacity(n_tris * 3);
    let mut seam_stack: Vec<i32> = Vec::with_capacity(n_tris * 3);

    let mut edge_cursor = 0usize;
    let mut mat_cursor = 0usize;
    let mut uv_count = 0usize;
    let mut scan_tri = 0usize;

    loop {
        while scan_tri < n_tris && tri_visited[scan_tri] {
            scan_tri += 1;
        }
        if scan_tri >= n_tris {
            break;
        }

        let seed_c = (scan_tri * 3) as i32;
        chart_stack.clear();
        seam_stack.clear();
        chart_stack.push(seed_c);

        // Copy absolute quantized XYZ for seed triangle vertices
        let v_p = v_tab[c_prev(seed_c) as usize] as usize;
        let v_c = v_tab[seed_c as usize] as usize;
        let v_n = v_tab[c_next(seed_c) as usize] as usize;
        out_xyz[v_p] = raw_xyz[v_p];
        out_xyz[v_c] = raw_xyz[v_c];
        out_xyz[v_n] = raw_xyz[v_n];
        vert_visited[v_p] = true;
        vert_visited[v_c] = true;
        vert_visited[v_n] = true;

        unpack_abs_uv(
            &raw_uv,
            &mut out_uv,
            &mut uv_count,
            &v_tab,
            &mut uv_idx,
            &mut vert_to_uv,
            seed_c,
        );
        tri_visited[scan_tri] = true;
        tri_mat[scan_tri] = *mat_list.get(mat_cursor).unwrap_or(&0) as u32;
        mat_cursor += 1;

        while !chart_stack.is_empty() || !seam_stack.is_empty() {
            if chart_stack.is_empty() {
                let mut next_seed = None;
                while let Some(sc) = seam_stack.pop() {
                    if !tri_visited[(sc / 3) as usize] {
                        next_seed = Some(sc);
                        break;
                    }
                }
                let Some(sc) = next_seed else {
                    break;
                };
                vert_to_uv.fill(-1);
                let sv = v_tab[sc as usize] as usize;
                if !vert_visited[sv] {
                    unpack_vert_delta(
                        &raw_xyz,
                        &mut out_xyz,
                        &o_tab,
                        &v_tab,
                        &mut vert_visited,
                        sc,
                    );
                }
                unpack_abs_uv(
                    &raw_uv,
                    &mut out_uv,
                    &mut uv_count,
                    &v_tab,
                    &mut uv_idx,
                    &mut vert_to_uv,
                    sc,
                );
                let st = (sc / 3) as usize;
                tri_visited[st] = true;
                tri_mat[st] = *mat_list.get(mat_cursor).unwrap_or(&0) as u32;
                mat_cursor += 1;
                chart_stack.push(sc);
            }

            let c_start = chart_stack.pop().unwrap();
            let mut c = c_start;
            loop {
                let opp = o_tab[c as usize];
                if opp >= 0 && !tri_visited[(opp / 3) as usize] {
                    let c_p = c_prev(c);
                    let c_n = c_next(c);
                    let vp_seam = vert_is_seam[v_tab[c_p as usize] as usize] != 0;
                    let vn_seam = vert_is_seam[v_tab[c_n as usize] as usize] != 0;
                    let is_seam = if vp_seam && vn_seam {
                        let f = *edge_is_seam.get(edge_cursor).unwrap_or(&0);
                        edge_cursor += 1;
                        f != 0
                    } else {
                        false
                    };

                    if is_seam {
                        seam_stack.push(opp);
                    } else {
                        let v_opp = v_tab[opp as usize] as usize;
                        if !vert_visited[v_opp] {
                            unpack_vert_delta(
                                &raw_xyz,
                                &mut out_xyz,
                                &o_tab,
                                &v_tab,
                                &mut vert_visited,
                                opp,
                            );
                        }
                        let mut u_id = vert_to_uv[v_opp];
                        if u_id == -1 {
                            let o_back = o_tab[opp as usize];
                            let u_n = out_uv[uv_idx[c_next(o_back) as usize] as usize];
                            let u_p = out_uv[uv_idx[c_prev(o_back) as usize] as usize];
                            let u_o = out_uv[uv_idx[o_back as usize] as usize];
                            let id = uv_count;
                            if id < raw_uv.len() && id < out_uv.len() {
                                out_uv[id][0] = u_p[0]
                                    .wrapping_add(u_n[0])
                                    .wrapping_sub(u_o[0].wrapping_add(raw_uv[id][0]));
                                out_uv[id][1] = u_p[1]
                                    .wrapping_add(u_n[1])
                                    .wrapping_sub(u_o[1].wrapping_add(raw_uv[id][1]));
                            }
                            uv_count = id + 1;
                            u_id = id as i32;
                            vert_to_uv[v_opp] = u_id;
                        }
                        uv_idx[opp as usize] = u_id;
                        uv_idx[c_prev(opp) as usize] = uv_idx[c_n as usize];
                        uv_idx[c_next(opp) as usize] = uv_idx[c_p as usize];

                        let ot = (opp / 3) as usize;
                        tri_visited[ot] = true;
                        tri_mat[ot] = *mat_list.get(mat_cursor.saturating_sub(1)).unwrap_or(&0) as u32;
                        chart_stack.push(opp);
                    }
                }
                c = c_next(c);
                if c == c_start {
                    break;
                }
            }
        }
    }

    // Dequantize local UEN 3D vertices and UVs
    let vertices_uen: Vec<[f32; 3]> = out_xyz
        .iter()
        .map(|q| {
            [
                (origin[0] as f64 + scale[0] * q[0] as f64) as f32,
                (origin[1] as f64 + scale[1] * q[1] as f64) as f32,
                (origin[2] as f64 + scale[2] * q[2] as f64) as f32,
            ]
        })
        .collect();

    let uv_denom = ((1u32 << (uv_bits & 0x1f)) - 1) as f32;
    let uv_scale = 1.0 / uv_denom;
    let uvs: Vec<[f32; 2]> = out_uv[..uv_count.min(out_uv.len())]
        .iter()
        .map(|q| [q[0] as f32 * uv_scale, q[1] as f32 * uv_scale])
        .collect();

    let mut tri_verts = Vec::with_capacity(n_tris);
    let mut tri_uvs = Vec::with_capacity(n_tris);
    for t in 0..n_tris {
        let b = t * 3;
        tri_verts.push([v_tab[b] as u32, v_tab[b + 1] as u32, v_tab[b + 2] as u32]);
        tri_uvs.push([uv_idx[b] as u32, uv_idx[b + 1] as u32, uv_idx[b + 2] as u32]);
    }

    let origin_lla = ecef_to_lla(origin_ecef[0], origin_ecef[1], origin_ecef[2]);

    Ok(C3mTile {
        quat_xyzw,
        origin_ecef,
        bbox_ecef,
        origin_lla,
        vertices_uen,
        uvs,
        tri_verts,
        tri_uvs,
        tri_materials: tri_mat,
        atlases,
    })
}

// ---------------------------------------------------------------------------
// style=17 Global DSM (16-bit / 8-bit grayscale PNG + 12-byte Apple trailer)
// ---------------------------------------------------------------------------

fn paeth_predictor(a: u8, b: u8, c: u8) -> u8 {
    let a = a as i32;
    let b = b as i32;
    let c = c as i32;
    let p = a + b - c;
    let pa = (p - a).abs();
    let pb = (p - b).abs();
    let pc = (p - c).abs();
    if pa <= pb && pa <= pc {
        a as u8
    } else if pb <= pc {
        b as u8
    } else {
        c as u8
    }
}

/// Losslessly decode an Apple `style=17` `SPUTNIK_DSM_GLOBAL` PNG + 12-byte WGS84 elevation
/// trailer (`height_wgs84 = min_elevation_m + step_m * pixel_DN`).
pub fn parse_dsm_tile(raw: &[u8]) -> Result<DsmTile, String> {
    if raw.len() < 45 || &raw[..8] != b"\x89PNG\r\n\x1a\n" {
        return Err("dsm: invalid PNG signature".into());
    }
    let mut off = 8usize;
    let mut width = 0u32;
    let mut height = 0u32;
    let mut png_bit_depth = 0u8;
    let mut idat = Vec::new();
    let mut iend_after = None;

    while off + 12 <= raw.len() {
        let len = u32::from_be_bytes(raw[off..off + 4].try_into().unwrap()) as usize;
        let ctype = &raw[off + 4..off + 8];
        let data_start = off + 8;
        let data_end = data_start + len;
        if data_end + 4 > raw.len() {
            return Err("dsm: truncated PNG chunk".into());
        }
        match ctype {
            b"IHDR" if len >= 13 => {
                width = u32::from_be_bytes(raw[data_start..data_start + 4].try_into().unwrap());
                height =
                    u32::from_be_bytes(raw[data_start + 4..data_start + 8].try_into().unwrap());
                png_bit_depth = raw[data_start + 8];
            }
            b"IDAT" => {
                idat.extend_from_slice(&raw[data_start..data_end]);
            }
            b"IEND" => {
                iend_after = Some(data_end + 4);
                break;
            }
            _ => {}
        }
        off = data_end + 4;
    }

    let trailer_off = iend_after.ok_or_else(|| "dsm: missing PNG IEND chunk".to_string())?;
    if trailer_off + 12 > raw.len() {
        return Err("dsm: missing 12-byte Apple elevation trailer after IEND".into());
    }
    let min_elevation_m = rd_f32(raw, trailer_off)?;
    let step_m = rd_f32(raw, trailer_off + 4)?;
    let bit_depth = raw[trailer_off + 8];
    let version = raw[trailer_off + 9];
    let trailer_len = rd_u16(raw, trailer_off + 10)?;
    if trailer_len != 12 {
        return Err(format!("dsm: unexpected trailer length {trailer_len}"));
    }

    let bpp: usize = match png_bit_depth {
        8 => 1,
        16 => 2,
        other => return Err(format!("dsm: unsupported PNG bit depth {other}")),
    };
    let row_bytes = width as usize * bpp;
    let mut zdec = ZlibDecoder::new(idat.as_slice());
    let mut decompressed = Vec::with_capacity(height as usize * (row_bytes + 1));
    zdec.read_to_end(&mut decompressed)
        .map_err(|e| format!("dsm: zlib decode failed: {e}"))?;
    if decompressed.len() < height as usize * (row_bytes + 1) {
        return Err("dsm: decompressed PNG scanlines shorter than expected".into());
    }

    let mut prev_row = vec![0u8; row_bytes];
    let mut cur_row = vec![0u8; row_bytes];
    let mut heights = Vec::with_capacity((width * height) as usize);

    for y in 0..height as usize {
        let src_start = y * (row_bytes + 1);
        let filter = decompressed[src_start];
        let scan = &decompressed[src_start + 1..src_start + 1 + row_bytes];
        for i in 0..row_bytes {
            let left = if i >= bpp { cur_row[i - bpp] } else { 0 };
            let up = prev_row[i];
            let up_left = if i >= bpp { prev_row[i - bpp] } else { 0 };
            cur_row[i] = match filter {
                0 => scan[i],
                1 => scan[i].wrapping_add(left),
                2 => scan[i].wrapping_add(up),
                3 => scan[i].wrapping_add(((left as u16 + up as u16) / 2) as u8),
                4 => scan[i].wrapping_add(paeth_predictor(left, up, up_left)),
                _ => scan[i],
            };
        }
        if bpp == 2 {
            for &px in cur_row.as_chunks::<2>().0 {
                let dn = u16::from_be_bytes(px) as f32;
                heights.push(min_elevation_m + step_m * dn);
            }
        } else {
            for &px in &cur_row {
                heights.push(min_elevation_m + step_m * (px as f32));
            }
        }
        std::mem::swap(&mut prev_row, &mut cur_row);
    }

    Ok(DsmTile {
        width,
        height,
        bit_depth,
        version,
        min_elevation_m,
        step_m,
        heights_wgs84_m: heights,
    })
}

// ---------------------------------------------------------------------------
// Minimal pure-Rust RGBA PNG encoder (for exporting textured .obj/.mtl atlases)
// ---------------------------------------------------------------------------

fn crc32_ieee(bytes: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in bytes {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

fn push_png_chunk(out: &mut Vec<u8>, tag: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    let crc_start = out.len();
    out.extend_from_slice(tag);
    out.extend_from_slice(data);
    let crc = crc32_ieee(&out[crc_start..]);
    out.extend_from_slice(&crc.to_be_bytes());
}

/// Encode a top-down RGBA buffer (`4 * width * height` bytes) as a valid lossless PNG.
pub fn encode_rgba_png(rgba: &[u8], width: u32, height: u32) -> Result<Vec<u8>, String> {
    let row_bytes = width as usize * 4;
    if rgba.len() < row_bytes * height as usize {
        return Err("png: RGBA buffer smaller than width*height*4".into());
    }
    let mut raw_scanlines = Vec::with_capacity(height as usize * (row_bytes + 1));
    for y in 0..height as usize {
        raw_scanlines.push(0u8); // filter type 0 (None)
        raw_scanlines.extend_from_slice(&rgba[y * row_bytes..(y + 1) * row_bytes]);
    }
    let mut enc = ZlibEncoder::new(Vec::new(), Compression::fast());
    enc.write_all(&raw_scanlines)
        .map_err(|e| format!("png zlib write: {e}"))?;
    let idat = enc.finish().map_err(|e| format!("png zlib finish: {e}"))?;

    let mut png = Vec::with_capacity(idat.len() + 128);
    png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    let mut ihdr = [0u8; 13];
    ihdr[0..4].copy_from_slice(&width.to_be_bytes());
    ihdr[4..8].copy_from_slice(&height.to_be_bytes());
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    push_png_chunk(&mut png, b"IHDR", &ihdr);
    push_png_chunk(&mut png, b"IDAT", &idat);
    push_png_chunk(&mut png, b"IEND", &[]);
    Ok(png)
}

// ---------------------------------------------------------------------------
// Multi-tile Wavefront .obj + .mtl + .png & Vertex-Colored .ply Exporters
// ---------------------------------------------------------------------------

/// Export a stitched set of decoded Flyover `C3M\x03` tiles to a textured Wavefront `.obj` +
/// `.mtl` + `512×512` PNG atlases AND a vertex-colored `.ply` in unified ENU meters.
pub fn export_flyover_scene(
    tiles: &[(FlyoverTileKey, C3mTile)],
    frame: &EnuFrame,
    out_dir: &Path,
    stem: &str,
) -> Result<(PathBuf, PathBuf, PathBuf), String> {
    use std::fmt::Write as _;

    std::fs::create_dir_all(out_dir)
        .map_err(|e| format!("create dir {}: {e}", out_dir.display()))?;

    let obj_path = out_dir.join(format!("{stem}.obj"));
    let mtl_name = format!("{stem}.mtl");
    let mtl_path = out_dir.join(&mtl_name);
    let ply_path = out_dir.join(format!("{stem}.ply"));

    let mut mtl = String::new();
    let _ = writeln!(mtl, "# Apple 3D Maps / Flyover Material Library");

    let mut obj = String::with_capacity(tiles.len() * 200_000);
    let _ = writeln!(
        obj,
        "# Apple 3D Maps / Flyover Stitched 3D Photogrammetry Mesh (local ENU meters)"
    );
    let _ = writeln!(
        obj,
        "# anchor lat={:.7} lon={:.7} alt={:.2}m WGS84 tiles={}",
        frame.anchor_lla.0,
        frame.anchor_lla.1,
        frame.anchor_lla.2,
        tiles.len()
    );
    let _ = writeln!(obj, "mtllib {mtl_name}");

    let mut ply_verts: Vec<([f32; 3], [u8; 3])> = Vec::new();
    let mut ply_tris: Vec<[u32; 3]> = Vec::new();

    let mut v_off = 1usize;
    let mut vt_off = 1usize;

    for (key, tile) in tiles {
        let tile_tag = format!("z{}_x{}_y{}_h{}", key.z, key.x, key.y, key.h);
        let mut decoded_atlases: Vec<Option<(Vec<u8>, usize, usize)>> = Vec::new();

        for atlas in &tile.atlases {
            let mat_name = format!("mat_{tile_tag}_a{}", atlas.index);
            let tex_file = format!("tex_{tile_tag}_a{}.png", atlas.index);
            let decoded = atlas.decode_rgba();
            if let Some((ref rgba, w, h)) = decoded
                && let Ok(png) = encode_rgba_png(rgba, w as u32, h as u32)
            {
                let _ = std::fs::write(out_dir.join(&tex_file), png);
                let _ = writeln!(mtl, "newmtl {mat_name}");
                let _ = writeln!(mtl, "Ka 0.20 0.20 0.20");
                let _ = writeln!(mtl, "Kd 1.00 1.00 1.00");
                let _ = writeln!(mtl, "Ks 0.05 0.05 0.05");
                let _ = writeln!(mtl, "d 1.0");
                let _ = writeln!(mtl, "illum 1");
                let _ = writeln!(mtl, "map_Kd {tex_file}\n");
            }
            decoded_atlases.push(decoded);
        }

        let verts_enu: Vec<[f32; 3]> = tile
            .vertices_uen
            .iter()
            .map(|&v| {
                let r = quat_rotate(tile.quat_xyzw, [v[0] as f64, v[1] as f64, v[2] as f64]);
                frame.ecef_to_enu([
                    tile.origin_ecef[0] + r[0],
                    tile.origin_ecef[1] + r[1],
                    tile.origin_ecef[2] + r[2],
                ])
            })
            .collect();

        let _ = writeln!(obj, "g tile_{tile_tag}");
        for v in &verts_enu {
            let _ = writeln!(obj, "v {:.4} {:.4} {:.4}", v[0], v[1], v[2]);
        }
        for uv in &tile.uvs {
            let _ = writeln!(obj, "vt {:.6} {:.6}", uv[0], uv[1]);
        }

        // Emit OBJ faces grouped by material
        let mut last_mat = u32::MAX;
        for (ti, (&tv, &tu)) in tile.tri_verts.iter().zip(tile.tri_uvs.iter()).enumerate() {
            let mat = *tile.tri_materials.get(ti).unwrap_or(&0);
            if mat != last_mat {
                let _ = writeln!(obj, "usemtl mat_{tile_tag}_a{mat}");
                last_mat = mat;
            }
            let _ = writeln!(
                obj,
                "f {}/{} {}/{} {}/{}",
                v_off + tv[0] as usize,
                vt_off + tu[0] as usize,
                v_off + tv[1] as usize,
                vt_off + tu[1] as usize,
                v_off + tv[2] as usize,
                vt_off + tu[2] as usize
            );
        }

        // Build vertex-colored PLY (splitting by (v, uv, mat) for accurate texture sampling)
        let mut ply_map: HashMap<(u32, u32, u32), u32> = HashMap::new();
        for (ti, (&tv, &tu)) in tile.tri_verts.iter().zip(tile.tri_uvs.iter()).enumerate() {
            let mat = *tile.tri_materials.get(ti).unwrap_or(&0);
            let mut tri_idx = [0u32; 3];
            for k in 0..3 {
                let vi = tv[k];
                let ui = tu[k];
                let idx = *ply_map.entry((vi, ui, mat)).or_insert_with(|| {
                    let id = ply_verts.len() as u32;
                    let pos = verts_enu.get(vi as usize).copied().unwrap_or([0.0; 3]);
                    let uv = tile.uvs.get(ui as usize).copied().unwrap_or([0.0, 0.0]);
                    let rgb = if let Some(Some((rgba, w, h))) = decoded_atlases.get(mat as usize) {
                        let px = ((uv[0].clamp(0.0, 1.0) * (w.saturating_sub(1)) as f32).round()
                            as usize)
                            .min(w.saturating_sub(1));
                        let py = (((1.0 - uv[1]).clamp(0.0, 1.0) * (h.saturating_sub(1)) as f32)
                            .round() as usize)
                            .min(h.saturating_sub(1));
                        let off = (py * *w + px) * 4;
                        if off + 2 < rgba.len() {
                            [rgba[off], rgba[off + 1], rgba[off + 2]]
                        } else {
                            [180, 180, 180]
                        }
                    } else {
                        [180, 180, 180]
                    };
                    ply_verts.push((pos, rgb));
                    id
                });
                tri_idx[k] = idx;
            }
            ply_tris.push(tri_idx);
        }

        v_off += verts_enu.len();
        vt_off += tile.uvs.len();
    }

    std::fs::write(&mtl_path, mtl).map_err(|e| format!("write mtl: {e}"))?;
    std::fs::write(&obj_path, obj).map_err(|e| format!("write obj: {e}"))?;

    let mut ply = String::with_capacity(ply_verts.len() * 42 + ply_tris.len() * 24 + 512);
    let _ = writeln!(ply, "ply");
    let _ = writeln!(ply, "format ascii 1.0");
    let _ = writeln!(
        ply,
        "comment Apple Flyover 3D Photogrammetry ENU meters anchor=({:.7},{:.7},{:.2}m)",
        frame.anchor_lla.0, frame.anchor_lla.1, frame.anchor_lla.2
    );
    let _ = writeln!(ply, "element vertex {}", ply_verts.len());
    let _ = writeln!(ply, "property float x");
    let _ = writeln!(ply, "property float y");
    let _ = writeln!(ply, "property float z");
    let _ = writeln!(ply, "property uchar red");
    let _ = writeln!(ply, "property uchar green");
    let _ = writeln!(ply, "property uchar blue");
    let _ = writeln!(ply, "element face {}", ply_tris.len());
    let _ = writeln!(ply, "property list uchar int vertex_indices");
    let _ = writeln!(ply, "end_header");
    for (p, c) in &ply_verts {
        let _ = writeln!(
            ply,
            "{:.4} {:.4} {:.4} {} {} {}",
            p[0], p[1], p[2], c[0], c[1], c[2]
        );
    }
    for t in &ply_tris {
        let _ = writeln!(ply, "3 {} {} {}", t[0], t[1], t[2]);
    }
    std::fs::write(&ply_path, ply).map_err(|e| format!("write ply: {e}"))?;

    Ok((obj_path, mtl_path, ply_path))
}

// ---------------------------------------------------------------------------
// Live HTTPS Apple Flyover Client + Write-Once Disk Cache
// ---------------------------------------------------------------------------

pub fn default_flyover_cache_dir() -> PathBuf {
    dirs::cache_dir()
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("local.flyover.app")
        .join("FlyoverCache")
}

type C3mmCacheKey = (u32, u32, u32, u32, u32);

/// Live async Apple Flyover client with write-once disk caching, global `altitude-XXXX.xml`
/// region discovery, `C3MM` octree probing, and concurrent `C3M\x03` tile streaming.
pub struct LiveFlyoverClient {
    http: reqwest::Client,
    cache_dir: PathBuf,
    sem: Arc<Semaphore>,
    regions_cache: Mutex<Option<Vec<FlyoverRegion>>>,
    c3mm_cache: Mutex<HashMap<C3mmCacheKey, Arc<C3mmManifest>>>,
}

impl LiveFlyoverClient {
    pub fn new(cache_dir: Option<PathBuf>) -> Result<Self, String> {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(20))
            .connect_timeout(Duration::from_secs(10))
            .pool_max_idle_per_host(16)
            .build()
            .map_err(|e| format!("build reqwest client: {e}"))?;
        let dir = cache_dir.unwrap_or_else(default_flyover_cache_dir);
        let _ = std::fs::create_dir_all(&dir);
        Ok(Self {
            http,
            cache_dir: dir,
            sem: Arc::new(Semaphore::new(MAX_CONCURRENT_FETCHES)),
            regions_cache: Mutex::new(None),
            c3mm_cache: Mutex::new(HashMap::new()),
        })
    }

    pub fn cache_dir(&self) -> &Path {
        &self.cache_dir
    }

    async fn fetch_raw_gunzip(&self, url: &str) -> Result<Option<Vec<u8>>, String> {
        let _permit = self
            .sem
            .acquire()
            .await
            .map_err(|e| format!("semaphore: {e}"))?;
        for attempt in 0..3usize {
            match self
                .http
                .get(url)
                .header("User-Agent", USER_AGENT)
                .header("Accept-Encoding", "gzip")
                .send()
                .await
            {
                Ok(resp) => {
                    let status = resp.status();
                    if status.as_u16() == 404 || status.as_u16() == 204 {
                        return Ok(None);
                    }
                    if status.is_success() {
                        let raw = resp.bytes().await.map_err(|e| format!("read body: {e}"))?;
                        if raw.is_empty() {
                            return Ok(None);
                        }
                        if raw.starts_with(&[0x1f, 0x8b]) {
                            let mut gz = GzDecoder::new(raw.as_ref());
                            let mut out = Vec::new();
                            gz.read_to_end(&mut out)
                                .map_err(|e| format!("gunzip body: {e}"))?;
                            return Ok(Some(out));
                        }
                        return Ok(Some(raw.to_vec()));
                    }
                }
                Err(e) if attempt == 2 => return Err(format!("http get {url}: {e}")),
                Err(_) => {}
            }
            tokio::time::sleep(Duration::from_millis(200 * (attempt + 1) as u64)).await;
        }
        Ok(None)
    }

    /// Load all global Flyover 3D regions dynamically from Apple's `geo_manifest` →
    /// `altitude-XXXX.xml` (cached on disk and in memory).
    pub async fn fetch_regions(&self) -> Result<Vec<FlyoverRegion>, String> {
        if let Some(cached) = self.regions_cache.lock().unwrap().clone() {
            return Ok(cached);
        }

        let xml_cache = self.cache_dir.join("altitude_catalog.xml");
        let xml_text = if let Ok(text) = std::fs::read_to_string(&xml_cache)
            && text.contains("<trigger ")
        {
            text
        } else {
            let xml_name = match self.fetch_raw_gunzip(MANIFEST_URL).await {
                Ok(Some(bytes)) => {
                    extract_altitude_xml_name(&bytes).unwrap_or_else(|| DEFAULT_ALTITUDE_XML.into())
                }
                _ => DEFAULT_ALTITUDE_XML.into(),
            };
            let url = format!("https://{RESOURCE_HOST}/xml/{xml_name}");
            let bytes = self
                .fetch_raw_gunzip(&url)
                .await?
                .ok_or_else(|| format!("empty response fetching {url}"))?;
            let text = String::from_utf8(bytes)
                .map_err(|e| format!("altitude xml utf8: {e}"))?;
            let tmp = self.cache_dir.join("altitude_catalog.xml.tmp");
            if std::fs::write(&tmp, &text).is_ok() {
                let _ = std::fs::rename(&tmp, &xml_cache);
            }
            text
        };

        let regions = parse_altitude_xml_regions(&xml_text);
        *self.regions_cache.lock().unwrap() = Some(regions.clone());
        Ok(regions)
    }

    /// Fetch and decode a `style=52` `C3MM` v2.1 (`z=0`) or v2.2 (`z=13`) manifest.
    pub async fn fetch_c3mm(
        &self,
        region_id: u32,
        version: u32,
        z: u32,
        x: u32,
        y: u32,
    ) -> Result<Option<Arc<C3mmManifest>>, String> {
        let key = (region_id, version, z, x, y);
        if let Some(m) = self.c3mm_cache.lock().unwrap().get(&key).cloned() {
            return Ok(Some(m));
        }

        let path = self
            .cache_dir
            .join("c3mm")
            .join(format!("r{region_id}_v{version}_z{z}_x{x}_y{y}.c3mm"));
        let raw = if let Ok(bytes) = std::fs::read(&path) {
            bytes
        } else {
            let url = signed_c3mm_url(region_id, version, z, x, y, 3600);
            let Some(bytes) = self.fetch_raw_gunzip(&url).await? else {
                return Ok(None);
            };
            if !bytes.starts_with(b"C3MM") {
                return Ok(None);
            }
            if let Some(parent) = path.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            let tmp = path.with_extension("c3mm.tmp");
            if std::fs::write(&tmp, &bytes).is_ok() {
                let _ = std::fs::rename(&tmp, &path);
            }
            bytes
        };

        let manifest = Arc::new(parse_c3mm(&raw)?);
        self.c3mm_cache
            .lock()
            .unwrap()
            .insert(key, Arc::clone(&manifest));
        Ok(Some(manifest))
    }

    /// Discover all existing 4D `(region, version, z, x, y, h)` Flyover 3D tiles within
    /// `radius_tiles` of `(lat_deg, lon_deg)` at `target_z` (`13..=20`), automatically including
    /// stacked `h=1+` skyscraper tiles from the `C3MM` v2.2 octree!
    pub async fn discover_tiles_around(
        &self,
        lat_deg: f64,
        lon_deg: f64,
        target_z: u32,
        radius_tiles: u32,
    ) -> Result<(Option<FlyoverRegion>, Vec<FlyoverTileKey>), String> {
        let z = target_z.clamp(13, 20);
        let regions = self.fetch_regions().await?;
        let candidates = find_regions_for_point(&regions, lat_deg, lon_deg);
        if candidates.is_empty() {
            return Ok((None, Vec::new()));
        }

        let (cx, cy) = lat_lon_to_slippy_tile(lat_deg, lon_deg, z);
        let max_coord = (1u32 << z) - 1;
        let x_min = cx.saturating_sub(radius_tiles);
        let x_max = (cx + radius_tiles).min(max_coord);
        let y_min = cy.saturating_sub(radius_tiles);
        let y_max = (cy + radius_tiles).min(max_coord);

        // Compute covering z=13 parent tile coordinates
        let shift = z - 13;
        let z13_x_min = x_min >> shift;
        let z13_x_max = x_max >> shift;
        let z13_y_min = y_min >> shift;
        let z13_y_max = y_max >> shift;

        for region in &candidates {
            let mut found = Vec::new();
            let mut seen = HashSet::new();

            if z == 13 {
                // Use z=0 C3MM v2.1 root manifest (or probe z=13 sub-manifests directly)
                if let Ok(Some(root_m)) = self
                    .fetch_c3mm(region.region_id, region.version, 0, 0, 0)
                    .await
                {
                    for e in &root_m.entries {
                        if e.z == 13
                            && e.x >= x_min
                            && e.x <= x_max
                            && e.y >= y_min
                            && e.y <= y_max
                        {
                            let tk = FlyoverTileKey {
                                region_id: region.region_id,
                                version: region.version,
                                z: 13,
                                x: e.x,
                                y: e.y,
                                h: e.h,
                            };
                            if seen.insert(tk) {
                                found.push(tk);
                            }
                        }
                    }
                }
            }

            if found.is_empty() {
                for zx in z13_x_min..=z13_x_max {
                    for zy in z13_y_min..=z13_y_max {
                        if let Ok(Some(oct)) = self
                            .fetch_c3mm(region.region_id, region.version, 13, zx, zy)
                            .await
                        {
                            for e in &oct.entries {
                                if e.z == z
                                    && e.x >= x_min
                                    && e.x <= x_max
                                    && e.y >= y_min
                                    && e.y <= y_max
                                {
                                    let tk = FlyoverTileKey {
                                        region_id: region.region_id,
                                        version: region.version,
                                        z: e.z,
                                        x: e.x,
                                        y: e.y,
                                        h: e.h,
                                    };
                                    if seen.insert(tk) {
                                        found.push(tk);
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Fallback: some z=13 manifests start at root_z=17 (so z=14..16 come from z=0 root)
            if found.is_empty()
                && z <= 16
                && let Ok(Some(root_m)) = self
                    .fetch_c3mm(region.region_id, region.version, 0, 0, 0)
                    .await
            {
                for e in &root_m.entries {
                    if e.z == z && e.x >= x_min && e.x <= x_max && e.y >= y_min && e.y <= y_max {
                        let tk = FlyoverTileKey {
                            region_id: region.region_id,
                            version: region.version,
                            z: e.z,
                            x: e.x,
                            y: e.y,
                            h: e.h,
                        };
                        if seen.insert(tk) {
                            found.push(tk);
                        }
                    }
                }
            }

            if !found.is_empty() {
                // Sort center-outward, h=0 before h=1
                found.sort_by_key(|k| {
                    let dx = (k.x as i64 - cx as i64).abs();
                    let dy = (k.y as i64 - cy as i64).abs();
                    (dx * dx + dy * dy, k.h)
                });
                return Ok((Some(region.clone()), found));
            }
        }

        // Last resort fallback: emit direct (z, x, y, h=0) grid for the top candidate region
        let best = candidates[0].clone();
        let mut fallback = Vec::new();
        for x in x_min..=x_max {
            for y in y_min..=y_max {
                fallback.push(FlyoverTileKey {
                    region_id: best.region_id,
                    version: best.version,
                    z,
                    x,
                    y,
                    h: 0,
                });
            }
        }
        Ok((Some(best), fallback))
    }

    /// Discover a crack-free, zero-overlap **Multi-LOD 4D Octree** tile partition centered at
    /// `(lat_deg, lon_deg)`:
    /// - Inner core (`<= core_radius_m`, default ~70 m): highest available zoom (typically **`z20`**,
    ///   64× denser geometry & aerial textures than `z17`!)
    /// - Mid ring (`<= 2.2 * core_radius_m`): `z19`
    /// - Outer-mid ring (`<= 4.0 * core_radius_m`): `z18`
    /// - Skyline ring (`outer_z = min(max_z, 17)`, `outer_radius_tiles`): `z17`
    ///
    /// Because a tile `(z, x, y)` is subdivided ONLY when all 4 of its `(z+1)` children exist in
    /// the `C3MM` octree, the emitted tiles form an exact mathematical partition (zero overlap,
    /// zero Z-fighting, zero missing water/cliff holes).
    pub async fn discover_multilod_tiles_around(
        &self,
        lat_deg: f64,
        lon_deg: f64,
        max_z: u32,
        outer_radius_tiles: u32,
        core_radius_m: f64,
    ) -> Result<(Option<FlyoverRegion>, Vec<FlyoverTileKey>), String> {
        let max_z = max_z.clamp(15, 20);
        let regions = self.fetch_regions().await?;
        let candidates = find_regions_for_point(&regions, lat_deg, lon_deg);
        if candidates.is_empty() {
            return Ok((None, Vec::new()));
        }

        let outer_z = 17u32.min(max_z);
        let (ocx, ocy) = lat_lon_to_slippy_tile(lat_deg, lon_deg, outer_z);
        let max_coord = (1u32 << outer_z) - 1;
        let ox_min = ocx.saturating_sub(outer_radius_tiles);
        let ox_max = (ocx + outer_radius_tiles).min(max_coord);
        let oy_min = ocy.saturating_sub(outer_radius_tiles);
        let oy_max = (ocy + outer_radius_tiles).min(max_coord);

        let shift13 = outer_z.saturating_sub(13);
        let z13_x_min = ox_min >> shift13;
        let z13_x_max = ox_max >> shift13;
        let z13_y_min = oy_min >> shift13;
        let z13_y_max = oy_max >> shift13;

        let cos_lat = lat_deg.to_radians().cos().abs().max(0.1);
        let core_r = core_radius_m.clamp(30.0, 140.0);

        for region in &candidates {
            let mut cols: HashMap<(u32, u32, u32), Vec<u32>> = HashMap::new();
            let mut avail_max_z = 0u32;

            for zx in z13_x_min..=z13_x_max {
                for zy in z13_y_min..=z13_y_max {
                    if let Ok(Some(oct)) = self
                        .fetch_c3mm(region.region_id, region.version, 13, zx, zy)
                        .await
                    {
                        for e in &oct.entries {
                            if e.z >= outer_z && e.z <= max_z {
                                avail_max_z = avail_max_z.max(e.z);
                                let entry = cols.entry((e.z, e.x, e.y)).or_default();
                                if !entry.contains(&e.h) {
                                    entry.push(e.h);
                                }
                            }
                        }
                    }
                }
            }

            if cols.is_empty() {
                continue;
            }
            for hs in cols.values_mut() {
                hs.sort_unstable();
            }

            let tile_edge_dist_m = |z: u32, x: u32, y: u32| -> f64 {
                let n = (1u64 << z) as f64;
                let tile_lon = ((x as f64 + 0.5) / n) * 360.0 - 180.0;
                let merc_y = std::f64::consts::PI * (1.0 - 2.0 * (y as f64 + 0.5) / n);
                let tile_lat = merc_y.sinh().atan().to_degrees();
                let dy = (tile_lat - lat_deg) * 111_320.0;
                let dx = (tile_lon - lon_deg) * 111_320.0 * cos_lat;
                let center_d = dx.hypot(dy);
                let tile_width_m = (40_075_016.686 * cos_lat) / n;
                (center_d - 0.65 * tile_width_m).max(0.0)
            };

            let mut found: Vec<FlyoverTileKey> = Vec::new();
            let mut seen: HashSet<FlyoverTileKey> = HashSet::new();

            #[allow(clippy::too_many_arguments)]
            fn emit_quad(
                z: u32,
                x: u32,
                y: u32,
                region_id: u32,
                version: u32,
                outer_z: u32,
                avail_max_z: u32,
                core_r: f64,
                cols: &HashMap<(u32, u32, u32), Vec<u32>>,
                dist_fn: &dyn Fn(u32, u32, u32) -> f64,
                seen: &mut HashSet<FlyoverTileKey>,
                found: &mut Vec<FlyoverTileKey>,
            ) {
                let d_m = dist_fn(z, x, y);
                // Distance-graded octree target zoom (z20 core -> z19 -> z18 -> z17 horizon)
                let desired_z = if d_m <= core_r {
                    avail_max_z
                } else if d_m <= core_r * 2.15 {
                    avail_max_z.saturating_sub(1).max(outer_z)
                } else if d_m <= core_r * 3.8 {
                    avail_max_z.saturating_sub(2).max(outer_z)
                } else {
                    outer_z
                };

                if z < desired_z {
                    let children = [
                        (z + 1, x * 2, y * 2),
                        (z + 1, x * 2 + 1, y * 2),
                        (z + 1, x * 2, y * 2 + 1),
                        (z + 1, x * 2 + 1, y * 2 + 1),
                    ];
                    // Subdivide ONLY when all 4 children exist (guarantees exact crack-free partition!)
                    if children.iter().all(|c| cols.contains_key(c)) {
                        for (cz, cx, cy) in children {
                            emit_quad(
                                cz, cx, cy, region_id, version, outer_z, avail_max_z, core_r,
                                cols, dist_fn, seen, found,
                            );
                        }
                        return;
                    }
                }

                if let Some(hs) = cols.get(&(z, x, y)) {
                    for &h in hs {
                        let tk = FlyoverTileKey {
                            region_id,
                            version,
                            z,
                            x,
                            y,
                            h,
                        };
                        if seen.insert(tk) {
                            found.push(tk);
                        }
                    }
                }
            }

            for ox in ox_min..=ox_max {
                for oy in oy_min..=oy_max {
                    emit_quad(
                        outer_z,
                        ox,
                        oy,
                        region.region_id,
                        region.version,
                        outer_z,
                        avail_max_z,
                        core_r,
                        &cols,
                        &tile_edge_dist_m,
                        &mut seen,
                        &mut found,
                    );
                }
            }

            if !found.is_empty() {
                // Stream highest-detail core tiles FIRST (h=0 before h>0 so ground anchor aligns cleanly!)
                found.sort_by(|a, b| {
                    let da = tile_edge_dist_m(a.z, a.x, a.y);
                    let db = tile_edge_dist_m(b.z, b.x, b.y);
                    b.z.cmp(&a.z)
                        .then_with(|| a.h.cmp(&b.h))
                        .then_with(|| da.total_cmp(&db))
                });
                return Ok((Some(region.clone()), found));
            }
        }

        self.discover_tiles_around(lat_deg, lon_deg, outer_z, outer_radius_tiles)
            .await
    }

    /// Fetch and decode one `style=15` `C3M\x03` v3.7 3D photogrammetry tile (write-once disk cache).
    pub async fn fetch_tile_mesh(&self, key: FlyoverTileKey) -> Result<Option<C3mTile>, String> {
        let path = self.cache_dir.join("c3m").join(format!(
            "r{}_v{}_z{}_x{}_y{}_h{}.c3m",
            key.region_id, key.version, key.z, key.x, key.y, key.h
        ));

        let raw = if let Ok(bytes) = std::fs::read(&path) {
            bytes
        } else {
            let url = signed_c3m_url(key, 3600);
            let Some(bytes) = self.fetch_raw_gunzip(&url).await? else {
                return Ok(None);
            };
            if !bytes.starts_with(b"C3M\x03") {
                return Ok(None);
            }
            if let Some(parent) = path.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            let tmp = path.with_extension("c3m.tmp");
            if std::fs::write(&tmp, &bytes).is_ok() {
                let _ = std::fs::rename(&tmp, &path);
            }
            bytes
        };

        Ok(Some(parse_c3m(&raw)?))
    }

    /// Fetch and decode one `style=17` global WGS84 DSM tile.
    pub async fn fetch_dsm_tile(&self, z: u32, x: u32, y: u32) -> Result<Option<DsmTile>, String> {
        let path = self
            .cache_dir
            .join("dsm")
            .join(format!("z{z}_x{x}_y{y}.dsm"));
        let raw = if let Ok(bytes) = std::fs::read(&path) {
            bytes
        } else {
            let url = signed_dsm_url(z, x, y, 3600);
            let Some(bytes) = self.fetch_raw_gunzip(&url).await? else {
                return Ok(None);
            };
            if let Some(parent) = path.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            let tmp = path.with_extension("dsm.tmp");
            if std::fs::write(&tmp, &bytes).is_ok() {
                let _ = std::fs::rename(&tmp, &path);
            }
            bytes
        };
        Ok(Some(parse_dsm_tile(&raw)?))
    }

    /// Fetch raw `style=33` Earth-at-Night grayscale JFIF bytes.
    pub async fn fetch_night_tile(&self, z: u32, x: u32, y: u32) -> Result<Option<Vec<u8>>, String> {
        let path = self
            .cache_dir
            .join("night")
            .join(format!("z{z}_x{x}_y{y}.jpg"));
        if let Ok(bytes) = std::fs::read(&path) {
            return Ok(Some(bytes));
        }
        let url = signed_night_url(z, x, y, 3600);
        let Some(bytes) = self.fetch_raw_gunzip(&url).await? else {
            return Ok(None);
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = path.with_extension("jpg.tmp");
        if std::fs::write(&tmp, &bytes).is_ok() {
            let _ = std::fs::rename(&tmp, &path);
        }
        Ok(Some(bytes))
    }
}

/// Decoded, ENU-transformed, texture-decoded tile bundle ready for GPU upload over FFI.
#[derive(Debug, Clone)]
pub struct DecodedFlyoverTileEnu {
    pub key: FlyoverTileKey,
    pub origin_lla: (f64, f64, f64),
    pub min_up_m: f32,
    pub max_up_m: f32,
    pub vertex_count: u32,
    pub triangle_count: u32,
    pub submeshes: Vec<FlyoverSubmeshEnu>,
    pub atlases: Vec<(u32, u32, u32, Vec<u8>)>,
}

/// Blocking, thread-safe wrapper around [`LiveFlyoverClient`] for UniFFI / Swift callers.
pub struct SyncFlyoverClient {
    rt: tokio::runtime::Runtime,
    inner: Arc<LiveFlyoverClient>,
}

impl SyncFlyoverClient {
    pub fn new(cache_dir: Option<PathBuf>) -> Result<Self, String> {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .map_err(|e| format!("flyover tokio runtime: {e}"))?;
        let inner = Arc::new(LiveFlyoverClient::new(cache_dir)?);
        Ok(Self { rt, inner })
    }

    pub fn list_regions(&self) -> Result<Vec<FlyoverRegion>, String> {
        self.rt.block_on(self.inner.fetch_regions())
    }

    pub fn discover_tiles_around(
        &self,
        lat: f64,
        lon: f64,
        target_z: u32,
        radius_tiles: u32,
    ) -> Result<(Option<FlyoverRegion>, Vec<FlyoverTileKey>), String> {
        self.rt
            .block_on(self.inner.discover_tiles_around(lat, lon, target_z, radius_tiles))
    }

    pub fn discover_multilod_tiles_around(
        &self,
        lat: f64,
        lon: f64,
        max_z: u32,
        outer_radius_tiles: u32,
        core_radius_m: f64,
    ) -> Result<(Option<FlyoverRegion>, Vec<FlyoverTileKey>), String> {
        self.rt.block_on(self.inner.discover_multilod_tiles_around(
            lat,
            lon,
            max_z,
            outer_radius_tiles,
            core_radius_m,
        ))
    }

    /// Concurrently fetch, Edgebreaker-decode, HEIC-decode, and ENU-transform a batch of tiles.
    pub fn fetch_tiles_batch_enu(
        &self,
        keys: &[FlyoverTileKey],
        anchor_lat: f64,
        anchor_lon: f64,
        anchor_alt_m: f64,
    ) -> Vec<DecodedFlyoverTileEnu> {
        let frame = EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
        let client = Arc::clone(&self.inner);
        let keys_owned = keys.to_vec();
        self.rt.block_on(async move {
            let mut handles = Vec::with_capacity(keys_owned.len());
            for key in keys_owned {
                let c = Arc::clone(&client);
                handles.push(tokio::spawn(async move {
                    let tile = match c.fetch_tile_mesh(key).await {
                        Ok(Some(t)) => t,
                        _ => return None,
                    };
                    let submeshes = tile.build_enu_submeshes(&frame);
                    if submeshes.is_empty() {
                        return None;
                    }
                    let mut min_up = f32::INFINITY;
                    let mut max_up = f32::NEG_INFINITY;
                    let mut v_cnt = 0u32;
                    let mut t_cnt = 0u32;
                    for s in &submeshes {
                        v_cnt += (s.positions_enu.len() / 3) as u32;
                        t_cnt += (s.indices.len() / 3) as u32;
                        for p in s.positions_enu.as_chunks::<3>().0 {
                            if p[2] < min_up {
                                min_up = p[2];
                            }
                            if p[2] > max_up {
                                max_up = p[2];
                            }
                        }
                    }
                    let atlases: Vec<(u32, u32, u32, Vec<u8>)> = tile
                        .atlases
                        .iter()
                        .filter_map(|a| {
                            let (rgba, w, h) = a.decode_rgba()?;
                            Some((a.index, w as u32, h as u32, rgba))
                        })
                        .collect();
                    Some(DecodedFlyoverTileEnu {
                        key,
                        origin_lla: tile.origin_lla,
                        min_up_m: if min_up.is_finite() { min_up } else { 0.0 },
                        max_up_m: if max_up.is_finite() { max_up } else { 0.0 },
                        vertex_count: v_cnt,
                        triangle_count: t_cnt,
                        submeshes,
                        atlases,
                    })
                }));
            }
            let mut out = Vec::new();
            for h in handles {
                if let Ok(Some(item)) = h.await {
                    out.push(item);
                }
            }
            out
        })
    }

    pub fn export_scene_files(
        &self,
        keys: &[FlyoverTileKey],
        anchor_lat: f64,
        anchor_lon: f64,
        anchor_alt_m: f64,
        out_dir: &Path,
        stem: &str,
    ) -> Result<PathBuf, String> {
        let client = Arc::clone(&self.inner);
        let keys_owned = keys.to_vec();
        let tiles = self.rt.block_on(async move {
            let mut handles = Vec::with_capacity(keys_owned.len());
            for key in keys_owned {
                let c = Arc::clone(&client);
                handles.push(tokio::spawn(async move {
                    match c.fetch_tile_mesh(key).await {
                        Ok(Some(t)) => Some((key, t)),
                        _ => None,
                    }
                }));
            }
            let mut decoded = Vec::new();
            for h in handles {
                if let Ok(Some(pair)) = h.await {
                    decoded.push(pair);
                }
            }
            decoded
        });
        if tiles.is_empty() {
            return Err("No Flyover tiles available to export".into());
        }
        let frame = EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
        let (obj_path, _, _) = export_flyover_scene(&tiles, &frame, out_dir, stem)?;
        Ok(obj_path)
    }
}

// ---------------------------------------------------------------------------
// Unit tests (including full verification against empirical London 3D HAR)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD as BASE64;

    #[test]
    fn region_id_z9_matches_london() {
        // Central London / Vauxhall (51.48395, -0.12772) -> z9 (255, 170) -> 8519338
        assert_eq!(region_id_for_lat_lon_z9(51.48395, -0.12772), 8_519_338);
    }

    #[test]
    fn parse_altitude_trigger_xml_bounds() {
        let xml = r#"<triggers>
<trigger region="8519338" altitude="3171578.22" latitude="0.899890" longitude="-0.012216" level="13" max_level="20" meta_levels="0 13" meta_region="13 5456 4080 16 16" meta_zmax="16 20" name="Reg_z9_255_170" priority="0" radius="3193525.47" version="4000"></trigger>
<trigger region="48" altitude="56.6" latitude="0.852064344398" longitude="0.042159122138" level="13" max_level="20" meta_region="13 5366 4140 13 22" name="&#39;paris&#39;" radius="41415.0" version="2041"></trigger>
</triggers>"#;
        let regs = parse_altitude_xml_regions(xml);
        assert_eq!(regs.len(), 2);
        assert_eq!(regs[0].region_id, 8_519_338);
        assert_eq!(regs[0].version, 4000);
        assert_eq!(regs[0].z13_bounds, Some((4080, 4095, 2720, 2735)));
        assert_eq!(regs[1].name, "paris");
        assert_eq!(regs[1].z13_bounds, Some((4140, 4161, 2813, 2825)));

        let london_hits = find_regions_for_point(&regs, 51.48395, -0.12772);
        assert_eq!(london_hits.len(), 1);
        assert_eq!(london_hits[0].region_id, 8_519_338);

        let paris_hits = find_regions_for_point(&regs, 48.8566, 2.3522);
        assert_eq!(paris_hits.len(), 1);
        assert_eq!(paris_hits[0].region_id, 48);
    }

    #[test]
    fn encode_rgba_png_roundtrip_signature() {
        let rgba = vec![255u8; 4 * 4 * 4];
        let png = encode_rgba_png(&rgba, 4, 4).expect("encode png");
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
        assert!(png.windows(4).any(|w| w == b"IEND"));
    }

    #[test]
    fn verify_all_real_london_har_tiles_if_present() {
        let har_path = Path::new(
            "/Users/dainis/ghidra/projects/iOS/iOS.grsproj/files/ios-network-3d-map.har",
        );
        if !har_path.exists() {
            return;
        }
        let text = std::fs::read_to_string(har_path).expect("read har");
        let root: serde_json::Value = serde_json::from_str(&text).expect("parse har json");
        let entries = root["log"]["entries"].as_array().expect("har entries");

        let decode_body = |e: &serde_json::Value| -> Option<Vec<u8>> {
            let content = &e["response"]["content"];
            let txt = content["text"].as_str()?;
            let raw = if content["encoding"].as_str() == Some("base64") {
                BASE64.decode(txt).ok()?
            } else {
                txt.as_bytes().to_vec()
            };
            if raw.starts_with(&[0x1f, 0x8b]) {
                let mut gz = GzDecoder::new(raw.as_slice());
                let mut out = Vec::new();
                gz.read_to_end(&mut out).ok()?;
                Some(out)
            } else {
                Some(raw)
            }
        };

        // 1) Verify C3MM v2.1 (#757) and v2.2 (#955) LZMA + octree decode
        let c3mm_root_raw = decode_body(&entries[757]).expect("entry 757");
        let c3mm_root = parse_c3mm(&c3mm_root_raw).expect("parse C3MM v2.1 #757");
        assert_eq!((c3mm_root.version, c3mm_root.subversion), (2, 1));
        assert!(!c3mm_root.entries.is_empty());

        let c3mm_oct_raw = decode_body(&entries[955]).expect("entry 955");
        let c3mm_oct = parse_c3mm(&c3mm_oct_raw).expect("parse C3MM v2.2 #955");
        assert_eq!((c3mm_oct.version, c3mm_oct.subversion), (2, 2));
        assert!((c3mm_oct.min_alt_m - 41.0086).abs() < 0.05);
        assert!((c3mm_oct.max_alt_m - 141.3759).abs() < 0.05);

        // Entry #956 is z=13/4093/2724 which contains Vauxhall z=17/65489/43598 (h=0 and h=1)
        let c3mm_vaux_raw = decode_body(&entries[956]).expect("entry 956");
        let c3mm_vaux = parse_c3mm(&c3mm_vaux_raw).expect("parse C3MM v2.2 #956");
        assert_eq!((c3mm_vaux.version, c3mm_vaux.subversion), (2, 2));
        let has_vauxhall_h0 = c3mm_vaux
            .entries
            .iter()
            .any(|e| e.z == 17 && e.x == 65489 && e.y == 43598 && e.h == 0);
        let has_vauxhall_h1 = c3mm_vaux
            .entries
            .iter()
            .any(|e| e.z == 17 && e.x == 65489 && e.y == 43598 && e.h == 1);
        assert!(
            has_vauxhall_h0,
            "expected Vauxhall h=0 in C3MM #956 (sample={:?})",
            &c3mm_vaux.entries[..c3mm_vaux.entries.len().min(5)]
        );
        assert!(has_vauxhall_h1, "expected Vauxhall h=1 in C3MM #956");

        // 2) Verify style=17 16-bit & 8-bit DSM + 12B trailer
        let dsm16_raw = decode_body(&entries[521]).expect("entry 521");
        let dsm16 = parse_dsm_tile(&dsm16_raw).expect("parse 16-bit DSM #521");
        assert_eq!((dsm16.width, dsm16.height, dsm16.bit_depth), (256, 256, 16));
        assert!((dsm16.min_elevation_m - 40.846).abs() < 0.01);
        assert!((dsm16.step_m - 0.25).abs() < 1e-4);
        assert_eq!(dsm16.heights_wgs84_m.len(), 256 * 256);

        let dsm8_raw = decode_body(&entries[850]).expect("entry 850");
        let dsm8 = parse_dsm_tile(&dsm8_raw).expect("parse 8-bit DSM #850");
        assert_eq!((dsm8.width, dsm8.height, dsm8.bit_depth), (256, 256, 8));
        assert!((dsm8.min_elevation_m - 45.130).abs() < 0.01);

        // 3) Decode ALL 95/95 valid style=15 C3M\x03 v3.7 London tiles!
        let mut decoded_ok = 0usize;
        let mut total_verts = 0usize;
        let mut total_tris = 0usize;
        let mut vauxhall_h0: Option<C3mTile> = None;
        let mut vauxhall_h1: Option<C3mTile> = None;

        for (idx, e) in entries.iter().enumerate() {
            let url = e["request"]["url"].as_str().unwrap_or("");
            if !url.contains("style=15&") {
                continue;
            }
            let Some(raw) = decode_body(e) else {
                continue;
            };
            if !raw.starts_with(b"C3M\x03") {
                continue;
            }
            let tile = parse_c3m(&raw).unwrap_or_else(|err| panic!("entry #{idx} failed: {err}"));
            assert!(!tile.vertices_uen.is_empty());
            assert!(!tile.tri_verts.is_empty());
            assert!(!tile.atlases.is_empty());
            for v in &tile.vertices_uen {
                assert!(v[0].is_finite() && v[1].is_finite() && v[2].is_finite());
            }
            for uv in &tile.uvs {
                assert!(uv[0].is_finite() && uv[1].is_finite());
            }
            decoded_ok += 1;
            total_verts += tile.vertices_uen.len();
            total_tris += tile.tri_verts.len();

            if idx == 1011 {
                vauxhall_h0 = Some(tile);
            } else if idx == 1009 {
                vauxhall_h1 = Some(tile);
            }
        }

        assert_eq!(decoded_ok, 95, "must decode all 95 valid London C3M tiles");
        assert_eq!(total_verts, 356_821, "exact unique vertex count across 95 tiles");
        assert_eq!(total_tris, 647_862, "exact triangle count across 95 tiles");

        // 4) Verify Vauxhall h=0 (#1011) + h=1 (#1009) ENU stitching + HEIC atlas decode!
        let h0 = vauxhall_h0.expect("Vauxhall h=0 #1011");
        let h1 = vauxhall_h1.expect("Vauxhall h=1 #1009");
        let frame = EnuFrame::from_lla(h0.origin_lla.0, h0.origin_lla.1, h0.origin_lla.2);
        let h0_subs = h0.build_enu_submeshes(&frame);
        let h1_subs = h1.build_enu_submeshes(&frame);
        assert!(!h0_subs.is_empty() && !h1_subs.is_empty());

        let max_up_h0 = h0_subs
            .iter()
            .flat_map(|s| s.positions_enu.as_chunks::<3>().0.iter().map(|p| p[2]))
            .fold(f32::NEG_INFINITY, f32::max);
        let min_up_h1 = h1_subs
            .iter()
            .flat_map(|s| s.positions_enu.as_chunks::<3>().0.iter().map(|p| p[2]))
            .fold(f32::INFINITY, f32::min);
        let max_up_h1 = h1_subs
            .iter()
            .flat_map(|s| s.positions_enu.as_chunks::<3>().0.iter().map(|p| p[2]))
            .fold(f32::NEG_INFINITY, f32::max);
        // h=1 sits directly atop h=0 (~95..185 m above ground)
        assert!(
            (max_up_h0 - min_up_h1).abs() < 10.0,
            "h=0 top ({max_up_h0:.2}m) and h=1 bottom ({min_up_h1:.2}m) should meet cleanly"
        );
        assert!(
            max_up_h1 > max_up_h0 + 50.0,
            "h=1 skyscrapers should tower above h=0 ({max_up_h1:.2}m vs {max_up_h0:.2}m)"
        );

        // Verify HEIC atlas decodes natively on macOS to 512x512 RGBA
        #[cfg(target_os = "macos")]
        {
            let (rgba, w, h) = h0.atlases[0].decode_rgba().expect("decode HEIC atlas");
            assert_eq!((w, h, rgba.len()), (512, 512, 512 * 512 * 4));
        }
    }
}
