#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""静态注入：patch main -> dlopen(tweak) -> 原入口，不添加任何 LC_LOAD_*DYLIB。
针对原始 stockshelper 的 arm64 单切片预汇编，无第三方依赖。
"""
import sys

HELPER = sys.argv[1]

# main 前 4 条替换为 b stub + 3 nop
PATCH = bytes.fromhex("04a603141f2003d51f2003d51f2003d5")
# stub（关键修复）：保存寄存器 -> dlopen(@executable_path/LYRegionTweak.dylib, 2)
#   -> 恢复寄存器 -> 【重放原 main 前 4 条 prologue 指令】-> b 0x100004010
# 旧版漏掉了 prologue 重放，导致 main 在无栈帧/无帧指针/返回地址未入栈的状态下
# 裸跑：无 dylib 时状态同步失效（显示已停止、关不掉悬浮窗），有 dylib 时直接崩溃。
STUB = bytes.fromhex(
    "ff4302d1e00700a9e20f01a9e41702a9e61f03a9e84304a9f17b05a9fd3300f9"
    "f4d706a9f6df07a940020010410080d229effe97e00740a9e20f41a9e41742a9"
    "e61f43a9e84344a9f17b45a9fd3340f9f4d746a9f6df47a9ff430291f657bda9"
    "f44f01a9fd7b02a9fd830091e559fc174065786563757461626c655f70617468"
    "2f4c59526567696f6e547765616b2e64796c696200"
)

ENTRY = 0x4000
CAVE = 0xED810

data = bytearray(open(HELPER, "rb").read())
if len(data) != 1257584 or data[:4] != b"\xcf\xfa\xed\xfe":
    sys.exit("不是预期的 stockshelper arm64 单切片")
if CAVE + len(STUB) > len(data):
    sys.exit("代码空洞越界")

data[ENTRY:ENTRY + len(PATCH)] = PATCH
data[CAVE:CAVE + len(STUB)] = STUB
open(HELPER, "wb").write(data)
print(f"patched: entry={ENTRY:#x} -> cave={CAVE:#x}, dlopen stub={len(STUB)} bytes")
