#!/bin/bash
# 单变量诊断：只给 helper 增加 com.apple.private.skip-library-validation
# dylib 仍为最小 C 诊断库，签名权限保持与上一次诊断包一致。
set -e

IPA="${1:-灵映_3.7_TrollStore.ipa}"
WORK="ly_diag_build"
OUT="灵映_3.7_诊断_skip.ipa"

rm -rf "$WORK"
mkdir -p "$WORK"
unzip -q "$IPA" -d "$WORK"
APP=$(find "$WORK/Payload" -maxdepth 1 -name "*.app" | head -1)
HELPER="$APP/stockshelper"

SDK=$(xcrun --sdk iphoneos --show-sdk-path)

CFLAGS="-isysroot $SDK -dynamiclib LYDiag.c \
  -install_name @executable_path/LYRegionTweak.dylib -O2 -fPIC"

clang -target arm64-apple-ios14.0   $CFLAGS -arch arm64   -o "$WORK/LY_arm64.dylib"
clang -target arm64e-apple-ios14.0  $CFLAGS -arch arm64e  -o "$WORK/LY_arm64e.dylib"
lipo -create "$WORK/LY_arm64.dylib" "$WORK/LY_arm64e.dylib" \
  -output "$WORK/LYRegionTweak.dylib"

# dylib 权限与上一次诊断包完全一致（不含 skip-library-validation）
ldid -Sdylib.entitlements "$WORK/LYRegionTweak.dylib"

cp "$WORK/LYRegionTweak.dylib" "$APP/LYRegionTweak.dylib"
insert_dylib --strip-codesig --all-yes --weak \
  @executable_path/LYRegionTweak.dylib "$HELPER" "$WORK/stockshelper_injected"
mv "$WORK/stockshelper_injected" "$HELPER"
chmod 755 "$HELPER"

# 唯一改动：helper 使用含 skip-library-validation 的权限文件
ldid -Shelper.entitlements "$HELPER"
ldid -Sstocks.entitlements "$APP/stocks"

cd "$WORK"
zip -qr "../$OUT" Payload
cd ..
echo "完成: $OUT"
