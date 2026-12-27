#!/bin/bash
# Baut Lichtleiste.app auf einem Mac. Aufruf: ios/build.sh iphoneos|iphonesimulator
set -euo pipefail
cd "$(dirname "$0")/.."
sdk=$1; target=arm64-apple-ios15.0; [ "$sdk" = iphonesimulator ] && target+=-simulator
app=build/$sdk/Payload/Lichtleiste.app
rm -rf "build/$sdk"; mkdir -p "$app"
xcrun -sdk "$sdk" swiftc -O -swift-version 5 -parse-as-library -target "$target" ios/Main.swift -o "$app/Lichtleiste"
cp index.html ios/bridge.js ios/Info.plist ios/AppIcon60x60@*.png "$app/"
if [ "$sdk" = iphonesimulator ]; then
  plutil -replace CFBundleSupportedPlatforms -json '["iPhoneSimulator"]' "$app/Info.plist"
  plutil -replace DTPlatformName -string iphonesimulator "$app/Info.plist"
  codesign -s - "$app"
else
  (cd "build/$sdk" && zip -qry ../Lichtleiste.ipa Payload)
fi
