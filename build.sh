#!/bin/zsh
# Build QMD Bar and install it in ~/Applications (quits and relaunches a running copy).
set -euo pipefail
cd "${0:A:h}"

app="build/QMD Bar.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc -O -swift-version 5 -o "$app/Contents/MacOS/QMDBar" main.swift
codesign --force --sign - "$app"

pkill -x QMDBar 2>/dev/null || true
rm -rf ~/Applications/"QMD Bar.app"
cp -R "$app" ~/Applications/
open ~/Applications/"QMD Bar.app"
print "installed ~/Applications/QMD Bar.app"
