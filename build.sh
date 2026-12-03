#!/bin/zsh
# build.sh — builds build/ProxyRouter.app (including the Touch ID privileged helper binary)
set -e
cd "${0:A:h}"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

APP=build/ProxyRouter.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"

cp "$BIN_DIR/ProxyRouter" "$APP/Contents/MacOS/ProxyRouter"
cp "$BIN_DIR/ProxyRouterHelper" "$APP/Contents/Helpers/ProxyRouterHelper"

# Drop debug symbols so no local build paths end up inside the binaries
strip -S -x "$APP/Contents/MacOS/ProxyRouter"
strip -S -x "$APP/Contents/Helpers/ProxyRouterHelper"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/io.github.whileendless.proxyrouter.helper.plist "$APP/Contents/Resources/"

codesign -f -s - "$APP/Contents/Helpers/ProxyRouterHelper" >/dev/null 2>&1 || true
codesign -f -s - "$APP" >/dev/null 2>&1 || true

echo "Built $APP"
echo "Install with: make install   (or run directly: open $APP)"
