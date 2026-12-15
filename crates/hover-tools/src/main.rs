//! Native Rust CLI replacing all Python asset scripts in `tools/`.

mod boundaries;
mod colour_scales;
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
    }
}
