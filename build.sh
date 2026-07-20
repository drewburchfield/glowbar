#!/bin/bash
# Build GlowBar.app into ./build
set -euo pipefail
cd "$(dirname "$0")"

APP=build/GlowBar.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -o "$APP/Contents/MacOS/GlowBar" src/main.swift
cp Info.plist "$APP/Contents/"
cp AppIcon.icns "$APP/Contents/Resources/"

codesign --force -s - "$APP"
echo "Built $APP"
