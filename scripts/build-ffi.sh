#!/bin/sh
# Builds Travel's Rust libraries (ffi/: datalink and voracious, at the
# versions ffi/Cargo.toml names) into one static library, and the Swift API
# of each from its metadata (UniFFI):
#   Vendor/TravelFFI/TravelFFI.xcframework   the library and the C headers
#   Vendor/Datalink/Datalink.swift
#   Vendor/VoraciousFFI/VoraciousFFI.swift
# One library, so one Rust runtime and one copy of shared dependencies.
# Apple silicon; UNIVERSAL=1 adds Intel (GitHub Actions; needs its Rust
# target). Needs Rust (cargo) and Xcode.
# Repositories next to this one (or DATALINK=path, DESPERADO=path) are used
# instead of the pinned versions, to work on them together; =release keeps
# the pinned version.
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
export MACOSX_DEPLOYMENT_TARGET=14.0
set --
DATALINK="${DATALINK:-$ROOT/../datalink}"
if [ "$DATALINK" != release ] && [ -d "$DATALINK/crates/datalink-ffi" ]; then
    DATALINK="$(cd "$DATALINK" && pwd)"
    echo "datalink from $DATALINK"
    set -- "$@" --config "patch.'https://github.com/xoolive/datalink'.datalink-ffi.path=\"$DATALINK/crates/datalink-ffi\""
fi
DESPERADO="${DESPERADO:-$ROOT/../desperado}"
if [ "$DESPERADO" != release ] && [ -d "$DESPERADO/crates/voracious-ffi" ]; then
    DESPERADO="$(cd "$DESPERADO" && pwd)"
    echo "desperado from $DESPERADO"
    set -- "$@" --config "patch.'https://github.com/xoolive/desperado'.voracious-ffi.path=\"$DESPERADO/crates/voracious-ffi\"" \
        --config "patch.crates-io.desperado.path=\"$DESPERADO/crates/desperado\""
fi
cd ffi

TARGETS="aarch64-apple-darwin"
[ -z "$UNIVERSAL" ] || TARGETS="$TARGETS x86_64-apple-darwin"
LIBS=""
for target in $TARGETS; do
    cargo build "$@" --release --lib --target "$target"
    LIBS="$LIBS target/$target/release/libtravel_ffi.a"
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
lipo -create $LIBS -output "$WORK/libtravel_ffi.a"

cargo run "$@" -q --release --bin uniffi-bindgen -- \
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
