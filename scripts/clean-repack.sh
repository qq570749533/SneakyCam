#!/bin/sh
# 隐根 / Roothide 打包口径：
#  - data.tar 条目保持无前缀 Library/...（资源挂 jbroot 根，不要套 var/jb 前缀）；
#  - control 架构固定 iphoneos-arm64e（arm64 会被安装器当 rootful 解到 rootfs，报只读）；
#  - 数据归档用 xz（gzip 兜底），兼容 iOS 16.5 上的 dpkg。
# 用法：在工程根目录执行 sh scripts/clean-repack.sh，原地重打 packages/*.deb。
set -eu
cd "$(dirname "$0")/.."

for deb in packages/*.deb; do
    [ -f "$deb" ] || { echo "no deb in packages/" >&2; exit 0; }

    echo "=== repack $deb ==="
    work="$(mktemp -d)"
    ctrl="$(mktemp -d)"
    trap 'rm -rf "$work" "$ctrl"' EXIT

    dpkg-deb -x "$deb" "$work/root"
    dpkg-deb -e "$deb" "$ctrl"

    # 摊平 var/jb/ 前缀：把 var/jb 下的条目移到 root，再删掉空的 var 树。
    jb="$work/root/var/jb"
    if [ -d "$jb" ]; then
        for item in "$jb"/* "$jb"/.[!.]*; do
            [ -e "$item" ] || continue
            mv "$item" "$work/root/"
        done
        rm -rf "$work/root/var"
    fi

    # 重签各 dylib：把 CodeDirectory identifier 复位为 dylib 本名，去掉 Theos provisional
    # 签名残留的 .unsigned 后缀；ad-hoc SHA256。
    find "$work/root" -name '*.dylib' -type f | while read -r dylib; do
        ident="$(basename "$dylib")"
        /usr/bin/codesign -f -s - --digest-algorithm sha256 -i "$ident" "$dylib" 2>/dev/null || true
    done

    # control：去掉 Theos 自动生成的架构行，固定 arm64e。
    mkdir -p "$work/root/DEBIAN"
    grep -v '^Architecture:' "$ctrl/control" > "$work/root/DEBIAN/control"
    echo "Architecture: iphoneos-arm64e" >> "$work/root/DEBIAN/control"

    if ! dpkg-deb --root-owner-group -Zxz -b "$work/root" "$deb"; then
        dpkg-deb --root-owner-group -Zgzip -b "$work/root" "$deb"
    fi

    echo "--- 新包 control ---"
    dpkg-deb -f "$deb" Package Architecture Version
    echo "--- 新包路径清单 ---"
    dpkg-deb -c "$deb" | awk '{print $6}' | sort
done
