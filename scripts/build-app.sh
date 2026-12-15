#!/usr/bin/env bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

build_dir="$project_dir/.build"
app_dir="$build_dir/Menu Calendar.app"
weather_profile="${WEATHERKIT_PROFILE:-}"
identity="${CODE_SIGN_IDENTITY:--}"

if [ -n "$weather_profile" ]; then
    if [ "$identity" = "-" ]; then
        printf '%s\n' 'Set CODE_SIGN_IDENTITY to the signing identity that matches WEATHERKIT_PROFILE.' >&2
        exit 1
    fi
    app_dir="$build_dir/Menu Calendar Weather.app"
    mkdir -p "$build_dir"
    profile_plist=$(mktemp "$build_dir/weatherkit-profile.XXXXXX")
    trap 'rm -f "$profile_plist"' EXIT
    /usr/bin/security cms -D -i "$weather_profile" > "$profile_plist"
    profile_weather=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.weatherkit' "$profile_plist")
    if [ "$profile_weather" != true ]; then
        printf '%s\n' 'WEATHERKIT_PROFILE must authorize WeatherKit.' >&2
        exit 1
    fi
    application_identifier=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$profile_plist")
    team_identifier=$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$profile_plist")
    case "$application_identifier" in
        ?*.?*) bundle_identifier=${application_identifier#*.} ;;
        *) printf '%s\n' 'WEATHERKIT_PROFILE must be an explicit macOS app profile.' >&2; exit 1 ;;
    esac
    case "$application_identifier" in
        *[!A-Za-z0-9.-]*) printf '%s\n' 'WEATHERKIT_PROFILE must have an explicit bundle identifier.' >&2; exit 1 ;;
    esac
fi

echo "==> Rust core (hover-ffi) and uniffi-bindgen"
MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --release -p hover-ffi -p uniffi-bindgen

bindings_swift="Sources/HoverCalendarKit/Generated/hover_ffi.swift"
bindings_hdr="Sources/hover_ffiFFI/hover_ffiFFI.h"
bindings_map="Sources/hover_ffiFFI/module.modulemap"

if [[ ! -f "$bindings_swift" || ! -f "$bindings_hdr" || ! -f "$bindings_map" \
      || target/release/libhover_ffi.a -nt "$bindings_swift" \
      || target/release/uniffi-bindgen -nt "$bindings_swift" ]]; then
    echo "==> UniFFI Swift bindings"
    gen="$build_dir/uniffi-gen"
    rm -rf "$gen"
    ./target/release/uniffi-bindgen generate \
        --library target/release/libhover_ffi.a \
        --language swift \
        --out-dir "$gen" >/dev/null
    mkdir -p Sources/hover_ffiFFI Sources/HoverCalendarKit/Generated
    install_if_changed() { cmp -s "$1" "$2" || cp "$1" "$2"; }
    install_if_changed "$gen/hover_ffiFFI.h" "$bindings_hdr"
    install_if_changed "$gen/hover_ffiFFI.modulemap" "$bindings_map"
    install_if_changed "$gen/hover_ffi.swift" "$bindings_swift"
fi

export CLANG_MODULE_CACHE_PATH="$build_dir/module-cache"

echo "==> Swift app (release)"
swift build --configuration release --cache-path "$build_dir/cache"
bin_dir=$(swift build --configuration release --show-bin-path --cache-path "$build_dir/cache")

mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
install -m 755 "$bin_dir/MenuCalendar" "$app_dir/Contents/MacOS/MenuCalendar"
cp -R "$project_dir/Sources/MenuCalendar/EarthTextures" "$app_dir/Contents/Resources/"
install -m 644 "$project_dir/Sources/MenuCalendar/UKBankHolidays.json" "$app_dir/Contents/Resources/UKBankHolidays.json"
install -m 644 "$project_dir/Sources/MenuCalendar/WeatherBoundaries.geojson" "$app_dir/Contents/Resources/WeatherBoundaries.geojson"
install -m 644 "$project_dir/Sources/MenuCalendar/GlobePlaces.json" "$app_dir/Contents/Resources/GlobePlaces.json"
cp "$project_dir/Info.plist" "$app_dir/Contents/Info.plist"
if [ -n "$weather_profile" ]; then
    /usr/bin/plutil -replace CFBundleIdentifier -string "$bundle_identifier" "$app_dir/Contents/Info.plist"
    install -m 644 "$weather_profile" "$app_dir/Contents/embedded.provisionprofile"
    entitlements="$build_dir/weatherkit.entitlements"
    /usr/bin/plutil -create xml1 "$entitlements"
    /usr/libexec/PlistBuddy -c 'Add :com.apple.developer.weatherkit bool true' "$entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $application_identifier" "$entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team_identifier" "$entitlements"
    codesign --force --sign "$identity" --entitlements "$entitlements" "$app_dir"
else
    codesign --force --sign "$identity" "$app_dir"
fi
printf '%s\n' "$app_dir"
