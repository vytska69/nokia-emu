#!/bin/bash
# Build the app and pack it as an IPA that is not signed; AltStore signs it.
#   ios/build-ipa.sh FRAMEWORKS OUT [BUILD_NUMBER]     needs Xcode and xcodegen; FRAMEWORKS comes from ios/scripts/build-ios.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
FRAMEWORKS=$(cd "$1" && pwd); mkdir -p "$2"; OUT=$(cd "$2" && pwd)
rm -rf "$HERE/Frameworks" "$OUT/Payload" "$OUT/NokiaEmu.ipa"
mkdir "$HERE/Frameworks"
cp -R "$FRAMEWORKS"/Nokia*.framework "$HERE/Frameworks/"
(cd "$HERE" && xcodegen generate --quiet)
xcodebuild -project "$HERE/NokiaEmu.xcodeproj" -scheme NokiaEmu -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath "$OUT/xcode" CURRENT_PROJECT_VERSION="${3:-1}" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
  build > "$OUT/xcode.log" 2>&1 || { grep -E "error:|warning: unre|\*\* BUILD" "$OUT/xcode.log" | sort -u | head -80; exit 1; }
APP=$OUT/xcode/Build/Products/Release-iphoneos/NokiaEmu.app
# what a wrong build would show
for f in Engine JIT TCTI; do
  b=$APP/Frameworks/Nokia$f.framework/Nokia$f
  [ -f "$b" ] || { echo "missing: $b" >&2; exit 1; }
  lipo -archs "$b" | grep -qx arm64 || { echo "$b: not arm64" >&2; exit 1; }
done
if find "$APP" -type f | grep -iE '\.(fpsx|rofs|rpkg|sisx?|img|bin|key|c00|v[0-9]+)$'; then echo "phone software in the app" >&2; exit 1; fi
mkdir "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
(cd "$OUT" && zip -qry -X NokiaEmu.ipa Payload && rm -rf Payload)
plutil -p "$APP/Info.plist"
unzip -l "$OUT/NokiaEmu.ipa"
