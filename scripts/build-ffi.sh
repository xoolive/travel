#!/bin/sh
# Builds Travel's Rust libraries (ffi/: datalink, voracious, uplink1030, thrust, rs1090, at the
# versions ffi/Cargo.toml names) into one static library, and the Swift API
# of each from its metadata (UniFFI):
#   Vendor/TravelFFI/TravelFFI.xcframework   the library and the C headers
#   Vendor/Datalink/Datalink.swift
#   Vendor/VoraciousFFI/VoraciousFFI.swift
#   Vendor/Uplink1030/Uplink1030.swift
#   Vendor/ThrustFFI/ThrustFFI.swift
#   Vendor/Adsb/Adsb.swift                    Beast sources decoded by rs1090 (ffi/src/adsb.rs)
# One library, so one Rust runtime and one copy of shared dependencies.
# Apple silicon; UNIVERSAL=1 adds Intel (GitHub Actions; needs its Rust
# target). Needs Rust (cargo) and Xcode.
# Repositories next to this one (or DATALINK=path, DESPERADO=path,
# UPLINK1030=path, THRUST=path, JET1090=path) are used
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
UPLINK1030="${UPLINK1030:-$ROOT/../uplink1030}"
if [ "$UPLINK1030" != release ] && [ -d "$UPLINK1030/crates/uplink1030-ffi" ]; then
    UPLINK1030="$(cd "$UPLINK1030" && pwd)"
    echo "uplink1030 from $UPLINK1030"
    set -- "$@" --config "patch.'https://github.com/xoolive/uplink1030'.uplink1030-ffi.path=\"$UPLINK1030/crates/uplink1030-ffi\""
fi
THRUST="${THRUST:-$ROOT/../thrust}"
if [ "$THRUST" != release ] && [ -d "$THRUST/crates/thrust-ffi" ]; then
    THRUST="$(cd "$THRUST" && pwd)"
    echo "thrust from $THRUST"
    set -- "$@" --config "patch.'https://github.com/xoolive/thrust'.thrust-ffi.path=\"$THRUST/crates/thrust-ffi\"" \
        --config "patch.'https://github.com/xoolive/thrust'.traffic-thrust.path=\"$THRUST/crates/thrust\""
fi
JET1090="${JET1090:-$ROOT/../jet1090}"
if [ "$JET1090" != release ] && [ -d "$JET1090/crates/rs1090" ]; then
    JET1090="$(cd "$JET1090" && pwd)"
    echo "rs1090 from $JET1090"
    set -- "$@" --config "patch.'https://github.com/xoolive/jet1090'.rs1090.path=\"$JET1090/crates/rs1090\""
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

# Without the dependencies' metadata: it would not see the local
# repositories (the patches), and every type is in the library anyway.
cargo run "$@" -q --release --bin uniffi-bindgen -- \
    generate --metadata-no-deps --library "target/aarch64-apple-darwin/release/libtravel_ffi.a" \
    --language swift --out-dir "$WORK/generated"
mkdir -p "$WORK/headers"
cp "$WORK"/generated/*FFI.h "$WORK/headers/"
# One module map for the framework, naming every binding's C module.
cat "$WORK"/generated/*FFI.modulemap > "$WORK/headers/module.modulemap"

rm -rf "$ROOT/Vendor/TravelFFI" "$ROOT/Vendor/Datalink/DatalinkFFI.xcframework"
mkdir -p "$ROOT/Vendor/TravelFFI" "$ROOT/Vendor/Datalink" "$ROOT/Vendor/VoraciousFFI" "$ROOT/Vendor/Uplink1030" "$ROOT/Vendor/ThrustFFI" "$ROOT/Vendor/Adsb"
xcodebuild -create-xcframework -library "$WORK/libtravel_ffi.a" -headers "$WORK/headers" \
    -output "$ROOT/Vendor/TravelFFI/TravelFFI.xcframework" >/dev/null
cp "$WORK/generated/datalink_ffi.swift" "$ROOT/Vendor/Datalink/Datalink.swift"
cp "$WORK/generated/voracious_ffi.swift" "$ROOT/Vendor/VoraciousFFI/VoraciousFFI.swift"
cp "$WORK/generated/uplink1030_ffi.swift" "$ROOT/Vendor/Uplink1030/Uplink1030.swift"
cp "$WORK/generated/thrust_ffi.swift" "$ROOT/Vendor/ThrustFFI/ThrustFFI.swift"
cp "$WORK/generated/adsb.swift" "$ROOT/Vendor/Adsb/Adsb.swift"
echo "$ROOT/Vendor/TravelFFI/TravelFFI.xcframework"
