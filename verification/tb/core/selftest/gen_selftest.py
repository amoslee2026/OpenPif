#!/usr/bin/env python3
# gen_selftest.py — 生成 core 级 harness 的自检 ELF（不依赖 RISC-V 工具链）
#
# 为什么要手写指令：本机没有 riscv64-gcc，而 harness（ELF 装载 / AXI 内存 / tohost
# 退出 / retire trace）必须在真核落地前就能自证。程序只有 23 条指令，手写编码 + 手写
# ELF 头比引入工具链更可控；同时它也是一份「最小合法 bare-metal ELF」样例。
#
# 程序（M 模式，无栈，纯寄存器）
#   t0 = 0x8000_1000 (tohost, auipc+1)
#   循环 10 次累加 1..10 → t3
#   把 t3 存到 0x8000_2000 再读回比较（走 AXI 写/读通路）
#   校验 t3 == 55，不等则把 3 写到 tohost（fail）
#   通过则先向 UART(0x1000_0000) 写 'P'，再把 1 写到 tohost（pass），最后自旋
#
# 用法:
#   python3 verification/tb/core/selftest/gen_selftest.py --out /tmp/selftest.elf
#   python3 verification/tb/core/selftest/gen_selftest.py --out ... --listing
import argparse
import struct
import sys

BASE = 0x80000000
TOHOST = 0x80001000
SCRATCH = 0x80002000
UART = 0x10000000

# ---- 指令编码 -------------------------------------------------------------
def r_type(op, rd, f3, rs1, rs2, f7):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def i_type(op, rd, f3, rs1, imm):
    assert -2048 <= imm <= 2047, imm
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def s_type(op, f3, rs1, rs2, imm):
    assert -2048 <= imm <= 2047, imm
    u = imm & 0xFFF
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1F) << 7) | op


def b_type(op, f3, rs1, rs2, imm):
    assert imm % 2 == 0 and -4096 <= imm <= 4094, imm
    u = imm & 0x1FFF
    return (((u >> 12) & 1) << 31) | (((u >> 5) & 0x3F) << 25) | (rs2 << 20) | \
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xF) << 8) | (((u >> 11) & 1) << 7) | op


def u_type(op, rd, imm20):
    assert 0 <= imm20 <= 0xFFFFF, imm20
    return ((imm20 & 0xFFFFF) << 12) | (rd << 7) | op


def j_type(op, rd, imm):
    assert imm % 2 == 0 and -(1 << 20) <= imm < (1 << 20), imm
    u = imm & 0x1FFFFF
    return (((u >> 20) & 1) << 31) | (((u >> 1) & 0x3FF) << 21) | \
           (((u >> 11) & 1) << 20) | (((u >> 12) & 0xFF) << 12) | (rd << 7) | op


# ABI 寄存器
X0, RA, SP = 0, 1, 2
T0, T1, T2, T3, T4, T5, T6 = 5, 6, 7, 28, 29, 30, 31
A0, A1 = 10, 11

OP_LUI = 0x37
OP_AUIPC = 0x17
OP_JAL = 0x6F
OP_BRANCH = 0x63
OP_LOAD = 0x03
OP_STORE = 0x23
OP_IMM = 0x13
OP_OP = 0x33
OP_SYSTEM = 0x73


def build_program(variant="pass"):
    """返回 [(word, 反汇编文本)]，第 i 条位于 BASE + 4*i。

    variant:
      pass  — 正常路径写 tohost=1（默认，harness 自检用）
      fail  — 走到 pass 路径但写 tohost=3（验证 fail 判读与退出码）
      ecall — 走到 pass 路径但执行 ecall（验证 halted 结束条件与 mcause=11）
    """
    p = []
    p.append((u_type(OP_AUIPC, T0, 1), "auipc t0, 1            # t0 = tohost (0x80001000)"))
    p.append((i_type(OP_IMM, T1, 0b000, X0, 0), "addi  t1, x0, 0        # i = 0"))
    p.append((i_type(OP_IMM, T2, 0b000, X0, 10), "addi  t2, x0, 10       # n = 10"))
    p.append((i_type(OP_IMM, T3, 0b000, X0, 0), "addi  t3, x0, 0        # sum = 0"))
    p.append((u_type(OP_AUIPC, T4, 2), "auipc t4, 2            # t4 = scratch (0x80002000)"))
    p.append((i_type(OP_IMM, T1, 0b000, T1, 1), "addi  t1, t1, 1        # loop: i += 1"))
    p.append((r_type(OP_OP, T3, 0b000, T3, T1, 0x00), "add   t3, t3, t1       # sum += i"))
    p.append((b_type(OP_BRANCH, 0b100, T1, T2, -8), "blt   t1, t2, loop"))
    p.append((s_type(OP_STORE, 0b011, T4, T3, 0), "sd    t3, 0(t4)        # 写 scratch"))
    p.append((i_type(OP_LOAD, T5, 0b011, T4, 0), "ld    t5, 0(t4)        # 读 scratch"))
    p.append((b_type(OP_BRANCH, 0b001, T5, T3, 16), "bne   t5, t3, fail"))
    p.append((i_type(OP_IMM, T6, 0b000, X0, 55), "addi  t6, x0, 55       # 10*11/2"))
    p.append((b_type(OP_BRANCH, 0b001, T3, T6, 8), "bne   t3, t6, fail"))
    p.append((j_type(OP_JAL, X0, 16), "jal   x0, pass"))
    # fail
    p.append((i_type(OP_IMM, A0, 0b000, X0, 3), "addi  a0, x0, 3        # fail: tohost = 3"))
    p.append((s_type(OP_STORE, 0b011, T0, A0, 0), "sd    a0, 0(t0)"))
    p.append((j_type(OP_JAL, X0, 0), "jal   x0, 0            # 自旋"))
    # pass
    p.append((u_type(OP_LUI, A0, 0x10000), "lui   a0, 0x10000      # UART 0x1000_0000"))
    p.append((i_type(OP_IMM, A1, 0b000, X0, ord('P')), "addi  a1, x0, 'P'"))
    p.append((s_type(OP_STORE, 0b000, A0, A1, 0), "sb    a1, 0(a0)        # UART 输出 P"))
    if variant == "ecall":
        p.append((0x00000073, "ecall                  # 触发环境调用 → 停机判 fail"))
    else:
        val = 3 if variant == "fail" else 1
        p.append((i_type(OP_IMM, A0, 0b000, X0, val),
                  "addi  a0, x0, %d        # tohost = %d" % (val, val)))
    p.append((s_type(OP_STORE, 0b011, T0, A0, 0), "sd    a0, 0(t0)"))
    p.append((j_type(OP_JAL, X0, 0), "jal   x0, 0            # 自旋"))
    return p


# pass / fail 标签的指令下标（由 build_program 的布局决定）
LABEL_PASS_IDX = 17
LABEL_FAIL_IDX = 14


# ---- ELF64 写出 -----------------------------------------------------------
SHT_NULL, SHT_PROGBITS, SHT_SYMTAB, SHT_STRTAB, SHT_NOBITS = 0, 1, 2, 3, 8
SHF_WRITE, SHF_ALLOC, SHF_EXECINSTR = 1, 2, 4
STB_LOCAL, STB_GLOBAL, STT_OBJECT, STT_FUNC = 0, 1, 1, 2
PT_LOAD = 1


def build_elf(words, pass_idx=LABEL_PASS_IDX, fail_idx=LABEL_FAIL_IDX):
    text = b"".join(struct.pack("<I", w) for w in words)
    text_size = len(text)

    ehdr_size = 64
    phnum = 3
    phentsize = 56
    phoff = ehdr_size
    text_off = 0x100
    tohost_off = text_off + text_size
    tohost_off = (tohost_off + 7) & ~7

    strtab = b"\x00_start\x00tohost\x00pass\x00fail\x00"
    name_start = 1
    name_tohost = name_start + len("_start") + 1
    name_pass = name_tohost + len("tohost") + 1
    name_fail = name_pass + len("pass") + 1

    # 符号顺序必须「局部在前、全局在后」（sh_info = 第一个全局符号下标 = 4）
    syms = []
    syms.append(b"\x00" * 24)  # 空符号
    # _start: LOCAL FUNC
    syms.append(struct.pack("<IBBHQQ", name_start, (STB_LOCAL << 4) | STT_FUNC, 0, 1,
                            BASE, text_size))
    # pass / fail: LOCAL FUNC
    syms.append(struct.pack("<IBBHQQ", name_pass, (STB_LOCAL << 4) | STT_FUNC, 0, 1,
                            BASE + 4 * pass_idx, 0))
    syms.append(struct.pack("<IBBHQQ", name_fail, (STB_LOCAL << 4) | STT_FUNC, 0, 1,
                            BASE + 4 * fail_idx, 0))
    # tohost: GLOBAL OBJECT
    syms.append(struct.pack("<IBBHQQ", name_tohost, (STB_GLOBAL << 4) | STT_OBJECT, 0, 2,
                            TOHOST, 8))
    symtab = b"".join(syms)

    symtab_off = (tohost_off + 8 + 7) & ~7
    strtab_off = symtab_off + len(symtab)
    shstrtab = b"\x00.text\x00.tohost\x00.bss\x00.symtab\x00.strtab\x00.shstrtab\x00"
    shnames = {
        "text": shstrtab.index(b".text"),
        "tohost": shstrtab.index(b".tohost"),
        "bss": shstrtab.index(b".bss"),
        "symtab": shstrtab.index(b".symtab"),
        "strtab": shstrtab.index(b".strtab"),
        "shstrtab": shstrtab.index(b".shstrtab"),
    }
    shstrtab_off = strtab_off + len(strtab)
    shoff = (shstrtab_off + len(shstrtab) + 7) & ~7

    shdrs = []

    def shdr(name, stype, flags, addr, off, size, link=0, info=0, align=1, entsize=0):
        shdrs.append(struct.pack("<IIQQQQIIQQ", name, stype, flags, addr, off, size,
                                 link, info, align, entsize))

    # 0: NULL
    shdr(0, SHT_NULL, 0, 0, 0, 0, 0, 0, 0, 0)
    # 1: .text
    shdr(shnames["text"], SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, BASE, text_off,
         text_size, 0, 0, 4, 0)
    # 2: .tohost
    shdr(shnames["tohost"], SHT_PROGBITS, SHF_ALLOC | SHF_WRITE, TOHOST, tohost_off, 8,
         0, 0, 8, 0)
    # 3: .bss（NOBITS：只有 memsz，没有文件内容 → 验证 ELF loader 的零填充）
    shdr(shnames["bss"], SHT_NOBITS, SHF_ALLOC | SHF_WRITE, SCRATCH, tohost_off + 8,
         0x1000, 0, 0, 16, 0)
    # 4: .symtab
    shdr(shnames["symtab"], SHT_SYMTAB, 0, 0, symtab_off, len(symtab), 5, 4, 8, 24)
    # 5: .strtab
    shdr(shnames["strtab"], SHT_STRTAB, 0, 0, strtab_off, len(strtab), 0, 0, 1, 0)
    # 6: .shstrtab
    shdr(shnames["shstrtab"], SHT_STRTAB, 0, 0, shstrtab_off, len(shstrtab), 0, 0, 1, 0)
    shstrtab_idx = 6

    ehdr = struct.pack(
        "<16sHHIQQQIHHHHHH",
        b"\x7fELF\x02\x01\x01\x00" + b"\x00" * 8,
        2,          # e_type = ET_EXEC
        243,        # e_machine = EM_RISCV
        1,          # e_version
        BASE,       # e_entry
        phoff,
        shoff,
        0,          # e_flags（无 RVC / 无浮点 ABI 标记）
        ehdr_size,
        phentsize,
        phnum,
        phentsize,  # e_shentsize（沿用 64? 下面覆盖）
        len(shdrs),
        shstrtab_idx,
    )
    # e_shentsize 需要 64，重新打包更安全
    ehdr = struct.pack(
        "<16sHHIQQQIHHHHHH",
        b"\x7fELF\x02\x01\x01\x00" + b"\x00" * 8,
        2, 243, 1, BASE, phoff, shoff, 0, ehdr_size, phentsize, phnum, 64,
        len(shdrs), shstrtab_idx,
    )

    phdrs = b""
    # 1) .text（RX）
    phdrs += struct.pack("<IIQQQQQQ", PT_LOAD, 5, text_off, BASE, BASE, text_size,
                         text_size, 16)
    # 2) .tohost（RW）
    phdrs += struct.pack("<IIQQQQQQ", PT_LOAD, 6, tohost_off, TOHOST, TOHOST, 8, 8, 8)
    # 3) .bss（RW，filesz=0，memsz=0x1000）
    phdrs += struct.pack("<IIQQQQQQ", PT_LOAD, 6, tohost_off + 8, SCRATCH, SCRATCH, 0,
                         0x1000, 8)

    out = bytearray()
    out += ehdr
    assert len(out) == phoff
    out += phdrs
    assert len(out) <= text_off
    out += b"\x00" * (text_off - len(out))
    out += text
    out += b"\x00" * (tohost_off - len(out))
    out += struct.pack("<Q", 0)              # tohost 初值 0
    out += b"\x00" * (symtab_off - len(out))
    out += symtab
    out += strtab
    out += shstrtab
    out += b"\x00" * (shoff - len(out))
    for s in shdrs:
        out += s
    return bytes(out)


def main():
    ap = argparse.ArgumentParser(description="生成 core harness 自检 ELF")
    ap.add_argument("--out", required=True, help="输出 ELF 路径")
    ap.add_argument("--listing", action="store_true", help="打印反汇编清单")
    ap.add_argument("--variant", default="pass", choices=["pass", "fail", "ecall"],
                    help="pass=写 tohost 1；fail=写 tohost 3；ecall=执行 ecall 停机")
    args = ap.parse_args()

    prog = build_program(args.variant)
    words = [w for w, _ in prog]
    if args.listing:
        for i, (w, txt) in enumerate(prog):
            print("  %08x: %08x    %s" % (BASE + 4 * i, w, txt))
    blob = build_elf(words)
    with open(args.out, "wb") as f:
        f.write(blob)
    print("selftest ELF: %s variant=%s (%d bytes, %d instructions, entry=0x%08x, tohost=0x%08x)"
          % (args.out, args.variant, len(blob), len(words), BASE, TOHOST))
    return 0


if __name__ == "__main__":
    sys.exit(main())
