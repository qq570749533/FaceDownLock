#!/bin/sh
# 免 brew / 免 dpkg-deb：从 staging 目录用 tar + 手写 ar 组装 deb。
# 供 macos-15-intel 入口使用（那边 brew 装 dpkg/ldid 太慢）。
# 口径：摊平 var/jb 前缀、control 架构取仓库 control、Installed-Size 按实际值、
# dylib 用系统 codesign ad-hoc SHA256 重签（identifier 复位为本名，无 entitlements），
# 签名失败直接退出，绝不产出未签名包。
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

STAGE="${STAGE_DIR:-.theos/_}"
[ -d "$STAGE" ] || { echo "缺少 ${STAGE}，先构建 staging" >&2; exit 1; }

PACKAGE=$(awk '/^Package:/{print $2; exit}' control)
VERSION=$(awk '/^Version:/{print $2; exit}' control)
ARCH=$(awk '/^Architecture:/{print $2; exit}' control)
ARCH=${ARCH:-iphoneos-arm64e}
PKG="${PACKAGE}_${VERSION}_${ARCH}.deb"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root" "$WORK/pkg"
cp -R "$STAGE/." "$WORK/root/"

# 摊平 var/jb 前缀（rootless/roothide staging 带前缀，包内保持 Library/... 无前缀）
if [ -d "$WORK/root/var/jb" ]; then
    (cd "$WORK/root/var/jb" && find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$WORK/root/" \;)
    rm -rf "$WORK/root/var"
fi

# control：以仓库 control 为准，统一架构与 Installed-Size
# （staging DEBIAN 里的其他文件如维护脚本保留）
mkdir -p "$WORK/root/DEBIAN"
sed -e '/^Architecture:/d' -e '/^Installed-Size:/d' control > "$WORK/root/DEBIAN/control"
printf 'Architecture: %s\n' "$ARCH" >> "$WORK/root/DEBIAN/control"
printf 'Installed-Size: %s\n' "$(du -sk "$WORK/root" | cut -f1)" >> "$WORK/root/DEBIAN/control"
chmod 0755 "$WORK/root/DEBIAN"
chmod 0644 "$WORK/root/DEBIAN/control"

# ad-hoc 重签 dylib（系统 codesign，sha256，identifier 为本名）；失败即退出
find "$WORK/root" -name '*.dylib' -type f | while read -r f; do
    codesign -f -s - --digest-algorithm sha256 -i "$(basename "$f")" "$f" || { echo "签名失败: $f" >&2; exit 1; }
done

if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    TAR_OWN="--owner=0 --group=0"
else
    TAR_OWN="--uid 0 --gid 0"
fi
printf '2.0\n' > "$WORK/pkg/debian-binary"
(cd "$WORK/root/DEBIAN" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/control.tar.xz" .)
# data.tar：DEBIAN 以外的全部顶层条目（一般只有 Library）
ENTRIES=$(cd "$WORK/root" && ls -A | grep -v '^DEBIAN$' | sed 's|^|./|')
(cd "$WORK/root" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/data.tar.xz" $ENTRIES)

mkdir -p packages
rm -f "packages/$PKG"
# 手写 ar 归档：macOS 的 ar 会写 BSD 扩展名，dpkg 不认
python3 - "$ROOT/packages/$PKG" "$WORK/pkg/debian-binary" "$WORK/pkg/control.tar.xz" "$WORK/pkg/data.tar.xz" <<'PY_AR'
import sys, os
out, members = sys.argv[1], sys.argv[2:]
with open(out, 'wb') as fp:
    fp.write(b'!<arch>\n')
    for path in members:
        data = open(path, 'rb').read()
        name = os.path.basename(path)
        header = ('%-16s%-12d%-6d%-6d%-8s%-10d`\n' % (name, 0, 0, 0, '100644', len(data))).encode()
        assert len(header) == 60, header
        fp.write(header)
        fp.write(data)
        if len(data) % 2:
            fp.write(b'\n')
PY_AR
echo "已生成 packages/$PKG"
