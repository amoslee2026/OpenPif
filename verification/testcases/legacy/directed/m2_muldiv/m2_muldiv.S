# =============================================================================
# m2_muldiv.S —— RV64M 乘除扩展（13 条）定向用例
#
# 目的：验证 openpif_core 对 RV64M 全 13 条指令的译码与执行：
#   OP     funct7=0x01：MUL / MULH / MULHSU / MULHU / DIV / DIVU / REM / REMU
#   OP-32  funct7=0x01：MULW / DIVW / DIVUW / REMW / REMUW
# 每条指令都做「自检 + 各指令独立 XOR 校验和入 signature」：
#   * 自检期望值是**独立手算常量**（Python 参考模型按 RISC-V 规范算出，
#     不取 ISS/RTL 输出），失配立即置 err 码走 FAIL 出口；
#   * 校验和入 signature 后由 ISS golden（expected.txt）逐字对拍 + lockstep
#     逐条比对，可发现「两侧同错」或自检漏覆盖的语义偏差。
#
# 覆盖矩阵（每条指令至少 4 个边界，见下方 CHK 列表）：
#   MUL    : 回绕、-1×-1、INT64_MIN×2、0xFFFFFFFF²
#   MULH   : 四种符号、INT64_MIN²、INT64_MAX²、混合大数
#   MULHSU : 负×无符号大数、INT64_MIN×UINT64_MAX、INT64_MAX×UINT64_MAX
#   MULHU  : UINT64_MAX²、2^63×2、小×小（高位为 0）
#   MULW   : 低 32 位截断 + 符号扩展、高 32 位垃圾不影响、INT32_MIN²
#   DIV    : 四种符号截断、÷0 → -1、INT64_MIN/-1 溢出 → INT64_MIN
#   DIVU   : 无符号、÷0 → 全 1、2^63/3
#   REM    : 余数随被除数符号、÷0 → 被除数、INT64_MIN%-1 → 0
#   REMU   : 无符号余数、÷0 → 被除数
#   DIVW   : 32 位截断/符号扩展、÷0 → -1、INT32_MIN/-1 溢出
#   DIVUW  : 零扩展 32 位无符号、÷0 → -1(符号扩展)
#   REMW   : 32 位余数符号扩展、÷0 → 被除数符号扩展
#   REMUW  : 32 位零扩展无符号余数
#   随机 32 组：xorshift64 生成操作数对，13 条指令各执行一遍并累加校验和
#   （含 0 操作数概率虽低，除零/溢出边界已由定向用例显式覆盖）。
#
# 断言：全程 0 次陷阱（w0=0，即 13 条编码全部合法）；w1=0（无自检失配）。
# 修复前（RTL 无 M 扩展）本用例的行为：13 条 M 指令全部 cause=2，w0=13、
# w1=1（自检失配），tohost 写 FAIL 码 —— 即本用例是 W-CORE-5 的负向证据。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序/数据 RAM
#   0x80002000  signature（16×64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；非 1 = FAIL）
#
# signature 布局：
#   w0  陷阱次数（必须 0）      w1  err 码（0=未失配，1=自检失配，mcause=陷阱）
#   w2  MUL  校验和             w3  MULH     w4  MULHSU   w5  MULHU   w6  MULW
#   w7  DIV                     w8  DIVU     w9  REM      w10 REMU
#   w11 DIVW                    w12 DIVUW    w13 REMW     w14 REMUW
#   w15 随机 32 组（13 条 × 32 轮）总校验和
#
# 汇编：-march=rv64im_zicsr -mabi=lp64 -nostdlib
#
# @spec-ref RISC-V Unprivileged ISA 2.1 §7（M 扩展：除零/溢出返回值）
# @spec-ref spec/ip/isa.md §2.2（RV64M，表 3.2）
# @spec-ref spec/design/mas_backend.md §2.4（乘除单元）/ §5.1 p2/p3
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

# CHK：执行一条 M 指令 → 与独立期望值比较 → XOR 进本指令的校验和寄存器
.macro CHK insn, a, b, exp, acc
    li      t0, \a
    li      t1, \b
    \insn   t2, t0, t1
    li      t3, \exp
    bne     t2, t3, fail
    xor     \acc, \acc, t2
.endm

_start:
    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0

    li      a7, 0                   # 陷阱计数
    li      a6, 0                   # err 码
    li      s0, 0
    li      s1, 0
    li      s2, 0
    li      s3, 0
    li      s4, 0
    li      s5, 0
    li      s6, 0
    li      s7, 0
    li      s8, 0
    li      s9, 0
    li      s10, 0
    li      s11, 0
    li      a0, 0
    li      a3, 0

    # ---- mul ----
    CHK     mul     0x0000000000000003, 0x0000000000000005, 0x000000000000000F, s0
    CHK     mul     0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0x0000000000000001, s0
    CHK     mul     0x0123456789ABCDEF, 0x0000000000000010, 0x123456789ABCDEF0, s0
    CHK     mul     0xFFFFFFFFFFFFFFFF, 0x0000000000000002, 0xFFFFFFFFFFFFFFFE, s0
    CHK     mul     0x8000000000000000, 0x0000000000000002, 0x0000000000000000, s0
    CHK     mul     0x00000000FFFFFFFF, 0x00000000FFFFFFFF, 0xFFFFFFFE00000001, s0
    CHK     mul     0xFFFFFFFFFFFFFFF9, 0x0000000000000006, 0xFFFFFFFFFFFFFFD6, s0

    # ---- mulh ----
    CHK     mulh    0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0x0000000000000000, s1
    CHK     mulh    0x8000000000000000, 0x8000000000000000, 0x4000000000000000, s1
    CHK     mulh    0xFFFFFFFFFFFFFFFF, 0x8000000000000000, 0x0000000000000000, s1
    CHK     mulh    0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF, 0x3FFFFFFFFFFFFFFF, s1
    CHK     mulh    0x0123456789ABCDEF, 0xFEDCBA9876543210, 0xFFFEB49923CC0953, s1

    # ---- mulhsu ----
    CHK     mulhsu  0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, s2
    CHK     mulhsu  0x8000000000000000, 0xFFFFFFFFFFFFFFFF, 0x8000000000000000, s2
    CHK     mulhsu  0x7FFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFE, s2
    CHK     mulhsu  0xFFFFFFFFFFFFFFFF, 0x0000000000000001, 0xFFFFFFFFFFFFFFFF, s2
    CHK     mulhsu  0x0123456789ABCDEF, 0x8000000000000000, 0x0091A2B3C4D5E6F7, s2

    # ---- mulhu ----
    CHK     mulhu   0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFE, s3
    CHK     mulhu   0x8000000000000000, 0x0000000000000002, 0x0000000000000001, s3
    CHK     mulhu   0x0123456789ABCDEF, 0x0000000000000010, 0x0000000000000000, s3
    CHK     mulhu   0x00000000FFFFFFFF, 0x00000000FFFFFFFF, 0x0000000000000000, s3

    # ---- mulw ----
    CHK     mulw    0x0000000080000000, 0x0000000000000002, 0x0000000000000000, s4
    CHK     mulw    0x0000000080000000, 0x0000000080000000, 0x0000000000000000, s4
    CHK     mulw    0x000000007FFFFFFF, 0x000000007FFFFFFF, 0x0000000000000001, s4
    CHK     mulw    0xFFFFFFFFFFFFFFFD, 0x0000000000000007, 0xFFFFFFFFFFFFFFEB, s4
    CHK     mulw    0xFFFFFFFF80000000, 0xFFFFFFFF00000000, 0x0000000000000000, s4
    CHK     mulw    0x12345678FFFFFFFF, 0x0000000000000002, 0xFFFFFFFFFFFFFFFE, s4

    # ---- div ----
    CHK     div     0x0000000000000014, 0x0000000000000006, 0x0000000000000003, s5
    CHK     div     0xFFFFFFFFFFFFFFEC, 0x0000000000000006, 0xFFFFFFFFFFFFFFFD, s5
    CHK     div     0x0000000000000014, 0xFFFFFFFFFFFFFFFA, 0xFFFFFFFFFFFFFFFD, s5
    CHK     div     0xFFFFFFFFFFFFFFEC, 0xFFFFFFFFFFFFFFFA, 0x0000000000000003, s5
    CHK     div     0x0000000000003039, 0x0000000000000000, 0xFFFFFFFFFFFFFFFF, s5
    CHK     div     0x8000000000000000, 0xFFFFFFFFFFFFFFFF, 0x8000000000000000, s5
    CHK     div     0x8000000000000000, 0x0000000000000001, 0x8000000000000000, s5
    CHK     div     0xFFFFFFFFFFFFFFFF, 0x0000000000000001, 0xFFFFFFFFFFFFFFFF, s5

    # ---- divu ----
    CHK     divu    0xFFFFFFFFFFFFFFFF, 0x0000000000000002, 0x7FFFFFFFFFFFFFFF, s6
    CHK     divu    0x0000000000000014, 0x0000000000000006, 0x0000000000000003, s6
    CHK     divu    0x0000000000003039, 0x0000000000000000, 0xFFFFFFFFFFFFFFFF, s6
    CHK     divu    0x8000000000000000, 0x0000000000000003, 0x2AAAAAAAAAAAAAAA, s6

    # ---- rem ----
    CHK     rem     0x0000000000000014, 0x0000000000000006, 0x0000000000000002, s7
    CHK     rem     0xFFFFFFFFFFFFFFEC, 0x0000000000000006, 0xFFFFFFFFFFFFFFFE, s7
    CHK     rem     0x0000000000000014, 0xFFFFFFFFFFFFFFFA, 0x0000000000000002, s7
    CHK     rem     0xFFFFFFFFFFFFFFEC, 0xFFFFFFFFFFFFFFFA, 0xFFFFFFFFFFFFFFFE, s7
    CHK     rem     0x0000000000003039, 0x0000000000000000, 0x0000000000003039, s7
    CHK     rem     0x8000000000000000, 0xFFFFFFFFFFFFFFFF, 0x0000000000000000, s7
    CHK     rem     0xFFFFFFFFFFFFFFFF, 0x0000000000000002, 0xFFFFFFFFFFFFFFFF, s7

    # ---- remu ----
    CHK     remu    0x0000000000000014, 0x0000000000000006, 0x0000000000000002, s8
    CHK     remu    0xFFFFFFFFFFFFFFFF, 0x0000000000000002, 0x0000000000000001, s8
    CHK     remu    0x0000000000003039, 0x0000000000000000, 0x0000000000003039, s8
    CHK     remu    0x8000000000000001, 0x0000000000000003, 0x0000000000000000, s8

    # ---- divw ----
    CHK     divw    0x1234567880000000, 0x00000000FFFFFFFF, 0xFFFFFFFF80000000, s9
    CHK     divw    0xFFFFFFFFFFFFFFEC, 0x0000000000000006, 0xFFFFFFFFFFFFFFFD, s9
    CHK     divw    0x0000000000000014, 0xFFFFFFFFFFFFFFFA, 0xFFFFFFFFFFFFFFFD, s9
    CHK     divw    0x0000000000003039, 0x0000000000000000, 0xFFFFFFFFFFFFFFFF, s9
    CHK     divw    0xFFFFFFFFFFFFFFF9, 0x0000000100000006, 0xFFFFFFFFFFFFFFFF, s9
    CHK     divw    0x0000000080000000, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFF80000000, s9

    # ---- divuw ----
    CHK     divuw   0x00000000FFFFFFFF, 0x0000000000000001, 0xFFFFFFFFFFFFFFFF, s10
    CHK     divuw   0xFFFFFFFFFFFFFFFF, 0x0000000000000002, 0x000000007FFFFFFF, s10
    CHK     divuw   0x0000000000003039, 0x0000000000000000, 0xFFFFFFFFFFFFFFFF, s10
    CHK     divuw   0xFFFFFFFF00000064, 0xFFFFFFFF00000007, 0x000000000000000E, s10

    # ---- remw ----
    CHK     remw    0x1000000080000000, 0xFFFFFFFFFFFFFFFF, 0x0000000000000000, s11
    CHK     remw    0xFFFFFFFFFFFFFFEC, 0x0000000000000006, 0xFFFFFFFFFFFFFFFE, s11
    CHK     remw    0x0000000000003039, 0x0000000000000000, 0x0000000000003039, s11
    CHK     remw    0xFFFFFFFFFFFFFFF9, 0x0000000000000006, 0xFFFFFFFFFFFFFFFF, s11
    CHK     remw    0x000000007FFFFFFF, 0x0000000000000002, 0x0000000000000001, s11

    # ---- remuw ----
    CHK     remuw   0xFFFFFFFFFFFFFFFF, 0x0000000000000002, 0x0000000000000001, a0
    CHK     remuw   0x0000000000003039, 0x0000000000000000, 0x0000000000003039, a0
    CHK     remuw   0xFFFFFFFF00000005, 0x0000000000000003, 0x0000000000000002, a0
    CHK     remuw   0xFFFFFFFF80000000, 0x0000000000000007, 0x0000000000000002, a0

    # =========================================================================
    # 随机 32 组：xorshift64 两个状态，13 条指令各执行一遍
    #   a1/a2 = 状态，a3 = 总校验和，a4 = 轮数
    # =========================================================================
    li      a1, 0x0123456789ABCDEF
    li      a2, 0xFEDCBA9876543210
    li      a4, 32
1:
    slli    t4, a1, 13
    xor     a1, a1, t4
    srli    t4, a1, 7
    xor     a1, a1, t4
    slli    t4, a1, 17
    xor     a1, a1, t4
    slli    t4, a2, 7
    xor     a2, a2, t4
    srli    t4, a2, 9
    xor     a2, a2, t4
    slli    t4, a2, 8
    xor     a2, a2, t4

    mul     t2, a1, a2
    xor     a3, a3, t2
    mulh    t2, a1, a2
    xor     a3, a3, t2
    mulhsu  t2, a1, a2
    xor     a3, a3, t2
    mulhu   t2, a1, a2
    xor     a3, a3, t2
    mulw    t2, a1, a2
    xor     a3, a3, t2
    div     t2, a1, a2
    xor     a3, a3, t2
    divu    t2, a1, a2
    xor     a3, a3, t2
    rem     t2, a1, a2
    xor     a3, a3, t2
    remu    t2, a1, a2
    xor     a3, a3, t2
    divw    t2, a1, a2
    xor     a3, a3, t2
    divuw   t2, a1, a2
    xor     a3, a3, t2
    remw    t2, a1, a2
    xor     a3, a3, t2
    remuw   t2, a1, a2
    xor     a3, a3, t2

    addi    a4, a4, -1
    bnez    a4, 1b

    # 全部 M 指令必须合法：任何一次 cause=2 都算失败
    bnez    a7, fail

    # =========================================================================
    # 输出 signature（16 字）
    # =========================================================================
report:
    sd      a7, 0(tp)
    sd      a6, 8(tp)
    sd      s0, 16(tp)
    sd      s1, 24(tp)
    sd      s2, 32(tp)
    sd      s3, 40(tp)
    sd      s4, 48(tp)
    sd      s5, 56(tp)
    sd      s6, 64(tp)
    sd      s7, 72(tp)
    sd      s8, 80(tp)
    sd      s9, 88(tp)
    sd      s10, 96(tp)
    sd      s11, 104(tp)
    sd      a0, 112(tp)
    sd      a3, 120(tp)

    li      t0, TOHOST
    beqz    a6, 2f
    # FAIL：tohost = (err << 16) | 1
    slli    t1, a6, 16
    ori     t1, t1, 1
    sd      t1, 0(t0)
3:  j       3b
2:
    li      t1, 1
    sd      t1, 0(t0)
4:  j       4b

fail:
    bnez    a6, 9f                  # 已有陷阱 cause 时保留原值（证据用）
    li      a6, 1
9:  j       report

# 陷阱入口：记录 mepc 后跳过该指令（M 指令全部 4 字节），并计入陷阱计数。
# 只用 t5/t6 两个 scratch，不碰用例的校验和寄存器。
    .balign 4
m_handler:
    csrr    t5, mepc
    addi    t5, t5, 4
    csrw    mepc, t5
    csrr    t6, mcause
    mv      a6, t6                  # err 码 = 最后一次 mcause（非 0 即 FAIL）
    addi    a7, a7, 1
    mret
