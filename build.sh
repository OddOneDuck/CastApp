#!/bin/bash
# Builds CastApp.ipa from CastApp.swift. Needs Xcode installed.
set -e
cd "$(dirname "$0")"
APP=Payload/CastApp.app
rm -rf Payload CastApp.ipa
mkdir -p "$APP"

xcrun --sdk iphoneos swiftc -O -parse-as-library -swift-version 5 \
  -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -target arm64-apple-ios17.0 CastApp.swift -o "$APP/CastApp"

cat > "$APP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.castapp</string>
<key>CFBundleExecutable</key><string>CastApp</string>
<key>CFBundleName</key><string>Cast</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer></array>
<key>UILaunchScreen</key><dict/>
<key>NSLocalNetworkUsageDescription</key><string>Find and cast to your TVs and speakers</string>
<key>NSBonjourServices</key><array><string>_googlecast._tcp</string></array>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>UIBackgroundModes</key><array><string>audio</string></array>
</dict></plist>
PLIST

zip -qr CastApp.ipa Payload
echo "Done: $(pwd)/CastApp.ipa"
