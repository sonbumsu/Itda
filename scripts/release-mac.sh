#!/bin/bash
# 배포용 맥 앱 zip을 만든다: Apple Silicon + Intel 유니버설, 임시(ad-hoc) 서명.
#   ./scripts/release-mac.sh      → dist/Itda-<버전>.zip
# 내 맥에서 쓰는 앱(~/Library/Caches/Itda/build/Itda.app)은 건드리지 않는다.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Mac/Info.plist)"
# iCloud 폴더 안에서는 확장 속성 때문에 서명이 실패할 수 있어서 바깥 임시 폴더에서 만든다.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/src"
APP="$WORK/Itda.app"
mkdir -p "$SRC"
cp -R Shared Mac Vendor "$SRC/"

BINARIES=()
for ARCH in arm64 x86_64; do
  echo "▶ 컴파일: $ARCH"
  swiftc -target "$ARCH-apple-macos14.0" -parse-as-library -swift-version 5 -O \
    -import-objc-header "$SRC/Mac/Bridging/CGVirtualDisplay.h" \
    "$SRC"/Shared/*.swift "$SRC"/Mac/*.swift "$SRC"/Vendor/LighthouseSDK/*.swift \
    -framework CoreGraphics -framework ScreenCaptureKit -framework VideoToolbox \
    -o "$WORK/Itda-$ARCH"
  BINARIES+=("$WORK/Itda-$ARCH")
done

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/Itda"
cp "$SRC/Mac/Web/viewer.html" "$APP/Contents/Resources/"
cp "$SRC/Mac/AppIcon.icns" "$APP/Contents/Resources/"
sed -e 's/$(EXECUTABLE_NAME)/Itda/' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.sonbumsu.itda.host/' \
    Mac/Info.plist > "$APP/Contents/Info.plist"
xattr -cr "$APP"
codesign --force --sign - --identifier com.sonbumsu.itda.host "$APP"
codesign --verify --strict "$APP"

mkdir -p dist
ZIP="dist/Itda-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "✅ $ZIP ($(lipo -archs "$APP/Contents/MacOS/Itda"))"
shasum -a 256 "$ZIP"
