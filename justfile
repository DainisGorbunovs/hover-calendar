# Run all Rust and Swift unit tests.
test:
    MACOSX_DEPLOYMENT_TARGET=13.0 cargo test --workspace
    ./scripts/build-app.sh >/dev/null
    swift test

# Build and sign the macOS app bundle (Rust core + UniFFI + SwiftUI shell).
build:
    ./scripts/build-app.sh

# Build and launch Menu Calendar.
run: build
    if [ -n "${WEATHERKIT_PROFILE:-}" ]; then open ".build/Menu Calendar Weather.app"; else open ".build/Menu Calendar.app"; fi

# Build and sign the native SwiftUI + Metal Look Around viewer app.
build-look-around:
    ./scripts/build-look-around.sh

# Build and launch the native SwiftUI + Metal Look Around viewer app.
look-around: build-look-around
    open ".build/Look Around.app"

# Build and sign the native SwiftUI + Metal 3D Maps / Flyover explorer app.
build-flyover:
    ./scripts/build-flyover.sh

# Build and launch the native SwiftUI + Metal 3D Maps / Flyover explorer app.
flyover-app: build-flyover
    open ".build/Flyover 3D.app"

# Export stitched Apple 3D Maps / Flyover photogrammetry (.obj + .mtl + .png + .ply).
flyover lat="51.48395" lon="-0.12772" zoom="17" radius="1" *args="":
    cargo run --release -p hover-tools -- flyover --lat {{lat}} --lon {{lon}} --zoom {{zoom}} --radius {{radius}} {{args}}

# Search or inspect worldwide Apple Flyover 3D regions from altitude-XXXX.xml.
flyover-regions filter="":
    cargo run --release -p hover-tools -- flyover --list-regions {{ if filter != "" { "--filter " + filter } else { "" } }}

# Render the globe and its weather overlays to PNGs, no entitlement needed.
preview output="":
    ./tools/render-globe.sh {{output}}

# Fetch Apple Maps satellite tiles and rebuild EarthSatellite.jpg in Rust.
satellite zoom="5":
    cargo run --release -p hover-tools -- satellite --zoom {{zoom}}

# Rebuild bundled Natural Earth boundaries & place labels in Rust.
boundaries:
    cargo run --release -p hover-tools -- boundaries

# Inspect Apple Weather's cached overlay colour scales in Rust.
colour-scales:
    cargo run --release -p hover-tools -- colour-scales --list

# Fetch Apple Maps Look Around ("Munin") street-view cubemaps for a slippy tile.
munin tile="17/65418/43712" limit="4" *args="":
    cargo run --release -p hover-tools -- munin --tile {{tile}} {{ if limit =~ '^[0-9]+$' { "--limit " + limit } else { limit } }} {{args}}

# List Look Around capture stops near a lat/lon (metadata only, no download).
munin-list lat lon *args="":
    cargo run --release -p hover-tools -- munin --list --lat {{lat}} --lon {{lon}} {{args}}

# List Look Around capture stops in a slippy tile (metadata only, no download).
munin-list-tile tile *args="":
    cargo run --release -p hover-tools -- munin --list --tile {{tile}} {{args}}

# Export the N nearest Look Around stops around a lat/lon (0 = all; accepts flags like --mesh).
munin-near lat lon limit="4" *args="":
    cargo run --release -p hover-tools -- munin --lat {{lat}} --lon {{lon}} {{ if limit =~ '^[0-9]+$' { "--limit " + limit } else { limit } }} {{args}}

# Export specific Look Around panorama ID(s) from a tile (bare IDs and optional flags like --mesh).
[positional-arguments]
munin-pano tile +panos:
    #!/usr/bin/env bash
    set -euo pipefail
    tile="$1"
    shift
    flags=()
    expect_val=0
    for arg in "$@"; do
        if [ "$expect_val" -eq 1 ]; then
            flags+=("$arg")
            expect_val=0
        else
            case "$arg" in
                --lod|--out|--ttl|--jobs|--pano|--zoom|--limit|--lat|--lon|--tile)
                    flags+=("$arg")
                    expect_val=1
                    ;;
                -*)
                    flags+=("$arg")
                    ;;
                *)
                    flags+=(--pano "$arg")
                    ;;
            esac
        fi
    done
    exec cargo run --release -p hover-tools -- munin --tile "$tile" "${flags[@]}"

# Export every Look Around stop in a slippy tile (--limit 0; accepts flags like --mesh).
munin-all tile *args="":
    cargo run --release -p hover-tools -- munin --tile {{tile}} --limit 0 {{args}}

# Offline: decode MCP4 Edgebreaker 3D mesh(es) into Wavefront .obj + RGB-colored .ply.
munin-mesh path="tools/look-around":
    cargo run --release -p hover-tools -- munin --decode-mesh {{path}}
