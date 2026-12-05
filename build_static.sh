#!/bin/bash
# 静态注入版：helper 不使用 LC_LOAD_*DYLIB，而是在 main 入口 dlopen tweak
set -e

IPA="${1:-灵映_3.7_TrollStore.ipa}"
WORK="ly_static_build"
OUT="灵映_3.7_静态注入版.ipa"

rm -rf "$WORK"
mkdir -p "$WORK"
unzip -q "$IPA" -d "$WORK"
APP=$(find "$WORK/Payload" -maxdepth 1 -name "*.app" | head -1)
HELPER="$APP/stockshelper"

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CFLAGS="-isysroot $SDK -dynamiclib LYRegionTweak.m \
  -framework Foundation -framework UIKit -framework CoreGraphics \
  -install_name @executable_path/LYRegionTweak.dylib -O2 -fPIC"

echo "==> 编译完整 tweak（arm64 + arm64e）"
clang -target arm64-apple-ios14.0  $CFLAGS -arch arm64  -o "$WORK/LY_arm64.dylib"
clang -target arm64e-apple-ios14.0 $CFLAGS -arch arm64e -o "$WORK/LY_arm64e.dylib"
lipo -create "$WORK/LY_arm64.dylib" "$WORK/LY_arm64e.dylib" -output "$WORK/LYRegionTweak.dylib"
ldid -Sdylib.entitlements "$WORK/LYRegionTweak.dylib"
cp "$WORK/LYRegionTweak.dylib" "$APP/LYRegionTweak.dylib"

echo "==> helper 削为 arm64 单切片并静态 patch main -> dlopen"
lipo -thin arm64 "$HELPER" -o "$WORK/stockshelper.thin"
mv "$WORK/stockshelper.thin" "$HELPER"
chmod 755 "$HELPER"
python3 static_patch.py "$HELPER"

echo "==> 重签"
ldid -Shelper.entitlements "$HELPER"
ldid -Sstocks.entitlements "$APP/stocks"

cd "$WORK"
zip -qr "../$OUT" Payload
cd ..
echo "完成: $OUT"
