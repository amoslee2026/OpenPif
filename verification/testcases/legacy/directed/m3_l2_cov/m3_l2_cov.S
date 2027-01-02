# =============================================================================
# m3_l2_cov.S —— L2 / BUSIF / AXI / CIU 机制定向用例（CovL2）
#
# 目的：按**机制**（不是按覆盖率行号）构造激励，把 L2 侧只在单元测试里出现过的
# 路径在 full-core directed 回归里跑到。每个机制段的判据都是「数据正确」——
# 任何实现缺陷（回填顺序错、替换/写回丢数据、CMO 不写回、flush 跨 bank 漏写回）
# 都会让读回值不等于写入值 → 程序内自检失败 → signature 的首字非 0。
#
# 机制 → 触发方式（详见同目录 README.md）:
#   A. refill 关键块优先（4 拍顺序 + rsp_crit 旋转）
#      4 条行先各做 4 次 store 铺数据（写分配 → 行变脏），再用
#      `th.dcache.cipa`（clean+invalidate）把副本从 L1D/L2 掉掉（脏数据已写回
#      存储器）；随后让**首访块**分别是 offset 0/16/32/48（crit=0/1/2/3）的
#      ld 成为真·冷缺失 → L1D 用该 crit 发起 T_FILL，L2 以 crit 起始吐 4 拍，
#      L1D 左旋归位。校验 4 块数据。
#   B. 16 路 PLRU 替换 + 脏受害者写回（WR_FILL）
#      17 条行同 PA[13:7]（同一 bank/set，步长 0x4000），逐行写 4 个 16 B 块
#      （每次 store 后 LSU 自动做按 PA 单行 clean → L2 的 T_WB → 行变脏 M）,
#      填满 16 路后第 17 条缺失必然驱逐一条**脏**受害者（S_WBST → busif 写回
#      4 拍 → S_FILL），随后 17 行全部读回校验（被驱逐行的数据必须已在存储器）。
#   C. CMO 四子操作 + flush 跨 bank
#      C1 clean（dcache.cpa）→ 写回后行仍驻留；C2 clean+invalidate（cipa）→
#      写回后失效；C3 flush-all（l2cache.ciall）在 **bank0/bank1 各有脏行**
#      （同 set、PA[6] 不同）时触发跨 bank 脏行写回 + 全体失效；C4 iall。
#      每个子操作后都「先失效 L1D 副本再读回」，读到的只能来自存储器。
#   D. L1I / L1D 抢同一 L2 bank（CIU 仲裁 + pend_l1i 门控）
#      fence.i（L1I 整表失效）后立刻发数据访问，取指流与数据流抢同一 bank；
#      8 轮，最后校验数据行仍正确（响应没有错送到 L1D/L1I）。
#   E. fill / 写回令牌互斥（busif 的 fill_sel / wb_src 复用 + AXI 读写通道）
#      B 段的 17 行冲突过程中必然出现「同 bank 写回 + 另一 bank 回填」以及
#      「脏行写回 4 拍背靠背」；C3 的两条脏行分别在 bank0/bank1，flush 期间
#      两个 bank 同时写回。数据正确性即判据。
#   F. L1I 旁路取指（MHCR.IE=0 → L1I 走 op=2 单拍 16 B）→ L2 的 NC 单拍读：
#      S_NCQ → S_NCR（nc_own_vld 置位/释放）+ busif 的 NO_RISS/NO_RCOLL/NO_RSP。
#      这是「指令流走 NC 通路」的唯一软件入口（无需分页）。
#   G. 全新 set（16 路全 I）的首个缺失 → PLRU 受害者的「首个无效 way」选择。
#
# 与 ISS 的关系（D-20 golden）：ISS 没有 cache 层次，上述机制在 ISS 侧都是
# no-op，所有校验在 ISS 侧恒成立；signature 由 ISS 生成（expected.txt）。
# 因此本用例**只构造数据安全的合法用法**：invalidate 之前必先 clean。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序（< 4 KiB，不越过 signature 区）
#   0x80002000  signature（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；0xDEAD = 非预期 trap）
#   0x8004_0000  A 段：4 条冷行
#   0x8005_0000  C 段：clean / clean+inv 目标行
#   0x8005_2000  C3 段：bank0 脏行（PA[6]=0，set 0x40）
#   0x8005_2040  C3 段：bank1 脏行（PA[6]=1，同 set）
#   0x8006_0000 + k×0x4000 (k<17)   B 段：同 bank/set 的 17 条行
#
# signature（golden 由 ISS 生成）：
#   w0  自检失败位图（0 = 全过；bit 号见 CHK* 宏的第三个参数）
#   w1  读回数据折叠校验和（rotate-xor，覆盖全部读回值）
#   w2  全程 trap 数（应为 0；任何非预期 trap 直接走 abort → tohost=0xDEAD）
#   w3..w15  未使用（保持 0）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc + 本仓 ISS）：
#   cd verification/testcases/directed/m3_l2_cov && ./build.sh
#
# @spec-ref: spec/design/mas_l2.md#6-验证矩阵
# @spec-ref: spec/design/mas_backend.md#5-openpif_l2、#6-openpif_ciu
# @spec-ref: spec/ip/cache_mmu.md#2-l2-cache、#4.1（Cache 操作指令表）
# @spec-ref: 设计计划文档 coverage（未随仓分发）
# =============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .equ CW_BASE,  0x80040000       # A 段：4 条冷行（64 B 对齐）
    .equ CMO_BASE, 0x80050000       # C1/C2 目标行
    .equ FL_A,     0x80052000       # C3：bank0 脏行（PA[6]=0）
    .equ FL_B,     0x80052040       # C3：bank1 脏行（PA[6]=1，同 set）
    .equ EV_BASE,  0x80060000       # B 段：17 条同 bank/set 行
    .equ EV_STEP,  0x4000

    # --------------------------------------------------------------------
    # XTheadCmo 编码（custom-0 = 0x0b，funct3 = 0）：与 openpif_xt_decode /
    # models/iss/internal/cpu/exec_cust_ext.go / m3_cmo.S 三处同源。
    # --------------------------------------------------------------------
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_CPA,     0x029    # clean（含 L2 作用域）
    .equ C_DCACHE_IPA,     0x02a    # invalidate
    .equ C_DCACHE_CIPA,    0x02b    # clean+invalidate
    .equ C_L2CACHE_CALL,   0x015    # L2 整表 clean
    .equ C_L2CACHE_IALL,   0x016    # L2 整表 invalidate
    .equ C_L2CACHE_CIALL,  0x017    # L2 整表 clean+invalidate（flush-all）

    # 校验：reg != 立即数 → 置 s4 的 bit idx
    .macro CHK reg, imm, idx
    li    x15, \imm
    beq   \reg, x15, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

    # 校验：ra != rb → 置 s4 的 bit idx（期望值在寄存器里）
    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

    # 校验和折叠：acc = ror(acc, 5) ^ val（暂存 x14/x15）
    .macro FOLD acc, val
    slli  x14, \acc, 5
    srli  x15, \acc, 59
    or    x14, x14, x15
    xor   \acc, x14, \val
    .endm

# =============================================================================
    .section .text
    .globl _start
_start:
    li      tp, SIG_BASE
    la      x6, m_trap
    csrw    mtvec, x6               # MODE=0（direct）
    li      s0, 0                   # trap 计数
    li      s1, 0                   # 最近一次 mcause
    li      s4, 0                   # 自检失败位图
    li      s5, 0                   # 读回校验和
    la      s3, abort               # 默认：任何非预期 trap 一律干净 FAIL

    # 打开厂商门控（mxstatus.CUSTISAEE = bit22）：CMO 指令必需
    li      x14, 0x400000
    csrs    mxstatus, x14

    # =====================================================================
    # A. refill 关键块优先：4 条行，首访块 = 0/1/2/3
    #    每条行先用 4 次 store（写分配，行变脏）铺数据，再用 cipa 把副本从
    #    L1D/L2 掉掉（脏数据已写回存储器）；随后按「首访块」顺序读回。首访块
    #    决定 L2 的 rsp_crit，错序/旋转错都会读错块。
    # =====================================================================
    li      s7, CW_BASE

    # ---- A0：首访 offset 0（crit=0）----
    li      x5, 0xA000000000000010
    sd      x5, 0(s7)
    li      x5, 0xA000000000000011
    sd      x5, 16(s7)
    li      x5, 0xA000000000000012
    sd      x5, 32(s7)
    li      x5, 0xA000000000000013
    sd      x5, 48(s7)
    # clean+invalidate：把该行副本从 L1D 与 L2 掉掉（脏数据先写回存储器）；
    # 这样第一次 ld 才是真·冷缺失，L2 看到的 rsp_crit 就是它的块号。
    TH_CMO_RS1 C_DCACHE_CIPA, 23
    ld      x9, 0(s7)               # ← 冷缺失，crit=0
    CHK     x9, 0xA000000000000010, 0
    ld      x9, 16(s7)
    CHK     x9, 0xA000000000000011, 1
    ld      x9, 32(s7)
    CHK     x9, 0xA000000000000012, 2
    ld      x9, 48(s7)
    CHK     x9, 0xA000000000000013, 3
    FOLD    s5, x9

    # ---- A1：首访 offset 16（crit=1）----
    addi    s7, s7, 64
    li      x5, 0xA100000000000020
    sd      x5, 0(s7)
    li      x5, 0xA100000000000021
    sd      x5, 16(s7)
    li      x5, 0xA100000000000022
    sd      x5, 32(s7)
    li      x5, 0xA100000000000023
    sd      x5, 48(s7)
    # clean+invalidate：把该行副本从 L1D 与 L2 掉掉（脏数据先写回存储器）；
    # 这样第一次 ld 才是真·冷缺失，L2 看到的 rsp_crit 就是它的块号。
    TH_CMO_RS1 C_DCACHE_CIPA, 23
    ld      x9, 16(s7)              # ← 冷缺失，crit=1
    CHK     x9, 0xA100000000000021, 4
    ld      x9, 0(s7)
    CHK     x9, 0xA100000000000020, 5
    ld      x9, 48(s7)
    CHK     x9, 0xA100000000000023, 6
    ld      x9, 32(s7)
    CHK     x9, 0xA100000000000022, 7
    FOLD    s5, x9

    # ---- A2：首访 offset 32（crit=2）----
    addi    s7, s7, 64
    li      x5, 0xA200000000000030
    sd      x5, 0(s7)
    li      x5, 0xA200000000000031
    sd      x5, 16(s7)
    li      x5, 0xA200000000000032
    sd      x5, 32(s7)
    li      x5, 0xA200000000000033
    sd      x5, 48(s7)
    # clean+invalidate：把该行副本从 L1D 与 L2 掉掉（脏数据先写回存储器）；
    # 这样第一次 ld 才是真·冷缺失，L2 看到的 rsp_crit 就是它的块号。
    TH_CMO_RS1 C_DCACHE_CIPA, 23
    ld      x9, 32(s7)              # ← 冷缺失，crit=2
    CHK     x9, 0xA200000000000032, 8
    ld      x9, 48(s7)
    CHK     x9, 0xA200000000000033, 9
    ld      x9, 0(s7)
    CHK     x9, 0xA200000000000030, 10
    ld      x9, 16(s7)
    CHK     x9, 0xA200000000000031, 11
    FOLD    s5, x9

    # ---- A3：首访 offset 48（crit=3）----
    addi    s7, s7, 64
    li      x5, 0xA300000000000040
    sd      x5, 0(s7)
    li      x5, 0xA300000000000041
    sd      x5, 16(s7)
    li      x5, 0xA300000000000042
    sd      x5, 32(s7)
    li      x5, 0xA300000000000043
    sd      x5, 48(s7)
    # clean+invalidate：把该行副本从 L1D 与 L2 掉掉（脏数据先写回存储器）；
    # 这样第一次 ld 才是真·冷缺失，L2 看到的 rsp_crit 就是它的块号。
    TH_CMO_RS1 C_DCACHE_CIPA, 23
    ld      x9, 48(s7)              # ← 冷缺失，crit=3
    CHK     x9, 0xA300000000000043, 12
    ld      x9, 0(s7)
    CHK     x9, 0xA300000000000040, 13
    ld      x9, 16(s7)
    CHK     x9, 0xA300000000000041, 14
    ld      x9, 32(s7)
    CHK     x9, 0xA300000000000042, 15
    FOLD    s5, x9

    # =====================================================================
    # B. 16 路 PLRU 替换 + 脏受害者写回（WR_FILL）
    #    17 条行同 PA[13:7]（同 bank0/set0），步长 0x4000。每行写 4 个 16 B
    #    块：store 之后 LSU 自动按 PA 单行 clean（L1D→L2 的 T_WB），L2 行变
    #    脏 M；填满 16 路后第 17 条缺失必须驱逐脏受害者（S_WBST → busif 4 拍
    #    写回 → S_FILL → S_INST）。
    # =====================================================================
    li      s6, EV_BASE
    li      s2, 0
1:  slli    x5, s2, 48               # 行号放高 16 bit，低 16 bit 放块号
    li      x6, 0x55AA
    or      x5, x5, x6
    sd      x5, 0(s6)
    addi    x6, x5, 1
    sd      x6, 16(s6)
    addi    x6, x5, 2
    sd      x6, 32(s6)
    addi    x6, x5, 3
    sd      x6, 48(s6)
    li      x6, EV_STEP
    add     s6, s6, x6
    addi    s2, s2, 1
    li      x6, 17
    bne     s2, x6, 1b

    # 17 行全部读回（含被驱逐行 → 数据必须已在存储器）
    li      s6, EV_BASE
    li      s2, 0
2:  slli    x5, s2, 48
    li      x6, 0x55AA
    or      x5, x5, x6
    ld      x9, 0(s6)
    CHKR    x9, x5, 16
    FOLD    s5, x9
    addi    x6, x5, 1
    ld      x9, 16(s6)
    CHKR    x9, x6, 16
    FOLD    s5, x9
    addi    x6, x5, 2
    ld      x9, 32(s6)
    CHKR    x9, x6, 16
    FOLD    s5, x9
    addi    x6, x5, 3
    ld      x9, 48(s6)
    CHKR    x9, x6, 16
    FOLD    s5, x9
    li      x6, EV_STEP
    add     s6, s6, x6
    addi    s2, s2, 1
    li      x6, 17
    bne     s2, x6, 2b

    # =====================================================================
    # C. CMO 四子操作
    # =====================================================================
    # ---- C1：clean（cpa）→ 写回但行驻留 ----
    li      s10, CMO_BASE
    li      x5, 0xCAFE000000000001
    ld      x9, 0(s10)              # 预热：行进 L1D/L2
    sd      x5, 0(s10)              # store 完成后 LSU 自动 clean 到 L2（行 M）
    TH_CMO_RS1 C_DCACHE_CPA, 26     # clean（L2 子操作 0）→ WR_CLEAN 写回
    TH_CMO_RS1 C_DCACHE_IPA, 26     # invalidate（子操作 1）→ S_CMO_T 置 I
    ld      x9, 0(s10)              # 重新缺失 → 只能来自存储器
    CHK     x9, 0xCAFE000000000001, 17
    FOLD    s5, x9

    # ---- C2：clean+invalidate（cipa）→ WR_CLNIN 写回并失效 ----
    addi    s10, s10, 64
    li      x5, 0xCAFE000000000002
    ld      x9, 0(s10)
    sd      x5, 0(s10)
    TH_CMO_RS1 C_DCACHE_CIPA, 26
    ld      x9, 0(s10)
    CHK     x9, 0xCAFE000000000002, 18
    FOLD    s5, x9

    # ---- C3：flush-all，bank0 与 bank1 各有脏行（同 set，PA[6] 不同）----
    #     跨 bank 脏行写回是 L2-U-10 的回归点：flush 引擎按 (set, way) 先扫
    #     bank0 再扫 bank1，F_INV 只失效本拍检查的那个 bank，否则后扫的 bank1
    #     脏行会被判 I 而跳过写回（数据丢失）。
    li      s10, FL_A
    li      s11, FL_B
    li      x5, 0xF1A00000000000A0
    ld      x9, 0(s10)
    sd      x5, 0(s10)
    li      x6, 0xF1B00000000000B0
    ld      x9, 0(s11)
    sd      x6, 0(s11)
    TH_CMO  C_L2CACHE_CIALL         # flush-all（子操作 3）：两 bank 脏行写回 + 全体失效
    TH_CMO_RS1 C_DCACHE_IPA, 26     # 失效 L1D 中 FL_A 的副本
    TH_CMO_RS1 C_DCACHE_IPA, 27     # 失效 L1D 中 FL_B 的副本
    ld      x9, 0(s10)
    CHK     x9, 0xF1A00000000000A0, 19
    FOLD    s5, x9
    ld      x9, 0(s11)
    CHK     x9, 0xF1B00000000000B0, 20
    FOLD    s5, x9

    # ---- C4：整表 clean（call）+ 整表 invalidate（iall）----
    addi    s10, s10, 64
    li      x5, 0xCAFE000000000004
    ld      x9, 0(s10)
    sd      x5, 0(s10)
    TH_CMO  C_L2CACHE_CALL
    TH_CMO  C_L2CACHE_IALL
    TH_CMO_RS1 C_DCACHE_IPA, 26
    ld      x9, 0(s10)
    CHK     x9, 0xCAFE000000000004, 21
    FOLD    s5, x9

    # =====================================================================
    # D. L1I / L1D 抢同一 L2 bank（CIU 的 l1i_req_1h / pend_l1i 门控）
    #    fence.i 让 L1I 整表失效 → 紧接着的取指必然缺失（L1I 抢 bank）；
    #    同时插入数据访问（L1D 用同一 bank）。8 轮，最后校验数据行正确。
    # =====================================================================
    li      s11, 8
3:  fence.i
    ld      x9, 0(s7)               # A3 行（bank0）的数据访问
    FOLD    s5, x9
    addi    x9, x9, 0
    # 跨 cache line 的取指序列（增加 I$ 缺失与 D 请求同拍的概率）
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    addi    s11, s11, -1
    bnez    s11, 3b
    ld      x9, 0(s7)
    CHK     x9, 0xA300000000000040, 22

    # =====================================================================
    # F. L1I 关闭（MHCR.IE=0）→ 取指走 L1I 旁路（单拍 16 B）→ L2 的 NC 通路
    #    L2 侧看到的是 type=2（NC）单拍读：S_NCQ → S_NCR → 响应 1 拍，并在
    #    busif 走 NO_RISS/NO_RCOLL/NO_RSP（NC 读令牌 nc_own_vld 的置位/释放）。
    #    MHCR 是 0x7C1，IE = bit0（复位 1）；只写不读（ISS 侧 mhcr 复位 0）。
    # =====================================================================
    li      x14, 1
    csrc    mhcr, x14               # IE=0：关 I-cache（后续取指全部旁路）
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    li      x9, 0x2468              # 旁路取指下的数据指令
    addi    x9, x9, 2
    addi    x9, x9, 2
    li      x14, 1
    csrs    mhcr, x14               # IE=1：恢复 I-cache
    li      x15, 0x246C
    CHKR    x9, x15, 23

    # =====================================================================
    # G. 全新 set（16 路全 I）→ PLRU 受害者的「首个无效 way」选择
    #    0x8003_F000：bank0 / set 0x7E，全程未被访问过；存储器复位值 0。
    # =====================================================================
    li      s7, 0x8003F000
    ld      x9, 0(s7)
    CHK     x9, 0, 24

    # =====================================================================
    # 收尾：写 signature + tohost
    # =====================================================================
    sd      s4, 0(tp)               # w0 = 自检失败位图（0 = 全过）
    sd      s5, 8(tp)               # w1 = 读回校验和
    sd      s0, 16(tp)              # w2 = trap 数（0）

    li      x14, TOHOST
    li      x15, 1
    sd      x15, 0(x14)
done:
    j       done

# ---------------------------------------------------------------------------
# 失败出口：任何非预期 trap → tohost = 0xDEAD（harness/ISS 判 FAIL），不 hang
# ---------------------------------------------------------------------------
abort:
    li      x14, TOHOST
    li      x15, 0xDEAD
    sd      x15, 0(x14)
abort_spin:
    j       abort_spin

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场 → 计数 → 回到主流程预设的恢复点（s3）
#   本用例不期望任何 trap；handler 只是为了让「意外 trap」变成可诊断的 FAIL。
# ---------------------------------------------------------------------------
m_trap:
    csrr    s1, mcause
    addi    s0, s0, 1
    csrw    mepc, s3
    li      x14, 0x1800
    csrs    mstatus, x14            # MPP = 11（M）
    mret
