#!/usr/bin/env python3
"""m5_bpu 的机器码生成器（不依赖 RISC-V 工具链）。

背景：本机没有 riscv64-unknown-elf 工具链，而 m5_bpu 需要一个能被 core 回归
（utils/regress.sh → utils/rtl_sim.sh）装载的 .hex。这里用**极小的手写汇编器**
把 `m5_bpu.S` 里的同一段程序编码成 RV64I 机器码，输出 32-bit/行的 `.hex`
（`@80000000` 起始地址，与其它 directed 用例同格式）。

指令覆盖：addi / lui / auipc / slli / srli / sw / bne / beq / jal / jalr。
注意 RV64 的 `lui` 结果要**符号扩展**到 64 位，所以 `lui x5, 0x80002` 得到的是
0xFFFF_FFFF_8000_2000（负数，物理地址越界）；用 `slli/srli 32` 截断成
0x0000_0000_8000_2000 才是 RAM 里的 tohost 地址。
判据自校验：程序把 tohost(0x80001000) 写成 1 = PASS；失败写 fail code。

用法：
    python3 gen_hex.py            # 重新生成 m5_bpu.hex
"""

import sys
from pathlib import Path
from typing import Dict, List

HERE = Path(__file__).resolve().parent
BASE = 0x8000_0000
TOHOST = 0x80001000
SIG = 0x80002000


# ---------------------------------------------------------------------------
# 编码器
# ---------------------------------------------------------------------------
def enc_r(opcode: int, rd: int, f3: int, rs1: int, rs2: int, f7: int) -> int:
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | opcode


def enc_i(opcode: int, rd: int, f3: int, rs1: int, imm: int) -> int:
    assert -(1 << 11) <= imm < (1 << 11), f"imm out of range: {imm}"
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | opcode


def enc_s(f3: int, rs1: int, rs2: int, imm: int) -> int:
    assert -(1 << 11) <= imm < (1 << 11), f"imm out of range: {imm}"
    i = imm & 0xFFF
    return ((i >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((i & 0x1F) << 7) | 0x23


def enc_b(f3: int, rs1: int, rs2: int, imm: int) -> int:
    assert imm % 2 == 0 and -(1 << 12) <= imm < (1 << 12), f"bimm: {imm}"
    i = imm & 0x1FFF
    return (((i >> 12) & 1) << 31) | (((i >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) | \
           (f3 << 12) | (((i >> 1) & 0xF) << 8) | (((i >> 11) & 1) << 7) | 0x63


def enc_j(rd: int, imm: int) -> int:
    assert imm % 2 == 0 and -(1 << 20) <= imm < (1 << 20), f"jimm: {imm}"
    i = imm & 0x1FFFFF
    return (((i >> 20) & 1) << 31) | (((i >> 1) & 0x3FF) << 21) | (((i >> 11) & 1) << 20) | \
           (((i >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F


def enc_shift(f3: int, f6: int, rd: int, rs1: int, shamt: int) -> int:
    """RV64I 移位立即数：imm[11:6] = f6，imm[5:0] = shamt。

    SLLI = f3 001 / f6 000000；SRLI = f3 101 / f6 000000；SRAI = f3 101 / f6 010000。
    （SRLI 与 SRAI 只差 imm[11:6]，funct3 相同 —— 写错就变成算术右移。）
    """
    return ((f6 & 0x3F) << 26) | (shamt << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | 0x13


SHIFT = {"slli": (1, 0x00), "srli": (5, 0x00), "srai": (5, 0x10)}


def enc_u(opcode: int, rd: int, imm20: int) -> int:
    return ((imm20 & 0xFFFFF) << 12) | (rd << 7) | opcode


# `auipc x9,0` 的位置 + IBP_SKIP 必须正好等于 `after` 标签（生成时断言）
IBP_SKIP = 24

# ---------------------------------------------------------------------------
# 程序（与 m5_bpu.S 一一对应）
#   x7 = 循环计数、x8 = 累加器、x1 = ra、x5/x6 = scratch、x9 = 间接跳转目标
# ---------------------------------------------------------------------------
PROG = [
    # ---- 8 次循环，每次 acc += 3，再 call add7（acc += 7）----
    ("addi", 8, 0, 0, 0),        # addi x8, x0, 0        acc = 0
    ("addi", 7, 0, 0, 8),        # addi x7, x0, 8        counter = 8
    ("label", "loop"),
    ("addi", 8, 8, 0, 3),        # addi x8, x8, 3
    ("jal", 1, "add7"),          # jal  x1, add7         ← RAS push
    ("addi", 7, 7, 0, -1),       # addi x7, x7, -1
    ("bne", 7, 0, "loop"),       # bne  x7, x0, loop     ← BHT/BTB（后向）
    # ---- 间接跳转跳过 3 条毒化指令（IBP）----
    ("auipc", 9, 0),             # auipc x9, 0
    ("addi", 9, 9, 0, IBP_SKIP), # addi  x9, x9, IBP_SKIP（跳过 3 条毒化指令）
    ("jalr", 0, 9, 0),           # jalr  x0, 0(x9)      ← IBP
    ("addi", 8, 8, 0, 1000),     # poison
    ("addi", 8, 8, 0, 1000),     # poison
    ("addi", 8, 8, 0, 1000),     # poison
    ("label", "after"),
    # ---- 自校验：acc 必须等于 8*(3+7)=80 ----
    ("addi", 6, 0, 0, 80),
    ("bne", 8, 6, "fail"),       # ← 前向条件分支
    # ---- 架构签名 0x80002000：sig[0]=acc, sig[1]=counter, sig[2]=0x5a5 ----
    ("lui", 5, SIG >> 12),       # lui x5, 0x80001
    ("slli", 5, 5, 32),
    ("srli", 5, 5, 32),          # x5 = 0x80002000
    ("sw", 8, 5, 0),             # sig[0] = acc = 80
    ("sw", 7, 5, 4),             # sig[1] = counter = 0
    ("addi", 6, 0, 0, 0x5A5),
    ("sw", 6, 5, 8),             # sig[2] = 0x5a5
    ("lui", 5, TOHOST >> 12),    # lui x5, 0x80002  → 符号扩展后是 0xFFFF_FFFF_8000_2000
    ("slli", 5, 5, 32),          # 截断高 32 位后再清零：x5 = 0x80001000（正数）
    ("srli", 5, 5, 32),
    ("addi", 6, 0, 0, 1),
    ("sw", 6, 5, 0),             # sw x6, 0(x5)  → tohost = 1（PASS）
    ("label", "halt"),
    ("jal", 0, "halt"),          # 自旋等 harness 收尾
    # ---- 函数 add7 / 失败出口 ----
    ("label", "add7"),
    ("addi", 8, 8, 0, 7),
    ("jalr", 0, 1, 0),           # ret
    ("label", "fail"),
    ("lui", 5, TOHOST >> 12),
    ("slli", 5, 5, 32),
    ("srli", 5, 5, 32),
    ("lui", 6, 0xE),             # 0xE000
    ("addi", 6, 6, 0, -0x153),   # 0xE000-0x153 = 0xDEAD
    ("sw", 6, 5, 0),             # tohost = 0xDEAD（FAILCODE）
    ("jal", 0, "halt"),
]


def build() -> List[int]:
    # pass 1：地址
    labels = {}  # type: Dict[str, int]
    addr = BASE
    for ins in PROG:
        if ins[0] == "label":
            labels[ins[1]] = addr
        else:
            addr += 4
    # 断言：间接跳转目标 = auipc 地址 + IBP_SKIP = after 标签
    a = BASE
    for ins in PROG:
        if ins[0] == "auipc":
            assert a + IBP_SKIP == labels["after"], \
                f"IBP target 0x{a + IBP_SKIP:x} != after 0x{labels['after']:x}"
        if ins[0] != "label":
            a += 4
    # pass 2：编码
    words = []  # type: List[int]
    addr = BASE
    for ins in PROG:
        op = ins[0]
        if op == "label":
            continue
        if op == "addi":
            _, rd, rs1, _, imm = ins
            words.append(enc_i(0x13, rd, 0, rs1, imm))
        elif op in ("slli", "srli"):
            _, rd, rs1, shamt = ins
            f3, f6 = SHIFT[op]
            words.append(enc_shift(f3, f6, rd, rs1, shamt))
        elif op == "lui":
            _, rd, imm20 = ins
            words.append(enc_u(0x37, rd, imm20))
        elif op == "auipc":
            _, rd, imm20 = ins
            words.append(enc_u(0x17, rd, imm20))
        elif op == "sw":
            _, rs2, rs1, imm = ins
            words.append(enc_s(2, rs1, rs2, imm))
        elif op == "bne":
            _, rs1, rs2, lbl = ins
            words.append(enc_b(1, rs1, rs2, labels[lbl] - addr))
        elif op == "beq":
            _, rs1, rs2, lbl = ins
            words.append(enc_b(0, rs1, rs2, labels[lbl] - addr))
        elif op == "jal":
            _, rd, lbl = ins
            words.append(enc_j(rd, labels[lbl] - addr))
        elif op == "jalr":
            _, rd, rs1, imm = ins
            words.append(enc_i(0x67, rd, 0, rs1, imm))
        else:
            raise SystemExit(f"unknown mnemonic {op}")
        addr += 4
    return words


def main() -> int:
    words = build()
    argv = sys.argv[1:]
    hexf = HERE / "m5_bpu.hex"
    if len(argv) == 2 and argv[0] == "--out":
        hexf = Path(argv[1])
    elif argv:
        raise SystemExit("usage: gen_hex.py [--out PATH]")
    lines = [f"@{BASE:08x}"] + [f"{w:08x}" for w in words]
    hexf.write_text("\n".join(lines) + "\n")
    print(f"[m5_bpu] wrote {hexf.name}: {len(words)} instructions "
          f"({len(words) * 4} B), entry 0x{BASE:08x}, tohost 0x{TOHOST:08x}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
