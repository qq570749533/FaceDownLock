#!/bin/sh
# 免 brew / 免 dpkg-deb：从 staging 目录用 tar(xz) + 手写 ar 组装 deb。
# 供 macos-15-intel 入口使用（那边 brew 装 dpkg/ldid 太慢；xz 为 runner 自带，
# 不依赖 zstd）。参考 CCDataRateMerge 的 scripts/pack-deb.sh 并通用化。
#
# 可调环境变量：
#   STAGE_DIR       staging 目录，默认 .theos/_（手写 build.sh 的仓传 build/root）
#   OUT_DIR         deb 输出目录，默认 packages（传 . 则输出到仓库根目录）
#   DEB_SUFFIX      deb 文件名后缀，如 -xz（默认空）
#   DEB_ARCH        覆盖 control 里的 Architecture（默认取 control，缺省 iphoneos-arm64e）
#   FLATTEN_VAR_JB  =1 时摊平 var/jb 前缀（rootless staging 用；默认 0 保留原布局）
#   RESIGN_DYLIBS   =1 时打包前用系统 codesign ad-hoc sha256 重签所有 dylib
#                   （默认 0：签名由构建步骤完成，避免洗掉 entitlements；
#                     无 entitlements 且 stage 签名不可靠时可开启）
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

STAGE=${STAGE_DIR:-.theos/_}
OUT_DIR=${OUT_DIR:-packages}
DEB_SUFFIX=${DEB_SUFFIX:-}
[ -d "$STAGE" ] || { echo "缺少 ${STAGE}，先 make all/stage 或跑 build.sh"; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root" "$WORK/pkg"
cp -R "$STAGE/." "$WORK/root/"

# 摊平 var/jb 前缀（仅 rootless staging 需要时开启）
if [ "${FLATTEN_VAR_JB:-0}" = "1" ] && [ -d "$WORK/root/var/jb" ]; then
    (cd "$WORK/root/var/jb" && find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$WORK/root/" \;)
    rm -rf "$WORK/root/var"
fi

# control：优先 staging 里 theos 已生成的 DEBIAN/control，否则用仓库根目录 control
mkdir -p "$WORK/root/DEBIAN"
if [ ! -f "$WORK/root/DEBIAN/control" ]; then
    cp control "$WORK/root/DEBIAN/control"
fi
PKG_ID=$(awk '/^Package:/{print $2; exit}' "$WORK/root/DEBIAN/control")
VERSION=$(awk '/^Version:/{print $2; exit}' "$WORK/root/DEBIAN/control")
ARCH=${DEB_ARCH:-$(awk '/^Architecture:/{print $2; exit}' "$WORK/root/DEBIAN/control")}
[ -n "$ARCH" ] || ARCH=iphoneos-arm64e
[ -n "$PKG_ID" ] && [ -n "$VERSION" ] || { echo "control 缺少 Package/Version"; exit 1; }
PKG="${PKG_ID}_${VERSION}_${ARCH}${DEB_SUFFIX}.deb"

# control：统一 Architecture，Installed-Size 按实际值重写
sed -e '/^Architecture:/d' -e '/^Installed-Size:/d' "$WORK/root/DEBIAN/control" > "$WORK/root/DEBIAN/control.new"
mv "$WORK/root/DEBIAN/control.new" "$WORK/root/DEBIAN/control"
printf 'Architecture: %s\n' "$ARCH" >> "$WORK/root/DEBIAN/control"
printf 'Installed-Size: %s\n' "$(du -sk "$WORK/root" | cut -f1)" >> "$WORK/root/DEBIAN/control"
chmod 0755 "$WORK/root/DEBIAN"
chmod 0644 "$WORK/root/DEBIAN/control"
for f in preinst postinst prerm postrm extrainst_; do
    [ -f "$WORK/root/DEBIAN/$f" ] && chmod 0755 "$WORK/root/DEBIAN/$f"
done

# 可选：ad-hoc 重签 dylib（系统 codesign，sha256，identifier 取文件名）
if [ "${RESIGN_DYLIBS:-0}" = "1" ]; then
    find "$WORK/root" -name '*.dylib' -type f | while read -r f; do
        codesign -f -s - --digest-algorithm sha256 -i "$(basename "$f")" "$f" >/dev/null 2>&1 \
            || echo "签名失败: $f"
    done
fi

# tar：包内文件记成 root:root，而不是 runner:staff；xz -9 压缩
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    TAR_OWN="--owner=0 --group=0"
else
    TAR_OWN="--uid 0 --gid 0"
fi
export XZ_OPT="-9"
printf '2.0\n' > "$WORK/pkg/debian-binary"
# control.tar.xz：DEBIAN 下全部文件（control + 可能的 maintainer scripts）
(cd "$WORK/root/DEBIAN" && find . -mindepth 1 -maxdepth 1 > "$WORK/control-entries")
(cd "$WORK/root/DEBIAN" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/control.tar.xz" -T "$WORK/control-entries")
# data.tar.xz：staging 顶层除 DEBIAN 外全部内容（保留原布局与软链）
(cd "$WORK/root" && find . -mindepth 1 -maxdepth 1 ! -name DEBIAN > "$WORK/data-entries")
[ -s "$WORK/data-entries" ] || { echo "staging 无数据文件"; exit 1; }
(cd "$WORK/root" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/data.tar.xz" -T "$WORK/data-entries")

mkdir -p "$OUT_DIR"
case "$OUT_DIR" in
    /*) OUT_PATH="$OUT_DIR/$PKG" ;;
    *)  OUT_PATH="$ROOT/$OUT_DIR/$PKG" ;;
esac
rm -f "$OUT_PATH"
# 手写 ar 归档：macOS 的 ar 会写 BSD 扩展名，dpkg 不认
python3 - "$OUT_PATH" "$WORK/pkg/debian-binary" "$WORK/pkg/control.tar.xz" "$WORK/pkg/data.tar.xz" <<'PY_AR'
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
echo "已生成 $OUT_DIR/$PKG"

# 校验输出（替代 dpkg-deb -I / -c）：列 ar 成员、control 内容与 data 文件清单
python3 - "$OUT_PATH" "$WORK/verify" <<'PY_VERIFY'
import os, sys
path, outdir = sys.argv[1], sys.argv[2]
os.makedirs(outdir, exist_ok=True)
d = open(path, 'rb').read()
assert d[:8] == b'!<arch>\n', 'bad ar magic'
off = 8
while off + 60 <= len(d):
    header = d[off:off + 60]
    name = header[0:16].decode().strip()
    size = int(header[48:58].decode().strip())
    print('ar member: %s (%d bytes)' % (name, size))
    open(os.path.join(outdir, name), 'wb').write(d[off + 60:off + 60 + size])
    off += 60 + size + (size % 2)
PY_VERIFY
echo "--- control ---"
tar -xJOf "$WORK/verify/control.tar.xz" ./control
echo "--- data ---"
tar -tJf "$WORK/verify/data.tar.xz"
ls -la "$OUT_PATH"
