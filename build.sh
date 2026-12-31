#!/bin/bash
# 固定签名身份：这样重编译后 macOS 的屏幕录制/摄像头授权不会失效
SIGN_ID="ScreenLink Local Signing"
# 重新编译 ScreenLink.app（改完 main.swift 后跑一次即可）
set -euo pipefail
cd "$(dirname "$0")"

APP="ScreenLink.app"
SDK="$(xcrun --show-sdk-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "==> 编译中 (SDK: ${SDK})"
swiftc \
  -O -swift-version 5 \
  -target arm64-apple-macos14.0 \
  -sdk "$SDK" \
  -framework Cocoa -framework AVFoundation -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework QuartzCore \
  -o "$APP/Contents/MacOS/ScreenLink" \
  main.swift

echo "==> 签名（${SIGN_ID:-ad-hoc}）"
codesign --force --sign "${SIGN_ID:--}" --timestamp=none "$APP"

echo "==> 完成：$(pwd)/$APP"
