#!/bin/zsh
# Builds "Background Sounds Toggle.app" (Apple silicon + Intel, macOS 13+) next to this script.
#
#   ./build.sh              build, ad-hoc signed (fine for your own Mac; Command Line Tools are enough)
#   ./build.sh --install    build, copy to ~/Applications and launch (quitting any running copy first)
#   ./build.sh --release    archive with Xcode, sign with your Developer ID, notarize with Apple,
#                           and write "Background-Sounds-Toggle.zip", ready to share
#
# --release needs Xcode, signed in (Xcode › Settings › Apple Accounts) to the team set as
# DEVELOPMENT_TEAM in BackgroundSoundsToggle.xcodeproj. Xcode manages the certificate and the
# notarization upload itself: no passwords or keychain setup. The archive, with debug symbols for
# reading crash reports, is kept in build/.
set -euo pipefail
cd "${0:A:h}"

APP="Background Sounds Toggle.app"
EXE="Background Sounds Toggle"
ZIP="Background-Sounds-Toggle.zip"
MIN_MACOS="13.0"
MODE="${1:-}"

case "$MODE" in
  ""|--install|--release) ;;
  *) echo "Unknown option '$MODE'. Usage: ./build.sh [--install | --release]" >&2; exit 2 ;;
esac

BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

# Full Xcode's Developer folder: $DEVELOPER_DIR, else the one chosen with xcode-select,
# else /Applications/Xcode.app. Command Line Tools alone don't count (no xcodebuild).
find_xcode() {
  local dir
  for dir in "${DEVELOPER_DIR:-}" "$(xcode-select -p 2>/dev/null || true)" /Applications/Xcode.app/Contents/Developer; do
    if [[ -n "$dir" && -x "$dir/usr/bin/xcodebuild" && -d "$dir/Platforms/MacOSX.platform" ]]; then
      echo "$dir"
      return 0
    fi
  done
  return 1
}

if [[ "$MODE" == "--release" ]]; then
  if ! DEVELOPER_DIR=$(find_xcode); then
    echo "--release needs Xcode. Install it from the App Store, or set DEVELOPER_DIR to its Contents/Developer folder." >&2
    exit 1
  fi
  export DEVELOPER_DIR
  PROJECT=BackgroundSoundsToggle.xcodeproj
  SCHEME=BackgroundSoundsToggle

  if ! SETTINGS=$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release -showBuildSettings 2>&1); then
    echo "Xcode couldn't read $PROJECT:" >&2
    print -r -- "$SETTINGS" | tail -5 >&2
    exit 1
  fi
  TEAM=$(print -r -- "$SETTINGS" | awk '$1 == "DEVELOPMENT_TEAM" {print $3; exit}')
  [[ -n "$TEAM" ]] || { echo "Set DEVELOPMENT_TEAM in $PROJECT first." >&2; exit 1; }
  VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
  ARCHIVE="build/Background Sounds Toggle $VERSION.xcarchive"

  echo "Archiving version $VERSION…"
  mkdir -p build
  rm -rf "$ARCHIVE"
  xcodebuild -quiet -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$BUILD/dd" \
    -archivePath "$ARCHIVE" archive CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-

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
  xcodebuild -quiet -exportArchive -archivePath "$ARCHIVE" \
    -exportOptionsPlist "$BUILD/export.plist" -exportPath "$BUILD/upload" -allowProvisioningUpdates

  echo "Waiting for Apple to notarize it (usually a few minutes)…"
  deadline=$(( SECONDS + 1800 ))
  until xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$BUILD/notarized" >"$BUILD/notarize.log" 2>&1; do
    if grep -qi "notarization failed" "$BUILD/notarize.log"; then
      echo "Apple rejected the app:" >&2
      cat "$BUILD/notarize.log" >&2
      exit 1
    fi
    if (( SECONDS >= deadline )); then
      echo "Still not notarized after 30 minutes. Xcode's last report:" >&2
      tail -20 "$BUILD/notarize.log" >&2
      exit 1
    fi
    note=$(grep -i -m1 "error" "$BUILD/notarize.log" | sed -E 's/.*error: *//' | cut -c1-120 || true)
    echo "  not ready yet${note:+ ($note)}; checking again in 30 s"
    sleep 30
  done

  rm -rf "$APP" "$ZIP"
  ditto "$BUILD/notarized/$APP" "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose "$APP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Ready to share: $PWD/$ZIP"
  echo "Archive with debug symbols: $PWD/$ARCHIVE"
  exit 0
fi

# --- local build: compile a universal binary with swiftc ---
for arch in arm64 x86_64; do
  if ! swiftc -O -target "$arch-apple-macos$MIN_MACOS" main.swift -o "$BUILD/$EXE-$arch" \
       -framework AppKit -framework ServiceManagement 2>"$BUILD/swiftc-$arch.log"; then
    cat "$BUILD/swiftc-$arch.log" >&2
    echo "Build failed for $arch" >&2
    exit 1
  fi
  # Show warnings, except a known harmless one: that library has no x86_64 slice and isn't used.
  grep -v -E "ignoring file '.*/libswiftCompatibilityPacks\.a'" "$BUILD/swiftc-$arch.log" >&2 || true
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
lipo -create "$BUILD/$EXE-arm64" "$BUILD/$EXE-x86_64" -output "$APP/Contents/MacOS/$EXE"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $PWD/$APP"

if [[ "$MODE" == "--install" ]]; then
  # Quit any running copy, wherever it's installed, and wait for it to exit so `open`
  # launches the new one instead of bringing the old one forward.
  pattern="/Contents/MacOS/$EXE\$"
  pkill -f "$pattern" 2>/dev/null || true
  for _ in {1..50}; do
    pgrep -f "$pattern" >/dev/null || break
    sleep 0.1
  done
  mkdir -p ~/Applications
  rm -rf ~/Applications/"$APP"
  cp -R "$APP" ~/Applications/
  open ~/Applications/"$APP"
  echo "Installed to ~/Applications and launched"
fi
