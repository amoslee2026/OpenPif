# =============================================================================
# m3_fcsr_rm.S —— 浮点保留舍入模式的例外归属用例（W-CORE-1 的最小复现）
#
# 状态：directed（2026-11-13 RTL 已修，本用例由本地全量回归脚本枚举）。
#
# 复现历史：修复前本用例整机挂死（`RESULT ... FAIL 200000` + signature MISMATCH，
# 从未退休到 tohost）；修复后 `RESULT ... PASS 1047` + signature MATCH（w0=w1=2）。
# 命令（从仓根）：
#   bash verification/testcases/directed/m3_fcsr_rm/build.sh
#   bash <本地仿真脚本> --case m3_fcsr_rm
#   bash <本地 lockstep 脚本> m3_fcsr_rm
#
# 只保留一条机制路径：**保留的舍入模式 → 依赖 rm 的浮点指令 → illegal(2)**。
#   ① 指令内 rm=101（fadd.s 编码 .word 0x0020d053）
#   ② fcsr.frm=101 + 指令 rm=111(DYN)（.word 0x0020f053）
# 两条都由 openpif_fpu 前端回送 exc（`p.exc`，见 rtl/fpu/openpif_fpu.sv:199），
# 在 core 里走 `ex_fp_exc` 分支。不变量：exc 属于**当前 EX 那条 uop**，离开 EX
# 必清（rtl/core/openpif_core.sv 的 `ex_advance || front_flush` 分支）。
#
# 断言：两次陷阱的 mcause 都必须是 2；签名 w0 = 陷阱次数 2、w1 = 最后一次 cause。
#
# @spec-ref RISC-V Unprivileged ISA §11.2（frm 保留编码 = 非法指令）
# @spec-ref spec/ip/isa.md（FP 指令舍入模式）、spec/ip/exceptions.md §1.3
# @spec-ref spec/design/mas_backend.md §3.5.1 / AC-FP-10（例外归属不变量）
# @spec-ref 设计计划文档 coverage_waivers（未随仓分发） §3.3 W-CORE-1（已修）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

_start:
    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0
    li      s11, 0

    li      t0, 0x2000                # mstatus.FS = 01（否则先命中 ex_fp_ill）
    csrs    mstatus, t0

    .word   0x0020d053                # fadd.s f0,f1,f2, rm=101（保留）
    li      t0, 2
    bne     s7, t0, err

    li      t0, 0xa0                  # fcsr.frm = 101（保留）
    csrw    fcsr, t0
    .word   0x0020f053                # fadd.s f0,f1,f2, rm=111(DYN) → frm=101
    li      t0, 2
    bne     s7, t0, err
    csrw    fcsr, zero

    sd      s11, 0(tp)                # w0 = 2（陷阱次数）
    sd      s7, 8(tp)                 # w1 = 2（最后一次 cause）

    # ---- PASS ----
    li      t0, TOHOST
    sd      zero, 8(t0)
    ld      t2, 0(t0)
    li      t3, 32
8:  addi    t3, t3, -1
    bnez    t3, 8b
    li      t1, 1
    sd      t1, 0(t0)
5:  j       5b

    .balign 4
err:
    li      a0, 1
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
6:  j       6b

# 陷阱入口：记录 cause/tval，跳过出错指令后返回
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    mv      s7, t5
    mv      s6, t4
    addi    s11, s11, 1
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
