//! UniFFI 0.32 bindings exposing `hover-core` to the SwiftUI/Metal macOS app.

use hover_core::{
    flyover, globe, holidays, munin, pnp, satellite, solar, tsdf_fusion, weather_endpoint,
    weather_forecast, weather_scale, weather_store, weather_tile,
};
use std::collections::HashMap;
use std::path::PathBuf;

uniffi::setup_scaffolding!();

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiPoint2D {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiSize2D {
    pub width: f64,
    pub height: f64,
}

// ---------------------------------------------------------------------------
// Solar astronomy
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiSolarPosition {
    pub latitude: f64,
    pub longitude: f64,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiDaylightInterval {
    pub start_unix: f64,
    pub end_unix: f64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSolarDay {
    pub interval_start_unix: f64,
    pub interval_end_unix: f64,
    pub sunrise_unix: Option<f64>,
    pub sunset_unix: Option<f64>,
    pub daylight: Vec<FfiDaylightInterval>,
}

#[uniffi::export]
pub fn solar_position_at(unix_secs: f64) -> FfiSolarPosition {
    let p = solar::SolarPosition::at_unix(unix_secs);
    FfiSolarPosition {
        latitude: p.latitude,
        longitude: p.longitude,
    }
}

#[uniffi::export]
pub fn solar_elevation(
    sun: FfiSolarPosition,
    observer_lat: f64,
    observer_lon: f64,
) -> f64 {
    solar::SolarPosition {
        latitude: sun.latitude,
        longitude: sun.longitude,
    }
    .elevation(observer_lat, observer_lon)
}

#[uniffi::export]
pub fn solar_day_compute(
    interval_start_unix: f64,
    interval_end_unix: f64,
    latitude: f64,
    longitude: f64,
) -> FfiSolarDay {
    let d = solar::SolarDay::compute(interval_start_unix, interval_end_unix, latitude, longitude);
    FfiSolarDay {
        interval_start_unix: d.interval_start_unix,
        interval_end_unix: d.interval_end_unix,
        sunrise_unix: d.sunrise_unix,
        sunset_unix: d.sunset_unix,
        daylight: d
            .daylight
            .into_iter()
            .map(|iv| FfiDaylightInterval {
                start_unix: iv.start_unix,
                end_unix: iv.end_unix,
            })
            .collect(),
    }
}

// ---------------------------------------------------------------------------
// Public holidays
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiHolidayDay {
    pub year: i32,
    pub month: u32,
    pub day: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHolidayEntry {
    pub day: FfiHolidayDay,
    pub names: Vec<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiUkSchedule {
    pub entries: Vec<FfiHolidayEntry>,
    pub min_year: Option<i32>,
    pub max_year: Option<i32>,
}

#[uniffi::export]
pub fn us_federal_holidays_for_years(years: Vec<i32>) -> Vec<FfiHolidayEntry> {
    holidays::us_federal_holidays_for_years(&years)
        .into_iter()
        .map(|e| FfiHolidayEntry {
            day: FfiHolidayDay {
                year: e.day.year,
                month: e.day.month,
                day: e.day.day,
            },
            names: e.names,
        })
        .collect()
}

#[uniffi::export]
pub fn parse_uk_bank_holidays(json_bytes: Vec<u8>, region_id: String) -> Option<FfiUkSchedule> {
    let res = holidays::uk_bank_holidays(&json_bytes, &region_id).ok()?;
    Some(FfiUkSchedule {
        entries: res
            .entries
            .into_iter()
            .map(|e| FfiHolidayEntry {
                day: FfiHolidayDay {
                    year: e.day.year,
                    month: e.day.month,
                    day: e.day.day,
                },
                names: e.names,
            })
            .collect(),
        min_year: res.min_year,
        max_year: res.max_year,
    })
}

// ---------------------------------------------------------------------------
// Globe camera, flight, weather region & tile IDs
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiGlobeCamera {
    pub latitude: f64,
    pub longitude: f64,
    pub zoom: f64,
}

impl From<globe::GlobeCamera> for FfiGlobeCamera {
    fn from(c: globe::GlobeCamera) -> Self {
        Self {
            latitude: c.latitude,
            longitude: c.longitude,
            zoom: c.zoom,
        }
    }
}

impl From<FfiGlobeCamera> for globe::GlobeCamera {
    fn from(c: FfiGlobeCamera) -> Self {
        Self {
            latitude: c.latitude,
            longitude: c.longitude,
            zoom: c.zoom,
        }
    }
}

#[uniffi::export]
pub fn globe_camera_overview(
    sun: FfiSolarPosition,
    home_lat: Option<f64>,
    home_lon: Option<f64>,
) -> FfiGlobeCamera {
    let home = home_lat.zip(home_lon);
    globe::GlobeCamera::overview(
        solar::SolarPosition {
            latitude: sun.latitude,
            longitude: sun.longitude,
        },
        home,
    )
    .into()
}

#[uniffi::export]
pub fn globe_camera_nearest_equivalent(
    current: FfiGlobeCamera,
    destination: FfiGlobeCamera,
) -> FfiGlobeCamera {
    globe::GlobeCamera::from(current)
        .nearest_equivalent(destination.into())
        .into()
}

#[uniffi::export]
pub fn globe_camera_orbit(
    camera: FfiGlobeCamera,
    horizontal: f64,
    vertical: f64,
) -> FfiGlobeCamera {
    globe::GlobeCamera::from(camera)
        .orbit(horizontal, vertical)
        .into()
}

#[uniffi::export]
pub fn globe_camera_magnified(
    camera: FfiGlobeCamera,
    factor: f64,
    point: Option<FfiPoint2D>,
    size: FfiSize2D,
    elastic: bool,
    maximum_zoom: f64,
) -> FfiGlobeCamera {
    globe::GlobeCamera::from(camera)
        .magnified(
            factor,
            point.map(|p| globe::Point2D { x: p.x, y: p.y }),
            globe::Size2D {
                width: size.width,
                height: size.height,
            },
            elastic,
            maximum_zoom,
        )
        .into()
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiLatLon {
    pub latitude: f64,
    pub longitude: f64,
}

#[uniffi::export]
pub fn globe_camera_project(
    camera: FfiGlobeCamera,
    latitude: f64,
    longitude: f64,
    size: FfiSize2D,
) -> Option<FfiPoint2D> {
    globe::GlobeCamera::from(camera)
        .project(
            latitude,
            longitude,
            globe::Size2D {
                width: size.width,
                height: size.height,
            },
        )
        .map(|p| FfiPoint2D { x: p.x, y: p.y })
}

#[uniffi::export]
pub fn globe_camera_unproject(
    camera: FfiGlobeCamera,
    point: FfiPoint2D,
    size: FfiSize2D,
) -> Option<FfiLatLon> {
    globe::GlobeCamera::from(camera)
        .unproject(
            globe::Point2D {
                x: point.x,
                y: point.y,
            },
            globe::Size2D {
                width: size.width,
                height: size.height,
            },
        )
        .map(|(latitude, longitude)| FfiLatLon {
            latitude,
            longitude,
        })
}

#[derive(uniffi::Object)]
pub struct FfiGlobeFlight {
    inner: globe::GlobeFlight,
}

#[uniffi::export]
impl FfiGlobeFlight {
    #[uniffi::constructor]
    pub fn new(departure: FfiGlobeCamera, arrival: FfiGlobeCamera) -> Self {
        Self {
            inner: globe::GlobeFlight::new(departure.into(), arrival.into()),
        }
    }

    pub fn duration(&self) -> f64 {
        self.inner.duration
    }

    pub fn frame(&self, elapsed: f64) -> FfiGlobeCamera {
        self.inner.frame(elapsed).into()
    }
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiWeatherRegion {
    pub latitude: f64,
    pub longitude: f64,
    pub latitude_span: f64,
    pub longitude_span: f64,
    pub north: f64,
    pub west: f64,
    pub zoom: i32,
}

impl From<globe::WeatherRegion> for FfiWeatherRegion {
    fn from(r: globe::WeatherRegion) -> Self {
        Self {
            latitude: r.latitude,
            longitude: r.longitude,
            latitude_span: r.latitude_span,
            longitude_span: r.longitude_span,
            north: r.north(),
            west: r.west(),
            zoom: r.zoom(),
        }
    }
}

impl From<FfiWeatherRegion> for globe::WeatherRegion {
    fn from(r: FfiWeatherRegion) -> Self {
        Self {
            latitude: r.latitude,
            longitude: r.longitude,
            latitude_span: r.latitude_span,
            longitude_span: r.longitude_span,
        }
    }
}

#[uniffi::export]
pub fn weather_region_from_camera(camera: FfiGlobeCamera) -> FfiWeatherRegion {
    globe::WeatherRegion::from_camera(camera.into()).into()
}

#[uniffi::export]
pub fn weather_region_around_city(latitude: f64, longitude: f64) -> FfiWeatherRegion {
    globe::WeatherRegion::around_city(latitude, longitude).into()
}

#[uniffi::export]
pub fn weather_region_global() -> FfiWeatherRegion {
    globe::WeatherRegion::global().into()
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiWeatherTileId {
    pub x: i32,
    pub y: i32,
    pub zoom: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiGlobeLayer {
    Daylight,
    Temperature,
    Precipitation,
    Wind,
}

impl From<FfiGlobeLayer> for weather_scale::GlobeLayer {
    fn from(l: FfiGlobeLayer) -> Self {
        match l {
            FfiGlobeLayer::Daylight => Self::Daylight,
            FfiGlobeLayer::Temperature => Self::Temperature,
            FfiGlobeLayer::Precipitation => Self::Precipitation,
            FfiGlobeLayer::Wind => Self::Wind,
        }
    }
}

impl From<weather_scale::GlobeLayer> for FfiGlobeLayer {
    fn from(l: weather_scale::GlobeLayer) -> Self {
        match l {
            weather_scale::GlobeLayer::Daylight => Self::Daylight,
            weather_scale::GlobeLayer::Temperature => Self::Temperature,
            weather_scale::GlobeLayer::Precipitation => Self::Precipitation,
            weather_scale::GlobeLayer::Wind => Self::Wind,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiPrecipitationMode {
    OneHour,
    TwelveHour,
}

impl From<FfiPrecipitationMode> for weather_scale::PrecipitationMode {
    fn from(m: FfiPrecipitationMode) -> Self {
        match m {
            FfiPrecipitationMode::OneHour => Self::OneHour,
            FfiPrecipitationMode::TwelveHour => Self::TwelveHour,
        }
    }
}

#[uniffi::export]
pub fn weather_live_tile_cells(region: FfiWeatherRegion, zoom: i32) -> Vec<FfiWeatherTileId> {
    globe::live_tile_cells(region.into(), zoom)
        .into_iter()
        .map(|c| FfiWeatherTileId {
            x: c.x,
            y: c.y,
            zoom: c.zoom,
        })
        .collect()
}

#[uniffi::export]
pub fn weather_live_tile_zoom(
    region: FfiWeatherRegion,
    layer: FfiGlobeLayer,
    radar: bool,
) -> i32 {
    globe::live_tile_zoom(region.into(), layer.into(), radar)
}

// ---------------------------------------------------------------------------
// Weather color scales & layer encoding
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiColorStop {
    pub value: f64,
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiRgbaColor {
    pub r: f64,
    pub g: f64,
    pub b: f64,
    pub a: f64,
}

fn map_stops(stops: &[weather_scale::ColorStop]) -> Vec<FfiColorStop> {
    stops
        .iter()
        .map(|s| FfiColorStop {
            value: s.value,
            r: s.r,
            g: s.g,
            b: s.b,
            a: s.a,
        })
        .collect()
}

#[uniffi::export]
pub fn weather_color_stops(layer: FfiGlobeLayer, radar: bool) -> Vec<FfiColorStop> {
    if radar && layer == FfiGlobeLayer::Precipitation {
        return map_stops(weather_scale::PRECIPITATION_RADAR_STOPS);
    }
    match weather_scale::GlobeLayer::from(layer).color_stops() {
        Some(stops) => map_stops(stops),
        None => Vec::new(),
    }
}

#[uniffi::export]
pub fn weather_sample_color(stops: Vec<FfiColorStop>, value: f64) -> FfiRgbaColor {
    let core: Vec<weather_scale::ColorStop> = stops
        .into_iter()
        .map(|s| weather_scale::ColorStop {
            value: s.value,
            r: s.r,
            g: s.g,
            b: s.b,
            a: s.a,
        })
        .collect();
    let c = weather_scale::sample_color(&core, value);
    FfiRgbaColor {
        r: c.r,
        g: c.g,
        b: c.b,
        a: c.a,
    }
}

#[uniffi::export]
pub fn weather_layer_encode(layer: FfiGlobeLayer, reading: f64) -> f64 {
    weather_scale::GlobeLayer::from(layer).encode(reading)
}

#[uniffi::export]
pub fn weather_layer_value_at(layer: FfiGlobeLayer, position: f64) -> f64 {
    weather_scale::GlobeLayer::from(layer).value_at(position)
}

#[uniffi::export]
pub fn weather_build_color_ramp_rgba8(width: u32) -> Vec<u8> {
    weather_scale::build_color_ramp_texture_rgba8(width as usize)
}

// ---------------------------------------------------------------------------
// HHMAC signing & endpoint URLs
// ---------------------------------------------------------------------------

#[uniffi::export]
pub fn weather_snap_hour_iso(unix_secs: i64) -> String {
    weather_endpoint::snap_hour_iso(unix_secs)
}

#[uniffi::export]
pub fn weather_snap_ten_minute_iso(unix_secs: i64) -> String {
    weather_endpoint::snap_ten_minute_iso(unix_secs)
}

#[uniffi::export]
pub fn weather_hhmac_date_stamp(unix_secs: i64) -> String {
    weather_endpoint::hhmac_date_stamp(unix_secs)
}

#[uniffi::export]
pub fn weather_hhmac_canonical_message(
    method: String,
    url: String,
    date_stamp: String,
    key_slot: String,
) -> String {
    weather_endpoint::hhmac_canonical_message(&method, &url, &date_stamp, &key_slot)
}

#[uniffi::export]
pub fn weather_hhmac_signature(
    method: String,
    url: String,
    unix_secs: i64,
    key_slot: String,
) -> String {
    weather_endpoint::hhmac_signature(&method, &url, unix_secs, &key_slot)
}

#[uniffi::export]
pub fn weather_hhmac_authorization_header(url: String, unix_secs: i64) -> String {
    weather_endpoint::hhmac_authorization_header(&url, unix_secs)
}

// ---------------------------------------------------------------------------
// Local Apple Weather SQLite store
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiStoreHour {
    pub unix_secs: f64,
    pub temperature: f64,
    pub precipitation: f64,
    pub wind_speed: f64,
    pub wind_direction: f64,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiDailyRange {
    pub low: f64,
    pub high: f64,
}

#[uniffi::export]
pub fn weather_store_hours(
    db_path: Option<String>,
    latitude: f64,
    longitude: f64,
    from_unix: f64,
) -> Option<Vec<FfiStoreHour>> {
    let path = db_path.map(PathBuf::from);
    let hours = weather_store::store_hours(path.as_deref(), latitude, longitude, from_unix)?;
    Some(
        hours
            .into_iter()
            .map(|h| FfiStoreHour {
                unix_secs: h.unix_secs,
                temperature: h.temperature,
                precipitation: h.precipitation,
                wind_speed: h.wind_speed,
                wind_direction: h.wind_direction,
            })
            .collect(),
    )
}

#[uniffi::export]
pub fn weather_store_daily_range(
    db_path: Option<String>,
    latitude: f64,
    longitude: f64,
    day_start_unix: f64,
    day_end_unix: f64,
) -> Option<FfiDailyRange> {
    let path = db_path.map(PathBuf::from);
    let r = weather_store::store_daily_range(
        path.as_deref(),
        latitude,
        longitude,
        day_start_unix,
        day_end_unix,
    )?;
    Some(FfiDailyRange {
        low: r.low,
        high: r.high,
    })
}

// ---------------------------------------------------------------------------
// Weather tile assembly & live weather client
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTileDataEntry {
    pub cell: FfiWeatherTileId,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAssembledBackdrop {
    pub identity: String,
    pub width: u32,
    pub height: u32,
    /// Little-endian interleaved `SIMD2<UInt16>` (`rg16Unorm`) bytes.
    pub pixels_rg16_bytes: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAssembledTileField {
    pub layer: FfiGlobeLayer,
    pub region: FfiWeatherRegion,
    pub date_unix: f64,
    pub width: u32,
    pub height: u32,
    /// Little-endian interleaved `SIMD2<UInt16>` (`rg16Unorm`) bytes.
    pub pixels_rg16_bytes: Vec<u8>,
    /// Little-endian interleaved `SIMD2<Float>` bytes (empty unless `layer == Wind`).
    pub wind_vectors_xy_bytes: Vec<u8>,
    pub reading: Option<String>,
    pub radar: bool,
    pub backdrop: Option<FfiAssembledBackdrop>,
}

fn u16_slice_to_le_bytes(slice: &[u16]) -> Vec<u8> {
    let mut out = Vec::with_capacity(slice.len() * 2);
    for &v in slice {
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

fn f32_slice_to_le_bytes(slice: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(slice.len() * 4);
    for &v in slice {
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

fn map_backdrop(b: weather_tile::AssembledBackdrop) -> FfiAssembledBackdrop {
    FfiAssembledBackdrop {
        identity: b.identity,
        width: b.width,
        height: b.height,
        pixels_rg16_bytes: u16_slice_to_le_bytes(&b.pixels_rg16),
    }
}

fn map_field(f: weather_tile::AssembledTileField) -> FfiAssembledTileField {
    FfiAssembledTileField {
        layer: f.layer.into(),
        region: f.region.into(),
        date_unix: f.date_unix,
        width: f.width,
        height: f.height,
        pixels_rg16_bytes: u16_slice_to_le_bytes(&f.pixels_rg16),
        wind_vectors_xy_bytes: f32_slice_to_le_bytes(&f.wind_vectors_xy),
        reading: f.reading,
        radar: f.radar,
        backdrop: f.backdrop.map(map_backdrop),
    }
}

#[uniffi::export]
pub fn weather_extract_tile_png(data: Vec<u8>) -> Option<Vec<u8>> {
    weather_tile::extract_tile_png(&data).map(|s| s.to_vec())
}

#[allow(clippy::too_many_arguments)]
#[uniffi::export]
pub fn weather_assemble_live_field(
    layer: FfiGlobeLayer,
    region: FfiWeatherRegion,
    city_lat: f64,
    city_lon: f64,
    zoom: i32,
    tiles: Vec<FfiTileDataEntry>,
    radar: bool,
    backdrop_tiles: Option<Vec<FfiTileDataEntry>>,
    backdrop_zoom: i32,
    backdrop: Option<FfiAssembledBackdrop>,
    date_unix: f64,
    day_start_unix: Option<f64>,
    day_end_unix: Option<f64>,
) -> Option<FfiAssembledTileField> {
    let to_map = |entries: Vec<FfiTileDataEntry>| -> HashMap<globe::WeatherTileId, Vec<u8>> {
        entries
            .into_iter()
            .map(|e| {
                (
                    globe::WeatherTileId {
                        x: e.cell.x,
                        y: e.cell.y,
                        zoom: e.cell.zoom,
                    },
                    e.data,
                )
            })
            .collect()
    };
    let tile_map = to_map(tiles);
    let backdrop_map = backdrop_tiles.map(to_map);
    let core_backdrop = backdrop.map(|b| {
        let pixels_rg16 = b
            .pixels_rg16_bytes
            .chunks_exact(2)
            .map(|c| u16::from_le_bytes([c[0], c[1]]))
            .collect();
        weather_tile::AssembledBackdrop {
            identity: b.identity,
            width: b.width,
            height: b.height,
            pixels_rg16,
        }
    });
    let field = weather_tile::assemble_live_field(
        layer.into(),
        region.into(),
        city_lat,
        city_lon,
        zoom,
        &tile_map,
        radar,
        backdrop_map.as_ref(),
        backdrop_zoom,
        core_backdrop,
        date_unix,
        day_start_unix.zip(day_end_unix),
        None,
    )?;
    Some(map_field(field))
}

#[uniffi::export]
pub fn weather_assemble_global_backdrop(
    layer: FfiGlobeLayer,
    radar: bool,
    zoom: i32,
    tiles: Vec<FfiTileDataEntry>,
) -> Option<FfiAssembledBackdrop> {
    let tile_map: HashMap<globe::WeatherTileId, Vec<u8>> = tiles
        .into_iter()
        .map(|e| {
            (
                globe::WeatherTileId {
                    x: e.cell.x,
                    y: e.cell.y,
                    zoom: e.cell.zoom,
                },
                e.data,
            )
        })
        .collect();
    weather_tile::assemble_global_backdrop(layer.into(), radar, zoom, &tile_map).map(map_backdrop)
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum HoverFfiError {
    #[error("{message}")]
    Init { message: String },
    #[error("{message}")]
    Runtime { message: String },
}

#[derive(uniffi::Object)]
pub struct FfiLiveWeatherClient {
    inner: weather_forecast::LiveWeatherClient,
}

#[uniffi::export]
impl FfiLiveWeatherClient {
    #[uniffi::constructor]
    pub fn new() -> Result<Self, HoverFfiError> {
        let inner = weather_forecast::LiveWeatherClient::new()
            .map_err(|message| HoverFfiError::Init { message })?;
        Ok(Self { inner })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn fetch_live_field(
        &self,
        layer: FfiGlobeLayer,
        mode: FfiPrecipitationMode,
        region: FfiWeatherRegion,
        city_lat: f64,
        city_lon: f64,
        country_code: String,
        now_unix: f64,
        day_start_unix: Option<f64>,
        day_end_unix: Option<f64>,
    ) -> Option<FfiAssembledTileField> {
        self.inner
            .fetch_live_field(
                layer.into(),
                mode.into(),
                region.into(),
                city_lat,
                city_lon,
                &country_code,
                now_unix,
                day_start_unix.zip(day_end_unix),
            )
            .map(map_field)
    }
}

// ---------------------------------------------------------------------------
// Live on-demand Apple Maps style=7 satellite tile detail
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSatelliteDetail {
    pub zoom: u32,
    pub west_mx: f64,
    pub north_my: f64,
    pub span_mx: f64,
    pub span_my: f64,
    pub width: u32,
    pub height: u32,
    /// Top-down RGBA8 sRGB bytes (`4 * width * height`); `alpha = 255` where loaded, `0` where missing.
    pub rgba_bytes: Vec<u8>,
}

#[uniffi::export]
pub fn satellite_needs_live_detail(
    camera: FfiGlobeCamera,
    viewport_width_pt: f64,
    viewport_height_pt: f64,
) -> bool {
    satellite::SatelliteTilePlan::for_camera(camera.into(), viewport_width_pt, viewport_height_pt)
        .is_some()
}

#[derive(uniffi::Object)]
pub struct FfiLiveSatelliteClient {
    inner: satellite::LiveSatelliteClient,
}

#[uniffi::export]
impl FfiLiveSatelliteClient {
    #[uniffi::constructor]
    pub fn new() -> Result<Self, HoverFfiError> {
        let inner = satellite::LiveSatelliteClient::new()
            .map_err(|message| HoverFfiError::Init { message })?;
        Ok(Self { inner })
    }

    pub fn load_detail(
        &self,
        camera: FfiGlobeCamera,
        viewport_width_pt: f64,
        viewport_height_pt: f64,
    ) -> Option<FfiSatelliteDetail> {
        self.inner
            .load_detail(camera.into(), viewport_width_pt, viewport_height_pt)
            .map(|d| FfiSatelliteDetail {
                zoom: d.zoom,
                west_mx: d.west_mx,
                north_my: d.north_my,
                span_mx: d.span_mx,
                span_my: d.span_my,
                width: d.width,
                height: d.height,
                rgba_bytes: d.rgba_bytes,
            })
    }
}

// ---------------------------------------------------------------------------
// Apple Maps Look Around ("Munin") offline archive + live progressive streamer
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiMuninTileCoord {
    pub z: u32,
    pub x: u32,
    pub y: u32,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiMuninFaceCalibration {
    pub index: u32,
    pub fov_s_deg: f64,
    pub fov_h_deg: f64,
    pub cy_deg: f64,
    pub yaw_deg: f64,
    pub pitch_deg: f64,
    pub roll_deg: f64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMuninStop {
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
    /// Row-major 3×3 matrix mapping world ENU `(E, N, U)` → rig `(right, up, forward)`.
    pub enu_to_rig: Vec<f32>,
    pub min_lod: u32,
    pub max_lod: u32,
    pub faces: Vec<FfiMuninFaceCalibration>,
    pub has_local_imagery: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMuninTileData {
    pub z: u32,
    pub x: u32,
    pub y: u32,
    pub stops: Vec<FfiMuninStop>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMuninMeshInfo {
    pub pano_id: u64,
    pub lat: f64,
    pub lon: f64,
    pub alt: f64,
    pub azimuth_curve: Vec<f32>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMuninMesh {
    pub pano_id: u64,
    pub lat: f64,
    pub lon: f64,
    pub alt: f64,
    pub azimuth_curve: Vec<f32>,
    /// Flat metric ENU vertex positions `[e0, n0, u0, e1, n1, u1, ...]` in meters.
    pub positions_enu: Vec<f32>,
    /// Flat triangle vertex indices `[a0, b0, c0, ...]`.
    pub indices: Vec<u32>,
    /// Cubemap face index `0..5` per vertex.
    pub vertex_face_ids: Vec<u32>,
    pub vertex_count: u32,
    pub triangle_count: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMuninDecodedFace {
    pub face: u32,
    pub lod: u32,
    pub width: u32,
    pub height: u32,
    /// Top-down RGBA8 sRGB bytes (`4 * width * height`).
    pub rgba_bytes: Vec<u8>,
    pub from_cache: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMuninSplatBundle {
    pub pano_id: u64,
    pub lat: f64,
    pub lon: f64,
    pub alt_wgs84_m: f64,
    /// Stop eye position in the requested anchor ENU frame (`[east, north, up]` meters).
    pub eye_enu: FfiEnuPoint,
    /// Decoded cubemap HEIC faces at the requested LOD.
    pub faces: Vec<FfiMuninDecodedFace>,
    /// Packed little-endian `f32` triples `[e, n, u]` in anchor ENU meters (`12 * point_count` bytes).
    pub points_enu_bytes: Vec<u8>,
    /// Packed RGB8 triples `[r, g, b]` (`3 * point_count` bytes).
    pub points_rgb_bytes: Vec<u8>,
    pub point_count: u32,
    /// Cleaned depth-discontinuity-filtered `MCP4` triangle mesh vertices in anchor ENU (`12 * mesh_vertex_count` bytes).
    pub mesh_positions_enu_bytes: Vec<u8>,
    /// Cleaned per-vertex outward normals in anchor ENU (`12 * mesh_vertex_count` bytes).
    pub mesh_normals_enu_bytes: Vec<u8>,
    /// Packed little-endian `u32` triangle indices (`12 * mesh_triangle_count` bytes).
    pub mesh_indices_bytes: Vec<u8>,
    pub mesh_vertex_count: u32,
    pub mesh_triangle_count: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMuninProjectiveMesh {
    pub pano_id: u64,
    pub lat: f64,
    pub lon: f64,
    pub alt_wgs84_m: f64,
    pub eye_enu: FfiEnuPoint,
    pub faces: Vec<FfiMuninDecodedFace>,
    pub positions_enu_bytes: Vec<u8>,
    pub normals_enu_bytes: Vec<u8>,
    pub indices_bytes: Vec<u8>,
    pub vertex_count: u32,
    pub triangle_count: u32,
}

fn map_munin_tile(t: munin::MuninTileData) -> FfiMuninTileData {
    FfiMuninTileData {
        z: t.z,
        x: t.x,
        y: t.y,
        stops: t
            .stops
            .into_iter()
            .map(|s| FfiMuninStop {
                imdata_id: s.imdata_id,
                build_id: s.build_id,
                timestamp_ms: s.timestamp_ms,
                captured_iso: s.captured_iso,
                tile_z: s.tile_z,
                tile_x: s.tile_x,
                tile_y: s.tile_y,
                lat: s.lat,
                lon: s.lon,
                heading_deg: s.heading_deg,
                pitch_deg: s.pitch_deg,
                roll_deg: s.roll_deg,
                enu_to_rig: s.enu_to_rig,
                min_lod: s.min_lod,
                max_lod: s.max_lod,
                faces: s
                    .faces
                    .into_iter()
                    .map(|f| FfiMuninFaceCalibration {
                        index: f.index,
                        fov_s_deg: f.fov_s_deg,
                        fov_h_deg: f.fov_h_deg,
                        cy_deg: f.cy_deg,
                        yaw_deg: f.yaw_deg,
                        pitch_deg: f.pitch_deg,
                        roll_deg: f.roll_deg,
                    })
                    .collect(),
                has_local_imagery: s.has_local_imagery,
            })
            .collect(),
    }
}

#[uniffi::export]
pub fn munin_latlon_to_tile(lat: f64, lon: f64, zoom: u32) -> FfiMuninTileCoord {
    let (x, y) = munin::latlon_to_tile(lat, lon, zoom);
    FfiMuninTileCoord { z: zoom, x, y }
}

#[uniffi::export]
pub fn munin_haversine_meters(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    munin::haversine_meters(lat1, lon1, lat2, lon2)
}

#[uniffi::export]
pub fn munin_bearing_degrees(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    munin::bearing_degrees(lat1, lon1, lat2, lon2)
}

#[derive(uniffi::Object)]
pub struct FfiLiveMuninClient {
    inner: munin::LiveMuninClient,
}

#[uniffi::export]
impl FfiLiveMuninClient {
    #[uniffi::constructor]
    pub fn new(archive_roots: Vec<String>) -> Result<Self, HoverFfiError> {
        let roots = archive_roots.into_iter().map(PathBuf::from).collect();
        let inner = munin::LiveMuninClient::new(roots)
            .map_err(|message| HoverFfiError::Init { message })?;
        Ok(Self { inner })
    }

    pub fn add_archive_root(&self, root: String) {
        self.inner.add_archive_root(PathBuf::from(root));
    }

    pub fn scan_archives(&self) -> Vec<FfiMuninTileData> {
        self.inner
            .scan_archives()
            .into_iter()
            .map(map_munin_tile)
            .collect()
    }

    pub fn load_tile(&self, z: u32, x: u32, y: u32) -> Result<FfiMuninTileData, HoverFfiError> {
        self.inner
            .load_tile(z, x, y)
            .map(map_munin_tile)
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    pub fn load_tile_at(&self, lat: f64, lon: f64) -> Result<FfiMuninTileData, HoverFfiError> {
        self.inner
            .load_tile_at(lat, lon)
            .map(map_munin_tile)
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    pub fn load_tiles_batch(&self, coords: Vec<FfiMuninTileCoord>) -> Vec<FfiMuninTileData> {
        let raw: Vec<(u32, u32, u32)> = coords.into_iter().map(|c| (c.z, c.x, c.y)).collect();
        self.inner
            .load_tiles_batch(&raw)
            .into_iter()
            .map(map_munin_tile)
            .collect()
    }

    pub fn fetch_pano_faces(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
        lod: u32,
    ) -> Result<Vec<FfiMuninDecodedFace>, HoverFfiError> {
        self.inner
            .fetch_pano_faces(imdata_id, build_id, tile_z, tile_x, tile_y, lod)
            .map(|faces| {
                faces
                    .into_iter()
                    .map(|f| FfiMuninDecodedFace {
                        face: f.face,
                        lod: f.lod,
                        width: f.width,
                        height: f.height,
                        rgba_bytes: f.rgba_bytes,
                        from_cache: f.from_cache,
                    })
                    .collect()
            })
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    pub fn fetch_pano_mesh_info(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
    ) -> Result<FfiMuninMeshInfo, HoverFfiError> {
        self.inner
            .fetch_pano_mesh_info(imdata_id, build_id, tile_z, tile_x, tile_y)
            .map(|m| FfiMuninMeshInfo {
                pano_id: m.pano_id,
                lat: m.lat,
                lon: m.lon,
                alt: m.alt,
                azimuth_curve: m.azimuth_curve,
            })
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    pub fn fetch_pano_mesh(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
    ) -> Result<FfiMuninMesh, HoverFfiError> {
        self.inner
            .fetch_pano_mesh(imdata_id, build_id, tile_z, tile_x, tile_y)
            .map(|m| {
                let (positions_enu, indices, vertex_face_ids) = m.flattened_enu();
                let vertex_count = (positions_enu.len() / 3) as u32;
                let triangle_count = (indices.len() / 3) as u32;
                FfiMuninMesh {
                    pano_id: m.pose.pano_id,
                    lat: m.pose.lat,
                    lon: m.pose.lon,
                    alt: m.pose.alt,
                    azimuth_curve: m.pose.azimuth_curve,
                    positions_enu,
                    indices,
                    vertex_face_ids,
                    vertex_count,
                    triangle_count,
                }
            })
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn export_pano_mesh(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
        lod: u32,
        faces: Vec<FfiMuninFaceCalibration>,
        out_dir: String,
    ) -> Result<String, HoverFfiError> {
        let cals: Vec<munin::FaceCalibration> = faces
            .into_iter()
            .map(|f| munin::FaceCalibration {
                index: f.index,
                fov_s_deg: f.fov_s_deg,
                fov_h_deg: f.fov_h_deg,
                cy_deg: f.cy_deg,
                yaw_deg: f.yaw_deg,
                pitch_deg: f.pitch_deg,
                roll_deg: f.roll_deg,
            })
            .collect();
        self.inner
            .export_pano_mesh_files(
                imdata_id,
                build_id,
                tile_z,
                tile_x,
                tile_y,
                lod,
                &cals,
                std::path::Path::new(&out_dir),
            )
            .map(|p| p.to_string_lossy().into_owned())
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    /// Fetch a Look Around stop's decoded cubemap faces AND colored 3D `MCP4` surface points
    /// aligned into `(anchor_lat, anchor_lon, anchor_alt_m)` ENU meters in one cached call.
    #[allow(clippy::too_many_arguments)]
    pub fn fetch_pano_splat_bundle(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
        lod: u32,
        calibrations: Vec<FfiMuninFaceCalibration>,
        anchor_lat: f64,
        anchor_lon: f64,
        anchor_alt_m: f64,
        max_dist_m: f32,
    ) -> Result<FfiMuninSplatBundle, HoverFfiError> {
        let mesh = self
            .inner
            .fetch_pano_mesh(imdata_id, build_id, tile_z, tile_x, tile_y)
            .map_err(|message| HoverFfiError::Runtime { message })?;
        let faces = self
            .inner
            .fetch_pano_faces(imdata_id, build_id, tile_z, tile_x, tile_y, lod)
            .map_err(|message| HoverFfiError::Runtime { message })?;

        let cals: Vec<munin::FaceCalibration> = calibrations
            .into_iter()
            .map(|f| munin::FaceCalibration {
                index: f.index,
                fov_s_deg: f.fov_s_deg,
                fov_h_deg: f.fov_h_deg,
                cy_deg: f.cy_deg,
                yaw_deg: f.yaw_deg,
                pitch_deg: f.pitch_deg,
                roll_deg: f.roll_deg,
            })
            .collect();
        let target_frame = flyover::EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
        let face_refs: Vec<(u32, u32, u32, &[u8])> = faces
            .iter()
            .map(|f| (f.face, f.width, f.height, f.rgba_bytes.as_slice()))
            .collect();
        let (pts, cols) =
            mesh.sample_surface_points_in_frame(&face_refs, &cals, &target_frame, max_dist_m);

        let eye = target_frame.lla_to_enu(mesh.pose.lat, mesh.pose.lon, mesh.pose.alt);
        let mut points_enu_bytes = Vec::with_capacity(pts.len() * 12);
        for p in &pts {
            points_enu_bytes.extend_from_slice(&p[0].to_le_bytes());
            points_enu_bytes.extend_from_slice(&p[1].to_le_bytes());
            points_enu_bytes.extend_from_slice(&p[2].to_le_bytes());
        }
        let mut points_rgb_bytes = Vec::with_capacity(cols.len() * 3);
        for c in &cols {
            points_rgb_bytes.extend_from_slice(c);
        }
        let (mesh_pos, mesh_norm, mesh_idx) =
            mesh.build_projective_mesh_in_frame(&target_frame, max_dist_m.max(58.0));
        let mut mesh_positions_enu_bytes = Vec::with_capacity(mesh_pos.len() * 12);
        for p in &mesh_pos {
            mesh_positions_enu_bytes.extend_from_slice(&p[0].to_le_bytes());
            mesh_positions_enu_bytes.extend_from_slice(&p[1].to_le_bytes());
            mesh_positions_enu_bytes.extend_from_slice(&p[2].to_le_bytes());
        }
        let mut mesh_normals_enu_bytes = Vec::with_capacity(mesh_norm.len() * 12);
        for n in &mesh_norm {
            mesh_normals_enu_bytes.extend_from_slice(&n[0].to_le_bytes());
            mesh_normals_enu_bytes.extend_from_slice(&n[1].to_le_bytes());
            mesh_normals_enu_bytes.extend_from_slice(&n[2].to_le_bytes());
        }
        let mut mesh_indices_bytes = Vec::with_capacity(mesh_idx.len() * 4);
        for &ix in &mesh_idx {
            mesh_indices_bytes.extend_from_slice(&ix.to_le_bytes());
        }

        let ffi_faces = faces
            .into_iter()
            .map(|f| FfiMuninDecodedFace {
                face: f.face,
                lod: f.lod,
                width: f.width,
                height: f.height,
                rgba_bytes: f.rgba_bytes,
                from_cache: f.from_cache,
            })
            .collect();

        Ok(FfiMuninSplatBundle {
            pano_id: mesh.pose.pano_id,
            lat: mesh.pose.lat,
            lon: mesh.pose.lon,
            alt_wgs84_m: mesh.pose.alt,
            eye_enu: FfiEnuPoint {
                east: eye[0],
                north: eye[1],
                up: eye[2],
            },
            faces: ffi_faces,
            points_enu_bytes,
            points_rgb_bytes,
            point_count: pts.len() as u32,
            mesh_positions_enu_bytes,
            mesh_normals_enu_bytes,
            mesh_indices_bytes,
            mesh_vertex_count: mesh_pos.len() as u32,
            mesh_triangle_count: (mesh_idx.len() / 3) as u32,
        })
    }

    /// Fetch a Look Around stop's cleaned depth-discontinuity-filtered 3D `MCP4` triangle mesh
    /// AND native HEIC cubemap faces aligned into `(anchor_lat, anchor_lon, anchor_alt_m)` ENU
    /// for instant 4K Multi-View Projective Texturing (Apple Maps Street-to-Sky mode).
    #[allow(clippy::too_many_arguments)]
    pub fn fetch_pano_projective_mesh(
        &self,
        imdata_id: u64,
        build_id: u64,
        tile_z: u32,
        tile_x: u32,
        tile_y: u32,
        lod: u32,
        anchor_lat: f64,
        anchor_lon: f64,
        anchor_alt_m: f64,
        max_dist_m: f32,
    ) -> Result<FfiMuninProjectiveMesh, HoverFfiError> {
        let mesh = self
            .inner
            .fetch_pano_mesh(imdata_id, build_id, tile_z, tile_x, tile_y)
            .map_err(|message| HoverFfiError::Runtime { message })?;
        let faces = self
            .inner
            .fetch_pano_faces(imdata_id, build_id, tile_z, tile_x, tile_y, lod)
            .map_err(|message| HoverFfiError::Runtime { message })?;

        let target_frame = flyover::EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
        let eye = target_frame.lla_to_enu(mesh.pose.lat, mesh.pose.lon, mesh.pose.alt);
        let (mesh_pos, mesh_norm, mesh_idx) =
            mesh.build_projective_mesh_in_frame(&target_frame, max_dist_m);

        let mut positions_enu_bytes = Vec::with_capacity(mesh_pos.len() * 12);
        for p in &mesh_pos {
            positions_enu_bytes.extend_from_slice(&p[0].to_le_bytes());
            positions_enu_bytes.extend_from_slice(&p[1].to_le_bytes());
            positions_enu_bytes.extend_from_slice(&p[2].to_le_bytes());
        }
        let mut normals_enu_bytes = Vec::with_capacity(mesh_norm.len() * 12);
        for n in &mesh_norm {
            normals_enu_bytes.extend_from_slice(&n[0].to_le_bytes());
            normals_enu_bytes.extend_from_slice(&n[1].to_le_bytes());
            normals_enu_bytes.extend_from_slice(&n[2].to_le_bytes());
        }
        let mut indices_bytes = Vec::with_capacity(mesh_idx.len() * 4);
        for &ix in &mesh_idx {
            indices_bytes.extend_from_slice(&ix.to_le_bytes());
        }

        let ffi_faces = faces
            .into_iter()
            .map(|f| FfiMuninDecodedFace {
                face: f.face,
                lod: f.lod,
                width: f.width,
                height: f.height,
                rgba_bytes: f.rgba_bytes,
                from_cache: f.from_cache,
            })
            .collect();

        Ok(FfiMuninProjectiveMesh {
            pano_id: mesh.pose.pano_id,
            lat: mesh.pose.lat,
            lon: mesh.pose.lon,
            alt_wgs84_m: mesh.pose.alt,
            eye_enu: FfiEnuPoint {
                east: eye[0],
                north: eye[1],
                up: eye[2],
            },
            faces: ffi_faces,
            positions_enu_bytes,
            normals_enu_bytes,
            indices_bytes,
            vertex_count: mesh_pos.len() as u32,
            triangle_count: (mesh_idx.len() / 3) as u32,
        })
    }
}

// ---------------------------------------------------------------------------
// Apple 3D Maps / Flyover (C3MM v2.1/v2.2 + C3M v3.7 Edgebreaker + HEIC)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFlyoverRegion {
    pub region_id: u32,
    pub version: u32,
    pub name: String,
    pub center_lat: f64,
    pub center_lon: f64,
    pub radius_m: f64,
    pub min_zoom: u32,
    pub max_zoom: u32,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiFlyoverTileKey {
    pub region_id: u32,
    pub version: u32,
    pub z: u32,
    pub x: u32,
    pub y: u32,
    pub h: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFlyoverDiscovery {
    pub region: Option<FfiFlyoverRegion>,
    pub tiles: Vec<FfiFlyoverTileKey>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFlyoverAtlas {
    pub index: u32,
    pub width: u32,
    pub height: u32,
    /// Top-down RGBA8 sRGB bytes (`4 * width * height`).
    pub rgba_bytes: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFlyoverSubmesh {
    pub material_index: u32,
    /// Packed little-endian `f32` triples `[east, north, up]` in meters.
    pub positions_enu_bytes: Vec<u8>,
    /// Packed little-endian `f32` triples `[nx, ny, nz]` unit normals.
    pub normals_enu_bytes: Vec<u8>,
    /// Packed little-endian `f32` pairs `[u, v_metal]` (top-left origin).
    pub uvs_metal_bytes: Vec<u8>,
    /// Packed little-endian `u32` triangle indices.
    pub indices_bytes: Vec<u8>,
    pub vertex_count: u32,
    pub triangle_count: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFlyoverTileMesh {
    pub key: FfiFlyoverTileKey,
    pub origin_lat: f64,
    pub origin_lon: f64,
    pub origin_alt_wgs84_m: f64,
    pub min_up_m: f32,
    pub max_up_m: f32,
    pub vertex_count: u32,
    pub triangle_count: u32,
    pub submeshes: Vec<FfiFlyoverSubmesh>,
    pub atlases: Vec<FfiFlyoverAtlas>,
}

fn u32_slice_to_le_bytes(slice: &[u32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(slice.len() * 4);
    for &v in slice {
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

impl From<flyover::FlyoverRegion> for FfiFlyoverRegion {
    fn from(r: flyover::FlyoverRegion) -> Self {
        Self {
            region_id: r.region_id,
            version: r.version,
            name: r.name,
            center_lat: r.center_lat,
            center_lon: r.center_lon,
            radius_m: r.radius_m,
            min_zoom: r.min_zoom,
            max_zoom: r.max_zoom,
        }
    }
}

impl From<flyover::FlyoverTileKey> for FfiFlyoverTileKey {
    fn from(k: flyover::FlyoverTileKey) -> Self {
        Self {
            region_id: k.region_id,
            version: k.version,
            z: k.z,
            x: k.x,
            y: k.y,
            h: k.h,
        }
    }
}

impl From<FfiFlyoverTileKey> for flyover::FlyoverTileKey {
    fn from(k: FfiFlyoverTileKey) -> Self {
        Self {
            region_id: k.region_id,
            version: k.version,
            z: k.z,
            x: k.x,
            y: k.y,
            h: k.h,
        }
    }
}

#[derive(uniffi::Object)]
pub struct FfiLiveFlyoverClient {
    inner: flyover::SyncFlyoverClient,
}

#[uniffi::export]
impl FfiLiveFlyoverClient {
    #[uniffi::constructor]
    pub fn new() -> Result<Self, HoverFfiError> {
        let inner = flyover::SyncFlyoverClient::new(None)
            .map_err(|message| HoverFfiError::Init { message })?;
        Ok(Self { inner })
    }

    pub fn list_regions(&self) -> Result<Vec<FfiFlyoverRegion>, HoverFfiError> {
        self.inner
            .list_regions()
            .map(|list| list.into_iter().map(Into::into).collect())
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    pub fn discover_tiles_around(
        &self,
        lat: f64,
        lon: f64,
        target_z: u32,
        radius_tiles: u32,
    ) -> Result<FfiFlyoverDiscovery, HoverFfiError> {
        self.inner
            .discover_tiles_around(lat, lon, target_z, radius_tiles)
            .map(|(region, tiles)| FfiFlyoverDiscovery {
                region: region.map(Into::into),
                tiles: tiles.into_iter().map(Into::into).collect(),
            })
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    pub fn discover_multilod_tiles_around(
        &self,
        lat: f64,
        lon: f64,
        max_z: u32,
        outer_radius_tiles: u32,
        core_radius_m: f64,
    ) -> Result<FfiFlyoverDiscovery, HoverFfiError> {
        self.inner
            .discover_multilod_tiles_around(lat, lon, max_z, outer_radius_tiles, core_radius_m)
            .map(|(region, tiles)| FfiFlyoverDiscovery {
                region: region.map(Into::into),
                tiles: tiles.into_iter().map(Into::into).collect(),
            })
            .map_err(|message| HoverFfiError::Runtime { message })
    }

    pub fn fetch_tiles_batch(
        &self,
        keys: Vec<FfiFlyoverTileKey>,
        anchor_lat: f64,
        anchor_lon: f64,
        anchor_alt_m: f64,
    ) -> Vec<FfiFlyoverTileMesh> {
        let raw_keys: Vec<flyover::FlyoverTileKey> = keys.into_iter().map(Into::into).collect();
        self.inner
            .fetch_tiles_batch_enu(&raw_keys, anchor_lat, anchor_lon, anchor_alt_m)
            .into_iter()
            .map(|t| FfiFlyoverTileMesh {
                key: t.key.into(),
                origin_lat: t.origin_lla.0,
                origin_lon: t.origin_lla.1,
                origin_alt_wgs84_m: t.origin_lla.2,
                min_up_m: t.min_up_m,
                max_up_m: t.max_up_m,
                vertex_count: t.vertex_count,
                triangle_count: t.triangle_count,
                submeshes: t
                    .submeshes
                    .into_iter()
                    .map(|s| {
                        let vertex_count = (s.positions_enu.len() / 3) as u32;
                        let triangle_count = (s.indices.len() / 3) as u32;
                        FfiFlyoverSubmesh {
                            material_index: s.material_index,
                            positions_enu_bytes: f32_slice_to_le_bytes(&s.positions_enu),
                            normals_enu_bytes: f32_slice_to_le_bytes(&s.normals_enu),
                            uvs_metal_bytes: f32_slice_to_le_bytes(&s.uvs_metal),
                            indices_bytes: u32_slice_to_le_bytes(&s.indices),
                            vertex_count,
                            triangle_count,
                        }
                    })
                    .collect(),
                atlases: t
                    .atlases
                    .into_iter()
                    .map(|(index, width, height, rgba_bytes)| FfiFlyoverAtlas {
                        index,
                        width,
                        height,
                        rgba_bytes,
                    })
                    .collect(),
            })
            .collect()
    }

    pub fn export_scene_files(
        &self,
        keys: Vec<FfiFlyoverTileKey>,
        anchor_lat: f64,
        anchor_lon: f64,
        anchor_alt_m: f64,
        out_dir: String,
        stem: String,
    ) -> Result<String, HoverFfiError> {
        let raw_keys: Vec<flyover::FlyoverTileKey> = keys.into_iter().map(Into::into).collect();
        self.inner
            .export_scene_files(
                &raw_keys,
                anchor_lat,
                anchor_lon,
                anchor_alt_m,
                std::path::Path::new(&out_dir),
                &stem,
            )
            .map(|p| p.to_string_lossy().into_owned())
            .map_err(|message| HoverFfiError::Runtime { message })
    }
}

// ---------------------------------------------------------------------------
// Unified WGS84 <-> ENU & 6-DoF RANSAC PnP Camera Localization
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiEnuPoint {
    pub east: f32,
    pub north: f32,
    pub up: f32,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiLlaPoint {
    pub lat: f64,
    pub lon: f64,
    pub alt_wgs84_m: f64,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiCorrespondence2D3D {
    pub pixel_x: f64,
    pub pixel_y: f64,
    pub world_east: f64,
    pub world_north: f64,
    pub world_up: f64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSolvedCameraPose {
    pub eye_east: f64,
    pub eye_north: f64,
    pub eye_up: f64,
    pub forward_east: f64,
    pub forward_north: f64,
    pub forward_up: f64,
    pub right_east: f64,
    pub right_north: f64,
    pub right_up: f64,
    pub up_east: f64,
    pub up_north: f64,
    pub up_up: f64,
    pub lat: f64,
    pub lon: f64,
    pub alt_wgs84_m: f64,
    pub yaw_deg: f64,
    pub pitch_deg: f64,
    pub roll_deg: f64,
    pub fov_y_deg: f64,
    pub focal_px: f64,
    pub inlier_count: u32,
    pub total_correspondences: u32,
    pub reproj_rmse_px: f64,
    pub inlier_indices: Vec<u32>,
}

#[uniffi::export]
pub fn flyover_lla_to_enu(
    anchor_lat: f64,
    anchor_lon: f64,
    anchor_alt_m: f64,
    lat: f64,
    lon: f64,
    alt_m: f64,
) -> FfiEnuPoint {
    let frame = flyover::EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
    let p = frame.lla_to_enu(lat, lon, alt_m);
    FfiEnuPoint {
        east: p[0],
        north: p[1],
        up: p[2],
    }
}

#[uniffi::export]
pub fn flyover_enu_to_lla(
    anchor_lat: f64,
    anchor_lon: f64,
    anchor_alt_m: f64,
    east: f64,
    north: f64,
    up: f64,
) -> FfiLlaPoint {
    let frame = flyover::EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
    let (lat, lon, alt_wgs84_m) = frame.enu_to_lla([east, north, up]);
    FfiLlaPoint {
        lat,
        lon,
        alt_wgs84_m,
    }
}

#[allow(clippy::too_many_arguments)]
#[uniffi::export]
pub fn flyover_solve_camera_pose_pnp(
    correspondences: Vec<FfiCorrespondence2D3D>,
    anchor_lat: f64,
    anchor_lon: f64,
    anchor_alt_m: f64,
    image_width: f64,
    image_height: f64,
    fov_y_deg_hint: Option<f64>,
    refine_focal: bool,
    inlier_thresh_px: f64,
) -> Result<FfiSolvedCameraPose, HoverFfiError> {
    let frame = flyover::EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
    let corrs: Vec<pnp::Correspondence2D3D> = correspondences
        .into_iter()
        .map(|c| pnp::Correspondence2D3D {
            pixel_x: c.pixel_x,
            pixel_y: c.pixel_y,
            world_enu: [c.world_east, c.world_north, c.world_up],
        })
        .collect();
    let solved = pnp::solve_camera_pose_pnp(
        &corrs,
        &frame,
        pnp::PnpOptions {
            image_width,
            image_height,
            fov_y_deg_hint,
            refine_focal,
            inlier_thresh_px: inlier_thresh_px.max(1.0),
            max_ransac_iters: 1500,
        },
    )
    .map_err(|message| HoverFfiError::Runtime { message })?;

    Ok(FfiSolvedCameraPose {
        eye_east: solved.eye_enu[0],
        eye_north: solved.eye_enu[1],
        eye_up: solved.eye_enu[2],
        forward_east: solved.forward_enu[0],
        forward_north: solved.forward_enu[1],
        forward_up: solved.forward_enu[2],
        right_east: solved.right_enu[0],
        right_north: solved.right_enu[1],
        right_up: solved.right_enu[2],
        up_east: solved.up_enu[0],
        up_north: solved.up_enu[1],
        up_up: solved.up_enu[2],
        lat: solved.lat,
        lon: solved.lon,
        alt_wgs84_m: solved.alt_wgs84_m,
        yaw_deg: solved.yaw_deg,
        pitch_deg: solved.pitch_deg,
        roll_deg: solved.roll_deg,
        fov_y_deg: solved.fov_y_deg,
        focal_px: solved.focal_px,
        inlier_count: solved.inlier_count as u32,
        total_correspondences: solved.total_correspondences as u32,
        reproj_rmse_px: solved.reproj_rmse_px,
        inlier_indices: solved.inlier_indices.into_iter().map(|i| i as u32).collect(),
    })
}

#[allow(clippy::too_many_arguments)]
#[uniffi::export]
pub fn flyover_match_and_solve_pnp(
    query_rgba: Vec<u8>,
    query_width: u32,
    query_height: u32,
    render_rgba: Vec<u8>,
    render_world_xyz_bytes: Vec<u8>,
    render_width: u32,
    render_height: u32,
    anchor_lat: f64,
    anchor_lon: f64,
    anchor_alt_m: f64,
    fov_y_deg_hint: Option<f64>,
    refine_focal: bool,
    inlier_thresh_px: f64,
) -> Result<FfiSolvedCameraPose, HoverFfiError> {
    let world_xyz_f32: Vec<f32> = render_world_xyz_bytes
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&b| f32::from_le_bytes(b))
        .collect();
    let frame = flyover::EnuFrame::from_lla(anchor_lat, anchor_lon, anchor_alt_m);
    let solved = pnp::match_and_solve_pnp(
        &query_rgba,
        query_width as usize,
        query_height as usize,
        &render_rgba,
        &world_xyz_f32,
        render_width as usize,
        render_height as usize,
        &frame,
        pnp::PnpOptions {
            image_width: query_width as f64,
            image_height: query_height as f64,
            fov_y_deg_hint,
            refine_focal,
            inlier_thresh_px: inlier_thresh_px.max(1.5),
            max_ransac_iters: 1500,
        },
    )
    .map_err(|message| HoverFfiError::Runtime { message })?;

    Ok(FfiSolvedCameraPose {
        eye_east: solved.eye_enu[0],
        eye_north: solved.eye_enu[1],
        eye_up: solved.eye_enu[2],
        forward_east: solved.forward_enu[0],
        forward_north: solved.forward_enu[1],
        forward_up: solved.forward_enu[2],
        right_east: solved.right_enu[0],
        right_north: solved.right_enu[1],
        right_up: solved.right_enu[2],
        up_east: solved.up_enu[0],
        up_north: solved.up_enu[1],
        up_up: solved.up_enu[2],
        lat: solved.lat,
        lon: solved.lon,
        alt_wgs84_m: solved.alt_wgs84_m,
        yaw_deg: solved.yaw_deg,
        pitch_deg: solved.pitch_deg,
        roll_deg: solved.roll_deg,
        fov_y_deg: solved.fov_y_deg,
        focal_px: solved.focal_px,
        inlier_count: solved.inlier_count as u32,
        total_correspondences: solved.total_correspondences as u32,
        reproj_rmse_px: solved.reproj_rmse_px,
        inlier_indices: solved.inlier_indices.into_iter().map(|i| i as u32).collect(),
    })
}

// ---------------------------------------------------------------------------
// Sparse Volumetric TSDF Street Mesh Fusion (Multi-Stop MCP4 + Free-Space Carving)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTsdfStopInput {
    pub eye_enu: FfiEnuPoint,
    /// Packed little-endian `f32` triples `[e, n, u]` in anchor ENU meters.
    pub positions_enu_bytes: Vec<u8>,
    /// Packed little-endian `u32` triangle indices `[i0, i1, i2]`.
    pub indices_bytes: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFusedStreetMesh {
    /// Packed little-endian `f32` triples `[e, n, u]` in anchor ENU meters.
    pub positions_enu_bytes: Vec<u8>,
    /// Packed little-endian `f32` unit outward normals `[nx, ny, nz]`.
    pub normals_enu_bytes: Vec<u8>,
    /// Packed little-endian `u32` triangle indices `[i0, i1, i2]`.
    pub indices_bytes: Vec<u8>,
    pub vertex_count: u32,
    pub triangle_count: u32,
    pub active_bricks: u32,
}

fn le_bytes_to_f32_vec(bytes: &[u8]) -> Vec<f32> {
    bytes
        .chunks_exact(4)
        .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect()
}

fn le_bytes_to_u32_vec(bytes: &[u8]) -> Vec<u32> {
    bytes
        .chunks_exact(4)
        .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect()
}

#[uniffi::export]
pub fn fuse_street_stops_tsdf(
    stops: Vec<FfiTsdfStopInput>,
    voxel_size: f32,
    max_range_m: f32,
) -> FfiFusedStreetMesh {
    let inputs: Vec<tsdf_fusion::TsdfStopInput> = stops
        .into_iter()
        .map(|s| tsdf_fusion::TsdfStopInput {
            eye_enu: [s.eye_enu.east, s.eye_enu.north, s.eye_enu.up],
            positions_enu: le_bytes_to_f32_vec(&s.positions_enu_bytes),
            indices: le_bytes_to_u32_vec(&s.indices_bytes),
        })
        .collect();
    let vs = voxel_size.clamp(0.10, 0.45);
    let cfg = tsdf_fusion::TsdfFusionConfig {
        voxel_size: vs,
        trunc_dist: vs * 3.5,
        max_range_m: max_range_m.clamp(12.0, 55.0),
        ..Default::default()
    };
    let out = tsdf_fusion::fuse_street_stops_tsdf(&inputs, cfg);
    FfiFusedStreetMesh {
        positions_enu_bytes: f32_slice_to_le_bytes(&out.positions_enu),
        normals_enu_bytes: f32_slice_to_le_bytes(&out.normals_enu),
        indices_bytes: u32_slice_to_le_bytes(&out.indices),
        vertex_count: out.vertex_count,
        triangle_count: out.triangle_count,
        active_bricks: out.active_bricks,
    }
}
