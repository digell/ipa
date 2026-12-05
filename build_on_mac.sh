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

echo "==> [2/7] 保留原版 FAT 双架构（arm64 + arm64e），不削架构"
# 关键修复：之前 lipo -thin arm64 削掉 arm64e slice，在 A12+ 设备上会导致
# helper 以错误架构运行、注入 SpringBoard 失败 → 触摸服务起不来。
# insert_dylib 原生支持 FAT，会对每个 slice 分别注入，故保留原样即可。
lipo -info "$HELPER"

# 关键：helper/stocks 依赖大量私有 entitlements 才能注入 SpringBoard、模拟触摸。
# 这些权限已从原始 IPA 提取为 helper.entitlements / stocks.entitlements，随脚本一同提供。
# 不能用 ldid -e 在 thin 后提取（会破坏签名导致失败），也不允许空签名。
echo "==> 校验 entitlements 文件"
for e in helper.entitlements stocks.entitlements; do
  [ -f "$e" ] || { echo "缺少 $e，无法保留原始权限，中止"; exit 1; }
done

echo "==> [3/7] 编译 tweak dylib（纯 ObjC runtime，不依赖 Substrate）"
# 必须用 iOS SDK 的 sysroot：macOS SDK 没有 UIKit.framework，直接编译会失败
SDK=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)
if [ -z "$SDK" ]; then
  echo "未找到 iPhoneOS SDK，请先安装 Xcode：xcode-select --install"
  exit 1
fi
# 编译 arm64 与 arm64e 两个 slice，再合成 FAT，匹配 helper 双架构
CFLAGS="-isysroot $SDK -dynamiclib LYRegionTweak.m \
  -framework Foundation -framework UIKit -framework CoreGraphics \
  -install_name @executable_path/LYRegionTweak.dylib -O2 -fPIC"
clang -target arm64-apple-ios14.0 $CFLAGS -arch arm64 \
  -o "$WORK/LY_arm64.dylib"
clang -target arm64e-apple-ios14.0 $CFLAGS -arch arm64e \
  -o "$WORK/LY_arm64e.dylib"
lipo -create "$WORK/LY_arm64.dylib" "$WORK/LY_arm64e.dylib" \
  -output "$WORK/LYRegionTweak.dylib"
lipo -info "$WORK/LYRegionTweak.dylib"

echo "==> [4/7] ldid 签名 dylib —— 必须与 helper 相同的 entitlements"
# 关键修复：helper 带 platform-application 等特权。若注入的 dylib 用空签名
# （无 entitlements slot），AMFI 在加载期会因权限不匹配直接拒绝，进程崩溃，
# weak 加载与 constructor 时机都救不了。因此给 dylib 签上与 helper 完全一致的
# entitlements，使其签名身份与宿主匹配。
ldid -S"helper.entitlements" "$WORK/LYRegionTweak.dylib"

echo "==> [5/7] 以 weak 方式注入 dylib 到 stockshelper（双保险）"
# 关键修复：用 LC_LOAD_WEAK_DYLIB 而非 LC_LOAD_DYLIB。
# 强加载时只要 dylib 因任何原因（签名/架构/library validation）加载失败，
# helper 进程会在 dyld 阶段直接崩溃 → 触摸服务按钮毫无反应。
# 弱加载即使 dylib 加载失败，helper 也能照常启动，触摸服务不受影响。
cp "$WORK/LYRegionTweak.dylib" "$APP/LYRegionTweak.dylib"
if command -v insert_dylib >/dev/null 2>&1; then
  insert_dylib --strip-codesig --all-yes --weak \
    @executable_path/LYRegionTweak.dylib "$HELPER" \
    "$WORK/stockshelper_injected"
else
  optool install -c weak -p @executable_path/LYRegionTweak.dylib \
    -t "$HELPER" -o "$WORK/stockshelper_injected"
fi
mv "$WORK/stockshelper_injected" "$HELPER"
chmod 755 "$HELPER"

echo "==> [6/7] ldid 签名 helper 与 App（保留原始 entitlements）"
ldid -S"helper.entitlements" "$HELPER"
ldid -S"stocks.entitlements" "$APP/stocks"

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
