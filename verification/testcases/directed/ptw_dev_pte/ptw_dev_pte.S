# =============================================================================
# ptw_dev_pte.S — PTE 页落在 PMA Device（SO=1）段时的走查读（两档自检版）
#
# 压的机制（手册 §6.1.1 / spec/ip/memory_model.md M-V3）
#   SO=1 的区域**不能存页表** ⇒ 走查读 PTE 必须不成功：
#     · B 档（`PTW_PMA_CHECK=1`，`pma_ptw_deny` 生效）⇒ 不碰存储、一拍回 err
#       ⇒ **cause 5**（access fault，`translationException(Load(PageTableEntry))`）；
#     · A 档（`PTW_PMA_CHECK=0`，当前 main）⇒ 走查读走 LSU 的 NC 旁路，段外 PA 在
#       TB 上读到 0 ⇒ `PTE.V=0` ⇒ **cause 13**（page fault）。
#   **两档都算"符合交付口径"**：软件无法读 `PTW_PMA_CHECK`（核内 localparam），所以
#   本用例不钉死某一个值，而是**自检"是哪一档"并记录证据**，同时钉住与档位无关的
#   三条不变量：
#     ① 两笔独立走查的 cause **一致**（不许 5 然后 13 —— 那说明 deny 驻留/半生效）；
#     ② cause **∈ {5, 13}**（不许"根本不 fault"或其它 cause）；
#     ③ 两笔 Device 走查之后，**普通翻译仍成功**（deny/报错不污染后续走查）。
#   这样 B 档翻转（`PTW_PMA_CHECK` 0→1）不需要第二份 ELF / 第二份期望。
#
#   另有**严格 B 档**构建（`build.sh --strict-b` → `ptw_dev_pte_strictb.elf`，
#   源内 `#ifdef STRICT_B`）：只认 cause 5，其它一律 ERR_CAUSE。它**在 A 档按设计
#   会红**，是 B 档落地后的硬判回归（此时不再接受 13 这种"behaviour 合法但口径未开"
#   的形态）。
#
# 布局（M 态先建，全部物理地址）
#   ROOT_PT = 0x8000_4000（DRAM）
#     root[0] = 0x0040_0001  非叶，PPN=0x01000 → PA 0x0100_0000（**段外 ⇒ Device**）
#     root[1] = 0x0050_0001  非叶 → L1_DRAM = 0x8000_5000（DRAM，正常页表）
#     root[2] = 0x2000_00cf  1 GiB 恒等叶（供 S 态代码/数据）
#   L1_DRAM[0] = 0x2000_00c7 4KB 叶 → PA 0x8000_3000（V|R|W|A|D），预置 MAGIC
#   T1  S 态 ld 0x1000        ⇒ 一级 PTE 读 PA 0x0100_0000（Device）
#   T2  S 态 ld 0x2000_0000   ⇒ 一级 PTE 读 PA 0x0100_0800（Device）
#   T3  S 态 ld 0x4000_0000   ⇒ 经 L1_DRAM 正常翻译 → PA 0x8000_3000 == MAGIC
#   PMP entry1 = TOR [0, 0xFFFF_FFFC) RWX —— **必须放行**，否则 PTE 读先被
#     `pmp_ptw_deny` 拒成 5，就测不到 PMA 口径（与 m3_fault 的 e1 同口径）
#   medeleg = 0（全部落 M，直接读 mcause）
#
# 签名（w = 32 bit 字，小端；`sd` 一次写两个字）
#   w0/w1 = T1 mcause      w2/w3 = T2 mcause
#   w4/w5 = T3 读回值      w6/w7 = 第 3 笔及以后 trap 的 mcause（期望 0）
#   退出：tohost = 1 ⇒ PASS；tohost = (1<<16)|ERR ⇒ FAIL（ERR_* 见下）
#
# @spec-ref spec/ip/memory_model.md M-V3（SO=1 区域页表遍历必须不成功）
# @spec-ref RISC-V Privileged Spec（translationException：PTE 读 access fault）
# @spec-ref spec/design/microarch/memory.md §5.1 §15（PTW 只读 probe / id 空间）
# =============================================================================

    .section .text
    .globl _start

    .equ ROOT_PT,   0x80004000
    .equ L1_DRAM,   0x80005000
    .equ L0_DRAM,   0x80006000
    .equ DATA_PA,   0x80003000
    .equ DEV_PT,    0x01000000          # sysmap 无覆盖 ⇒ 默认 Device(so=1)
    .equ VA_DEV1,   0x00001000          # VPN[2]=VPN[1]=0 ⇒ PTE @ 0x0100_0000
    .equ VA_DEV2,   0x20000000          # VPN[2]=0、VPN[1]=256 ⇒ PTE @ 0x0100_0800
    .equ VA_OK,     0x40000000          # VPN[2]=1 ⇒ root[1] → L1_DRAM[0] → DATA_PA
    .equ SIG,       0x80002000
    .equ TOHOST,    0x80001000

    .equ ERR_PAIR,  1                   # 两笔 cause 不一致
    .equ ERR_CAUSE, 2                   # cause 不在 {5,13}
    .equ ERR_DATA,  3                   # T3 正常翻译失败（读回值不对）
    .equ ERR_EXTRA, 4                   # 出现了第 3 笔 trap（不该有）

_start:
    li      tp, SIG

    la      t0, m_handler
    csrw    mtvec, t0
    csrw    medeleg, zero

    # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC) RWX（S 态取指/访存/PTE 走查全放行）----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00                    # entry0=OFF，entry1=TOR|RWX
    csrw    pmpcfg0, t0

    # ---- 根页表 ----
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf   # root[2]：1 GiB 恒等叶（代码/数据）
    sd      t0, 16(s0)
    li      t0, (0x1000 << 10) | 0x01    # root[0]：非叶 → PA 0x0100_0000（Device）
    sd      t0, 0(s0)
    li      t0, (0x80005 << 10) | 0x01   # root[1]：非叶 → L1_DRAM（DRAM）
    sd      t0, 8(s0)

    # ---- 二级/一级（DRAM）页表：root[1] → L1 → L0 → 4KB 叶（三级走查）--------
    #   注意：**叶必须落在最后一级**（level 0）才是 4 KiB 页；把叶写在 level 1
    #   就是 2 MiB 页，`r_misaligned` 会因 PPN[8:0]!=0 报 page fault 13
    #   （本用例第一版就这么错过：T3 也被判 13）。
    li      s1, L1_DRAM
    li      t0, (0x80006 << 10) | 0x01    # L1[0]：非叶 → L0_DRAM
    sd      t0, 0(s1)
    li      s1, L0_DRAM
    li      t0, (0x80003 << 10) | 0xc7    # L0[0]：4KB 叶 → DATA_PA（V|R|W|A|D）
    sd      t0, 0(s1)

    # ---- DATA_PA 预置 MAGIC（M 态 Bare 写）----
    li      s2, DATA_PA
    li      t0, 0xfeedface
    slli    t0, t0, 32
    li      t1, 0xdeadbeef
    or      t0, t0, t1
    sd      t0, 0(s2)

    # ---- satp = Sv39 | ROOT_PT ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma zero, zero

    # ---- 进 S：mepc=s_entry，MPP=S，MPIE=1 ----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                  # 清 MPP=00
    li      t0, 0x800
    csrs    mstatus, t0                  # MPP=S
    li      t0, 0x80
    csrs    mstatus, t0                  # MPIE=1
    mret
    j       .                            # 顺序投机落点（错路径）：自环

# =============================================================================
# S 态：两笔 Device 走查 + 一笔正常翻译
# =============================================================================
    .balign 64
s_entry:
    li      s3, 0                        # trap 计数
    li      s4, 0                        # T1 cause
    li      s5, 0                        # T2 cause
    li      s6, 0                        # 第 3 笔及以后 trap 的 cause

    li      t2, VA_DEV1
    ld      a0, 0(t2)                    # T1：Device 段一级 PTE
    sd      s4, 0(tp)                    # w0/w1

    li      t0, VA_DEV2
    ld      a0, 0(t0)                    # T2：另一笔独立走查（不同 PTE 地址）
    sd      s5, 8(tp)                    # w2/w3

    li      t0, VA_OK
    ld      a1, 0(t0)                    # T3：普通翻译必须仍成功
    sd      a1, 16(tp)                   # w4/w5

    # ---- 自检 ----
#ifdef STRICT_B
    # 严格 B 档（`build.sh --strict-b` 生成 `ptw_dev_pte_strictb.elf`）：
    #   A 档（PTW_PMA_CHECK=0）会以 ERR_CAUSE 红——这是**设计如此**，该 ELF 只在
    #   B 档（`PTW_PMA_CHECK=1` + `pma_ptw_deny`）落地后当硬判回归用。
    li      t0, 5
    bne     s4, t0, err_cause            # 必须恰为 5（access fault）
#else
    li      t0, 5
    beq     s4, t0, 1f
    li      t0, 13
    bne     s4, t0, err_cause            # 既不是 5 也不是 13
1:  bne     s4, s5, err_pair             # 两笔必须同档
#endif
    li      t0, 0
    bne     s6, t0, err_extra            # 不许有第 3 笔 trap

    li      t0, 0xfeedface
    slli    t0, t0, 32
    li      t1, 0xdeadbeef
    or      t0, t0, t1
    bne     a1, t0, err_data             # MAGIC 读回

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
2:  j       2b

# ---- 失败出口 ----
err_pair:
    li      a0, ERR_PAIR
    j       err_exit
err_cause:
    li      a0, ERR_CAUSE
    j       err_exit
err_data:
    li      a0, ERR_DATA
    j       err_exit
err_extra:
    li      a0, ERR_EXTRA
err_exit:
    sd      s6, 24(tp)                   # w6/w7 = 第 3 笔及以后 trap 的 cause
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
3:  j       3b

# =============================================================================
# M 态陷阱入口：按 trap 序号把 mcause 落到 s4（第 1 笔）/ s5（第 2 笔）/
#   s6（第 3 笔及以后），mepc += 4 后回到 S
# =============================================================================
    .balign 64
m_handler:
    csrr    t0, mcause
    csrr    t1, mepc
    addi    t1, t1, 4
    csrw    mepc, t1
    addi    s3, s3, 1
    li      t2, 1
    beq     s3, t2, h_first
    li      t2, 2
    beq     s3, t2, h_second
    mv      s6, t0
    mret
h_first:
    mv      s4, t0
    mret
h_second:
    mv      s5, t0
    mret
    j       .                            # 顺序投机落点（错路径）：自环
