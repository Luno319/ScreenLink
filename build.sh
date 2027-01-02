#!/bin/bash
# 重新编译 LunoScreenLink.app（改完 swift 源码后跑一次即可）
#
# 签名说明：
#   默认自签名（codesign -s -），零依赖。
#   想用固定证书（同一签名身份重编不会重置录屏 / 摄像头授权）时，显式指定：
#       SIGN_ID="ScreenLink Local Signing" ./build.sh
#   注意：本机取该私钥每次都要求输钥匙串密码，脚本最多等 12 秒就退回自签名。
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
SIGN_ID="${SIGN_ID:-}"    # 默认空 → 直接自签名，不碰钥匙串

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

# 默认自签名：这台机器上取固定证书的私钥会稳定弹出「输入 LunoSigning 钥匙串密码」，
# 拒绝了就会卡 12 秒再退回自签名，纯属添麻烦。要用固定身份签名时显式传：
#     SIGN_ID="ScreenLink Local Signing" ./build.sh
if [ -n "${SIGN_ID:-}" ] && [ -f "$KC" ] && security find-identity -v -p codesigning "$KC" 2>/dev/null | grep -q "$SIGN_ID"; then
  echo "==> 签名（$SIGN_ID · 固定证书，可能会弹钥匙串密码）"
  if ! sign_with_identity; then
    echo "==> 固定身份签名失败（多半是拒绝了钥匙串密码），改用自签名"
    pack
    codesign --force --sign - --timestamp=none "$APP"
  fi
else
  echo "==> 签名（自签名，不碰钥匙串，不会弹窗）"
  codesign --force --sign - --timestamp=none "$APP"
fi

rm -f "$BIN"
echo "==> 完成：$(pwd)/$APP"
echo "    $(codesign -dvv "$APP" 2>&1 | grep -E '^(Signature|Authority)' | tr '\n' ' ')"
