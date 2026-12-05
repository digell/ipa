#!/bin/bash
# 静态补丁验证包：patch main -> dlopen，但包内不放 dylib
set -e

IPA="${1:-灵映_3.7_TrollStore.ipa}"
WORK="ly_static_nodylib_build"
OUT="灵映_3.7_静态验证_无dylib.ipa"

rm -rf "$WORK"
mkdir -p "$WORK"
unzip -q "$IPA" -d "$WORK"
APP=$(find "$WORK/Payload" -maxdepth 1 -name "*.app" | head -1)
HELPER="$APP/stockshelper"

lipo -thin arm64 "$HELPER" -o "$WORK/stockshelper.thin"
mv "$WORK/stockshelper.thin" "$HELPER"
chmod 755 "$HELPER"
python3 static_patch.py "$HELPER"

ldid -Shelper.entitlements "$HELPER"
ldid -Sstocks.entitlements "$APP/stocks"

cd "$WORK"
zip -qr "../$OUT" Payload
cd ..
echo "完成: $OUT"
