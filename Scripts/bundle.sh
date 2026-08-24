#!/usr/bin/env bash
# Assembles a real .app bundle around the SwiftPM-built executable.
# Driven by the Makefile; expects APP_NAME / BUNDLE_ID / VERSION /
# BUILD_NUMBER / CONFIG in the environment.
set -euo pipefail

: "${APP_NAME:?}" "${BUNDLE_ID:?}" "${VERSION:?}" "${BUILD_NUMBER:?}" "${CONFIG:?}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_DIR/$APP_NAME"

if [[ ! -x "$EXECUTABLE" ]]; then
    echo "error: $EXECUTABLE not found — run 'swift build' first" >&2
    exit 1
fi

APP="$ROOT/build/$APP_NAME.app"
CONTENTS="$APP/Contents"

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

cp "$EXECUTABLE" "$CONTENTS/MacOS/$APP_NAME"
cp "$ROOT/App/Info.plist" "$CONTENTS/Info.plist"
printf 'APPL????' > "$CONTENTS/PkgInfo"

if [[ -f "$ROOT/App/AppIcon.icns" ]]; then
    cp "$ROOT/App/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
fi

# Anything in App/Resources/ is copied verbatim into the bundle.
if [[ -d "$ROOT/App/Resources" ]]; then
    cp -R "$ROOT/App/Resources/." "$CONTENTS/Resources/"
fi

# SwiftPM emits a resource bundle per target that declares resources.
# Copy any alongside the executable so Bundle.module resolves.
for resource_bundle in "$BIN_DIR"/*.bundle; do
    [[ -e "$resource_bundle" ]] || continue
    cp -R "$resource_bundle" "$CONTENTS/Resources/"
done

# Stamp identity into the copied plist so the source plist stays generic.
plutil -replace CFBundleExecutable        -string "$APP_NAME"     "$CONTENTS/Info.plist"
plutil -replace CFBundleName              -string "$APP_NAME"     "$CONTENTS/Info.plist"
plutil -replace CFBundleDisplayName       -string "$APP_NAME"     "$CONTENTS/Info.plist"
plutil -replace CFBundleIdentifier        -string "$BUNDLE_ID"    "$CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION"     "$CONTENTS/Info.plist"
plutil -replace CFBundleVersion           -string "$BUILD_NUMBER" "$CONTENTS/Info.plist"

# Ad-hoc signature ("-"). Enough to run locally and to keep macOS from
# nagging; swap for a Developer ID identity if you ever distribute.
codesign --force --sign - \
    --entitlements "$ROOT/App/App.entitlements" \
    "$APP" 2>&1 | sed 's/^/  codesign: /'

# Bust Launch Services' cache so a renamed/rebuilt bundle is picked up.
touch "$APP"

echo "Built $APP"
