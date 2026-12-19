#!/usr/bin/env python3
# =============================================================================
# gen_hex.py —— m5_coproc 的**最小汇编器**（无 riscv64 gcc 环境下的替代路径）
#
# 背景：本机没有 riscv64-*-gcc（AGENTS.md「工具链与环境」），而定向用例需要
#   .hex（Verilator harness 装载）与 .elf（ISS 生成 golden signature）。
#   本脚本只实现 m5_coproc.S 用到的语法子集，**不是通用汇编器**：
#     指令：la li csrw csrr lw lwu sw addi ori beq bne j mret
#     伪操作：.section .text / .globl / .word 0x...
#     标签：`name:`（可独占一行，也可与指令同行）
#   遇到不支持的行一律报错退出（禁止静默跳过）。
#
# 产物（同目录）：
#   m5_coproc.bin  纯二进制镜像（基址 0x8000_0000）
#   m5_coproc.hex  Verilator harness 的 hex（@80000000 + 每行一个 32 bit 字）
#   m5_coproc.elf  最小 ELF64（1 个 PT_LOAD，entry=0x8000_0000），供 ISS 装载
#
# 用法： python3 gen_hex.py [m5_coproc.S]
# =============================================================================
import os
import struct
import sys

BASE = 0x80000000

REGS = {
    "zero": 0, "ra": 1, "sp": 2, "gp": 3, "tp": 4,
    "t0": 5, "t1": 6, "t2": 7, "t3": 28, "t4": 29, "t5": 30, "t6": 31,
    "s0": 8, "s1": 9, "s2": 18, "s3": 19, "s4": 20, "s5": 21,
    "s6": 22, "s7": 23, "s8": 24, "s9": 25, "s10": 26, "s11": 27,
    "a0": 10, "a1": 11, "a2": 12, "a3": 13, "a4": 14, "a5": 15,
    "a6": 16, "a7": 17,
}
for _i in range(32):
    REGS["x%d" % _i] = _i

CSRS = {
    "mtvec": 0x305, "mcause": 0x342, "mtval": 0x343, "mepc": 0x341,
    "mxstatus": 0x7C0, "mstatus": 0x300,
}


def reg(tok):
    t = tok.strip()
    if t not in REGS:
        raise SystemExit("未知寄存器: %r" % t)
    return REGS[t]


def csr(tok):
    t = tok.strip()
    if t in CSRS:
        return CSRS[t]
    if t.startswith("0x"):
        return int(t, 16)
    raise SystemExit("未知 CSR: %r" % t)


def imm(tok):
    t = tok.strip()
    if t.startswith("0x") or t.startswith("-0x"):
        return int(t, 16)
    return int(t, 10)


def enc_i(opc, f3, rd, rs1, im):
    if not (-2048 <= im <= 2047):
        raise SystemExit("I 型立即数越界: %d" % im)
    return ((im & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | opc


def enc_s(opc, f3, rs1, rs2, im):
    if not (-2048 <= im <= 2047):
        raise SystemExit("S 型立即数越界: %d" % im)
    u = im & 0xFFF
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | \
           ((u & 0x1F) << 7) | opc


def enc_b(opc, f3, rs1, rs2, off):
    if off % 2 or not (-4096 <= off <= 4094):
        raise SystemExit("B 型偏移越界: %d" % off)
    u = off & 0x1FFF
    return (((u >> 12) & 1) << 31) | (((u >> 5) & 0x3F) << 25) | (rs2 << 20) | \
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xF) << 8) | \
           (((u >> 11) & 1) << 7) | opc


def enc_u(opc, rd, im20):
    return ((im20 & 0xFFFFF) << 12) | (rd << 7) | opc


def enc_j(opc, rd, off):
    if off % 2 or not (-(1 << 20) <= off < (1 << 20)):
        raise SystemExit("J 型偏移越界: %d" % off)
    u = off & 0x1FFFFF
    return (((u >> 20) & 1) << 31) | (((u >> 1) & 0x3FF) << 21) | \
           (((u >> 11) & 1) << 20) | (((u >> 12) & 0xFF) << 12) | (rd << 7) | opc


def li_words(rd, v):
    """`li rd, v` 的展开（32 bit 字列表）。

    @agent-caution 0x8000_0000..0xFFFF_FFFF 必须走 4 条序列：lui 会把 32 bit
    结果**符号扩展**到 64 位（RV64），直接 lui+addi 得到的是 0xFFFF_FFFF_8000_xxxx，
    用它做访存基址会 store access fault（本用例第一版就踩了这个坑）。
    """
    if -2048 <= v <= 2047:
        return [enc_i(0x13, 0, rd, 0, v)]
    hi = (v + 0x800) >> 12
    lo = v - (hi << 12)
    if 0 <= v < (1 << 32) and v >= 0x8000_0000:
        return [enc_u(0x37, rd, hi), enc_i(0x13, 0, rd, rd, lo),
                enc_i(0x13, 1, rd, rd, 32), enc_i(0x13, 5, rd, rd, 32)]
    return [enc_u(0x37, rd, hi), enc_i(0x13, 0, rd, rd, lo)]


def li_size(v):
    return 4 * len(li_words(0, v))


def split_ops(txt):
    return [x.strip() for x in txt.split(",")] if txt.strip() else []


def parse_line(line):
    """返回 (labels, mnemonic, ops) 或 None。"""
    line = line.split("#")[0].split("//")[0].strip()
    if not line:
        return None
    labels = []
    while True:
        if ":" in line:
            head, rest = line.split(":", 1)
            if head.strip() and " " not in head.strip():
                labels.append(head.strip())
                line = rest.strip()
                continue
        break
    if not line:
        return labels, None, []
    parts = line.split(None, 1)
    return labels, parts[0].lower(), (parts[1] if len(parts) > 1 else "")


class Asm:
    def __init__(self, lines):
        self.lines = lines
        self.pc = BASE
        self.labels = {}
        self.items = []          # (addr, mnemonic, ops, nslots)
        self.patch = []          # 需要第二遍解析标签的项

    def size_of(self, mn, ops):
        if mn in (".section", ".globl", ".text"):
            return 0
        if mn == ".word":
            return 4
        if mn == "li":
            o = split_ops(ops)
            return li_size(imm(o[1]))
        if mn == "la":
            return 8
        return 4

    def pass1(self):
        for raw in self.lines:
            r = parse_line(raw)
            if r is None:
                continue
            labels, mn, ops = r
            for lb in labels:
                if lb in self.labels:
                    raise SystemExit("重复标签: %s" % lb)
                self.labels[lb] = self.pc
            if mn is None:
                continue
            n = self.size_of(mn, ops)
            if n:
                self.items.append((self.pc, mn, ops))
            self.pc += n

    def assemble(self):
        out = bytearray()
        for addr, mn, ops in self.items:
            words = self.emit(addr, mn, ops)
            for w in words:
                out += struct.pack("<I", w & 0xFFFFFFFF)
        return bytes(out)

    def emit(self, addr, mn, ops):
        o = split_ops(ops)
        if mn == ".word":
            return [imm(o[0])]
        if mn == "li":
            return li_words(reg(o[0]), imm(o[1]))
        if mn == "la":
            rd, lb = reg(o[0]), o[1]
            if lb not in self.labels:
                raise SystemExit("未知标签: %s" % lb)
            delta = self.labels[lb] - addr
            hi = (delta + 0x800) >> 12
            lo = delta - (hi << 12)
            return [enc_u(0x17, rd, hi), enc_i(0x13, 0, rd, rd, lo)]
        if mn == "addi":
            return [enc_i(0x13, 0, reg(o[0]), reg(o[1]), imm(o[2]))]
        if mn == "ori":
            return [enc_i(0x13, 6, reg(o[0]), reg(o[1]), imm(o[2]))]
        if mn == "lw":
            m = o[1].replace(" ", "")
            off, base = m.split("(")
            return [enc_i(0x03, 2, reg(o[0]), reg(base.rstrip(")")), imm(off))]
        if mn == "lwu":   # 零扩展 32 bit（mtval 是零扩展的原始编码，不能用 lw 符号扩展比）
            m = o[1].replace(" ", "")
            off, base = m.split("(")
            return [enc_i(0x03, 6, reg(o[0]), reg(base.rstrip(")")), imm(off))]
        if mn == "sw":
            m = o[1].replace(" ", "")
            off, base = m.split("(")
            return [enc_s(0x23, 2, reg(base.rstrip(")")), reg(o[0]), imm(off))]
        if mn == "csrw":
            # csrw csr, rs  ==  csrrw x0, csr, rs
            return [enc_i(0x73, 1, 0, reg(o[1]), 0) | (csr(o[0]) << 20)]
        if mn == "csrr":
            # csrr rd, csr  ==  csrrs rd, csr, x0
            return [(csr(o[1]) << 20) | (0 << 15) | (2 << 12) | (reg(o[0]) << 7) | 0x73]
        if mn == "beq":
            return [enc_b(0x63, 0, reg(o[0]), reg(o[1]), self.labels[o[2]] - addr)]
        if mn == "bne":
            return [enc_b(0x63, 1, reg(o[0]), reg(o[1]), self.labels[o[2]] - addr)]
        if mn == "j":
            return [enc_j(0x6F, 0, self.labels[o[0]] - addr)]
        if mn == "mret":
            return [0x30200073]
        raise SystemExit("不支持的指令: %s %s" % (mn, ops))


def write_elf(path, image, base):
    e_entry = base
    phoff = 64
    ehsize = 64
    phentsize = 56
    phnum = 1
    hdr = struct.pack("<4sBBBBB7x", b"\x7fELF", 2, 1, 1, 0, 0)
    hdr += struct.pack("<HHIQQQIHHHHHH",
                       2,          # ET_EXEC
                       243,        # EM_RISCV
                       1,          # version
                       e_entry, phoff, 0,
                       0, ehsize, phentsize, phnum, 64, 0, 0)
    ph = struct.pack("<IIQQQQQQ",
                     1,                     # PT_LOAD
                     7,                     # R|W|X
                     ehsize + phentsize,    # p_offset（数据紧跟 ELF 头 + 程序头）
                     base, base,
                     len(image), len(image), 0x1000)
    with open(path, "wb") as f:
        f.write(hdr + ph + image)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    src = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "m5_coproc.S")
    name = os.path.splitext(os.path.basename(src))[0]
    lines = open(src, encoding="utf-8").read().splitlines()
    a = Asm(lines)
    a.pass1()
    image = a.assemble()

    binp = os.path.join(here, name + ".bin")
    hexp = os.path.join(here, name + ".hex")
    elfp = os.path.join(here, name + ".elf")
    open(binp, "wb").write(image)
    write_elf(elfp, image, BASE)

    out = ["@%08x" % BASE]
    for i in range(0, len(image), 4):
        out.append("%08x" % int.from_bytes(image[i:i + 4], "little"))
    open(hexp, "w", encoding="utf-8").write("\n".join(out) + "\n")
    print("assembled %s: %d bytes, %d words" % (name, len(image), len(image) // 4))


if __name__ == "__main__":
    main()
