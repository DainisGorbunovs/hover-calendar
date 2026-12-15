//! Native Rust CLI replacing all Python asset scripts in `tools/`.

mod boundaries;
mod colour_scales;
mod flyover;
mod munin;
mod satellite;

use anyhow::Result;
use clap::{Parser, Subcommand};
use std::path::PathBuf;

#[derive(Parser)]
#[command(name = "hover-tools", about = "Asset builders for Hover Calendar")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Fetch Apple Maps style=7 satellite tiles and reproject into an equirectangular 2:1 JPEG.
    Satellite {
        /// Slippy zoom level to fetch and stitch (2..=5; 5 produces 8192×4096).
        #[arg(long, default_value_t = 5)]
        zoom: u32,
        /// Maximum concurrent HTTP tile downloads.
        #[arg(long, default_value_t = 12)]
        jobs: usize,
        /// Output JPEG path (defaults to Sources/MenuCalendar/EarthTextures/EarthSatellite.jpg).
        #[arg(long)]
        output: Option<PathBuf>,
        /// Tile cache directory (defaults to tools/satellite/tiles).
        #[arg(long)]
        cache_dir: Option<PathBuf>,
    },
    /// Simplify Natural Earth 1:50m GeoJSON coastlines, borders, and populated places.
    Boundaries {
        /// Directory containing downloaded `ne_50m_*.geojson` files (downloads if omitted).
        #[arg(long)]
        sources: Option<PathBuf>,
    },
    /// Parse Apple Weather's cached MapOverlays colour scales.
    ColourScales {
        /// Show every colour scale found in the local Weather cache without writing.
        #[arg(long)]
        list: bool,
    },
    /// Fetch Apple Maps Look Around ("Munin") street-view cubemaps for offline use.
    Munin {
        /// Latitude of the query point (with --lon; picks the nearest capture stops).
        #[arg(long, allow_hyphen_values = true)]
        lat: Option<f64>,
        /// Longitude of the query point (with --lat).
        #[arg(long, allow_hyphen_values = true)]
        lon: Option<f64>,
        /// Explicit slippy tile "z/x/y" (overrides --lat/--lon).
        #[arg(long)]
        tile: Option<String>,
        /// Metadata tile zoom when deriving from --lat/--lon (Look Around coverage is z17-ish).
        #[arg(long, default_value_t = 17)]
        zoom: u32,
        /// Export the N nearest capture stops in the tile (0 = all; default 4).
        #[arg(long, default_value_t = 4)]
        limit: usize,
        /// Export only this imdataId (repeatable); overrides --limit ranking.
        #[arg(long = "pano")]
        pano_ids: Vec<u64>,
        /// Cubemap LOD to fetch (default: the buildTable's minLod — 2 = full-res on 19G82).
        #[arg(long)]
        lod: Option<u32>,
        /// Also fetch each pano's MCP4 3D depth mesh (m/0) and decode to .obj + colored .ply.
        #[arg(long)]
        mesh: bool,
        /// Offline: decode an existing mesh.mcp4 file (or directory of them) to .obj + colored .ply.
        #[arg(long)]
        decode_mesh: Option<PathBuf>,
        /// List the tile's capture stops (ranked by distance from --lat/--lon) without downloading.
        #[arg(long)]
        list: bool,
        /// Output directory (defaults to tools/look-around/<z>_<x>_<y>/<imdataId>/).
        #[arg(long)]
        out: Option<PathBuf>,
        /// accessKey TTL in seconds (the iOS device used ~3896).
        #[arg(long, default_value_t = 3900)]
        ttl: u64,
        /// Maximum concurrent downloads.
        #[arg(long, default_value_t = 8)]
        jobs: usize,
    },
    /// Fetch and decode Apple 3D Maps / Flyover photogrammetry meshes (C3MM + C3M v3.7 + HEIC).
    Flyover {
        /// Latitude of target city/landmark (default: Vauxhall / Nine Elms, London).
        #[arg(long, allow_hyphen_values = true, default_value_t = 51.48395)]
        lat: f64,
        /// Longitude of target city/landmark.
        #[arg(long, allow_hyphen_values = true, default_value_t = -0.12772)]
        lon: f64,
        /// Slippy zoom level for C3M meshes (13..=17; 17 = highest detail + h=1 skyscrapers).
        #[arg(long, default_value_t = 17)]
        zoom: u32,
        /// Tile radius around center (0 = 1x1 column, 1 = 3x3 neighborhood, 2 = 5x5).
        #[arg(long, default_value_t = 1)]
        radius: u32,
        /// List available Apple Flyover regions worldwide (optionally narrowed by --filter or --lat/--lon).
        #[arg(long)]
        list_regions: bool,
        /// Substring filter for --list-regions (e.g. "paris", "tokyo", "8519338").
        #[arg(long)]
        filter: Option<String>,
        /// Metadata-only C3MM octree discovery without downloading C3M meshes.
        #[arg(long)]
        list: bool,
        /// Also inspect covering style=17 global WGS84 DSM tile.
        #[arg(long)]
        dsm: bool,
        /// Output directory (defaults to tools/flyover/<lat>_<lon>_z<z>/).
        #[arg(long)]
        out: Option<PathBuf>,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();
    match cli.command {
        Command::Satellite {
            zoom,
            jobs,
            output,
            cache_dir,
        } => satellite::run(zoom, jobs, output, cache_dir).await,
        Command::Boundaries { sources } => boundaries::run(sources).await,
        Command::ColourScales { list } => colour_scales::run(list),
        Command::Munin {
            lat,
            lon,
            tile,
            zoom,
            limit,
            pano_ids,
            lod,
            mesh,
            decode_mesh,
            list,
            out,
            ttl,
            jobs,
        } => munin::run(munin::Options {
            lat,
            lon,
            tile,
            zoom,
            limit,
            pano_ids,
            lod,
            mesh,
            decode_mesh,
            list,
            out,
            ttl,
            jobs,
        })
        .await,
        Command::Flyover {
            lat,
            lon,
            zoom,
            radius,
            list_regions,
            filter,
            list,
            dsm,
            out,
        } => {
            flyover::run(flyover::Options {
                lat,
                lon,
                zoom,
                radius,
                list_regions,
                filter,
                list_tiles: list,
                dsm,
                out,
            })
            .await
        }
    }
}
