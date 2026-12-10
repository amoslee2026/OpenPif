# =============================================================================
# m3_pte_visibility.S —— PTE 更新对 PTW（硬件走查器）的可见性（M→S、Sv39）
#
# 目的：判定「用**普通 store**（经 L1D/L2 写回写分配）改页表 + `sfence.vma`
#       → 随后的第一次访问，PTW 是否看得到新 PTE」。这正是 Linux 启动期
#       `set_fixmap_io(FIX_EARLYCON_MEM_BASE=1031, UART)`
#       （`pmd_populate_kernel()` + `set_pte()` 都是普通 store，然后
#       `local_flush_tlb_page(addr)` = `sfence.vma addr, 0`）的形态；那个场景
#       下首访即 store page fault（`scause=15`, `stval=0xffffffc4febf9003`），
#       因此需要一条不依赖 linux、能直接进回归的判据用例。
#
# 语义判据（RISC-V 特权规范 §4.2.1 / §4.3.2）：
#   `sfence.vma` 之后的访问 MUST 用「此后写下的 PTE」重新翻译，不得命中比
#   这次 store 更旧的 PTE 内容（无论它停在 TLB、页结构缓存，还是 PTW 只读到
#   DRAM 而看不到脏在 L1D/L2 的新值）。
#
# 覆盖（低半区几何，验证「机制」）：
#   S1. PTE 无效时 load → 页错误 13、store → 页错误 15（stval = 访问 VA）
#   S2. 无效 → 有效（指向 PA_X）用**普通 store**写 PTE → `sfence.vma zero,zero`
#       → **立即** store/load，必须成功且读回刚写的值（PTE 从无到有）
#   S3. PTE 改指向 PA_Y → `sfence.vma zero,zero` → 必须读到 PA_Y 的内容
#       （同 VA 旧翻译必须被丢弃；只换 PPN、V 一直是 1）
#   S4. 改回 PA_X + **VA 粒度** `sfence.vma va, zero` → 立即读回 S2 写的值
#   S5. PTE 置无效 → `sfence.vma` → 访问必须重新报页错误 13
#   S6. kernel 同形（低半区）：新建零级页表页 L0B 的两条普通 store（两个不同
#       物理页）→ **一次** `sfence.vma zero,zero` → 立即访问新 VA
#
# 覆盖（**高半区 + kernel 的精确几何/属性**，核对 `__fix_to_virt(1031)`）：
#   S7a VA=0xffffffc4c0000000（VPN=0x113/0/0）→ PA_Y：普通 store 建三级表
#       （root[0x113]、L1h[0]、L0h2[0] 三条，不同物理页）→ 一次 sfence → 读
#   S7b VA=0xffffffc4febf9000（VPN=0x113/0x1F5/0x1F9 = Linux fixmap 槽 1031）
#       → PA_Y，PTE 带 G=1，`sfence.vma va, zero`（Linux 的 flush 形态）→ 读
#   S7c 同 VA → PA_X，PTE = `PAGE_KERNEL_IO`（V|R|W|A|D|G + PBMT=IO），
#       `sfence.vma va, zero` → store/load **各报页错误 15/13**：`menvcfg.PBMTE=0`
#       时 PBMT 是保留字段，非零即保留编码（X-01；只有 厂商 A 遗留 `bit60` 编码豁免）
#   S7d 同 VA → PA 0x1001_e000（UART），PTE = `PAGE_KERNEL_IO`，`sfence.vma va,
#       zero` → `sb 3, 3(VA)`：**store 页错误 15**（内核真态见 S8d：PBMTE=1 后才可访问）
#
# 内存映射（RAM 1 MiB @ 0x8000_0000，harness 口径）：
#   0x8000_0000 代码（< 0x1000）      0x80002000 signature（16×8B）
#   0x80001000 tohost                0x8000_4000 根页表
#   0x8000_5000 一级（低半区）        0x8000_6000 零级（VA_T）
#   0x8000_7000 零级 B（S6 写）       0x8000_8000 一级（高半区 VPN2=0x113）
#   0x8000_9000 零级（VH2）           0x8000_A000 零级（VH3）
#   0x8001_0000 数据页 X              0x8001_1000 数据页 Y
#   root[2] 是 1 GiB 恒等叶（代码/signature/tohost/页表/数据页全在其中），
#   因此「写页表」本身就是经 MMU 的普通 cacheable store。
#
# signature 口径（expected.txt 由 ISS 生成；ISS 无 cache/TLB，= 规范行为）：
#   w0  = 0x9e9e9e9e00000000  S 态入口        w1  = satp
#   w2  = 无效 PTE load 的 scause（13）       w3 = 该 load 的 stval
#   w4  = 无效 PTE store 的 scause（15）
#   w5  = S2 读回（0xA5A5A5A5A5A5A5A5）       w6 = S3 读回（PA_Y 内容）
#   w7  = S4 读回（0xA5A5A5A5A5A5A5A5）       w8 = S5 的 scause（13）
#   w9  = S6 读回（PA_Y 内容）
#   w10 = S 态 trap 总数（期望 6：S1×2 + S5×1 + S7c store/load + S7d store）
#                                             w11 = L0B[0]（PTE_YV）
#   w12 = S7a 读回（PA_Y 内容）               w13 = S7b 读回（PA_Y 内容）
#   w14 = 收尾 M 态看到的 mcause（期望 9）    w15 = 0xf1f1f1f1（M 态收尾）
#
# 退出协议：tohost = 1 → PASS；tohost = (code<<16)|1 → FAIL（code 见 ERR_*）。
#
# 运行：bash utils/rtl_sim.sh --case m3_pte_visibility
# 重建：bash verification/testcases/directed/m3_pte_visibility/build.sh
#
# @spec-ref RISC-V 特权规范 §4.2.1（sfence.vma）、§4.3（Sv39 走查）、§4.3.2（页错误 13/15）
# @spec-ref RISC-V 特权规范 §3.6（medeleg 12/13/15 委托 S）
# @spec-ref spec/design/mas_memory.md（MMU / L1D / L2 / PTW 交互）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,       0x80002000
    .equ TOHOST,    0x80001000
    .equ ROOT,      0x80004000
    .equ L1,        0x80005000
    .equ L0,        0x80006000
    .equ L0B,       0x80007000
    .equ L1H,       0x80008000
    .equ L0H2,      0x80009000
    .equ L0H3,      0x8000A000
    .equ PA_X,      0x80010000
    .equ PA_Y,      0x80011000
    .equ PA_UART,   0x1001E000         # Linux earlycon 的 UART 基址

    .equ VA_T,      0x40000000         # 低半区：root[1] / L1[0] / L0[0]
    .equ VA_T2,     0x40400000         # 低半区：root[1] / L1[2] / L0B[0]
    .equ VH2,       0xFFFFFFC4C0000000 # 高半区：VPN 0x113 / 0   / 0
    .equ VH3,       0xFFFFFFC4FEBF9000 # 高半区：VPN 0x113/0x1F5/0x1F9 = __fix_to_virt(1031)

    .equ PTE_V,     0x01               # 非叶：V only
    .equ PTE_LEAF,  0xC7               # 叶：V|R|W|A|D（U=0 ⇒ S 可读写）
    .equ PTE_G,     0xE7               # 叶：V|R|W|A|D|G（Linux _PAGE_KERNEL）
    .equ PBMT_IO,   (1 << 62)          # Svpbmt PBMT=2（IO）；Linux PAGE_KERNEL_IO
    .equ PTE_XV,    ((PA_X >> 12) << 10) | PTE_LEAF
    .equ PTE_YV,    ((PA_Y >> 12) << 10) | PTE_LEAF
    .equ PTE_YV_G,  ((PA_Y >> 12) << 10) | PTE_G
    .equ PTE_XV_KIO,    ((PA_X >> 12) << 10) | PTE_G | PBMT_IO
    .equ PTE_UART_KIO,  ((PA_UART >> 12) << 10) | PTE_G | PBMT_IO
    .equ PTE_L1,    ((L1  >> 12) << 10) | PTE_V
    .equ PTE_L0,    ((L0  >> 12) << 10) | PTE_V
    .equ PTE_L0B,   ((L0B >> 12) << 10) | PTE_V
    .equ PTE_L1H,   ((L1H >> 12) << 10) | PTE_V
    .equ PTE_L0H2,  ((L0H2 >> 12) << 10) | PTE_V
    .equ PTE_L0H3,  ((L0H3 >> 12) << 10) | PTE_V
    .equ PTE_ID1G,  ((0x80000) << 10) | 0xCF   # 1 GiB 恒等叶（R|W|X|A|D）

    .equ VAL_X,     0x1111222233334444
    .equ VAL_Y,     0xAAAABBBBCCCCDDDD
    .equ VAL_S2,    0xA5A5A5A5A5A5A5A5
    .equ VAL_S12,   0x5A5A5A5A5A5A5A5A

    .equ ERR_INV,   1                  # S1：无效 PTE 的页错误行为不符
    .equ ERR_S2,    2                  # S2：无效→有效 + sfence 后仍访问失败
    .equ ERR_S3,    3                  # S3：改指向后仍读到旧页（旧翻译未失效）
    .equ ERR_S4,    4                  # S4：VA 粒度 sfence 后访问失败/内容不符
    .equ ERR_S5,    5                  # S5：PTE 置无效 + sfence 后仍能访问
    .equ ERR_S6,    6                  # S6：kernel 同形（低半区）失败
    .equ ERR_VH2,   7                  # S7a：高半区 3 级 4KB 叶（VPN 0x113/0/0）失败
    .equ ERR_VH3,   8                  # S7b：fixmap 槽 VA（0x113/0x1F5/0x1F9）失败
    .equ ERR_KIO,   9                  # S7c：PAGE_KERNEL_IO（PBMT=IO，PBMTE=0）访问失败
    .equ ERR_UART,  10                 # S7d：写 UART（内核首访）失败
    .equ ERR_TRAPN, 11                 # S 态 trap 总数不符
    .equ ERR_PBMT,  12                 # S8a：PBMTE=1 时 PBMT=0 叶子异常
    .equ ERR_KIO1,  13                 # S8b/S8c：PBMTE=1 时 PBMT=IO 叶子访问失败
    .equ ERR_UART1, 14                 # S8d：PBMTE=1 时写 UART（内核真态）失败
    .equ ERR_KIO2,  15                 # S8c：PBMTE=1 时 PBMT=IO 叶子的 store/load 失败
    .equ ERR_LINE,  16                 # S9：同 64B 行相邻槽清零后再写本槽，访问失败
    .equ ERR_N,     17                 # S11：N=1 非法 NAPOT 编码没有报页错误 13
    .equ ERR_XT,    18                 # S12：XT 遗留 MT 编码（bits63|60）被误当 N 位（A-220）

# =============================================================================
# M 态：陷阱向量 / PMP / 页表 / satp / mret → S
# =============================================================================
_start:
    li      tp, SIG
    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0

    # ---- PMP：单条 TOR 覆盖 [0, 0x1_0000_0000)，L=0 / RWX（S 态要能访问 RAM）----
    li      t0, 0x3FFFFFFFFF
    csrw    pmpaddr0, t0
    li      t0, 0x0F                   # e0 = TOR | RWX
    csrw    pmpcfg0, t0

    # ---- 页错误（12/13/15）委托到 S；ecall(9) 不委托 ----
    li      t0, (1<<12)|(1<<13)|(1<<15)
    csrw    medeleg, t0

    # ---- 数据页初值（M 态 bare，两页内容不同，用于判「读的是哪个页」）----
    li      s0, PA_X
    li      t0, VAL_X
    sd      t0, 0(s0)
    li      s0, PA_Y
    li      t0, VAL_Y
    sd      t0, 0(s0)

    # ---- 页表（M 态只建低半区的根/一级；高半区表项留给 S7 用普通 store 写）----
    li      s0, ROOT
    li      t0, PTE_ID1G
    sd      t0, 16(s0)                 # root[2] = 1 GiB 恒等叶
    li      t0, PTE_L1
    sd      t0, 8(s0)                  # root[1] → L1
    sd      zero, 0(s0)                # root[0] = 0
    li      s0, L1
    li      t0, PTE_L0
    sd      t0, 0(s0)                  # L1[0] → L0
    sd      zero, 16(s0)               # L1[2] = 0（S6 用普通 store 填）
    li      s0, L0
    sd      zero, 0(s0)                # L0[0] = 0 → VA_T 初始未映射
    li      s0, L0B
    sd      zero, 0(s0)
    li      s0, L1H
    sd      zero, 0(s0)                # L1h[0]    （S7 写）
    li      s0, L0H2
    sd      zero, 0(s0)
    li      s0, L0H3
    sd      zero, 0(s0)

    # ---- satp = Sv39 | PPN(ROOT) ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT >> 12)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma zero, zero

    # ---- mret → S（MPP=S，SUM/MXR/MPRV=0，menvcfg.PBMTE=0）----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                # MPP = 0
    li      t0, 0x800
    csrs    mstatus, t0                # MPP = 1（S）
    mret

# =============================================================================
# S 态
# =============================================================================
s_entry:
    li      t0, SIG
    li      t1, 0x9e9e9e9e00000000
    sd      t1, 0(t0)                  # w0
    csrr    t1, satp
    sd      t1, 8(t0)                  # w1

    li      s6, 0                      # 最近一次 stval
    li      s7, 0                      # 最近一次 scause
    li      s8, 0                      # S 态 trap 累计
    li      s0, VA_T

    # ---- S1：PTE 无效 → load 13 / store 15 ----
    mv      s10, s8
    ld      a0, 0(s0)                  # → 页错误 13
    addi    t3, s10, 1
    bne     s8, t3, err_inv
    li      t3, 13
    bne     s7, t3, err_inv
    bne     s6, s0, err_inv
    li      t0, SIG
    sd      s7, 16(t0)                 # w2
    sd      s6, 24(t0)                 # w3

    mv      s10, s8
    sd      zero, 0(s0)                # → 页错误 15
    addi    t3, s10, 1
    bne     s8, t3, err_inv
    li      t3, 15
    bne     s7, t3, err_inv
    li      t0, SIG
    sd      s7, 32(t0)                 # w4

    # ---- S2：无效 → 有效(PA_X)，**普通 store** 写 PTE → sfence.vma → 立即访问 ----
    li      t1, L0
    li      t2, PTE_XV
    sd      t2, 0(t1)                  # 普通 store（与 set_pte 同形）
    sfence.vma zero, zero
    mv      s10, s8
    li      t2, VAL_S2
    sd      t2, 0(s0)                  # 紧接 sfence 的第一条访问
    ld      a1, 0(s0)
    bne     a1, t2, err_s2
    li      t0, SIG
    sd      a1, 40(t0)                 # w5
    bne     s8, s10, err_s2

    # ---- S3：改指向 PA_Y（V 一直为 1）→ sfence.vma zero,zero → 必须读到 PA_Y ----
    li      t1, L0
    li      t2, PTE_YV
    sd      t2, 0(t1)
    sfence.vma zero, zero
    ld      a2, 0(s0)
    li      t3, VAL_Y
    bne     a2, t3, err_s3
    li      t0, SIG
    sd      a2, 48(t0)                 # w6

    # ---- S4：改回 PA_X + **VA 粒度** sfence.vma → 立即读回 VAL_S2 ----
    li      t1, L0
    li      t2, PTE_XV
    sd      t2, 0(t1)
    sfence.vma s0, zero
    ld      a3, 0(s0)
    li      t3, VAL_S2
    bne     a3, t3, err_s4
    li      t0, SIG
    sd      a3, 56(t0)                 # w7

    # ---- S5：PTE 置无效 → sfence → 访问必须重新报 13 ----
    li      t1, L0
    sd      zero, 0(t1)
    sfence.vma zero, zero
    mv      s10, s8
    ld      a4, 0(s0)                  # → 页错误 13
    addi    t3, s10, 1
    bne     s8, t3, err_s5
    li      t3, 13
    bne     s7, t3, err_s5
    li      t0, SIG
    sd      s7, 64(t0)                 # w8

    # ---- S6（低半区 kernel 同形）：新零级表 L0B + 叶两条普通 store
    #        → **一次** sfence.vma → 立即访问 ----
    li      t1, L1
    li      t2, PTE_L0B
    sd      t2, 16(t1)                 # L1[2] → L0B（普通 store ①）
    li      t1, L0B
    li      t2, PTE_YV
    sd      t2, 0(t1)                  # L0B[0] → PA_Y（普通 store ②）
    sfence.vma zero, zero              # 只这一次
    li      s1, VA_T2
    ld      a5, 0(s1)
    li      t3, VAL_Y
    bne     a5, t3, err_s6
    li      t0, SIG
    sd      a5, 72(t0)                 # w9

# =============================================================================
# S7：高半区 + kernel 的精确几何（VPN 0x113/0x1F5/0x1F9）与属性
#      三条表项全部用普通 store 写（= pmd_populate_kernel + set_pte），
#      然后**一次** sfence.vma → 立即访问（= fixmap 的书写顺序与 flush 形态）
# =============================================================================
    li      s2, VH2
    li      s3, VH3
    li      s4, ROOT
    li      t5, 0x898                  # root[0x113] 的字节偏移
    add     s4, s4, t5
    li      t2, PTE_L1H
    sd      t2, 0(s4)                  # root[0x113] → L1h（普通 store）
    li      s4, L1H
    li      t2, PTE_L0H2
    sd      t2, 0(s4)                  # L1h[0] → L0h2（普通 store）
    li      t5, 0xFA8                  # L1h[0x1F5] 的字节偏移
    add     s5, s4, t5
    li      t2, PTE_L0H3
    sd      t2, 0(s5)                  # L1h[0x1F5] → L0h3（普通 store）
    li      s4, L0H2
    li      t2, PTE_YV
    sd      t2, 0(s4)                  # L0h2[0] → PA_Y（普通 store）
    li      s4, L0H3
    li      t5, 0xFC8                  # L0h3[0x1F9] 的字节偏移
    add     s5, s4, t5
    li      t2, PTE_YV
    sd      t2, 0(s5)                  # L0h3[0x1F9] → PA_Y（普通 store）
    sfence.vma zero, zero              # 只这一次（= local_flush_tlb_all）

    # ---- S7a：VPN 0x113/0/0 的 4 KB 叶 → 必须读到 PA_Y ----
    mv      s10, s8
    ld      a6, 0(s2)
    li      t3, VAL_Y
    bne     a6, t3, err_vh2
    bne     s8, s10, err_vh2
    li      t0, SIG
    sd      a6, 96(t0)                 # w12

    # ---- S7b：fixmap 槽 VA → PA_Y，PTE 带 G=1，Linux 形态 sfence.vma va,zero ----
    li      t2, PTE_YV_G
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    ld      a6, 0(s3)
    li      t3, VAL_Y
    bne     a6, t3, err_vh3
    bne     s8, s10, err_vh3
    li      t0, SIG
    sd      a6, 104(t0)                # w13

    # ---- S7c：同 VA → PA_X，PTE = PAGE_KERNEL_IO（PBMT=IO，menvcfg.PBMTE=0）----
    #   X-01：PBMTE=0 时 PBMT 是保留字段 ⇒ store 15 / load 13。能报 fault 也证明
    #   `sfence.vma` 后 PTW 用的是刚写下的新 PTE（旧 PTE 指向 PA_Y、访问会成功）。
    li      t2, PTE_XV_KIO
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    sd      zero, 0(s3)                # 写（PBMT=IO 的 PTE）→ 页错误 15
    ld      a7, 0(s3)                  # 读 → 页错误 13
    addi    t3, s10, 2
    bne     s8, t3, err_kio
    li      t3, 13
    bne     s7, t3, err_kio

    # ---- S7d：逐指令对齐内核首访：VA=fixmap(1031)，PA=0x1001_e000，LCR=3 ----
    #   PBMTE=0 ⇒ store 页错误 15（真态 S8d 在 PBMTE=1 下必须成功）
    li      t2, PTE_UART_KIO
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    li      t2, 3                      # UART_LCR_WLEN8
    sb      t2, 3(s3)                  # 与 serial8250_early_out 的 sb a2,0(a1) 同址
    addi    t3, s10, 1
    bne     s8, t3, err_uart
    li      t3, 15
    bne     s7, t3, err_uart

    # ---- 汇总（PBMTE=0 阶段）----
    li      t0, SIG
    sd      s8, 80(t0)                 # w10：trap 总数（期望 6）
    li      t1, L0B
    ld      t2, 0(t1)
    sd      t2, 88(t0)                 # w11：L0B[0]
    li      t3, 6
    bne     s8, t3, err_trapn

    # ---- 回到 M 置 menvcfg.PBMTE=1：OpenSBI 进 S 态前会按 DT 的 svpbmt 置这一位，
    #      所以内核里的 `PBMT=IO` 叶子是**被生效**的（我们的 PBMTE=0 阶段不是内核真态）
    li      a7, 1
    ecall                              # → M：置 PBMTE，mret 回 s_pbmt

# =============================================================================
# S8：PBMTE=1（内核真态）下重复 IO 场景
# =============================================================================
s_pbmt:
    # ---- S8a 对照：PBMT=0 叶子在 PBMTE=1 下必须照常 ----
    li      t2, PTE_YV_G
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    ld      a6, 0(s3)
    li      t3, VAL_Y
    bne     a6, t3, err_pbmt
    bne     s8, s10, err_pbmt

    # ---- S8b：PBMT=IO 叶子（PAGE_KERNEL_IO）→ PA_Y：uncached 写+读回必须一致 ----
    #   注意：uncached 读看不到「还脏在 L1D/L2 的旧写」（PA_Y 的 VAL_Y 是 M 态普通 store
    #   写进去的），所以这里只判「同一条 uncached 通路上的写→读一致」，不判旧值。
    li      t2, PTE_YV_G | PBMT_IO
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    li      t3, 0x5A5A5A5A5A5A5A5A
    sd      t3, 16(s3)
    ld      a6, 16(s3)
    bne     s8, s10, err_kio1
    bne     a6, t3, err_kio1

    # ---- S8c：PBMT=IO 叶子 → PA_X，store/load ----
    li      t2, PTE_XV_KIO
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    li      t3, VAL_S2
    sd      t3, 8(s3)                  # 偏移 8，避开前面的 0 值
    ld      a7, 8(s3)
    bne     s8, s10, err_kio2
    bne     a7, t3, err_kio2

    # ---- S8d：逐指令对齐内核首访（PBMTE=1）：PA=0x1001_e000，sb LCR=3 ----
    li      t2, PTE_UART_KIO
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    li      t2, 3
    sb      t2, 3(s3)
    bne     s8, s10, err_uart1

    # ---- S9：同一 64 B 行里的相邻槽先清零（= kernel 的 clear_fixmap(FIX_PTE) 形态），
    #          再写 earlycon 槽 → VA 粒度 sfence → 立即访问（PBMTE=1 态）----
    li      s4, L0H3
    li      t5, 0xFC0                  # 槽 0x1F8：与 0x1F9 同一个 64 B 行
    add     s4, s4, t5
    sd      zero, 0(s4)                # 邻居槽清零（普通 store）
    sfence.vma zero, zero
    ld      a6, 0(s4)                  # 走一次「邻居槽无效」的负路径（该 VA 必报 13）
    li      t2, PTE_YV_G
    sd      t2, 0(s5)                  # earlycon 槽（普通 store，同一行）
    sfence.vma s3, zero
    mv      s10, s8
    ld      a6, 0(s3)
    bne     s8, s10, err_line
    li      t3, VAL_Y
    bne     a6, t3, err_line

    # ---- S11：N=1 但 PPN[3:0]!=1000 的叶子（Sv39 保留编码）→ 必须页错误 13 ----
    #   本核把 PTE[63] 当 Svnapot 的 N 位（rtl/mmu/openpif_mmu.sv:773/794/812）；
    #   这条同时是「厂商 A 内存类型编码 bit63|bit60 落进来」的判据（见 README §4）。
    li      t2, PTE_YV_G
    li      t3, 1
    slli    t3, t3, 63
    or      t2, t2, t3
    sd      t2, 0(s5)                  # N=1，PPN[3:0]=0x1（非法 NAPOT）
    sfence.vma s3, zero
    mv      s10, s8
    ld      a6, 0(s3)                  # → 页错误 13
    addi    t3, s10, 1
    bne     s8, t3, err_n
    li      t3, 13
    bne     s7, t3, err_n

    # ---- S12：XT 遗留 MT 编码（bits 63|60 = _PAGE_IO_CUST）不是 N 位（A-220）----
    #   PTE[62:60]!=0 ⇒ bit63 是遗留位，按普通 4 KiB 叶子翻译：必须不 trap、可读写。
    li      t2, PTE_YV_G
    li      t3, 1
    slli    t3, t3, 63
    or      t2, t2, t3
    li      t3, 1
    slli    t3, t3, 60
    or      t2, t2, t3                 # = 0x9000_0000_0000_00E7 | PPN<<10（内核 UART PTE 形状）
    sd      t2, 0(s5)
    sfence.vma s3, zero
    mv      s10, s8
    li      t3, VAL_S12
    sd      t3, 8(s3)                  # 写
    ld      a6, 8(s3)                  # 读回（PTE[62:61]=00 ⇒ PBMT=0，cacheable）
    bne     s8, s10, err_xt            # 这一段不得产生任何 trap
    bne     a6, t3, err_xt

    li      a7, 0
    ecall                              # → M（cause 9，a7=0）→ PASS

# =============================================================================
# 错误出口：tohost = (code<<16)|1
# =============================================================================
    .balign 4
err_inv:    li a0, ERR_INV
    j   err_exit
err_s2:     li a0, ERR_S2
    j   err_exit
err_s3:     li a0, ERR_S3
    j   err_exit
err_s4:     li a0, ERR_S4
    j   err_exit
err_s5:     li a0, ERR_S5
    j   err_exit
err_s6:     li a0, ERR_S6
    j   err_exit
err_vh2:    li a0, ERR_VH2
    j   err_exit
err_vh3:    li a0, ERR_VH3
    j   err_exit
err_kio:    li a0, ERR_KIO
    j   err_exit
err_uart:   li a0, ERR_UART
    j   err_exit
err_trapn:  li a0, ERR_TRAPN
    j   err_exit
err_pbmt:   li a0, ERR_PBMT
    j   err_exit
err_kio1:   li a0, ERR_KIO1
    j   err_exit
err_kio2:   li a0, ERR_KIO2
    j   err_exit
err_uart1:  li a0, ERR_UART1
    j   err_exit
err_line:   li a0, ERR_LINE
    j   err_exit
err_n:      li a0, ERR_N
    j   err_exit
err_xt:     li a0, ERR_XT
    j   err_exit
err_exit:
    li      t1, SIG
    sd      s7, 112(t1)                # w14 = 出错前的 scause（诊断用）
    sd      s6, 120(t1)                # w15 = 出错前的 stval（诊断用）
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口：cause 9（S 态 ecall）→ m_done；其余 = 意外陷阱 → FAIL
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    li      t0, 9
    beq     t5, t0, m_ecall
    li      t0, SIG
    sd      t5, 112(t0)                # w14 = 意外 mcause
    slli    a0, t5, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
3:  j       3b

m_ecall:
    li      t0, SIG
    sd      t5, 112(t0)                # w14 = 9
    li      t0, 1
    beq     a7, t0, m_set_pbmt         # a7 == 1：置 menvcfg.PBMTE=1 后回 S
    la      t0, m_done
    csrw    mepc, t0
    li      t0, 0x1800
    csrs    mstatus, t0                # MPP = M
    mret

# ---- a7 == 1：置 menvcfg.PBMTE=1（模拟 OpenSBI 进 S 态前的动作），mret 回 s_pbmt ----
m_set_pbmt:
    li      t0, 1
    slli    t0, t0, 62
    csrs    menvcfg, t0                # PBMTE = 1
    la      t0, s_pbmt
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                # MPP = 0
    li      t0, 0x800
    csrs    mstatus, t0                # MPP = 1（S）
    mret

    .balign 4
m_done:
    li      t0, SIG
    li      t1, 0xf1f1f1f1
    sd      t1, 120(t0)                # w15：M 态收尾标记
    li      t1, 1
    li      t0, TOHOST
    sd      t1, 0(t0)                  # PASS
4:  j       4b

# =============================================================================
# S 态陷阱入口：记录 scause/stval/计数，跳过出错指令（4 字节指令，无 C）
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
