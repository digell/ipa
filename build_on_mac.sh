#!/bin/bash
# ============================================================
#  灵映 3.7 五项改造 —— macOS 一键编译/注入/签名/打包脚本
# ============================================================
#  用法：
#    1. 把本脚本、LYRegionTweak.m、原始 IPA 放在同一目录
#    2. chmod +x build_on_mac.sh
#    3. ./build_on_mac.sh 灵映_3.7_TrollStore.ipa
#
#  依赖（先装好）：
#    xcode-select --install
#    brew install ldid
#    brew install insert_dylib     # 或 optool
# ============================================================

set -e

IPA="${1:-灵映_3.7_TrollStore.ipa}"
WORK="ly_build"
OUT="灵映_3.7_改造版.ipa"

echo "==> [0/7] 检查依赖"
for t in clang ldid lipo unzip zip; do
  command -v $t >/dev/null 2>&1 || { echo "缺少 $t，请先安装"; exit 1; }
done
if ! command -v insert_dylib >/dev/null 2>&1 && ! command -v optool >/dev/null 2>&1; then
  echo "缺少 insert_dylib 或 optool：brew install insert_dylib"
  exit 1
fi

rm -rf "$WORK"
mkdir -p "$WORK"
echo "==> [1/7] 解压 IPA"
unzip -q "$IPA" -d "$WORK"
APP=$(find "$WORK/Payload" -maxdepth 1 -name "*.app" | head -1)
HELPER="$APP/stockshelper"
[ -f "$HELPER" ] || { echo "未找到 stockshelper"; exit 1; }

echo "==> [2/7] thin 到 arm64（规避 arm64e ptrauth 注入问题）"
lipo -thin arm64 "$HELPER" -output "$WORK/stockshelper_arm64"
cp "$WORK/stockshelper_arm64" "$HELPER"

# 关键：helper/stocks 依赖大量私有 entitlements 才能注入 SpringBoard、模拟触摸。
# 必须先在原始二进制上提取，最后签名时原样写回，否则触摸服务无法启动。
echo "==> 提取原始 entitlements"
ldid -e "$HELPER" > "$WORK/helper.entitlements" || true
ldid -e "$APP/stocks" > "$WORK/stocks.entitlements" || true
if [ ! -s "$WORK/helper.entitlements" ]; then
  echo "警告：未能提取 helper entitlements，签名后将丢失权限"; fi

echo "==> [3/7] 编译 tweak dylib（纯 ObjC runtime，不依赖 Substrate）"
# 必须用 iOS SDK 的 sysroot：macOS SDK 没有 UIKit.framework，直接编译会失败
SDK=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)
if [ -z "$SDK" ]; then
  echo "未找到 iPhoneOS SDK，请先安装 Xcode：xcode-select --install"
  exit 1
fi
clang -target arm64-apple-ios14.0 -isysroot "$SDK" \
  -arch arm64 -dynamiclib \
  -o "$WORK/LYRegionTweak.dylib" \
  LYRegionTweak.m \
  -framework Foundation -framework UIKit -framework CoreGraphics \
  -install_name @executable_path/LYRegionTweak.dylib \
  -O2 -fPIC

echo "==> [4/7] ldid 签名 dylib"
ldid -S "$WORK/LYRegionTweak.dylib"

echo "==> [5/7] 注入 dylib 到 stockshelper"
cp "$WORK/LYRegionTweak.dylib" "$APP/LYRegionTweak.dylib"
if command -v insert_dylib >/dev/null 2>&1; then
  insert_dylib --strip-codesig --all-yes \
    @executable_path/LYRegionTweak.dylib "$HELPER" \
    "$WORK/stockshelper_injected"
else
  optool install -c load -p @executable_path/LYRegionTweak.dylib \
    -t "$HELPER" -o "$WORK/stockshelper_injected"
fi
mv "$WORK/stockshelper_injected" "$HELPER"
chmod 755 "$HELPER"

echo "==> [6/7] ldid 签名 helper 与 App（保留原始 entitlements）"
if [ -s "$WORK/helper.entitlements" ]; then
  ldid -S"$WORK/helper.entitlements" "$HELPER"
else
  ldid -S "$HELPER"
fi
if [ -s "$WORK/stocks.entitlements" ]; then
  ldid -S"$WORK/stocks.entitlements" "$APP/stocks"
else
  ldid -S "$APP/stocks"
fi

echo "==> [7/7] 重新打包 IPA"
cd "$WORK"
zip -qr "../$OUT" Payload
cd ..
echo ""
echo "✅ 完成：$OUT"
echo ""
echo "安装：用 TrollStore 打开 $OUT 安装。"
echo "验证顺序：先看选择框能否不等比例拖动 → 再试双击/长按 → 最后试坐标传参。"
echo ""
echo "⚠️ 若安装后闪退：多半是 ldid 签名或 arm64e 问题，确认已 lipo -thin arm64。"
echo "⚠️ 若功能没生效：确认 tweak 注入的是 stockshelper 而不是 stocks。"
