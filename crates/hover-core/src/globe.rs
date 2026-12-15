//! Globe camera math, great-circle flight trajectories, weather viewport regions, and Web Mercator tile coordinates.

use crate::solar::SolarPosition;
use crate::weather_scale::GlobeLayer;

pub const CAMERA_MIN_ZOOM: f64 = 0.78;
pub const CAMERA_MAX_ZOOM: f64 = 1024.0;
pub const CAMERA_OVERVIEW_ZOOM: f64 = 2.60;
pub const CAMERA_CITY_ZOOM: f64 = 4.50;
pub const WEATHER_REGION_SIDE: usize = 5;
pub const WEATHER_MAP_ZOOM: f64 = 20.0;
pub const MAX_MERCATOR_LAT: f64 = 85.05113;

/// Exact Apple MapKit `MKMapRect.world.width` (`2^28`).
pub const MK_WORLD_SIZE: f64 = 268_435_456.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point2D {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Size2D {
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GlobeCamera {
    pub latitude: f64,
    pub longitude: f64,
    pub zoom: f64,
}

impl GlobeCamera {
    pub fn overview(sun: SolarPosition, home: Option<(f64, f64)>) -> Self {
        if let Some((lat, lon)) = home {
            Self {
                latitude: lat.clamp(-82.0, 82.0),
                longitude: lon,
                zoom: CAMERA_OVERVIEW_ZOOM,
            }
        } else {
            Self {
                latitude: 19.0,
                longitude: sun.longitude - 68.0,
                zoom: CAMERA_OVERVIEW_ZOOM,
            }
        }
    }

    pub fn focused(&self, latitude: f64, longitude: f64) -> Self {
        self.nearest_equivalent(Self {
            latitude,
            longitude,
            zoom: CAMERA_CITY_ZOOM,
        })
    }

    pub fn nearest_equivalent(&self, mut destination: Self) -> Self {
        let delta = (destination.longitude - self.longitude) * std::f64::consts::PI / 180.0;
        destination.longitude =
            self.longitude + delta.sin().atan2(delta.cos()) * 180.0 / std::f64::consts::PI;
        destination
    }

    pub fn interpolated(&self, destination: Self, progress: f64) -> Self {
        Self {
            latitude: self.latitude + (destination.latitude - self.latitude) * progress,
            longitude: self.longitude + (destination.longitude - self.longitude) * progress,
            zoom: self.zoom + (destination.zoom - self.zoom) * progress,
        }
    }

    pub fn orbit(&self, horizontal: f64, vertical: f64) -> Self {
        let sensitivity = 0.72 / self.zoom;
        let cos_lat = self.latitude.to_radians().cos().max(0.35);
        Self {
            latitude: (self.latitude + vertical * sensitivity).clamp(-82.0, 82.0),
            longitude: self.longitude - horizontal * sensitivity / cos_lat,
            zoom: self.zoom,
        }
    }

    pub fn radius(size: Size2D, zoom: f64) -> f64 {
        size.width.min(size.height) * 0.46 * zoom
    }

    pub fn magnified(
        &self,
        factor: f64,
        point: Option<Point2D>,
        size: Size2D,
        elastic: bool,
        maximum_zoom: f64,
    ) -> Self {
        let requested = self.zoom * factor;
        let bounded = requested.clamp(CAMERA_MIN_ZOOM, maximum_zoom);
        let overflow = requested - bounded;
        let elastic_cap = 0.14 * bounded;
        let target = bounded
            + if elastic {
                elastic_cap * overflow / (elastic_cap + overflow.abs())
            } else {
                0.0
            };
        let centered = Self {
            latitude: self.latitude,
            longitude: self.longitude,
            zoom: target,
        };
        let Some(point) = point else {
            return centered;
        };
        if size.width <= 0.0 || size.height <= 0.0 {
            return centered;
        }

        let radius = Self::radius(size, self.zoom);
        let target_radius = Self::radius(size, target);
        let offset_x = point.x - size.width / 2.0;
        let offset_y = size.height / 2.0 - point.y;
        let x = offset_x / radius;
        let y = offset_y / radius;
        let target_x = offset_x / target_radius;
        let target_y = offset_y / target_radius;
        if x * x + y * y >= 0.99 || target_x * target_x + target_y * target_y >= 0.99 {
            return centered;
        }

        let radians = std::f64::consts::PI / 180.0;
        let tilt = self.latitude * radians;
        let depth = (1.0 - x * x - y * y).sqrt();
        let meridian = tilt.cos() * depth - tilt.sin() * y;
        let north = tilt.sin() * depth + tilt.cos() * y;
        let horizontal = meridian.hypot(x);
        if horizontal <= target_x.abs() {
            return centered;
        }

        let principal = (target_x / horizontal).asin();
        let other = if principal >= 0.0 {
            std::f64::consts::PI - principal
        } else {
            -std::f64::consts::PI - principal
        };
        let original = x.atan2(meridian);
        let relative = if (principal - original).cos() >= (other - original).cos() {
            principal
        } else {
            other
        };
        let target_depth = (1.0 - target_x * target_x - target_y * target_y).sqrt();
        let target_tilt = north.atan2(horizontal * relative.cos()) - target_y.atan2(target_depth);
        let degrees = target_tilt / radians;
        if !(-82.0..=82.0).contains(&degrees) {
            return centered;
        }

        Self {
            latitude: degrees,
            longitude: self.longitude + (original - relative) / radians,
            zoom: target,
        }
    }

    pub fn project(&self, degrees_lat: f64, meridian_lon: f64, size: Size2D) -> Option<Point2D> {
        let radians = std::f64::consts::PI / 180.0;
        let latitude = degrees_lat * radians;
        let central_latitude = self.latitude * radians;
        let longitude = (meridian_lon - self.longitude) * radians;

        let along_meridian = latitude.cos() * longitude.cos();
        let depth = central_latitude.sin() * latitude.sin()
            + central_latitude.cos() * along_meridian;
        if depth <= 0.07 {
            return None;
        }

        let east = latitude.cos() * longitude.sin();
        let north = central_latitude.cos() * latitude.sin()
            - central_latitude.sin() * along_meridian;
        let radius = Self::radius(size, self.zoom);
        let px = size.width / 2.0 + radius * east;
        let py = size.height / 2.0 - radius * north;
        if px >= 3.0 && px <= size.width - 3.0 && py >= 3.0 && py <= size.height - 3.0 {
            Some(Point2D { x: px, y: py })
        } else {
            None
        }
    }

    /// Exact inverse of `project`: maps a point inside the viewport onto `(latitude, longitude)` degrees.
    pub fn unproject(&self, point: Point2D, size: Size2D) -> Option<(f64, f64)> {
        if size.width <= 0.0 || size.height <= 0.0 {
            return None;
        }
        let radius = Self::radius(size, self.zoom);
        if radius <= 1.0 {
            return None;
        }
        let dx = (point.x - size.width * 0.5) / radius;
        let dy = (size.height * 0.5 - point.y) / radius;
        let r2 = dx * dx + dy * dy;
        if r2 >= 0.998 {
            return None;
        }
        let depth = (1.0 - r2).sqrt();
        let lat0 = self.latitude.to_radians();
        let lon0 = self.longitude.to_radians();
        let front = [lat0.cos() * lon0.cos(), lat0.cos() * lon0.sin(), lat0.sin()];
        let east = [-lon0.sin(), lon0.cos(), 0.0];
        let north = [-lat0.sin() * lon0.cos(), -lat0.sin() * lon0.sin(), lat0.cos()];

        let nx = front[0] * depth + east[0] * dx + north[0] * dy;
        let ny = front[1] * depth + east[1] * dx + north[1] * dy;
        let nz = front[2] * depth + east[2] * dx + north[2] * dy;
        let lat = nz.clamp(-1.0, 1.0).asin().to_degrees();
        let lon = ny.atan2(nx).to_degrees();
        Some((lat, lon))
    }
}

#[derive(Debug, Clone, Copy)]
pub struct GlobeFlight {
    pub duration: f64,
    departure: GlobeCamera,
    arrival: GlobeCamera,
    start_dir: [f64; 3],
    end_dir: [f64; 3],
    angle: f64,
    pullback: f64,
}

impl GlobeFlight {
    pub fn new(departure: GlobeCamera, arrival: GlobeCamera) -> Self {
        let arrival_norm = departure.nearest_equivalent(arrival);
        let start_dir = Self::direction(departure);
        let end_dir = Self::direction(arrival);
        let dot = (start_dir[0] * end_dir[0]
            + start_dir[1] * end_dir[1]
            + start_dir[2] * end_dir[2])
            .clamp(-1.0, 1.0);
        let angle = dot.acos();
        let duration = 0.44 + 0.45 * angle / std::f64::consts::PI;

        let turn = ((angle * 180.0 / std::f64::consts::PI - 25.0) / 120.0).clamp(0.0, 1.0);
        let closer_endpoint = departure.zoom.min(arrival_norm.zoom);
        let pullback =
            CAMERA_MIN_ZOOM.max(closer_endpoint - turn * (closer_endpoint - 0.90).max(0.0));

        Self {
            duration,
            departure,
            arrival: arrival_norm,
            start_dir,
            end_dir,
            angle,
            pullback,
        }
    }

    pub fn frame(&self, elapsed: f64) -> GlobeCamera {
        let t = (elapsed / self.duration).clamp(0.0, 1.0);
        if t <= 0.0 {
            return self.departure;
        }
        if t >= 1.0 {
            return self.arrival;
        }

        let fraction = t * t * t * (t * (6.0 * t - 15.0) + 10.0);
        let mut camera = self.departure.interpolated(self.arrival, fraction);
        let separation = self.angle.sin();
        if separation > 0.0001 {
            let a = ((1.0 - fraction) * self.angle).sin() / separation;
            let b = (fraction * self.angle).sin() / separation;
            let dx = self.start_dir[0] * a + self.end_dir[0] * b;
            let dy = self.start_dir[1] * a + self.end_dir[1] * b;
            let dz = self.start_dir[2] * a + self.end_dir[2] * b;
            let lat = dz.clamp(-1.0, 1.0).asin() * 180.0 / std::f64::consts::PI;
            camera.latitude = lat.clamp(-82.0, 82.0);
            camera.longitude = dy.atan2(dx) * 180.0 / std::f64::consts::PI;
            camera = self.departure.nearest_equivalent(camera);
        }

        if self.pullback < self.departure.zoom.min(self.arrival.zoom) {
            let midpoint = 0.44;
            if t <= midpoint {
                camera.zoom = Self::ease(self.departure.zoom, self.pullback, t / midpoint);
            } else {
                camera.zoom =
                    Self::ease(self.pullback, self.arrival.zoom, (t - midpoint) / (1.0 - midpoint));
            }
        }
        camera
    }

    fn ease(start: f64, end: f64, t: f64) -> f64 {
        start + (end - start) * t * t * (3.0 - 2.0 * t)
    }

    fn direction(camera: GlobeCamera) -> [f64; 3] {
        let lat = camera.latitude * std::f64::consts::PI / 180.0;
        let lon = camera.longitude * std::f64::consts::PI / 180.0;
        [lat.cos() * lon.cos(), lat.cos() * lon.sin(), lat.sin()]
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct WeatherRegion {
    pub latitude: f64,
    pub longitude: f64,
    pub latitude_span: f64,
    pub longitude_span: f64,
}

impl WeatherRegion {
    pub fn global() -> Self {
        Self {
            latitude: 0.0,
            longitude: 0.0,
            latitude_span: 180.0,
            longitude_span: 360.0,
        }
    }

    pub fn around_city(lat: f64, lon: f64) -> Self {
        let latitude = ((lat * 4.0).round() / 4.0).clamp(-84.0, 84.0);
        let longitude = (lon * 4.0).round() / 4.0;
        let latitude_span = 10.1;
        let longitude_span =
            (1.25 * latitude_span / (latitude * std::f64::consts::PI / 180.0).cos().max(0.15))
                .min(64.0);
        Self {
            latitude,
            longitude,
            latitude_span,
            longitude_span,
        }
    }

    pub fn from_camera(camera: GlobeCamera) -> Self {
        let rad_to_deg = 180.0 / std::f64::consts::PI;
        let vertical = (0.55 / (0.46 * camera.zoom)).min(1.0).asin() * rad_to_deg;
        let corner = (0.79 / (0.46 * camera.zoom)).min(1.0).asin() * rad_to_deg;
        let polar_weight = (((camera.latitude / 15.0).round() * 15.0).abs() / 60.0).min(1.0);
        let raw = (2.0 * (vertical + (corner - vertical) * polar_weight) * 1.15).max(4.0);
        let span = 180.0_f64.min(2.0_f64.powf((2.0 * raw.log2()).ceil() / 2.0));
        let step = span / 8.0;
        let latitude = ((camera.latitude / step).round() * step)
            .clamp(-90.0 + span / 2.0, 90.0 - span / 2.0);
        let lon_snapped = (camera.longitude / step).round() * step;
        let lon_rad = lon_snapped * std::f64::consts::PI / 180.0;
        let longitude = lon_rad.sin().atan2(lon_rad.cos()) * rad_to_deg;

        let north = latitude + span / 2.0;
        let poleward = north.abs().max((north - span).abs());
        let longitude_span = if span >= 179.9 || poleward >= 84.0 {
            360.0
        } else {
            let radius = (span * 0.65).min(89.0) * std::f64::consts::PI / 180.0;
            let ratio = radius.sin()
                / (latitude.abs() * std::f64::consts::PI / 180.0)
                    .cos()
                    .max(1e-6);
            if ratio >= 0.99 {
                360.0
            } else {
                (2.0 * ratio.asin() * rad_to_deg + span / 8.0).min(360.0)
            }
        };

        Self {
            latitude,
            longitude,
            latitude_span: span,
            longitude_span,
        }
    }

    pub fn north(&self) -> f64 {
        self.latitude + self.latitude_span / 2.0
    }

    pub fn west(&self) -> f64 {
        self.longitude - self.longitude_span / 2.0
    }

    pub fn zoom(&self) -> i32 {
        let span = self.longitude_span.max(self.latitude_span);
        if span <= 0.0 || span >= 360.0 {
            return 0;
        }
        ((360.0 / span).log2().floor() as i32).clamp(0, 15)
    }

    pub fn coordinate(&self, row: usize, column: usize) -> (f64, f64) {
        let denom = (WEATHER_REGION_SIDE - 1) as f64;
        let lat = self.north() - (row as f64) * self.latitude_span / denom;
        let lon = self.west() + (column as f64) * self.longitude_span / denom;
        let norm_lon = if lon >= 180.0 {
            lon - 360.0
        } else if lon < -180.0 {
            lon + 360.0
        } else {
            lon
        };
        (lat, norm_lon)
    }
}

/// Convert longitude (`-180..180`) to normalized Web Mercator X (`0..1`).
pub fn lon_to_mercator_norm_x(lon: f64) -> f64 {
    (lon + 180.0) / 360.0
}

/// Convert latitude (`-85.05113..85.05113`) to normalized Web Mercator Y (`0..1`, north = 0).
pub fn lat_to_mercator_norm_y(lat: f64) -> f64 {
    let clamped = lat.clamp(-MAX_MERCATOR_LAT, MAX_MERCATOR_LAT);
    let rad = clamped * std::f64::consts::PI / 180.0;
    0.5 - ((std::f64::consts::FRAC_PI_4 + rad / 2.0).tan().ln()) / (2.0 * std::f64::consts::PI)
}

/// Convert normalized Web Mercator Y (`0..1`) back to latitude in degrees.
pub fn mercator_norm_y_to_lat(norm_y: f64) -> f64 {
    let n = std::f64::consts::PI * (1.0 - 2.0 * norm_y);
    n.sinh().atan() * 180.0 / std::f64::consts::PI
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct WeatherTileId {
    pub x: i32,
    pub y: i32,
    pub zoom: i32,
}

impl WeatherTileId {
    pub fn from_norm_mercator(norm_x: f64, norm_y: f64, zoom: i32) -> Self {
        let count = 1_i32 << zoom;
        let count_f = count as f64;
        let col = (norm_x * count_f).floor() as i32;
        let row = (norm_y * count_f).floor() as i32;
        Self {
            x: col.rem_euclid(count),
            y: row.clamp(0, count - 1),
            zoom,
        }
    }

    pub fn from_lat_lon(lat: f64, lon: f64, zoom: i32) -> Self {
        Self::from_norm_mercator(lon_to_mercator_norm_x(lon), lat_to_mercator_norm_y(lat), zoom)
    }

    pub fn overlaps(&self, other: Self) -> bool {
        let (fine, coarse) = if self.zoom >= other.zoom {
            (*self, other)
        } else {
            (other, *self)
        };
        let shift = fine.zoom - coarse.zoom;
        (fine.x >> shift) == coarse.x && (fine.y >> shift) == coarse.y
    }
}

/// Web Mercator slippy cells covering `region` at `zoom`, wrapping across the antimeridian.
pub fn live_tile_cells(region: WeatherRegion, zoom: i32) -> Vec<WeatherTileId> {
    let tile_count = 1_i32 << zoom;
    let tile_count_f = tile_count as f64;

    let north_lat = region.north().clamp(-MAX_MERCATOR_LAT, MAX_MERCATOR_LAT);
    let south_lat = (region.north() - region.latitude_span).clamp(-MAX_MERCATOR_LAT, MAX_MERCATOR_LAT);
    let north_y = lat_to_mercator_norm_y(north_lat);
    let south_y = lat_to_mercator_norm_y(south_lat);

    let top = ((north_y * tile_count_f).floor() as i32).clamp(0, tile_count - 1);
    let bottom = ((south_y * tile_count_f).floor() as i32).clamp(top, tile_count - 1);

    let min_x = lon_to_mercator_norm_x(region.west());
    let span_x = region.longitude_span / 360.0;
    let start = (min_x * tile_count_f).floor() as i32;
    let end = ((min_x + span_x) * tile_count_f).ceil() as i32;
    let columns = (end - start).clamp(1, tile_count);

    let mut cells = Vec::with_capacity(((bottom - top + 1) * columns) as usize);
    for row in top..=bottom {
        for offset in 0..columns {
            let x = (start + offset).rem_euclid(tile_count);
            cells.push(WeatherTileId { x, y: row, zoom });
        }
    }
    cells
}

/// Choose the sharpest slippy zoom for `region` within the tile budget.
pub fn live_tile_zoom(region: WeatherRegion, layer: GlobeLayer, radar: bool) -> i32 {
    if layer == GlobeLayer::Precipitation && !radar {
        return (region.zoom() + 1).min(6);
    }
    let max_zoom = if radar { 7 } else { 6 };
    let budget = if radar { 26 } else { 16 };
    let mut best = 1;
    for candidate in 1..=max_zoom {
        if live_tile_cells(region, candidate).len() <= budget {
            best = candidate;
        } else {
            break;
        }
    }
    best
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn antimeridian_cells_wrap_cleanly() {
        let region = WeatherRegion::from_camera(GlobeCamera {
            latitude: 20.0,
            longitude: 175.0,
            zoom: 5.0,
        });
        let cells = live_tile_cells(region, 3);
        let xs: std::collections::HashSet<i32> = cells.iter().map(|c| c.x).collect();
        assert!(xs.contains(&7));
        assert!(xs.contains(&0));
    }

    #[test]
    fn polar_and_high_latitude_region_covers_entire_viewport() {
        let viewport = Size2D {
            width: 270.0,
            height: 221.0,
        };
        for cam_lat in [-82.0, -70.0, -45.0, 0.0, 51.5, 70.0, 82.0] {
            for cam_zoom in [0.78, 1.02, 1.6, 2.5, 3.5, 6.0, 10.0, 14.0] {
                let camera = GlobeCamera {
                    latitude: cam_lat,
                    longitude: -40.0,
                    zoom: cam_zoom,
                };
                let region = WeatherRegion::from_camera(camera);
                let lat = camera.latitude * std::f64::consts::PI / 180.0;
                let lon = camera.longitude * std::f64::consts::PI / 180.0;
                let front = [lat.cos() * lon.cos(), lat.cos() * lon.sin(), lat.sin()];
                let east = [-lon.sin(), lon.cos(), 0.0];
                let north = [-lat.sin() * lon.cos(), -lat.sin() * lon.sin(), lat.cos()];
                let diameter = 2.0 * GlobeCamera::radius(viewport, camera.zoom);
                let vx = viewport.width / diameter;
                let vy = viewport.height / diameter;

                for ix in 0..=10 {
                    for iy in 0..=10 {
                        let sx = -1.0 + 2.0 * (ix as f64) / 10.0;
                        let sy = -1.0 + 2.0 * (iy as f64) / 10.0;
                        let dx = sx * vx;
                        let dy = sy * vy;
                        let d2 = dx * dx + dy * dy;
                        if d2 >= 0.999 {
                            continue;
                        }
                        let depth = (1.0 - d2).max(0.0001).sqrt();
                        let nx = front[0] * depth + east[0] * dx + north[0] * dy;
                        let ny = front[1] * depth + east[1] * dx + north[1] * dy;
                        let nz = front[2] * depth + east[2] * dx + north[2] * dy;
                        let norm = (nx * nx + ny * ny + nz * nz).sqrt();
                        let p_lat = (nz / norm).clamp(-1.0, 1.0).asin() * 180.0 / std::f64::consts::PI;
                        let p_lon = (ny / norm).atan2(nx / norm) * 180.0 / std::f64::consts::PI;
                        let offset = (p_lon - region.west()).rem_euclid(360.0);
                        let u = offset / region.longitude_span;
                        let v = (region.north() - p_lat) / region.latitude_span;
                        assert!(
                            (0.0..=1.0).contains(&u) && (0.0..=1.0).contains(&v),
                            "uncovered cam=({cam_lat},{cam_zoom}) uv=({u},{v})"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn project_and_unproject_roundtrip() {
        let cam = GlobeCamera {
            latitude: 51.5074,
            longitude: -0.1278,
            zoom: 4.5,
        };
        let size = Size2D {
            width: 270.0,
            height: 221.0,
        };
        for &(lat, lon) in &[(51.5074, -0.1278), (48.8566, 2.3522), (52.52, 13.405)] {
            let pt = cam.project(lat, lon, size).expect("visible point");
            let (ulat, ulon) = cam.unproject(pt, size).expect("unprojected");
            assert!((ulat - lat).abs() < 1e-6, "lat {ulat} != {lat}");
            assert!((ulon - lon).abs() < 1e-6, "lon {ulon} != {lon}");
        }
    }
}
