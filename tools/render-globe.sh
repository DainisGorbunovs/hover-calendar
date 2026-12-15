#!/usr/bin/env bash
# Render the globe and its weather overlays to PNGs, without needing a
# WeatherKit entitlement. Pass an output directory, or take the default.
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"
sources="$project_dir/Sources/MenuCalendar"
output="${1:-$project_dir/.build/globe-previews}"
build_dir="$project_dir/.build"

if [[ ! -f target/release/libhover_ffi.a || ! -f Sources/HoverCalendarKit/Generated/hover_ffi.swift ]]; then
    ./scripts/build-app.sh >/dev/null
fi

mkdir -p "$build_dir"
swiftc -O \
    -I "$project_dir/Sources/hover_ffiFFI" \
    "$project_dir/Sources/HoverCalendarKit/Generated/hover_ffi.swift" \
    "$sources/WeatherColorScale.swift" \
    "$sources/AppleWeatherField.swift" \
    "$sources/WeatherMapViewport.swift" \
    "$sources/WeatherMapOverlay.swift" \
    "$sources/WeatherMapCache.swift" \
    "$sources/AppleWeatherStore.swift" \
    "$sources/WindParticles.swift" \
    "$sources/WorldClockLocation.swift" \
    "$sources/SolarPosition.swift" \
    "$sources/GlobeCamera.swift" \
    "$sources/GlobeMetalView.swift" \
    "$project_dir/tools/render-globe.swift" \
    "$project_dir/target/release/libhover_ffi.a" \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework ImageIO \
    -framework Security \
    -framework SystemConfiguration \
    -parse-as-library \
    -o "$build_dir/render-globe"

"$build_dir/render-globe" "$sources/EarthTextures" "$output"
