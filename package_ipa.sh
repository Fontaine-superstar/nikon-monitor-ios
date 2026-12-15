#!/bin/zsh
# Builds an unsigned, arm64 Release .ipa named "Nikon monitor <CFBundleShortVersionString>.ipa".
# Usage: ./package_ipa.sh
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Z30Monitor/Info.plist)
IPA="build/Nikon monitor ${VERSION}.ipa"

xcodebuild -project Z30Monitor.xcodeproj -scheme Z30Monitor \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -configuration Release -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  clean build >/tmp/z30_ipa_build.log 2>&1 \
  || { grep -E "error:|BUILD FAILED" /tmp/z30_ipa_build.log | sort -u; exit 1; }

APP="build/dd/Build/Products/Release-iphoneos/Z30Monitor.app"
rm -rf build/ipa "$IPA"
mkdir -p build/ipa/Payload
cp -R "$APP" build/ipa/Payload/
(cd build/ipa && zip -qry "../Nikon monitor ${VERSION}.ipa" Payload)

echo "built: ${IPA}"
ls -lh "$IPA"
