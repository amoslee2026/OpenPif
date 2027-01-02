# =============================================================================
# m3_smode_fetch.S —— `mret` 进 S 态后**第一条取指**的 Sv39 三级走查
#
# 覆盖：M 态写 satp（Sv39）→ 写 mepc → `mret` 进 S 态；S 态代码页由**三级走查**
#   （4KB 叶）映射，中间级（非叶）PTE 只置 `V`。判据是「S 态取指/取数都能走通」，
#   外加两条**仍然必须报错**的负向检查（零级非叶、中间级 V=0 → 页错误 13），
#   防止「放宽过头」。
#
# 2026-12-04 口径更新：中间级 PTE 由 `0xC1`(V|A|D) 改为 `0x01`(V) —— 非叶 `A/D`
#   是特权规范 §4.3.2 的保留位，交付态（`MMU_NONLEAF_AD_FAULT=1`）判 page fault；
#   历史背景（厂商 `ct_bus_smoke.s` 的 `MMODE_SMODE` 宏把中间级写成 `0xC1`）
#   见 `verification/tb/vendor/patches/nonleaf-pte-ad.patch`（厂商语料按同一口径改写）。
#
# 判据：全过 → tohost = 1；任一失配 → tohost = (ERR_*<<16)|1。
#
# 内存映射（RAM 1 MiB @ 0x8000_0000）：
#   0x8000_0000 代码        0x80002000 signature (16×8B)
#   0x80001000 tohost      0x8000_4000 根页表（satp.PPN = 0x80004）
#   0x8000_5000 一级页表    0x8000_6000 二级页表    0x8000_7000 零级页表
#   0x8000_8000 数据页（S 态 load/store 的 D 侧走查）
#
#   VA 恒等映射 0x8000_0000..0x8000_8FFF（VPN2=2 → root[2]，VPN1=0 → L1[0]，
#   VPN0=0..8 → L2[0..8]）。
#
# signature 语义（expected.txt 由 ISS 生成，逐字比对）：
#   w0 = 0x5e5e5e5e_00000000  S 态首条取指成功（走到 s_entry 才会写）
#   w1 = satp（S 态读到，期望 Sv39|0x80004|ASID1<<44）
#   w2 = S 态 store/load 的数据回读 0x0123456789abcdef
#   w3 = M 态陷阱入口看到的 mcause（期望 9 = S 态 ecall）
#   w4 = 意外陷阱的 mepc（无意外陷阱时保持 0）
#   w5 = VA_NL0（零级非叶）的 mcause（期望 13）
#   w6 = VA_INV（中间级 V=0）的 mcause（期望 13）
#   w7 = 0x00000000f1f1f1f1  M 态收尾标记
#
# 退出协议：tohost = 1 → PASS；tohost = (code<<16)|1 → FAIL（code 见 ERR_*）。
#
# @spec-ref RISC-V 特权规范 §4.3.2（走查流程：非叶 PTE 只看 V/R/W，A/D/U 忽略）
# @spec-ref spec/ip/memory_model.md §3.5（逐级流程）、§3.4（XWR 表 6.5）
# @spec-ref spec/design/mas_memory.md §3.4（权限判定优先级表）
# @spec-ref 设计计划文档（未随仓分发） §5（smoke_bus 根因）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,        0x80002000
    .equ TOHOST,     0x80001000
    .equ ROOT,       0x80004000
    .equ L1PT,       0x80005000
    .equ L2PT,       0x80006000
    .equ L0PT,       0x80007000
    .equ DATA,       0x80008000

    .equ VA_NL0,     0x80200000          # VPN1=1 → L1[1] 非叶 → L0[0] 零级非叶
    .equ VA_INV,     0x80400000          # VPN1=2 → L1[2] V=0

    # 非叶中间级 PTE 只置 V（2026-12-04：非叶 A/D 是保留位，置位 ⇒ page fault）。
    #   非叶 U 的**报错**语义由 `m6_mmu_nonleaf_ad2` T4/T5 与 `m3_mmu_cov` S2 覆盖。
    .equ PTE_NL,     0x01                # 非叶：仅 V
    .equ PTE_LEAF,   0xCF                # 叶：V|R|W|X|A|D（U=0，不引入 SUM 依赖）

    .equ ERR_FETCH,  1                   # S 态取指没走通（修复前落这里：mcause=12）
    .equ ERR_DATA,   2                   # S 态数据访问没走通
    .equ ERR_NL0,    3                   # 零级非叶没有报页错误 13
    .equ ERR_INV,    4                   # 中间级 V=0 没有报页错误 13
    .equ ERR_ECALL,  5                   # S 态 ecall 没到 M 态

# =============================================================================
# M 态启动：陷阱向量 / PMP / 三级页表 / satp / mret → S
# =============================================================================
_start:
    li      tp, SIG
    la      t0, m_handler
    csrw    mtvec, t0

    # ---- PMP：单条 TOR 覆盖 [0, 0x1_0000_0000)，L=0 / RWX ----
    #   目的：PMP 不参与本用例的判据（S 态无匹配表项会被拒，与 MMU 无关）
    li      t0, 0x3FFFFFFFFF             # pmpaddr[PA39:2] 全 1 → TOR 顶 0x1_0000_0000
    csrw    pmpaddr0, t0
    li      t0, 0x0F                     # e0 = TOR | RWX
    csrw    pmpcfg0, t0

    # ---- 三级页表：VA 0x8000_0000 起恒等映射 36 KB（代码/signature/tohost/页表/数据）----
    li      s0, ROOT
    li      t0, (0x80005 << 10) | PTE_NL     # root[2] → 一级表（非叶，仅 V）
    sd      t0, 16(s0)
    li      s0, L1PT
    li      t0, (0x80006 << 10) | PTE_NL     # L1[0] → 二级表（非叶，仅 V）
    sd      t0, 0(s0)
    li      t0, (0x80007 << 10) | 0x01         # L1[1] → 零级表（非叶，仅 V）
    sd      t0, 8(s0)
    sd      zero, 16(s0)                       # L1[2] = 0（V=0 → 页错误）
    li      s0, L2PT
    li      s1, 0x80000                        # 恒等 PPN 基址
    li      s2, 0                              # i = 0..8
    li      s3, 9
1:  slli    t1, s2, 3
    add     t1, s0, t1
    add     t2, s1, s2
    slli    t2, t2, 10
    ori     t2, t2, PTE_LEAF
    sd      t2, 0(t1)
    addi    s2, s2, 1
    bne     s2, s3, 1b
    li      s0, L0PT
    li      t0, 0x01                           # L0[0]：V=1 但无 R/X → 零级仍非叶
    sd      t0, 0(s0)

    # ---- 与厂商 smoke_bus 同序：先 sfence.vma，再分三步写 satp（MODE/PPN/ASID）----
    sfence.vma x0, x0
    csrr    t0, satp
    li      t1, 0x0fffffffffffffff
    and     t0, t0, t1
    li      t1, 8
    slli    t1, t1, 60
    or      t0, t0, t1
    csrw    satp, t0                           # MODE = Sv39
    csrr    t0, satp
    li      t1, 0xfffffffff0000000
    and     t0, t0, t1
    li      t1, (ROOT >> 12)
    or      t0, t0, t1
    csrw    satp, t0                           # PPN = 根表
    csrr    t0, satp
    li      t1, 0xf0000fffffffffff
    and     t0, t0, t1
    li      t1, 1
    slli    t1, t1, 44
    or      t0, t0, t1
    csrw    satp, t0                           # ASID = 1

    # ---- 与厂商 smoke_bus 同序的 mhcr / mxstatus 写（本核建模 mxstatus.MM=bit15）----
    li      t0, 0x4
    csrs    0x7c1, t0                        # mhcr（厂商同序；本核仅存缓存控制位）
    li      t0, 0x8000
    csrs    0x7c0, t0                        # mxstatus.MM=bit15（复位已是 1）
    li      t0, 0x200000
    csrc    0x7c0, t0                        # 厂商的 MAEE=bit21：本核不建模，写忽略
    csrr    t1, 0x7c0
    li      t0, 0x8000
    or      t1, t1, t0                       # 确保 MM=1（后续 S 态访问不受影响）
    csrw    0x7c0, t1

    # ---- mret → S（MPP=S, MPRV=0；SUM/MXR 保持 0）----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                        # MPP = 0
    li      t0, 0x800
    csrs    mstatus, t0                        # MPP = 1（S）
    mret

# =============================================================================
# S 态：第一条取指就要靠三级走查（修复前在这里报 mcause=12）
# =============================================================================
s_entry:
    li      t0, SIG
    li      t1, 0x5e5e5e5e00000000
    sd      t1, 0(t0)                          # w0：走到 S 态才写

    csrr    t2, satp
    sd      t2, 8(t0)                          # w1：S 态读 satp

    li      s0, DATA
    li      s1, 0x0123456789abcdef
    sd      s1, 0(s0)                          # S 态 store（D 侧走查）
    ld      a1, 0(s0)                          # S 态 load
    sd      a1, 16(t0)                         # w2
    li      t0, 0x0123456789abcdef
    bne     a1, t0, err_data

    # ---- 负向 1：零级仍是非叶 → 页错误 13 ----
    li      s7, 0
    li      s0, VA_NL0
    ld      a0, 0(s0)
    li      t0, SIG
    sd      s7, 40(t0)                         # w5
    li      t0, 13
    bne     s7, t0, err_nl0

    # ---- 负向 2：中间级 V=0 → 页错误 13 ----
    li      s7, 0
    li      s0, VA_INV
    ld      a0, 0(s0)
    li      t0, SIG
    sd      s7, 48(t0)                         # w6
    li      t0, 13
    bne     s7, t0, err_inv

    ecall                                      # → M（cause 9）

# =============================================================================
# 错误出口
# =============================================================================
    .balign 4
err_fetch:  li a0, ERR_FETCH
    j   err_exit
err_data:   li a0, ERR_DATA
    j   err_exit
err_nl0:    li a0, ERR_NL0
    j   err_exit
err_inv:    li a0, ERR_INV
    j   err_exit
err_ecall:  li a0, ERR_ECALL
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口
#   cause 9（S 态 ecall）→ m_done
#   cause 13（预期内的负载页错误）→ 记录 s7、跳过出错指令、回 S
#   其余（含 12 取指页错误）→ 记 mcause/mepc 到 w3/w4，tohost 报错退出
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    li      t0, 9
    beq     t5, t0, m_ecall
    li      t0, 13
    beq     t5, t0, m_pf_skip
    li      t0, SIG
    sd      t5, 24(t0)                         # w3 = mcause（取指页错误时为 12）
    sd      t6, 32(t0)                         # w4 = mepc（出错 PC）
    slli    a0, t5, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
3:  j       3b

m_pf_skip:
    mv      s7, t5
    addi    t6, t6, 4
    csrw    mepc, t6
    mret

m_ecall:
    li      t0, SIG
    sd      t5, 24(t0)                         # w3 = 9
    la      t0, m_done
    csrw    mepc, t0
    li      t0, 0x1800
    csrs    mstatus, t0                        # MPP = M
    mret

    .balign 4
m_done:
    li      t0, SIG
    li      t1, 0x00000000f1f1f1f1
    sd      t1, 56(t0)                         # w7：M 态收尾
    li      t1, 1
    li      t0, TOHOST
    sd      t1, 0(t0)                          # PASS
4:  j       4b

    .globl err_fetch
