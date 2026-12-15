//! Read-only reader for Apple Weather's local SQLite forecast store (`~/Library/Weather/weather-data.db`).

use rusqlite::{Connection, OpenFlags};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const MATCH_RADIUS_KM: f64 = 40.0;
const RECORD_LENGTH: usize = 164;

const OFFSET_STARTS_AT: usize = 0;
const OFFSET_PRECIPITATION: usize = 50;
const OFFSET_PRESSURE: usize = 77;
const OFFSET_TEMPERATURE: usize = 96;
const OFFSET_WIND_DIRECTION: usize = 139;
const OFFSET_WIND_SPEED: usize = 156;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct StoreHour {
    pub unix_secs: f64,
    pub temperature: f64,    // °C
    pub precipitation: f64,  // mm/h
    pub wind_speed: f64,     // km/h
    pub wind_direction: f64, // degrees bearing wind blows from
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DailyRange {
    pub low: f64,
    pub high: f64,
}

pub fn default_weather_db_path() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join("Library/Weather/weather-data.db"))
}

pub fn decode_hour_record(record: &[u8]) -> Option<StoreHour> {
    if record.len() != RECORD_LENGTH {
        return None;
    }
    let read_f64 = |off: usize| -> f64 {
        let mut bytes = [0u8; 8];
        bytes.copy_from_slice(&record[off..off + 8]);
        f64::from_le_bytes(bytes)
    };
    let read_i64 = |off: usize| -> i64 {
        let mut bytes = [0u8; 8];
        bytes.copy_from_slice(&record[off..off + 8]);
        i64::from_le_bytes(bytes)
    };
    // Sea-level pressure is the layout canary: only ever 900..=1100 hPa.
    let pressure = read_f64(OFFSET_PRESSURE);
    if !(900.0..=1100.0).contains(&pressure) {
        return None;
    }
    let ts = read_f64(OFFSET_STARTS_AT);
    let temperature = read_f64(OFFSET_TEMPERATURE);
    let precipitation = read_f64(OFFSET_PRECIPITATION);
    let wind_speed = read_f64(OFFSET_WIND_SPEED);
    let wind_direction = read_i64(OFFSET_WIND_DIRECTION) as f64;
    if !ts.is_finite()
        || !(-90.0..=70.0).contains(&temperature)
        || !(0.0..=500.0).contains(&precipitation)
        || !(0.0..=500.0).contains(&wind_speed)
        || !(0.0..=360.0).contains(&wind_direction)
    {
        return None;
    }
    Some(StoreHour {
        unix_secs: ts,
        temperature,
        precipitation,
        wind_speed,
        wind_direction,
    })
}

fn open_readonly(path: &Path) -> Option<Connection> {
    if !path.exists() {
        return None;
    }
    let uri = format!("file:{}?mode=ro", path.display());
    let conn = Connection::open_with_flags(
        uri,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let _ = conn.busy_timeout(Duration::from_millis(250));
    Some(conn)
}

fn nearest_place(conn: &Connection, latitude: f64, longitude: f64) -> Option<String> {
    let mut stmt = conn
        .prepare("select distinct id, latitude, longitude from hourForecast")
        .ok()?;
    let rows = stmt
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, f64>(1)?,
                row.get::<_, f64>(2)?,
            ))
        })
        .ok()?;

    let mut best: Option<(String, f64)> = None;
    for row in rows.flatten() {
        let dist = haversine_km((latitude, longitude), (row.1, row.2));
        if dist <= MATCH_RADIUS_KM && best.as_ref().is_none_or(|b| dist < b.1) {
            best = Some((row.0, dist));
        }
    }
    best.map(|(id, _)| id)
}

/// Hourly forecast for the tracked place nearest `(latitude, longitude)` starting at `from_unix`.
pub fn store_hours(
    db_path: Option<&Path>,
    latitude: f64,
    longitude: f64,
    from_unix: f64,
) -> Option<Vec<StoreHour>> {
    let owned;
    let path = match db_path {
        Some(p) => p,
        None => {
            owned = default_weather_db_path()?;
            &owned
        }
    };
    let conn = open_readonly(path)?;
    let place = nearest_place(&conn, latitude, longitude)?;
    let mut stmt = conn
        .prepare("select model from hourForecast where id = ?1 and startsAt >= ?2 order by startsAt")
        .ok()?;
    let rows = stmt
        .query_map(rusqlite::params![place, from_unix], |row| {
            row.get::<_, Vec<u8>>(0)
        })
        .ok()?;
    let mut hours = Vec::new();
    for blob in rows.flatten() {
        if let Some(h) = decode_hour_record(&blob) {
            hours.push(h);
        }
    }
    if hours.is_empty() { None } else { Some(hours) }
}

/// Day's low and high temperature (°C) over `[day_start_unix, day_end_unix)`.
pub fn store_daily_range(
    db_path: Option<&Path>,
    latitude: f64,
    longitude: f64,
    day_start_unix: f64,
    day_end_unix: f64,
) -> Option<DailyRange> {
    let owned;
    let path = match db_path {
        Some(p) => p,
        None => {
            owned = default_weather_db_path()?;
            &owned
        }
    };
    let conn = open_readonly(path)?;
    let place = nearest_place(&conn, latitude, longitude)?;
    let mut stmt = conn
        .prepare(
            "select model from hourForecast where id = ?1 and startsAt >= ?2 and startsAt < ?3 order by startsAt",
        )
        .ok()?;
    let rows = stmt
        .query_map(rusqlite::params![place, day_start_unix, day_end_unix], |row| {
            row.get::<_, Vec<u8>>(0)
        })
        .ok()?;

    let mut low: Option<f64> = None;
    let mut high: Option<f64> = None;
    for blob in rows.flatten() {
        if let Some(hour) = decode_hour_record(&blob) {
            low = Some(low.map_or(hour.temperature, |l| l.min(hour.temperature)));
            high = Some(high.map_or(hour.temperature, |h| h.max(hour.temperature)));
        }
    }
    Some(DailyRange {
        low: low?,
        high: high?,
    })
}

pub fn haversine_km(a: (f64, f64), b: (f64, f64)) -> f64 {
    let rad = std::f64::consts::PI / 180.0;
    let dlat = (b.0 - a.0) * rad;
    let dlon = (b.1 - a.1) * rad;
    let sin_lat = (dlat / 2.0).sin();
    let sin_lon = (dlon / 2.0).sin();
    let h = sin_lat * sin_lat + (a.0 * rad).cos() * (b.0 * rad).cos() * sin_lon * sin_lon;
    2.0 * 6371.0 * h.clamp(0.0, 1.0).sqrt().asin()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_hour_record_reads_i64_wind_direction_and_checks_pressure_canary() {
        let mut rec = [0u8; RECORD_LENGTH];
        rec[OFFSET_STARTS_AT..OFFSET_STARTS_AT + 8].copy_from_slice(&1_765_000_000.0_f64.to_le_bytes());
        rec[OFFSET_PRECIPITATION..OFFSET_PRECIPITATION + 8].copy_from_slice(&1.25_f64.to_le_bytes());
        rec[OFFSET_PRESSURE..OFFSET_PRESSURE + 8].copy_from_slice(&1013.25_f64.to_le_bytes());
        rec[OFFSET_TEMPERATURE..OFFSET_TEMPERATURE + 8].copy_from_slice(&8.5_f64.to_le_bytes());
        rec[OFFSET_WIND_DIRECTION..OFFSET_WIND_DIRECTION + 8].copy_from_slice(&270_i64.to_le_bytes());
        rec[OFFSET_WIND_SPEED..OFFSET_WIND_SPEED + 8].copy_from_slice(&18.4_f64.to_le_bytes());

        let decoded = decode_hour_record(&rec).expect("valid record");
        assert_eq!(decoded.unix_secs, 1_765_000_000.0);
        assert_eq!(decoded.temperature, 8.5);
        assert_eq!(decoded.precipitation, 1.25);
        assert_eq!(decoded.wind_speed, 18.4);
        assert_eq!(decoded.wind_direction, 270.0);

        // Corrupt pressure canary -> must reject.
        rec[OFFSET_PRESSURE..OFFSET_PRESSURE + 8].copy_from_slice(&500.0_f64.to_le_bytes());
        assert!(decode_hour_record(&rec).is_none());
    }
}
