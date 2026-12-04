#!/bin/sh
# Builds Travel's Rust libraries (ffi/: datalink and voracious, from the
# repositories next to this one) into one static library, and the Swift API
# of each from its metadata (UniFFI):
#   Vendor/TravelFFI/TravelFFI.xcframework   the library and the C headers
#   Vendor/Datalink/Datalink.swift
#   Vendor/VoraciousFFI/VoraciousFFI.swift
# One library, so one Rust runtime and one copy of shared dependencies.
# Apple silicon always; Intel too when its Rust target is installed
# (rustup target add x86_64-apple-darwin). Needs Rust (cargo) and Xcode.
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
export MACOSX_DEPLOYMENT_TARGET=14.0
cd ffi

TARGETS="aarch64-apple-darwin"
rustup target list --installed | grep -q x86_64-apple-darwin && TARGETS="$TARGETS x86_64-apple-darwin"
LIBS=""
for target in $TARGETS; do
    cargo build --release --lib --target "$target"
    LIBS="$LIBS target/$target/release/libtravel_ffi.a"
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
lipo -create $LIBS -output "$WORK/libtravel_ffi.a"

cargo run -q --release --bin uniffi-bindgen -- \
    generate --library "target/aarch64-apple-darwin/release/libtravel_ffi.a" \
    --language swift --out-dir "$WORK/generated"
mkdir -p "$WORK/headers"
cp "$WORK"/generated/*FFI.h "$WORK/headers/"
# One module map for the framework, naming every binding's C module.
cat "$WORK"/generated/*FFI.modulemap > "$WORK/headers/module.modulemap"

rm -rf "$ROOT/Vendor/TravelFFI" "$ROOT/Vendor/Datalink/DatalinkFFI.xcframework"
mkdir -p "$ROOT/Vendor/TravelFFI" "$ROOT/Vendor/Datalink" "$ROOT/Vendor/VoraciousFFI"
xcodebuild -create-xcframework -library "$WORK/libtravel_ffi.a" -headers "$WORK/headers" \
    -output "$ROOT/Vendor/TravelFFI/TravelFFI.xcframework" >/dev/null
cp "$WORK/generated/datalink_ffi.swift" "$ROOT/Vendor/Datalink/Datalink.swift"
cp "$WORK/generated/voracious_ffi.swift" "$ROOT/Vendor/VoraciousFFI/VoraciousFFI.swift"
echo "$ROOT/Vendor/TravelFFI/TravelFFI.xcframework"
