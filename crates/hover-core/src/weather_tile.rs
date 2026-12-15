//! Pure-Rust weather tile extractor (ustar TAR + 8/16-bit grayscale PNG via miniz_oxide)
//! and Web Mercator → Equirectangular live field assembler.

use crate::globe::{
    MAX_MERCATOR_LAT, WeatherRegion, WeatherTileId, lat_to_mercator_norm_y, lon_to_mercator_norm_x,
};
use crate::weather_scale::GlobeLayer;
use crate::weather_store;
use std::collections::HashMap;
use std::path::Path;

const PNG_SIG: [u8; 8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

/// Return a raw PNG tile directly, or extract the first non-empty PNG (`frame0`) from a POSIX `ustar` TAR.
pub fn extract_tile_png(data: &[u8]) -> Option<&[u8]> {
    if data.starts_with(&PNG_SIG) {
        return Some(data);
    }
    let mut offset = 0;
    while offset + 512 <= data.len() {
        let header = &data[offset..offset + 512];
        if header.iter().all(|&b| b == 0) {
            break;
        }
        let size_text = std::str::from_utf8(&header[124..136])
            .ok()?
            .trim_matches(|c: char| c == '\0' || c == ' ');
        let size = usize::from_str_radix(size_text, 8).ok()?;
        if offset + 512 + size > data.len() {
            break;
        }
        if size > 0 {
            let payload = &data[offset + 512..offset + 512 + size];
            if payload.starts_with(&PNG_SIG) {
                return Some(payload);
            }
        }
        let padded = size.div_ceil(512) * 512;
        offset += 512 + padded;
    }
    None
}

#[derive(Debug, Clone)]
pub struct GrayscalePng {
    pub width: usize,
    pub height: usize,
    pub bit_depth: u8, // 8 or 16 (big-endian)
    pub pixels: Vec<u8>,
}

/// Pure-Rust decoder for Apple Weather's non-interlaced 8-bit and 16-bit grayscale AGR PNGs.
pub fn decode_grayscale_png(png: &[u8]) -> Option<GrayscalePng> {
    if !png.starts_with(&PNG_SIG) {
        return None;
    }
    let mut pos = 8;
    let mut width = 0usize;
    let mut height = 0usize;
    let mut bit_depth = 0u8;
    let mut color_type = 255u8;
    let mut idat = Vec::new();

    while pos + 12 <= png.len() {
        let len = u32::from_be_bytes(png[pos..pos + 4].try_into().ok()?) as usize;
        let kind = &png[pos + 4..pos + 8];
        let data_start = pos + 8;
        let data_end = data_start.checked_add(len)?;
        if data_end + 4 > png.len() {
            return None;
        }
        let chunk = &png[data_start..data_end];
        match kind {
            b"IHDR" => {
                if chunk.len() != 13 {
                    return None;
                }
                width = u32::from_be_bytes(chunk[0..4].try_into().ok()?) as usize;
                height = u32::from_be_bytes(chunk[4..8].try_into().ok()?) as usize;
                bit_depth = chunk[8];
                color_type = chunk[9];
                let compression = chunk[10];
                let filter = chunk[11];
                let interlace = chunk[12];
                if compression != 0 || filter != 0 || interlace != 0 {
                    return None;
                }
            }
            b"IDAT" => idat.extend_from_slice(chunk),
            b"IEND" => break,
            _ => {}
        }
        pos = data_end + 4;
    }

    if color_type != 0 || (bit_depth != 8 && bit_depth != 16) || width == 0 || height == 0 {
        return None;
    }
    let bpp = (bit_depth / 8) as usize;
    let stride = width.checked_mul(bpp)?;
    let expected_raw = height.checked_mul(stride + 1)?;
    let raw = miniz_oxide::inflate::decompress_to_vec_zlib(&idat).ok()?;
    if raw.len() < expected_raw {
        return None;
    }

    let mut pixels = vec![0u8; height * stride];
    for y in 0..height {
        let filter_type = raw[y * (stride + 1)];
        let src = &raw[y * (stride + 1) + 1..(y + 1) * (stride + 1)];
        let dst_start = y * stride;
        for i in 0..stride {
            let x = src[i];
            let a = if i >= bpp { pixels[dst_start + i - bpp] } else { 0 };
            let b = if y > 0 { pixels[dst_start - stride + i] } else { 0 };
            let c = if y > 0 && i >= bpp {
                pixels[dst_start - stride + i - bpp]
            } else {
                0
            };
            let recon = match filter_type {
                0 => x,
                1 => x.wrapping_add(a),
                2 => x.wrapping_add(b),
                3 => x.wrapping_add(((a as u16 + b as u16) >> 1) as u8),
                4 => x.wrapping_add(paeth(a, b, c)),
                _ => return None,
            };
            pixels[dst_start + i] = recon;
        }
    }

    Some(GrayscalePng {
        width,
        height,
        bit_depth,
        pixels,
    })
}

#[inline]
fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let ia = a as i32;
    let ib = b as i32;
    let ic = c as i32;
    let p = ia + ib - ic;
    let pa = (p - ia).abs();
    let pb = (p - ib).abs();
    let pc = (p - ic).abs();
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

#[derive(Debug, Clone, Copy)]
pub struct TilePixel {
    pub position: f64,
    pub wind_east: f32,
    pub wind_north: f32,
}

pub struct DecodedTile {
    layer: GlobeLayer,
    radar: bool,
    width: usize,
    stride: usize,
    bytes: Vec<u8>,
}

impl DecodedTile {
    pub fn decode(data: &[u8], layer: GlobeLayer, radar: bool) -> Option<Self> {
        let png_bytes = extract_tile_png(data)?;
        let img = decode_grayscale_png(png_bytes)?;
        if (img.width != 256 && img.width != 512) || img.width != img.height {
            return None;
        }
        let expected_depth = if layer == GlobeLayer::Wind { 16 } else { 8 };
        if img.bit_depth != expected_depth {
            return None;
        }
        let stride = img.width * (expected_depth as usize / 8);
        Some(Self {
            layer,
            radar,
            width: img.width,
            stride,
            bytes: img.pixels,
        })
    }

    #[inline]
    fn wind_vector(&self, x: usize, y: usize) -> (f64, f64) {
        let i = y * self.stride + x * 2;
        // PNG 16-bit grayscale is always big-endian: byte 0 = hi (north), byte 1 = lo (east).
        let hi = self.bytes[i] as f64;
        let lo = self.bytes[i + 1] as f64;
        let factor = 140.0 * 3.6 / 255.0;
        ((127.5 - lo) * factor, (hi - 127.5) * factor)
    }

    pub fn sample(&self, u: f64, v: f64) -> Option<TilePixel> {
        let max_idx = self.width - 1;
        let max_f = max_idx as f64;
        let w_f = self.width as f64;
        let fx = (u * w_f - 0.5).clamp(0.0, max_f);
        let fy = (v * w_f - 0.5).clamp(0.0, max_f);
        let x0 = fx.floor() as usize;
        let y0 = fy.floor() as usize;
        let x1 = (x0 + 1).min(max_idx);
        let y1 = (y0 + 1).min(max_idx);
        let tx = fx - x0 as f64;
        let ty = fy - y0 as f64;

        if self.layer == GlobeLayer::Wind {
            let (e00, n00) = self.wind_vector(x0, y0);
            let (e10, n10) = self.wind_vector(x1, y0);
            let (e01, n01) = self.wind_vector(x0, y1);
            let (e11, n11) = self.wind_vector(x1, y1);
            let top_e = e00 * (1.0 - tx) + e10 * tx;
            let top_n = n00 * (1.0 - tx) + n10 * tx;
            let bot_e = e01 * (1.0 - tx) + e11 * tx;
            let bot_n = n01 * (1.0 - tx) + n11 * tx;
            let east = top_e * (1.0 - ty) + bot_e * ty;
            let north = top_n * (1.0 - ty) + bot_n * ty;
            return Some(TilePixel {
                position: (east.hypot(north) / 252.0).min(1.0),
                wind_east: east as f32,
                wind_north: north as f32,
            });
        }

        let nx = ((u * w_f).floor() as isize).clamp(0, max_idx as isize) as usize;
        let ny = ((v * w_f).floor() as isize).clamp(0, max_idx as isize) as usize;
        if self.bytes[ny * self.stride + nx] == 255 {
            return None;
        }

        let corners = [
            (x0, y0, (1.0 - tx) * (1.0 - ty)),
            (x1, y0, tx * (1.0 - ty)),
            (x0, y1, (1.0 - tx) * ty),
            (x1, y1, tx * ty),
        ];
        let mut weighted = 0.0;
        let mut total_weight = 0.0;
        for (cx, cy, w) in corners {
            if w <= 0.0 {
                continue;
            }
            let byte = self.bytes[cy * self.stride + cx];
            if byte == 255 {
                continue;
            }
            let val = if self.layer == GlobeLayer::Precipitation && !self.radar {
                if byte == 0 {
                    0.0
                } else {
                    0.01 * (205.0_f64 / 0.01).powf(byte as f64 / 254.0)
                }
            } else {
                byte as f64 / 254.0
            };
            weighted += val * w;
            total_weight += w;
        }
        if total_weight <= 0.0 {
            return None;
        }
        let avg = weighted / total_weight;
        let position = if self.layer == GlobeLayer::Precipitation && !self.radar {
            GlobeLayer::Precipitation.encode(avg)
        } else {
            avg
        };
        Some(TilePixel {
            position,
            wind_east: 0.0,
            wind_north: 0.0,
        })
    }
}

#[derive(Debug, Clone)]
pub struct AssembledBackdrop {
    pub identity: String,
    pub width: u32,
    pub height: u32,
    /// Interleaved `(position_u16, mask_u16)` — length `width * height * 2` (`rg16Unorm`).
    pub pixels_rg16: Vec<u16>,
}

#[derive(Debug, Clone)]
pub struct AssembledTileField {
    pub layer: GlobeLayer,
    pub region: WeatherRegion,
    pub date_unix: f64,
    pub width: u32,
    pub height: u32,
    /// Interleaved `(position_u16, mask_u16)` — length `width * height * 2` (`rg16Unorm`).
    pub pixels_rg16: Vec<u16>,
    /// Interleaved `(east_f32, north_f32)` when `layer == Wind`, empty otherwise.
    pub wind_vectors_xy: Vec<f32>,
    pub reading: Option<String>,
    pub radar: bool,
    pub backdrop: Option<AssembledBackdrop>,
}

#[allow(clippy::too_many_arguments)]
pub fn assemble_live_field(
    layer: GlobeLayer,
    region: WeatherRegion,
    city_lat: f64,
    city_lon: f64,
    zoom: i32,
    tiles: &HashMap<WeatherTileId, Vec<u8>>,
    radar: bool,
    backdrop_tiles: Option<&HashMap<WeatherTileId, Vec<u8>>>,
    backdrop_zoom: i32,
    backdrop: Option<AssembledBackdrop>,
    date_unix: f64,
    day_bounds_unix: Option<(f64, f64)>,
    weather_db_path: Option<&Path>,
) -> Option<AssembledTileField> {
    if layer == GlobeLayer::Daylight {
        return None;
    }
    let decode_map = |raw: &HashMap<WeatherTileId, Vec<u8>>, expected_zoom: i32| {
        let mut map = HashMap::with_capacity(raw.len());
        for (&cell, data) in raw {
            if cell.zoom == expected_zoom
                && let Some(img) = DecodedTile::decode(data, layer, radar)
            {
                map.insert(cell, img);
            }
        }
        map
    };

    let decoded = decode_map(tiles, zoom);
    let fallback_decoded = backdrop_tiles
        .map(|m| decode_map(m, backdrop_zoom))
        .unwrap_or_default();
    if decoded.is_empty() && fallback_decoded.is_empty() && !(radar && backdrop.is_some()) {
        return None;
    }

    let sample_tile = |map: &HashMap<WeatherTileId, DecodedTile>,
                       tile_zoom: i32,
                       norm_x: f64,
                       norm_y: f64|
     -> Option<TilePixel> {
        let cell = WeatherTileId::from_norm_mercator(norm_x, norm_y, tile_zoom);
        let img = map.get(&cell)?;
        let count_f = (1_i32 << tile_zoom) as f64;
        let scaled_x = norm_x * count_f;
        let scaled_y = norm_y * count_f;
        let u = scaled_x - scaled_x.floor();
        let v = (scaled_y - cell.y as f64).clamp(0.0, 1.0);
        img.sample(u, v)
    };

    let sample = |norm_x: f64, norm_y: f64, allow_backdrop: bool| -> Option<TilePixel> {
        if let Some(p) = sample_tile(&decoded, zoom, norm_x, norm_y) {
            return Some(p);
        }
        if allow_backdrop && !fallback_decoded.is_empty() {
            return sample_tile(&fallback_decoded, backdrop_zoom, norm_x, norm_y);
        }
        None
    };

    let min_x = lon_to_mercator_norm_x(region.west());
    let span_x = region.longitude_span / 360.0;
    let max_sample_x = if region.longitude_span < 360.0 {
        min_x + span_x - 1e-12
    } else {
        min_x + span_x
    };

    let high_res = region.latitude_span <= 46.0 && (radar || zoom >= 4);
    let height = if high_res { 512usize } else { 256usize };
    let max_width = if high_res { 1024usize } else { 512usize };
    let width = ((height as f64 * region.longitude_span / region.latitude_span.max(1.0)).round()
        as usize)
        .clamp(height, max_width);

    let mut pixels_rg16 = vec![0u16; width * height * 2];
    let mut wind_vectors_xy = if layer == GlobeLayer::Wind {
        vec![0.0f32; width * height * 2]
    } else {
        Vec::new()
    };
    let mut count = 0usize;
    let allow_grid_backdrop = !radar;

    for row in 0..height {
        let lat = region.north() - (row as f64) / ((height - 1) as f64) * region.latitude_span;
        let sample_lat = lat.clamp(-MAX_MERCATOR_LAT, MAX_MERCATOR_LAT);
        let norm_y = lat_to_mercator_norm_y(sample_lat);
        for col in 0..width {
            let raw_x = min_x + (col as f64) / ((width - 1) as f64) * span_x;
            let norm_x = if col == width - 1 {
                raw_x.min(max_sample_x)
            } else {
                raw_x
            };
            if let Some(px) = sample(norm_x, norm_y, allow_grid_backdrop) {
                let idx = (row * width + col) * 2;
                pixels_rg16[idx] = (px.position.clamp(0.0, 1.0) * 65535.0).round() as u16;
                pixels_rg16[idx + 1] = 65535;
                if !wind_vectors_xy.is_empty() {
                    wind_vectors_xy[idx] = px.wind_east;
                    wind_vectors_xy[idx + 1] = px.wind_north;
                }
                count += 1;
            }
        }
    }

    if count == 0 && !(radar && backdrop.is_some()) {
        return None;
    }

    let city_nx = lon_to_mercator_norm_x(city_lon);
    let city_ny = lat_to_mercator_norm_y(city_lat);
    let reading = sample(city_nx, city_ny, true).map(|s| match layer {
        GlobeLayer::Temperature => {
            let current = format!("{}°C", layer.value_at(s.position).round() as i64);
            if let Some((start, end)) = day_bounds_unix
                && let Some(range) =
                    weather_store::store_daily_range(weather_db_path, city_lat, city_lon, start, end)
                && range.high > range.low
            {
                return format!(
                    "{current} · {}–{}°",
                    range.low.round() as i64,
                    range.high.round() as i64
                );
            }
            current
        }
        GlobeLayer::Wind => format!("{} mph", (layer.value_at(s.position) / 1.609344).round() as i64),
        GlobeLayer::Precipitation => {
            if radar {
                if s.position <= 0.0 {
                    "No echo".to_string()
                } else {
                    format!("{} dBZ", (5.0 + 50.0 * s.position).round() as i64)
                }
            } else {
                format!("{:.1} mm/h", layer.value_at(s.position))
            }
        }
        GlobeLayer::Daylight => String::new(),
    });

    Some(AssembledTileField {
        layer,
        region,
        date_unix,
        width: width as u32,
        height: height as u32,
        pixels_rg16,
        wind_vectors_xy,
        reading,
        radar,
        backdrop,
    })
}

pub fn assemble_global_backdrop(
    layer: GlobeLayer,
    radar: bool,
    zoom: i32,
    tiles: &HashMap<WeatherTileId, Vec<u8>>,
) -> Option<AssembledBackdrop> {
    let field = assemble_live_field(
        layer,
        WeatherRegion::global(),
        0.0,
        0.0,
        zoom,
        tiles,
        radar,
        None,
        1,
        None,
        0.0,
        None,
        None,
    )?;
    Some(AssembledBackdrop {
        identity: uuid::Uuid::new_v4().to_string(),
        width: field.width,
        height: field.height,
        pixels_rg16: field.pixels_rg16,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::globe::{GlobeCamera, mercator_norm_y_to_lat};

    fn make_gray_png(width: u32, height: u32, bit_depth: u8, raw_pixels: &[u8]) -> Vec<u8> {
        let bpp = (bit_depth / 8) as usize;
        let stride = width as usize * bpp;
        let mut scanlines = Vec::with_capacity(height as usize * (stride + 1));
        for y in 0..height as usize {
            scanlines.push(0u8); // filter None
            scanlines.extend_from_slice(&raw_pixels[y * stride..(y + 1) * stride]);
        }
        let compressed = miniz_oxide::deflate::compress_to_vec_zlib(&scanlines, 6);

        let mut out = Vec::new();
        out.extend_from_slice(&PNG_SIG);
        let push_chunk = |out: &mut Vec<u8>, kind: &[u8; 4], payload: &[u8]| {
            out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            out.extend_from_slice(kind);
            out.extend_from_slice(payload);
            // CRC32 placeholder (decoder ignores CRC)
            out.extend_from_slice(&0u32.to_be_bytes());
        };
        let mut ihdr = Vec::with_capacity(13);
        ihdr.extend_from_slice(&width.to_be_bytes());
        ihdr.extend_from_slice(&height.to_be_bytes());
        ihdr.push(bit_depth);
        ihdr.push(0); // grayscale
        ihdr.push(0);
        ihdr.push(0);
        ihdr.push(0);
        push_chunk(&mut out, b"IHDR", &ihdr);
        push_chunk(&mut out, b"IDAT", &compressed);
        push_chunk(&mut out, b"IEND", &[]);
        out
    }

    #[test]
    fn mercator_gradient_resamples_and_reads_london_accurately() {
        let mut raw = vec![0u8; 256 * 256];
        for y in 0..256 {
            let lat = mercator_norm_y_to_lat((y as f64 + 0.5) / 256.0);
            let celsius = 25.0 - lat.abs() / 85.0 * 53.0;
            let byte = (GlobeLayer::Temperature.encode(celsius) * 254.0).round().clamp(0.0, 254.0) as u8;
            for x in 0..256 {
                raw[y * 256 + x] = byte;
            }
        }
        let png = make_gray_png(256, 256, 8, &raw);
        let mut tiles = HashMap::new();
        tiles.insert(WeatherTileId { x: 0, y: 0, zoom: 0 }, png);

        let london_lat = 51.5074;
        let london_lon = -0.1278;
        let region = WeatherRegion::from_camera(GlobeCamera {
            latitude: london_lat,
            longitude: london_lon,
            zoom: 1.02,
        });
        let field = assemble_live_field(
            GlobeLayer::Temperature,
            region,
            london_lat,
            london_lon,
            0,
            &tiles,
            false,
            None,
            1,
            None,
            0.0,
            None,
            None,
        )
        .expect("field");
        let expected = (25.0 - london_lat.abs() / 85.0 * 53.0).round() as i64;
        assert_eq!(field.reading.as_deref(), Some(format!("{expected}°C").as_str()));
    }

    #[test]
    fn wind_16bit_png_decodes_speed() {
        let mut raw = vec![0u8; 256 * 256 * 2];
        for i in 0..256 * 256 {
            raw[i * 2] = 134; // hi (north)
            raw[i * 2 + 1] = 119; // lo (east)
        }
        let png = make_gray_png(256, 256, 16, &raw);
        let mut tiles = HashMap::new();
        tiles.insert(WeatherTileId { x: 0, y: 0, zoom: 0 }, png);
        let region = WeatherRegion::from_camera(GlobeCamera {
            latitude: 51.5074,
            longitude: -0.1278,
            zoom: 1.02,
        });
        let field = assemble_live_field(
            GlobeLayer::Wind,
            region,
            51.5074,
            -0.1278,
            0,
            &tiles,
            false,
            None,
            1,
            None,
            0.0,
            None,
            None,
        )
        .expect("wind field");
        assert_eq!(field.reading.as_deref(), Some("13 mph"));
        assert_eq!(field.wind_vectors_xy.len(), (field.width * field.height * 2) as usize);
    }
}
