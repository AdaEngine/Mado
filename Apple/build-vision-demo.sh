#!/usr/bin/env bash
# Build a simulator-only visionOS app without an Xcode destination resolver.
set -euo pipefail
cd "$(dirname "$0")/.."
developer="${DEVELOPER_DIR:-$(xcode-select -p)}"
sdk="$developer/Platforms/XRSimulator.platform/Developer/SDKs/XRSimulator.sdk"
swiftc="$developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
if [[ ! -d "$sdk" || ! -x "$swiftc" ]]; then
    echo 'Select an Xcode installation with the visionOS Simulator SDK.' >&2
    exit 1
fi
out=.build/vision-demo
app="$out/MadoDemoVision.app"
mkdir -p "$app"
flags=(-swift-version 6 -sdk "$sdk" -target arm64-apple-xros1.0-simulator)
"$swiftc" "${flags[@]}" -emit-module -emit-module-path "$out/Mado.swiftmodule" \
    -emit-library -static -module-name Mado -o "$out/libMado.a" Sources/Mado/*.swift
"$swiftc" "${flags[@]}" -I "$out" -L "$out" -lMado Sources/MadoDemo/main.swift -o "$app/MadoDemoVision"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>MadoDemoVision</string>
    <key>CFBundleIdentifier</key><string>org.adaengine.mado.demo.visionos</string>
    <key>CFBundleName</key><string>Mado Demo</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleSupportedPlatforms</key><array><string>XRSimulator</string></array>
    <key>MinimumOSVersion</key><string>1.0</string>
    <key>UIDeviceFamily</key><array><integer>7</integer></array>
    <key>UIApplicationSceneManifest</key><dict>
        <key>UIApplicationSupportsMultipleScenes</key><false/>
    </dict>
</dict></plist>
PLIST
codesign --force --sign - "$app"
printf '%s\n' "$app"
