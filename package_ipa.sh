#!/bin/zsh
# Builds an unsigned, arm64 Release .ipa and delivers it to the iCloud folder.
#
# Version rule (automatic every run):
#   ./package_ipa.sh            bump patch  (1.0.4 -> 1.0.5), CFBundleVersion +1, build, deliver
#   ./package_ipa.sh --minor    bump minor  (1.0.4 -> 1.1.0)
#   ./package_ipa.sh --major    bump major  (1.0.4 -> 2.0.0)
#   ./package_ipa.sh --no-bump  keep the version, still CFBundleVersion +1
#   ./package_ipa.sh --version 1.2.3   set an explicit version (CFBundleVersion +1)
#
# The version lives in Z30Monitor/Info.plist (CFBundleShortVersionString / CFBundleVersion).
# The script keeps generate_project.py, project.pbxproj (MARKETING/CURRENT_PROJECT_VERSION)
# in sync so regenerating the project never reverts it.
#
# Output (same file in two places):
#   build/Nikon monitor <version>.ipa
#   $IPA_OUT_DIR/Nikon monitor <version>.ipa
#   IPA_OUT_DIR defaults to ~/Library/Mobile Documents/com~apple~CloudDocs/Downloads/未命名文件夹
set -euo pipefail
cd "$(dirname "$0")"

OUT_DIR="${IPA_OUT_DIR:-$HOME/Library/Mobile Documents/com~apple~CloudDocs/Downloads/未命名文件夹}"
PLIST="Z30Monitor/Info.plist"

MODE="patch"
case "${1:-}" in
  --minor) MODE="minor" ;;
  --major) MODE="major" ;;
  --no-bump) MODE="none" ;;
  --version) MODE="explicit"; EXPLICIT="${2:?--version needs a value like 1.2.3}" ;;
  "") ;;
  *) echo "usage: $0 [--minor|--major|--no-bump|--version X.Y.Z]" >&2; exit 2 ;;
esac

CUR=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$PLIST")
BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$PLIST")
BUILD=$(( ${BUILD:-0} + 1 ))

if [[ "$MODE" == "none" ]]; then
  VERSION="$CUR"
elif [[ "$MODE" == "explicit" ]]; then
  VERSION="$EXPLICIT"
else
  IFS='.' read -r MA MI PA <<< "$CUR"
  MA=${MA:-0}; MI=${MI:-0}; PA=${PA:-0}
  case "$MODE" in
    major) MA=$((MA+1)); MI=0; PA=0 ;;
    minor) MI=$((MI+1)); PA=0 ;;
    patch) PA=$((PA+1)) ;;
  esac
  VERSION="${MA}.${MI}.${PA}"
fi

echo "version: ${CUR} (build ${BUILD}) -> ${VERSION} (build ${BUILD})"
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString ${VERSION}" "$PLIST"
/usr/libexec/PlistBuddy -c "Set CFBundleVersion ${BUILD}" "$PLIST"
# Keep the generator and the generated project in step with Info.plist.
python3 - "$VERSION" "$BUILD" <<'PY'
import re, sys
ver, build = sys.argv[1], sys.argv[2]
g = "generate_project.py"
s = open(g, encoding="utf-8").read()
s = re.sub(r'"MARKETING_VERSION": "[^"]*"', f'"MARKETING_VERSION": "{ver}"', s)
s = re.sub(r'"CURRENT_PROJECT_VERSION": "[^"]*"', f'"CURRENT_PROJECT_VERSION": "{build}"', s)
open(g, "w", encoding="utf-8").write(s)
p = "Z30Monitor.xcodeproj/project.pbxproj"
s = open(p, encoding="utf-8").read()
s = re.sub(r'"MARKETING_VERSION": "[^"]*"', f'"MARKETING_VERSION": "{ver}"', s)
s = re.sub(r'"CURRENT_PROJECT_VERSION": "[^"]*"', f'"CURRENT_PROJECT_VERSION": "{build}"', s)
open(p, "w", encoding="utf-8").write(s)
PY

IPA_NAME="Nikon monitor ${VERSION}.ipa"
IPA="build/${IPA_NAME}"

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
(cd build/ipa && zip -qry "../${IPA_NAME}" Payload)

echo "built: ${IPA}"
ls -lh "$IPA"

# Deliver to iCloud (the canonical hand-over folder). Keep the local copy too.
if mkdir -p "$OUT_DIR" 2>/dev/null && cp "$IPA" "$OUT_DIR/${IPA_NAME}" 2>/dev/null; then
  echo "delivered: ${OUT_DIR}/${IPA_NAME}"
else
  echo "WARN: could not write to ${OUT_DIR} (sandbox?); local copy kept at ${IPA}" >&2
fi
