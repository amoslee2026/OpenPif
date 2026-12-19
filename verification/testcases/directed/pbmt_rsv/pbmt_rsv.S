# =============================================================================
# pbmt_rsv.S — `menvcfg.PBMTE=0` 时叶子 PTE `PBMT≠0` 的保留位口径（X-01）
#
# 判定口径（Priv spec Svpbmt + spec/design/assumptions.md A-47 / X-01）
#   `PBMTE=0` 时 PTE 的 `PBMT[62:61]` 是**保留字段**，非零即保留编码 ⇒ page fault
#   （cause 按访问类型：取指 12 / load 13 / store 15）。
#   例外：T-Head 遗留内存类型编码把 bit60 与 bit61/62/63 一起用，与 Svpbmt 同位，
#   必须豁免（`_PAGE_NOCACHE_THEAD=(1<<61)|(1<<60)`、`_PAGE_IO_THEAD=(1<<63)|(1<<60)`、
#   `_PAGE_PMA_THEAD=bits[62:60]`，见 A-216/A-220）。RTL 判据是
#   `r_xt_mt = r[60] & (r[63]|r[62]|r[61])`。
#
# 覆盖矩阵（每个 VA 一页，全部 3 级走查到 level0 的 4 KiB 叶子）
#   PBMTE=0
#     T1 VA 0x4000_0000  PBMT=1               → load 13 / store 15 / 取指 12
#     T2 VA 0x4000_1000  PBMT=2               → load 13
#     T3 VA 0x4000_2000  PBMT=3               → load 13
#     T4 VA 0x4000_3000  XT NOCACHE (61|60)   → 不 fault，读到 MAGIC
#     T5 VA 0x4000_4000  XT IO      (63|60)   → 不 fault，读到 MAGIC
#     T6 VA 0x4000_5000  XT PMA     (62|61|60)→ 不 fault，读到 MAGIC
#   PBMTE=1（S 态 ecall 回 M 门控置位后重入 S）
#     T7 VA 0x4000_6000  PBMT=3               → load 13（A-59 / m3_cov C7）
#     T8 VA 0x4000_7000  PBMT=1               → 不 fault，读到 MAGIC
#     T9 VA 0x4000_8000  PBMT=2               → 不 fault，读到 MAGIC
#
# 判据：trap 序列恰为 [13,15,12,13,13,13]（6 笔），5 个成功访问都读到 MAGIC；
#       tohost = 1 ⇒ PASS；tohost = (1<<16)|ERR ⇒ FAIL（ERR_* 见下）。
#
# @spec-ref spec/ip/memory_model.md §3.4 PBMT / §4.8 M-U14
# @spec-ref spec/design/assumptions.md A-47（X-01，2026-12-07）、A-216/A-220（XT 豁免）
# @spec-ref RISC-V Privileged Spec：Svpbmt（PBMTE=0 时 PBMT 为保留字段）
# =============================================================================

    .section .text
    .globl _start

    .equ ROOT_PT,   0x80004000
    .equ L1_PT,     0x80005000
    .equ L0_PT,     0x80006000
    .equ DATA_PA,   0x80003000
    .equ MAGIC_LO,  0xdeadbeef
    .equ MAGIC_HI,  0xfeedface
    .equ TRAPS,     0x80002000          # 每笔 trap 的 mcause（8 B 一项）
    .equ TCOUNT,    0x80002040          # trap 计数
    .equ TOHOST,    0x80001000

    .equ VA_T1,     0x40000000
    .equ VA_T2,     0x40001000
    .equ VA_T3,     0x40002000
    .equ VA_T4,     0x40003000
    .equ VA_T5,     0x40004000
    .equ VA_T6,     0x40005000
    .equ VA_T7,     0x40006000
    .equ VA_T8,     0x40007000
    .equ VA_T9,     0x40008000

    .equ ERR_TRAPN, 1                   # trap 笔数不是 6
    .equ ERR_CAUSE, 2                   # trap 序列不是 [13,15,12,13,13,13]
    .equ ERR_DATA,  3                   # 成功访问没有读到 MAGIC
    .equ ERR_EXTRA, 4                   # PBMTE=1 后 T7 之外出现 fault

_start:
    la      t0, m_handler
    csrw    mtvec, t0
    csrw    medeleg, zero

    # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC) RWX（S 态取指/访存/PTE 走查全放行）----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00                    # entry0=OFF，entry1=TOR|RWX
    csrw    pmpcfg0, t0

    # ---- 清 trap 记录 ----
    li      t0, 0
    li      t2, TCOUNT
    sd      t0, 0(t2)
    li      t2, TRAPS
    li      t3, 16
1:  sd      t0, 0(t2)
    addi    t2, t2, 8
    addi    t3, t3, -1
    bnez    t3, 1b

    # ---- 页表（全部物理地址，M 态 Bare 写）-------------------------------------
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf   # root[2]：1 GiB 恒等叶（代码/数据）
    sd      t0, 16(s0)
    li      t0, (0x80005 << 10) | 0x01   # root[1]：非叶 → L1_PT
    sd      t0, 8(s0)
    sd      zero, 0(s0)                  # root[0]：无效
    sd      zero, 24(s0)                 # root[3]：无效

    li      s1, L1_PT
    li      t0, (0x80006 << 10) | 0x01   # L1[0]：非叶 → L0_PT（VA 0x4000_0000 区）
    sd      t0, 0(s1)

    li      s1, L0_PT
    #   叶 PTE = PPN<<10 | D|A|X|W|R|V（0xcf）+ PBMT/XT 位
    li      t0, (0x80003 << 10) | 0xcf | (1 << 61)
    sd      t0, 0(s1)                    # [0] T1: PBMT=1
    li      t0, (0x80003 << 10) | 0xcf | (1 << 62)
    sd      t0, 8(s1)                    # [1] T2: PBMT=2
    li      t0, (0x80003 << 10) | 0xcf | (1 << 62) | (1 << 61)
    sd      t0, 16(s1)                   # [2] T3: PBMT=3
    li      t0, (0x80003 << 10) | 0xcf | (1 << 61) | (1 << 60)
    sd      t0, 24(s1)                   # [3] T4: XT NOCACHE
    li      t0, (0x80003 << 10) | 0xcf | (1 << 63) | (1 << 60)
    sd      t0, 32(s1)                   # [4] T5: XT IO
    li      t0, (0x80003 << 10) | 0xcf | (1 << 62) | (1 << 61) | (1 << 60)
    sd      t0, 40(s1)                   # [5] T6: XT PMA
    li      t0, (0x80003 << 10) | 0xcf | (1 << 62) | (1 << 61)
    sd      t0, 48(s1)                   # [6] T7: PBMT=3（PBMTE=1 档）
    li      t0, (0x80003 << 10) | 0xcf | (1 << 61)
    sd      t0, 56(s1)                   # [7] T8: PBMT=1（PBMTE=1 档）
    li      t0, (0x80003 << 10) | 0xcf | (1 << 62)
    sd      t0, 64(s1)                   # [8] T9: PBMT=2（PBMTE=1 档）

    # ---- MAGIC 数据页由 ELF 预装（见 link.ld 的 .magic 段）----
    #   PBMT=NC/IO 的旁路读不经过 L1D，运行时 M 态 `sd` 只会留在脏 cache line 里，
    #   所以数据必须随 ELF 落进 AXI RAM。

    # ---- satp = Sv39 | ROOT_PT ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma zero, zero

    # ---- 进 S：mepc=s_phase1，MPP=S，MPIE=1 ----
    la      t0, s_phase1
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
# S 态 第 1 档：PBMTE=0
# =============================================================================
    .balign 64
s_phase1:
    # ---- T1：PBMT=1 ⇒ load 13 / store 15 / fetch 1 ----
    li      t2, VA_T1
    ld      a0, 0x20(t2)                 # T1 load → page fault 13
    li      t2, VA_T1
    sd      a0, 0x28(t2)                 # T1 store → page fault 15
    li      t2, VA_T1
    jalr    ra, t2, 0                    # T1 fetch → instruction page fault 1
f_done:

    # ---- T2：PBMT=2 ⇒ load 13 ----
    li      t2, VA_T2
    ld      a0, 0x20(t2)

    # ---- T3：PBMT=3 ⇒ load 13 ----
    li      t2, VA_T3
    ld      a0, 0x20(t2)

    # ---- T4/T5/T6：XT 遗留编码 ⇒ 不 fault ----
    li      t2, VA_T4
    ld      s3, 0x20(t2)
    li      t2, VA_T5
    ld      s4, 0x20(t2)
    li      t2, VA_T6
    ld      s5, 0x20(t2)

    # ---- 回 M 打开 PBMTE，再回 S 第 2 档 ----
    ecall

# =============================================================================
# S 态 第 2 档：PBMTE=1
# =============================================================================
    .balign 64
s_phase2:
    # ---- T7：PBMT=3 ⇒ load 13（保留编码，PBMTE 已开）----
    li      t2, VA_T7
    ld      a0, 0x20(t2)

    # ---- T8/T9：PBMT=1/2 ⇒ 正常访问 ----
    li      t2, VA_T8
    ld      s6, 0x20(t2)
    li      t2, VA_T9
    ld      s7, 0x20(t2)

    # ---- 自检 1：trap 笔数 ----
    li      t0, TCOUNT
    ld      t1, 0(t0)
    li      t2, 6
    bne     t1, t2, err_trapn

    # ---- 自检 2：trap 序列 [13,15,12,13,13,13] ----
    li      t0, TRAPS
    li      t2, 13
    ld      t1, 0(t0)
    bne     t1, t2, err_cause
    li      t2, 15
    ld      t1, 8(t0)
    bne     t1, t2, err_cause
    li      t2, 12
    ld      t1, 16(t0)
    bne     t1, t2, err_cause
    li      t2, 13
    ld      t1, 24(t0)
    bne     t1, t2, err_cause
    ld      t1, 32(t0)
    bne     t1, t2, err_cause
    ld      t1, 40(t0)
    bne     t1, t2, err_cause

    # ---- 自检 3：5 个成功访问都读到 MAGIC ----
    li      t0, MAGIC_HI
    slli    t0, t0, 32
    li      t1, MAGIC_LO
    or      t0, t0, t1
    bne     s3, t0, err_data             # T4 XT NOCACHE
    bne     s4, t0, err_data             # T5 XT IO
    bne     s5, t0, err_data             # T6 XT PMA
    bne     s6, t0, err_data             # T8 PBMT=1
    bne     s7, t0, err_data             # T9 PBMT=2

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
2:  j       2b

# ---- 失败出口 ----
err_trapn:
    li      a0, ERR_TRAPN
    j       err_exit
err_cause:
    li      a0, ERR_CAUSE
    j       err_exit
err_data:
    li      a0, ERR_DATA
    j       err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
3:  j       3b

# =============================================================================
# M 态陷阱入口
#   mcause==9（S ecall）⇒ 打开 menvcfg.PBMTE、sfence.vma、mret 到 s_phase2；
#   mcause==12（取指 page fault）⇒ mepc=f_done（回到第 1 档继续）；
#   其它 ⇒ mepc+=4（跳过 faulting 指令），并把 mcause 追加到 TRAPS。
# =============================================================================
    .balign 64
m_handler:
    csrr    t0, mcause
    csrr    t1, mepc
    li      t2, 9
    beq     t0, t2, h_ecall
    li      t2, 12
    beq     t0, t2, h_fetch

    addi    t1, t1, 4
    csrw    mepc, t1
    j       h_record

h_fetch:
    la      t2, f_done
    csrw    mepc, t2
    j       h_record

h_record:
    li      t2, TCOUNT
    ld      t3, 0(t2)
    li      t4, TRAPS
    slli    t5, t3, 3
    add     t4, t4, t5
    sd      t0, 0(t4)
    addi    t3, t3, 1
    sd      t3, 0(t2)
    mret

h_ecall:
    li      t2, (1 << 62)                # menvcfg.PBMTE
    csrs    menvcfg, t2
    sfence.vma zero, zero
    la      t2, s_phase2
    csrw    mepc, t2
    li      t2, 0x1800
    csrc    mstatus, t2                  # 清 MPP=00
    li      t2, 0x800
    csrs    mstatus, t2                  # MPP=S
    li      t2, 0x80
    csrs    mstatus, t2                  # MPIE=1
    mret
    j       .                            # 顺序投机落点（错路径）：自环

# =============================================================================
# MAGIC 数据页（link.ld 固定到 0x8000_3000，随 ELF 预装到 AXI RAM）
# =============================================================================
    .section .magic, "a"
    .p2align 12
    .space 0x20
    .quad 0xfeedfacedeadbeef
