# =============================================================================
# m3_smmio.S —— S 态 + Sv39 分页下访问设备 MMIO 的定向用例
#
# 目的：补上 directed 回归的覆盖缺口 —— 既有用例里 CLINT/PLIC 访问全部是
#       **裸机 M 态**（`m4_*`），没有任何「S 态 + satp = Sv39」访问设备物理
#       地址的用例。Linux 单核 boot 的 console 通路（S 态写 UART）只有 boot
#       在跑，一旦出错无法二分定位。本用例把该通路压成最小形态：
#
#   P1. M 态建 **4 KiB 叶** 的三级页表（Sv39, MODE=8）：
#         - 恒等映射 0x8000_0000..0x8000_FFFF（代码/signature/tohost/页表/数据页）
#         - 设备 PA 的两条 **独立叶**：
#             0x4004_0000（CLINT msip）  → L0_CLINT[64]  (V|R|W|A|D, PBMT=0)
#             0x1001_e000（UART THR）    → L0_UART[30]   (V|R|W|A|D, PBMT=0)
#           说明：设备页用**恒等映射**，这样「写 0x4004_0000 / 0x1001_e000」
#           在 S 态是字面地址；同时故意**不映射**同区另一个设备页
#           0x4004_5000（L0_CLINT[69] 保持 V=0）做负例 —— 证明「设备物理地址
#           只有在页表里给了叶表项时才可用作 VA，否则就是 load/store 页错误」。
#         - 远地址 0x0000_2000_0000（root[8] V=0）也未映射，做第二条负例。
#       → 写 satp（M 态）、mepc、mstatus.MPP=S，mret 进 S 态。
#
#   P2. S 态正例：写/读 0x4004_0000（CLINT msip[0]）与 0x1001_e000（UART THR），
#       要求 4 次访问**一次 trap 都不产生**（SO/Device 段按 PMA 强序旁路，
#       读回 0、写忽略，不 access fault）。用恒等映射的数据页做对照，
#       证明 MMU 真的在翻译（不是 satp 被忽略的假通过）。
#
#   P3. S 态负例（两条，各 load + store）：
#         VA 0x4004_5000      —— 设备区未映射页 → 页错误 13 / 15
#         VA 0x0000_2000_0000 —— 页表未覆盖    → 页错误 13 / 15
#       期望值由 ISS 生成，逐字比对（golden 不从 RTL 取）。
#
# 内存映射（RAM 1 MiB @ 0x8000_0000，harness 口径）：
#   0x8000_0000 代码          0x80002000 signature（16×8B）
#   0x80001000 tohost        0x8000_4000 根页表
#   0x8000_5000 一级（VA 0x8000_0000）  0x8000_6000 二级（恒等 4KiB 叶 ×16）
#   0x8000_8000 一级（VA 0x0000_0000）  0x8000_9000 零级（UART 页）
#   0x8000_A000 一级（VA 0x4000_0000）  0x8000_B000 零级（CLINT 页）
#   0x8000_C000 S 态数据页（恒等映射的 R/W 对照）
#
# signature 口径（expected.txt 由 ISS 生成）：
#   w0  = 0x5e5e5e5e_00000000  走到 S 态入口
#   w1  = satp（S 态读回，期望 Sv39 | PPN 0x80004）
#   w2  = 正例段 trap 计数（期望 0）
#   w3  = 0x4004_0000 读回（期望 0：SO 段读 0）
#   w4  = 0x1001_e000 读回（期望 0）
#   w5  = 数据页 0x8000_C000 读回（期望 0x0123456789abcdef，证明翻译生效）
#   w6  = 正例标志位：bit0=CLINT 写未 trap bit1=CLINT 读未 trap
#                      bit2=UART 写未 trap  bit3=UART 读未 trap（期望 0xF）
#   w7  = 负例 A（0x4004_5000）load 的 scause（期望 13）
#   w8  = 负例 A store 的 scause（期望 15）
#   w9  = 负例 B（0x0000_2000_0000）load 的 scause（期望 13）
#   w10 = 负例 B store 的 scause（期望 15）
#   w11 = 负例 A 的 stval（期望 0x0000_0000_4004_5000）
#   w12 = 负例 B 的 stval（期望 0x0000_0002_0000_0000）
#   w13 = S 态 trap 总数（期望 4）
#   w14 = M 态收尾看到的 mcause（期望 9 = S 态 ecall）
#   w15 = 0x00000000_f1f1f1f1  M 态收尾标记
#
# 退出协议：tohost = 1 → PASS；tohost = (code<<16)|1 → FAIL（code 见 ERR_*）。
#
# @spec-ref RISC-V 特权规范 §4.3（Sv39 走查）、§4.3.2（页错误 cause 12/13/15）
# @spec-ref RISC-V 特权规范 §3.6（medeleg：12/13/15 委托 S）
# @spec-ref spec/ip/memory_model.md（PMA：SO 段数据访问强序旁路、读 0、不 fault）
# @spec-ref spec/design/mas_memory.md（MMU + PMA 交互）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,          0x80002000
    .equ TOHOST,       0x80001000
    .equ ROOT,         0x80004000
    .equ L1_ID,        0x80005000
    .equ L2_ID,        0x80006000
    .equ L1_UART,      0x80008000
    .equ L0_UART,      0x80009000
    .equ L1_CLINT,     0x8000A000
    .equ L0_CLINT,     0x8000B000
    .equ DATA,         0x8000C000

    .equ VA_CLINT,     0x40040000        # → PA 0x4004_0000（CLINT msip[0]）
    .equ VA_UART,      0x1001E000        # → PA 0x1001_e000（UART THR）
    .equ VA_DEV_NPAGE, 0x40045000        # 设备区未映射页（负例 A）
    .equ VA_FAR,       0x200000000       # 0x0000_2000_0000（负例 B）

    .equ PTE_NL,       0x01              # 非叶：V  only
    .equ PTE_RAM,      0xCF              # 叶：V|R|W|X|A|D（U=0）
    .equ PTE_DEV,      0xC7              # 叶：V|R|W|A|D（设备页不需要可执行）

# =============================================================================
# 宏：前一次访问没有产生 trap 时置 s9 的对应位
# =============================================================================
    .macro CHECK_NO_TRAP bit
    sub     t3, s8, s10
    bne     t3, zero, 81f
    ori     s9, s9, \bit
81:
    .endm

    .equ ERR_DATA,     1                 # S 态数据页 load/store 不符
    .equ ERR_POS,      2                 # 设备正例产生 trap 或读回不符
    .equ ERR_NEG,      3                 # 负例页错误 cause 不符
    .equ ERR_TVAL,     4                 # 负例 stval 不符
    .equ ERR_TRAPN,    5                 # trap 总数不符

# =============================================================================
# M 态：陷阱向量 / PMP / 三级页表 / satp / mret → S
# =============================================================================
_start:
    li      tp, SIG
    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0

    # ---- PMP：单条 TOR 覆盖 [0, 0x1_0000_0000)，L=0 / RWX ----
    #   目的：PMP 不参与本用例判据（S 态无匹配表项会被拒，与 MMU 无关）。
    #   4 GiB 覆盖 0x1001_e000 与 0x4004_0000 两个设备窗口。
    li      t0, 0x3FFFFFFFFF             # pmpaddr[PA39:2] 全 1 → TOR 顶 0x1_0000_0000
    csrw    pmpaddr0, t0
    li      t0, 0x0F                     # e0 = TOR | RWX
    csrw    pmpcfg0, t0

    # ---- 页错误委托到 S（12 取指 / 13 load / 15 store）；ecall(9) 不委托 ----
    li      t0, (1<<12)|(1<<13)|(1<<15)
    csrw    medeleg, t0

    # ---- 根表 ----
    li      s0, ROOT
    li      t0, 0x20002001               # root[0] → L1_UART  (0x80008<<10 | V)
    sd      t0, 0(s0)
    li      t0, 0x20002801               # root[1] → L1_CLINT (0x8000A<<10 | V)
    sd      t0, 8(s0)
    li      t0, 0x20001401               # root[2] → L1_ID    (0x80005<<10 | V)
    sd      t0, 16(s0)
    sd      zero, 64(s0)                 # root[8] = 0 → VA 0x2000_0000 未映射

    # ---- 一级表：VA 0x8000_0000..0x803F_FFFF → 二级表（恒等 4 KiB 叶 ×16）----
    li      s0, L1_ID
    li      t0, 0x20001801               # L1_ID[0] → L2_ID (0x80006<<10 | V)
    sd      t0, 0(s0)

    li      s0, L2_ID
    li      s1, 0x200000CF               # PPN 基 0x80000<<10 | PTE_RAM
    li      s2, 0
    li      s3, 16
1:  slli    t1, s2, 3
    add     t1, s0, t1
    slli    t2, s2, 10
    or      t2, t2, s1
    sd      t2, 0(t1)                    # L2_ID[i] → PA 0x8000_0000 + i*4K
    addi    s2, s2, 1
    bne     s2, s3, 1b

    # ---- 设备：一级表（VA 0x0000_0000 段）+ 零级表（UART 页）----
    li      s0, L1_UART
    li      t0, 0x20002401               # L1_UART[128] → L0_UART (0x80009<<10 | V)
    sd      t0, 1024(s0)                 # 128*8 = 1024
    li      s0, L0_UART
    li      t0, 0x040078C7               # PPN 0x1001e<<10 | PTE_DEV → PA 0x1001_e000
    sd      t0, 240(s0)                  # L0_UART[30] → PA 0x1001_e000

    # ---- 设备：一级表（VA 0x4000_0000 段）+ 零级表（CLINT 页）----
    li      s0, L1_CLINT
    li      t0, 0x20002C01               # L1_CLINT[0] → L0_CLINT (0x8000B<<10 | V)
    sd      t0, 0(s0)
    li      s0, L0_CLINT
    li      t0, 0x100100C7               # PPN 0x40040<<10 | PTE_DEV
    sd      t0, 512(s0)                  # L0_CLINT[64] → PA 0x4004_0000
    sd      zero, 552(s0)                # L0_CLINT[69] = 0 → VA 0x4004_5000 未映射

    # ---- satp = Sv39 | PPN(ROOT) ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, 0x80004
    or      t0, t0, t1
    csrw    satp, t0

    # ---- mret → S（MPP=S，MPRV=0，SUM/MXR=0）----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                  # MPP = 0
    li      t0, 0x800
    csrs    mstatus, t0                  # MPP = 1（S）
    mret

# =============================================================================
# S 态入口
# =============================================================================
s_entry:
    li      t0, SIG
    li      t1, 0x5e5e5e5e00000000
    sd      t1, 0(t0)                    # w0：S 态首条取指已走通
    csrr    t2, satp
    sd      t2, 8(t0)                    # w1

    li      s6, 0                        # 最近一次 stval
    li      s7, 0                        # 最近一次 scause
    li      s8, 0                        # S 态 trap 累计
    li      s9, 0                        # 正例标志位

    # ---- 对照：恒等映射数据页的 S 态 store/load（证明 satp 生效）----
    li      s0, DATA
    li      s1, 0x0123456789abcdef
    sd      s1, 0(s0)
    ld      a1, 0(s0)
    sd      a1, 40(t0)                   # w5
    bne     a1, s1, err_data
    bne     s8, zero, err_data

    # ---- 正例 1/2：CLINT msip[0] = 0x4004_0000（VA 恒等映射到设备 PA）----
    li      s0, VA_CLINT
    li      s1, 1
    mv      s10, s8
    sw      s1, 0(s0)                    # CLINT 写
    CHECK_NO_TRAP 1
    lw      a0, 0(s0)                    # CLINT 读回（SO 段读 0）
    CHECK_NO_TRAP 2
    li      t0, SIG
    sd      a0, 24(t0)                   # w3

    # ---- 正例 3/4：UART THR = 0x1001_e000 ----
    li      s0, VA_UART
    li      s1, 0x41                     # 'A'
    mv      s10, s8
    sw      s1, 0(s0)                    # UART 写（console 通路）
    CHECK_NO_TRAP 4
    lw      a0, 0(s0)                    # UART 读回（SO 段读 0）
    CHECK_NO_TRAP 8
    li      t0, SIG
    sd      a0, 32(t0)                   # w4

    sd      s8, 16(t0)                   # w2：正例段 trap 计数
    sd      s9, 48(t0)                   # w6：正例标志位
    li      t1, 0xF
    bne     s9, t1, err_pos
    bne     s8, zero, err_pos

    # ---- 负例 A：设备区内**未映射**的页 0x4004_5000 → 13 / 15 ----
    li      s0, VA_DEV_NPAGE
    ld      a0, 0(s0)                    # load → 页错误 13
    sd      s7, 56(t0)                   # w7
    sd      s6, 88(t0)                   # w11（stval）
    li      t1, 13
    bne     s7, t1, err_neg
    li      t1, VA_DEV_NPAGE
    bne     s6, t1, err_tval
    sd      zero, 0(s0)                  # store → 页错误 15
    sd      s7, 64(t0)                   # w8
    li      t1, 15
    bne     s7, t1, err_neg

    # ---- 负例 B：页表完全未覆盖的远地址 0x0000_2000_0000 → 13 / 15 ----
    li      s0, VA_FAR
    ld      a0, 0(s0)                    # load → 页错误 13
    sd      s7, 72(t0)                   # w9
    sd      s6, 96(t0)                   # w12（stval）
    li      t1, 13
    bne     s7, t1, err_neg
    li      t1, VA_FAR
    bne     s6, t1, err_tval
    sd      zero, 0(s0)                  # store → 页错误 15
    sd      s7, 80(t0)                   # w10
    li      t1, 15
    bne     s7, t1, err_neg

    sd      s8, 104(t0)                  # w13：trap 总数
    li      t1, 4
    bne     s8, t1, err_trapn

    ecall                                # → M（cause 9）

# =============================================================================
# 错误出口：tohost = (code<<16)|1
# =============================================================================
    .balign 4
err_data:   li a0, ERR_DATA
    j   err_exit
err_pos:    li a0, ERR_POS
    j   err_exit
err_neg:    li a0, ERR_NEG
    j   err_exit
err_tval:   li a0, ERR_TVAL
    j   err_exit
err_trapn:  li a0, ERR_TRAPN
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口：cause 9（S 态 ecall）→ m_done；其余 = 意外陷阱（页错误
# 已全部委托 S，不应出现在这里）→ 记录并 FAIL
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    li      t0, 9
    beq     t5, t0, m_ecall
    li      t0, SIG
    sd      t5, 112(t0)                  # w14 = mcause
    slli    a0, t5, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
3:  j       3b

m_ecall:
    li      t0, SIG
    sd      t5, 112(t0)                  # w14 = 9
    la      t0, m_done
    csrw    mepc, t0
    li      t0, 0x1800
    csrs    mstatus, t0                  # MPP = M
    mret

    .balign 4
m_done:
    li      t0, SIG
    li      t1, 0xf1f1f1f1
    sd      t1, 120(t0)                  # w15：M 态收尾
    li      t1, 1
    li      t0, TOHOST
    sd      t1, 0(t0)                    # PASS
4:  j       4b

# =============================================================================
# S 态陷阱入口：记录 scause/stval/计数，跳过出错指令
# =============================================================================
    .balign 4
s_handler:
    csrr    t5, scause
    csrr    t6, sepc
    mv      s7, t5
    csrr    t4, stval
    mv      s6, t4
    addi    s8, s8, 1
    addi    t6, t6, 4
    csrw    sepc, t6
    sret
