//! Stateful async live weather tile client with LRU tile caching and global z=1 backdrop.

use crate::globe::{WeatherRegion, WeatherTileId, live_tile_cells, live_tile_zoom};
use crate::weather_endpoint::{
    MAX_REQUEST_CONCURRENCY, WeatherMapEndpoint, fetch_signed_tile, snap_hour_iso,
    snap_ten_minute_iso,
};
use crate::weather_scale::{GlobeLayer, PrecipitationMode};
use crate::weather_tile::{
    AssembledBackdrop, AssembledTileField, assemble_global_backdrop, assemble_live_field,
};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const TILE_CACHE_LIFETIME: Duration = Duration::from_secs(10 * 60);
const TILE_CACHE_LIMIT: usize = 384;
const BACKDROP_ZOOM: i32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum ProductKey {
    Temperature,
    Wind,
    PrecipitationRadar,
    PrecipitationForecast,
}

impl ProductKey {
    fn from_layer(layer: GlobeLayer, mode: PrecipitationMode) -> Option<Self> {
        match layer {
            GlobeLayer::Daylight => None,
            GlobeLayer::Temperature => Some(Self::Temperature),
            GlobeLayer::Wind => Some(Self::Wind),
            GlobeLayer::Precipitation => Some(match mode {
                PrecipitationMode::OneHour => Self::PrecipitationRadar,
                PrecipitationMode::TwelveHour => Self::PrecipitationForecast,
            }),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct TileCacheKey {
    product: ProductKey,
    cell: WeatherTileId,
    stamp: Option<String>,
}

struct BackdropEntry {
    backdrop: AssembledBackdrop,
    tiles: HashMap<WeatherTileId, Vec<u8>>,
    stamp: Option<String>,
    fetched: Instant,
}

#[derive(Default)]
struct CacheState {
    tiles: HashMap<TileCacheKey, (Vec<u8>, Instant)>,
    backdrops: HashMap<ProductKey, BackdropEntry>,
}

pub struct LiveWeatherClient {
    runtime: tokio::runtime::Runtime,
    http: reqwest::Client,
    cache: Mutex<CacheState>,
}

impl LiveWeatherClient {
    pub fn new() -> Result<Self, String> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|e| format!("tokio runtime init failed: {e}"))?;
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(20))
            .build()
            .map_err(|e| format!("reqwest client init failed: {e}"))?;
        Ok(Self {
            runtime,
            http,
            cache: Mutex::new(CacheState::default()),
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn fetch_live_field(
        &self,
        layer: GlobeLayer,
        mode: PrecipitationMode,
        region: WeatherRegion,
        city_lat: f64,
        city_lon: f64,
        country_code: &str,
        now_unix: f64,
        day_bounds_unix: Option<(f64, f64)>,
    ) -> Option<AssembledTileField> {
        let product = ProductKey::from_layer(layer, mode)?;
        let radar = product == ProductKey::PrecipitationRadar;
        let now_i64 = now_unix.floor() as i64;
        let (tile_time, stamp) = match product {
            ProductKey::PrecipitationRadar => {
                let floored = now_i64.div_euclid(600) * 600;
                (floored, Some(snap_ten_minute_iso(floored)))
            }
            ProductKey::PrecipitationForecast => {
                let floored = now_i64.div_euclid(3600) * 3600;
                (floored, Some(snap_hour_iso(floored)))
            }
            ProductKey::Temperature | ProductKey::Wind => (now_i64, None),
        };

        let zoom = live_tile_zoom(region, layer, radar);
        let cells = live_tile_cells(region, zoom);
        if cells.is_empty() {
            return None;
        }

        let (cached_backdrop, cached_backdrop_tiles) = {
            let guard = self.cache.lock().ok()?;
            match guard.backdrops.get(&product) {
                Some(entry)
                    if entry.fetched.elapsed() < TILE_CACHE_LIFETIME && entry.stamp == stamp =>
                {
                    (Some(entry.backdrop.clone()), Some(entry.tiles.clone()))
                }
                _ => (None, None),
            }
        };

        let global_cells = if cached_backdrop.is_none() {
            live_tile_cells(WeatherRegion::global(), BACKDROP_ZOOM)
        } else {
            Vec::new()
        };

        let mut wanted = Vec::with_capacity(cells.len() + global_cells.len());
        wanted.extend_from_slice(&cells);
        wanted.extend_from_slice(&global_cells);

        let all_fetched =
            self.fetch_tiles(&wanted, product, tile_time, stamp.as_deref(), country_code, now_i64);

        let (backdrop, backdrop_tiles) = if let (Some(b), Some(bt)) =
            (cached_backdrop, cached_backdrop_tiles)
        {
            (Some(b), Some(bt))
        } else {
            let mut z1_tiles = HashMap::new();
            for cell in &global_cells {
                if let Some(data) = all_fetched.get(cell) {
                    z1_tiles.insert(*cell, data.clone());
                }
            }
            if let Some(b) = assemble_global_backdrop(layer, radar, BACKDROP_ZOOM, &z1_tiles) {
                if let Ok(mut guard) = self.cache.lock() {
                    guard.backdrops.insert(
                        product,
                        BackdropEntry {
                            backdrop: b.clone(),
                            tiles: z1_tiles.clone(),
                            stamp: stamp.clone(),
                            fetched: Instant::now(),
                        },
                    );
                }
                (Some(b), Some(z1_tiles))
            } else {
                (None, None)
            }
        };

        let mut region_tiles = HashMap::new();
        for cell in &cells {
            if let Some(data) = all_fetched.get(cell) {
                region_tiles.insert(*cell, data.clone());
            }
        }
        if region_tiles.is_empty() && backdrop.is_none() {
            return None;
        }

        assemble_live_field(
            layer,
            region,
            city_lat,
            city_lon,
            zoom,
            &region_tiles,
            radar,
            backdrop_tiles.as_ref(),
            BACKDROP_ZOOM,
            backdrop,
            now_unix,
            day_bounds_unix,
            None,
        )
    }

    fn fetch_tiles(
        &self,
        cells: &[WeatherTileId],
        product: ProductKey,
        tile_time: i64,
        stamp: Option<&str>,
        country_code: &str,
        now_i64: i64,
    ) -> HashMap<WeatherTileId, Vec<u8>> {
        let mut result = HashMap::new();
        let mut missing = Vec::new();
        let mut seen = HashSet::new();

        if let Ok(mut guard) = self.cache.lock() {
            guard
                .tiles
                .retain(|_, (_, fetched)| fetched.elapsed() < TILE_CACHE_LIFETIME);
            for &cell in cells {
                if !seen.insert(cell) {
                    continue;
                }
                let key = TileCacheKey {
                    product,
                    cell,
                    stamp: stamp.map(ToOwned::to_owned),
                };
                if let Some((data, _)) = guard.tiles.get(&key) {
                    result.insert(cell, data.clone());
                } else {
                    missing.push(cell);
                }
            }
        }

        if !missing.is_empty() {
            let downloaded = self.runtime.block_on(async {
                let sem = Arc::new(tokio::sync::Semaphore::new(MAX_REQUEST_CONCURRENCY));
                let mut join_set = tokio::task::JoinSet::new();
                for cell in missing {
                    let permit = sem.clone().acquire_owned().await.ok();
                    let client = self.http.clone();
                    let cc = country_code.to_string();
                    let endpoint = match product {
                        ProductKey::Temperature => WeatherMapEndpoint::Temperature {
                            x: cell.x,
                            y: cell.y,
                            zoom: cell.zoom,
                        },
                        ProductKey::PrecipitationForecast => {
                            WeatherMapEndpoint::PrecipitationForecast {
                                x: cell.x,
                                y: cell.y,
                                zoom: cell.zoom,
                                start_unix: tile_time,
                            }
                        }
                        ProductKey::PrecipitationRadar => WeatherMapEndpoint::PrecipitationRadar {
                            x: cell.x,
                            y: cell.y,
                            zoom: cell.zoom,
                            frame_unix: tile_time,
                        },
                        ProductKey::Wind => WeatherMapEndpoint::Wind {
                            x: cell.x,
                            y: cell.y,
                            zoom: cell.zoom,
                        },
                    };
                    join_set.spawn(async move {
                        let _permit = permit;
                        let data = fetch_signed_tile(&client, &endpoint, &cc, now_i64).await;
                        (cell, data)
                    });
                }
                let mut out = HashMap::new();
                while let Some(res) = join_set.join_next().await {
                    if let Ok((cell, Some(data))) = res {
                        out.insert(cell, data);
                    }
                }
                out
            });

            if let Ok(mut guard) = self.cache.lock() {
                let now = Instant::now();
                for (cell, data) in downloaded {
                    result.insert(cell, data.clone());
                    guard.tiles.insert(
                        TileCacheKey {
                            product,
                            cell,
                            stamp: stamp.map(ToOwned::to_owned),
                        },
                        (data, now),
                    );
                }
                if guard.tiles.len() > TILE_CACHE_LIMIT {
                    let overflow = guard.tiles.len() - TILE_CACHE_LIMIT;
                    let mut oldest: Vec<(TileCacheKey, Instant)> = guard
                        .tiles
                        .iter()
                        .map(|(k, (_, t))| (k.clone(), *t))
                        .collect();
                    oldest.sort_by_key(|(_, t)| *t);
                    for (k, _) in oldest.into_iter().take(overflow) {
                        guard.tiles.remove(&k);
                    }
                }
            }
        }
        result
    }
}
