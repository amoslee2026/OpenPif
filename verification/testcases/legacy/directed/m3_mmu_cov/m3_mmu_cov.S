# =============================================================================
# m3_mmu_cov.S —— MMU / PMP / Smepmp 机制定向用例（D-24 机制覆盖）
#
# 目的：按**功能机制**（不是行号）打 MMU/PMP 的边界路径。每段在 README §1 有
#       「机制 → 触发条件 → 指令/CSR 组合 → RTL 落点」的映射。
#
#   S1. Svnapot 64 KiB NAPOT 叶
#       - 零级 16 个表项内容相同（16 个 4KB 页拼成 64KB），PPN[3:0]=1000b
#       - 块内跨 4KB 页边界的 store/load；块尾 0x...FFF8；PA 合成 = PPN 高位 | VPN[0][3:0]
#   S1b. NAPOT 叶的 A/D 按交付态 **Svade**（menvcfg.ADUE=0）：
#       - A=D=0 的 64 KiB NAPOT 页（两个 4 KiB 子页各一个表项）：
#         load ⇒ page fault 13；同区另一 4 KiB 子页 store ⇒ page fault 15
#       - 两次 fault 后两个表项**逐位不变**（A/D 只能由软件置位；Svadu 不在本核 scope）
#       （2026-11-30 `X-03-02` 改写：原版验"硬件置 A、再 store 补 D"，与交付架构冲突）
#   S2. 非叶 PTE 的保留位（U/A/N/PBMT 必须为 0）→ 4 种变体各一次页错误 13
#   S3. mstatus.MXR：X=1/R=0 的叶，load 在 MXR=0 时页错误、MXR=1 时成功
#   S4. Svpbmt 的 menvcfg.PBMTE 门控：PBMT=3（保留）在 PBMTE=1 时页错误；
#       PBMTE=0 时叶子 PBMT 非零本应页错误（X-01），但本段 PTE 带 bit60 的
#       厂商 A 遗留编码（bits[62:60]=111）⇒ `r_xt_mt` 豁免、翻译成功
#   S5. PMP 只读区间（TOR，R=1/W=0）：S 态 load 成功、store → 访问错误 7
#       （M 态同地址 store 成功 —— L=0 表项的 M 态绕过，见 M0）
#   S6. mstatus.TVM=1 的 S 态：csrr satp → 非法指令 2；sfence.vma → 非法指令 2
#   M0. PMP L=0 表项的 M 态绕过（M 态写只读区间成功）
#   M1. mseccfg.MMWP=1：表外地址（无表项命中）M 态 load/store 一律拒绝
#   M2. mseccfg.MML=1（表 19.1）：M 态在「锁定 X-only」表项上 load 被拒，
#       在「锁定 RW」表项上 load/store 通过；仍然是 X-only 页取指
#   M3. 表 19.1 行 1011 / 1101（缺陷 D-A）：M 态两行都必须可读（W=0 → store 拒绝）
#   M4. 真锁定（缺陷 D-B）：mseccfg.RLB 清 0 后 mseccfg 冻结、已锁表项的
#       pmpcfg / pmpaddr 写入被忽略（写忽略，不产生异常）
#
# 内存映射（RAM 1 MiB @ 0x8000_0000，harness 口径）：
#   0x8000_0000 代码（<12KB）        0x80002000 signature（16×8B）
#   0x80001000 tohost               0x8000_3000 MML 段（X-only 页，见 M1/M2）
#   0x8000_4000/5000/6000/7000 根/一级/零级(NAPOT)/零级(杂项)页表
#   0x8001_0000 PMP 表外区（M1/M2 的「无表项命中」目标）
#   0x8002_0000 64 KiB NAPOT 物理区   0x8003_0000 普通数据页
#   0x8004_0000 PMP 只读物理区
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref spec/design/mas_memory.md §3.7/§3.8/§4（MMU/PMP/Smepmp）
# @spec-ref spec/ip/memory_model.md §4.1-§4.6（PMP/NA4/NAPOT/Smepmp）
# @spec-ref spec/ip/scope.md「Svnapot」行（in-scope：64 KiB；A/D 仍 Svade，Svadu out-of-scope）
# @spec-ref spec/ip/memory_model.md §3.4 / §12（A/D 缺失在 ADUE=0 下报 13/15；TLB 命中不查 A/D）
# @spec-ref R3S1 §6.2-§6.4（分页/PMP）、§19.1.4（mseccfg / 表 19.1）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,        0x80002000
    .equ TOHOST,     0x80001000
    .equ MML_CODE,   0x80003000
    .equ ROOT_PT,    0x80004000
    .equ L1_PT,      0x80005000
    .equ L0_NAP,     0x80006000
    .equ L0_MISC,    0x80007000
    .equ L0_NAP2,    0x80008000
    .equ PA_NOMATCH, 0x80013000          # 表外目标（第二阶段 TOR 链之外）
    .equ PA_ROW1011, 0x80011000          # 表 19.1 行 1011 的物理页（D-A）
    .equ PA_ROW1101, 0x80012000          # 表 19.1 行 1101 的物理页（D-A）
    .equ PA_NAP,     0x80020000
    .equ PA_DATA,    0x80030000
    .equ PA_RO,      0x80040000

    .equ VA_NAP,     0x40000000          # 零级 index0..15：64 KiB NAPOT 窗口
    .equ VA_MISC,    0x40200000          # 零级 index0..10：杂项叶/非叶
    .equ VA_NAP2,    0x40400000          # 零级 index5/6：NAPOT + 无 A/D（Svade：软件置位）

    .equ ERR_NL,     1                   # 非叶保留位没有产生页错误
    .equ ERR_NAP,    2                   # NAPOT 数据/PA 合成不符
    .equ ERR_MXR,    3                   # MXR 行为不符
    .equ ERR_PB3,    4                   # PBMT=3（PBMTE=1）未按 PMA 处理（应翻译成功）
    .equ ERR_RO,     5                   # PMP 只读区 load/store 行为不符
    .equ ERR_TVM,    6                   # TVM 拦截面不符
    .equ ERR_PB0,    7                   # PBMTE=0 时 PBMT=3 仍报错
    .equ ERR_MMWP,   8                   # MMWP 表外放行/拒绝不符
    .equ ERR_MML,    9                   # MML 表 19.1 权限不符
    .equ ERR_MBYP,  10                   # L=0 表项的 M 态绕过失效
    .equ ERR_NAPAD, 11                   # NAPOT 叶的 A/D（Svade）判定不符

# =============================================================================
# M 态启动：陷阱向量 / PMP 第一阶段 / 页表 / 数据初值
# =============================================================================
_start:
    li      tp, SIG
    li      s9, 0                        # ecall 续点选择（0=m_cont, 1=m_cont2）

    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0

    # ---- PMP 第一阶段（全 L=0，TOR 三条）----
    #   e0 TOR RWX [0, 0x8004_0000)          代码/签名/页表/NAPOT/普通数据
    #   e1 TOR R   [0x8004_0000, 0x8005_0000) 只读区间（S 态 store 被拒）
    #   e2 TOR RWX [0x8005_0000, 0x8008_0000)
    li      t0, 0x20010000               # 0x8004_0000 >> 2
    csrw    pmpaddr0, t0
    li      t0, 0x20014000               # 0x8005_0000 >> 2
    csrw    pmpaddr1, t0
    li      t0, 0x20020000               # 0x8008_0000 >> 2
    csrw    pmpaddr2, t0
    li      t0, 0x000F090F               # e2=TOR|RWX e1=TOR|R e0=TOR|RWX
    csrw    pmpcfg0, t0

    # ---- 页错误/访问错误委托到 S ----
    li      t0, (1<<1)|(1<<5)|(1<<7)|(1<<12)|(1<<13)|(1<<15)
    csrw    medeleg, t0

    # ---- menvcfg.PBMTE = 1 ----
    li      t0, 1
    slli    t0, t0, 62
    csrs    menvcfg, t0

    # ---- 数据页初值（M 态 bare）----
    li      s0, PA_DATA
    li      t0, 0x0123456789abcdef
    sd      t0, 0(s0)
    li      s0, PA_RO
    li      t0, 0xdeadbeefcafebabe
    sd      t0, 0(s0)

    # ---- 页表 ----
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf   # root[2]：1 GiB 恒等叶（代码/签名/tohost）
    sd      t0, 16(s0)
    li      t0, (0x80005 << 10) | 0x01   # root[1]：非叶 → 一级页表
    sd      t0, 8(s0)
    sd      zero, 0(s0)

    li      s1, L1_PT
    li      t0, (0x80006 << 10) | 0x01   # L1[0] → 零级 NAPOT 页表
    sd      t0, 0(s1)
    li      t0, (0x80007 << 10) | 0x01   # L1[1] → 零级杂项页表
    sd      t0, 8(s1)
    li      t0, (0x80008 << 10) | 0x01   # L1[2] → 零级 NAPOT 页表（A/D 版本）
    sd      t0, 16(s1)

    # 零级 NAPOT 页表 2：index5/6 两个 4 KiB 子页同属一个 64 KiB NAPOT 区，
    # 都**不带 A/D**（交付态 Svade：A/D 由软件置位，本用例验 fault 路径）
    li      s2, L0_NAP2
    li      t0, (0x80058 << 10) | 0x07   # PPN=0x80058（64K 基址 0x8005_0000），V|R|W
    li      t1, 1
    slli    t1, t1, 63
    or      t0, t0, t1                   # N=1
    sd      t0, 40(s2)                   # [5]
    sd      t0, 48(s2)                   # [6]（同区另一 4 KiB 子页）

    # 零级 NAPOT 页表：16 个表项内容相同（Svnapot 要求），PPN[3:0]=1000b
    li      s2, L0_NAP
    li      t0, (0x80028 << 10) | 0xc7   # PPN=0x80028（64K 基址 0x8002_0000）
    li      t1, 1
    slli    t1, t1, 63
    or      t0, t0, t1                   # N=1
    li      t3, 0
1:  slli    t4, t3, 3
    add     t4, s2, t4
    sd      t0, 0(t4)
    addi    t3, t3, 1
    li      t5, 16
    bne     t3, t5, 1b

    # 零级杂项页表
    li      s2, L0_MISC
    li      t0, 0x11                     # [0] 非叶 + U（保留）→ 页错误
    sd      t0, 0(s2)
    li      t0, (1<<63)|0x01             # [1] 非叶 + N（保留）→ 页错误
    sd      t0, 8(s2)
    li      t0, 0x41                     # [2] 非叶 + A（保留）→ 页错误
    sd      t0, 16(s2)
    li      t0, (1<<61)|0x01             # [3] 非叶 + PBMT（保留）→ 页错误
    sd      t0, 24(s2)
    li      t0, (0x80030 << 10) | 0xc9   # [8] X=1/R=0 叶（MXR 测试）→ PA_DATA
    sd      t0, 64(s2)
    li      t0, (0x80030 << 10) | 0xc7   # [9] PBMT=3（PBMTE 门控测试）
    li      t1, 3
    slli    t1, t1, 61
    or      t0, t0, t1                   # bits[62:61]=11
    li      t1, 1
    slli    t1, t1, 60
    or      t0, t0, t1                   # bit60=1 ⇒ XT 遗留 _PAGE_PMA_CUST（A-216 放行档；
                                         # 仅 PBMT=3 无 bit60 才是保留编码 ⇒ 13，见 m3_cov C7）
    sd      t0, 72(s2)
    li      t0, (0x80040 << 10) | 0xc7   # [10] 普通叶 → PA_RO（PMP 只读区）
    sd      t0, 80(s2)

    # ---- M0：L=0 表项的 M 态绕过（同地址 M 态 store 必须成功）----
    li      s0, PA_RO
    li      t0, 0x1122334455667788
    sd      t0, 8(s0)
    ld      a0, 8(s0)
    bne     a0, t0, err_mbyp

    # ---- satp = Sv39 | 根表 ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0

    # ---- 进入 S 态 ----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态第一阶段：NAPOT / 非叶保留位 / MXR / PBMT=3 / PMP 只读区
# =============================================================================
s_entry:
    sfence.vma zero, zero                # 全量失效（TVM=0 的正常路径）

    # ---- S1：Svnapot 64 KiB NAPOT 叶 ----
    li      s0, VA_NAP                   # 块首
    li      t0, 0x1111222233334444
    sd      t0, 0(s0)
    ld      a0, 0(s0)
    xor     s2, a0, t0
    li      s0, VA_NAP+0x0FF8            # 第一个 4KB 页尾（跨页前的最后一笔）
    li      t0, 0x5555666677778888
    sd      t0, 0(s0)
    ld      a0, 0(s0)
    xor     s2, s2, a0
    xor     s2, s2, t0
    li      s0, VA_NAP+0x1100            # 第二个 4KB 页（同 64K 块、不同表项）
    li      t0, 0x9999aaaabbbbcccc
    sd      t0, 0(s0)
    ld      a0, 0(s0)
    xor     s2, s2, a0
    xor     s2, s2, t0
    li      s0, VA_NAP+0xFFF8            # 64K 块最后一笔
    li      t0, 0xddddeeeeffff0001
    sd      t0, 0(s0)
    ld      a0, 0(s0)
    xor     s2, s2, a0
    xor     s2, s2, t0
    sd      s2, 0(tp)                    # w0（期望 0）
    bne     s2, zero, err_nap
    # PA 合成校验：VA_NAP+0x1100 → PA 0x8002_1100（PPN 低位来自 VPN[0][3:0]）
    li      s0, 0x80021100
    ld      a0, 0(s0)
    sd      a0, 8(tp)                    # w1
    li      t0, 0x9999aaaabbbbcccc
    bne     a0, t0, err_nap

    # ---- S1b：NAPOT 叶的 A/D 按**交付态 Svade**（menvcfg.ADUE=0）-----------
    #   交付契约（spec/ip/memory_model.md §3.4/§12 + I-244）：ADUE=0 时叶子 PTE 的
    #   A=0（任意访问）或 D=0（写类访问）⇒ 直接 page fault 13/15，硬件**不**写 PTE；
    #   Svadu（硬件置位）不在本核 scope。NAPOT 叶与 4 KiB 叶同口径，且区内 16 个
    #   4 KiB 子页共享同一 PTE ⇒ 任一子页 fault 后该 PTE 必须逐位不变。
    #   w15 = {store 的 cause, load 的 cause} = 0x0F0D。
    li      s1, L0_NAP2+40
    ld      s3, 0(s1)                    # index5 原 PTE（逐位比对）
    li      s2, L0_NAP2+48
    ld      s5, 0(s2)                    # index6 原 PTE
    li      s7, 0                        # 先清：若非 fault，下面的比较会失败
    li      s0, VA_NAP2+0x5000           # 区内 index5 子页
    ld      a0, 0(s0)                    # A=0 ⇒ 期望 page fault 13
    sd      s7, 120(tp)                  # w15 低半：load 的 cause
    li      t0, 13
    bne     s7, t0, err_napad
    li      s7, 0
    li      t0, 0x33445566778899aa
    li      s0, VA_NAP2+0x6000           # 同区**另一** 4 KiB 子页（index6）
    sd      t0, 0(s0)                    # D=0（且 A=0）⇒ 期望 page fault 15
    slli    t1, s7, 8
    ld      a2, 120(tp)
    or      a2, a2, t1
    sd      a2, 120(tp)                  # w15 = {15, 13} = 0x0F0D
    li      t0, 15
    bne     s7, t0, err_napad
    li      t0, 0x0f0d
    bne     a2, t0, err_napad
    ld      a1, 0(s1)                    # 两个子页的 PTE 都不得被改写
    bne     a1, s3, err_napad
    ld      a1, 0(s2)
    bne     a1, s5, err_napad
    # 软件按 Svade 置位后，同一页必须翻译成功且 PA 合成仍满足 PA[11:0]==VA[11:0]
    ori     s3, s3, 0xc0                 # 软件置 A|D（Svade 的标准做法）
    sd      s3, 0(s1)
    sd      s3, 0(s2)
    sfence.vma zero, zero
    li      s0, VA_NAP2+0x6000
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)                    # 软件置 A|D 后应可写
    li      s0, 0x80056000               # 恒等别名：PA = {ppn[27:4], vpn[3:0], off}
    ld      a0, 0(s0)                    # 断言 PA[11:0]==VA[11:0] 不变量
    bne     a0, t0, err_napad

    # ---- S2：非叶 PTE 的保留位（U / N / A / PBMT）----
    li      a4, 0
    li      s0, VA_MISC
    ld      a0, 0(s0)
    or      a4, a4, s7
    li      s0, VA_MISC+0x1000
    ld      a0, 0(s0)
    slli    t0, s7, 8
    or      a4, a4, t0
    li      s0, VA_MISC+0x2000
    ld      a0, 0(s0)
    slli    t0, s7, 16
    or      a4, a4, t0
    li      s0, VA_MISC+0x3000
    ld      a0, 0(s0)
    slli    t0, s7, 24
    or      a4, a4, t0
    sd      a4, 16(tp)                   # w2（期望 0x0d0d0d0d）
    li      t0, 0x0d0d0d0d
    bne     a4, t0, err_nl

    # ---- S3：mstatus.MXR ----
    li      s0, VA_MISC+0x8000           # X=1/R=0 叶
    li      s7, 0
    ld      a0, 0(s0)                    # MXR=0 → 页错误 13
    sd      s7, 24(tp)                   # w3
    li      t0, 13
    bne     s7, t0, err_mxr
    li      t0, (1<<19)                  # sstatus.MXR = 1
    csrs    sstatus, t0
    ld      a1, 0(s0)                    # 现在应当成功
    li      t0, (1<<19)
    csrc    sstatus, t0
    sd      a1, 32(tp)                   # w4
    li      t0, 0x0123456789abcdef
    bne     a1, t0, err_mxr

    # ---- S4：PBMT=3 + bit60（厂商 A 遗留 `_PAGE_PMA_CUST`，bits[62:60]=111）----
    # A-216/A-220：Linux 在 alternatives patching 之前建的 trampoline 页表必然带这三位，
    # 报 fault 会让内核 csrw satp 后首条取指死循环（boot 实测）。故 bit60 与
    # bit62/61/63 同现的 **XT 遗留编码**由 `r_xt_mt` 豁免、按 PMA 处理、翻译成功；
    # **不带 bit60 的 PBMT=3** 仍是保留编码 ⇒ 13（`m3_cov` C7；本段 PTE 已带 bit60）。
    # X-01（2026-12-07）后，PBMTE=0 的**普通**叶子 PBMT≠0 也判 13，XT 编码仍是例外。
    li      s0, VA_MISC+0x9000
    ld      a0, 0(s0)                    # 必须成功且读到 PA_DATA 的值
    sd      a0, 40(tp)                   # w5（期望 0x0123456789abcdef）
    li      t0, 0x0123456789abcdef
    bne     a0, t0, err_pb3

    # ---- S5：PMP 只读区间（PTE 允许写，PMP 拒绝）----
    li      s0, VA_MISC+0xA000
    ld      a0, 0(s0)                    # load 允许
    sd      a0, 48(tp)                   # w6
    li      t0, 0xdeadbeefcafebabe
    bne     a0, t0, err_ro
    li      s7, 0
    sd      zero, 0(s0)                  # store → 访问错误 7
    sd      s7, 56(tp)                   # w7（期望 7）
    li      t0, 7
    bne     s7, t0, err_ro

    ecall                                # → M（cause 9，s9=0）

# =============================================================================
# M 态中继 1：清 PBMTE、置 TVM，再回 S
# =============================================================================
m_cont:
    li      t0, 1
    slli    t0, t0, 62
    csrc    menvcfg, t0                  # PBMTE = 0
    li      t0, (1<<20)
    csrs    mstatus, t0                  # mstatus.TVM = 1
    li      s9, 1
    la      t0, s_entry2
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态第二阶段：TVM=1 的拦截 + PBMTE=0 时 PBMT=3 被忽略
# =============================================================================
s_entry2:
    li      s7, 0
    csrr    t0, satp                     # TVM=1 → 非法指令 2
    sd      s7, 80(tp)                   # w10
    li      t0, 2
    bne     s7, t0, err_tvm
    li      s7, 0
    sfence.vma zero, zero                # TVM=1 → 非法指令 2
    sd      s7, 88(tp)                   # w11
    li      t0, 2
    bne     s7, t0, err_tvm

    li      s7, 0
    li      s0, VA_MISC+0x9000
    ld      a0, 0(s0)                    # PBMTE=0 + XT 编码（bit60 同现）→ 豁免，翻译成功
    sd      s7, 64(tp)                   # w8（期望 0）
    bne     s7, zero, err_pb0
    sd      a0, 72(tp)                   # w9
    li      t0, 0x0123456789abcdef
    bne     a0, t0, err_pb0

    ecall                                # → M（cause 9，s9=1）

# =============================================================================
# M 态中继 2：第二阶段 PMP（锁定表项）+ 跳进 X-only 页
#   e0 TOR RW [0, 0x8000_3000)            代码/签名/tohost
#   e1 TOR X  [0x8000_3000, 0x8000_4000)  本用例的 .mml 段（X-only）
#   e2 TOR RW [0x8000_4000, 0x8001_0000)  页表
#   0x8001_0000 起无表项（MMWP / MML 的表外目标）
#   RLB=1：允许在锁定表项存在时继续编辑（RTL 与 ISS 同口径）
# =============================================================================
m_cont2:
    # ---- 真锁定场景的准备顺序（缺陷 D-B 的关键约束）----
    #   1) RLB 只能在「尚无 L=1 表项」时置 1；一旦 RLB=0 且存在 L=1，
    #      mseccfg 整体冻结（只能硬复位），RLB 也不能再置位；
    #   2) MML/MMWP 是「置 1 后粘滞」，且同样受上面的冻结约束，
    #      所以它们必须在写 L=1 之前/之后、清 RLB 之前置好。
    #   本段顺序：RLB=1 → 预填 → 写 TOR 链（L=1）→ 进 .mml 置 MMWP/MML
    #   → ... → 最后清 RLB 进入真锁定并验证「写被忽略」。
    li      t0, 4
    csrw    mseccfg, t0                  # mseccfg.RLB = 1（此刻无 L=1，允许）
    # D-A 两行的物理页预填（此时第一阶段 PMP 还是 L=0 RWX，M 态可直接写）
    li      s0, PA_ROW1011
    li      t0, 0x0badc0de12345678
    sd      t0, 0(s0)
    li      s0, PA_ROW1101
    li      t0, 0x0feedface87654321
    sd      t0, 0(s0)

    # ---- 第二阶段 TOR 链（e0/e1/e2/e4/e5 全部 L=1）----
    #   e0 [0,           0x8000_3000) L,TOR,RWX  代码/签名/tohost/数据
    #   e1 [0x8000_3000, 0x8000_4000) L,TOR,X    .mml（X-only，本段从这取指）
    #   e2 [0x8000_4000, 0x8001_0000) L,TOR,RW   页表
    #   e3 A=OFF（只提供 e4 的 TOR 下界）
    #   e4 [0x8001_1000, 0x8001_2000) L,TOR,W|X  表 19.1 行 1011
    #   e5 [0x8001_2000, 0x8001_3000) L,TOR,R|X  表 19.1 行 1101
    #   0x8001_3000 起无表项（MMWP / MML 的表外目标）
    li      t0, 0x20000C00               # 0x8000_3000 >> 2
    csrw    pmpaddr0, t0
    li      t0, 0x20001000               # 0x8000_4000 >> 2
    csrw    pmpaddr1, t0
    li      t0, 0x20004000               # 0x8001_0000 >> 2
    csrw    pmpaddr2, t0
    li      t0, 0x20004400               # 0x8001_1000 >> 2（e4 下界）
    csrw    pmpaddr3, t0
    li      t0, 0x20004800               # 0x8001_2000 >> 2
    csrw    pmpaddr4, t0
    li      t0, 0x20004C00               # 0x8001_3000 >> 2
    csrw    pmpaddr5, t0
    li      t0, 0x00008D8E008B8C8F       # e5=1101 e4=1011 e3=OFF e2=RW e1=X e0=RWX
    csrw    pmpcfg0, t0
    la      t0, mml_entry
    jalr    zero, 0(t0)

# =============================================================================
# 错误出口：tohost = (1<<16) | code
# =============================================================================
    .balign 4
err_nl:      li a0, ERR_NL
    j   err_exit
err_nap:     li a0, ERR_NAP
    j   err_exit
err_mxr:     li a0, ERR_MXR
    j   err_exit
err_pb3:     li a0, ERR_PB3
    j   err_exit
err_ro:      li a0, ERR_RO
    j   err_exit
err_tvm:     li a0, ERR_TVM
    j   err_exit
err_pb0:     li a0, ERR_PB0
    j   err_exit
err_mmwp:    li a0, ERR_MMWP
    j   err_exit
err_mml:     li a0, ERR_MML
    j   err_exit
err_mbyp:    li a0, ERR_MBYP
    j   err_exit
err_napad:   li a0, ERR_NAPAD
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    # 退出前关分页（见 m3_fault 同注）：A-230 让超级页属性取页基址段，
    # DRAM 段的 cacheable 属性会把 tohost 写吞进 L1D ⇒ harness 看不到。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      a0, 0(t0)
6:  j       6b

# =============================================================================
# M 态陷阱入口
#   cause 9（S 态 ecall）：按 s9 选续点
#   其余：记录 mcause 到 s7，跳过出错指令
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    mv      s7, t5
    li      t0, 9
    beq     t5, t0, m_ecall
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
m_ecall:
    beq     s9, zero, 1f
    la      t0, m_cont2
    j       2f
1:  la      t0, m_cont
2:  csrw    mepc, t0
    li      t1, 0x1800
    csrs    mstatus, t1                  # MPP = M（续点自己重设）
    mret

# =============================================================================
# S 态陷阱入口：记录 scause 到 s7，跳过出错指令
# =============================================================================
    .balign 4
s_handler:
    csrr    t5, scause
    csrr    t6, sepc
    mv      s7, t5
    addi    t6, t6, 4
    csrw    sepc, t6
    sret

# =============================================================================
# M1/M2：锁定表项 + MMWP / MML（位于 0x8000_3000 的 X-only 页）
# =============================================================================
    .section .mml, "ax"
mml_entry:
    # RLB=1：锁定表项仍可编辑（手册「RLB=1 时已锁表项可满足条件重配」）
    # MMWP 必须在「L=1 存在且 RLB 清 0」之前置位，否则 mseccfg 已冻结（D-B）。
    li      t0, 6                        # {RLB, MMWP}
    csrw    mseccfg, t0
    csrr    a2, mseccfg                  # 断言 RLB/MMWP 真的落盘（RLB 只能在无 L=1 时置 1）
    li      t0, 6
    bne     a2, t0, mml_err
    li      t0, 0x00008D8E008B8C8B       # e0 去掉 X（此后取指只在 e1）
    csrw    pmpcfg0, t0
    csrr    a1, pmpcfg0
    # 交付 WARL（`rtl/csr/openpif_pmp.sv`：`R=0&W=1` 在 **MML=0** 时归一为 `R=0&W=0`，
    # 同 ACT `PMP_ClearPermissions` 口径）⇒ 本次写入的 e2=0x8E(L|TOR|W|X) 读回 0x8C。
    # 行 1011 的合法保留见 M3（在 MML=1 之后写）。
    li      t0, 0x00008D8C008B8C8B
    bne     a1, t0, mml_err              # RLB=1 ⇒ 已锁表项仍可重配（归一后逐位相符）
    la      t0, mml_trap
    csrw    mtvec, t0

    # ---- M1：mseccfg.MMWP = 1（表外一律拒绝）----
    li      s3, 0
    li      s0, MML_CODE
    li      s7, 0
    ld      a0, 0(s0)                    # 锁定 X-only 表项：M 态不可读 → 5
    or      s3, s3, s7
    li      s0, MML_CODE+0xFF0
    sd      zero, 0(s0)                  # 锁定 X-only 表项：M 态不可写 → 7
    slli    t0, s7, 8
    or      s3, s3, t0
    li      s0, PA_NOMATCH
    ld      a0, 0(s0)                    # 表外 + MMWP → 5
    slli    t0, s7, 16
    or      s3, s3, t0
    sd      zero, 0(s0)                  # 表外 + MMWP → 7
    slli    t0, s7, 24
    or      s3, s3, t0
    sd      s3, 96(tp)                   # w12（期望 0x07050705）
    li      t0, 0x07050705
    bne     s3, t0, mml_err
    # 锁定 RW 表项：M 态读写都通过
    li      t0, 0x1111111122222222
    sd      t0, 112(tp)                  # w14（e0 RW 区间）
    ld      a1, 112(tp)
    bne     a1, t0, mml_err
    li      s0, ROOT_PT
    ld      a0, 0(s0)                    # e2 RW 区间可读

    # ---- M2：mseccfg.MML = 1（表 19.1）----
    li      t0, 5                        # {RLB, MML}
    csrw    mseccfg, t0
    # MML=1 下的重写（两件事，逐项说明见 `MML-PMP-EXIT` 台账行）：
    #  ① 行 1011（e4 = L|TOR|R=0,W=1,X=1）只在 **MML=1** 下才是表 19.1 的合法行；MML=0
    #     期间写入会被交付 WARL 归一（`rtl/csr/openpif_pmp.sv`：`R=0&W=1 & !MML ⇒ 清 W`，
    #     同 ACT `PMP_ClearPermissions`）⇒ 必须重写一次，M3 的「行 1011 M 可读」才成立。
    #  ② e0 由行 1111（L|TOR|R|W|X ⇒ 表 19.1 语义 **M 只可读**）改为行 1110
    #     （L|TOR|R|W ⇒ M 可读可写、无取指）：进入 MML 段后代码只从 e1（X-only）取，
    #     而 tohost/signature 的**写**都在 e0 区间；行 1111 会让本段后半所有 M 态 store
    #     报 access fault(7)，出口的 tohost 写永远到不了 AXI。
    #  布局（byte0=e0 … byte7=e7）：e0=0x8B(r1110) e1=0x8C(r1001) e2=0x8B(r1110)
    #     e3=OFF e4=0x8E(r1011) e5=0x8D(r1101) e6/e7=0
    li      t0, 0x00008D8E008B8C8B
    csrw    pmpcfg0, t0
    li      s3, 0
    li      s0, ROOT_PT
    ld      a0, 0(s0)                    # 锁定 RW 表项（行 1110）：M 可读
    li      t0, 0x2222333344445555
    sd      t0, 112(tp)                  # 锁定 RW 表项：M 可写
    ld      a1, 112(tp)
    bne     a1, t0, mml_err
    li      s0, MML_CODE
    li      s7, 0
    ld      a0, 0(s0)                    # 锁定 X-only 表项（行 1001）：M 不可读 → 5
    or      s3, s3, s7
    li      s0, PA_NOMATCH
    ld      a0, 0(s0)                    # 表外 + MML → 5
    slli    t0, s7, 16
    or      s3, s3, t0
    sd      s3, 104(tp)                  # w13（期望 0x00050005）
    li      t0, 0x00050005
    bne     s3, t0, mml_err

    # ---- M3：表 19.1 行 1011 / 1101（D-A）----
    #   行 1011（L=1,R=0,W=1,X=1）：M 可读可执行，S/U 仅可执行；
    #   行 1101（L=1,R=1,W=0,X=1）：M 可读可执行，S/U access exception。
    #   两行的 M.r 曾因「公式实现」被判为 0（缺陷 D-A）；这里 M 读必须成功。
    li      s0, PA_ROW1011
    ld      a0, 0(s0)
    li      t0, 0x0badc0de12345678
    bne     a0, t0, mml_err
    li      s0, PA_ROW1101
    ld      a1, 0(s0)
    li      t0, 0x0feedface87654321
    bne     a1, t0, mml_err
    xor     a2, a0, a1
    sd      a2, 0(tp)                    # w0（两行数据折叠，signature 比对）
    li      s7, 0
    li      s0, PA_ROW1011
    sd      zero, 0(s0)                  # 行 1011：W=0 → store access fault 7
    li      t0, 7
    bne     s7, t0, mml_err
    li      s7, 0
    li      s0, PA_ROW1101
    sd      zero, 0(s0)                  # 行 1101：W=0 → store access fault 7
    bne     s7, t0, mml_err

    # ---- M4：真锁定（RLB 清 0 ⇒ mseccfg 冻结、已锁表项不可改）----
    li      t0, 3                        # {MML, MMWP}，RLB=0
    csrw    mseccfg, t0
    csrr    a1, mseccfg
    li      t0, 3
    bne     a1, t0, mml_err              # RLB 已清，MML/MMWP 粘滞保持
    csrw    pmpcfg0, zero                # 已锁表项：pmpcfg 写必须被忽略
    csrr    a2, pmpcfg0
    sd      a2, 64(tp)                   # w8（期望 0x00008D8E008B8C8B）
    li      t0, 0x00008D8E008B8C8B
    bne     a2, t0, mml_err
    csrw    pmpaddr4, zero               # 已锁表项：pmpaddr 写必须被忽略
    csrr    a3, pmpaddr4
    li      t0, 0x20004800
    bne     a3, t0, mml_err
    li      t0, 4                        # 冻结后不能再置 RLB
    csrw    mseccfg, t0
    csrr    a4, mseccfg
    li      t0, 3
    bne     a4, t0, mml_err
    slli    a4, a4, 40
    or      a4, a4, a3
    sd      a4, 88(tp)                   # w11（{mseccfg, pmpaddr4}）
    # 锁定后权限不变：X-only 读仍 5；行 1101 仍可读
    li      s7, 0
    li      s0, MML_CODE
    ld      a0, 0(s0)
    li      t0, 5
    bne     s7, t0, mml_err
    li      s0, PA_ROW1101
    ld      a0, 0(s0)
    li      t0, 0x0feedface87654321
    bne     a0, t0, mml_err

    li      t1, 1
    # 退出前关分页（见 m3_fault 同注）：A-230 让超级页属性取页基址段，
    # DRAM 段的 cacheable 属性会把 tohost 写吞进 L1D ⇒ harness 看不到。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      t1, 0(t0)
7:  j       7b

mml_err:
    li      a0, 0xBAD
    slli    a0, a0, 16
    ori     a0, a0, 1
    # 退出前关分页（见 m3_fault 同注）：A-230 让超级页属性取页基址段，
    # DRAM 段的 cacheable 属性会把 tohost 写吞进 L1D ⇒ harness 看不到。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      a0, 0(t0)
8:  j       8b

    .balign 4
mml_trap:
    csrr    t5, mcause
    csrr    t6, mepc
    mv      s7, t5
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
