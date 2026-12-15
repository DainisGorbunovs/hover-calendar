//! Live Apple Maps `style=7` satellite tile signer, async fetcher, macOS ImageIO JPEG decoder,
//! and bounded memory + write-once disk cache for deep globe zoom.
//!
//! Zero external subprocesses.

use crate::globe::{GlobeCamera, MAX_MERCATOR_LAT};
use aes::Aes256;
use aes::cipher::{BlockEncrypt, KeyInit, generic_array::GenericArray};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use flate2::read::GzDecoder;
use rand::Rng;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::Semaphore;
use url::form_urlencoded;

pub(crate) const SECRET_A: &str = "4cjLaD4jGRwlQ9U";
pub(crate) const SECRET_B: &str = "72xIzEBe0vHBmf9";
const TILE_SET_VERSION: &str = "10491";
const HOST: &str = "gspe11-ssl.ls.apple.com";

pub const SATELLITE_TILE_SIZE: usize = 256;
pub const SATELLITE_MIN_LIVE_ZOOM: u32 = 6;
pub const SATELLITE_MAX_LIVE_ZOOM: u32 = 16;

const MAX_GRID_COLS: u32 = 8;
const MAX_GRID_ROWS: u32 = 7;
const MAX_CACHED_TILES: usize = 512;
const MAX_DISK_CACHE_BYTES: u64 = 256 * 1024 * 1024;
const PRUNE_CHECK_INTERVAL: usize = 200;
const MAX_CONCURRENT_FETCHES: usize = 16;

// ---------------------------------------------------------------------------
// GeoServices Mode A accessKey: AES-256-CBC (IV=0, PKCS#7) using vetted `aes` + `sha2`
// ---------------------------------------------------------------------------

fn nonce16() -> String {
    const ALPHABET: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    let mut rng = rand::thread_rng();
    (0..16)
        .map(|_| ALPHABET[rng.gen_range(0..ALPHABET.len())] as char)
        .collect()
}

pub fn aes256_cbc_encrypt_zero_iv_pkcs7(key: &[u8; 32], plaintext: &[u8]) -> Vec<u8> {
    let cipher = Aes256::new(GenericArray::from_slice(key));
    let pad_len = 16 - (plaintext.len() % 16);
    let mut buf = Vec::with_capacity(plaintext.len() + pad_len);
    buf.extend_from_slice(plaintext);
    buf.resize(plaintext.len() + pad_len, pad_len as u8);

    let mut prev = [0u8; 16];
    for chunk in buf.chunks_exact_mut(16) {
        for i in 0..16 {
            chunk[i] ^= prev[i];
        }
        let block = GenericArray::from_mut_slice(chunk);
        cipher.encrypt_block(block);
        prev.copy_from_slice(chunk);
    }
    buf
}

pub fn satellite_access_key(path_and_query: &str, ttl_secs: u64) -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let expiry = now + ttl_secs;
    let nonce = nonce16();
    let mut hasher = Sha256::new();
    hasher.update(SECRET_A.as_bytes());
    hasher.update(SECRET_B.as_bytes());
    hasher.update(nonce.as_bytes());
    let key: [u8; 32] = hasher.finalize().into();

    let plaintext = format!("{path_and_query}{expiry}{nonce}");
    let ct = aes256_cbc_encrypt_zero_iv_pkcs7(&key, plaintext.as_bytes());
    format!("{expiry}_{nonce}_{}", BASE64.encode(ct))
}

pub fn signed_satellite_tile_url(z: u32, x: u32, y: u32, ttl_secs: u64) -> String {
    let pq = format!(
        "/tile?style=7&size=1&scale=2&v={TILE_SET_VERSION}&z={z}&x={x}&y={y}&preflight=2"
    );
    let key = satellite_access_key(&pq, ttl_secs);
    let encoded_key: String = form_urlencoded::byte_serialize(key.as_bytes()).collect();
    format!("https://{HOST}{pq}&accessKey={encoded_key}")
}

/// Fetch one Apple Maps `style=7` satellite JPEG tile (with gzip decompression and retries).
pub async fn fetch_satellite_tile(
    client: &reqwest::Client,
    z: u32,
    x: u32,
    y: u32,
    retries: usize,
) -> Option<Vec<u8>> {
    let attempts = retries.max(1);
    for attempt in 0..attempts {
        let url = signed_satellite_tile_url(z, x, y, 3600);
        if let Ok(resp) = client
            .get(&url)
            .header("User-Agent", "19G82")
            .header("Accept-Encoding", "gzip")
            .send()
            .await
            && resp.status().is_success()
            && let Ok(raw) = resp.bytes().await
        {
            let data = if raw.starts_with(&[0x1f, 0x8b]) {
                let mut dec = GzDecoder::new(raw.as_ref());
                let mut out = Vec::new();
                if dec.read_to_end(&mut out).is_ok() {
                    out
                } else {
                    Vec::new()
                }
            } else {
                raw.to_vec()
            };
            if data.starts_with(&[0xff, 0xd8]) {
                return Some(data);
            }
        }
        if attempt + 1 < attempts {
            tokio::time::sleep(Duration::from_millis(250 * (attempt + 1) as u64)).await;
        }
    }
    None
}

// ---------------------------------------------------------------------------
// macOS ImageIO + CoreGraphics + CoreFoundation FFI JPEG decoder
// ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
mod macos_jpeg {
    use std::ffi::c_void;

    type CFTypeRef = *const c_void;
    type CFAllocatorRef = *const c_void;
    type CFDataRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CGImageSourceRef = *const c_void;
    type CGImageRef = *const c_void;
    type CGColorSpaceRef = *const c_void;
    type CGContextRef = *const c_void;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGPoint {
        x: f64,
        y: f64,
    }
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGSize {
        width: f64,
        height: f64,
    }
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    const K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST: u32 = 1;
    const K_CG_BITMAP_BYTE_ORDER_32_BIG: u32 = 4 << 12;

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        static kCFAllocatorDefault: CFAllocatorRef;
        fn CFRelease(cf: CFTypeRef);
        fn CFDataCreate(allocator: CFAllocatorRef, bytes: *const u8, length: isize) -> CFDataRef;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGColorSpaceCreateDeviceRGB() -> CGColorSpaceRef;
        fn CGColorSpaceRelease(space: CGColorSpaceRef);
        fn CGImageGetWidth(image: CGImageRef) -> usize;
        fn CGImageGetHeight(image: CGImageRef) -> usize;
        fn CGImageRelease(image: CGImageRef);
        fn CGBitmapContextCreate(
            data: *mut c_void,
            width: usize,
            height: usize,
            bits_per_component: usize,
            bytes_per_row: usize,
            space: CGColorSpaceRef,
            bitmap_info: u32,
        ) -> CGContextRef;
        fn CGContextDrawImage(c: CGContextRef, rect: CGRect, image: CGImageRef);
        fn CGContextRelease(c: CGContextRef);
    }

    #[link(name = "ImageIO", kind = "framework")]
    unsafe extern "C" {
        fn CGImageSourceCreateWithData(
            data: CFDataRef,
            options: CFDictionaryRef,
        ) -> CGImageSourceRef;
        fn CGImageSourceCreateImageAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
    }

    struct CfGuard(CFTypeRef);
    impl Drop for CfGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    /// Decode a JPEG byte slice into top-down RGBA (`4 * width * height` bytes, alpha = 255).
    pub fn decode_jpeg_rgba(jpeg: &[u8]) -> Option<(Vec<u8>, usize, usize)> {
        unsafe {
            let cf_data = CFDataCreate(kCFAllocatorDefault, jpeg.as_ptr(), jpeg.len() as isize);
            if cf_data.is_null() {
                return None;
            }
            let _g_data = CfGuard(cf_data);

            let src = CGImageSourceCreateWithData(cf_data, std::ptr::null());
            if src.is_null() {
                return None;
            }
            let _g_src = CfGuard(src);

            let img = CGImageSourceCreateImageAtIndex(src, 0, std::ptr::null());
            if img.is_null() {
                return None;
            }
            let w = CGImageGetWidth(img);
            let h = CGImageGetHeight(img);
            if w == 0 || h == 0 || w > 4096 || h > 4096 {
                CGImageRelease(img);
                return None;
            }
            let mut rgba = vec![0u8; w * h * 4];

            let cs = CGColorSpaceCreateDeviceRGB();
            let ctx = CGBitmapContextCreate(
                rgba.as_mut_ptr() as *mut c_void,
                w,
                h,
                8,
                w * 4,
                cs,
                K_CG_BITMAP_BYTE_ORDER_32_BIG | K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST,
            );
            if ctx.is_null() {
                CGImageRelease(img);
                CGColorSpaceRelease(cs);
                return None;
            }
            CGContextDrawImage(
                ctx,
                CGRect {
                    origin: CGPoint { x: 0.0, y: 0.0 },
                    size: CGSize {
                        width: w as f64,
                        height: h as f64,
                    },
                },
                img,
            );
            CGContextRelease(ctx);
            CGImageRelease(img);
            CGColorSpaceRelease(cs);
            Some((rgba, w, h))
        }
    }
}

/// Decode a JPEG byte slice into top-down RGBA (`[R, G, B, 255]`, `4 * width * height` bytes).
#[cfg(target_os = "macos")]
pub fn decode_jpeg_rgba(jpeg: &[u8]) -> Option<(Vec<u8>, usize, usize)> {
    macos_jpeg::decode_jpeg_rgba(jpeg)
}

#[cfg(not(target_os = "macos"))]
pub fn decode_jpeg_rgba(_jpeg: &[u8]) -> Option<(Vec<u8>, usize, usize)> {
    None
}

// ---------------------------------------------------------------------------
// Viewport → Mercator tile grid planner
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct SatelliteTilePlan {
    pub zoom: u32,
    pub x_start: u32,
    pub y_start: u32,
    pub cols: u32,
    pub rows: u32,
    /// Normalized Web Mercator bounds `[0, 1]` matching the assembled RGBA texture.
    pub west_mx: f64,
    pub north_my: f64,
    pub span_mx: f64,
    pub span_my: f64,
}

#[derive(Debug, Clone)]
pub struct SatelliteDetailField {
    pub zoom: u32,
    pub west_mx: f64,
    pub north_my: f64,
    pub span_mx: f64,
    pub span_my: f64,
    pub width: u32,
    pub height: u32,
    /// Top-down RGBA8 sRGB bytes (`4 * width * height`); `alpha = 255` where loaded, `0` if missing.
    pub rgba_bytes: Vec<u8>,
}

fn wrap_lon_180(mut lon: f64) -> f64 {
    lon = (lon + 180.0).rem_euclid(360.0) - 180.0;
    lon
}

fn lat_to_mercator_y(lat_deg: f64) -> f64 {
    let clamped = lat_deg.clamp(-MAX_MERCATOR_LAT, MAX_MERCATOR_LAT);
    let rad = clamped.to_radians();
    (0.5 - rad.tan().asinh() / (2.0 * std::f64::consts::PI)).clamp(0.0, 1.0)
}

impl SatelliteTilePlan {
    /// Plan which Apple Maps `style=7` Mercator tiles to fetch for a zoomed-in globe camera.
    ///
    /// Returns `None` when the bundled `z=5` (`8192×4096`) `EarthSatellite.jpg` already has
    /// full Retina resolution for the viewport, or when looking directly over the polar cap.
    pub fn for_camera(
        camera: GlobeCamera,
        viewport_width_pt: f64,
        viewport_height_pt: f64,
    ) -> Option<Self> {
        if camera.zoom < 4.5 || camera.latitude.abs() > 83.0 {
            return None;
        }
        let w = viewport_width_pt.max(64.0);
        let h = viewport_height_pt.max(64.0);
        let radius = w.min(h) * 0.46 * camera.zoom;
        if radius <= 1.0 {
            return None;
        }

        let lat0 = camera.latitude.to_radians();
        let lon0 = camera.longitude.to_radians();
        let front = [lat0.cos() * lon0.cos(), lat0.cos() * lon0.sin(), lat0.sin()];
        let east = [-lon0.sin(), lon0.cos(), 0.0];
        let north = [-lat0.sin() * lon0.cos(), -lat0.sin() * lon0.sin(), lat0.cos()];

        let half_x = (w * 0.5) / radius;
        let half_y = (h * 0.5) / radius;

        let mut dlon_min = f64::INFINITY;
        let mut dlon_max = f64::NEG_INFINITY;
        let mut my_min = f64::INFINITY;
        let mut my_max = f64::NEG_INFINITY;

        for &sy in &[-1.0_f64, 0.0, 1.0] {
            for &sx in &[-1.0_f64, 0.0, 1.0] {
                let mut dx = sx * half_x;
                let mut dy = sy * half_y;
                let r2 = dx * dx + dy * dy;
                if r2 > 0.96 {
                    let s = (0.96 / r2).sqrt();
                    dx *= s;
                    dy *= s;
                }
                let depth = (1.0 - dx * dx - dy * dy).max(0.0001).sqrt();
                let nx = front[0] * depth + east[0] * dx + north[0] * dy;
                let ny = front[1] * depth + east[1] * dx + north[1] * dy;
                let nz = front[2] * depth + east[2] * dx + north[2] * dy;

                let pt_lat = nz.clamp(-1.0, 1.0).asin().to_degrees();
                let pt_lon = ny.atan2(nx).to_degrees();
                let dlon = wrap_lon_180(pt_lon - camera.longitude);
                dlon_min = dlon_min.min(dlon);
                dlon_max = dlon_max.max(dlon);

                let my = lat_to_mercator_y(pt_lat);
                my_min = my_min.min(my);
                my_max = my_max.max(my);
            }
        }

        let span_mx_raw = ((dlon_max - dlon_min) / 360.0).max(1e-7);
        let span_my_raw = (my_max - my_min).max(1e-7);

        // Target ~2.2× point width/height (Retina + headroom) across the viewport.
        let target_px_x = w * 2.2;
        let target_px_y = h * 2.2;
        let tiles_world_x = target_px_x / (SATELLITE_TILE_SIZE as f64 * span_mx_raw);
        let tiles_world_y = target_px_y / (SATELLITE_TILE_SIZE as f64 * span_my_raw);
        let needed_world = tiles_world_x.max(tiles_world_y);
        if needed_world <= 32.0 {
            // Bundled z=5 (2^5 = 32 tiles across world) already matches or exceeds viewport resolution.
            return None;
        }
        let mut z = (needed_world.log2().ceil() as i32)
            .clamp(SATELLITE_MIN_LIVE_ZOOM as i32, SATELLITE_MAX_LIVE_ZOOM as i32)
            as u32;

        // Add a 15% pan buffer around the viewport so small drags stay sharp while new tiles stream.
        let pad_x = span_mx_raw * 0.15;
        let pad_y = span_my_raw * 0.15;

        loop {
            let n = 1u32 << z;
            let nf = n as f64;

            let west_lon = camera.longitude + dlon_min - pad_x * 360.0;
            let east_lon = camera.longitude + dlon_max + pad_x * 360.0;
            let total_mx = ((east_lon - west_lon) / 360.0).clamp(1e-7, 0.95);
            let west_mx_unaligned = ((west_lon + 180.0) / 360.0).rem_euclid(1.0);

            let x_start_f = (west_mx_unaligned * nf).floor();
            let x_end_f = ((west_mx_unaligned + total_mx) * nf).floor();
            let cols = ((x_end_f - x_start_f) as i64 + 1).clamp(1, n as i64) as u32;
            let x_start = (x_start_f as i64).rem_euclid(n as i64) as u32;

            let y_north = ((my_min - pad_y).clamp(0.0, 1.0 - 1e-9) * nf).floor() as u32;
            let y_south = ((my_max + pad_y).clamp(0.0, 1.0 - 1e-9) * nf).floor().min(nf - 1.0) as u32;
            let rows = y_south.saturating_sub(y_north) + 1;

            if (cols <= MAX_GRID_COLS && rows <= MAX_GRID_ROWS) || z <= SATELLITE_MIN_LIVE_ZOOM {
                let capped_cols = cols.min(MAX_GRID_COLS).min(n);
                let capped_rows = rows.min(MAX_GRID_ROWS).min(n);
                // Re-center if capped.
                let x0 = (x_start + (cols - capped_cols) / 2) % n;
                let y0 = (y_north + (rows - capped_rows) / 2).min(n - capped_rows);
                return Some(Self {
                    zoom: z,
                    x_start: x0,
                    y_start: y0,
                    cols: capped_cols,
                    rows: capped_rows,
                    west_mx: x0 as f64 / nf,
                    north_my: y0 as f64 / nf,
                    span_mx: capped_cols as f64 / nf,
                    span_my: capped_rows as f64 / nf,
                });
            }
            z -= 1;
        }
    }

    pub fn tile_coords(&self) -> Vec<(u32, u32, u32, u32)> {
        let n = 1u32 << self.zoom;
        let mut out = Vec::with_capacity((self.cols * self.rows) as usize);
        for row in 0..self.rows {
            let y = self.y_start + row;
            for col in 0..self.cols {
                let x = (self.x_start + col) % n;
                out.push((col, row, x, y));
            }
        }
        out
    }
}

// ---------------------------------------------------------------------------
// Bounded in-memory LRU + write-once persistent disk cache (~256 MB cap)
// ---------------------------------------------------------------------------

pub fn default_satellite_cache_dir() -> Option<PathBuf> {
    dirs::cache_dir().map(|c| c.join("local.menucalendar.app").join("SatelliteTiles"))
}

fn tile_cache_path(root: &Path, z: u32, x: u32, y: u32) -> PathBuf {
    root.join(z.to_string()).join(format!("{x}_{y}.jpg"))
}

fn read_disk_tile(root: &Path, z: u32, x: u32, y: u32) -> Option<Vec<u8>> {
    let path = tile_cache_path(root, z, x, y);
    let data = std::fs::read(&path).ok()?;
    if data.starts_with(&[0xff, 0xd8]) {
        Some(data)
    } else {
        let _ = std::fs::remove_file(&path);
        None
    }
}

fn write_disk_tile_once(root: &Path, z: u32, x: u32, y: u32, jpeg: &[u8]) {
    if !jpeg.starts_with(&[0xff, 0xd8]) {
        return;
    }
    let path = tile_cache_path(root, z, x, y);
    if path.exists() {
        return;
    }
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension(format!("jpg.tmp.{}", std::process::id()));
    if std::fs::write(&tmp, jpeg).is_ok() {
        let _ = std::fs::rename(&tmp, &path);
    } else {
        let _ = std::fs::remove_file(&tmp);
    }
}

fn prune_disk_cache(root: &Path, max_bytes: u64) {
    let Ok(zoom_dirs) = std::fs::read_dir(root) else {
        return;
    };
    let mut files: Vec<(PathBuf, u64, SystemTime)> = Vec::new();
    let mut total: u64 = 0;
    for z_entry in zoom_dirs.flatten() {
        let Ok(tiles) = std::fs::read_dir(z_entry.path()) else {
            continue;
        };
        for entry in tiles.flatten() {
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            if !meta.is_file() {
                continue;
            }
            let size = meta.len();
            let modified = meta.modified().unwrap_or(UNIX_EPOCH);
            total = total.saturating_add(size);
            files.push((entry.path(), size, modified));
        }
    }
    if total <= max_bytes {
        return;
    }
    let target = (max_bytes * 4) / 5;
    files.sort_by_key(|(_, _, mtime)| *mtime);
    for (path, size, _) in files {
        if total <= target {
            break;
        }
        if std::fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(size);
        }
    }
}

struct JpegLruCache {
    entries: HashMap<(u32, u32, u32), (u64, Arc<Vec<u8>>)>,
    clock: u64,
}

impl JpegLruCache {
    fn new() -> Self {
        Self {
            entries: HashMap::new(),
            clock: 0,
        }
    }

    fn get(&mut self, key: (u32, u32, u32)) -> Option<Arc<Vec<u8>>> {
        self.clock = self.clock.wrapping_add(1);
        let tick = self.clock;
        let entry = self.entries.get_mut(&key)?;
        entry.0 = tick;
        Some(Arc::clone(&entry.1))
    }

    fn insert(&mut self, key: (u32, u32, u32), jpeg: Vec<u8>) -> Arc<Vec<u8>> {
        self.clock = self.clock.wrapping_add(1);
        let tick = self.clock;
        if self.entries.len() >= MAX_CACHED_TILES && !self.entries.contains_key(&key) {
            if let Some(oldest) = self
                .entries
                .iter()
                .min_by_key(|(_, (t, _))| *t)
                .map(|(k, _)| *k)
            {
                self.entries.remove(&oldest);
            }
        }
        let arc = Arc::new(jpeg);
        self.entries.insert(key, (tick, Arc::clone(&arc)));
        arc
    }
}

/// Async Apple Maps `style=7` satellite tile client with in-memory LRU + write-once disk cache.
pub struct LiveSatelliteClient {
    rt: tokio::runtime::Runtime,
    http: reqwest::Client,
    sem: Arc<Semaphore>,
    cache: Arc<Mutex<JpegLruCache>>,
    disk_dir: Option<Arc<PathBuf>>,
    disk_writes: Arc<AtomicUsize>,
}

impl LiveSatelliteClient {
    pub fn new() -> Result<Self, String> {
        Self::with_cache_dir(default_satellite_cache_dir())
    }

    pub fn with_cache_dir(disk_dir: Option<PathBuf>) -> Result<Self, String> {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|e| format!("tokio runtime init failed: {e}"))?;
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(10))
            .pool_max_idle_per_host(16)
            .build()
            .map_err(|e| format!("reqwest client init failed: {e}"))?;
        Ok(Self {
            rt,
            http,
            sem: Arc::new(Semaphore::new(MAX_CONCURRENT_FETCHES)),
            cache: Arc::new(Mutex::new(JpegLruCache::new())),
            disk_dir: disk_dir.map(Arc::new),
            disk_writes: Arc::new(AtomicUsize::new(0)),
        })
    }

    /// Fetch and stitch visible `style=7` satellite tiles into a Mercator RGBA8 detail patch.
    pub fn load_detail(
        &self,
        camera: GlobeCamera,
        viewport_width_pt: f64,
        viewport_height_pt: f64,
    ) -> Option<SatelliteDetailField> {
        let plan = SatelliteTilePlan::for_camera(camera, viewport_width_pt, viewport_height_pt)?;
        let coords = plan.tile_coords();

        let fetched: Vec<(u32, u32, Option<Arc<Vec<u8>>>)> = self.rt.block_on(async {
            let mut handles = Vec::with_capacity(coords.len());
            for (col, row, x, y) in coords {
                let z = plan.zoom;
                // 1. In-memory LRU hit (0 ms, zero syscalls)
                let cached = self
                    .cache
                    .lock()
                    .ok()
                    .and_then(|mut c| c.get((z, x, y)));
                if let Some(jpeg) = cached {
                    handles.push(tokio::spawn(async move { (col, row, Some(jpeg)) }));
                    continue;
                }
                // 2. Persistent write-once disk cache hit (< 1 ms, zero network)
                if let Some(dir) = &self.disk_dir
                    && let Some(bytes) = read_disk_tile(dir, z, x, y)
                {
                    let arc = if let Ok(mut c) = self.cache.lock() {
                        c.insert((z, x, y), bytes)
                    } else {
                        Arc::new(bytes)
                    };
                    handles.push(tokio::spawn(async move { (col, row, Some(arc)) }));
                    continue;
                }
                // 3. Network fetch + write-once persist
                let http = self.http.clone();
                let sem = Arc::clone(&self.sem);
                let cache = Arc::clone(&self.cache);
                let disk_dir = self.disk_dir.clone();
                let disk_writes = Arc::clone(&self.disk_writes);
                handles.push(tokio::spawn(async move {
                    let _permit = sem.acquire().await.ok();
                    let jpeg = fetch_satellite_tile(&http, z, x, y, 2).await;
                    let arc = jpeg.map(|bytes| {
                        if let Some(dir) = disk_dir {
                            write_disk_tile_once(&dir, z, x, y, &bytes);
                            let n = disk_writes.fetch_add(1, Ordering::Relaxed) + 1;
                            if n % PRUNE_CHECK_INTERVAL == 0 {
                                let prune_dir = Arc::clone(&dir);
                                tokio::task::spawn_blocking(move || {
                                    prune_disk_cache(&prune_dir, MAX_DISK_CACHE_BYTES);
                                });
                            }
                        }
                        if let Ok(mut c) = cache.lock() {
                            c.insert((z, x, y), bytes)
                        } else {
                            Arc::new(bytes)
                        }
                    });
                    (col, row, arc)
                }));
            }
            let mut results = Vec::with_capacity(handles.len());
            for handle in handles {
                if let Ok(item) = handle.await {
                    results.push(item);
                }
            }
            results
        });

        let width = plan.cols as usize * SATELLITE_TILE_SIZE;
        let height = plan.rows as usize * SATELLITE_TILE_SIZE;
        let mut rgba = vec![0u8; width * height * 4];
        let mut loaded_count = 0usize;

        for (col, row, maybe_jpeg) in fetched {
            let Some(jpeg) = maybe_jpeg else {
                continue;
            };
            let Some((tile_rgba, tw, th)) = decode_jpeg_rgba(&jpeg) else {
                continue;
            };
            if tw != SATELLITE_TILE_SIZE || th != SATELLITE_TILE_SIZE {
                continue;
            }
            let dst_x = col as usize * SATELLITE_TILE_SIZE;
            let dst_y = row as usize * SATELLITE_TILE_SIZE;
            for ty in 0..SATELLITE_TILE_SIZE {
                let src_off = ty * SATELLITE_TILE_SIZE * 4;
                let dst_off = ((dst_y + ty) * width + dst_x) * 4;
                rgba[dst_off..dst_off + SATELLITE_TILE_SIZE * 4]
                    .copy_from_slice(&tile_rgba[src_off..src_off + SATELLITE_TILE_SIZE * 4]);
            }
            loaded_count += 1;
        }

        if loaded_count == 0 {
            return None;
        }

        Some(SatelliteDetailField {
            zoom: plan.zoom,
            west_mx: plan.west_mx,
            north_my: plan.north_my,
            span_mx: plan.span_mx,
            span_my: plan.span_my,
            width: width as u32,
            height: height as u32,
            rgba_bytes: rgba,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn overview_camera_stays_on_bundled_texture() {
        let cam = GlobeCamera {
            latitude: 40.7,
            longitude: -74.0,
            zoom: crate::globe::CAMERA_OVERVIEW_ZOOM,
        };
        assert!(SatelliteTilePlan::for_camera(cam, 270.0, 221.0).is_none());
    }

    #[test]
    fn deep_zoom_plans_bounded_grid_at_high_tile_zoom() {
        let nyc_mid = GlobeCamera {
            latitude: 40.7128,
            longitude: -74.0060,
            zoom: 24.0,
        };
        let plan_mid = SatelliteTilePlan::for_camera(nyc_mid, 270.0, 221.0).expect("mid zoom plan");
        assert!(plan_mid.zoom >= 7 && plan_mid.zoom <= 9, "z={}", plan_mid.zoom);
        assert!(plan_mid.cols <= MAX_GRID_COLS && plan_mid.rows <= MAX_GRID_ROWS);

        let nyc_deep = GlobeCamera {
            latitude: 40.7128,
            longitude: -74.0060,
            zoom: 1024.0,
        };
        let plan_deep = SatelliteTilePlan::for_camera(nyc_deep, 270.0, 221.0).expect("deep zoom plan");
        assert!(plan_deep.zoom >= 13 && plan_deep.zoom <= 15, "z={}", plan_deep.zoom);
        assert!(plan_deep.cols <= MAX_GRID_COLS && plan_deep.rows <= MAX_GRID_ROWS);
        assert!(plan_deep.span_mx > 0.0 && plan_deep.span_my > 0.0);
    }

    #[test]
    fn antimeridian_plan_wraps_tile_columns_cleanly() {
        let fiji = GlobeCamera {
            latitude: -17.8,
            longitude: 179.95,
            zoom: 64.0,
        };
        let plan = SatelliteTilePlan::for_camera(fiji, 270.0, 221.0).expect("fiji plan");
        let n = 1u32 << plan.zoom;
        let coords = plan.tile_coords();
        let has_high = coords.iter().any(|&(_, _, x, _)| x >= n - 4);
        let has_low = coords.iter().any(|&(_, _, x, _)| x < 4);
        assert!(has_high && has_low, "expected wrap across antimeridian: {coords:?}");
    }

    #[test]
    fn aes_cbc_zero_iv_pkcs7_padding_lengths() {
        let key = [0x42u8; 32];
        assert_eq!(aes256_cbc_encrypt_zero_iv_pkcs7(&key, b"").len(), 16);
        assert_eq!(aes256_cbc_encrypt_zero_iv_pkcs7(&key, b"0123456789abcdef").len(), 32);
    }

    #[test]
    fn disk_cache_writes_once_reads_back_and_prunes() {
        let dir = tempfile::tempdir().expect("tempdir");
        let fake_jpeg_1 = vec![0xff, 0xd8, 0x01, 0x02, 0x03, 0xff, 0xd9];
        let fake_jpeg_2 = vec![0xff, 0xd8, 0x09, 0x08, 0x07, 0xff, 0xd9];

        write_disk_tile_once(dir.path(), 10, 301, 384, &fake_jpeg_1);
        assert_eq!(read_disk_tile(dir.path(), 10, 301, 384), Some(fake_jpeg_1.clone()));

        // Second write must be a no-op (write-once).
        write_disk_tile_once(dir.path(), 10, 301, 384, &fake_jpeg_2);
        assert_eq!(read_disk_tile(dir.path(), 10, 301, 384), Some(fake_jpeg_1));

        // Corrupt non-JPEG file gets rejected and cleaned up.
        let bad_path = tile_cache_path(dir.path(), 10, 1, 1);
        std::fs::write(&bad_path, b"not-a-jpeg").unwrap();
        assert!(read_disk_tile(dir.path(), 10, 1, 1).is_none());
        assert!(!bad_path.exists());

        // Pruning to a tiny cap removes oldest files cleanly.
        prune_disk_cache(dir.path(), 1);
        assert!(read_disk_tile(dir.path(), 10, 301, 384).is_none());
    }
}
