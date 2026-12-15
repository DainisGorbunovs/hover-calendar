//! Native Rust parser for Apple Weather's cached MapOverlays colour-scale metadata
//! (replaces tools/extract-weather-color-scales.py).

use anyhow::{Result, bail};
use std::collections::BTreeSet;
use std::path::PathBuf;

#[derive(Debug, Clone)]
struct ParsedStop {
    label: Option<String>,
    color: String,
    value: f64,
}

#[derive(Debug, Clone)]
struct ParsedScale {
    id: Option<String>,
    unit: Option<String>,
    name: Option<String>,
    min: Option<f64>,
    max: Option<f64>,
    declared: Option<u64>,
    stops: Vec<ParsedStop>,
}

struct Archive<'a> {
    data: &'a [u8],
}

impl<'a> Archive<'a> {
    fn u64_at(&self, off: usize) -> Option<u64> {
        let bytes: [u8; 8] = self.data.get(off..off + 8)?.try_into().ok()?;
        Some(u64::from_le_bytes(bytes))
    }

    fn f64_at(&self, off: usize) -> Option<f64> {
        let bytes: [u8; 8] = self.data.get(off..off + 8)?.try_into().ok()?;
        Some(f64::from_le_bytes(bytes))
    }

    fn string_at(&self, off: usize) -> Option<(String, usize)> {
        let n = self.u64_at(off)? as usize;
        if n > 256 {
            return None;
        }
        let raw = self.data.get(off + 8..off + 8 + n)?;
        if !raw.iter().all(|&c| (32..127).contains(&c)) {
            return None;
        }
        Some((std::str::from_utf8(raw).ok()?.to_string(), off + 8 + n))
    }

    fn string_ending_at(&self, end: usize) -> Option<(String, usize)> {
        for len in 0..64 {
            let start = end.checked_sub(8 + len)?;
            if let Some((s, next)) = self.string_at(start)
                && next == end
            {
                return Some((s, start));
            }
        }
        None
    }

    fn is_hex_color(s: &str) -> bool {
        let b = s.as_bytes();
        b.len() == 9 && b[0] == b'#' && b[1..].iter().all(|c| c.is_ascii_hexdigit())
    }

    fn stop_at(&self, off: usize) -> Option<(ParsedStop, usize)> {
        let tag = *self.data.get(off)?;
        let (label, cur) = match tag {
            0 => (None, off + 1),
            1 => {
                let (s, next) = self.string_at(off + 1)?;
                (Some(s), next)
            }
            _ => return None,
        };
        let (color, cur) = self.string_at(cur)?;
        if !Self::is_hex_color(&color) {
            return None;
        }
        let value = (self.f64_at(cur)? * 10_000.0).round() / 10_000.0;
        Some((ParsedStop { label, color, value }, cur + 8))
    }

    fn stop_runs(&self) -> Vec<(usize, Vec<ParsedStop>)> {
        let mut starts = BTreeSet::new();
        let needle_prefix: [u8; 9] = [9, 0, 0, 0, 0, 0, 0, 0, b'#'];
        for i in 0..self.data.len().saturating_sub(17) {
            if self.data[i..i + 9] == needle_prefix
                && self.data[i + 9..i + 17].iter().all(|c| c.is_ascii_hexdigit())
            {
                let mut candidates = Vec::with_capacity(48);
                if let Some(s) = i.checked_sub(1) {
                    candidates.push(s);
                }
                for n in 1..48 {
                    if let Some(s) = i.checked_sub(9 + n) {
                        candidates.push(s);
                    }
                }
                for start in candidates {
                    if self.stop_at(start).is_some() {
                        starts.insert(start);
                        break;
                    }
                }
            }
        }

        let mut runs = Vec::new();
        let mut current = Vec::new();
        let mut first = 0usize;
        let mut cursor: Option<usize> = None;
        for start in starts {
            let Some((stop, end)) = self.stop_at(start) else {
                continue;
            };
            if let Some(c) = cursor
                && start != c
                && !current.is_empty()
            {
                runs.push((first, std::mem::take(&mut current)));
            }
            if current.is_empty() {
                first = start;
            }
            current.push(stop);
            cursor = Some(end);
        }
        if !current.is_empty() {
            runs.push((first, current));
        }
        runs
    }

    fn scale(&self, first_stop: usize, stops: Vec<ParsedStop>) -> ParsedScale {
        let mut cur = first_stop;
        let mut declared = None;
        if cur >= 9 && self.data[cur - 9] == 1 {
            declared = self.u64_at(cur - 8);
            cur -= 9;
        }
        let mut max = None;
        if cur >= 8 {
            max = self.f64_at(cur - 8).map(|v| (v * 10_000.0).round() / 10_000.0);
            cur -= 8;
        }
        let mut min = None;
        if cur >= 9 && self.data[cur - 9] == 1 {
            min = self.f64_at(cur - 8).map(|v| (v * 10_000.0).round() / 10_000.0);
            cur -= 9;
        }
        let mut names = Vec::new();
        for _ in 0..3 {
            let Some((s, next)) = self.string_ending_at(cur) else {
                break;
            };
            names.insert(0, s);
            cur = next;
        }
        let tail = if names.len() >= 3 {
            &names[names.len() - 3..]
        } else {
            &names[..]
        };
        ParsedScale {
            id: tail.first().cloned(),
            unit: tail.get(1).cloned(),
            name: tail.get(2).cloned(),
            min,
            max,
            declared,
            stops,
        }
    }
}

pub fn run(list_only: bool) -> Result<()> {
    let cache_dir: PathBuf = dirs::home_dir()
        .ok_or_else(|| anyhow::anyhow!("cannot locate home directory"))?
        .join("Library/Containers/com.apple.weather/Data/Library/Caches/MapOverlays");
    let mut candidates: Vec<PathBuf> = std::fs::read_dir(&cache_dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.ends_with("-metadata"))
        })
        .collect();
    candidates.sort();
    let Some(path) = candidates.first() else {
        bail!(
            "No cached overlay metadata under {}. Open Weather.app and show the map once.",
            cache_dir.display()
        );
    };

    let data = std::fs::read(path)?;
    let archive = Archive { data: &data };
    let scales: Vec<ParsedScale> = archive
        .stop_runs()
        .into_iter()
        .map(|(off, stops)| archive.scale(off, stops))
        .collect();
    println!("Read {} colour scales from {}", scales.len(), path.display());

    for s in &scales {
        let labels: Vec<&str> = s
            .stops
            .iter()
            .filter_map(|t| t.label.as_deref())
            .take(4)
            .collect();
        println!(
            "  id={:?} unit={:?} name={:?} range=({:?}, {:?}) stops={} (declared={:?}) labels={:?}",
            s.id,
            s.unit,
            s.name,
            s.min,
            s.max,
            s.stops.len(),
            s.declared,
            labels
        );
    }

    if !list_only {
        println!("\nParsed stops (paste into crates/hover-core/src/weather_scale.rs if changed):");
        for s in &scales {
            let is_temp = s.name.as_deref() == Some("Temperature") && s.id.as_deref() == Some("C");
            let has_lh = s.stops.iter().any(|t| t.label.as_deref() == Some("Light"))
                && s.stops.iter().any(|t| t.label.as_deref() == Some("Heavy"));
            if is_temp || has_lh {
                println!("// {:?} ({:?}, {} stops)", s.name, s.id, s.stops.len());
                for stop in &s.stops {
                    let hex = stop.color.trim_start_matches('#');
                    let r = u8::from_str_radix(&hex[0..2], 16)?;
                    let g = u8::from_str_radix(&hex[2..4], 16)?;
                    let b = u8::from_str_radix(&hex[4..6], 16)?;
                    let a = u8::from_str_radix(&hex[6..8], 16)?;
                    println!(
                        "ColorStop {{ value: {:?}, r: {r}, g: {g}, b: {b}, a: {a} }},",
                        stop.value
                    );
                }
            }
        }
    }
    Ok(())
}
