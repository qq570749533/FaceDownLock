#!/bin/bash
# FaceDownLock 构建脚本
# 直接用 clang 编单切片 arm64e dylib，再手搓 deb。
# 不用 Theos / Logos，不链接 CydiaSubstrate —— rootless / roothide（/var/jb、.jbroot）下都能加载。
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(awk '/^Version:/{print $2}' control)
ARCH=arm64e
OUT="com.facedowntolock_${VERSION}_iphoneos-arm64e.deb"

rm -rf build
mkdir -p build/root/Library/MobileSubstrate/DynamicLibraries build/root/DEBIAN

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
echo "SDK: $SDK"

xcrun --sdk iphoneos clang \
  -dynamiclib -arch ${ARCH} -miphoneos-version-min=15.0 \
  -fobjc-arc -fblocks -O2 -fvisibility=hidden \
  -isysroot "$SDK" \
  -framework Foundation -framework UIKit -framework CoreMotion \
  -install_name "@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/FaceDownLock.dylib" \
  -o build/FaceDownLock.dylib \
  FaceDownLock.m

strip -x build/FaceDownLock.dylib
# 系统 codesign ad-hoc SHA256 代替 ldid -S（无 entitlements）
codesign -f -s - --digest-algorithm sha256 -i FaceDownLock.dylib build/FaceDownLock.dylib
chmod 755 build/FaceDownLock.dylib

cp build/FaceDownLock.dylib FaceDownLock.plist build/root/Library/MobileSubstrate/DynamicLibraries/
cp control build/root/DEBIAN/control
chmod 644 build/root/DEBIAN/control
chmod 755 build/root/DEBIAN

# 免 dpkg-deb：tar(xz -9, root:root) + 手写 ar，输出到仓库根目录，文件名不变
STAGE_DIR=build/root OUT_DIR=. sh scripts/pack-deb.sh
echo "== built $OUT"
