# =============================================================================
# m3_l2_cov2.S —— L2「第二实例（bank1 引擎）」与 WR_ALLOC 通路定向用例
#
# 背景：D-24 的 VCS/URG 行覆盖率是**实例加权**口径。`openpif_l2` 的引擎在
# `for (genvar b = 0; b < 2; b++)` 里例化两次，bank0 与 bank1 各有一套 FSM；
# 已有用例的 L2 压力全部打在 bank0（`PA[6]=0`），bank1 引擎的缺失/替换/写回
# 路径因此是 0 命中。本用例把同样的机制**镜像到 bank1**（`PA[6]=1`，同 set），
# 再把「T_WB 缺失」（L2 无该行而 L1D 有）这条只有软件能构造的路径补上。
#
# 机制 → 触发方式（详见 README.md）：
#   S1. bank1 的 16 路 tree-PLRU 替换 + 脏受害者写回（`WR_FILL`）
#       17 条**同 bank1/set0** 的行（步长 0x4000，只动 PA[13] 以上），每行写
#       4 个 16 B 块；store 之后 LSU 的按行 clean 让 L2 行变脏 M。填满 16 路
#       后第 17 条行缺失必然驱逐一条脏受害者 → S_WBST（4 拍写回）→ S_FILL →
#       S_INST → S_RESP。随后 17 行全部读回校验（被驱逐行的数据必须已在存储器）。
#   S2. T_WB 缺失（`WR_ALLOC` 入口）
#       `th.l2cache.iall` 只失效 L2（`openpif_xt_cmo_has_l1 = 0`），L1D 副本保留；
#       紧随其后的 store 命中 L1D → LSU 按行 clean → T_WB 打到 L2 时该行已不在
#       L2 → T_WB 缺失分支（分配到 PLRU 受害者 + 并合 16 B）。
#       读回走 L1D 命中（不触碰 L2 的半行状态），随后 cipa 把该行从两级都掉掉，
#       数据落回存储器，保证后续没有任何路径读回 L2 的半行内容。
#   S3. T_WB 缺失 + **脏**受害者（`WR_ALLOC`：写回受害者 4 拍 → 并合 16 B → S_WBW）
#       L1D 的 set 索引 = PA[13:6]，与 L2 的 (set, bank) 一一对应：任何**数据**访问
#       都会扰动 X 所在的 2 路 L1D set，所以「把 L2 set 填满 16 路」只能用**指令
#       取指**（只经 L1I → L2）。15 个只做取指的桩放在 0x8001_1040 + k×0x8000
#       （同 set 0x20 / bank1、tag 互不相同），把该 set 填到 15 路；X 是最老的行，
#       A0 的读入把它挤出 L2；A0 的 store 让它变脏 M；再走一遍 15 个桩（全命中，
#       只更新 tree-PLRU）把 A0 压成受害者；最后的 store X → T_WB 缺失 + 受害者 M。
#
# 与 ISS（D-20 golden）的关系：ISS 没有 cache 层次，上述机制在 ISS 侧都是
# no-op；本用例只构造**数据安全**的合法用法（invalidate 之前必先 clean /
# 写回），因此 signature 由 ISS 生成、RTL 必须逐位一致。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序（< 4 KiB，不越过 signature 区）
#   0x80002000  signature（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；0xDEAD = 非预期 trap）
#   0x8008_0040 + i×0x4000 (i<17)   S1：17 条 bank1/set0 行
#   0x800D_0040                     S2：T_WB 缺失目标行（bank1/set0）
#   0x800E_1040 / 0x800F_1040       S3：X / A0（bank1 / set 0x20）
#   0x8001_1040 + k×0x8000 (k<15)   S3：15 条取指桩（同 set 0x20 / bank1，见 link.ld）
#
# signature（golden 由 ISS 生成）：
#   w0  自检失败位图（0 = 全过；bit 号见 CHK* 宏第三个参数）
#   w1  读回数据折叠校验和（rotate-xor）
#   w2  全程 trap 数（应为 0；任何非预期 trap 直接走 abort → tohost = 0xDEAD）
#   w3..w15  未使用（保持 0）
#
# 编译 / 生成 hex 与 golden：
#   cd verification/testcases/directed/m3_l2_cov2 && ./build.sh
#
# @spec-ref: spec/design/mas_l2.md#2-微架构（分 bank 引擎）
# @spec-ref: 设计计划文档 coverage（未随仓分发）
# =============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .equ EV1_BASE, 0x80080040       # S1：17 条 bank1/set0 行（PA[6]=1）
    .equ EV_STEP,  0x4000
    .equ TWM_BASE, 0x800D0040       # S2：T_WB 缺失目标行（bank1/set0）
    .equ FRA_X,    0x800E1040       # S3：X / A0（bank1 / set 0x20）
    .equ FRA_A0,   0x800F1040

    # --------------------------------------------------------------------
    # XTheadCmo 编码（custom-0 = 0x0b，funct3 = 0）：与 openpif_xt_decode /
    # models/iss/internal/cpu/exec_cust_ext.go / m3_cmo.S 同源。
    # --------------------------------------------------------------------
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_CIPA,    0x02b    # clean+invalidate
    .equ C_DCACHE_CALL,    0x001    # th.dcache.call（整表 clean，保留行有效）
    .equ C_L2CACHE_IALL,   0x016    # L2 整表 invalidate（只动 L2）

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
    csrs    0x7c0, x14                  # mxstatus（厂商 A 私有 CSR；用数字编码以免依赖厂商汇编器）

    # =====================================================================
    # S1. bank1 的 16 路 PLRU + 脏受害者写回（WR_FILL / S_WBST / S_FILL）
    #     17 条同 bank1/set0 的行，逐行写 4 个 16 B 块；store 之后的按行
    #     clean 让 L2 行变脏 M。第 17 行缺失时必然驱逐一条脏行。
    # =====================================================================
    li      s6, EV1_BASE
    li      s2, 0
1:  slli    x5, s2, 48               # 行号放高 16 bit，低 16 bit 放块号
    li      x6, 0xA55A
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
    li      s6, EV1_BASE
    li      s2, 0
2:  slli    x5, s2, 48
    li      x6, 0xA55A
    or      x5, x5, x6
    ld      x9, 0(s6)
    CHKR    x9, x5, 0
    FOLD    s5, x9
    addi    x6, x5, 1
    ld      x9, 16(s6)
    CHKR    x9, x6, 1
    FOLD    s5, x9
    addi    x6, x5, 2
    ld      x9, 32(s6)
    CHKR    x9, x6, 2
    FOLD    s5, x9
    addi    x6, x5, 3
    ld      x9, 48(s6)
    CHKR    x9, x6, 3
    FOLD    s5, x9
    li      x6, EV_STEP
    add     s6, s6, x6
    addi    s2, s2, 1
    li      x6, 17
    bne     s2, x6, 2b

    # =====================================================================
    # S2. T_WB 缺失（L2 无该行、L1D 有该行 → WR_ALLOC 入口）
    #     iall 只失效 L2；L1D 副本保留 → 随后的 store 命中 L1D，按行 clean
    #     的 T_WB 在 L2 里必然缺失。
    # =====================================================================
    li      s10, TWM_BASE
    li      x5, 0xBEEF0000000000C1
    ld      x9, 0(s10)              # 预热：行同时进 L1D 与 L2
    FOLD    s5, x9
    TH_CMO  C_L2CACHE_IALL          # 只失效 L2（L1D 副本保留）
    sd      x5, 0(s10)              # L1D 命中 → 按行 clean → T_WB → L2 缺失
    ld      x9, 0(s10)              # 读回走 L1D 命中（不碰 L2 的半行状态）
    CHK     x9, 0xBEEF0000000000C1, 4
    FOLD    s5, x9
    # 把该行从 L1D 与 L2 都掉掉（脏数据先写回存储器），后面不再读它
    TH_CMO_RS1 C_DCACHE_CIPA, 26

    # =====================================================================
    # S3. T_WB 缺失 + **脏**受害者（WR_ALLOC：写回受害者 → 并合 16 B → S_WBW）
    #     15 个「只做取指」的桩把 (set=0x20, bank1) 填到 15 路：指令取指只经
    #     L1I → L2，**不碰 L1D**，所以 X 的 L1D 副本能活下来（L1D 的 set 索引
    #     = PA[13:6]，与 L2 的 (set,bank) 一一对应，任何数据访问都会把 X 挤掉）。
    #     X 是 set 里最老的行 → A0 的读入把它挤出 L2；A0 的 store 让它变脏 M；
    #     再走一遍 15 个桩（全命中，只更新 tree-PLRU）把 A0 压成受害者；最后
    #     store X → T_WB 缺失 + 受害者是 M → WR_ALLOC 写回受害者脏行。
    # =====================================================================
    li      s10, FRA_X              # X：bank1 / set 0x20
    li      s11, FRA_A0             # A0：同 set/bank，另一个 tag
    ld      x9, 0(s10)              # X 进 L1D(way0) 与 L2（set 里最老的行）
    FOLD    s5, x9
    la      s8, .Lfr1
    j       frag0                   # 15 条取指桩 → 15 路，末桩 jr s8 回 .Lfr1
.Lfr1:
    ld      x9, 0(s11)              # A0 → 第 16 路（挤出最老的 X）
    FOLD    s5, x9
    li      x5, 0xF00D0000000000A0
    sd      x5, 0(s11)              # A0 变脏 M（T_WB 命中 → S_WBW）
    la      s8, .Lfr2
    j       frag0                   # 再走一遍（全命中）→ A0 变 PLRU 受害者
.Lfr2:
    li      x5, 0xF00D0000000000C2
    sd      x5, 0(s10)              # X：T_WB 缺失 + 受害者 M → WR_ALLOC
    ld      x9, 0(s10)              # 读回走 L1D 命中（不碰 L2 的半行状态）
    CHK     x9, 0xF00D0000000000C2, 5
    FOLD    s5, x9
    TH_CMO_RS1 C_DCACHE_CIPA, 26    # 把 X 从 L1D/L2 掉掉（脏数据先落存储器）

    # =====================================================================
    # 收尾：写 signature + tohost
    # =====================================================================
    sd      s4, 0(tp)               # w0 = 自检失败位图（0 = 全过）
    sd      s5, 8(tp)               # w1 = 读回校验和
    sd      s0, 16(tp)              # w2 = trap 数（0）
    # w3..w15 必须显式写 0：signature 区固定 16×64 bit（= harness 的 32 个 32-bit word），
    # 只写 3 个 word 会让 expected 的 29 行无对应写入（VG-02 同类缺陷）。
    li      x16, 3
    li      x17, 15
1:  sd      zero, 0(tp)              # 用 addi 推进，避免依赖基址偏移立即数
    addi    tp, tp, 8
    addi    x16, x16, 1
    blt     x16, x17, 1b
    sd      zero, 0(tp)              # w15
    addi    tp, tp, 8
    # signature 必须在写 tohost 之前落存储器：否则脏行还在 L1D，harness 读回全 0
    fence   iorw, iorw
    TH_CMO  C_DCACHE_CALL            # 整表 clean（把 signature 脏行写回存储器）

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
# ---------------------------------------------------------------------------
m_trap:
    csrr    s1, mcause
    addi    s0, s0, 1
    csrw    mepc, s3
    li      x14, 0x1800
    csrs    mstatus, x14            # MPP = 11（M）
    mret

# ---------------------------------------------------------------------------
# S3 的取指桩：15 条各自独占一个 64 B 行，全部落在 (set=0x20, bank=1)，
# tag 互不相同（见 link.ld 的地址表）。每条只有一条跳转指令（行内 offset 0），
# 目的是让 L1I 取指缺失 → L2 向该 set 插入一条新行。
# ---------------------------------------------------------------------------
    .section .frag0,"ax",@progbits
frag0:  j       frag1
    .section .frag1,"ax",@progbits
frag1:  j       frag2
    .section .frag2,"ax",@progbits
frag2:  j       frag3
    .section .frag3,"ax",@progbits
frag3:  j       frag4
    .section .frag4,"ax",@progbits
frag4:  j       frag5
    .section .frag5,"ax",@progbits
frag5:  j       frag6
    .section .frag6,"ax",@progbits
frag6:  j       frag7
    .section .frag7,"ax",@progbits
frag7:  j       frag8
    .section .frag8,"ax",@progbits
frag8:  j       frag9
    .section .frag9,"ax",@progbits
frag9:  j       frag10
    .section .frag10,"ax",@progbits
frag10:  j       frag11
    .section .frag11,"ax",@progbits
frag11:  j       frag12
    .section .frag12,"ax",@progbits
frag12:  j       frag13
    .section .frag13,"ax",@progbits
frag13:  j       frag14
    .section .frag14,"ax",@progbits
frag14: jr      s8
