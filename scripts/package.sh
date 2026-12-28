#!/bin/sh
# Builds build/Travel.app (scripts/run.sh) for distribution and zips it:
# libduckdb copied into the bundle, the version of the tag, signed again.
# VERSION=0.2.0 scripts/package.sh → build/Travel-0.2.0-arm64.zip
set -e
cd "$(dirname "$0")/.."
VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')}"
VERSION="${VERSION:-0.0.0}"
NO_OPEN=1 scripts/run.sh
APP="build/Travel.app"
BIN="$APP/Contents/MacOS/Travel"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP/Contents/Info.plist"
# The libraries of Homebrew (DuckDB) in the bundle, found next to the binary.
mkdir -p "$APP/Contents/Frameworks"
for lib in $(otool -L "$BIN" | awk '/\/opt\/homebrew\/|\/usr\/local\// {print $1}'); do
    name=$(basename "$lib")
    cp "$lib" "$APP/Contents/Frameworks/$name"
    chmod u+w "$APP/Contents/Frameworks/$name"
    install_name_tool -id "@rpath/$name" "$APP/Contents/Frameworks/$name"
    install_name_tool -change "$lib" "@executable_path/../Frameworks/$name" "$BIN"
    codesign --force --sign - "$APP/Contents/Frameworks/$name"
done
if otool -L "$BIN" | grep -qE '/opt/homebrew/|/usr/local/'; then
    echo "libraries outside the bundle left:" >&2
    otool -L "$BIN" >&2
    exit 1
fi
# Ad-hoc: not notarized (right click ▸ Open the first time).
codesign --force --deep --sign - "$APP"
ZIP="build/Travel-$VERSION-arm64.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "$ZIP"
