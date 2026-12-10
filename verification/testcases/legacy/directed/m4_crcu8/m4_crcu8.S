#=============================================================================
# m4_crcu8.S —— 自研 `th.crcu8`（CRC-16 字节单步，custom-3 0x7B）定向用例
#
# 目的：
#   1) 编码合法且**无门控**（mxstatus.CUSTISAEE 保持复位值 0 也能执行）；
#   2) 语义与 CoreMark `crcu8(d,c) = (c>>8) ^ T[(c^d)&0xff]`（poly 0xA001）
#      逐位一致：覆盖 16 位数据的两字节链、crc=0/0xFFFF、byte=0/0xFF；
#   3) 64 位口径的**上位透传**：rs1[63:16] 原样进入 rd[55:8]，不是 16 位截断；
#   4) rd = x0 是合法 HINT：指令退休、x0 不变、源寄存器不变；
#   5) 任何异常都走 trap handler → tohost = FAIL，绝不静默 PASS。
#
# 编码（spec/ip/isa.md §2.18）：opcode=custom-3 0x7B、funct3=000、funct7=0000000。
#   word = 0x7B | rd<<7 | rs1<<15 | rs2<<20
# 本文件用 `.word` 写死编码（工具链无 th.crcu8 助记符）。
#
# 内存映射（与 harness / link.ld 一致）：
#   0x8000_0000  程序/数据 RAM
#   0x80002000  signature（16 × 64 bit）
#   0x80001000  tohost（写 1 = PASS；其它 = FAIL）
#
# signature：
#   w0 哨兵校验和（0 = x5/x6 未被改写）
#   w1 crcu16(0x1234, 0xFFFF) = 0x7D97
#   w2 crcu8(0x00, 0x0000)    = 0x0000（T[0] 边界）
#   w3 crcu8(0xFF, 0xFFFF)    = 0x00FF
#   w4 (0xDEAD_BEEF_1234_5678 >> 8) ^ T[0x78 ^ 0xA5] = 0xDEAD_BEEF_126D_96
#   w5 rd=x0 之后同一 crc 值（= w4，证明 HINT 无副作用）
#   w6 x0 读回（0）
#   w7 trap 计数（0；有 trap 直接 FAIL）
#
# 编译/生成 hex 与 golden：
#   cd verification/testcases/legacy/directed/m4_crcu8 && ./build.sh
#
# @spec-ref spec/ip/isa.md §2.18
# @spec-ref spec/design/assumptions.md#A-237
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ FAIL_TRAP, ((1 << 16) | 2)     # th.crcu8 触发异常：直接 FAIL

_start:
    la      t0, trap_handler
    csrw    mtvec, t0
    li      tp, SIG_BASE                # x4 = signature 基址

    # ---------- 哨兵：只有 x5/x6 参与校验，全程不得被写 ----------
    li      x5, 0x0123456789abcdef
    li      x6, 0xfedcba9876543210
    li      x14, 0                      # 结果自检累加器（0 = 全部一致）

    # ---------- 1) crcu16(0x1234, 0xFFFF)：两字节链 ----------
    li      x8, 0xffff                  # crc
    li      x9, 0x1234                  # data16
    .word   0x0094047b                  # th.crcu8 x8, x8, x9  → crcu8(0x34, crc)
    srli    x10, x9, 8
    .word   0x00a4047b                  # th.crcu8 x8, x8, x10 → crcu8(0x12, crc)
    sd      x8, 8(tp)                   # w1 = 0x7D97
    li      x15, 0x7d97
    xor     x15, x15, x8
    or      x14, x14, x15

    # ---------- 2) 边界：crc=0/byte=0 与 crc=0xFFFF/byte=0xFF ----------
    li      x8, 0
    li      x9, 0
    .word   0x0094047b                  # th.crcu8 x8, x8, x9
    sd      x8, 16(tp)                  # w2 = 0
    or      x14, x14, x8
    li      x8, 0xffff
    li      x9, 0xff
    .word   0x0094047b                  # th.crcu8 x8, x8, x9
    sd      x8, 24(tp)                  # w3 = 0x00FF
    li      x15, 0xff
    xor     x15, x15, x8
    or      x14, x14, x15

    # ---------- 3) 上位透传：rs1[63:16] 原样进入 rd[55:8] ----------
    li      x8, 0xdeadbeef12345678
    li      x9, 0xa5
    .word   0x0094047b                  # th.crcu8 x8, x8, x9
    sd      x8, 32(tp)                  # w4 = 0xDEADBEEF126D96
    li      x15, 0xdeadbeef126d96
    xor     x15, x15, x8
    or      x14, x14, x15

    # ---------- 4) rd=x0 合法 HINT：不写 x0、不改源 ----------
    .word   0x0094007b                  # th.crcu8 x0, x8, x9
    sd      x8, 40(tp)                  # w5 = w4（源寄存器不变）
    li      x15, 0xdeadbeef126d96
    xor     x15, x15, x8
    or      x14, x14, x15
    sd      zero, 48(tp)                # w6 = 0（x0 读回）

    # ---------- 5) 哨兵校验 + 结果自检 ----------
    li      x12, 0x0123456789abcdef
    xor     x12, x12, x5
    li      x13, 0xfedcba9876543210
    xor     x13, x13, x6
    or      x12, x12, x13
    or      x12, x12, x14               # 哨兵/CRC 任一不一致 ⇒ 非 0
    sltu    x12, zero, x12              # 0 = 全部一致
    sd      x12, 0(tp)                  # w0
    sd      zero, 56(tp)                # w7 = trap 计数 0
    bnez    x12, fail_check             # 自检失败 ⇒ 干净 FAIL

    # ---------- PASS ----------
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# ---------------------------------------------------------------------------
# 自检失败（CRC 值/哨兵不一致）：写 FAIL 后自旋。
# ---------------------------------------------------------------------------
    .balign 4
fail_check:
    li      t0, TOHOST
    li      t1, FAIL_TRAP
    sd      t1, 0(t0)
3:  j       3b

# ---------------------------------------------------------------------------
# trap handler：任何异常（含 cause 2 非法）都说明 th.crcu8/编码门控出错 → FAIL。
# ---------------------------------------------------------------------------
    .balign 4
trap_handler:
    li      t0, TOHOST
    li      t1, FAIL_TRAP
    sd      t1, 0(t0)
2:  j       2b
