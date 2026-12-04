#!/bin/bash
set -euo pipefail
APP="build/ScreenRecorder.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"
for ARCH in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "${ARCH}-apple-macos13.0" Sources/main.swift -o "build/ScreenRecorder-$ARCH"
done
lipo -create build/ScreenRecorder-arm64 build/ScreenRecorder-x86_64 -output "$APP/Contents/MacOS/ScreenRecorder"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
(cd build && ditto -c -k --keepParent ScreenRecorder.app ScreenRecorder.zip)
echo "Done: build/ScreenRecorder.zip"
