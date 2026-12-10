# =============================================================================
# m6_trap_nc_store.S —— `I-ACT-SV39-OBS` 的最小判据：**trap 之后**对 Device/NC
#   页（sysmap 段 0 = 0x8000_1000 tohost）的 8B store 必须排空到 AXI。
#
# 背景（观察，未定因）：strict AD 口径下，旧 `m6_mmu_nonleaf_ad` 走 fail 路径时，
#   `sd a0, 0(t0)`（t0=0x8000_1000）在 cyc≈900 已退休，但 AXI 无对应写
#   （sim.log 仅 boot 期越界 WARN，无新事务）⇒ max_cycles / tohost=0。
#   该现象在“改为新契约、不再走 fail 路径”后消失，因此本轮把它压成最小形态：
#
#   1) M 态建三级页表：root[2] = 1 GB 恒等叶；L1[0] = 0（V=0）⇒ 对 VA 0x1000 的 load
#      必须报 page fault 13（与 reserved 位/交付口径无关，两版 RTL 同判）；
#   2) `mret` 进 S 态 → `ld` 触发 page fault（medeleg bit13）→ `s_trap`；
#   3) `s_trap` 先写 2 条 DRAM signature（复刻原现场的两次 `sd`），
#      **然后**对 tohost（0x8000_1000，Device/NC）做 8B store 写 1；
#   4) 若该 store 排空到 AXI，TB 收 tohost=1 → PASS；若挂住 → max_cycles / tohost=0
#      （= 观察复现）。
#
# 判据：tohost == 1 → PASS（trap 后 NC store 正常）；max_cycles → 复现观察。
# signature：w0 = scause（期望 13）、w1 = stval（期望 0x1000）。
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,       0x80002000
    .equ TOHOST,    0x80001000
    .equ ROOT_PT,   0x80004000
    .equ L1_PT,     0x80005000
    .equ L0_PT,     0x80006000
    .equ PAGE_X,    0x80007000
    .equ VA_T,      0x00001000
    .equ MARK_X,    0xaaaabbbbccccdddd
    .equ PTE_LEAF,  0x20001ccf          # PA 0x8000_7000，V|R|W|X|A|D
    .equ ERR_NOFAULT, 2
    .equ ERR_MTRAP,   0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0
    la      t0, s_trap
    csrw    stvec, t0

    # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC) RWX ----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00
    csrw    pmpcfg0, t0

    # ---- 页表：root[2] 1 GB 恒等叶；root[0] 非叶 V|D（⇒ page fault 13）----
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf
    sd      t0, 16(s0)
    li      t0, (0x80005 << 10) | 0x01   # 非叶：仅 V（与 reserved 位口径无关）
    sd      t0, 0(s0)

    li      s1, L1_PT
    sd      zero, 0(s1)                  # L1[0] = 0（V=0 ⇒ page fault，两版 RTL 同判）

    li      s2, L0_PT
    sd      zero, 0(s2)
    li      t0, PTE_LEAF
    sd      t0, 8(s2)

    li      t0, PAGE_X
    li      t1, MARK_X
    sd      t1, 0(t0)

    # ---- satp = Sv39 + ROOT_PT ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma zero, zero

    # ---- medeleg：load page fault (bit13) 交给 S ----
    li      t0, (1 << 13)
    csrw    medeleg, t0

    # ---- mret 进 S 态 ----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    li      t0, 0x80
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态：第一条数据访问即 fault（13）
# =============================================================================
    .balign 4
s_entry:
    li      s10, VA_T
    ld      s11, 0(s10)                 # MUST page fault 13
    li      a0, ERR_NOFAULT             # 没 fault ⇒ 不符合预期
    j       fail

# =============================================================================
# S 态 trap：先 2 条 DRAM store（复刻原现场），再对 Device/NC 页做 8B store
# =============================================================================
    .balign 4
s_trap:
    csrr    s7, scause
    csrr    s8, stval
    sd      s7, 0(tp)                   # w0（期望 13）
    sd      s8, 8(tp)                   # w1（期望 0x1000）

    # 关键：trap 之后立刻对 Device/NC 页（sysmap 段 0）做 8B store
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)                   # 若排空到 AXI → TB 收 tohost=1 → PASS
1:  j       1b

    .balign 4
fail:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

    .balign 4
m_trap:
    li      a0, ERR_MTRAP
    j       fail
