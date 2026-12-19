#!/bin/bash
# Packages the Void.app built by build.sh into a double-clickable .dmg.
# Run from this folder, after ./build.sh:  ./scripts/make_dmg.sh
set -e

DMG="Void.dmg"
STAGE="dist/Void"

if [ ! -d "Void.app" ]; then
    echo "error: Void.app not found. Run ./build.sh first." >&2
    exit 1
fi

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "Void.app" "$STAGE/"

# A note.txt next to the app inside the mounted volume.
cat > "$STAGE/README.txt" <<'NOTE'
Void — deep clean, uninstall, optimize, analyze disk and monitor your Mac.

Drag Void.app to your Applications folder, then open it.

The build is not signed with an Apple developer certificate, so Gatekeeper
will ask you to confirm the first launch: right-click the app and choose Open,
or run:  xattr -dr com.apple.quarantine Void.app

Requires macOS 15.4+ on Apple Silicon.

The command-line engine is inside the app:
  /Applications/Void.app/Contents/Resources/engine/void --help
NOTE

hdiutil create -volname "Void" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
echo "Packaged $DMG"
