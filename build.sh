#!/bin/zsh
# Builds "Background Sounds Toggle.app" (Apple silicon + Intel, macOS 13+) next to this script.
#
#   ./build.sh              build, ad-hoc signed (fine for your own Mac; Command Line Tools are enough)
#   ./build.sh --install    build, copy to ~/Applications and launch
#   ./build.sh --release    archive with Xcode, sign with your Developer ID, notarize with Apple,
#                           and write "Background-Sounds-Toggle.zip", ready to share
#
# --release needs Xcode, signed in (Xcode › Settings › Apple Accounts) to the team set as
# DEVELOPMENT_TEAM in BackgroundSoundsToggle.xcodeproj. Xcode manages the certificate and the
# notarization upload itself: no passwords or keychain setup.
set -euo pipefail
cd "${0:A:h}"

APP="Background Sounds Toggle.app"
EXE="Background Sounds Toggle"
ZIP="Background-Sounds-Toggle.zip"
MIN_MACOS="13.0"
MODE="${1:-}"

BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

if [[ "$MODE" == "--release" ]]; then
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
  PROJECT=BackgroundSoundsToggle.xcodeproj
  SCHEME=BackgroundSoundsToggle
  TEAM=$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release -showBuildSettings 2>/dev/null \
         | awk '$1 == "DEVELOPMENT_TEAM" {print $3; exit}')
  [[ -n "$TEAM" ]] || { echo "Set DEVELOPMENT_TEAM in $PROJECT first." >&2; exit 1; }

  echo "Archiving…"
  xcodebuild -quiet -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$BUILD/dd" \
    -archivePath "$BUILD/app.xcarchive" archive CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-

  cat > "$BUILD/export.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$TEAM</string>
  <key>destination</key><string>upload</string>
</dict></plist>
EOF
  echo "Signing with your Developer ID and uploading to Apple for notarization…"
  xcodebuild -quiet -exportArchive -archivePath "$BUILD/app.xcarchive" \
    -exportOptionsPlist "$BUILD/export.plist" -exportPath "$BUILD/upload" -allowProvisioningUpdates

  echo "Waiting for Apple to notarize it (usually a few minutes)…"
  for i in {1..60}; do
    if xcodebuild -exportNotarizedApp -archivePath "$BUILD/app.xcarchive" \
         -exportPath "$BUILD/notarized" >"$BUILD/notarize.log" 2>&1; then
      break
    fi
    (( i == 60 )) && { echo "Not notarized after 30 minutes:" >&2; tail -20 "$BUILD/notarize.log" >&2; exit 1; }
    sleep 30
  done

  rm -rf "$APP" "$ZIP"
  ditto "$BUILD/notarized/$APP" "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose "$APP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Ready to share: $PWD/$ZIP"
  exit 0
fi

# --- local build: compile a universal binary with swiftc ---
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos$MIN_MACOS" main.swift -o "$BUILD/$EXE-$arch" \
    -framework AppKit -framework ServiceManagement 2>&1 \
    | grep -v -e "libswiftCompatibilityPacks" || true   # harmless: that library has no x86_64 slice
  [[ -f "$BUILD/$EXE-$arch" ]] || { echo "Build failed for $arch" >&2; exit 1; }
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
lipo -create "$BUILD/$EXE-arm64" "$BUILD/$EXE-x86_64" -output "$APP/Contents/MacOS/$EXE"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $PWD/$APP"

if [[ "$MODE" == "--install" ]]; then
  pkill -f "$APP/Contents/MacOS/" 2>/dev/null || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/"$APP"
  cp -R "$APP" ~/Applications/
  open ~/Applications/"$APP"
  echo "Installed to ~/Applications and launched"
fi
