#!/bin/bash
# 重新编译 ScreenLink.app（改完 swift 源码后跑一次即可）
#
# 签名说明：
#   默认自签名（codesign -s -），零依赖。
#   想避免「每次重编都要重新授权录屏」，可先造一个固定证书，再用环境变量指定：
#       SIGN_ID="ScreenLink Local Signing" ./build.sh
#   用固定证书时钥匙串可能弹一次密码（点「始终允许」）；本脚本最多等 45 秒，
#   等不到就自动退回自签名，不会把编译卡死。
set -euo pipefail
cd "$(dirname "$0")"

APP="ScreenLink.app"
BIN="/tmp/screenlink-build.bin"
SDK="$(xcrun --show-sdk-path)"

pack() { # 用现成的二进制重新装成 .app
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  cp Info.plist "$APP/Contents/Info.plist"
  [ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
  cp "$BIN" "$APP/Contents/MacOS/ScreenLink"
  chmod +x "$APP/Contents/MacOS/ScreenLink"
}

echo "==> 编译中 (SDK: ${SDK})"
swiftc \
  -O -swift-version 5 \
  -target arm64-apple-macos14.0 \
  -sdk "$SDK" \
  -framework Cocoa -framework AVFoundation -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework QuartzCore -framework Carbon -framework CoreImage \
  -o "$BIN" \
  $(ls *.swift)

pack

# 默认就用本机固定证书签名：同一身份重编不会重置「屏幕录制 / 摄像头」授权
if [ -z "${SIGN_ID:-}" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q "ScreenLink Local Signing"; then
  SIGN_ID="ScreenLink Local Signing"
fi

if [ -n "${SIGN_ID:-}" ]; then
  echo "==> 签名（${SIGN_ID}）"
  codesign --force --sign "$SIGN_ID" --timestamp=none "$APP" &
  SIGN_PID=$!
  WAITED=0
  while kill -0 "$SIGN_PID" 2>/dev/null && [ "$WAITED" -lt 45 ]; do
    sleep 1
    WAITED=$((WAITED + 1))
  done
  if kill -0 "$SIGN_PID" 2>/dev/null; then
    echo "==> 钥匙串在等密码（超过 45 秒），改用自签名"
    kill -9 "$SIGN_PID" 2>/dev/null || true
    pack
    codesign --force --sign - --timestamp=none "$APP"
  else
    if ! wait "$SIGN_PID"; then
      echo "==> 固定身份签名失败，改用自签名"
      pack
      codesign --force --sign - --timestamp=none "$APP"
    fi
  fi
else
  echo "==> 签名（自签名）"
  codesign --force --sign - --timestamp=none "$APP"
fi

rm -f "$BIN"
echo "==> 完成：$(pwd)/$APP"
echo "    $(codesign -dvv "$APP" 2>&1 | grep -E '^(Signature|Authority)' | tr '\n' ' ')"
