#!/bin/zsh
# Builds build/Suzul.app from the Swift package.
#   scripts/build-app.sh            build only
#   scripts/build-app.sh --install  also copy it to /Applications (replacing any copy there)
#
# Signing. macOS ties the Camera, Microphone and Screen Recording permissions to the app's signature. By default
# the app gets an ad-hoc signature, which changes with every build, so macOS asks for the permissions again
# after each rebuild. To keep them, sign with a certificate of your own:
#   CODESIGN_IDENTITY="<name or SHA-1 of a code-signing certificate in your keychain>" scripts/build-app.sh
# or put that line (without the script name) in a file called .local.env next to Package.swift.
set -e
cd "$(dirname "$0")/.."
[ -f .local.env ] && source .local.env

# Building needs Apple's Command Line Tools (or Xcode) with the macOS 26 SDK. Offer to install them if missing.
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swift >/dev/null 2>&1; then
  echo "Suzul is built with Apple's Command Line Tools (Swift and the macOS SDK), which are not installed."
  read -q "?Install them now? [y/N] " 2>/dev/null && { echo; xcode-select --install
    echo "Finish the installer that just opened, then run this script again."; exit 1; }
  echo; echo "Install them with: xcode-select --install"; exit 1
fi
SDK=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo 0)
if [ "${SDK%%.*}" -lt 26 ]; then
  echo "Suzul needs the macOS 26 SDK; the installed tools have $SDK."
  echo "Update them in System Settings › General › Software Update (Command Line Tools), or install the latest Xcode."
  exit 1
fi
IDENTITY="${CODESIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-io.github.omerdikyol.suzul}"
VERSION="$(cat VERSION)"

swift build -c release
APP=build/Suzul.app
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Suzul "$APP/Contents/MacOS/Suzul"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>Suzul</string>
<key>CFBundleExecutable</key><string>Suzul</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSCameraUsageDescription</key><string>Suzul reads video from your HDMI capture card.</string>
<key>NSMicrophoneUsageDescription</key><string>Suzul plays the game sound coming from your HDMI capture card.</string>
</dict></plist>
PL
if [ "$IDENTITY" = "-" ]; then codesign --force --sign - "$APP"
else codesign --force --options runtime --timestamp --entitlements Resources/Suzul.entitlements --sign "$IDENTITY" "$APP"; fi
echo "built $APP (signed: $([ "$IDENTITY" = "-" ] && echo ad-hoc || echo with your certificate))"

if [ "$1" = "--install" ]; then
  # Copy beside the old one, then swap, so a copy that is running is never half-written.
  rm -rf /Applications/.Suzul.new.app; ditto "$APP" /Applications/.Suzul.new.app
  rm -rf /Applications/.Suzul.old.app
  [ -d /Applications/Suzul.app ] && mv /Applications/Suzul.app /Applications/.Suzul.old.app
  mv /Applications/.Suzul.new.app /Applications/Suzul.app; rm -rf /Applications/.Suzul.old.app
  # Leave exactly one copy on the Mac, so opening "Suzul" can never start a stale build from this folder.
  rm -rf build
  echo "installed /Applications/Suzul.app (quit and reopen it if it was running)"
fi
