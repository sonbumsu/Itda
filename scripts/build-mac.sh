#!/bin/bash
# Xcode 없이 Command Line Tools만으로 맥 앱(Itda.app)과 테스트 도구를 빌드한다.
#   ./scripts/build-mac.sh          # release
#   ./scripts/build-mac.sh debug
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
# iCloud 폴더 안에서는 확장 속성 때문에 코드 서명이 실패하고,
# 동기화 중에 파일이 바뀌어 빌드가 깨질 수 있어서 바깥 폴더에서 빌드한다.
OUT="${ITDA_BUILD_DIR:-$HOME/Library/Caches/Itda/build}"
SRC="$OUT/src"
APP="$OUT/Itda.app"

rm -rf "$SRC"
mkdir -p "$SRC"
cp -R Shared Mac Tests Tools Vendor "$SRC/"

ARCH="$(uname -m)"
FLAGS=(-target "$ARCH-apple-macos14.0" -parse-as-library -swift-version 5)
if [ "$CONFIG" = "release" ]; then FLAGS+=(-O); else FLAGS+=(-Onone); fi

echo "▶ Itda.app 빌드 ($CONFIG)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc "${FLAGS[@]}" \
  -import-objc-header "$SRC/Mac/Bridging/CGVirtualDisplay.h" \
  "$SRC"/Shared/*.swift "$SRC"/Mac/*.swift "$SRC"/Vendor/LighthouseSDK/*.swift \
  -framework CoreGraphics -framework ScreenCaptureKit -framework VideoToolbox \
  -o "$APP/Contents/MacOS/Itda"
mkdir -p "$APP/Contents/Resources"
cp "$SRC/Mac/Web/viewer.html" "$APP/Contents/Resources/"
cp "$SRC/Mac/AppIcon.icns" "$APP/Contents/Resources/"
sed -e 's/$(EXECUTABLE_NAME)/Itda/' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.sonbumsu.itda.host/' \
    Mac/Info.plist > "$APP/Contents/Info.plist"
xattr -cr "$APP"
# 이 맥 전용 인증서로 서명해서, 다시 빌드해도 화면 기록·손쉬운 사용 권한이 유지되게 한다.
source scripts/signing.sh
itda_sign "$APP" com.sonbumsu.itda.host

echo "▶ 테스트 도구 빌드"
swiftc "${FLAGS[@]}" "$SRC"/Shared/*.swift "$SRC/Tests/SelfTest.swift" \
  "$SRC/Mac/VideoEncoder.swift" "$SRC/Mac/InputInjector.swift" \
  "$SRC/Mac/ViewerTransport.swift" "$SRC/Mac/WebSocket.swift" "$SRC/Mac/WebServer.swift" "$SRC/Mac/JPEGEncoder.swift" "$SRC/Mac/FrameDiff.swift" "$SRC/Mac/BrowserEncoder.swift" "$SRC/Mac/PINGuard.swift" \
  -framework VideoToolbox -o "$OUT/selftest"
swiftc "${FLAGS[@]}" "$SRC"/Shared/*.swift "$SRC/Tools/Probe.swift" -framework VideoToolbox -o "$OUT/probe"

echo "✅ 완료"
echo "   앱:     $APP"
echo "   테스트: $OUT/selftest"
echo "   probe:  $OUT/probe"
