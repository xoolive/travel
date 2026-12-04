#!/bin/sh
# Kept for habit: datalink is now built with Travel's other Rust libraries.
exec "$(dirname "$0")/build-ffi.sh" "$@"
