#!/bin/zsh
# Builds Grabwell Sidedesk and wraps it in a .app in ./build. Names and identifiers come from branding.env.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${1:-release}
source "${BRANDING_FILE:-./branding.env}"

# At most BUILD_JOBS compilers at once (default 2), at low priority, so the build doesn't take over the Mac.
JOBS="${BUILD_JOBS:-2}"
nice -n 15 swift build -c "$CONFIG" -j "$JOBS"
BIN_DIR="$(swift build -c "$CONFIG" -j "$JOBS" --show-bin-path)"
APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
cp "$BIN_DIR/SidedeskApp" "$APP/Contents/MacOS/$EXECUTABLE_NAME"
cp "$BIN_DIR/sidedesk" "$APP/Contents/Helpers/$COMMAND_NAME"
# No debug or local symbols in what ships (they would carry build paths); done before signing.
strip -S -x "$APP/Contents/MacOS/$EXECUTABLE_NAME" "$APP/Contents/Helpers/$COMMAND_NAME"
cp THIRD-PARTY-NOTICES.md LICENSE "$APP/Contents/Resources/"

[ -f Packaging/AppIcon.icns ] || { swift scripts/make-icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset -o Packaging/AppIcon.icns; }
cp Packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

xml() { print -r -- "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleDisplayName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID")</string>
  <key>CFBundleExecutable</key><string>$(xml "$EXECUTABLE_NAME")</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleShortVersionString</key><string>$(xml "$VERSION")</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <key>LSUIElement</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>$(xml "${COPYRIGHT:-}")</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Signing: the self-signed "Grabwell Utilities" certificate when this Mac has it (the app keeps its macOS permissions
# across updates), otherwise ad hoc.
SIGN_DIR="${GRABWELL_SIGNING_DIR:-$HOME/.grabwell-signing}"
SIGN_KC="$HOME/Library/Keychains/grabwell-signing.keychain-db"
if [ -f "$SIGN_DIR/keychain-password.txt" ] && [ -f "$SIGN_KC" ]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password.txt")" "$SIGN_KC"
  SIGN_ARGS=(--keychain "$SIGN_KC" --sign "Grabwell Utilities")
else
  SIGN_ARGS=(--sign -)
fi
codesign --force "${SIGN_ARGS[@]}" -i "$BUNDLE_ID.cli" "$APP/Contents/Helpers/$COMMAND_NAME" >/dev/null
codesign --force "${SIGN_ARGS[@]}" "$APP" >/dev/null
echo "built $APP"
