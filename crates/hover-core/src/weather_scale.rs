//! Apple Weather colour ramps and layer value encoding/decoding.

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum GlobeLayer {
    Daylight = 0,
    Temperature = 1,
    Precipitation = 2,
    Wind = 3,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PrecipitationMode {
    OneHour = 0,
    TwelveHour = 1,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ColorStop {
    pub value: f64,
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RgbaColor {
    pub r: f64,
    pub g: f64,
    pub b: f64,
    pub a: f64,
}

/// Degrees Celsius. Apple's "C" temperature scale, 14 stops over -40.0…55.0 °C.
pub const TEMPERATURE_STOPS: &[ColorStop] = &[
    ColorStop { value: -40.0, r: 48, g: 0, b: 77, a: 255 },
    ColorStop { value: -23.33, r: 88, g: 86, b: 214, a: 255 },
    ColorStop { value: -20.0, r: 62, g: 97, b: 226, a: 255 },
    ColorStop { value: -12.22, r: 0, g: 122, b: 255, a: 255 },
    ColorStop { value: -1.11, r: 90, g: 200, b: 250, a: 255 },
    ColorStop { value: 0.0, r: 91, g: 201, b: 246, a: 255 },
    ColorStop { value: 10.0, r: 102, g: 212, b: 207, a: 255 },
    ColorStop { value: 20.0, r: 240, g: 205, b: 21, a: 255 },
    ColorStop { value: 21.11, r: 255, g: 204, b: 0, a: 255 },
    ColorStop { value: 26.67, r: 255, g: 149, b: 0, a: 255 },
    ColorStop { value: 30.0, r: 255, g: 95, b: 29, a: 255 },
    ColorStop { value: 32.22, r: 255, g: 59, b: 48, a: 255 },
    ColorStop { value: 54.44, r: 119, g: 7, b: 0, a: 255 },
    ColorStop { value: 55.0, r: 119, g: 7, b: 0, a: 255 },
];

/// Millimetres per hour. Apple's precipitation forecast scale, 8 stops over 0.01…205.0 mm/h.
pub const PRECIPITATION_STOPS: &[ColorStop] = &[
    ColorStop { value: 0.01, r: 50, g: 173, b: 235, a: 0 },
    ColorStop { value: 0.15, r: 50, g: 173, b: 235, a: 20 },
    ColorStop { value: 0.32, r: 50, g: 173, b: 235, a: 140 },
    ColorStop { value: 0.47, r: 23, g: 145, b: 246, a: 180 },
    ColorStop { value: 0.6, r: 0, g: 122, b: 255, a: 255 },
    ColorStop { value: 1.65, r: 175, g: 82, b: 222, a: 255 },
    ColorStop { value: 8.0, r: 255, g: 255, b: 0, a: 255 },
    ColorStop { value: 205.0, r: 255, g: 255, b: 255, a: 255 },
];

/// dBZ reflectivity. Apple's precipitation radar scale, 8 stops over 5.0…55.0 dBZ.
pub const PRECIPITATION_RADAR_STOPS: &[ColorStop] = &[
    ColorStop { value: 5.0, r: 90, g: 200, b: 250, a: 0 },
    ColorStop { value: 5.1, r: 90, g: 200, b: 250, a: 25 },
    ColorStop { value: 11.0, r: 90, g: 200, b: 250, a: 122 },
    ColorStop { value: 16.0, r: 90, g: 200, b: 250, a: 255 },
    ColorStop { value: 22.0, r: 0, g: 122, b: 255, a: 200 },
    ColorStop { value: 27.0, r: 175, g: 82, b: 222, a: 220 },
    ColorStop { value: 50.0, r: 255, g: 255, b: 0, a: 255 },
    ColorStop { value: 55.0, r: 255, g: 255, b: 255, a: 255 },
];

/// Kilometres per hour. Apple's wind scale (Beaufort thresholds in m/s × 3.6, up to 252 km/h).
pub const WIND_STOPS: &[ColorStop] = &[
    ColorStop { value: 0.0, r: 0, g: 120, b: 189, a: 255 },
    ColorStop { value: 1.08, r: 0, g: 120, b: 189, a: 255 },
    ColorStop { value: 5.4, r: 0, g: 120, b: 189, a: 255 },
    ColorStop { value: 12.24, r: 0, g: 124, b: 193, a: 255 },
    ColorStop { value: 19.8, r: 0, g: 126, b: 195, a: 255 },
    ColorStop { value: 28.8, r: 0, g: 128, b: 197, a: 255 },
    ColorStop { value: 38.88, r: 0, g: 131, b: 200, a: 255 },
    ColorStop { value: 50.04, r: 0, g: 137, b: 205, a: 255 },
    ColorStop { value: 61.92, r: 0, g: 138, b: 206, a: 255 },
    ColorStop { value: 74.88, r: 0, g: 140, b: 208, a: 255 },
    ColorStop { value: 88.2, r: 0, g: 142, b: 210, a: 255 },
    ColorStop { value: 102.6, r: 0, g: 149, b: 217, a: 255 },
    ColorStop { value: 117.0, r: 0, g: 157, b: 224, a: 255 },
    ColorStop { value: 252.0, r: 0, g: 157, b: 224, a: 255 },
];

impl GlobeLayer {
    pub fn color_stops(self) -> Option<&'static [ColorStop]> {
        match self {
            Self::Daylight => None,
            Self::Temperature => Some(TEMPERATURE_STOPS),
            Self::Precipitation => Some(PRECIPITATION_STOPS),
            Self::Wind => Some(WIND_STOPS),
        }
    }

    pub fn overlay_opacity(self) -> f64 {
        match self {
            Self::Daylight => 0.0,
            Self::Temperature => 0.48,
            Self::Wind => 0.36,
            Self::Precipitation => 0.66,
        }
    }

    pub fn domain(self) -> (f64, f64) {
        let Some(stops) = self.color_stops() else {
            return (0.0, 1.0);
        };
        let first = stops.first().map(|s| s.value).unwrap_or(0.0);
        let last = stops.last().map(|s| s.value).unwrap_or(1.0);
        if first >= last {
            return (0.0, 1.0);
        }
        match self {
            Self::Temperature => (first, last),
            Self::Precipitation | Self::Wind => (0.0, last),
            Self::Daylight => (0.0, 1.0),
        }
    }

    pub fn encode(self, reading: f64) -> f64 {
        let (lo, hi) = self.domain();
        let span = hi - lo;
        if span <= 0.0 {
            return 0.0;
        }
        match self {
            Self::Precipitation => reading.max(0.0).ln_1p() / hi.ln_1p(),
            _ => ((reading - lo) / span).clamp(0.0, 1.0),
        }
    }

    pub fn value_at(self, position: f64) -> f64 {
        let (lo, hi) = self.domain();
        match self {
            Self::Precipitation => (position * hi.ln_1p()).exp_m1(),
            _ => lo + position * (hi - lo),
        }
    }
}

pub fn sample_color(stops: &[ColorStop], value: f64) -> RgbaColor {
    let (Some(first), Some(last)) = (stops.first(), stops.last()) else {
        return RgbaColor { r: 0.0, g: 0.0, b: 0.0, a: 0.0 };
    };
    let channels = |s: &ColorStop| RgbaColor {
        r: s.r as f64 / 255.0,
        g: s.g as f64 / 255.0,
        b: s.b as f64 / 255.0,
        a: s.a as f64 / 255.0,
    };
    if value <= first.value {
        return channels(first);
    }
    if value >= last.value {
        return channels(last);
    }
    for window in stops.windows(2) {
        let (lower, upper) = (&window[0], &window[1]);
        if value <= upper.value {
            let span = upper.value - lower.value;
            let progress = if span > 0.0 { (value - lower.value) / span } else { 0.0 };
            let start = channels(lower);
            let end = channels(upper);
            return RgbaColor {
                r: start.r + (end.r - start.r) * progress,
                g: start.g + (end.g - start.g) * progress,
                b: start.b + (end.b - start.b) * progress,
                a: start.a + (end.a - start.a) * progress,
            };
        }
    }
    channels(last)
}

/// Build the 256×5 RGBA8 colour ramp lookup texture matching `GlobeMetalRenderer.makeColorRamps`.
pub fn build_color_ramp_texture_rgba8(width: usize) -> Vec<u8> {
    let rows = 5; // 0=daylight(blank), 1=temp, 2=precip, 3=wind, 4=radar
    let mut pixels = vec![0u8; width * rows * 4];
    for row in 1..rows {
        let (layer, stops) = match row {
            1 => (Some(GlobeLayer::Temperature), TEMPERATURE_STOPS),
            2 => (Some(GlobeLayer::Precipitation), PRECIPITATION_STOPS),
            3 => (Some(GlobeLayer::Wind), WIND_STOPS),
            _ => (None, PRECIPITATION_RADAR_STOPS),
        };
        for col in 0..width {
            let pos = col as f64 / (width - 1) as f64;
            let val = match layer {
                Some(l) => l.value_at(pos),
                None => 5.0 + 50.0 * pos,
            };
            let c = sample_color(stops, val);
            let off = (row * width + col) * 4;
            pixels[off] = (c.r * 255.0).round() as u8;
            pixels[off + 1] = (c.g * 255.0).round() as u8;
            pixels[off + 2] = (c.b * 255.0).round() as u8;
            pixels[off + 3] = (c.a * 255.0).round() as u8;
        }
    }
    pixels
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_decode_roundtrip() {
        for layer in [GlobeLayer::Temperature, GlobeLayer::Precipitation, GlobeLayer::Wind] {
            let sample = match layer {
                GlobeLayer::Temperature => 18.5,
                GlobeLayer::Precipitation => 8.0,
                GlobeLayer::Wind => 42.0,
                GlobeLayer::Daylight => 0.0,
            };
            let pos = layer.encode(sample);
            let back = layer.value_at(pos);
            assert!((back - sample).abs() < 1e-6, "{layer:?}: {back} != {sample}");
        }
    }
}
