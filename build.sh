#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${AGENT_RELAY_BUILD_DIR:-$PWD/build}"
app="$out/Agent Relay.app"
mac="$app/Contents/MacOS"
mkdir -p "$mac" "$out/AppIcon.iconset" "$app/Contents/Resources"
xcrun swift Icon.swift "$out/AppIcon.iconset"
/usr/bin/iconutil -c icns "$out/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
core=(Relay.swift ChatReply.swift Confirmation.swift ClientPath.swift Database.swift Scanner.swift Dispatch.swift Monitor.swift DesktopReceipt.swift DesktopAccess.swift)
xcrun swiftc -parse-as-library "${core[@]}" Panel.swift Application.swift -o "$mac/AgentRelay"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AgentRelay</string>
<key>CFBundleIdentifier</key><string>local.agentrelay.mac</string>
<key>CFBundleName</key><string>Agent Relay</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.1.0</string>
<key>CFBundleVersion</key><string>17</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
if [[ -f Tests.swift ]]; then
    xcrun swiftc -parse-as-library "${core[@]}" DesktopChecks.swift Tests.swift -o "$out/RelayTests"
    AGENT_RELAY_TEST_BIN="$mac/AgentRelay" "$out/RelayTests"
fi
echo "$app"
