//! CLI subcommand for Apple 3D Maps / Flyover (`style=52` C3MM octree discovery,
//! `style=15` C3M\x03 Edgebreaker + HEIC 3D photogrammetry export, `style=17` global DSM).

use anyhow::{Result, anyhow};
use hover_core::flyover::{
    EnuFrame, FlyoverTileKey, LiveFlyoverClient, export_flyover_scene, find_regions_for_point,
    lat_lon_to_slippy_tile,
};
use serde::Serialize;
use std::path::PathBuf;
use std::sync::Arc;

pub struct Options {
    pub lat: f64,
    pub lon: f64,
    pub zoom: u32,
    pub radius: u32,
    pub list_regions: bool,
    pub filter: Option<String>,
    pub list_tiles: bool,
    pub dsm: bool,
    pub out: Option<PathBuf>,
}

#[derive(Serialize)]
struct ExportManifest {
    anchor_lat: f64,
    anchor_lon: f64,
    anchor_alt_wgs84_m: f64,
    zoom: u32,
    region_id: Option<u32>,
    region_name: Option<String>,
    region_version: Option<u32>,
    tiles: Vec<ExportTileEntry>,
    total_vertices: usize,
    total_triangles: usize,
}

#[derive(Serialize)]
struct ExportTileEntry {
    key: FlyoverTileKey,
    origin_lat: f64,
    origin_lon: f64,
    origin_alt_wgs84_m: f64,
    vertices: usize,
    triangles: usize,
    atlases: usize,
}

pub async fn run(opts: Options) -> Result<()> {
    let client = Arc::new(LiveFlyoverClient::new(None).map_err(|e| anyhow!(e))?);

    if opts.list_regions {
        let regions = client.fetch_regions().await.map_err(|e| anyhow!(e))?;
        println!(
            "Apple Flyover catalog: {} regions worldwide (cached in {})",
            regions.len(),
            client.cache_dir().display()
        );
        if let Some(q) = &opts.filter {
            let ql = q.to_lowercase();
            let matching: Vec<_> = regions
                .iter()
                .filter(|r| r.name.to_lowercase().contains(&ql) || r.region_id.to_string() == *q)
                .collect();
            println!(
                "{:>10}  {:>5}  {:>9}  {:>10}  {:>6}  name",
                "region_id", "ver", "lat", "lon", "z_rng"
            );
            for r in matching.iter().take(60) {
                println!(
                    "{:>10}  {:>5}  {:>9.4}  {:>10.4}  {:>2}..{:<2}  {}",
                    r.region_id, r.version, r.center_lat, r.center_lon, r.min_zoom, r.max_zoom, r.name
                );
            }
            println!("({} matching)", matching.len());
        } else {
            let hits = find_regions_for_point(&regions, opts.lat, opts.lon);
            println!(
                "Regions covering ({:.5}, {:.5}): {}",
                opts.lat,
                opts.lon,
                hits.len()
            );
            for r in &hits {
                println!(
                    "  region={} v={} z={}..{} name=\"{}\" bounds={:?}",
                    r.region_id, r.version, r.min_zoom, r.max_zoom, r.name, r.z13_bounds
                );
            }
        }
        return Ok(());
    }

    let z = opts.zoom.clamp(13, 20);
    let (region, keys) = client
        .discover_tiles_around(opts.lat, opts.lon, z, opts.radius)
        .await
        .map_err(|e| anyhow!(e))?;

    match &region {
        Some(r) => println!(
            "Flyover region: {} (id={}, v={}, z={}..{})",
            r.name, r.region_id, r.version, r.min_zoom, r.max_zoom
        ),
        None => {
            return Err(anyhow!(
                "No Flyover 3D coverage found for ({:.5}, {:.5})",
                opts.lat,
                opts.lon
            ));
        }
    }

    let h_gt0 = keys.iter().filter(|k| k.h > 0).count();
    println!(
        "Discovered {} tiles at z={} (radius={}) — including {} stacked h>0 skyscraper tiles:",
        keys.len(),
        z,
        opts.radius,
        h_gt0
    );
    for k in &keys {
        println!(
            "  z={}/x={}/y={}/h={}  (region={} v={})",
            k.z, k.x, k.y, k.h, k.region_id, k.version
        );
    }

    if opts.dsm {
        let dsm_z = z.min(13);
        let (dx, dy) = lat_lon_to_slippy_tile(opts.lat, opts.lon, dsm_z);
        if let Some(dsm) = client
            .fetch_dsm_tile(dsm_z, dx, dy)
            .await
            .map_err(|e| anyhow!(e))?
        {
            let max_h = dsm
                .heights_wgs84_m
                .iter()
                .copied()
                .fold(f32::NEG_INFINITY, f32::max);
            println!(
                "Global DSM style=17 {}/{}/{}: {}x{} {}-bit PNG, WGS84 [{:.2}m .. {:.2}m] (step={:.2}m)",
                dsm_z, dx, dy, dsm.width, dsm.height, dsm.bit_depth, dsm.min_elevation_m, max_h, dsm.step_m
            );
        }
    }

    if opts.list_tiles || keys.is_empty() {
        return Ok(());
    }

    // Fetch all C3M tiles concurrently
    let mut handles = Vec::with_capacity(keys.len());
    for key in keys {
        let c = Arc::clone(&client);
        handles.push(tokio::spawn(async move {
            let res = c.fetch_tile_mesh(key).await;
            (key, res)
        }));
    }

    let mut decoded_tiles = Vec::new();
    for h in handles {
        let (key, res) = h.await?;
        match res {
            Ok(Some(tile)) => decoded_tiles.push((key, tile)),
            Ok(None) => eprintln!("  (empty/404) z={}/{}/{}/h={}", key.z, key.x, key.y, key.h),
            Err(e) => eprintln!("  (err) z={}/{}/{}/h={}: {e}", key.z, key.x, key.y, key.h),
        }
    }

    if decoded_tiles.is_empty() {
        return Err(anyhow!("No C3M tiles decoded successfully"));
    }

    // Anchor unified ENU frame at median/ground altitude of decoded tiles at query (lat, lon)
    let min_alt = decoded_tiles
        .iter()
        .map(|(_, t)| t.origin_lla.2)
        .fold(f64::INFINITY, f64::min);
    let frame = EnuFrame::from_lla(opts.lat, opts.lon, min_alt);

    let out_dir = opts.out.unwrap_or_else(|| {
        PathBuf::from(format!(
            "tools/flyover/{:.4}_{:.4}_z{}",
            opts.lat, opts.lon, z
        ))
    });
    let stem = format!("flyover_z{z}");
    let (obj_path, mtl_path, ply_path) =
        export_flyover_scene(&decoded_tiles, &frame, &out_dir, &stem).map_err(|e| anyhow!(e))?;

    let mut total_verts = 0usize;
    let mut total_tris = 0usize;
    let mut tile_entries = Vec::new();
    for (key, tile) in &decoded_tiles {
        total_verts += tile.vertices_uen.len();
        total_tris += tile.tri_verts.len();
        tile_entries.push(ExportTileEntry {
            key: *key,
            origin_lat: tile.origin_lla.0,
            origin_lon: tile.origin_lla.1,
            origin_alt_wgs84_m: tile.origin_lla.2,
            vertices: tile.vertices_uen.len(),
            triangles: tile.tri_verts.len(),
            atlases: tile.atlases.len(),
        });
    }

    let manifest = ExportManifest {
        anchor_lat: opts.lat,
        anchor_lon: opts.lon,
        anchor_alt_wgs84_m: min_alt,
        zoom: z,
        region_id: region.as_ref().map(|r| r.region_id),
        region_name: region.as_ref().map(|r| r.name.clone()),
        region_version: region.as_ref().map(|r| r.version),
        tiles: tile_entries,
        total_vertices: total_verts,
        total_triangles: total_tris,
    };
    let manifest_path = out_dir.join("manifest.json");
    std::fs::write(&manifest_path, serde_json::to_string_pretty(&manifest)?)?;

    println!(
        "Exported {} tiles ({} unique verts, {} triangles):",
        decoded_tiles.len(),
        total_verts,
        total_tris
    );
    println!("  OBJ:      {}", obj_path.display());
    println!("  MTL:      {}", mtl_path.display());
    println!("  PLY:      {}", ply_path.display());
    println!("  Manifest: {}", manifest_path.display());
    Ok(())
}
