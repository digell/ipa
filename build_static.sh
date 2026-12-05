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

echo "==> 编译完整 tweak（arm64 单架构，与已削薄 helper 一致）"
clang -target arm64-apple-ios14.0 $CFLAGS -arch arm64 -o "$WORK/LYRegionTweak.dylib"
# dylib 必须用空权限签名：携带 platform-application / application-identifier
# 会被 AMFI 判定为伪造平台二进制，直接在 dlopen 阶段终止 helper 进程
ldid -Sdylib_empty.entitlements "$WORK/LYRegionTweak.dylib"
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
