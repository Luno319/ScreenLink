#!/bin/bash
# 重新编译 LunoScreenLink.app（改完 swift 源码后跑一次即可）
#
# 签名说明：
#   默认自签名（codesign -s -），零依赖。
#   想避免「每次重编都要重新授权录屏」，可先造一个固定证书，再用环境变量指定：
#       SIGN_ID="ScreenLink Local Signing" ./build.sh
#   用固定证书时钥匙串可能弹一次密码（点「始终允许」）；本脚本最多等 45 秒，
#   等不到就自动退回自签名，不会把编译卡死。
set -euo pipefail
cd "$(dirname "$0")"

APP="LunoScreenLink.app"
BIN="/tmp/screenlink-build.bin"
SDK="$(xcrun --show-sdk-path)"

pack() { # 用现成的二进制重新装成 .app
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  cp Info.plist "$APP/Contents/Info.plist"
  [ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
  cp "$BIN" "$APP/Contents/MacOS/LunoScreenLink"
  chmod +x "$APP/Contents/MacOS/LunoScreenLink"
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

# 签名：优先用本机固定证书，保证「同一身份重编不会重置屏幕录制 / 摄像头授权」。
# 证书放在专用钥匙串 LunoSigning.keychain-db 里（密码 slsign），
# 签名期间临时把该钥匙串排到搜索列表首位，避免 codesign 去 login 钥匙串取私钥而弹密码框。
KC="$HOME/Library/Keychains/LunoSigning.keychain-db"
SIGN_ID="${SIGN_ID:-ScreenLink Local Signing}"

sign_with_identity() {
  security unlock-keychain -p slsign "$KC" >/dev/null 2>&1 || true
  OLD_LIST=$(security list-keychains -d user | tr -d '"' | xargs)
  security list-keychains -d user -s "$KC" /Library/Keychains/System.keychain
  # 有些 macOS 版本上 codesign 取私钥会弹「输入钥匙串密码」并一直等，这里最多等 12 秒
  codesign --force --sign "$SIGN_ID" --timestamp=none "$APP" &
  CS_PID=$!
  WAITED=0
  while kill -0 "$CS_PID" 2>/dev/null && [ "$WAITED" -lt 12 ]; do
    sleep 1
    WAITED=$((WAITED + 1))
  done
  if kill -0 "$CS_PID" 2>/dev/null; then
    kill -9 "$CS_PID" 2>/dev/null || true
    # shellcheck disable=SC2086
    security list-keychains -d user -s $OLD_LIST /Library/Keychains/System.keychain
    return 1
  fi
  wait "$CS_PID"
  RC=$?
  # shellcheck disable=SC2086
  security list-keychains -d user -s $OLD_LIST /Library/Keychains/System.keychain
  return $RC
}

if [ -f "$KC" ] && security find-identity -v -p codesigning "$KC" 2>/dev/null | grep -q "$SIGN_ID"; then
  echo "==> 签名（$SIGN_ID · 固定证书）"
  if ! sign_with_identity; then
    echo "==> 固定身份签名失败，改用自签名"
    pack
    codesign --force --sign - --timestamp=none "$APP"
  fi
else
  echo "==> 签名（自签名）"
  codesign --force --sign - --timestamp=none "$APP"
fi

rm -f "$BIN"
echo "==> 完成：$(pwd)/$APP"
echo "    $(codesign -dvv "$APP" 2>&1 | grep -E '^(Signature|Authority)' | tr '\n' ' ')"
