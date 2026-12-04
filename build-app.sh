#!/bin/zsh
# Builds OpenLiveMix.app (needs an Info.plist so macOS can ask for camera/mic access).
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/OpenLiveMix.app
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS"
cp .build/release/OpenLiveMix "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.openlivemix.app</string>
  <key>CFBundleName</key><string>OpenLiveMix</string>
  <key>CFBundleExecutable</key><string>OpenLiveMix</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSCameraUsageDescription</key><string>Camera inputs for live mixing.</string>
  <key>NSMicrophoneUsageDescription</key><string>Microphone inputs for the audio mixer.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Web API control and RTMP streaming.</string>
</dict></plist>
PLIST
codesign -s - --force "$APP"
echo "Built $APP — run: open $APP"
