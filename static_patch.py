#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""静态注入：patch main -> dlopen(tweak) -> 原入口，不添加任何 LC_LOAD_*DYLIB"""
import sys, struct
import lief
from keystone import Ks, KS_ARCH_ARM64, KS_MODE_LITTLE_ENDIAN

HELPER = sys.argv[1]
PATH = "@executable_path/LYRegionTweak.dylib"
DLOPEN_NAME = "_dlopen"

data = bytearray(open(HELPER, "rb").read())
fat = lief.MachO.parse(HELPER)
if fat.size != 1:
    sys.exit("请先 lipo -thin arm64，只处理单切片")
b = fat.at(0)
seg = b.get_segment("__TEXT")
text_base = seg.virtual_address

# 找到 __stubs 与 dlopen 的 GOT 槽
stubs = b.get_section("__stubs")
if not stubs:
    sys.exit("未找到 __stubs")
got_addr = None
fixups = b.dyld_chained_fixups
for i in range(len(fixups.bindings)):
    bi = fixups.bindings[i]
    if bi.has_symbol and str(bi.symbol.name) == DLOPEN_NAME:
        got_addr = bi.address
        break
if got_addr is None:
    sys.exit("未找到 dlopen 绑定")


def sx(v):
    return v - (1 << 64) if v >> 63 else v


dlopen_stub = None
for i in range(stubs.size // 12):
    off = stubs.offset + i * 12
    w1, w2 = struct.unpack_from("<2I", data, off)
    if (w1 & 0x9F000000) != 0x90000000 or (w1 & 31) != 16:
        continue
    immlo, immhi = (w1 >> 29) & 3, (w1 >> 5) & 0x7FFFF
    page = ((stubs.virtual_address + i * 12) & ~0xFFF) + (sx((immhi << 2) | immlo) << 12)
    if (w2 & 0xFFC00000) != 0xF9400000:
        continue
    imm12, rn, rt = (w2 >> 10) & 0xFFF, (w2 >> 5) & 31, w2 & 31
    if rn == 16 and rt == 16 and page + (imm12 << 3) == got_addr:
        dlopen_stub = stubs.virtual_address + i * 12
        break
if dlopen_stub is None:
    sys.exit("未找到 dlopen 的符号桩")

# 代码空洞：__TEXT 段尾
sections = [s for s in b.sections if s.segment_name == "__TEXT"]
last = max(sections, key=lambda s: s.offset + s.size)
cave_off = last.offset + last.size
cave_end = seg.file_offset + seg.file_size
if cave_end - cave_off < 0x400:
    sys.exit("代码空洞不足")
cave_addr = seg.virtual_address + cave_off - seg.file_offset

# main 入口
entry = b.main_command.entrypoint
entry_addr = text_base + entry
orig = [struct.unpack_from("<I", data, entry + i * 4)[0] for i in range(4)]
entry_next = entry_addr + 16

inst_lines = "\n".join(f".inst 0x{w:08x}" for w in orig)
asm = f"""
sub sp, sp, #0x90
stp x0, x1, [sp, #0x00]
stp x2, x3, [sp, #0x10]
stp x4, x5, [sp, #0x20]
stp x6, x7, [sp, #0x30]
stp x8, x16, [sp, #0x40]
stp x17, x30, [sp, #0x50]
str x29, [sp, #0x60]
stp x20, x21, [sp, #0x68]
stp x22, x23, [sp, #0x78]
adr x0, path_label
mov x1, #2
bl {dlopen_stub:#x}
ldp x0, x1, [sp, #0x00]
ldp x2, x3, [sp, #0x10]
ldp x4, x5, [sp, #0x20]
ldp x6, x7, [sp, #0x30]
ldp x8, x16, [sp, #0x40]
ldp x17, x30, [sp, #0x50]
ldr x29, [sp, #0x60]
ldp x20, x21, [sp, #0x68]
ldp x22, x23, [sp, #0x78]
add sp, sp, #0x90
{inst_lines}
b {entry_next:#x}
path_label:
.ascii "{PATH}\\0"
"""
ks = Ks(KS_ARCH_ARM64, KS_MODE_LITTLE_ENDIAN)
stub, n = ks.asm(asm, addr=cave_addr)
if n == 0:
    sys.exit("stub 汇编失败")
stub = bytes(stub)

# 替换 main 前 4 条为 b stub + 3 nop
patch, n2 = ks.asm(f"b {cave_addr:#x}\nnop\nnop\nnop", addr=entry_addr)
if n2 != 4:
    sys.exit("入口 patch 汇编失败")
data[entry:entry + 16] = bytes(patch)
data[cave_off:cave_off + len(stub)] = stub

open(HELPER, "wb").write(data)
print(f"patched: entry={entry_addr:#x} -> stub={cave_addr:#x}, dlopen_stub={dlopen_stub:#x}, stub_size={len(stub)}")
