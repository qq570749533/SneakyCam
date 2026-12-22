#!/bin/sh
# 不依赖 dpkg/xz 也能出包：.theos/_ 是 make 的 staging，直接 tar + ar 组装 deb。
# 供 macos-15-intel 入口使用（那边 brew 装 dpkg 太慢，只装 ldid）。
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

STAGE=".theos/_"
[ -d "$STAGE" ] || { echo "缺少 ${STAGE}，先 make all"; exit 1; }

VERSION=$(awk '/^Version:/{print $2; exit}' control)
PKG="com.huayuarc.sneakycam_${VERSION}_iphoneos-arm64e.deb"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root" "$WORK/pkg"
cp -R "$STAGE/." "$WORK/root/"

# 摊平 var/jb（rootless 的 staging 带前缀）
if [ -d "$WORK/root/var/jb" ]; then
    (cd "$WORK/root/var/jb" && find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$WORK/root/" \;)
    rm -rf "$WORK/root/var"
fi

# 把 tweak 的产物名改成包名（等价于 Makefile 的 before-package 钩子）
CORE=$(find "$WORK/root" -name 'SneakyCamCore.dylib' -type f | head -1)
if [ -n "${CORE:-}" ]; then
    mv "$CORE" "$(dirname "$CORE")/SneakyCam.dylib"
fi
find "$WORK/root" -name 'SneakyCamCore.plist' -type f -delete

# control：去掉 Architecture / Installed-Size，统一写死
mkdir -p "$WORK/root/DEBIAN"
cp control "$WORK/root/DEBIAN/control"
sed -e '/^Architecture:/d' -e '/^Installed-Size:/d' "$WORK/root/DEBIAN/control" > "$WORK/root/DEBIAN/control.new"
mv "$WORK/root/DEBIAN/control.new" "$WORK/root/DEBIAN/control"
printf 'Architecture: iphoneos-arm64e\n' >> "$WORK/root/DEBIAN/control"
printf 'Installed-Size: %s\n' "$(du -sk "$WORK/root" | cut -f1)" >> "$WORK/root/DEBIAN/control"
chmod 0755 "$WORK/root/DEBIAN"
chmod 0644 "$WORK/root/DEBIAN/control"

# ad-hoc 重签：dylib 与两个 bundle 主二进制
find "$WORK/root" \( -name '*.dylib' -o -path '*/SneakyCam.bundle/SneakyCam' -o -path '*/SneakyCamCC.bundle/SneakyCamCC' \) -type f | while read -r f; do
    codesign -f -s - --digest-algorithm sha256 -i "$(basename "$f")" "$f" >/dev/null 2>&1 || echo "签名失败: $f"
done

# control.tar.gz / data.tar.gz（GNU tar 用 --owner，bsdtar 用 --uid）
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    TAR_OWN="--owner=0 --group=0"
else
    TAR_OWN="--uid 0 --gid 0"
fi
printf '2.0\n' > "$WORK/pkg/debian-binary"
(cd "$WORK/root/DEBIAN" && COPYFILE_DISABLE=1 tar $TAR_OWN -czf "$WORK/pkg/control.tar.gz" ./control)
(cd "$WORK/root" && COPYFILE_DISABLE=1 tar $TAR_OWN -czf "$WORK/pkg/data.tar.gz" ./DEBIAN ./Library)

mkdir -p packages
rm -f "packages/$PKG"
(cd "$WORK/pkg" && ar rcs "$ROOT/packages/$PKG" debian-binary control.tar.gz data.tar.gz)
echo "已生成 packages/$PKG"
