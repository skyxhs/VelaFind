#!/bin/bash
set -e
cd "$(dirname "$0")"
APP="VelaFind.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/VelaFind" src/main.swift src/IndexEngine.swift -framework Cocoa -lsqlite3
cp Info.plist "$APP/Contents/Info.plist"
if [ -f AppIcon.icns ]; then cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
codesign --force --sign - "$APP" 2>/dev/null || true
echo "Built $APP"
