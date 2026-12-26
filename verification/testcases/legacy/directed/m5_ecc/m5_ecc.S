#=============================================================================
# m5_ecc.S —— L1 校验错误的「注入 → 记录 → 中断 16 → 处理」全链用例（G-7 / B-03）
#
# 目标（R3S1 §7.7.1–§7.7.3、§19.4.1.9、§19.4.3.4）：
#   A. L1 D-Cache 2 bit 错误（RAMID=3 = D-DATA，经 MEICR 注入）：
#      * `l1d_err_vld/_fatal` 落 MCER（ERR_VLD/ERR_FATAL/ECC_ERR/RAMID=3）并拉
#        MCIP（mip[16]）；
#      * `mie.MCIE`+`mstatus.MIE` 后进 cause 16 中断；handler 写 0 清 MCER →
#        MCIP 回落 → mret 后状态全清。
#      * 注入口径（CmoSem，`openpif_l1d.sv`）：注入只改 `l1d_err_*` 三件套，
#        **不**改 `resp_err`/返回数据 ⇒ 本用例期望**不**出现 access fault。
#      * 注入一次（one-shot）：INJ_EN 保持期间只报一次，handler 清 MEICR 前
#        不会重复进中断。
#   B. L1 I-Cache 奇偶错（RAMID=1 = I-DATA，经 MEICR 注入）：
#      记录 MCER.ERR_VLD（+ECC_ERR/RAMID=1），**不**产生 ERR_FATAL / MCIP / 陷阱
#      （手册：L1I 只检测 1 bit，不报中断），写 0 可清。
#
# 前置（RTL 侧）：
#   - `openpif_core` 内例化 `openpif_ecc_report`（wiring_req/ecc_report_core.md），
#     且 `openpif_csr` 把 `i_irq_mcip` 接进 `mip[16]`；
#   - `openpif_l1d` 接 `l1d_inj_*`（已落）、`openpif_l1i` 接 `l1i_inj_*`（已加端口）。
#   缺任一条，本用例在对应断言处 FAIL（不静默跳过）。L2 ECC（MCER2）属
#   ClusterC1 的 `wiring_req/l2_ecc.md`（排期 S7），本用例不断言它。
#
# 判据（任一不成立 → tohost = (1<<16)|code）：
#   sig[0x00] 注入前 MCER（=0）
#   sig[0x08] 注入前 mip（=0）
#   sig[0x10] 致命错误后、开中断前的 mip（=0x1_0000，MCIP）
#   sig[0x18] MCER.RAMID[2:0]（=3，D-DATA）
#   sig[0x20] MCER.{ERR_VLD,ERR_FATAL}（=3）
#   sig[0x28] MCER.ECC_ERR（=1）
#   sig[0x30] 同步异常陷阱数（=0：注入不改数据通路）
#   sig[0x38] 中断的 mcause（=0x8000_0000_0010，MCI/16）
#   sig[0x40] handler 内 mip（=0x1_0000）
#   sig[0x48] handler 清 MCER 后的 mip（=0）
#   sig[0x50] mret 后 MCER（=0）
#   sig[0x58] mret 后 MEICR（=0）
#   sig[0x60] 陷阱总数（=1，只有 MCI）
#   sig[0x68] L1I 注错后 MCER.{ERR_VLD,ERR_FATAL}（=2 → VLD=1,FATAL=0）
#   sig[0x70] L1I 注错后 MCER.RAMID[2:0]（=1，I-DATA）
#   sig[0x78] L1I 注错后 mip（=0，不产生中断）
#
# 存储器映射：程序 0x8000_0000 / signature 0x80002000（NC 观测窗口）/
#            tohost 0x80001000；被测数据区 0x8000_4000（可缓存）。
#
# @spec-ref spec/ip/ecc.md §2 §3 §4 §5 §6.1
# @spec-ref plan/wiring_req/ecc_report_core.md
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ DATA_AREA, 0x80004000

    .equ CSR_MSTATUS, 0x300
    .equ CSR_MIE,     0x304
    .equ CSR_MTVEC,   0x305
    .equ CSR_MEPC,    0x341
    .equ CSR_MCAUSE,  0x342
    .equ CSR_MIP,     0x344
    .equ CSR_MCER,    0x7C8
    .equ CSR_MEICR,   0x7D6
    .equ CSR_MSBEPA,  0x7FB

    .equ MIE_MCIE,    0x10000          # mie bit16
    .equ MSTATUS_MIE, 0x8

    .equ MEICR_DBE_DDATA, 0x60000003   # RAMID=3, FATAL_INJ=1, INJ_EN=1
    .equ MEICR_SBE_IDATA, 0x20000001   # RAMID=1, FATAL_INJ=0, INJ_EN=1

_start:
    li      tp, SIG_BASE               # 0x80002000（auipc 立即数溢出，用 li）
    li      s1, DATA_AREA
    li      s5, 0                      # 陷阱计数
    li      s6, 0                      # 同步异常计数
    li      s3, 0                      # trap_done 标志

    # ---- mtvec：直连模式 ----
    la      t0, m_handler
    csrw    CSR_MTVEC, t0

    # ---- 清所有 ECC 状态（复位值之外再兜一层）----
    csrw    CSR_MEICR, zero
    csrw    CSR_MCER,  zero

    csrr    t1, CSR_MCER
    sd      t1, 0x00(tp)               # sig[0x00] = 0
    csrr    t1, CSR_MIP
    sd      t1, 0x08(tp)               # sig[0x08] = 0

    # =========================================================================
    # A. L1 D-Cache 2 bit 错误 → MCIP → 中断 16
    # =========================================================================
    li      t0, MEICR_DBE_DDATA
    csrw    CSR_MEICR, t0              # 点注错：下一次命中读报 2 bit 错

    li      t0, 0x1122334455667788
    sd      t0, 0(s1)                  # 写分配：miss → 回填（写路径不读阵列）
    ld      a1, 0(s1)                  # 读阵列（若已分配则本笔即触发注错）
    ld      a1, 0(s1)                  # 命中：触发注错（一次性）

    # ---- 检查状态（此时 MIE 仍关，中断 pending）----
    csrr    t1, CSR_MIP
    sd      t1, 0x10(tp)               # sig[0x10] = 0x1_0000（MCIP）
    li      t2, MIE_MCIE
    and     t3, t1, t2
    beqz    t3, fail_a1

    csrr    t2, CSR_MCER
    srli    t3, t2, 21
    andi    t3, t3, 7
    sd      t3, 0x18(tp)               # sig[0x18] = 3（D-DATA）
    li      t4, 3
    bne     t3, t4, fail_a2

    srli    t3, t2, 30
    andi    t3, t3, 3
    sd      t3, 0x20(tp)               # sig[0x20] = 3（VLD|FATAL）
    bne     t3, t4, fail_a3

    srli    t3, t2, 62
    andi    t3, t3, 1
    sd      t3, 0x28(tp)               # sig[0x28] = 1（ECC_ERR）
    beqz    t3, fail_a4

    # ---- 打开 MCIE + MIE：pending 的 MCIP 进 handler ----
    li      t0, MIE_MCIE
    csrs    CSR_MIE, t0
    li      t0, MSTATUS_MIE
    csrs    CSR_MSTATUS, t0

    li      t4, 20000
a_wait:
    bnez    s3, a_ok
    addi    t4, t4, -1
    bnez    t4, a_wait
    j       fail_a5                     # 中断没进来
a_ok:
    li      s3, 0

    csrr    t1, CSR_MCER
    sd      t1, 0x50(tp)               # sig[0x50] = 0（handler 已清）
    bnez    t1, fail_a6

    csrr    t1, CSR_MEICR
    sd      t1, 0x58(tp)               # sig[0x58] = 0（handler 已关注入）
    bnez    t1, fail_a7

    sd      s6, 0x30(tp)               # sig[0x30] = 0（无同步异常）
    bnez    s6, fail_a8

    sd      s5, 0x60(tp)               # sig[0x60] = 1
    li      t4, 1
    bne     s5, t4, fail_a9

    # =========================================================================
    # B. L1 I-Cache 奇偶错：记录但不中断
    # =========================================================================
    csrw    CSR_MCER, zero
    li      t0, MEICR_SBE_IDATA
    csrw    CSR_MEICR, t0              # RAMID=1，1 bit 注入

    # 触发若干条取指：下一次命中该行的取指报 parity 错并重取（注错一次性）
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

    csrw    CSR_MEICR, zero            # 关注入
    csrr    t1, CSR_MCER
    srli    t3, t1, 30
    andi    t3, t3, 3
    sd      t3, 0x68(tp)               # sig[0x68] = 2 = {VLD=1,FATAL=0}
    li      t4, 2
    bne     t3, t4, fail_b1

    srli    t3, t1, 21
    andi    t3, t3, 7
    sd      t3, 0x70(tp)               # sig[0x70] = 1（I-DATA）
    li      t4, 1
    bne     t3, t4, fail_b2

    csrr    t1, CSR_MIP
    sd      t1, 0x78(tp)               # sig[0x78] = 0（L1I 不产生中断）
    li      t2, MIE_MCIE
    and     t3, t1, t2
    bnez    t3, fail_b3

    csrw    CSR_MCER, zero             # 收尾
    csrr    t1, CSR_MCER
    bnez    t1, fail_b4

    bnez    s6, fail_b5                # 本段也不应出现异常
    li      t4, 1
    bne     s5, t4, fail_b6            # 全程只应有一次陷阱

pass:
    # 本用例反复写 MCER(0x7C8) 做 ECC 状态清零；0x7C8 在本核同时是 sysmap **段 0**
    # （tohost 4 KB Device 窗口，I-248）。清零后 tohost 页落回 DRAM 段（cacheable）
    # ⇒ 退出写会被 L1D 吞掉，harness 只能靠 AXI 看 tohost。写回段 0 复位值。
    li      t0, 0x40000809d
    csrw    CSR_MCER, t0
    sfence.vma zero, zero           # 段 0 刚改过：清掉按旧属性填的 DTLB 项
    fence   iorw, iorw
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# =============================================================================
# M 态陷阱入口（mtvec 直连）
#   中断 cause 16（MCI）：
#       记 mcause/mip/MCER → 关 MEICR → 写 0 清 MCER → 判 MCIP 回落 →
#       trap_done=1 → mret
#   同步异常：计数后 fail（注入口径下不应出现）
# =============================================================================
    .align 2
m_handler:
    addi    s5, s5, 1
    li      t4, 3
    bge     s5, t4, fail_nest

    csrr    t1, CSR_MCAUSE
    blt     t1, zero, m_intr           # bit63 = 1 → 中断

    # ---- 同步异常：记数并记录，按 fail 处理 ----
    addi    s6, s6, 1
    sd      t1, 0x30(tp)
    csrr    t0, CSR_MEPC
    addi    t0, t0, 4                  # 跳过出错指令，让主流程继续跑
    csrw    CSR_MEPC, t0
    mret

m_intr:
    li      t3, 0x8000000000000010
    bne     t1, t3, fail_h2
    sd      t1, 0x38(tp)               # sig[0x38] = 0x8000_0000_0010
    csrr    t2, CSR_MIP
    sd      t2, 0x40(tp)               # sig[0x40] = 0x1_0000

    csrr    t1, CSR_MCER
    srli    t1, t1, 30
    andi    t1, t1, 3
    li      t3, 3
    bne     t1, t3, fail_h3

    csrw    CSR_MEICR, zero            # 先关注入，避免清完 MCER 又重报
    csrw    CSR_MCER, zero             # 写 0 清 ERR_VLD/ERR_FATAL/FIX_CNT

    csrr    t1, CSR_MIP
    sd      t1, 0x48(tp)               # sig[0x48] = 0（MCIP 已回落）
    li      t3, MIE_MCIE
    and     t2, t1, t3
    bnez    t2, fail_h4

    li      s3, 1                      # trap_done
    mret

# =============================================================================
# 失败出口
# =============================================================================
fail_a1:  li t1, 1
          j  fail
fail_a2:  li t1, 2
          j  fail
fail_a3:  li t1, 3
          j  fail
fail_a4:  li t1, 4
          j  fail
fail_a5:  li t1, 5
          j  fail
fail_a6:  li t1, 6
          j  fail
fail_a7:  li t1, 7
          j  fail
fail_a8:  li t1, 8
          j  fail
fail_a9:  li t1, 9
          j  fail
fail_b1:  li t1, 10
          j  fail
fail_b2:  li t1, 11
          j  fail
fail_b3:  li t1, 12
          j  fail
fail_b4:  li t1, 13
          j  fail
fail_b5:  li t1, 14
          j  fail
fail_b6:  li t1, 15
          j  fail
fail_nest: li t1, 16
          j  fail
fail_h2:  li t1, 17
          j  fail
fail_h3:  li t1, 18
          j  fail
fail_h4:  li t1, 19
          j  fail

fail:
    slli    t1, t1, 16
    ori     t1, t1, 1
    # 本用例反复写 MCER(0x7C8) 做 ECC 状态清零；0x7C8 在本核同时是 sysmap **段 0**
    # （tohost 4 KB Device 窗口，I-248）。清零后 tohost 页落回 DRAM 段（cacheable）
    # ⇒ 退出写会被 L1D 吞掉，harness 只能靠 AXI 看 tohost。写回段 0 复位值。
    li      t0, 0x40000809d
    csrw    CSR_MCER, t0
    sfence.vma zero, zero           # 段 0 刚改过：清掉按旧属性填的 DTLB 项
    fence   iorw, iorw
    li      t0, TOHOST
    sd      t1, 0(t0)
2:  j       2b
