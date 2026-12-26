#=============================================================================
# m4_cmo_x.S —— M4：行级 CMO 的**跨核广播**（CMO-01 的端到端 witness）
#
# 被测行为（`spec/ip/cmo.md` §4）：
#   hart0 对「hart1 持有副本」的共享行做行级 CMO（invalidate / flush / clean），
#   簇必须把该动作**广播到其它 hart 的 L1D**，并让发起核的退休晚于广播完成。
#
# 为什么这条用例有判别力（关键在 **P1**）：
#   P1 造出「存储器比 L2 旧」的窗口：hart0 store X=V1 只把数据推到共享 L2
#   （dirty），存储器仍是 0；hart1 读 X 拿到 V1 并**持有副本**；随后 hart0 发
#   `th.dcache.ipa`（按行 invalidate，**不回写**，R3S1 §18.4.9 / A-108）⇒ L2 的
#   脏行被丢弃，存储器回到 0。
#     * 有跨核广播（本次实现）：hart1 的副本被 snoop 失效 ⇒ 它再读 X 得到 **0**。
#     * 无跨核广播（改动前）：hart1 命中自己的旧副本 ⇒ 读到 **V1**，与 hart0
#       读到的 0 不一致（跨核数据不一致）。
#   所以 SIG[1] == 0 与 SIG[0] == V1 两条一起构成 witness（后者防止「压根没持有
#   副本」的空转）。
#
# 另外三段是回归锁（值必须正确、不得挂死）：
#   P2 `th.dcache.cipa`（clean+invalidate = flush）：L2 写回 V2 → 两侧都读到 V2
#   P3 `th.dcache.cpa`（clean，**保留行**）：L2 写回 V4 → 对端仍读到 V4（clean
#      不得顺手失效对端，否则语义从 clean 变成 flush）
#   P4 两个 hart **并发**各 8 次 `cipa`（同一条行、无软件同步）：两波串行完成、
#      不得互锁；结束后两侧读到同一个 V4（数据不得被并发 flush 破坏）
#
# 指令口径（本核不实现 Zicbom，见 `spec/ip/cmo.md` §2）：
#   clean         = `th.dcache.cpa`   (op 0x029，rs1 = **PA**)
#   invalidate    = `th.dcache.ipa`   (op 0x02a，rs1 = PA)
#   clean+inval   = `th.dcache.cipa`  (op 0x02b，rs1 = PA)
#   M 态、未置 MPRV ⇒ PA 型指令的地址口径直接成立。CMO 需 `mxstatus.CUSTISAEE`。
#
# 存储器映射（RAM 1 MiB @ 0x8000_0000；NC 窗口 = 0x80002000..0x8000_2FFF）:
#   0x80002000  signature（32 × 32 bit；本用例用 SIG[0..7]）
#                ⚠ 全部用 `sd`/`ld`（64 bit）访问：`li` 对 32 bit 常数是**零扩展**，
#                  而 `lw` 会**符号扩展** ⇒ 用 `sw`/`lw` 读写 0xA1A1_0001 这类值时
#                  比较恒不等（踩过一次：位图 0x69 全红）。
#   0x8000_1100  握手（NC）：R0/R1/G1/D1 / G2/R2/D2/D2B / G3/R3/D3/D3B / G4/D4B
#   0x80001000  tohost（NC）
#   0x8000_4000  X（**cacheable + shareable**，64 B 行对齐）
#
# 判据（位图，0 = 全过；失败码 0xC0CB0000|bitmap）:
#   bit0 SIG[0] == V1            （前置条件：hart1 确实持有 V1 的副本）
#   bit1 SIG[1] == 0             （**witness**：hart1 的副本被跨核无线化）
#   bit2 hart0 的 P1 读 == 0      （L2 那一半是 no-writeback invalidate）
#   bit3 SIG[2] == V2            （flush 后对端读到新值）
#   bit4 hart0 的 P2 读 == V2
#   bit5 SIG[3] == V4            （clean 后对端仍读到 V4，且行未被顺手失效）
#   bit6 SIG[4] == hart0 的 P4 读 （并发 CMO 后两侧一致）
#   bit7 hart0 的 P4 读 == V4    （并发 flush 不改数据）
#
# 参加一致性的两个 hart 都置 `MSMPR.SMPEN = 1`（R3S1 p157，复位 0），并打开
# `mxstatus.CUSTISAEE`。hart2/3 只按 mhartid 分流后自旋，不碰 NC/CMO。
#
# @spec-ref: spec/ip/cmo.md §4（跨核边界）、§5（验证映射）
# @spec-ref: spec/ip/isa.md §2.10（18 条 Cache 指令的 as-built 语义）
# @spec-ref: spec/design/mas_cluster.md §4.6（共享 L2 / 一致性序列）
# @spec-ref: spec/design/assumptions.md A-108（invalidate 不回写）
# @spec-ref: R3S1 §18.4.5/§18.4.8/§18.4.9；p.91–92（shareable 页由硬件维护一致性）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ SYN,      0x80001100
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ MSMPR,    0x7f3
    .equ MXSTATUS, 0x7c0

    .equ S_R0,     0x00
    .equ S_R1,     0x08
    .equ S_G1,     0x10
    .equ S_D1,     0x18
    .equ S_G2,     0x20
    .equ S_R2,     0x28
    .equ S_D2,     0x30
    .equ S_D2B,    0x38
    .equ S_G3,     0x40
    .equ S_R3,     0x48
    .equ S_D3,     0x50
    .equ S_D3B,    0x58
    .equ S_G4,     0x60
    .equ S_D4B,    0x68

    .equ V1, 0xA1A10001
    .equ V2, 0xA2A20002
    .equ V4, 0xA4A40004

    .equ NCMO, 8                    # P4：每个 hart 的并发 CMO 次数

    # bits31:20 = 子操作/选择子，bits19:15 = rs1（编码见 openpif_core_defs_pkg）
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_CPA,   0x029      # 按 PA clean（保留行）
    .equ C_DCACHE_IPA,   0x02a      # 按 PA invalidate（不回写）
    .equ C_DCACHE_CIPA,  0x02b      # 按 PA clean+invalidate（= flush）

    .equ XREG, 19                   # x19(s3) 持有 X 的地址（CMO 的 rs1）

_start:
    csrr    s0, mhartid
    li      t0, 2
    bltu    s0, t0, 1f
spin0:                              # hart2/3：不参与，纯自旋
    j       spin0
1:
    csrrsi  zero, MSMPR, 1          # MSMPR.SMPEN = 1（复位 0；否则不收/不发广播）
    li      t0, 0x400000            # mxstatus.CUSTISAEE（CMO 门控）
    csrs    MXSTATUS, t0
    bnez    s0, worker_h1
    j       master

# ---------------------------------------------------------------------------
# hart0：发起 CMO 的一侧 + 收尾自检
# ---------------------------------------------------------------------------
master:
    li      t0, SYN
    sd      zero, S_R0(t0)
    sd      zero, S_R1(t0)
    sd      zero, S_G1(t0)
    sd      zero, S_D1(t0)
    sd      zero, S_G2(t0)
    sd      zero, S_R2(t0)
    sd      zero, S_D2(t0)
    sd      zero, S_D2B(t0)
    sd      zero, S_G3(t0)
    sd      zero, S_R3(t0)
    sd      zero, S_D3(t0)
    sd      zero, S_D3B(t0)
    sd      zero, S_G4(t0)
    sd      zero, S_D4B(t0)

    li      t1, SIG_BASE
    sd      zero, 0x00(t1)
    sd      zero, 0x08(t1)
    sd      zero, 0x10(t1)
    sd      zero, 0x18(t1)
    sd      zero, 0x20(t1)
    sd      zero, 0x28(t1)
    sd      zero, 0x30(t1)
    sd      zero, 0x38(t1)

    li      s3, XVAR                # x19 = X 的地址（CMO 的 rs1）

    # ===================== P1：invalidate 的跨核 witness =====================
    li      t2, V1
    sd      t2, 0(s3)               # X = V1（只到 L2，dirty；存储器仍 0）
    fence   rw, rw
    li      t3, 1
    sd      t3, S_R0(t0)            # 放行 hart1 建立副本
wait_r1:
    ld      a0, S_R1(t0)
    beqz    a0, wait_r1             # hart1 已读到 V1 并写好 SIG[0]
    TH_CMO_RS1 C_DCACHE_IPA, XREG   # L1D invalidate + L2 invalidate(不回写) + 广播
    fence   rw, rw
    li      t3, 1
    sd      t3, S_G1(t0)            # 放行 hart1 复读
wait_d1:
    ld      a0, S_D1(t0)
    beqz    a0, wait_d1
    ld      a1, 0(s3)               # hart0 自己的 P1 读（期望 0）
    li      t1, SIG_BASE
    ld      a2, 0x00(t1)            # SIG[0]：hart1 的首读（期望 V1）
    ld      a3, 0x04(t1)            # SIG[1]：hart1 的复读（期望 0 = witness）

    li      s1, 0                   # s1 = 位图
    li      t4, V1
    beq     a2, t4, p1_b0_ok
    ori     s1, s1, 0x01
p1_b0_ok:
    beqz    a3, p1_b1_ok
    ori     s1, s1, 0x02
p1_b1_ok:
    beqz    a1, p1_b2_ok
    ori     s1, s1, 0x04
p1_b2_ok:

    # ===================== P2：flush（clean+invalidate）=====================
    li      t0, SYN
    li      t3, 1
    sd      t3, S_G2(t0)            # 放行 hart1 写 V2
wait_r2:
    ld      a0, S_R2(t0)
    beqz    a0, wait_r2
    ld      a0, 0(s3)               # hart0 填一份 X（V2）
    fence   rw, rw
    TH_CMO_RS1 C_DCACHE_CIPA, XREG  # flush：L2 写回 V2 + 失效 + 广播
    fence   rw, rw
    li      t3, 1
    sd      t3, S_D2(t0)
wait_d2b:
    ld      a0, S_D2B(t0)
    beqz    a0, wait_d2b
    ld      a1, 0(s3)               # hart0 的 P2 读（期望 V2）
    li      t1, SIG_BASE
    ld      a2, 0x08(t1)            # SIG[2]：hart1 的 P2 读
    li      t4, V2
    beq     a2, t4, p2_b3_ok
    ori     s1, s1, 0x08
p2_b3_ok:
    beq     a1, t4, p2_b4_ok
    ori     s1, s1, 0x10
p2_b4_ok:

    # ===================== P3：clean（保留行）=====================
    li      t0, SYN
    li      t3, 1
    sd      t3, S_G3(t0)            # 放行 hart1 写 V4
wait_r3:
    ld      a0, S_R3(t0)
    beqz    a0, wait_r3
    ld      a0, 0(s3)               # hart0 填一份 X（V4）
    fence   rw, rw
    TH_CMO_RS1 C_DCACHE_CPA, XREG   # clean：L2 写回 V4、**保留行**、广播 Clean
    fence   rw, rw
    li      t3, 1
    sd      t3, S_D3(t0)
wait_d3b:
    ld      a0, S_D3B(t0)
    beqz    a0, wait_d3b
    li      t1, SIG_BASE
    ld      a2, 0x0c(t1)            # SIG[3]：hart1 的 P3 读
    li      t4, V4
    beq     a2, t4, p3_b5_ok
    ori     s1, s1, 0x20
p3_b5_ok:

    # ===================== P4：并发 CMO（不互锁）=====================
    li      t0, SYN
    li      t3, 1
    sd      t3, S_G4(t0)            # 与 hart1 同时开始，之后无同步点
    li      s2, NCMO
p4_loop0:
    TH_CMO_RS1 C_DCACHE_CIPA, XREG
    addi    s2, s2, -1
    bnez    s2, p4_loop0
    fence   rw, rw
wait_d4b:
    ld      a0, S_D4B(t0)
    beqz    a0, wait_d4b
    ld      a1, 0(s3)               # hart0 的 P4 读
    li      t1, SIG_BASE
    ld      a2, 0x10(t1)            # SIG[4]：hart1 的 P4 读
    beq     a1, a2, p4_b6_ok
    ori     s1, s1, 0x40
p4_b6_ok:
    li      t4, V4
    beq     a1, t4, p4_b7_ok
    ori     s1, s1, 0x80
p4_b7_ok:

    # ===================== 收尾 =====================
    li      t1, SIG_BASE
    sd      s1, 0x1c(t1)            # SIG[7] = 位图
    bnez    s1, fail
    j       pass

fail:
    li      t1, TOHOST
    li      t2, 0xC0CB0000
    or      t2, t2, s1
    sd      t2, 0(t1)
1:  j       1b

pass:
    li      t1, TOHOST
    li      t2, 1
    sd      t2, 0(t1)
1:  j       1b

# ---------------------------------------------------------------------------
# hart1：被广播的一侧（持有副本 → 被 snoop → 复读）
# ---------------------------------------------------------------------------
worker_h1:
    li      s3, XVAR

    # ---- P1：先建立 X 的副本，再在 hart0 的 ipa 之后复读 ----
wait_r0:
    li      t0, SYN
    ld      a0, S_R0(t0)
    beqz    a0, wait_r0
    ld      a0, 0(s3)               # 读 X（期望 V1），建立本核副本
    fence   rw, rw
    li      t1, SIG_BASE
    sd      a0, 0x00(t1)            # SIG[0]
    li      t0, SYN
    li      t3, 1
    sd      t3, S_R1(t0)            # 通报「已建立副本」
wait_g1:
    ld      a0, S_G1(t0)
    beqz    a0, wait_g1
    ld      a1, 0(s3)               # **witness**：hart0 的 ipa 之后
    fence   rw, rw
    li      t1, SIG_BASE
    sd      a1, 0x04(t1)            # SIG[1]（期望 0）
    li      t0, SYN
    li      t3, 1
    sd      t3, S_D1(t0)

    # ---- P2：写 V2，等 hart0 flush，再读 ----
wait_g2:
    li      t0, SYN
    ld      a0, S_G2(t0)
    beqz    a0, wait_g2
    li      t2, V2
    sd      t2, 0(s3)
    fence   rw, rw
    li      t0, SYN
    li      t3, 1
    sd      t3, S_R2(t0)
wait_d2:
    ld      a0, S_D2(t0)
    beqz    a0, wait_d2
    ld      a1, 0(s3)               # 期望 V2（来自存储器/重新填充）
    fence   rw, rw
    li      t1, SIG_BASE
    sd      a1, 0x08(t1)            # SIG[2]
    li      t0, SYN
    li      t3, 1
    sd      t3, S_D2B(t0)

    # ---- P3：写 V4，等 hart0 clean，再读 ----
wait_g3:
    li      t0, SYN
    ld      a0, S_G3(t0)
    beqz    a0, wait_g3
    li      t2, V4
    sd      t2, 0(s3)
    fence   rw, rw
    li      t0, SYN
    li      t3, 1
    sd      t3, S_R3(t0)
wait_d3:
    ld      a0, S_D3(t0)
    beqz    a0, wait_d3
    ld      a1, 0(s3)               # 期望 V4（clean 保留行，值必须对）
    fence   rw, rw
    li      t1, SIG_BASE
    sd      a1, 0x0c(t1)            # SIG[3]
    li      t0, SYN
    li      t3, 1
    sd      t3, S_D3B(t0)

    # ---- P4：与 hart0 并发做 NCMO 次 flush ----
wait_g4:
    li      t0, SYN
    ld      a0, S_G4(t0)
    beqz    a0, wait_g4
    li      s2, NCMO
p4_loop1:
    TH_CMO_RS1 C_DCACHE_CIPA, XREG
    addi    s2, s2, -1
    bnez    s2, p4_loop1
    fence   rw, rw
    ld      a1, 0(s3)               # 与 hart0 的读比对（两侧一致）
    fence   rw, rw
    li      t1, SIG_BASE
    sd      a1, 0x10(t1)            # SIG[4]
    li      t0, SYN
    li      t3, 1
    sd      t3, S_D4B(t0)
1:  j       1b
