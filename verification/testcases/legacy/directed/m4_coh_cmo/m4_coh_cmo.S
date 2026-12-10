#=============================================================================
# m4_coh_cmo.S —— M4-C2-2 litmus：跨 hart 的 CMO（clean / flush / invalidate）
#
# 被测对象（`spec/ip/isa.md` §2.10 / R3S1 §18.4 / `spec/ip/cmo.md`）:
#   hart1 对**共享行**执行「clean → 本核失效 → 再从一致性面取回」，检验
#   ① CMO 在 M 态合法退休；② L2 侧的 clean 真的把脏行写回存储器；
#   ③ invalidate 之后回读**必须**来自存储器（旧值不得残留）；④ clean+inval
#   不得丢数据。
#
# **指令口径（重要）**：本核**不实现 Zicbom**（`cbo.clean/flush/inval` 在
# `rtl/core/openpif_core.sv` 的 MISC-MEM 分支落 `d_illegal`；ISS 侧报
# `unimplemented: cbo.*`）。因此本用例使用 R3S1 表 3.9 的 as-built 等价指令
# （编码见 `rtl/core/pkg/openpif_core_defs_pkg.sv` 的 `xt_op_e`）：
#
#   | 语义（本题角色）          | 本用例指令        | 编码（bits31:20|rs1） | R3S1 |
#   |---|---|---|---|
#   | clean（写回，保有效）      | `th.dcache.cva`  | `0x025`，rs1=VA        | §18.4.8（作用域含 L2CACHE） |
#   | invalidate（不写回）       | `th.dcache.iva`  | `0x026`，rs1=VA        | §18.4.9 |
#   | clean+invalidate（=flush） | `th.dcache.civa` | `0x027`，rs1=VA        | §18.4.5 |
#   | L1D 整表 invalidate        | `th.dcache.iall` | `0x002`，rd=rs1=0      | §18.4.2 |
#
#   M 态未置 MPRV ⇒ VA==PA，`cva/iva/civa` 的地址口径成立（isa.md §2.10）。
#
# 判据（位图，0 = 全过；失败码 0xC0DEC000|bitmap）:
#   bit0 初次读 X == V1（探查到 hart0 的写）
#   bit1 第二次读 X == V2（一致性基线：hart0 的写让本核副本失效）
#   bit2 `cva` + `iva` 之后读 X == V2 —— **必须来自存储器**（若 L2 的 clean
#        没把 V2 写回，`iva` 丢掉 L2 脏副本后读回的就是 V1）
#   bit3 再读一次 X == V2（重新分配后的第二次取回一致）
#   bit4 本核写 V3 → `civa` → 读 X == V3（clean+inval 不丢数据）
#   bit5 `iall` 之后读 X == V3
#   bit6 hart0 在 worker 的 `civa`（L2 已失效）之后读 X == V3（跨核）
#
# 为什么 bit2 有判别力：hart0 的 store 只把数据推到 L2（dirty），存储器仍是
# V1；`cva` 必须把 L2 脏行写回（sub-op 0 = clean），`iva` 才能安全丢弃 L2 副本
# （sub-op 1 = invalidate，A-108：本语义**不回写**）。所以「读回 V2」同时证明
# clean 到位且 invalidate 没有把旧值留下。
#
# 存储器映射（RAM 1 MiB @ 0x8000_0000；NC 窗口 = 0x80002000..0x8000_2FFF）:
#   0x80002000  signature（32 × 32 bit，本用例用 SIG[0..7]）
#   0x8000_1100  握手（NC）：GO / R1 / C2 / DONE
#   0x80001000  tohost（NC）
#   0x8000_4000  X（**cacheable + shareable**，64 B 行对齐）
#
# 参加一致性广播的两个 hart 都置 `MSMPR.SMPEN = 1`（R3S1 p157，复位 0），并打开
# `mxstatus.CUSTISAEE`（CMO 门控，未开 → 非法指令）。
#
# @spec-ref: spec/ip/isa.md §2.10（18 条 Cache 指令的 as-built 语义）
# @spec-ref: spec/ip/cmo.md §3/§4（CMO 序列化与 L2 子操作）
# @spec-ref: spec/design/mas_cluster.md §4.5（C2-1 序列）/§7.1（CMO 注入）
# @spec-ref: spec/design/assumptions.md A-108（invalidate 不回写）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ SYN,      0x80001100
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ MSMPR,    0x7f3
    .equ MXSTATUS, 0x7c0

    .equ S_GO,     0x00
    .equ S_R1,     0x08
    .equ S_C2,     0x10
    .equ S_DONE,   0x18

    .equ V1, 0xA1A10001
    .equ V2, 0xA2A20002
    .equ V3, 0xA3A30003

    # bits31:20 = 子操作/选择子，bits19:15 = rs1（编码见 openpif_core_defs_pkg）
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_IALL,  0x002
    .equ C_DCACHE_CVA,   0x025
    .equ C_DCACHE_IVA,   0x026
    .equ C_DCACHE_CIVA,  0x027

_start:
    csrr    s0, mhartid
    li      t0, 4
    bltu    s0, t0, 1f
9:  j       9b                          # hart>=4：理论不可达
1:
    csrrsi  zero, MSMPR, 1              # SMPEN = 1（复位 0）
    li      t0, 0x400000                # mxstatus.CUSTISAEE
    csrs    MXSTATUS, t0
    bnez    s0, worker_h1

# ---------------------------------------------------------------------------
# hart0：主核（写方 + 收尾自检）
# ---------------------------------------------------------------------------
master:
    li      t0, SYN
    sd      zero, S_GO(t0)
    sd      zero, S_R1(t0)
    sd      zero, S_C2(t0)
    sd      zero, S_DONE(t0)

    li      t1, XVAR
    li      t2, V1
    sd      t2, 0(t1)                   # X = V1（dirty 进 L2）
    fence   rw, rw
    li      t3, 1
    sd      t3, S_GO(t0)                # 放行

    li      t4, SYN
1:  ld      a0, S_R1(t4)                # 等 worker 的首次读
    beqz    a0, 1b

    li      t2, V2
    sd      t2, 0(t1)                   # X = V2（L2 dirty，存储器仍 V1）
    fence   rw, rw
    li      t3, 1
    sd      t3, S_C2(t4)                # 放行 CMO 段

2:  ld      a0, S_DONE(t4)
    beqz    a0, 2b

    li      t1, XVAR
    ld      a2, 0(t1)                   # hart0 最终读（期望 V3）
    li      t2, SIG_BASE
    sw      a2, 0x18(t2)                # SIG[6]
    lw      a3, 0x1c(t2)                # SIG[7] = worker 的位图

    li      t0, 0
    li      t4, V3
    beq     a2, t4, 3f
    ori     t0, t0, (1 << 6)            # bit6：主核最终读不是 V3
3:  or      t0, t0, a3
    sw      t0, 0x1c(t2)                # SIG[7] = 最终位图

    bnez    t0, fail
    j       pass

fail:
    li      t1, TOHOST
    li      t2, 0xC0DEC000
    or      t2, t2, t0
    sd      t2, 0(t1)
5:  j       5b

pass:
    li      t1, TOHOST
    li      t2, 1
    sd      t2, 0(t1)
6:  j       6b

# ---------------------------------------------------------------------------
# hart1：CMO 侧（执行 clean / invalidate / clean+inval / iall）
# ---------------------------------------------------------------------------
worker_h1:
    li      t0, SYN
1:  ld      t1, S_GO(t0)                # 等 go
    beqz    t1, 1b

    li      s2, SIG_BASE                # x18
    li      s3, XVAR                    # x19（CMO 的 rs1）
    li      s4, 0                       # x20：位图

    # ---- 初次读：期望 V1 ----
    ld      a0, 0(s3)
    sw      a0, 0x00(s2)                # SIG[0]
    li      t1, V1
    beq     a0, t1, 2f
    ori     s4, s4, 1                   # bit0
2:
    li      t1, 1
    sd      t1, S_R1(t0)                # 放行 hart0 写 V2

3:  ld      t1, S_C2(t0)                # 等 V2 落地
    beqz    t1, 3b

    # ---- 一致性基线：期望 V2 ----
    ld      a0, 0(s3)
    sw      a0, 0x04(s2)                # SIG[1]
    li      t1, V2
    beq     a0, t1, 4f
    ori     s4, s4, (1 << 1)            # bit1
4:
    # ---- clean（cva）→ invalidate（iva）→ 回读必须来自存储器 ----
    TH_CMO_RS1 C_DCACHE_CVA, 19
    TH_CMO_RS1 C_DCACHE_IVA, 19
    ld      a0, 0(s3)
    sw      a0, 0x08(s2)                # SIG[2]
    li      t1, V2
    beq     a0, t1, 5f
    ori     s4, s4, (1 << 2)            # bit2
5:
    ld      a0, 0(s3)                   # 再取一次
    sw      a0, 0x0c(s2)                # SIG[3]
    li      t1, V2
    beq     a0, t1, 6f
    ori     s4, s4, (1 << 3)            # bit3
6:
    # ---- 本核写 V3 → civa（clean+inval）→ 读回 V3（不丢数据）----
    li      t1, V3
    sd      t1, 0(s3)
    TH_CMO_RS1 C_DCACHE_CIVA, 19
    ld      a0, 0(s3)
    sw      a0, 0x10(s2)                # SIG[4]
    li      t1, V3
    beq     a0, t1, 7f
    ori     s4, s4, (1 << 4)            # bit4
7:
    # ---- iall（L1D 整表失效）→ 读回 V3 ----
    TH_CMO  C_DCACHE_IALL
    ld      a0, 0(s3)
    sw      a0, 0x14(s2)                # SIG[5]
    li      t1, V3
    beq     a0, t1, 8f
    ori     s4, s4, (1 << 5)            # bit5
8:
    sw      s4, 0x1c(s2)                # SIG[7] = 位图
    fence   rw, rw
    li      t1, 1
    sd      t1, S_DONE(t0)              # 交棒给主核
9:  j       9b
