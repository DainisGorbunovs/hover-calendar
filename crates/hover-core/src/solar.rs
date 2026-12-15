//! U.S. Naval Observatory approximate solar coordinates and civil-day sunrise/sunset solver.

/// Apparent upper limb at the horizon, including standard atmospheric refraction (degrees).
pub const SUNRISE_ELEVATION_DEG: f64 = -50.0 / 60.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SolarPosition {
    pub latitude: f64,
    pub longitude: f64,
}

impl SolarPosition {
    /// Compute the subsolar point for a Unix timestamp (seconds since 1970-01-01T00:00:00Z).
    pub fn at_unix(unix_secs: f64) -> Self {
        let radians = std::f64::consts::PI / 180.0;
        let julian_date = unix_secs / 86_400.0 + 2_440_587.5;
        let days = julian_date - 2_451_545.0;
        let anomaly = (357.529 + 0.98560028 * days) * radians;
        let ecliptic_longitude = (280.459
            + 0.98564736 * days
            + 1.915 * anomaly.sin()
            + 0.020 * (2.0 * anomaly).sin())
            * radians;
        let obliquity = (23.439 - 0.00000036 * days) * radians;
        let right_ascension = (obliquity.cos() * ecliptic_longitude.sin())
            .atan2(ecliptic_longitude.cos());
        let latitude = (obliquity.sin() * ecliptic_longitude.sin()).asin() / radians;

        let midnight = (julian_date - 0.5).floor() + 0.5;
        let hours = (julian_date - midnight) * 24.0;
        let centuries = days / 36_525.0;
        let sidereal_hours = 6.697375
            + 0.065709824279 * (midnight - 2_451_545.0)
            + 1.0027379 * hours
            + 0.0854103 * centuries
            + 0.0000258 * centuries * centuries;
        let hour_angle = right_ascension - sidereal_hours * 15.0 * radians;
        let longitude = hour_angle.sin().atan2(hour_angle.cos()) / radians;

        Self {
            latitude,
            longitude,
        }
    }

    /// Solar elevation angle in degrees at the given observer coordinates.
    pub fn elevation(&self, observer_lat: f64, observer_lon: f64) -> f64 {
        let radians = std::f64::consts::PI / 180.0;
        let obs_lat = observer_lat * radians;
        let dec = self.latitude * radians;
        let lon_diff = (observer_lon - self.longitude) * radians;
        let sin_el = obs_lat.sin() * dec.sin() + obs_lat.cos() * dec.cos() * lon_diff.cos();
        sin_el.clamp(-1.0, 1.0).asin() / radians
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DaylightInterval {
    pub start_unix: f64,
    pub end_unix: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SolarDay {
    pub interval_start_unix: f64,
    pub interval_end_unix: f64,
    pub sunrise_unix: Option<f64>,
    pub sunset_unix: Option<f64>,
    pub daylight: Vec<DaylightInterval>,
}

impl SolarDay {
    /// Search a civil day `[interval_start_unix, interval_end_unix]` in 30-minute steps,
    /// refining each horizon crossing by bisection to within one second.
    pub fn compute(
        interval_start_unix: f64,
        interval_end_unix: f64,
        latitude: f64,
        longitude: f64,
    ) -> Self {
        let is_sun_up = |instant: f64| -> bool {
            SolarPosition::at_unix(instant).elevation(latitude, longitude) >= SUNRISE_ELEVATION_DEG
        };

        let mut previous = interval_start_unix;
        let mut sun_up = is_sun_up(previous);
        let mut daylight_start = if sun_up { Some(previous) } else { None };
        let mut rise = None;
        let mut set = None;
        let mut periods = Vec::new();

        while previous < interval_end_unix {
            let next = interval_end_unix.min(previous + 30.0 * 60.0);
            let next_sun_up = is_sun_up(next);
            if sun_up != next_sun_up {
                let mut lower = previous;
                let mut upper = next;
                while upper - lower > 1.0 {
                    let middle = lower + (upper - lower) / 2.0;
                    if is_sun_up(middle) == sun_up {
                        lower = middle;
                    } else {
                        upper = middle;
                    }
                }
                if next_sun_up {
                    if rise.is_none() {
                        rise = Some(upper);
                    }
                    daylight_start = Some(upper);
                } else {
                    if set.is_none() {
                        set = Some(upper);
                    }
                    if let Some(start) = daylight_start.take() {
                        periods.push(DaylightInterval {
                            start_unix: start,
                            end_unix: upper,
                        });
                    }
                }
            }
            previous = next;
            sun_up = next_sun_up;
        }
        if let Some(start) = daylight_start {
            periods.push(DaylightInterval {
                start_unix: start,
                end_unix: interval_end_unix,
            });
        }

        Self {
            interval_start_unix,
            interval_end_unix,
            sunrise_unix: rise,
            sunset_unix: set,
            daylight: periods,
        }
    }

    pub fn fraction(&self, unix_secs: f64) -> f64 {
        let duration = self.interval_end_unix - self.interval_start_unix;
        if duration <= 0.0 {
            return 0.0;
        }
        ((unix_secs - self.interval_start_unix) / duration).clamp(0.0, 1.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn equinox_noon_subsolar_near_equator_and_prime_meridian() {
        // 2026-03-20T12:00:00Z ≈ spring equinox noon UTC
        let pos = SolarPosition::at_unix(1_774_008_000.0);
        assert!(pos.latitude.abs() < 1.0, "lat={}", pos.latitude);
        assert!(pos.longitude.abs() < 5.0, "lon={}", pos.longitude);
    }

    #[test]
    fn london_june_solstice_has_long_daylight() {
        // 2026-06-21 00:00..24:00 UTC
        let start = 1_782_000_000.0;
        let day = SolarDay::compute(start, start + 86_400.0, 51.5074, -0.1278);
        let rise = day.sunrise_unix.expect("sunrise");
        let set = day.sunset_unix.expect("sunset");
        let daylight_hours = (set - rise) / 3600.0;
        assert!(
            (16.2..=17.0).contains(&daylight_hours),
            "expected ~16.6h daylight in London, got {daylight_hours:.2}h"
        );
        assert_eq!(day.daylight.len(), 1);
    }
}
