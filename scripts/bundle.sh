#!/bin/bash
# Build a release binary and assemble "build/AirPods Mic Pin.app".
#   scripts/bundle.sh            build the bundle
#   scripts/bundle.sh --install  also copy it to /Applications (replacing an old copy)
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${VERSION:-1.1.0}"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
APP="build/AirPods Mic Pin.app"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/AirPodsMicPin"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AirPodsMicPin"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature: enough to run locally and to register with SMAppService.
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"
echo "built: $APP ($VERSION, build $BUILD)"

if [[ "${1:-}" == "--install" ]]; then
    DEST="/Applications/AirPods Mic Pin.app"
    if pgrep -x AirPodsMicPin >/dev/null; then
        echo "AirPods Mic Pin is running; quit it from its menu first." >&2
        exit 1
    fi
    rm -rf "$DEST"
    cp -R "$APP" "$DEST"
    echo "installed: $DEST"
fi
