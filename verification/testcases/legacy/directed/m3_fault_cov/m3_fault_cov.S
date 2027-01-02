#=============================================================================
# m3_fault_cov.S —— LSU 非对齐拆分路径上的「翻译/权限失败」前置拦截
#
# 目的：rtl/core/openpif_lsu_m3.sv 的 SPL_TLB0 状态（非对齐拆分的第 0 页翻译）
#   里有一条「dtlb_resp_exc → access fault」分支（:456/:457）。既有用例里，
#   PMP 拒绝只发生在**对齐**访问上（走主 FSM 的 LS_TLB，已覆盖），没有一条
#   用例把「非对齐拆分 + PMP 拒绝」组合起来，因此这两行一直是未覆盖。
#
# 覆盖点：
#   :456  spl_cause_q <= dtlb_resp_cause   （拆分第 0 片的翻译失败）
#   :457  spl_st      <= SPL_ERR           （不产生任何部分写/部分读）
#
# 判据：
#   ① 对齐 ld 命中 PMP 拒绝窗口 → mcause=5（stval = 起始 VA）——对照组；
#   ② 拆分关闭（mxstatus.MM=0）时非对齐 lh → mcause=4（A-99 口径）；
#   ③ 拆分开启（mxstatus.MM=1）后同一非对齐地址 → 第 0 片翻译被 PMP 拒绝
#      → mcause=5，**两片都不产生存储器访问**。
#
# 注：PMA SO（Device）段的数据访问在 A-150 之后走「强序旁路」（读 0/写忽略、
#   不再 fault），因此本用例不使用设备段地址，只用 PMP 拒绝窗口。
#
# @spec-ref spec/design/assumptions.md A-99（非对齐拆分）/ A-146（PMP NAPOT）
# @spec-ref spec/ip/memory_model.md §4.3（PMP 匹配与权限）
#=============================================================================

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ MX_MM,     0x8000            # mxstatus.MM（bit15）
    .equ DENY_BASE, 0x80003000        # PMP entry0：NAPOT 4 KiB，权限全关
    .equ PMPADDR1,  0x20000DFF        # (0x8000_3000>>2) | (4KiB/8 - 1)
    .equ PMPCFG0,   0x0098            # entry0 = L:1 + A:NAPOT + R/W/X 全 0（L=1 才对 M 态生效）

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0
    li      s0, 0                    # trap 计数
    li      s1, 0                    # 最近 mcause
    li      s2, 0                    # 最近 mtval

    # ---------------- 0) PMP entry0：4 KiB NAPOT，无 R/W/X ----------------
    li      t0, PMPADDR1
    csrw    pmpaddr0, t0
    li      t0, PMPCFG0
    csrw    pmpcfg0, t0
    csrr    t1, pmpcfg0
    sd      t1, 72(tp)               # w9 = 0x98

    li      s4, DENY_BASE

    # ---------------- 1) 对齐 ld → PMP 拒绝（对照组，mcause=5）------------
    ld      t1, 0(s4)
    sd      s1, 8(tp)                # w1 = 5
    sd      s2, 16(tp)               # w2 = 0x8000_3000

    # ---------------- 2) 拆分关闭：非对齐 lh → mcause=4 -------------------
    lh      t1, 1(s4)
    sd      s1, 24(tp)               # w3 = 4
    sd      s2, 32(tp)               # w4 = 0x8000_3001

    # ---------------- 3) 打开硬件非对齐拆分（mxstatus.MM=1） --------------
    li      t0, MX_MM
    csrs    0x7c0, t0
    csrr    t2, 0x7c0
    sd      t2, 40(tp)               # w5 = mxstatus 读回（bit15 = 1）

    # ---------------- 4) 非对齐 lh @PMP 拒绝窗口 → 拆分第 0 片失败 -------
    lh      t1, 1(s4)
    sd      s1, 48(tp)               # w6 = 5
    sd      s2, 56(tp)               # w7 = 0x8000_3001

    # ---------------- 5) 收尾 ---------------------------------------------
    sd      s0, 0(tp)                # w0 = 3
    sd      s1, 64(tp)               # w8 = 最近 mcause

    li      t0, 3
    bne     s0, t0, .Lfail

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

.Lfail:
    li      t0, TOHOST
    li      t1, 0x10000
    or      t1, t1, s0
    sd      t1, 0(t0)
2:  j       2b

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场、跳过 4 字节故障指令、计数后返回
# ---------------------------------------------------------------------------
m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    csrr    s3, mepc
    addi    s0, s0, 1
    addi    t0, s3, 4
    csrw    mepc, t0
    mret
