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
munin tile="17/65418/43712" limit="4":
    cargo run --release -p hover-tools -- munin --tile {{tile}} --limit {{limit}}
