#!/bin/sh
# Builds datalink's decoding for Swift (UniFFI) from the datalink repository
# next to this one (or DATALINK_DIR) into Vendor/Datalink: the static library
# as an xcframework, and its generated Swift API. Needs Rust (cargo).
set -e
cd "$(dirname "$0")/.."
DATALINK="${DATALINK_DIR:-../datalink}"
"$DATALINK/crates/datalink-ffi/build-swift.sh" "$PWD/Vendor/Datalink"
