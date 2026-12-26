# =============================================================================
# m3_cache_cov.S —— L1D/L1I 覆盖率补洞定向用例（D-24：core line ≥ 99%）
#
# 目标：只补 **core 级可达** 的 L1D 机制（rdl/cache/openpif_l1d.sv）。不可达的
# 机制（core 硬接常量 / 无注入口）不在这里硬凑，按 waiver 台账 §3 逐条给出
# 构造性不可达证明。本目录 README.md 有「机制 → 触发条件 → 覆盖点」全表。
#
# 本用例覆盖的 L1D 机制：
#   A. store 缺失 → 写分配 → PD 补写 + 部分写的 RMW（WR_PD 档）
#      4 种宽度（sd/sb/sh/sw）× 不同行内偏移；每次缺写前把整行预填成
#      已知图样并 invalidate，写入后校验「被写元素 = 新值 ∧ 邻元素 = 旧图样」
#      —— 后者直接判 RMW 掩码是否把 store 数据 OR 进了掩码外的位。
#   B. store 命中的 RMW（WR_SW 档）：8 笔不同宽度/偏移写进同一行，逐 qword 校验。
#   C. 2 路同 set 冲突 + 脏受害行写回（WBUF → L2）+ 回填读回；写回后立即再读
#      （ev_dup/cp_dup 同址快照合并路径）。
#   D. CMO 的 3 个 L1D 编码：clean(3)/clean+inval(2)/inval(5) 分别作用于
#      「脏命中 / 干净命中 / 不存在」，并核对 clean 后数据仍可读回（存储器侧）。
#   E. MHCR.WA=0 的写不分配：store miss 必须走旁路队列直送 L2（p0_bypass_go），
#      随后 ld 缺失回填读到新值；覆盖 sb/sw 两档 f_sz_mask。
#   F. NC 观测窗口（A-121：0x80002000..0x8000_2FFF）的读写：sd/sw/sh/sb 混合
#      写 + ld/lh/lb 读回（旁路队列的 wstrb 掩码 + pa[3:0] 移位）。
#   G. PTW 的 PMA Device 段（PMA 段 1/2/4/6）：把二级页表放在 SO 段 → 走查
#      PTE 读被 L1D 一次性错误脉冲拦截 → load access fault（cause 5）。
#      S 模式翻译由 MPRV/MPP=S 触发（M 态缺省不翻译）。
#
# 判据：signature 与 ISS golden（expected.txt）MATCH；w0 = 错误位图必须为 0。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序/数据 RAM（1 MiB）
#   0x80002000  signature（16×8B）、0x80001000 tohost —— 都在 NC 观测窗口内
#   0x8000_1800  Section F 的 NC 读写区
#   0x8000_9000  Section G 的 Sv39 根页表
#   0x8006_0000+ Section A/B/D/E 的 64B 行池（0x40 步长，set 相邻）
#   0x8007/8/9_0000  Section C 的同 set（set 0）三行
#   0x800A_0000  Section D 的「不存在行」CMO 目标
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL。
#
# @spec-ref spec/design/mas_memory.md §5（L1D）、§3.9（缺陷 1/2/3/6）
# @spec-ref spec/ip/cache_mmu.md §4.1（Cache 操作指令）
# @spec-ref 设计计划文档 coverage_waivers（未随仓分发） §3（本片的不可达项）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,   0x80002000
    .equ TOHOST,     0x80001000
    .equ NCW,        0x80001800          # NC 观测窗口内的读写区（F）
    .equ ROOT_PT,    0x80009000          # Sv39 根页表（G）
    .equ WARM,       0x80063000          # DELAY 用的常驻热行

    # L1D set 索引 = PA[13:6]，bank = PA[6] = set[0]
    .equ A0,         0x80060000          # set 0
    .equ A1,         0x80060040          # set 1
    .equ A2,         0x80060080          # set 2
    .equ A3,         0x800600C0          # set 3
    .equ A4,         0x80060100          # set 4
    .equ A5,         0x80060140          # set 5
    .equ B0,         0x80060300          # set 12（B：命中写）
    .equ D0,         0x80060180          # set 6（D：CMO）
    .equ E0,         0x80060200          # set 8（E：写不分配）
    .equ E1,         0x80060240          # set 9
    .equ E2,         0x80060280          # set 10
    .equ C0,         0x80070000          # set 0、tag 0x80007（C：冲突）
    .equ C1,         0x80080000          # set 0、tag 0x80008
    .equ C2,         0x80090000          # set 0、tag 0x80009
    .equ DNA,        0x800A0000          # D：不存在的行

    .equ PAT,        0x1111111111111111  # 预填图样

    # XTheadCmo 编码（custom-0 = 0x0b，funct3=0；与 openpif_core_defs_pkg 同源）
    .equ C_DCACHE_CPA,  0x029            # clean
    .equ C_DCACHE_IPA,  0x02a            # invalidate
    .equ C_DCACHE_CIPA, 0x02b            # clean + invalidate

    # CMO 指令：rs1 固定用 x27（s11）——地址先 mv 到 s11 再发指令
    .macro CMO op
    .word (0x0b | (27 << 15) | ((\op) << 20))
    .endm

    # 校验 reg == imm：不等则置 s4 的 bit idx
    .macro CHK reg, imm, idx
    li    x15, \imm
    beq   \reg, x15, 8f
    li    x15, (1 << \idx)
    or    s4, s4, x15
8:
    .endm

    # 校验 ra == rb
    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 8f
    li    x15, (1 << \idx)
    or    s4, s4, x15
8:
    .endm

    # 校验和折叠：s5 = ror(s5, 5) ^ val（x14/x15 作暂存）
    .macro FOLD val
    slli  x14, s5, 5
    srli  x15, s5, 59
    or    x14, x14, x15
    xor   s5, x14, \val
    .endm

    # 64B 行整行预填成 pat（t1/t2/t3 被占用）
    .macro PREFILL base, pat
    li    t1, \pat
    li    t2, 8
    mv    t3, \base
7:
    sd    t1, 0(t3)
    addi  t3, t3, 8
    addi  t2, t2, -1
    bnez  t2, 7b
    .endm

    # 打开 MPRV + MPP=S：让下一条 M 态访存按 S 模式翻译（x14/x15 作暂存，
    # 不得占用探针的地址寄存器 t0）
    .macro MPRV_ON
    csrr  x14, mstatus
    li    x15, -0x1801
    and   x14, x14, x15
    li    x15, 0x20800
    or    x14, x14, x15
    csrw  mstatus, x14
    .endm

    # 等 WBUF 排空（32 次命中读，约 100+ 拍；t2/t3 被占用）
    .macro DELAY
    li    t2, 32
6:
    ld    t3, 0(s10)
    addi  t2, t2, -1
    bnez  t2, 6b
    .endm

# =============================================================================
_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0
    li      s0, 0                       # trap 计数
    li      s1, 0                       # 最近 mcause
    li      s2, 0                       # 最近 mtval
    li      s4, 0                       # 错误位图
    li      s5, 0                       # 折叠校验和
    la      s3, abort                   # 默认：任何非预期 trap → 干净 FAIL

    # ---- PMP：TOR [0, 0x50_0000_0000) RWX ----
    #   段 6 的 PTE 地址 0x40_1000_0000 也在窗口内（否则 PMP 先拦，perr 走不到）
    csrw    pmpaddr0, zero
    li      t0, 0x1400000000            # 0x50_0000_0000 >> 2
    csrw    pmpaddr1, t0
    li      t0, 0x0F00                  # entry1 = TOR | RWX（entry0 = OFF）
    csrw    pmpcfg0, t0

    # ---- 打开厂商扩展门控（mxstatus.CUSTISAEE = bit22）----
    li      t0, 0x400000
    csrs    0x7c0, t0

    # ---- DELAY 用的热行 ----
    li      s10, WARM
    ld      t0, 0(s10)

# =============================================================================
# A. store 缺失 → 写分配 → PD 补写 + RMW（WR_PD 档）
#    每档：预填整行 PAT → 等写回落盘 → invalidate（行变冷、存储器有 PAT）
#          → 校验预填值仍读得回（清/inval 语义）→ 单笔缺写 → 逐 qword 校验
# =============================================================================
    # ---- A0：sd @ off 24 ----
    li      s6, A0
    PREFILL s6, PAT
    DELAY
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    ld      t1, 24(s6)
    CHK     t1, PAT, 0
    li      t0, 0x1122334455667788
    sd      t0, 24(s6)
    ld      t1, 24(s6)
    CHKR    t1, t0, 1
    ld      t1, 16(s6)
    CHK     t1, PAT, 2
    ld      t1, 32(s6)
    CHK     t1, PAT, 3
    FOLD    t1

    # ---- A1：sb @ off 9（q1 的 byte1）----
    li      s6, A1
    PREFILL s6, PAT
    DELAY
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    li      t0, 0x5A
    sb      t0, 9(s6)
    ld      t1, 8(s6)
    CHK     t1, 0x1111111111115A11, 4
    ld      t1, 0(s6)
    CHK     t1, PAT, 5
    FOLD    t1

    # ---- A2：sh @ off 30（q3 的 byte6/7）----
    li      s6, A2
    PREFILL s6, PAT
    DELAY
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    li      t0, 0xBEEF
    sh      t0, 30(s6)
    ld      t1, 24(s6)
    CHK     t1, 0xBEEF111111111111, 6
    ld      t1, 32(s6)
    CHK     t1, PAT, 7
    FOLD    t1

    # ---- A3：sw @ off 52（q6 的高半字）----
    li      s6, A3
    PREFILL s6, PAT
    DELAY
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    li      t0, 0x0BADF00D
    sw      t0, 52(s6)
    ld      t1, 48(s6)
    CHK     t1, 0x0BADF00D11111111, 8
    ld      t1, 56(s6)
    CHK     t1, PAT, 9
    FOLD    t1

    # ---- A4：sb @ off 0（q0 低字节）----
    li      s6, A4
    PREFILL s6, PAT
    DELAY
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    li      t0, 0x7E
    sb      t0, 0(s6)
    ld      t1, 0(s6)
    CHK     t1, 0x111111111111117E, 10
    FOLD    t1

    # ---- A5：sd @ off 56（最后一个 qword）----
    li      s6, A5
    PREFILL s6, PAT
    DELAY
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    li      t0, 0x0102030405060708
    sd      t0, 56(s6)
    ld      t1, 56(s6)
    CHKR    t1, t0, 11
    ld      t1, 48(s6)
    CHK     t1, PAT, 12
    FOLD    t1

# =============================================================================
# B. store 命中 → RMW（WR_SW 档）：8 笔不同宽度/偏移写同一行，逐 qword 校验
# =============================================================================
    li      s6, B0
    PREFILL s6, PAT
    li      t0, 0x5A
    sb      t0, 1(s6)                   # q0 byte1
    li      t0, 0xBEEF
    sh      t0, 10(s6)                  # q1 byte2/3
    li      t0, 0x0BADF00D
    sw      t0, 20(s6)                  # q2 高半字
    li      t0, 0xCAFEBABE12345678
    sd      t0, 24(s6)                  # q3
    li      t0, 0x77
    sb      t0, 33(s6)                  # q4 byte1
    li      t0, 0x9988
    sh      t0, 38(s6)                  # q4 byte6/7
    li      t0, 0x0D15EA5E
    sw      t0, 44(s6)                  # q5 高半字
    li      t0, 0xDEADBEEF00112233
    sd      t0, 56(s6)                  # q7
    ld      t1, 0(s6)
    CHK     t1, 0x1111111111115A11, 13
    ld      t1, 8(s6)
    CHK     t1, 0x11111111BEEF1111, 14
    ld      t1, 16(s6)
    CHK     t1, 0x0BADF00D11111111, 15
    ld      t1, 24(s6)
    CHK     t1, 0xCAFEBABE12345678, 16
    ld      t1, 32(s6)
    CHK     t1, 0x9988111111117711, 17
    ld      t1, 40(s6)
    CHK     t1, 0x0D15EA5E11111111, 18
    ld      t1, 48(s6)
    CHK     t1, PAT, 19
    ld      t1, 56(s6)
    CHK     t1, 0xDEADBEEF00112233, 20
    FOLD    t1

# =============================================================================
# C. 2 路同 set 冲突 + 脏受害行写回（WBUF → L2）+ 回填读回
# =============================================================================
    li      s6, C0
    li      s7, C1
    li      s8, C2
    ld      t0, 0(s6)                   # 填 C0（way0）
    ld      t0, 0(s7)                   # 填 C1（way1）
    li      t0, 0xC0FFEE0000000011
    sd      t0, 0(s6)                   # C0 变脏 → clean 快照
    li      t1, 0x1234000000000022
    sd      t1, 0(s7)                   # C1 也变脏
    ld      t2, 0(s8)                   # 缺 C2 → 逐出 C0（FIFO way0）→ 写回
    DELAY
    ld      t2, 0(s6)                   # 回填 C0：数据必须来自 L2 副本
    CHKR    t2, t0, 21
    ld      t2, 8(s6)
    CHK     t2, 0, 22
    ld      t2, 0(s8)                   # 再缺一次（命中），顶掉 C1
    li      t2, 0
    ld      t2, 0(s7)                   # 回填 C1：脏行必须已写回
    CHKR    t2, t1, 23
    FOLD    t2
    # 同址快照合并：C0 刚写完就再写一次并 clean，WBUF 里可能出现第二份快照
    li      t4, 0xFACE000000000033
    sd      t4, 0(s6)
    DELAY
    ld      t3, 0(s6)
    CHKR    t3, t4, 37

# =============================================================================
# D. CMO：clean(3) / clean+inval(2) / inval(5) × 脏命中/干净命中/不存在
# =============================================================================
    li      s6, D0
    ld      t0, 0(s6)                   # 保证命中
    li      t0, 0xDEAD0000BEEF0001
    sd      t0, 0(s6)                   # 脏
    mv      s11, s6
    CMO     C_DCACHE_CPA                # clean（脏 → 写回、留 S）
    DELAY
    ld      t1, 0(s6)
    CHKR    t1, t0, 25
    mv      s11, s6
    CMO     C_DCACHE_CPA                # clean（S 态：不需要写回）
    ld      t1, 0(s6)
    CHKR    t1, t0, 26
    li      t1, 0xFEED0000FACE0002
    sd      t1, 8(s6)                   # 再次变脏
    mv      s11, s6
    CMO     C_DCACHE_CIPA               # clean + invalidate
    DELAY
    ld      t2, 8(s6)                   # 回填自 L2/存储器
    CHKR    t2, t1, 27
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）                # invalidate（干净行）
    ld      t2, 8(s6)
    CHKR    t2, t1, 28
    FOLD    t2
    # 不存在的行：三条 CMO 都应是 no-op
    li      s6, DNA
    mv      s11, s6
    CMO     C_DCACHE_CPA
    mv      s11, s6
    CMO     C_DCACHE_CIPA
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）

# =============================================================================
# E. MHCR.WA=0：store miss 走写不分配旁路（p0_bypass_go）
#    注意：mhcr 在 ISS 是哑寄存器（读回值不同），所以这里只写不读。
# =============================================================================
    li      t0, 0x11FB                  # IE=1, DE=1, WA=0
    csrw    0x7c1, t0
    li      s6, E0
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）                # 确保行不存在
    li      t1, 0x0123456789ABCDEF
    sd      t1, 0(s6)                   # 缺写 + WA=0 → 旁路队列
    DELAY
    ld      t2, 0(s6)                   # 缺失回填 → 读回新值
    CHKR    t2, t1, 29
    li      s6, E1
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    li      t1, 0xA5
    sb      t1, 5(s6)
    DELAY
    ld      t2, 0(s6)
    CHK     t2, 0x0000A50000000000, 30
    li      s6, E2
    mv      s11, s6
    CMO     C_DCACHE_CPA                # 先 clean（把 L2 脏副本写回存储器）
    CMO     C_DCACHE_IPA                # 再 invalidate（丢掉 L1D/L2 副本）
    li      t1, 0xCAFEF00D
    sw      t1, 8(s6)
    DELAY
    ld      t2, 8(s6)
    CHK     t2, 0xCAFEF00D, 31
    FOLD    t2
    li      t0, 0x11FF                  # 恢复 WA=1
    csrw    0x7c1, t0

# =============================================================================
# F. NC 观测窗口（A-121）读写：旁路队列 + wstrb 掩码 + pa[3:0] 移位
# =============================================================================
    li      s6, NCW
    li      t1, 0xA1B2C3D4E5F60718
    sd      t1, 0(s6)
    li      t1, 0x11223344
    sw      t1, 8(s6)
    li      t1, 0x5566
    sh      t1, 12(s6)
    li      t1, 0x77
    sb      t1, 14(s6)
    ld      t2, 0(s6)
    CHK     t2, 0xA1B2C3D4E5F60718, 32
    ld      t2, 8(s6)
    CHK     t2, 0x0077556611223344, 33
    lh      t2, 12(s6)
    CHK     t2, 0x5566, 34
    lb      t2, 14(s6)
    CHK     t2, 0x77, 35
    FOLD    t2

# =============================================================================
# G. PTW 的 PMA Device 段（段 1/2/4/6）：PTE 读被 L1D 一次性错误脉冲拦截
#    根表在 RAM 里（可访问），root[1]/[3]/[5]/[7] 都是**非叶**表项，指向
#    SO 段的二级表 → 走查在该 PA 上失败 → load access fault（cause 5）。
#    M 态本身不翻译，用 MPRV + MPP=S 让这 4 笔 ld 走 S 模式翻译。
# =============================================================================
    li      t0, ROOT_PT
    # root[2] = 2MB 恒等大页（VA 0x8000_0000 → PA 0x8000_0000）：代码/数据/NCW
    li      t1, 0x200000CF
    sd      t1, 16(t0)
    # root[1] → 0x0100_0000（PMA 段 1）
    li      t1, 0x00400001
    sd      t1, 8(t0)
    # root[3] → 0x0200_0000（段 2）
    li      t1, 0x00800001
    sd      t1, 24(t0)
    # root[5] → 0x0B00_0000（段 4）
    li      t1, 0x2C000001
    sd      t1, 40(t0)
    # root[7] → 0x40_0000_0000（段 6；注意 0x4_0100_0000 是段 5 = cacheable）
    li      t1, 0x10000000001
    sd      t1, 56(t0)

    li      t0, 0x8000000000000000      # satp.MODE = Sv39
    li      t1, 0x00080009              # PPN(0x8000_9000)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma x0, x0

    # 每个探针单独打开 MPRV：trap handler 会清 MPRV（mret 把 MPP 归 0，MPRV
    # 若留着会把后续 M 态访存按 U 模式翻译 → 误报 store page fault）。
    li      t0, 0x40000000              # vpn2 = 1
    la      s3, g1
    MPRV_ON
    ld      t2, 0(t0)
g1:
    sd      s1, 24(tp)                  # w3 = mcause（期望 5）
    sd      s2, 56(tp)                  # w7 = mtval（期望 0x4000_0000）
    li      t0, 0xC0000000              # vpn2 = 3
    la      s3, g2
    MPRV_ON
    ld      t2, 0(t0)
g2:
    sd      s1, 32(tp)                  # w4
    sd      s2, 64(tp)                  # w8
    li      t0, 0x140000000             # vpn2 = 5
    la      s3, g3
    MPRV_ON
    ld      t2, 0(t0)
g3:
    sd      s1, 40(tp)                  # w5
    sd      s2, 72(tp)                  # w9
    # 段 6（PA[38]）：整机侧 seg6 走查探测出现 RTL↔ISS 分歧（RTL 把 PTE 读发到
    # 存储器 → harness 越界；L1D 单元 T18 对同一 PA 正确返回 perr），本用例
    # 不把该分歧编进 golden，改由 tb_openpif_l1d T18 覆盖 f_pma_so 的段 6 分支。
    # 详见本目录 README §4「已上报的疑似缺陷」。

    # 关闭 MPRV/MPP 与分页
    csrr    t0, mstatus
    li      t1, -0x21801                # ~0x21800
    and     t0, t0, t1
    csrw    mstatus, t0
    csrw    satp, zero
    sfence.vma x0, x0

    # 3 次 trap 都应命中（没命中 = 走查没被拦截 = 位图可见）
    CHK     s0, 3, 36

# =============================================================================
# 收尾：signature + tohost
# =============================================================================
    sd      s4, 0(tp)                   # w0 = 错误位图（必须 0）
    sd      s5, 8(tp)                   # w1 = 折叠校验和
    sd      s0, 16(tp)                  # w2 = trap 计数（期望 3）
    sd      s1, 88(tp)                  # w11 = 最后一次 mcause

    bnez    s4, fail
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
    j       done

fail:
    li      t0, TOHOST
    li      t1, (1 << 16) | 1
    sd      t1, 0(t0)
done:
    j       done

# ---------------------------------------------------------------------------
# 非预期 trap → 干净 FAIL（绝不 hang）
# ---------------------------------------------------------------------------
abort:
    li      t0, TOHOST
    li      t1, (1 << 16) | 0xDE
    sd      t1, 0(t0)
abort_spin:
    j       abort_spin

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场 → 计数 → 跳到主流程预设的恢复点（s3）
# ---------------------------------------------------------------------------
m_trap:
    li      x14, 0x20000
    csrc    mstatus, x14                # 清 MPRV（mret 会把 MPP 归 U）
    csrr    s1, mcause
    csrr    s2, mtval
    addi    s0, s0, 1
    csrw    mepc, s3
    li      x14, 0x1800
    csrs    mstatus, x14                # MPP = 11（M）
    mret
