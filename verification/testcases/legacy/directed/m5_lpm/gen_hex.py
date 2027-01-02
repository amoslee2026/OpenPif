#!/usr/bin/env python3
# =============================================================================
# gen_hex.py —— m5_lpm 用例镜像生成器（**无需 RISC-V 工具链**）
#
# 为什么要有它：本机没有 riscv64-unknown-elf 工具链，而 m5_lpm 的机器码很短
# （< 40 条指令）且必须逐字节可复现。本脚本用显式的 RV64I 编码函数生成
# `m5_lpm.hex`（Verilator harness 的 `@addr + 32-bit words` 格式），`m5_lpm.S`
# 是同一份程序的**可读参考**（两者 MUST 保持一致；改一处就要改另一处）。
#
# 用法：python3 gen_hex.py            # 写 m5_lpm.hex
#       python3 gen_hex.py --print    # 只打印（不落盘）
#
# 程序（hart0 执行，其余 hart 停在 `park`）:
#   1) csrr mhartid；非 0 → park（wfi; j park）
#   2) sig[0] = 0x4c504d30_00000001（magic：证明执行到 WFI 之前）
#   3) 重复 3 次：
#        mtimecmp[31:0] = mtime[31:0] + delta（delta=200，先 lo 后 hi=0）
#        wfi
#        sig[i+1] = 第 i 次 WFI 之后的计数（1/2/3）
#   4) sig[4] = 0x4c504d30_000000ff（magic：证明三次 WFI 都返回了）
#   5) tohost = 1（退出）
#
# 判据：三次 WFI 之后 `sig[1..3]` 必须是 1/2/3 —— 只要 WFI 停核后**醒不过来**，
# 就永远写不到 sig[3]/tohost，harness 到 max-cycles 判 FAIL。所以本用例同时覆盖
# 「WFI 停等」「定时器唤醒（中断使能位为 0 时仅唤醒，不进陷阱）」两条 ch14 语义。
#
# @spec-ref: R3S1 用户手册 p155（14.3 核心 WFI 流程）、p77（INT §9.3 退出握手）
# @spec-ref: verification/testcases/directed/m5_lpm/README.md
# =============================================================================
import sys

SIG_BASE   = 0x80002000
TOHOST     = 0x80001000
DATA_BASE  = 0x80000100
MTIMECMP   = 0x40044000
MTIME_BASE = 0x4004C000          # mtime 在 MTIME_BASE-8（0x4004_BFF8）

MAGIC1 = 0x4C504D3000000001      # "LPM0" + phase1
MAGIC2 = 0x4C504D30000000FF      # "LPM0" + end
DELTA  = 200                     # WFI 后等待的时钟拍数（远大于停等往返延迟）


# ---- RV64I 编码助手 --------------------------------------------------------
def r_type(f7, rs2, rs1, f3, rd, op):
    return ((f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op)


def i_type(imm, rs1, f3, rd, op):
    return (((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op)


def s_type(imm, rs2, rs1, f3, op):
    imm &= 0xFFF
    return (((imm >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
            ((imm & 0x1F) << 7) | op)


def b_type(imm, rs2, rs1, f3, op):
    imm &= 0x1FFF
    return (((imm >> 12) & 1) << 31 | ((imm >> 5) & 0x3F) << 25 |
            (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
            ((imm >> 1) & 0xF) << 8 | ((imm >> 11) & 1) << 7 | op)


def j_type(imm, rd, op):
    imm &= 0x1FFFFF
    return (((imm >> 20) & 1) << 31 | ((imm >> 1) & 0x3FF) << 21 |
            ((imm >> 11) & 1) << 20 | ((imm >> 12) & 0xFF) << 12 |
            (rd << 7) | op)


def lui(rd, imm20):        return (imm20 << 12) | (rd << 7) | 0x37
def addi(rd, rs1, imm):    return i_type(imm, rs1, 0b000, rd, 0x13)
def add(rd, rs1, rs2):     return r_type(0x00, rs2, rs1, 0b000, rd, 0x33)
def ld(rd, rs1, imm):      return i_type(imm, rs1, 0b011, rd, 0x03)
def lw(rd, rs1, imm):      return i_type(imm, rs1, 0b010, rd, 0x03)
def sd(rs2, rs1, imm):     return s_type(imm, rs2, rs1, 0b011, 0x23)
def sw(rs2, rs1, imm):     return s_type(imm, rs2, rs1, 0b010, 0x23)
def bne(rs1, rs2, imm):    return b_type(imm, rs2, rs1, 0b001, 0x63)
def slli(rd, rs1, sh):     return r_type(0x00, sh, rs1, 0b001, rd, 0x13)
def jal(rd, imm):          return j_type(imm, rd, 0x6F)
def csrr(rd, csr):         return i_type(csr, 0, 0b010, rd, 0x73)


WFI   = 0x10500073
NOP   = 0x00000013


def build():
    """返回 (code_words, data_words)。code 从 0x8000_0000 起，data 从 DATA_BASE 起。"""
    code = []
    labels = {}

    def emit(w):
        code.append(w & 0xFFFFFFFF)

    def here():
        return 0x80000000 + 4 * len(code)

    # 指针寄存器：0x8000_0000 段 MUST 用 addi+slli 合成，**不能**用 lui ——
    # RV64 的 lui 会把 bit31 符号扩展到 64 位（0x8000_0000 → 0xFFFF_FFFF_8000_0000），
    # 后续 ld/sd 的地址会被 PMA 截断成 0xFF_8000_0xxx 而落到 RAM 之外。
    #
    # x9  = 0x8000_0000（数据基址）  x6 = sig 0x80002000  x5 = tohost 0x80001000
    # x7  = mtimecmp 0x4004_4000     x8 = mtime 基址 0x4004_C000（读 -8）
    # x10 = magic1  x11 = 计数  x12 = delta  x13 = 剩余轮数
    # x14 = mtime 值  x15 = hartid  x16 = magic2  x17 = 临时
    emit(csrr(15, 0xF14))               # 0x000 csrr x15, mhartid
    labels['bne_park'] = len(code)
    emit(bne(15, 0, 0))                 # 0x004 bne x15, x0, park（偏移回填）
    emit(addi(9, 0, 1))                 # 0x008
    emit(slli(9, 9, 31))                # 0x00c x9 = 0x8000_0000
    emit(lui(17, 0x1))                  # 0x010 x17 = 0x1000
    emit(add(6, 9, 17))                 # 0x014 sig = 0x80002000
    emit(add(17, 17, 17))               # 0x018 x17 = 0x2000
    emit(add(5, 9, 17))                 # 0x01c tohost = 0x80001000
    emit(lui(7, 0x40044))               # 0x020 mtimecmp = 0x4004_4000
    emit(lui(8, 0x4004C))               # 0x024 mtime 基址 = 0x4004_C000
    emit(ld(10, 9, 0x100))              # 0x028 x10 = magic1
    emit(lw(12, 9, 0x108))              # 0x02c x12 = delta
    emit(addi(11, 0, 0))                # 0x030 counter = 0
    emit(addi(13, 0, 3))                # 0x034 remaining = 3
    emit(sd(10, 6, 0))                  # 0x038 sig[0] = magic1

    labels['loop'] = len(code)          # 0x03c
    emit(addi(11, 11, 1))               # counter++
    emit(lw(14, 8, -8))                 # x14 = mtime[31:0]（0x4004_BFF8）
    emit(add(14, 14, 12))               # x14 += delta
    emit(sw(14, 7, 0))                  # mtimecmp.lo = deadline
    emit(sw(0, 7, 4))                   # mtimecmp.hi = 0
    emit(WFI)                           # WFI（停等到 deadline）
    emit(addi(6, 6, 8))                 # sig 指针 +8
    emit(sd(11, 6, 0))                  # sig[i] = counter
    emit(addi(13, 13, -1))              # remaining--
    off = 4 * (labels['loop'] - len(code))
    emit(bne(13, 0, off))               # bne x13, x0, loop

    emit(ld(16, 9, 0x110))              # x16 = magic2
    emit(sd(16, 6, 8))                  # sig[4] = magic2
    emit(addi(10, 0, 1))                # 1
    emit(sd(10, 5, 0))                  # tohost = 1
    emit(jal(0, 0))                     # spin

    labels['park'] = len(code)
    emit(WFI)                           # park: wfi
    off = 4 * (labels['park'] - len(code))
    emit(jal(0, off))                   # jal x0, park

    # 回填 bne_park：目标 = park
    off = 4 * (labels['park'] - labels['bne_park'])
    code[labels['bne_park']] = bne(15, 0, off)

    data = [
        MAGIC1 & 0xFFFFFFFF, MAGIC1 >> 32,
        DELTA & 0xFFFFFFFF, 0,
        MAGIC2 & 0xFFFFFFFF, MAGIC2 >> 32,
    ]
    return code, data


def emit_hex(code, data):
    out = ["@80000000"]
    out += ["%08x" % w for w in code]
    out.append("@%08x" % DATA_BASE)
    out += ["%08x" % w for w in data]
    return "\n".join(out) + "\n"


def main():
    code, data = build()
    text = emit_hex(code, data)
    if "--print" in sys.argv:
        sys.stdout.write(text)
        return 0
    import os
    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "m5_lpm.hex"), "w") as f:
        f.write(text)
    print("[gen_hex] m5_lpm.hex: %d code words + %d data words" % (len(code), len(data)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
