#!/usr/bin/env python3
# =============================================================================
# verification/testcases/directed/common/mini_asm.py —— directed 用例的最小 RISC-V 汇编器
#
# 为什么需要它：远端节点 登录节点**没有 riscv64 工具链**（无 `riscv64-unknown-elf-gcc`，
# clang 12 也没有 RISC-V 后端），而 `verification/testcases/directed/*` 的 build.sh 都依赖 gcc。
# 这里用一个只覆盖本仓 directed 用例所需指令的迷你汇编器，直接生成：
#   * `<case>.hex` —— Verilator harness 的装载格式（`@80000000` + 每行一个 32 bit 字）
#   * `<case>.elf` —— 最小 ELF64（ET_EXEC / EM_RISCV，一个 PT_LOAD 段，无节表），给 Go ISS
#
# 支持的伪指令/指令：li / la / la_abs / mv / addi / ld / sd / csrrw / csrrs / csrrc /
#   csrw / csrr / csrs / csrc / auipc / jal / mret / ecall / ebreak / .word
#
# 两个 RV64 坑（都踩过）：
#   1. `lui 0x80000` 会**符号扩展**成 0xFFFF_FFFF_8000_0000 ⇒ 用它当 mtvec/数据地址会飞出镜像。
#      装地址一律用 `la`/`la_abs`（auipc 相对，零扩展）。
#   2. `addi x1,x1,imm` 的 imm 是 12 位有符号 ⇒ `li` 的 hi/lo 必须做进位补偿（下面 li_parts）。
#
# @spec-ref: verification/testcases/directed/m2_ill_load/README.md
# @spec-ref: plan/missue_p2_map.md §5.3.13
# =============================================================================

import os
import struct

BASE = 0x8000_0000
SIG_BASE = 0x80002000
TOHOST = 0x80001000

REG = {
    "zero": 0, "ra": 1, "sp": 2, "gp": 3, "tp": 4,
    "t0": 5, "t1": 6, "t2": 7, "s0": 8, "s1": 9,
    "a0": 10, "a1": 11, "a2": 12, "a3": 13, "a4": 14, "a5": 15,
    "a6": 16, "a7": 17, "s2": 18, "s3": 19, "s4": 20, "s5": 21,
    "s6": 22, "s7": 23, "s8": 24, "s9": 25, "s10": 26, "s11": 27,
    "t3": 28, "t4": 29, "t5": 30, "t6": 31,
}
CSR = {
    "mstatus": 0x300, "misa": 0x301, "medeleg": 0x302, "mideleg": 0x303,
    "mie": 0x304, "mtvec": 0x305, "mcounteren": 0x306,
    "mscratch": 0x340, "mepc": 0x341, "mcause": 0x342, "mtval": 0x343,
    "mip": 0x344, "mhartid": 0xF14, "marchid": 0xF12, "mimpid": 0xF13,
    "mvendorid": 0xF11, "mcycle": 0xB00, "minstret": 0xB02,
    "pmpcfg0": 0x3A0, "pmpaddr0": 0x3B0, "satp": 0x180, "mhcr": 0x7C1,
    "mxstatus": 0x7C0, "mcor": 0x7C2, "mhint": 0x7C5, "mrmr": 0x7C6,
    # ---- S 态 / PMP 全档（2026-11-14 补齐：m2_priv_matrix / m2_intr_multi /
    #      m2_trap_nest / m2_mtval 需要；此前只有 pmpcfg0/pmpaddr0）----
    # ⚠️ RV64 只有**偶数号** pmpcfg：pmpcfg0=0x3A0（entry0..7）、pmpcfg2=0x3A2（entry8..15）。
    #   `pmpcfg1`(0x3A1)/`pmpcfg3`(0x3A3) 在 RV64 **不存在**，写它吃 cause 2
    #   （2026-11-14 实测：m3_pmp_all_entries 曾因此第一个 A1 指令就 trap；R3S1 §6.4.2.2 / 图 6.5）。
    "pmpcfg2": 0x3A2,
    "pmpaddr1": 0x3B1, "pmpaddr2": 0x3B2, "pmpaddr3": 0x3B3,
    "menvcfg": 0x30A, "mseccfg": 0x747,
    "sstatus": 0x100, "sie": 0x104, "stvec": 0x105,
    "scounteren": 0x106, "senvcfg": 0x10A,
    "sscratch": 0x140, "sepc": 0x141, "scause": 0x142, "stval": 0x143,
    "sip": 0x144, "stimecmp": 0x14D,
    "time": 0xC01, "cycle": 0xC00, "instret": 0xC02,
}


def enc_u(op, rd, imm20):
    return ((imm20 & 0xFFFFF) << 12) | (REG[rd] << 7) | op


def enc_i(op, f3, rd, rs1, imm):
    return ((imm & 0xFFF) << 20) | (REG[rs1] << 15) | (f3 << 12) | (REG[rd] << 7) | op


def enc_s(op, f3, rs1, rs2, imm):
    imm &= 0xFFF
    return (((imm >> 5) & 0x7F) << 25) | (REG[rs2] << 20) | (REG[rs1] << 15) \
        | (f3 << 12) | ((imm & 0x1F) << 7) | op


def enc_j(op, rd, imm):
    imm &= 0x1F_FFFF
    return (((imm >> 20) & 1) << 31) | (((imm >> 1) & 0x3FF) << 21) \
        | (((imm >> 11) & 1) << 20) | (((imm >> 12) & 0xFF) << 12) \
        | (REG[rd] << 7) | op


def li_parts(imm):
    """RV64 `li`：返回 (hi20, lo12)；hi==0 时只需一条 addi。"""
    imm &= 0xFFFF_FFFF
    hi = ((imm + 0x800) >> 12) & 0xFFFFF
    lo = (imm - (hi << 12)) & 0xFFFF_FFFF
    if lo >= 0x800:
        lo -= 0x1000
    return hi, lo


class Asm:
    """两遍汇编：每条指令 4 B；`li` 按需展开 1 或 2 条。"""

    def __init__(self):
        self.items = []
        self.labels = {}

    def label(self, name):
        self.items.append(("label", name))

    def word(self, w):
        self.items.append(("word", w & 0xFFFF_FFFF))

    def li(self, rd, imm):
        self.items.append(("li", (rd, imm)))

    def addi(self, rd, rs1, imm):
        self.items.append(("word", enc_i(0x13, 0, rd, rs1, imm)))

    def mv(self, rd, rs):
        self.addi(rd, rs, 0)

    def ld(self, rd, off, rs1):
        self.items.append(("word", enc_i(0x03, 3, rd, rs1, off)))

    def sd(self, rs2, off, rs1):
        self.items.append(("word", enc_s(0x23, 3, rs1, rs2, off)))

    @staticmethod
    def csr_addr(csr):
        """CSR 号：名字查表，整数/十六进制串直接用（非法 CSR 用例需要 0xFFF 这类号）。"""
        if isinstance(csr, int):
            return csr & 0xFFF
        if csr in CSR:
            return CSR[csr]
        return int(csr, 0) & 0xFFF

    def _csr(self, f3, rd, csr, rs1):
        self.items.append(("word", enc_i(0x73, f3, rd, rs1, self.csr_addr(csr))))

    def csrw(self, csr, rs):
        self._csr(1, "zero", csr, rs)

    def csrr(self, rd, csr):
        self._csr(2, rd, csr, "zero")

    def csrs(self, csr, rs):
        self._csr(2, "zero", csr, rs)

    def csrc(self, csr, rs):
        self._csr(3, "zero", csr, rs)

    def auipc(self, rd, imm20):
        self.items.append(("word", enc_u(0x17, rd, imm20)))

    def la_abs(self, rd, addr):
        """把**绝对地址**装进 rd，且保持零扩展（auipc 相对本指令取差）。"""
        self.items.append(("la_abs", (rd, addr)))

    def la(self, rd, label):
        """PC 相对取址（等价 gcc 的 `la`）：auipc+addi，得**零扩展**地址。"""
        self.items.append(("la", (rd, label)))

    def jal(self, rd, label):
        self.items.append(("jal", (rd, label)))

    def nop(self):
        self.word(0x0000_0013)          # addi x0, x0, 0

    def align(self, n=16):
        """用 NOP 填充到 n 字节边界。

        为什么需要：4 发射核的**取指组**按 16 B 块打包（`openpif_ifu_grp`），
        要构造「同组 4 条」的用例，就得让这 4 条从 16 B 边界开始。
        `li`/`la` 会展开成 1–2 条，所以长度必须按已排布的字节数算，不能按条数。
        """
        size = sum(self._size(kind, payload) for kind, payload in self.items)
        while size % n:
            self.nop()
            size += 4

    def ecall(self):
        self.items.append(("word", 0x0000_0073))

    def ebreak(self):
        self.items.append(("word", 0x0010_0073))

    def mret(self):
        self.word(0x3020_0073)

    def sret(self):
        self.word(0x1020_0073)      # SRET (S 态返回)

    def wfi(self):
        self.word(0x1050_0073)

    def sfence_vma(self):
        # sfence.vma x0, x0 —— 全量刷 TLB
        self.word(0x1200_0073)

    def _size(self, kind, payload):
        if kind == "label":
            return 0
        if kind == "li":
            hi, _ = li_parts(payload[1])
            return 8 if hi else 4
        if kind in ("la", "la_abs"):
            return 8
        return 4

    def assemble(self):
        addr = BASE
        for kind, payload in self.items:
            if kind == "label":
                self.labels[payload] = addr
            addr += self._size(kind, payload)

        out = []
        for kind, payload in self.items:
            if kind == "label":
                continue
            if kind == "word":
                out.append(payload)
            elif kind == "li":
                rd, imm = payload
                hi, lo = li_parts(imm)
                if hi:
                    out.append(enc_u(0x37, rd, hi))
                    out.append(enc_i(0x13, 0, rd, rd, lo))
                else:
                    out.append(enc_i(0x13, 0, rd, "zero", lo))
            elif kind in ("la", "la_abs"):
                rd, tgt = payload
                here = BASE + 4 * len(out)
                delta = (self.labels[tgt] - here) if kind == "la" else (tgt - here)
                hi = ((delta + 0x800) >> 12) & 0xFFFFF
                lo = delta - (hi << 12)
                out.append(enc_u(0x17, rd, hi))          # auipc
                out.append(enc_i(0x13, 0, rd, rd, lo))   # addi
            elif kind == "la2":
                rd, label = payload
                here = BASE + 4 * len(out)
                delta = self.labels[label] - here
                hi = ((delta + 0x800) >> 12) & 0xFFFFF
                lo = delta - (hi << 12)
                out.append(enc_u(0x17, rd, hi))          # auipc
                out.append(enc_i(0x13, 0, rd, rd, lo))   # addi
            elif kind == "jal":
                rd, label = payload
                here = BASE + 4 * len(out)
                out.append(enc_j(0x6F, rd, self.labels[label] - here))
            else:
                raise AssertionError(kind)
        return out


def write_hex(words, path):
    lines = ["@%08x" % BASE]
    lines += ["%08x" % (w & 0xFFFF_FFFF) for w in words]
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")


def write_elf(words, path):
    """最小 ELF64（ET_EXEC / EM_RISCV）：一个 PT_LOAD 段，无节表。"""
    code = b"".join(struct.pack("<I", w & 0xFFFF_FFFF) for w in words)
    off = 0x1000
    ehsize, phentsize, phnum = 64, 56, 1
    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
    ehdr = ident + struct.pack(
        "<HHIQQQIHHHHHH",
        2, 243, 1, BASE, ehsize, 0, 0,   # e_phoff = 64（紧跟 ELF 头）
        ehsize, phentsize, phnum, 0, 0, 0,
    )
    phdr = struct.pack(
        "<IIQQQQQQ", 1, 5, off, BASE, BASE, len(code), len(code), 0x1000,
    )
    blob = bytearray(off)
    blob[0:len(ehdr)] = ehdr
    blob[ehsize:ehsize + len(phdr)] = phdr
    blob += code
    with open(path, "wb") as f:
        f.write(bytes(blob))
