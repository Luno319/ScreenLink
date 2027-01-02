#!/bin/bash
# 一键装好「无线接收」所需的后端：
#   Homebrew 的 gstreamer + libplist → 编译 UxPlay → 装到 /opt/homebrew/bin/uxplay
# 装完之后 LunoScreenLink 的「无线接收」按钮就能用（它按这个顺序找 uxplay：
#   App 内置 Resources → /opt/homebrew/bin → /usr/local/bin → PATH）
set -euo pipefail

SRC="${UXPLAY_SRC:-/tmp/UxPlay}"
VERSION="${UXPLAY_REF:-master}"

echo "==> 1/4 安装依赖（gstreamer / libplist / cmake / pkgconf）"
brew install cmake pkgconf gstreamer libplist

echo "==> 2/4 取 UxPlay 源码到 $SRC"
if [ ! -d "$SRC/.git" ]; then
  GIT_SSH_COMMAND="ssh -o StrictHostKeyChecking=accept-new" \
    git clone --depth 1 https://github.com/FDH2/UxPlay.git "$SRC"
fi

echo "==> 3/4 编译"
export PATH="/opt/homebrew/bin:$PATH"
cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release
cmake --build "$SRC/build" -j"$(sysctl -n hw.ncpu)"

echo "==> 4/4 安装到 /opt/homebrew/bin/uxplay"
install -m 755 "$SRC/build/uxplay" /opt/homebrew/bin/uxplay
/opt/homebrew/bin/uxplay -h 2>&1 | grep -m1 UxPlay
echo "==> 完成。回到 LunoScreenLink 点「无线接收」，iPad 屏幕镜像里会出现 LunoScreenLink"
