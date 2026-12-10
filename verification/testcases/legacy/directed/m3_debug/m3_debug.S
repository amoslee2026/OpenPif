#=============================================================================
# m3_debug.S —— 调试 CSR（dcsr/dpc/dscratch0-1）的**访问权限**与 ebreak 异常口径
#
# 2026-11-26 重写（对齐 as-built 设计口径；不改 RTL）：
#   旧版断言「dcsr/dpc/dscratch0-1 在 M 态可读写」，实测 18 次访问全部 cause 2
#   （tohost=0x10012 = 失败时 s0=18 个陷阱）。设计口径是这四笔**只在 Debug
#   Mode 可访问**，非调试模式一律非法：
#     rtl/csr/openpif_dbg_csr.sv 头注「这四笔**只在 Debug Mode 可访问**（Debug
#     0.13.2 §4.1）；非调试模式访问一律非法（ILL_PRIV，不静默读 0）」；
#     rtl/csr/openpif_csr.sv:433-436（u_dbg_hit 优先，illegal_c = u_dbg_illegal）。
#   ⇒ 因此本用例改成断言**该口径的负例**（M 态访问必须 cause 2），而不是
#     在 core 级 harness 里假装进了 Debug Mode（core harness 没有 DM，也不该有）。
#
# 新判据（全部可失败）：
#   1) M 态读/写 0x7B0..0x7B3 共 8 条指令，每条都必须 cause 2，且
#      mtval == 该指令的 32 位编码（ILL_PRIV 口径；
#      rtl/exec/openpif_ex_sys.sv:358-361 `exc_tval_o = VA_W'(inst_i)`）。
#      handler 用 lw 从 mepc 取指令字逐条比对 ⇒ 断言的是「同一条指令」不变量，
#      不是放宽成「只要 trap 就行」。
#   2) ebreak（dcsr.ebreakm 复位 0 ⇒ 走异常入口而不是调试入口）：
#        mcause = 3（breakpoint）、mepc = ebreak 自身地址、mtval = ebreak 的 PC。
#      priv spec v1.10 §3.1.16 允许 breakpoint 的 mtval 为 0 或「断点地址」；
#      as-built 取后者（rtl/exec/openpif_ex_sys.sv:366-369 `exc_tval_o = pc_i`），
#      故断言 == PC（旧版断言 ==0，是另一种许可值，与 as-built 不符）。
#   3) 陷阱计数 = 9（8 次 CSR 负例 + 1 次 ebreak），任何口径漂移都会让
#      w0..w5 与计数器对不上。
#
# signature（8×64 bit @0x8000_2000）：
#   w0 = CSR 负例陷阱数（8）
#   w1 = ebreak 的 mcause（3）
#   w2 = ebreak 的 mtval（= ebreak PC）
#   w3 = ebreak 的 mepc（= ebreak PC，与 w2 相同）
#   w4 = 总陷阱数（9）
#   w5 = 断言失败标记（0 = 全部通过；handler 发现任何不符就置 1）
#
# 内存映射：0x8000_0000 程序；0x8000_2000 signature；0x8000_1000 tohost
#
# 退出协议：tohost = 1 → PASS；tohost = (0x10000|trap 数) → FAIL。
#
# @spec-ref RISC-V Privileged Spec v1.10 §3.1.16（breakpoint：mtval 可选 0 或断点地址）
# @spec-ref RISC-V External Debug Support v0.13.2 §4.1（dcsr/dpc/dscratch 仅 Debug Mode 可访问）
# @spec-ref rtl/csr/openpif_dbg_csr.sv（头注：四笔仅 Debug Mode 可访问）
# @spec-ref rtl/exec/openpif_ex_sys.sv:358-369（mtval = inst / mtval = pc）
# @spec-ref spec/design/mas_dm.md §2/§4.2/§4.4
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0                   # direct
    li      s0, 0                       # trap 计数
    li      s4, 0                       # 断言失败标记

    # ---------------------------------------------------------------------
    # 1) Debug Mode 专属 CSR：M 态**读** → 4 次 cause 2
    # ---------------------------------------------------------------------
    csrr    t1, 0x7b0                   # dcsr
    csrr    t1, 0x7b1                   # dpc
    csrr    t1, 0x7b2                   # dscratch0
    csrr    t1, 0x7b3                   # dscratch1
    li      t0, 4
    bne     s0, t0, .Lfail
    bnez    s4, .Lfail

    # ---------------------------------------------------------------------
    # 2) M 态**写** → 4 次 cause 2（写也不许被静默吞掉）
    # ---------------------------------------------------------------------
    csrw    0x7b0, zero
    csrw    0x7b1, zero
    csrw    0x7b2, zero
    csrw    0x7b3, zero
    li      t0, 8
    bne     s0, t0, .Lfail
    bnez    s4, .Lfail
    sd      s0, 0(tp)                   # w0 = 8

    # ---------------------------------------------------------------------
    # 3) ebreak：dcsr.ebreakm 复位 0 ⇒ 走 breakpoint 异常（cause 3），
    #    不是调试入口；mtval = 断点 PC（spec 允许的两种取值之一，见头注）。
    # ---------------------------------------------------------------------
.Lbrk:
    ebreak
    li      t0, 3
    bne     s1, t0, .Lfail              # mcause == 3
    bne     s2, s3, .Lfail              # mtval == mepc（= ebreak PC）
    li      t0, 9
    bne     s0, t0, .Lfail              # 总陷阱数 9
    bnez    s4, .Lfail

    sd      s1, 8(tp)                   # w1 = 3
    sd      s2, 16(tp)                  # w2 = mtval
    sd      s3, 24(tp)                  # w3 = mepc
    sd      s0, 32(tp)                  # w4 = 9
    sd      s4, 40(tp)                  # w5 = 0

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
9:  j       9b

.Lfail:
    sd      s4, 40(tp)                  # w5 = 1（断言失败）
    li      t0, TOHOST
    li      t1, 0x10000
    or      t1, t1, s0
    sd      t1, 0(t0)
8:  j       8b

# ---------------------------------------------------------------------------
# M 态 trap handler
#   - cause 2（非法指令，含「非 Debug Mode 访问调试 CSR」）：
#       mtval 必须等于 mepc 处的 32 位指令编码（零扩展）；不符 → s4 = 1
#   - cause 3（breakpoint）：mtval 必须等于 mepc；不符 → s4 = 1
#   - 其它 cause：s4 = 1（本用例不该出现）
#   三种情况都跳过故障指令（mepc+4）后 mret，便于继续断言。
#   clobber：t3/t4/t5/t6；s1/s2/s3 是给用例体读的现场。
# ---------------------------------------------------------------------------
    .balign 4
m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    csrr    s3, mepc
    addi    s0, s0, 1
    lw      t3, 0(s3)                   # 故障指令字（代码页在 M 态可读）
    slli    t3, t3, 32
    srli    t3, t3, 32                  # 零扩展成 64 bit
    li      t4, 2
    beq     s1, t4, .Hcsr
    li      t4, 3
    beq     s1, t4, .Hbrk
    li      s4, 1                       # 其它 cause：本用例不该出现
    j       .Hnext
.Hcsr:
    beq     s2, t3, .Hnext              # 非法指令：mtval == 指令编码
    li      s4, 1
    j       .Hnext
.Hbrk:
    beq     s2, s3, .Hnext              # breakpoint：mtval == 断点 PC
    li      s4, 1
.Hnext:
    addi    t0, s3, 4
    csrw    mepc, t0
    mret
