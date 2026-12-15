//! Native Rust satellite tile builder: pure-Rust GeoServices Mode A AES-256-CBC signing,
//! reqwest (rustls) tile fetching, macOS ImageIO/CoreGraphics JPEG decode & encode (zero
//! external binaries, zero new crates), and bilinear Web Mercator → Equirectangular reprojection.

use aes::Aes256;
use aes::cipher::{BlockEncrypt, KeyInit, generic_array::GenericArray};
use anyhow::{Context, Result, anyhow, bail};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use flate2::read::GzDecoder;
use rand::Rng;
use sha2::{Digest, Sha256};
use std::ffi::c_void;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use url::form_urlencoded;

pub(crate) const SECRET_A: &str = "4cjLaD4jGRwlQ9U";
pub(crate) const SECRET_B: &str = "72xIzEBe0vHBmf9";
const TILE_SET_VERSION: &str = "10491";
const HOST: &str = "gspe11-ssl.ls.apple.com";
const TILE: usize = 256;

fn max_mercator_lat() -> f64 {
    std::f64::consts::PI.sinh().atan()
}

// ---------------------------------------------------------------------------
// GeoServices Mode A accessKey: AES-256-CBC (IV=0, PKCS#7) using vetted `aes` + `sha2`
// ---------------------------------------------------------------------------

pub(crate) fn nonce16() -> String {
    const ALPHABET: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    let mut rng = rand::thread_rng();
    (0..16)
        .map(|_| ALPHABET[rng.gen_range(0..ALPHABET.len())] as char)
        .collect()
}

pub(crate) fn aes256_cbc_encrypt_zero_iv_pkcs7(key: &[u8; 32], plaintext: &[u8]) -> Vec<u8> {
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

pub(crate) fn access_key(path_and_query: &str, ttl_secs: u64) -> String {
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

async fn fetch_tile(client: &reqwest::Client, z: u32, x: u32, y: u32) -> Option<Vec<u8>> {
    let pq = format!("/tile?style=7&size=1&scale=2&v={TILE_SET_VERSION}&z={z}&x={x}&y={y}&preflight=2");
    for attempt in 0..3 {
        let key = access_key(&pq, 3600);
        let encoded_key: String = form_urlencoded::byte_serialize(key.as_bytes()).collect();
        let url = format!("https://{HOST}{pq}&accessKey={encoded_key}");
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
        tokio::time::sleep(Duration::from_millis(500 * (attempt + 1) as u64)).await;
    }
    eprintln!("  z={z} x={x} y={y} failed after 3 tries");
    None
}

// ---------------------------------------------------------------------------
// macOS ImageIO + CoreGraphics + CoreFoundation FFI (zero subprocesses, zero new crates)
// ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
pub(crate) mod macos_jpeg {
    use super::*;

    type CFTypeRef = *const c_void;
    type CFAllocatorRef = *const c_void;
    type CFDataRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFNumberRef = *const c_void;
    type CFURLRef = *const c_void;
    type CGImageSourceRef = *const c_void;
    type CGImageDestinationRef = *const c_void;
    type CGImageRef = *const c_void;
    type CGColorSpaceRef = *const c_void;
    type CGContextRef = *const c_void;
    type CGDataProviderRef = *const c_void;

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

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_CF_URL_POSIX_PATH_STYLE: isize = 0;
    const K_CF_NUMBER_FLOAT64_TYPE: isize = 6;
    const K_CG_IMAGE_ALPHA_NONE_SKIP_LAST: u32 = 5;
    const K_CG_BITMAP_BYTE_ORDER_32_BIG: u32 = 4 << 12;

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        static kCFAllocatorDefault: CFAllocatorRef;
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        fn CFRelease(cf: CFTypeRef);
        fn CFDataCreate(allocator: CFAllocatorRef, bytes: *const u8, length: isize) -> CFDataRef;
        fn CFStringCreateWithBytes(
            alloc: CFAllocatorRef,
            bytes: *const u8,
            num_bytes: isize,
            encoding: u32,
            is_external_representation: u8,
        ) -> CFStringRef;
        fn CFNumberCreate(
            allocator: CFAllocatorRef,
            the_type: isize,
            value_ptr: *const c_void,
        ) -> CFNumberRef;
        fn CFDictionaryCreate(
            allocator: CFAllocatorRef,
            keys: *const CFTypeRef,
            values: *const CFTypeRef,
            num_values: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFDictionaryRef;
        fn CFURLCreateWithFileSystemPath(
            allocator: CFAllocatorRef,
            file_path: CFStringRef,
            path_style: isize,
            is_directory: u8,
        ) -> CFURLRef;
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
        fn CGDataProviderCreateWithCFData(data: CFDataRef) -> CGDataProviderRef;
        fn CGDataProviderRelease(provider: CGDataProviderRef);
        fn CGImageCreate(
            width: usize,
            height: usize,
            bits_per_component: usize,
            bits_per_pixel: usize,
            bytes_per_row: usize,
            space: CGColorSpaceRef,
            bitmap_info: u32,
            provider: CGDataProviderRef,
            decode: *const f64,
            should_interpolate: bool,
            intent: i32,
        ) -> CGImageRef;
    }

    #[link(name = "ImageIO", kind = "framework")]
    unsafe extern "C" {
        static kCGImageDestinationLossyCompressionQuality: CFStringRef;
        fn CGImageSourceCreateWithData(
            data: CFDataRef,
            options: CFDictionaryRef,
        ) -> CGImageSourceRef;
        fn CGImageSourceCreateImageAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
        fn CGImageDestinationCreateWithURL(
            url: CFURLRef,
            utype: CFStringRef,
            count: usize,
            options: CFDictionaryRef,
        ) -> CGImageDestinationRef;
        fn CGImageDestinationAddImage(
            idst: CGImageDestinationRef,
            image: CGImageRef,
            properties: CFDictionaryRef,
        );
        fn CGImageDestinationFinalize(idst: CGImageDestinationRef) -> bool;
    }

    struct CfGuard(CFTypeRef);
    impl Drop for CfGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    /// Decode a JPEG byte slice into top-down RGBA (`4 * width * height` bytes).
    pub fn decode_jpeg_rgba(jpeg: &[u8]) -> Result<(Vec<u8>, usize, usize)> {
        unsafe {
            let cf_data = CFDataCreate(kCFAllocatorDefault, jpeg.as_ptr(), jpeg.len() as isize);
            if cf_data.is_null() {
                bail!("CFDataCreate failed");
            }
            let _g_data = CfGuard(cf_data);

            let src = CGImageSourceCreateWithData(cf_data, std::ptr::null());
            if src.is_null() {
                bail!("CGImageSourceCreateWithData failed");
            }
            let _g_src = CfGuard(src);

            let img = CGImageSourceCreateImageAtIndex(src, 0, std::ptr::null());
            if img.is_null() {
                bail!("CGImageSourceCreateImageAtIndex failed");
            }
            let w = CGImageGetWidth(img);
            let h = CGImageGetHeight(img);
            let mut rgba = vec![0u8; w * h * 4];

            let cs = CGColorSpaceCreateDeviceRGB();
            let ctx = CGBitmapContextCreate(
                rgba.as_mut_ptr() as *mut c_void,
                w,
                h,
                8,
                w * 4,
                cs,
                K_CG_BITMAP_BYTE_ORDER_32_BIG | K_CG_IMAGE_ALPHA_NONE_SKIP_LAST,
            );
            if ctx.is_null() {
                CGImageRelease(img);
                CGColorSpaceRelease(cs);
                bail!("CGBitmapContextCreate failed");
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
            Ok((rgba, w, h))
        }
    }

    /// Encode top-down RGBA (`4 * width * height` bytes) as a JPEG file at `path`.
    pub fn encode_jpeg_rgba(path: &Path, rgba: &[u8], width: usize, height: usize, quality: f64) -> Result<()> {
        unsafe {
            let path_str = path.to_str().ok_or_else(|| anyhow!("non-UTF-8 output path"))?;
            let cf_path = CFStringCreateWithBytes(
                kCFAllocatorDefault,
                path_str.as_ptr(),
                path_str.len() as isize,
                K_CF_STRING_ENCODING_UTF8,
                0,
            );
            let _g_path = CfGuard(cf_path);
            let cf_url = CFURLCreateWithFileSystemPath(
                kCFAllocatorDefault,
                cf_path,
                K_CF_URL_POSIX_PATH_STYLE,
                0,
            );
            let _g_url = CfGuard(cf_url);

            let uti_bytes = b"public.jpeg";
            let cf_uti = CFStringCreateWithBytes(
                kCFAllocatorDefault,
                uti_bytes.as_ptr(),
                uti_bytes.len() as isize,
                K_CF_STRING_ENCODING_UTF8,
                0,
            );
            let _g_uti = CfGuard(cf_uti);

            let dest = CGImageDestinationCreateWithURL(cf_url, cf_uti, 1, std::ptr::null());
            if dest.is_null() {
                bail!("CGImageDestinationCreateWithURL failed for {}", path.display());
            }
            let _g_dest = CfGuard(dest);

            let cf_pixels = CFDataCreate(kCFAllocatorDefault, rgba.as_ptr(), rgba.len() as isize);
            let _g_pixels = CfGuard(cf_pixels);
            let provider = CGDataProviderCreateWithCFData(cf_pixels);
            let cs = CGColorSpaceCreateDeviceRGB();
            let img = CGImageCreate(
                width,
                height,
                8,
                32,
                width * 4,
                cs,
                K_CG_BITMAP_BYTE_ORDER_32_BIG | K_CG_IMAGE_ALPHA_NONE_SKIP_LAST,
                provider,
                std::ptr::null(),
                true,
                0,
            );
            CGDataProviderRelease(provider);
            CGColorSpaceRelease(cs);
            if img.is_null() {
                bail!("CGImageCreate failed");
            }

            let q_num = CFNumberCreate(
                kCFAllocatorDefault,
                K_CF_NUMBER_FLOAT64_TYPE,
                &quality as *const f64 as *const c_void,
            );
            let _g_q = CfGuard(q_num);
            let keys = [kCGImageDestinationLossyCompressionQuality];
            let vals = [q_num];
            let props = CFDictionaryCreate(
                kCFAllocatorDefault,
                keys.as_ptr(),
                vals.as_ptr(),
                1,
                &kCFTypeDictionaryKeyCallBacks as *const c_void,
                &kCFTypeDictionaryValueCallBacks as *const c_void,
            );
            let _g_props = CfGuard(props);

            CGImageDestinationAddImage(dest, img, props);
            let ok = CGImageDestinationFinalize(dest);
            CGImageRelease(img);
            if !ok {
                bail!("CGImageDestinationFinalize failed");
            }
            Ok(())
        }
    }
}

fn decode_tile_strip(cache_dir: &Path, z: u32, tile_y: usize, side: usize) -> Result<Vec<u8>> {
    let width = side * TILE;
    let row_bytes = width * 4;
    let mut strip = vec![255u8; row_bytes * TILE];
    for x in 0..side {
        let path = cache_dir.join(format!("{z}_{x}_{tile_y}.jpg"));
        if !path.exists() {
            continue;
        }
        let jpg = std::fs::read(&path)?;
        let (rgba, tw, th) = macos_jpeg::decode_jpeg_rgba(&jpg)
            .with_context(|| format!("decoding {}", path.display()))?;
        if tw != TILE || th != TILE {
            bail!("unexpected tile size {tw}×{th} in {}", path.display());
        }
        let tile_row_bytes = TILE * 4;
        let x_off = x * tile_row_bytes;
        for ty in 0..TILE {
            let src = ty * tile_row_bytes;
            let dst = ty * row_bytes + x_off;
            strip[dst..dst + tile_row_bytes].copy_from_slice(&rgba[src..src + tile_row_bytes]);
        }
    }
    Ok(strip)
}

fn mean_rgba_row(row: &[u8]) -> [f64; 3] {
    let n = (row.len() / 4).max(1) as f64;
    let (mut r, mut g, mut b) = (0u64, 0u64, 0u64);
    for px in row.chunks_exact(4) {
        r += px[0] as u64;
        g += px[1] as u64;
        b += px[2] as u64;
    }
    [r as f64 / n, g as f64 / n, b as f64 / n]
}

fn blend_row_to_rgb(edge: &[u8], rgb: [f64; 3], t: f64, dst: &mut [u8]) {
    let inv = 1.0 - t;
    for (s, d) in edge.chunks_exact(4).zip(dst.chunks_exact_mut(4)) {
        d[0] = (s[0] as f64 * inv + rgb[0] * t).round().clamp(0.0, 255.0) as u8;
        d[1] = (s[1] as f64 * inv + rgb[1] * t).round().clamp(0.0, 255.0) as u8;
        d[2] = (s[2] as f64 * inv + rgb[2] * t).round().clamp(0.0, 255.0) as u8;
        d[3] = 255;
    }
}

pub async fn run(
    zoom: u32,
    jobs: usize,
    output: Option<PathBuf>,
    cache_dir: Option<PathBuf>,
) -> Result<()> {
    let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(|p| p.parent())
        .ok_or_else(|| anyhow!("cannot resolve repo root"))?
        .to_path_buf();
    let cache_dir = cache_dir.unwrap_or_else(|| repo_root.join("tools/satellite/tiles"));
    let output = output.unwrap_or_else(|| {
        repo_root.join("Sources/MenuCalendar/EarthTextures/EarthSatellite.jpg")
    });
    std::fs::create_dir_all(&cache_dir)?;

    let side = 1usize << zoom;
    let mut to_fetch = Vec::new();
    for y in 0..side {
        for x in 0..side {
            let p = cache_dir.join(format!("{zoom}_{x}_{y}.jpg"));
            if !p.exists() || std::fs::metadata(&p).map(|m| m.len()).unwrap_or(0) == 0 {
                to_fetch.push((x as u32, y as u32, p));
            }
        }
    }
    let total = side * side;
    println!(
        "z={zoom}: {total} total tiles ({} cached, {} to fetch) …",
        total - to_fetch.len(),
        to_fetch.len()
    );

    if !to_fetch.is_empty() {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(30))
            .build()?;
        let sem = Arc::new(tokio::sync::Semaphore::new(jobs.max(1)));
        let mut set = tokio::task::JoinSet::new();
        for (x, y, path) in to_fetch {
            let permit = sem.clone().acquire_owned().await?;
            let c = client.clone();
            set.spawn(async move {
                let _permit = permit;
                let data = fetch_tile(&c, zoom, x, y).await;
                (path, data)
            });
        }
        let mut done = 0usize;
        let mut missing = 0usize;
        while let Some(res) = set.join_next().await {
            done += 1;
            match res? {
                (path, Some(bytes)) => std::fs::write(path, bytes)?,
                (_, None) => missing += 1,
            }
            if done % 100 == 0 {
                println!("  fetched {done} (missing={missing})");
            }
        }
        if missing > 0 {
            eprintln!("  WARNING: {missing} tiles missing at z={zoom}");
        }
    }

    let merc_size = side * TILE;
    let width = merc_size;
    let height = merc_size / 2;
    let row_bytes = width * 4;
    let mut canvas = vec![255u8; row_bytes * height];
    println!("reprojecting Web Mercator {merc_size}×{merc_size} → Equirectangular {width}×{height} …");

    let max_lat = max_mercator_lat();
    enum RowPlan {
        North,
        South,
        Merc(f64),
    }
    let mut plan = Vec::with_capacity(height);
    for r in 0..height {
        let lat = std::f64::consts::PI * (0.5 - (r as f64 + 0.5) / height as f64);
        if lat > max_lat {
            plan.push(RowPlan::North);
        } else if lat < -max_lat {
            plan.push(RowPlan::South);
        } else {
            let y_merc = 0.5
                - (std::f64::consts::FRAC_PI_4 + lat / 2.0).tan().ln()
                    / (2.0 * std::f64::consts::PI);
            let sy = (y_merc * merc_size as f64 - 0.5).clamp(0.0, (merc_size - 1) as f64);
            plan.push(RowPlan::Merc(sy));
        }
    }

    // Keep at most two consecutive tile-row strips loaded for crisp vertical linear interpolation.
    let mut cached_strips: [Option<(usize, Vec<u8>)>; 2] = [None, None];
    let mut north_edge: Option<Vec<u8>> = None;
    let mut south_edge: Option<Vec<u8>> = None;

    let get_strip_row = |sy: usize,
                         strips: &mut [Option<(usize, Vec<u8>)>; 2],
                         north_edge: &mut Option<Vec<u8>>,
                         south_edge: &mut Option<Vec<u8>>|
     -> Result<usize> {
        let tile_y = sy / TILE;
        if strips[0].as_ref().is_some_and(|(y, _)| *y == tile_y) {
            return Ok(0);
        }
        if strips[1].as_ref().is_some_and(|(y, _)| *y == tile_y) {
            return Ok(1);
        }
        let strip = decode_tile_strip(&cache_dir, zoom, tile_y, side)?;
        if tile_y == 0 && north_edge.is_none() {
            *north_edge = Some(strip[0..row_bytes].to_vec());
        }
        if tile_y == side - 1 && south_edge.is_none() {
            *south_edge = Some(strip[(TILE - 1) * row_bytes..TILE * row_bytes].to_vec());
        }
        // Evict the lower-indexed strip since sy increases monotonically.
        let slot = match (&strips[0], &strips[1]) {
            (None, _) => 0,
            (_, None) => 1,
            (Some((y0, _)), Some((y1, _))) => if y0 < y1 { 0 } else { 1 },
        };
        strips[slot] = Some((tile_y, strip));
        Ok(slot)
    };

    for (r, item) in plan.iter().enumerate() {
        let RowPlan::Merc(sy_f) = *item else { continue };
        let y0 = sy_f.floor() as usize;
        let y1 = (y0 + 1).min(merc_size - 1);
        let frac = sy_f - y0 as f64;

        let s0 = get_strip_row(y0, &mut cached_strips, &mut north_edge, &mut south_edge)?;
        let s1 = get_strip_row(y1, &mut cached_strips, &mut north_edge, &mut south_edge)?;
        let ty0 = y0 % TILE;
        let ty1 = y1 % TILE;

        let row0 = &cached_strips[s0].as_ref().unwrap().1[ty0 * row_bytes..(ty0 + 1) * row_bytes];
        let row1 = &cached_strips[s1].as_ref().unwrap().1[ty1 * row_bytes..(ty1 + 1) * row_bytes];
        let dst = &mut canvas[r * row_bytes..(r + 1) * row_bytes];
        if frac <= 1e-6 || y0 == y1 {
            dst.copy_from_slice(row0);
        } else {
            let inv = 1.0 - frac;
            for i in 0..row_bytes {
                dst[i] = (row0[i] as f64 * inv + row1[i] as f64 * frac + 0.5) as u8;
            }
        }
    }

    let north_rows: Vec<usize> = plan
        .iter()
        .enumerate()
        .filter_map(|(r, p)| matches!(p, RowPlan::North).then_some(r))
        .collect();
    if let Some(edge) = north_edge.as_deref() {
        let pole = mean_rgba_row(edge);
        let n = north_rows.len();
        for (idx, r) in north_rows.into_iter().enumerate() {
            let t = (n - idx) as f64 / (n + 1) as f64;
            blend_row_to_rgb(edge, pole, t, &mut canvas[r * row_bytes..(r + 1) * row_bytes]);
        }
    }

    let south_rows: Vec<usize> = plan
        .iter()
        .enumerate()
        .filter_map(|(r, p)| matches!(p, RowPlan::South).then_some(r))
        .collect();
    if let Some(edge) = south_edge.as_deref() {
        let pole = mean_rgba_row(edge);
        let n = south_rows.len();
        for (idx, r) in south_rows.into_iter().enumerate() {
            let t = (idx + 1) as f64 / (n + 1) as f64;
            blend_row_to_rgb(edge, pole, t, &mut canvas[r * row_bytes..(r + 1) * row_bytes]);
        }
    }

    macos_jpeg::encode_jpeg_rgba(&output, &canvas, width, height, 0.85)?;
    let size = std::fs::metadata(&output)?.len();
    println!("wrote {} ({size} bytes, {width}×{height})", output.display());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aes_cbc_zero_iv_pkcs7_matches_expected_block_count() {
        let key = [0x42u8; 32];
        let ct = aes256_cbc_encrypt_zero_iv_pkcs7(&key, b"/tile?style=7");
        assert_eq!(ct.len(), 16);
        let ct2 = aes256_cbc_encrypt_zero_iv_pkcs7(&key, &[b'a'; 16]);
        assert_eq!(ct2.len(), 32);
    }
}
