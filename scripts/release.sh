#!/bin/zsh
# Builds the download: build/dist/Suzul-<version>.dmg, signed with a Developer ID, notarized and stapled, so it
# opens without a warning on any Mac. Needs a "Developer ID Application" certificate in the keychain and
# notarytool credentials stored once with:
#   xcrun notarytool store-credentials <profile> --apple-id <you> --team-id <team>
# Profile name: NOTARY_PROFILE (default fener-notary). Upload the .dmg to a GitHub release afterwards.
set -e
cd "$(dirname "$0")/.."
VERSION=$(cat VERSION)
PROFILE=${NOTARY_PROFILE:-fener-notary}
ID=${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep '"Developer ID Application:' | head -1 | awk '{print $2}')}
[ -n "$ID" ] || { echo "release: needs a Developer ID Application certificate" >&2; exit 1; }

CODESIGN_IDENTITY=$ID scripts/build-app.sh
APP=build/Suzul.app; DIST=build/dist; mkdir -p $DIST

# 1. Notarize and staple the app itself, so it also opens cleanly once copied out of the disk image.
ditto -c -k --keepParent $APP $DIST/Suzul.zip
xcrun notarytool submit $DIST/Suzul.zip --keychain-profile "$PROFILE" --wait
xcrun stapler staple $APP; rm $DIST/Suzul.zip

# 2. The disk image: the app beside an Applications shortcut. Signed, notarized and stapled too.
DMG=$DIST/Suzul-$VERSION.dmg; STAGE=build/dmg
rm -rf $STAGE $DMG; mkdir -p $STAGE
ditto $APP $STAGE/Suzul.app; ln -s /Applications $STAGE/Applications
hdiutil create -quiet -volname Suzul -srcfolder $STAGE -fs HFS+ -format ULFO -ov $DMG; rm -rf $STAGE
codesign --force --timestamp --sign "$ID" $DMG
xcrun notarytool submit $DMG --keychain-profile "$PROFILE" --wait
xcrun stapler staple $DMG
spctl --assess --type open --context context:primary-signature --verbose $DMG
(cd $DIST && shasum -a 256 ${DMG:t} > ${DMG:t}.sha256)
echo "release: $DMG"
