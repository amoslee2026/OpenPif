# =============================================================================
# m5_lpm.S —— ch14 低功耗（WFI 停等 + 定时器唤醒）定向用例
#
# **本文件是可读参考**：本仓没有 riscv64 工具链，镜像由 `gen_hex.py` 逐指令
# 编码生成（与下面这 32 条指令一一对应）。改程序时 MUST 同时改两处，再跑
# `python3 gen_hex.py` 重建 `m5_lpm.hex`。
#
# 目的：
#   1) WFI 必须真的能**停**（ch14/INT §9.2.1）——每次 WFI 前把 CLINT 的
#      `mtimecmp` 设成 `mtime + 200`，WFI 之后要能醒来继续执行；
#   2) 中断使能位为 0 时，待决中断只**唤醒**、不进陷阱（INT §9.3）；
#   3) 多次 WFI 往返不会丢状态（3 轮，sig[1..3] = 1/2/3）；
#   4) 其余 3 个 hart 停在 `park`（WFI 循环）——若 WFI 停核且没有唤醒源，
#      它们只是挂着，不影响 hart0 判定；这同时验证「park 的 WFI 不会把
#      cluster 拖死」。
#
# 判据：hart0 走到 `tohost=1`；signature（0x80002000，NC 窗口）：
#   sig[0] = 0x4c504d30_00000001（"LPM0"+phase1，证明进 WFI 之前）
#   sig[1..3] = 1 / 2 / 3        （每次 WFI 之后写一次）
#   sig[4] = 0x4c504d30_000000ff（"LPM0"+end）
# 若 WFI 停核后醒不过来，sig[3]/tohost 永远写不到 → harness 到 max-cycles 判 FAIL。
#
# 寄存器约定（与 gen_hex.py 一致）:
#   x5  tohost 0x80001000     x6  sig 0x80002000     x7  mtimecmp 0x4004_4000
#   x8  mtime 基址 0x4004_C000（读 -8）                 x9  数据基址 0x8000_0000
#   x10 magic1                 x11 计数                x12 delta（=200）
#   x13 剩余轮数               x14 mtime 值            x15 hartid
#   x16 magic2                 x17 临时
#
# 注意：0x8000_0000 段 MUST 用 `addi+slli` 合成地址，不能用 `lui` —— RV64 的
#   lui 会把 bit31 符号扩展到 64 位（0x8000_0000 → 0xFFFF_FFFF_8000_0000），
#   后续 ld/sd 的地址被 PMA 截断后落到 RAM 之外（本用例最初就踩了这个坑）。
#
# @spec-ref R3S1 用户手册 p155（14.3 核心 WFI 流程）、p77（INT §9.3 退出握手）
# @spec-ref verification/testcases/directed/m5_lpm/README.md
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,   0x80002000
    .equ TOHOST,     0x80001000
    .equ MTIMECMP,   0x40044000
    .equ MTIME_BASE, 0x4004C000        # mtime 在 0x4004_BFF8 = base - 8
    .equ DATA_BASE,  0x80000100
    .equ DELTA,      200

_start:
    csrr  x15, 0xf14                   # 0x000  mhartid
    bne   x15, x0, park                # 0x004  只让 hart0 跑用例

    addi  x9, x0, 1                    # 0x008
    slli  x9, x9, 31                   # 0x00c  x9 = 0x8000_0000（零扩展！）
    lui   x17, 0x1                     # 0x010
    add   x6, x9, x17                  # 0x014  sig
    add   x17, x17, x17                # 0x018
    add   x5, x9, x17                  # 0x01c  tohost
    lui   x7, 0x40044                  # 0x020  mtimecmp
    lui   x8, 0x4004C                  # 0x024  mtime 基址

    ld    x10, 0x100(x9)               # 0x028  magic1
    lw    x12, 0x108(x9)               # 0x02c  delta
    addi  x11, x0, 0                   # 0x030  counter = 0
    addi  x13, x0, 3                   # 0x034  remaining = 3
    sd    x10, 0(x6)                   # 0x038  sig[0] = magic1

loop:                                  # 0x03c
    addi  x11, x11, 1                  # counter++
    lw    x14, -8(x8)                  # mtime[31:0]
    add   x14, x14, x12                # + delta
    sw    x14, 0(x7)                   # mtimecmp.lo = deadline
    sw    x0, 4(x7)                    # mtimecmp.hi = 0
    wfi                                # 0x050  停等到 deadline（MTIP 待决即醒）
    addi  x6, x6, 8                    # 0x054  sig 指针 +8
    sd    x11, 0(x6)                   # sig[i] = counter
    addi  x13, x13, -1                 # 0x05c
    bne   x13, x0, loop                # 0x060

    ld    x16, 0x110(x9)               # 0x064  magic2
    sd    x16, 8(x6)                   # 0x068  sig[4] = magic2
    addi  x10, x0, 1                   # 0x06c
    sd    x10, 0(x5)                   # 0x070  tohost = 1（PASS）
    jal   x0, 0                        # 0x074  spin

park:                                  # 0x078
    wfi                                # 0x078  从核停在 WFI
    jal   x0, park                     # 0x07c

    .section .data
    .align 3
data_magic1: .dword 0x4c504d3000000001
data_delta:  .dword 200
data_magic2: .dword 0x4c504d30000000ff
