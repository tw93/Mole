#!/bin/bash
# Builds Void and wraps it into a double-clickable Void.app.
# Run from this folder: ./build.sh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"
VERSION="$(tr -d '[:space:]' < VERSION)"
APP="Void.app"

# --- icon ------------------------------------------------------------
# The iconset (the void orb) is committed under Icons/. iconutil turns it
# into the .icns that the bundle loads.
ICONSET="Icons/Void.iconset"
ICON_KEY=""
if [ -d "$ICONSET" ] && command -v iconutil >/dev/null 2>&1; then
    iconutil -c icns -o "Icons/Void.icns" "$ICONSET"
    ICON_KEY="<key>CFBundleIconFile</key><string>Void.icns</string>"
fi

# --- engine helpers ---------------------------------------------------
# The disk analyzer and the status dashboard are Go binaries. build.sh builds
# them when Go is present. Without Go on an Apple Silicon Mac it copies the
# prebuilt helpers from prebuilt/darwin-arm64/, so Status and Analyze work and
# Go is not needed to build the app.
if command -v go >/dev/null 2>&1; then
    make build >/dev/null
else
    prebuilt_dir="prebuilt/darwin-arm64"
    if [ "$(uname -m)" = "arm64" ]; then
        for helper in analyze-go status-go; do
            if [ ! -x "bin/$helper" ] && [ -f "$prebuilt_dir/$helper" ]; then
                mkdir -p bin
                cp "$prebuilt_dir/$helper" "bin/$helper"
                chmod +x "bin/$helper"
            fi
        done
    fi
    if [ -x bin/analyze-go ] && [ -x bin/status-go ]; then
        echo "note: Go not found; using the prebuilt Apple Silicon helpers in $prebuilt_dir." >&2
    else
        echo "note: Go not found; building Void.app without analyze-go/status-go helpers, so Status and Analyze will not work." >&2
    fi
fi

# --- Swift app ---------------------------------------------------------
swift build -c release

# --- bundle ------------------------------------------------------------
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engine/bin"
cp .build/release/Void "$APP/Contents/MacOS/Void"
if [ -f Icons/Void.icns ]; then
    cp Icons/Void.icns "$APP/Contents/Resources/Void.icns"
fi

# The engine lives inside the bundle, so Void.app works on its own.
cp void vo install.sh "$APP/Contents/Resources/engine/"
cp -R lib "$APP/Contents/Resources/engine/lib"
cp bin/*.sh "$APP/Contents/Resources/engine/bin/"
for helper in analyze-go status-go; do
    if [ -f "bin/$helper" ]; then
        cp "bin/$helper" "$APP/Contents/Resources/engine/bin/$helper"
    fi
done
chmod +x "$APP/Contents/Resources/engine/void" "$APP/Contents/Resources/engine/vo"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Void</string>
<key>CFBundleDisplayName</key><string>Void</string>
<key>CFBundleIdentifier</key><string>com.pandauprising.void</string>
<key>CFBundleExecutable</key><string>Void</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${VERSION}</string>
<key>CFBundleVersion</key><string>${VERSION}</string>
${ICON_KEY}
<key>LSMinimumSystemVersion</key><string>15.4</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>GPL-3.0. A fork of Mole.</string>
</dict></plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $APP (v$VERSION). Open it with: open $APP"
echo "CLI inside the app: $APP/Contents/Resources/engine/void --help"
