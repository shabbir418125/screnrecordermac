#!/bin/bash
set -euo pipefail

APP="build/ScreenRecorder.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"

# Compile for both Apple Silicon and Intel
for ARCH in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "${ARCH}-apple-macos13.0" Sources/main.swift -o "build/ScreenRecorder-$ARCH"
done
lipo -create build/ScreenRecorder-arm64 build/ScreenRecorder-x86_64 -output "$APP/Contents/MacOS/ScreenRecorder"

# Info.plist is generated here, so a separate file is not needed
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ScreenRecorder</string>
  <key>CFBundleDisplayName</key><string>Screen Recorder</string>
  <key>CFBundleIdentifier</key><string>com.local.screenrecorder</string>
  <key>CFBundleExecutable</key><string>ScreenRecorder</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>ভয়েস রেকর্ড করার জন্য মাইক দরকার।</string>
  <key>NSScreenCaptureUsageDescription</key><string>স্ক্রিন রেকর্ড করার জন্য অনুমতি দরকার।</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
(cd build && ditto -c -k --keepParent ScreenRecorder.app ScreenRecorder.zip)
echo "Done: build/ScreenRecorder.zip"
