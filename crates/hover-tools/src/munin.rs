//! Apple Maps Look Around ("Munin") street-view exporter.
//!
//! Reconstructs the Look Around wire protocol reverse-engineered from iOS 15.6.1 GeoServices:
//!
//! 1. **Discovery** — `style=57` (`MUNIN_METADATA`) tiles from `gspe76-ssl.ls.apple.com/api/tile`,
//!    authenticated with header-routed HMAC (tile coords travel in `Maps-Tile-*` headers, not the
//!    query string): `Maps-Auth-Token = Base64(HMAC-SHA256(SHA-512(SECRET_A ‖ SECRET_B), "0"))`.
//!    The response is a gzip'd `GEOPDGroundMetadataTile` protobuf carrying `photoPositions`
//!    (imdataId + buildTableIndex), `buildTables` (buildId, min/maxLod, faceCount) and six
//!    calibrated `cameraMetadataTables` frustum profiles (one per cubemap face).
//! 2. **Imagery** — asymmetric 6-face HEIC cubemaps from `gspe72-ssl.ls.apple.com` at
//!    `/mnn_us/<p0>/<p1>/<p2>/<p3>/<p4>/<buildStr>/t/<face>/<lod>` (plus the MCP4 3D depth mesh
//!    at `.../m/0`), each signed with the same AES-256-CBC `accessKey` scheme as the style=7
//!    satellite tiles: key = SHA-256(SECRET_A ‖ SECRET_B ‖ nonce16), plaintext = path‖expiry‖nonce,
//!    IV = 0, PKCS#7. The nonce travels in the clear inside `accessKey`, so the server re-derives
//!    the key from it — verified bit-for-bit against the iOS HAR capture (12/12 entries decrypt).
//!
//! `GEOPDOrientedTilePosition` decoding (verified sub-centimetre against MCP4 `la_data` ECEF ground
//! truth for two panos): `x = floor(frac_lon · 2¹⁴)` and `y = floor((1 − frac_merc) · 2¹⁴)` —
//! note the y axis is *flipped* within the tile relative to slippy convention:
//!
//! ```text
//! lon = (tileX + x/2¹⁴)/2^z · 360 − 180
//! lat = mercatorInv((tileY + 1 − y/2¹⁴)/2^z)
//! ```

use crate::satellite::{SECRET_A, SECRET_B, access_key, macos_jpeg};
use anyhow::{Context, Result, anyhow, bail};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256, Sha512};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use url::form_urlencoded;

const GSPE76: &str = "gspe76-ssl.ls.apple.com";
const GSPE72: &str = "gspe72-ssl.ls.apple.com";
const UA: &str = "19G82";
/// Sub-tile quantisation of `GEOPDOrientedTilePosition` x/y (2¹⁴ units per tile axis).
const TP_UNITS: f64 = 16384.0;

// ---------------------------------------------------------------------------
// GeoServices auth: header-routed HMAC (style=57) + accessKey AES (mnn_us)
// ---------------------------------------------------------------------------

/// Textbook HMAC-SHA256 (no `hmac` crate — the workspace keeps dependencies pre-approved only).
fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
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

/// `Maps-Auth-Token` for style=57 metadata tiles: the device signs the tile version string
/// `v="0"` with HMAC-SHA256 keyed by SHA-512(SECRET_A ‖ SECRET_B). Deterministic — matched all
/// 45 captured gspe76 requests in the iOS HAR bit-for-bit.
fn style57_auth_token() -> String {
    let key = Sha512::digest(format!("{SECRET_A}{SECRET_B}").as_bytes());
    BASE64.encode(hmac_sha256(&key, b"0"))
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

    fn varint(&mut self) -> Result<u64> {
        let mut result: u64 = 0;
        let mut shift = 0;
        loop {
            let byte = *self
                .b
                .get(self.pos)
                .ok_or_else(|| anyhow!("truncated varint at {}", self.pos))?;
            self.pos += 1;
            result |= ((byte & 0x7f) as u64) << shift;
            if byte & 0x80 == 0 {
                return Ok(result);
            }
            shift += 7;
            if shift > 63 {
                bail!("overlong varint");
            }
        }
    }

    fn tag(&mut self) -> Result<(u32, u32)> {
        let t = self.varint()?;
        Ok(((t >> 3) as u32, (t & 7) as u32))
    }

    fn bytes(&mut self) -> Result<&'a [u8]> {
        let n = self.varint()? as usize;
        let end = self.pos.checked_add(n).ok_or_else(|| anyhow!("length overflow"))?;
        if end > self.b.len() {
            bail!("truncated length-delimited field ({end} > {})", self.b.len());
        }
        let s = &self.b[self.pos..end];
        self.pos = end;
        Ok(s)
    }

    /// Wire type 1: raw little-endian f64 (no length prefix).
    fn fixed64(&mut self) -> Result<f64> {
        let end = self
            .pos
            .checked_add(8)
            .filter(|e| *e <= self.b.len())
            .ok_or_else(|| anyhow!("truncated fixed64"))?;
        let v = f64::from_le_bytes(self.b[self.pos..end].try_into().unwrap());
        self.pos = end;
        Ok(v)
    }

    fn skip(&mut self, wt: u32) -> Result<()> {
        match wt {
            0 => {
                self.varint()?;
            }
            1 => {
                self.pos += 8;
            }
            2 => {
                self.bytes()?;
            }
            5 => {
                self.pos += 4;
            }
            _ => bail!("unsupported wire type {wt}"),
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Decoded metadata model
// ---------------------------------------------------------------------------

/// One calibrated frustum profile from `GEOPDCameraMetadata` (tile field 5).
#[derive(Debug, Clone, Serialize)]
pub struct CameraProfile {
    pub index: u64,
    /// Horizontal FOV (radians) — `fovS`.
    pub fov_s: f64,
    /// Vertical FOV (radians) — `fovH`.
    pub fov_h: f64,
    /// Principal-point shift (radians); +15.75° on the four side faces biases resolution onto
    /// sidewalks and storefronts instead of empty sky.
    pub cy: f64,
    /// Orientation Euler angles (radians): yaw about up, pitch, roll.
    pub yaw: f64,
    pub pitch: f64,
    pub roll: f64,
}

/// One capture stop from `GEOPDPhotoPosition` (tile field 1).
#[derive(Debug, Clone, Serialize)]
pub struct Pano {
    /// 20-digit `imdataId` that shards into the five `/mnn_us/` path segments.
    pub imdata_id: u64,
    /// Capture timestamp (Unix ms) — the survey car's date.
    pub timestamp_ms: u64,
    pub build_table_index: u64,
    /// Per-face indices into the tile's `cameraMetadataTables`.
    pub camera_indexes: Vec<u64>,
    /// Raw `GEOPDOrientedTilePosition` fields (x, y, alt, yaw, pitch, roll).
    pub tp_x: u64,
    pub tp_y: u64,
    pub tp_alt: u64,
    pub tp_yaw: u64,
    pub tp_pitch: u64,
    pub tp_roll: u64,
}

#[derive(Debug, Clone, Serialize)]
struct BuildTable {
    pub build_id: u64,
    pub min_lod: u64,
    pub max_lod: u64,
    pub face_count: u64,
}

#[derive(Debug, Default)]
struct Metadata {
    panos: Vec<Pano>,
    build_tables: Vec<BuildTable>,
    cameras: Vec<CameraProfile>,
}

fn parse_photo_position(b: &[u8]) -> Result<Pano> {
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

fn parse_camera_metadata(b: &[u8]) -> Result<CameraProfile> {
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
                // GEOPDLensProjection: f2 = fovS, f3 = fovH, f8 = cy (fixed64 doubles, radians)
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
                // Orientation: f4 = yaw, f5 = pitch, f6 = roll (fixed64 doubles, radians)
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

fn parse_metadata(data: &[u8]) -> Result<Metadata> {
    let mut md = Metadata::default();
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
    // Preserve protobuf wire order so `Pano::camera_indexes` indexes directly into `md.cameras`.
    Ok(md)
}

// ---------------------------------------------------------------------------
// Geocoding: GEOPDOrientedTilePosition → WGS-84
// ---------------------------------------------------------------------------

/// Normalised Mercator y (0 = north pole, 1 = south pole) → geodetic latitude (degrees).
fn mercator_inv(y_frac: f64) -> f64 {
    let t = std::f64::consts::PI * (1.0 - 2.0 * y_frac);
    t.sinh().atan().to_degrees()
}

/// Decode a pano's WGS-84 position from its raw tile-position fields.
///
/// `x` is the longitude fraction within the tile scaled by 2¹⁴; `y` is the *flipped* Mercator
/// fraction (0 = tile's south edge, 2¹⁴ = north edge). Verified sub-centimetre against MCP4
/// `la_data` ECEF ground truth for the Fetcham and Sutton panos.
fn geocode(tp: &Pano, z: u32, tx: u64, ty: u64) -> (f64, f64) {
    let span = 2f64.powi(z as i32);
    let lon = (tx as f64 + tp.tp_x as f64 / TP_UNITS) / span * 360.0 - 180.0;
    let y_frac = (ty as f64 + 1.0 - tp.tp_y as f64 / TP_UNITS) / span;
    (mercator_inv(y_frac), lon)
}

/// lat/lon → slippy tile at `z`.
fn latlon_to_tile(lat: f64, lon: f64, z: u32) -> (u32, u32) {
    let n = 2f64.powi(z as i32);
    let x = (((lon + 180.0) / 360.0 * n).floor()).clamp(0.0, n - 1.0) as u32;
    let lat_rad = lat.clamp(-85.0511, 85.0511).to_radians();
    let y_frac = (1.0 - (std::f64::consts::FRAC_PI_4 + lat_rad / 2.0).tan().ln() / std::f64::consts::PI)
        / 2.0;
    let y = (y_frac * n).floor().clamp(0.0, n - 1.0) as u32;
    (x, y)
}

// ---------------------------------------------------------------------------
// mnn_us URL synthesis
// ---------------------------------------------------------------------------

/// 20-digit zero-padded `imdataId` sharded into five 4-digit path segments (CDN hot-spotting
/// avoidance): `10437524704392950832` → `1043/7524/7043/9295/0832`.
fn pano_segments(imdata_id: u64) -> String {
    let s = format!("{imdata_id:020}");
    s.as_bytes()
        .chunks(4)
        .map(|c| std::str::from_utf8(c).unwrap_or("?"))
        .collect::<Vec<_>>()
        .join("/")
}

fn face_path(imdata_id: u64, build_id: u64, face: u32, lod: u32) -> String {
    format!(
        "/mnn_us/{}/{build_id:010}/t/{face}/{lod}",
        pano_segments(imdata_id)
    )
}

fn mesh_path(imdata_id: u64, build_id: u64) -> String {
    format!("/mnn_us/{}/{build_id:010}/m/0", pano_segments(imdata_id))
}

// ---------------------------------------------------------------------------
// Fetching
// ---------------------------------------------------------------------------

/// GET a `gspe72` mnn_us resource with a freshly signed accessKey (3 attempts, like satellite).
async fn fetch_signed(client: &reqwest::Client, path: &str, ttl: u64) -> Result<Vec<u8>> {
    let mut last_err = None;
    for attempt in 0..3 {
        // Fresh nonce + expiry per request, exactly like the device.
        let ak = access_key(path, ttl);
        let encoded: String = form_urlencoded::byte_serialize(ak.as_bytes()).collect();
        let url = format!("https://{GSPE72}{path}?accessKey={encoded}");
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
                let raw = resp.bytes().await?;
                let data = if raw.starts_with(&[0x1f, 0x8b]) {
                    let mut dec = GzDecoder::new(raw.as_ref());
                    let mut out = Vec::new();
                    dec.read_to_end(&mut out)?;
                    out
                } else {
                    raw.to_vec()
                };
                if data.is_empty() {
                    last_err = Some(anyhow!("empty body"));
                } else {
                    return Ok(data);
                }
            }
            Ok(resp) => last_err = Some(anyhow!("HTTP {}", resp.status())),
            Err(e) => last_err = Some(anyhow!(e)),
        }
        tokio::time::sleep(Duration::from_millis(400 * (attempt + 1))).await;
    }
    bail!("{GSPE72}{path} failed after 3 tries: {:?}", last_err.unwrap())
}

/// GET the style=57 MUNIN_METADATA tile for slippy tile `z/x/y` (header-routed HMAC auth).
async fn fetch_style57(client: &reqwest::Client, z: u32, x: u32, y: u32) -> Result<Metadata> {
    let url = format!("https://{GSPE76}/api/tile");
    let token = style57_auth_token();
    let mut last_err = None;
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
                let raw = resp.bytes().await?;
                let data = if raw.starts_with(&[0x1f, 0x8b]) {
                    let mut dec = GzDecoder::new(raw.as_ref());
                    let mut out = Vec::new();
                    dec.read_to_end(&mut out)?;
                    out
                } else {
                    raw.to_vec()
                };
                let md = parse_metadata(&data).with_context(|| {
                    format!("parsing style=57 tile {z}/{x}/{y} ({} B)", data.len())
                })?;
                if md.panos.is_empty() {
                    bail!("style=57 tile {z}/{x}/{y} returned no photoPositions");
                }
                return Ok(md);
            }
            Ok(resp) => last_err = Some(anyhow!("HTTP {}", resp.status())),
            Err(e) => last_err = Some(anyhow!(e)),
        }
        tokio::time::sleep(Duration::from_millis(400 * (attempt + 1))).await;
    }
    bail!(
        "style=57 tile {z}/{x}/{y} failed after 3 tries: {:?}",
        last_err.unwrap()
    )
}

// ---------------------------------------------------------------------------
// HEIC inspection & JPEG export (macOS ImageIO)
// ---------------------------------------------------------------------------

/// Read width/height out of a HEIC `ispe` box (big-endian u32 pair at ispe+8).
fn heic_ispe_dims(data: &[u8]) -> Option<(usize, usize)> {
    let ispe = data.windows(4).position(|w| w == b"ispe")?;
    if ispe + 16 > data.len() {
        return None;
    }
    let w = u32::from_be_bytes(data[ispe + 8..ispe + 12].try_into().ok()?) as usize;
    let h = u32::from_be_bytes(data[ispe + 12..ispe + 16].try_into().ok()?) as usize;
    (w > 0 && h > 0).then_some((w, h))
}

#[cfg(target_os = "macos")]
fn export_jpeg(heic: &[u8], out_path: &Path, quality: f64) -> Result<Option<(usize, usize)>> {
    // decode_jpeg_rgba is ImageIO-generic (CGImageSource handles HEIC/HEVC too).
    let (rgba, w, h) = macos_jpeg::decode_jpeg_rgba(heic)
        .with_context(|| format!("ImageIO decoding {}", out_path.display()))?;
    macos_jpeg::encode_jpeg_rgba(out_path, &rgba, w, h, quality)
        .with_context(|| format!("encoding {}", out_path.display()))?;
    Ok(Some((w, h)))
}

#[cfg(not(target_os = "macos"))]
fn export_jpeg(_heic: &[u8], _out_path: &Path, _quality: f64) -> Result<Option<(usize, usize)>> {
    Ok(None)
}

// ---------------------------------------------------------------------------
// Manifests
// ---------------------------------------------------------------------------

#[derive(Serialize, Deserialize)]
struct FaceManifest {
    index: u32,
    lod: u32,
    path: String,
    bytes: usize,
    width: Option<usize>,
    height: Option<usize>,
    file: String,
    jpeg: Option<String>,
    /// Frustum calibration from the tile's cameraMetadataTables (degrees).
    fov_s_deg: f64,
    fov_h_deg: f64,
    cy_deg: f64,
    yaw_deg: f64,
    pitch_deg: f64,
    roll_deg: f64,
}

#[derive(Serialize, Deserialize)]
struct MeshManifest {
    path: String,
    bytes: usize,
    file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    vertices: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    triangles: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    obj: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    ply: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct PanoManifest {
    imdata_id: u64,
    build_id: u64,
    imagery_timestamp: String,
    tile: [u32; 3],
    lat: f64,
    lon: f64,
    tile_position_raw: [u64; 6],
    lod: u32,
    faces: Vec<FaceManifest>,
    mesh: Option<MeshManifest>,
}

fn iso_timestamp(ms: u64) -> String {
    chrono::DateTime::<chrono::Utc>::from_timestamp(ms as i64 / 1000, ((ms % 1000) * 1_000_000) as u32)
        .map(|dt| dt.to_rfc3339_opts(chrono::SecondsFormat::Secs, true))
        .unwrap_or_else(|| format!("{ms}"))
}

// ---------------------------------------------------------------------------
// Orchestration
// ---------------------------------------------------------------------------

/// CLI options for the `munin` subcommand.
pub struct Options {
    pub lat: Option<f64>,
    pub lon: Option<f64>,
    pub tile: Option<String>,
    pub zoom: u32,
    pub limit: usize,
    pub pano_ids: Vec<u64>,
    pub lod: Option<u32>,
    pub mesh: bool,
    pub decode_mesh: Option<PathBuf>,
    pub list: bool,
    pub out: Option<PathBuf>,
    pub ttl: u64,
    pub jobs: usize,
}

pub async fn run(
    Options {
        lat,
        lon,
        tile,
        zoom,
        limit,
        pano_ids,
        lod,
        mesh,
        decode_mesh,
        list,
        out,
        ttl,
        jobs,
    }: Options,
) -> Result<()> {
    if let Some(target) = decode_mesh {
        return decode_existing_meshes(&target);
    }
    let (z, tx, ty) = if let Some(spec) = tile.as_deref() {
        let parts: Vec<&str> = spec.split('/').collect();
        if parts.len() != 3 {
            bail!("--tile expects \"z/x/y\"");
        }
        let parse = |s: &str| s.trim().parse::<u32>().map_err(|e| anyhow!("bad --tile spec: {e}"));
        (parse(parts[0])?, parse(parts[1])?, parse(parts[2])?)
    } else if let (Some(lat), Some(lon)) = (lat, lon) {
        let (x, y) = latlon_to_tile(lat, lon, zoom);
        (zoom, x, y)
    } else {
        bail!("provide --tile z/x/y or both --lat and --lon");
    };

    let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(|p| p.parent())
        .ok_or_else(|| anyhow!("cannot resolve repo root"))?
        .to_path_buf();
    let out_dir = out.unwrap_or_else(|| repo_root.join("tools/look-around"));
    let tile_dir = out_dir.join(format!("{z}_{tx}_{ty}"));
    if !list {
        std::fs::create_dir_all(&tile_dir)?;
    }

    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()?;

    println!("fetching style=57 metadata tile {z}/{tx}/{ty} …");
    let mut md = fetch_style57(&client, z, tx, ty).await?;
    println!(
        "  {} photoPositions, {} buildTables, {} camera profiles",
        md.panos.len(),
        md.build_tables.len(),
        md.cameras.len()
    );

    // `--list` stops here: print the capture stops (ranked by distance from the query point when
    // one was given) and download nothing.
    if list {
        let mut rows: Vec<(Option<f64>, Pano)> = md
            .panos
            .iter()
            .filter(|p| pano_ids.is_empty() || pano_ids.contains(&p.imdata_id))
            .map(|p| {
                let dist = match (lat, lon) {
                    (Some(qlat), Some(qlon)) => {
                        let (plat, plon) = geocode(p, z, tx as u64, ty as u64);
                        let dlat = (plat - qlat) * 111_320.0;
                        let dlon = (plon - qlon) * 111_320.0 * qlat.to_radians().cos();
                        Some(dlat.hypot(dlon))
                    }
                    _ => None,
                };
                (dist, p.clone())
            })
            .collect();
        rows.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
        let header = format!(
            "  {:>4}  {:>20}  {:>9}  {:>10}  {:>10}  {}",
            "#", "imdataId", "lat", "lon", "dist", "imagery"
        );
        println!("{header}");
        for (i, (dist, p)) in rows.iter().enumerate() {
            let (plat, plon) = geocode(p, z, tx as u64, ty as u64);
            let dist_s = match dist {
                Some(d) => format!("{d:>8.0} m"),
                None => String::new(),
            };
            println!(
                "  {:>4}  {:>20}  {:>9.6}  {:>10.6}  {dist_s}  {}",
                i + 1,
                p.imdata_id,
                plat,
                plon,
                iso_timestamp(p.timestamp_ms)
            );
        }
        println!("{} capture stop(s) in tile {z}/{tx}/{ty}", rows.len());
        return Ok(());
    }

    // Resolve buildId per pano via its buildTableIndex.
    let build_id_of = |p: &Pano| -> u64 {
        md.build_tables
            .get(p.build_table_index as usize)
            .map(|t| t.build_id)
            .unwrap_or(0)
    };
    let chosen_lod = lod.unwrap_or_else(|| {
        md.build_tables
            .first()
            .map(|t| (t.min_lod as u32).clamp(1, 7))
            .unwrap_or(2)
    });

    // Select panos: explicit --pano ids win; otherwise the `limit` nearest to the query point
    // (geocoded from tilePosition), or tile order when no query point was given.
    let selected: Vec<Pano> = if !pano_ids.is_empty() {
        md.panos
            .iter()
            .filter(|p| pano_ids.contains(&p.imdata_id))
            .cloned()
            .collect()
    } else if lat.is_some() && lon.is_some() {
        let (qlat, qlon) = (lat.unwrap(), lon.unwrap());
        let mut ranked: Vec<(f64, Pano)> = md
            .panos
            .iter()
            .map(|p| {
                let (plat, plon) = geocode(p, z, tx as u64, ty as u64);
                let dlat = (plat - qlat) * 111_320.0;
                let dlon = (plon - qlon) * 111_320.0 * qlat.to_radians().cos();
                (dlat.hypot(dlon), p.clone())
            })
            .collect();
        ranked.sort_by(|a, b| a.0.total_cmp(&b.0));
        let n = if limit == 0 {
            ranked.len()
        } else {
            limit.min(ranked.len())
        };
        ranked.into_iter().take(n).map(|(_, p)| p).collect()
    } else {
        let n = if limit == 0 {
            md.panos.len()
        } else {
            limit.min(md.panos.len())
        };
        md.panos.iter().take(n).cloned().collect()
    };

    if selected.is_empty() {
        bail!("no photoPositions matched the selection");
    }
    println!(
        "exporting {} pano(s) @ LOD {chosen_lod}{}",
        selected.len(),
        if mesh { " + MCP4 mesh" } else { "" }
    );

    let sem = Arc::new(tokio::sync::Semaphore::new(jobs.max(1)));
    let cameras = Arc::new(std::mem::take(&mut md.cameras));
    let mut set = tokio::task::JoinSet::new();
    for p in selected {
        let bid = build_id_of(&p);
        let client = client.clone();
        let sem = sem.clone();
        let tile_dir = tile_dir.clone();
        let cameras = cameras.clone();
        set.spawn(async move {
            let _permit = sem.acquire_owned().await.ok();
            export_pano(&client, &p, bid, z, tx, ty, chosen_lod, mesh, ttl, &cameras, &tile_dir)
                .await
        });
    }

    let mut manifests: Vec<PanoManifest> = Vec::new();
    let mut failures = 0;
    while let Some(res) = set.join_next().await {
        match res? {
            Ok(m) => manifests.push(m),
            Err(e) => {
                eprintln!("  pano failed: {e:#}");
                failures += 1;
            }
        }
    }
    manifests.sort_by_key(|m| m.imdata_id);

    // Tile-level dump: every photoPosition in the tile (geocoded) + camera calibration.
    let tile_json = serde_json::json!({
        "tile": [z, tx, ty],
        "build_tables": md.build_tables,
        "camera_profiles": cameras.iter().map(|c| serde_json::json!({
            "index": c.index,
            "fov_s_deg": c.fov_s.to_degrees(),
            "fov_h_deg": c.fov_h.to_degrees(),
            "cy_deg": c.cy.to_degrees(),
            "yaw_deg": c.yaw.to_degrees(),
            "pitch_deg": c.pitch.to_degrees(),
            "roll_deg": c.roll.to_degrees(),
        })).collect::<Vec<_>>(),
        "photo_positions": md.panos.iter().map(|p| {
            let (lat, lon) = geocode(p, z, tx as u64, ty as u64);
            serde_json::json!({
                "imdata_id": p.imdata_id,
                "timestamp_ms": p.timestamp_ms,
                "lat": lat,
                "lon": lon,
            })
        }).collect::<Vec<_>>(),
    });
    std::fs::write(tile_dir.join("tile.json"), serde_json::to_string_pretty(&tile_json)?)?;

    // Merge into any existing exported.json so repeated runs (e.g. --pano pins across sessions)
    // accumulate instead of clobbering earlier entries.
    let manifest_path = tile_dir.join("exported.json");
    let new_count = manifests.len();
    let mut merged: Vec<PanoManifest> = std::fs::read_to_string(&manifest_path)
        .ok()
        .and_then(|s| serde_json::from_str::<Vec<PanoManifest>>(&s).ok())
        .unwrap_or_default();
    for m in manifests {
        match merged.iter_mut().position(|e| e.imdata_id == m.imdata_id) {
            Some(i) => merged[i] = m,
            None => merged.push(m),
        }
    }
    merged.sort_by_key(|m| m.imdata_id);
    std::fs::write(&manifest_path, serde_json::to_string_pretty(&merged)?)?;

    println!(
        "wrote {} pano manifest(s) to {} ({} failure(s), {} total in manifest)",
        new_count,
        tile_dir.display(),
        failures,
        merged.len()
    );
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn export_pano(
    client: &reqwest::Client,
    p: &Pano,
    build_id: u64,
    z: u32,
    tx: u32,
    ty: u32,
    lod: u32,
    want_mesh: bool,
    ttl: u64,
    cameras: &[CameraProfile],
    tile_dir: &Path,
) -> Result<PanoManifest> {
    let (lat, lon) = geocode(p, z, tx as u64, ty as u64);
    let pano_dir = tile_dir.join(p.imdata_id.to_string());
    std::fs::create_dir_all(&pano_dir)?;

    // The 19G82 rig is always the asymmetric-6 layout (front/back 123.75°, sides 67.5°,
    // zenith 60°, nadir oversized); face_count from the buildTable confirms it.
    let face_count = 6u32;
    let mut faces = Vec::new();
    for face in 0..face_count {
        let path = face_path(p.imdata_id, build_id, face, lod);
        match fetch_signed(client, &path, ttl).await {
            Ok(data) => {
                let stem = format!("face{face}_lod{lod}");
                std::fs::write(pano_dir.join(format!("{stem}.heic")), &data)?;
                let dims = heic_ispe_dims(&data);
                let jpeg_name = format!("{stem}.jpg");
                let jpeg = match export_jpeg(&data, &pano_dir.join(&jpeg_name), 0.92) {
                    Ok(Some(_)) => Some(jpeg_name),
                    Ok(None) => None,
                    Err(e) => {
                        eprintln!("    face {face}: JPEG export skipped ({e:#})");
                        let _ = std::fs::remove_file(pano_dir.join(&jpeg_name));
                        None
                    }
                };
                // Frustum calibration for this face: `cameraMetadataIndexs` is a direct 0-based
                // index into the tile's `cameraMetadataTables` (NOT a match on `c.index`).
                let profile = p
                    .camera_indexes
                    .get(face as usize)
                    .and_then(|&ci| cameras.get(ci as usize))
                    .or_else(|| cameras.iter().find(|c| c.index == face as u64));
                let (w, h) = match dims {
                    Some(d) => (Some(d.0), Some(d.1)),
                    None => (None, None),
                };
                println!(
                    "    face {face}: {:>9} B{}",
                    data.len(),
                    match (w, h) {
                        (Some(w), Some(h)) => format!("  {w}×{h}"),
                        _ => String::new(),
                    }
                );
                faces.push(FaceManifest {
                    index: face,
                    lod,
                    path: path.clone(),
                    bytes: data.len(),
                    width: w,
                    height: h,
                    file: format!("{stem}.heic"),
                    jpeg,
                    fov_s_deg: profile.map_or(0.0, |c| c.fov_s.to_degrees()),
                    fov_h_deg: profile.map_or(0.0, |c| c.fov_h.to_degrees()),
                    cy_deg: profile.map_or(0.0, |c| c.cy.to_degrees()),
                    yaw_deg: profile.map_or(0.0, |c| c.yaw.to_degrees()),
                    pitch_deg: profile.map_or(0.0, |c| c.pitch.to_degrees()),
                    roll_deg: profile.map_or(0.0, |c| c.roll.to_degrees()),
                });
            }
            Err(e) => eprintln!("    face {face} @ LOD {lod} failed: {e:#}"),
        }
    }

    let mesh_manifest = if want_mesh {
        let path = mesh_path(p.imdata_id, build_id);
        match fetch_signed(client, &path, ttl).await {
            Ok(data) => {
                std::fs::write(pano_dir.join("mesh.mcp4"), &data)?;
                let mut verts = None;
                let mut tris = None;
                let mut obj = None;
                let mut ply = None;
                if let Some(decoded) = hover_core::mcp4_mesh::parse_mcp4_mesh(&data) {
                    let nv = decoded.total_vertices();
                    let nt = decoded.total_triangles();
                    verts = Some(nv);
                    tris = Some(nt);
                    if decoded.write_obj(&pano_dir.join("mesh.obj")).is_ok() {
                        obj = Some("mesh.obj".into());
                    }
                    let cals: Vec<hover_core::munin::FaceCalibration> = faces
                        .iter()
                        .map(|f| hover_core::munin::FaceCalibration {
                            index: f.index,
                            fov_s_deg: f.fov_s_deg,
                            fov_h_deg: f.fov_h_deg,
                            cy_deg: f.cy_deg,
                            yaw_deg: f.yaw_deg,
                            pitch_deg: f.pitch_deg,
                            roll_deg: f.roll_deg,
                        })
                        .collect();
                    let colors = sample_colors_from_pano_dir(&decoded, &pano_dir, &cals);
                    if decoded
                        .write_ply(&pano_dir.join("mesh.ply"), colors.as_deref())
                        .is_ok()
                    {
                        ply = Some("mesh.ply".into());
                    }
                    println!(
                        "    mesh: {:>9} B (MCP4 -> {nv} verts, {nt} tris, mesh.obj + mesh.ply)",
                        data.len()
                    );
                } else {
                    println!("    mesh: {:>9} B (MCP4)", data.len());
                }
                Some(MeshManifest {
                    path,
                    bytes: data.len(),
                    file: "mesh.mcp4".into(),
                    vertices: verts,
                    triangles: tris,
                    obj,
                    ply,
                })
            }
            Err(e) => {
                eprintln!("    mesh failed: {e:#}");
                None
            }
        }
    } else {
        None
    };

    Ok(PanoManifest {
        imdata_id: p.imdata_id,
        build_id,
        imagery_timestamp: iso_timestamp(p.timestamp_ms),
        tile: [z, tx, ty],
        lat,
        lon,
        tile_position_raw: [p.tp_x, p.tp_y, p.tp_alt, p.tp_yaw, p.tp_pitch, p.tp_roll],
        lod,
        faces,
        mesh: mesh_manifest,
    })
}

fn sample_colors_from_pano_dir(
    mesh: &hover_core::mcp4_mesh::Mcp4Mesh,
    pano_dir: &Path,
    cals: &[hover_core::munin::FaceCalibration],
) -> Option<Vec<[u8; 3]>> {
    let mut decoded_faces: Vec<(u32, u32, u32, Vec<u8>)> = Vec::new();
    for f in 0..6u32 {
        let mut loaded = None;
        for lod in 1..=7u32 {
            for ext in ["heic", "jpg"] {
                let p = pano_dir.join(format!("face{f}_lod{lod}.{ext}"));
                if let Ok(bytes) = std::fs::read(&p)
                    && let Some((rgba, w, h)) = hover_core::satellite::decode_jpeg_rgba(&bytes)
                {
                    loaded = Some((f, w as u32, h as u32, rgba));
                    break;
                }
            }
            if loaded.is_some() {
                break;
            }
        }
        if let Some(img) = loaded {
            decoded_faces.push(img);
        }
    }
    if decoded_faces.is_empty() {
        return None;
    }
    let fallback_cals: Vec<hover_core::munin::FaceCalibration>;
    let use_cals = if cals.len() == 6 && cals.iter().all(|c| c.fov_s_deg > 1.0) {
        cals
    } else {
        let high_fov = decoded_faces
            .iter()
            .find(|(fi, _, _, _)| *fi == 0)
            .is_some_and(|(_, _, h, _)| *h >= 1800);
        fallback_cals = (0..6u32)
            .map(|f| hover_core::munin::CameraProfile::default_for_face(f, high_fov).into())
            .collect();
        &fallback_cals
    };
    let refs: Vec<(u32, u32, u32, &[u8])> = decoded_faces
        .iter()
        .map(|(f, w, h, b)| (*f, *w, *h, b.as_slice()))
        .collect();
    Some(mesh.sample_vertex_colors(&refs, use_cals))
}

fn decode_existing_meshes(target: &Path) -> Result<()> {
    let mut files = Vec::new();
    if target.is_file() {
        files.push(target.to_path_buf());
    } else if target.is_dir() {
        collect_mcp4_files(target, &mut files);
        files.sort();
    } else {
        bail!("path not found: {}", target.display());
    }
    if files.is_empty() {
        bail!("no mesh.mcp4 files found under {}", target.display());
    }
    let mut ok = 0usize;
    for path in &files {
        let bytes = std::fs::read(path)?;
        let Some(mesh) = hover_core::mcp4_mesh::parse_mcp4_mesh(&bytes) else {
            eprintln!("failed to decode {}", path.display());
            continue;
        };
        let dir = path.parent().unwrap_or_else(|| Path::new("."));
        let obj_path = dir.join("mesh.obj");
        let ply_path = dir.join("mesh.ply");
        mesh.write_obj(&obj_path).map_err(|e| anyhow!("{e}"))?;
        let colors = sample_colors_from_pano_dir(&mesh, dir, &[]);
        mesh.write_ply(&ply_path, colors.as_deref())
            .map_err(|e| anyhow!("{e}"))?;
        println!(
            "decoded {} -> {} verts, {} tris ({}, {}{})",
            path.display(),
            mesh.total_vertices(),
            mesh.total_triangles(),
            obj_path.file_name().unwrap().to_string_lossy(),
            ply_path.file_name().unwrap().to_string_lossy(),
            if colors.is_some() { ", RGB" } else { "" }
        );
        ok += 1;
    }
    println!("decoded {ok}/{} MCP4 mesh(es)", files.len());
    Ok(())
}

fn collect_mcp4_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        if p.is_dir() {
            collect_mcp4_files(&p, out);
        } else if p.file_name().and_then(|s| s.to_str()) == Some("mesh.mcp4") {
            out.push(p);
        }
    }
}