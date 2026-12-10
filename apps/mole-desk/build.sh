#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
app="$PWD/dist/Mole Desk.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$PWD/dist/module-cache"
cp Info.plist "$app/Contents/Info.plist"

/usr/bin/swiftc -O -module-cache-path "$PWD/dist/module-cache" \
    -target "$(/usr/bin/uname -m)-apple-macos14.0" \
    Sources/*.swift -o "$app/Contents/MacOS/MoleDesk"

cp AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --sign - "$app"
printf 'Готово: %s\n' "$app"
