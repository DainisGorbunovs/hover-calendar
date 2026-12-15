//! Apple Weather map-overlay URL builder, WeatherDaemon HHMAC-SHA256 signer, and HTTP tile fetcher.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use chrono::{DateTime, Utc};
use flate2::read::GzDecoder;
use sha2::{Digest, Sha256};
use std::io::Read;
use url::Url;

pub const TILE_SCALE: i32 = 1;
pub const COLOR_FORMAT: &str = "agr";
pub const USER_AGENT: &str = "Weather_iOS_Version 15.6.1 (Build 19G82)";
pub const MAX_REQUEST_CONCURRENCY: usize = 20;

/// Base64 of WeatherDaemon's 32-byte HMAC-SHA256 signing key (iOS 15.6.1 19G82).
pub const HHMAC_ENCODED_KEY: &str = "m7K5xE7hT9lf4luzWj6CO9PDWdtkoNQbI3akfwHNu+A=";
pub const HHMAC_KEY_SLOT: &str = "apiKey";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WeatherMapEndpoint {
    Temperature { x: i32, y: i32, zoom: i32 },
    PrecipitationForecast { x: i32, y: i32, zoom: i32, start_unix: i64 },
    PrecipitationRadar { x: i32, y: i32, zoom: i32, frame_unix: i64 },
    Wind { x: i32, y: i32, zoom: i32 },
    AirQuality { x: i32, y: i32, zoom: i32, country: String },
}

impl WeatherMapEndpoint {
    pub fn path(&self) -> &'static str {
        match self {
            Self::Temperature { .. } => "/v1/mapOverlay/temperature",
            Self::PrecipitationForecast { .. } => "/v1/mapOverlay/precipitationForecast",
            Self::PrecipitationRadar { .. } => "/v1/mapOverlay/precipitationRadarMap",
            Self::Wind { .. } => "/v1/mapOverlay/wind",
            Self::AirQuality { .. } => "/v1/mapOverlay/airQuality",
        }
    }

    pub fn zoom(&self) -> i32 {
        match *self {
            Self::Temperature { zoom, .. }
            | Self::PrecipitationForecast { zoom, .. }
            | Self::PrecipitationRadar { zoom, .. }
            | Self::Wind { zoom, .. }
            | Self::AirQuality { zoom, .. } => zoom,
        }
    }

    pub fn url(&self, country_code: &str) -> Option<String> {
        let (x, y, zoom) = match *self {
            Self::Temperature { x, y, zoom }
            | Self::PrecipitationForecast { x, y, zoom, .. }
            | Self::PrecipitationRadar { x, y, zoom, .. }
            | Self::Wind { x, y, zoom }
            | Self::AirQuality { x, y, zoom, .. } => (x, y, zoom),
        };
        let mut url = Url::parse(&format!("https://weather-map.apple.com{}", self.path())).ok()?;
        {
            let mut pairs = url.query_pairs_mut();
            pairs.append_pair("x", &x.to_string());
            pairs.append_pair("y", &y.to_string());
            pairs.append_pair("z", &zoom.to_string());
            pairs.append_pair("scale", &TILE_SCALE.to_string());
            pairs.append_pair("colorFormat", COLOR_FORMAT);
            match self {
                Self::PrecipitationForecast { start_unix, .. } => {
                    pairs.append_pair("startTime", &snap_hour_iso(*start_unix));
                }
                Self::PrecipitationRadar { frame_unix, .. } => {
                    pairs.append_pair("frameTime", &snap_ten_minute_iso(*frame_unix));
                }
                Self::AirQuality { country, .. } => {
                    pairs.append_pair("country", country);
                }
                Self::Temperature { .. } | Self::Wind { .. } => {}
            }
            pairs.append_pair("geo", country_code);
        }
        Some(url.into())
    }
}

/// Snap a Unix timestamp down to the top of the UTC hour (`yyyy-MM-dd'T'HH:mm'Z'`).
pub fn snap_hour_iso(unix_secs: i64) -> String {
    let floored = unix_secs.div_euclid(3600) * 3600;
    let dt = DateTime::<Utc>::from_timestamp(floored, 0).unwrap_or_else(Utc::now);
    dt.format("%Y-%m-%dT%H:%MZ").to_string()
}

/// Snap a Unix timestamp down to a 10-minute UTC boundary (`yyyy-MM-dd'T'HH:mm'Z'`).
pub fn snap_ten_minute_iso(unix_secs: i64) -> String {
    let floored = unix_secs.div_euclid(600) * 600;
    let dt = DateTime::<Utc>::from_timestamp(floored, 0).unwrap_or_else(Utc::now);
    dt.format("%Y-%m-%dT%H:%MZ").to_string()
}

/// Format second-precision UTC ISO-8601 stamp (`yyyy-MM-dd'T'HH:mm:ss'Z'`) for HHMAC `date=`.
pub fn hhmac_date_stamp(unix_secs: i64) -> String {
    let dt = DateTime::<Utc>::from_timestamp(unix_secs, 0).unwrap_or_else(Utc::now);
    dt.format("%Y-%m-%dT%H:%M:%SZ").to_string()
}

/// RFC 2104 HMAC-SHA256 directly on `sha2::Sha256` (no extra `hmac` crate needed).
pub fn hmac_sha256(key: &[u8], message: &[u8]) -> [u8; 32] {
    let mut k_block = [0u8; 64];
    if key.len() > 64 {
        let hashed = Sha256::digest(key);
        k_block[..32].copy_from_slice(&hashed);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut i_pad = [0x36u8; 64];
    let mut o_pad = [0x5cu8; 64];
    for i in 0..64 {
        i_pad[i] ^= k_block[i];
        o_pad[i] ^= k_block[i];
    }
    let mut inner = Sha256::new();
    inner.update(i_pad);
    inner.update(message);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(o_pad);
    outer.update(inner_hash);
    outer.finalize().into()
}

/// Canonical string signed by `WDSAuthenticator.createSignature`:
/// `METHOD + host + path + [?query] + date + key_slot` (preserving a trailing `?` even with empty query).
pub fn hhmac_canonical_message(method: &str, url_str: &str, date_stamp: &str, key_slot: &str) -> String {
    let parsed = match Url::parse(url_str) {
        Ok(u) => u,
        Err(_) => return format!("{method}{date_stamp}{key_slot}"),
    };
    let host = parsed.host_str().unwrap_or("");
    let path = parsed.path();
    let mut msg = String::with_capacity(url_str.len() + 48);
    msg.push_str(method);
    msg.push_str(host);
    msg.push_str(path);
    if let Some(q) = parsed.query() {
        msg.push('?');
        msg.push_str(q);
    } else if url_str.ends_with('?') {
        msg.push('?');
    }
    msg.push_str(date_stamp);
    msg.push_str(key_slot);
    msg
}

/// Compute the Base64 HHMAC-SHA256 signature using WeatherDaemon's embedded key.
pub fn hhmac_signature(method: &str, url_str: &str, unix_secs: i64, key_slot: &str) -> String {
    let key = BASE64
        .decode(HHMAC_ENCODED_KEY)
        .unwrap_or_else(|_| vec![0u8; 32]);
    let stamp = hhmac_date_stamp(unix_secs);
    let canonical = hhmac_canonical_message(method, url_str, &stamp, key_slot);
    let mac = hmac_sha256(&key, canonical.as_bytes());
    BASE64.encode(mac)
}

/// Build the full `Authorization: HHMAC;signature=…;key=…;date=…` header value.
pub fn hhmac_authorization_header(url_str: &str, unix_secs: i64) -> String {
    let stamp = hhmac_date_stamp(unix_secs);
    let sig = hhmac_signature("GET", url_str, unix_secs, HHMAC_KEY_SLOT);
    format!("HHMAC;signature={sig};key={HHMAC_KEY_SLOT};date={stamp}")
}

/// Download one signed weather overlay tile via `reqwest` (rustls) and decompress gzip if sent.
pub async fn fetch_signed_tile(
    client: &reqwest::Client,
    endpoint: &WeatherMapEndpoint,
    country_code: &str,
    unix_secs: i64,
) -> Option<Vec<u8>> {
    let url = endpoint.url(country_code)?;
    let auth = hhmac_authorization_header(&url, unix_secs);
    let resp = client
        .get(&url)
        .header("User-Agent", USER_AGENT)
        .header("GeoCountryCode", country_code)
        .header("Accept-Encoding", "gzip")
        .header("Accept-Language", "en-US,en;q=0.9")
        .header("Accept", "*/*")
        .header("Authorization", auth)
        .send()
        .await
        .ok()?;
    if resp.status().as_u16() != 200 {
        return None;
    }
    let is_gzip = resp
        .headers()
        .get(reqwest::header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|enc| enc.eq_ignore_ascii_case("gzip"));
    let body = resp.bytes().await.ok()?;
    if is_gzip || body.starts_with(&[0x1f, 0x8b]) {
        let mut decoder = GzDecoder::new(body.as_ref());
        let mut out = Vec::new();
        decoder.read_to_end(&mut out).ok()?;
        Some(out)
    } else {
        Some(body.to_vec())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hhmac_reproduces_captured_ios_signatures_byte_for_byte() {
        // 2026-12-13T19:00:00Z = 1797188400
        let ts = DateTime::parse_from_rfc3339("2026-12-13T19:00:00Z")
            .unwrap()
            .timestamp();
        let url = "https://weather-map.apple.com/v1/mapOverlay/temperature?x=64&y=45&z=7&scale=1&colorFormat=agr";
        assert_eq!(
            hhmac_authorization_header(url, ts),
            "HHMAC;signature=ITLAB9X9X5DTg32vQNMLhD09PIPr/cX93Dlv8oWOfZ0=;key=apiKey;date=2026-12-13T19:00:00Z"
        );

        let metadata = "https://weather-map.apple.com/v1/mapOverlay/en-US/metadata?";
        assert_eq!(
            hhmac_authorization_header(metadata, ts),
            "HHMAC;signature=tr3q8IBDQUrUZpAqxcBf20HaSGeVTNYc6IO9rXkbNjY=;key=apiKey;date=2026-12-13T19:00:00Z"
        );
    }

    #[test]
    fn endpoint_time_snapping() {
        let ts = DateTime::parse_from_rfc3339("2026-12-13T18:38:00Z")
            .unwrap()
            .timestamp();
        assert_eq!(snap_hour_iso(ts), "2026-12-13T18:00Z");

        let radar = DateTime::parse_from_rfc3339("2026-12-14T23:27:00Z")
            .unwrap()
            .timestamp();
        assert_eq!(snap_ten_minute_iso(radar), "2026-12-14T23:20Z");
    }
}
