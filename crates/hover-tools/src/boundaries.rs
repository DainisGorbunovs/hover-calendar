//! Native Rust Natural Earth 1:50m boundary simplifier (replaces tools/make-weather-boundaries.py).

use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::path::PathBuf;
use std::time::Duration;

fn simplify(points: &[[f64; 2]], tolerance: f64) -> Vec<[f64; 2]> {
    if points.len() <= 2 {
        return points
            .iter()
            .map(|p| [(p[0] * 1000.0).round() / 1000.0, (p[1] * 1000.0).round() / 1000.0])
            .collect();
    }
    let mut keep = BTreeSet::new();
    keep.insert(0usize);
    keep.insert(points.len() - 1);
    let mut pending = vec![(0usize, points.len() - 1)];

    while let Some((start, end)) = pending.pop() {
        let [x, y] = points[start];
        let dx = points[end][0] - x;
        let dy = points[end][1] - y;
        let len_sq = dx * dx + dy * dy;
        let mut best = tolerance;
        let mut best_idx = None;
        for (i, pt) in points.iter().enumerate().take(end).skip(start + 1) {
            let px = pt[0] - x;
            let py = pt[1] - y;
            let t = if len_sq > 0.0 {
                ((px * dx + py * dy) / len_sq).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let dist = (px - t * dx).hypot(py - t * dy);
            if dist > best {
                best = dist;
                best_idx = Some(i);
            }
        }
        if let Some(idx) = best_idx {
            keep.insert(idx);
            pending.push((start, idx));
            pending.push((idx, end));
        }
    }

    keep.into_iter()
        .map(|i| {
            [
                (points[i][0] * 1000.0).round() / 1000.0,
                (points[i][1] * 1000.0).round() / 1000.0,
            ]
        })
        .collect()
}

fn parse_coords(val: &Value) -> Vec<[f64; 2]> {
    val.as_array()
        .into_iter()
        .flatten()
        .filter_map(|p| {
            let arr = p.as_array()?;
            Some([arr.first()?.as_f64()?, arr.get(1)?.as_f64()?])
        })
        .collect()
}

async fn load_dataset(client: &reqwest::Client, sources: Option<&PathBuf>, name: &str) -> Result<Value> {
    let filename = format!("ne_50m_{name}.geojson");
    if let Some(dir) = sources {
        let bytes = std::fs::read(dir.join(filename))?;
        return Ok(serde_json::from_slice(&bytes)?);
    }
    let url = format!(
        "https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/{filename}"
    );
    let body = client.get(url).send().await?.error_for_status()?.bytes().await?;
    Ok(serde_json::from_slice(&body)?)
}

pub async fn run(sources: Option<PathBuf>) -> Result<()> {
    let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(|p| p.parent())
        .ok_or_else(|| anyhow!("cannot resolve repo root"))?
        .to_path_buf();
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()?;

    let mut features = Vec::new();
    for name in ["coastline", "admin_0_boundary_lines_land"] {
        let source = load_dataset(&client, sources.as_ref(), name).await?;
        let mut lines = Vec::new();
        for feature in source["features"].as_array().into_iter().flatten() {
            let geom = &feature["geometry"];
            let parts: Vec<&Value> = if geom["type"].as_str() == Some("MultiLineString") {
                geom["coordinates"].as_array().into_iter().flatten().collect()
            } else {
                vec![&geom["coordinates"]]
            };
            for part in parts {
                let pts = parse_coords(part);
                let line = simplify(&pts, 0.018);
                if line.len() >= 2 && (line.len() > 2 || line[0] != line[line.len() - 1]) {
                    lines.push(line);
                }
            }
        }
        features.push(json!({
            "type": "Feature",
            "id": name,
            "properties": {},
            "geometry": { "type": "MultiLineString", "coordinates": lines }
        }));
    }

    let target = repo_root.join("Sources/MenuCalendar/WeatherBoundaries.geojson");
    let out = serde_json::to_string(&json!({
        "type": "FeatureCollection",
        "features": features
    }))? + "\n";
    std::fs::write(&target, out)?;
    println!("wrote {}", target.display());

    let places_doc = load_dataset(&client, sources.as_ref(), "populated_places_simple").await?;
    let mut places: Vec<(i64, i64, String, f64, f64)> = places_doc["features"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|f| {
            let props = &f["properties"];
            let coords = f["geometry"]["coordinates"].as_array()?;
            let rank = props["scalerank"].as_i64().unwrap_or(99);
            let pop = props["pop_max"].as_i64().unwrap_or(0);
            let name = props["name"].as_str()?.to_string();
            let lon = (coords.first()?.as_f64()? * 1000.0).round() / 1000.0;
            let lat = (coords.get(1)?.as_f64()? * 1000.0).round() / 1000.0;
            Some((rank, pop, name, lat, lon))
        })
        .collect();
    places.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| b.1.cmp(&a.1)));
    let labels: Vec<Value> = places
        .into_iter()
        .map(|(_, _, name, lat, lon)| json!({ "name": name, "lat": lat, "lon": lon }))
        .collect();
    let places_path = repo_root.join("Sources/MenuCalendar/GlobePlaces.json");
    std::fs::write(&places_path, serde_json::to_string(&labels)? + "\n")?;
    println!("wrote {}", places_path.display());
    Ok(())
}
