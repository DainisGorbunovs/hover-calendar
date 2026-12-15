#!/usr/bin/env bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

build_dir="$project_dir/.build"
app_dir="$build_dir/Look Around.app"
identity="${CODE_SIGN_IDENTITY:--}"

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

echo "==> Swift Look Around app (release)"
swift build --configuration release --product LookAround --cache-path "$build_dir/cache"
bin_dir=$(swift build --configuration release --show-bin-path --cache-path "$build_dir/cache")

mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
install -m 755 "$bin_dir/LookAround" "$app_dir/Contents/MacOS/LookAround"
cp "$project_dir/LookAround-Info.plist" "$app_dir/Contents/Info.plist"
codesign --force --sign "$identity" "$app_dir"
printf '%s\n' "$app_dir"
