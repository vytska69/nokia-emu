#!/bin/bash
# Build the app and pack it as an IPA that is not signed; AltStore signs it.
#   ios/build-ipa.sh FRAMEWORKS OUT [BUILD_NUMBER [COMMIT]]     needs Xcode and xcodegen; FRAMEWORKS comes from ios/scripts/build-ios.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
FRAMEWORKS=$(cd "$1" && pwd); mkdir -p "$2"; OUT=$(cd "$2" && pwd)
rm -rf "$HERE/Frameworks" "$OUT/Payload" "$OUT/NokiaEmu.ipa"
mkdir "$HERE/Frameworks"
cp -R "$FRAMEWORKS"/Nokia*.framework "$HERE/Frameworks/"
(cd "$HERE" && xcodegen generate --quiet)
xcodebuild -project "$HERE/NokiaEmu.xcodeproj" -scheme NokiaEmu -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath "$OUT/xcode" CURRENT_PROJECT_VERSION="${3:-1}" MARKETING_VERSION="0.2.${3:-1}" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
  build > "$OUT/xcode.log" 2>&1 || { grep -E "error:|warning: unre|\*\* BUILD" "$OUT/xcode.log" | sort -u | head -80; exit 1; }
APP=$OUT/xcode/Build/Products/Release-iphoneos/NokiaEmu.app
# what a wrong build would show
for f in Engine JIT TCTI; do
  b=$APP/Frameworks/Nokia$f.framework/Nokia$f
  [ -f "$b" ] || { echo "missing: $b" >&2; exit 1; }
  lipo -archs "$b" | grep -qx arm64 || { echo "$b: not arm64" >&2; exit 1; }
done
printf '\n\nThis build: number %s, commit %s\n' "${3:-1}" "${4:-unknown}" >> "$APP/Licenses/README.txt"
# Can it be signed? A copy gets a signature without an identity and what AltStore adds for JIT, get-task-allow; the IPA stays unsigned.
rm -rf "$OUT/signed"; mkdir "$OUT/signed"; cp -R "$APP" "$OUT/signed/"
plutil -create xml1 "$OUT/signed/rights.plist"; plutil -insert get-task-allow -bool YES "$OUT/signed/rights.plist"
for f in "$OUT"/signed/NokiaEmu.app/Frameworks/*.framework; do codesign -f -s - "$f"; done
codesign -f -s - --entitlements "$OUT/signed/rights.plist" "$OUT/signed/NokiaEmu.app"
codesign --verify --deep --strict --verbose=2 "$OUT/signed/NokiaEmu.app"
mkdir "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
(cd "$OUT" && zip -qry -X NokiaEmu.ipa Payload && rm -rf Payload)
