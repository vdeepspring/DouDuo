#!/bin/sh
# 下载 VLCKit 二进制（VideoLAN 官方 MobileVLCKit 3.7.5 / libvlc 3.0.24，解压后约 1GB，放到 Vendor/VLCKit/）
set -e
cd "$(dirname "$0")/../Vendor/VLCKit"
WANT=3.0.24
if [ -d VLCKit-all.xcframework ]; then
  # 目录不进 git，换文件夹时容易留下旧版：已存在也要核对 libvlc 版本，不对就报错，不自动删
  HAVE=$(strings -a VLCKit-all.xcframework/ios-arm64*/MobileVLCKit.framework/MobileVLCKit | grep -E '^3\.0\.[0-9]+$' | sort -u | tr '\n' ' ')
  [ "$HAVE" = "$WANT " ] && { echo "已存在 VLCKit-all.xcframework（libvlc $WANT）"; exit 0; }
  echo "❌ VLCKit-all.xcframework 是 libvlc ${HAVE:-未知}，需要 $WANT：先把它挪走，再重跑本脚本" >&2; exit 1
fi
URL=https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-3.7.5-a213fd11-6de05adc.tar.xz
SUM=a76f7a6cfcde4209b56f943e6e18400659d8a7a93ff482f8b1d059468d11e6be
if [ -f vlckit.tar.xz ]; then :; elif command -v aria2c >/dev/null 2>&1; then
  aria2c -x16 -s16 -k1M --console-log-level=warn -o vlckit.tar.xz "$URL"
else
  curl -4 -L --fail --connect-timeout 20 --retry 3 --retry-all-errors -o vlckit.tar.xz "$URL"
fi
echo "$SUM  vlckit.tar.xz" | shasum -a 256 -c -
tar xf vlckit.tar.xz
mv MobileVLCKit-binary/MobileVLCKit.xcframework VLCKit-all.xcframework
rm -rf MobileVLCKit-binary vlckit.tar.xz
# 官方包的真机切片带 armv7/armv7s（App 最低 iOS 17 用不到，白占约 65MB），只留 arm64
D=VLCKit-all.xcframework/ios-arm64_armv7_armv7s
B=$D/MobileVLCKit.framework/MobileVLCKit
lipo "$B" -thin arm64 -output "$B.arm64" && mv "$B.arm64" "$B"
for S in "$D"/dSYMs/*.dSYM/Contents/Resources/DWARF/*; do lipo "$S" -thin arm64 -output "$S.arm64" 2>/dev/null && mv "$S.arm64" "$S"; done
mv "$D" VLCKit-all.xcframework/ios-arm64
PL=VLCKit-all.xcframework/Info.plist
/usr/bin/sed -i '' -e 's#ios-arm64_armv7_armv7s#ios-arm64#' -e '/<string>armv7s*<\/string>/d' "$PL"
echo "✅ VLCKit 就绪"
