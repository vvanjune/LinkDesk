#!/bin/sh
set -eu

FLOW_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DIST_DIR="$FLOW_DIR/dist"
APP_PATH="$DIST_DIR/LinkDesk.app"
INSTALL_PATH="${LINKDESK_INSTALL_PATH:-/Applications/LinkDesk.app}"
INSTALL_TO_APPS="${LINKDESK_INSTALL_TO_APPS:-0}"
DEFAULT_SIGN_IDENTITY="LinkDesk Local Dev"
CACHE_DIR="/tmp/linkdesk-swift-cache"

for arg in "$@"; do
    case "$arg" in
        --no-install) INSTALL_TO_APPS=0 ;;
    esac
done

if [ -n "${LINKDESK_SIGN_IDENTITY:-}" ]; then
    SIGN_IDENTITY="$LINKDESK_SIGN_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$DEFAULT_SIGN_IDENTITY\""; then
    SIGN_IDENTITY="$DEFAULT_SIGN_IDENTITY"
else
    SIGN_IDENTITY="-"
fi
echo "LinkDesk codesign identity: $SIGN_IDENTITY"

mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources" "$CACHE_DIR"

swiftc -swift-version 5 -parse-as-library -O -module-cache-path "$CACHE_DIR" \
    -target arm64-apple-macosx13.0 \
    "$FLOW_DIR/macOS/Protocol.swift" \
    "$FLOW_DIR/macOS/KeyMap.swift" \
    "$FLOW_DIR/macOS/HotspotMonitor.swift" \
    "$FLOW_DIR/macOS/Discovery.swift" \
    "$FLOW_DIR/macOS/PeerTransport.swift" \
    "$FLOW_DIR/macOS/InputEngine.swift" \
    "$FLOW_DIR/macOS/LinkDeskApp.swift" \
    -o "$APP_PATH/Contents/MacOS/LinkDesk"

cp -f "$FLOW_DIR/assets/LinkDesk.icns" "$APP_PATH/Contents/Resources/LinkDesk.icns"

cat > "$APP_PATH/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDisplayName</key>
	<string>LinkDesk</string>
	<key>CFBundleExecutable</key>
	<string>LinkDesk</string>
	<key>CFBundleIconFile</key>
	<string>LinkDesk.icns</string>
	<key>CFBundleIdentifier</key>
	<string>local.linkdesk.native</string>
	<key>CFBundleName</key>
	<string>LinkDesk</string>
	<key>CFBundleShortVersionString</key>
	<string>0.5.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSLocalNetworkUsageDescription</key>
	<string>与同一局域网内的另一台电脑进行 低延迟双向键鼠共享。</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"

if [ "$INSTALL_TO_APPS" = "1" ]; then
    if pgrep -x LinkDesk >/dev/null 2>&1; then
        pkill -TERM -x LinkDesk >/dev/null 2>&1 || true
        sleep 0.3
        pkill -KILL -x LinkDesk >/dev/null 2>&1 || true
    fi
    rm -rf "$INSTALL_PATH"
    ditto "$APP_PATH" "$INSTALL_PATH"
    codesign --verify --deep --strict "$INSTALL_PATH"
    echo "LinkDesk macOS installed: $INSTALL_PATH"
fi

echo "LinkDesk macOS ready: $APP_PATH"
