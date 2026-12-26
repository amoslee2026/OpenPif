#=============================================================================
# m4_cmo_ring.S —— M4-C2-2 litmus：**持行 AMO 与 L2 驱逐并发**（行级 CMO 环）
#
# 被测对象（`spec/design/mas_l2.md` §10、`spec/design/mas_cluster.md` §4.5、
# R3S1 p.91–92「cacheable && shareable 页由硬件维护一致性」）:
#   共享 L2 是唯一一致性点，且**严格 inclusive**（`openpif_l2.INCL_EN=1`）：
#   任何有效受害行在被复用前，MUST 先通过 `l2_inc_evict_*` 让持有该行 L1 副本
#   的核失效，并等 `openpif_coh_l2` 回 ack。L2 侧的这个等待有上限
#   （`INCL_TO` = 256 拍）：
#     * ack 在限内到达  ⇒ 正常路径（本用例要求）；
#     * ack 超时        ⇒ RTL 打 `[l2][INCL_TO] bankN 反标超时 …` 并**放弃严格
#                         inclusive**（只丢精度，不丢正确性）。
#
#   历史上出现过「环」（`rtl/l2/openpif_l2.sv` 的 C-02 注释）：受害行的持有核
#   正在等自己的写回队列排空（`sw_pend`），而 L2 的 bank 停在 `S_INCD` 不再受理
#   新请求 ⇒ 两边互等。**触发条件是两个 hart 同时活跃**：
#     持行 hart 在连续做 AMO（阻塞式读-改-写，会停在写回/clean 相位），
#     另一个 hart 在同一 L2 set 上连续填充（持续制造「有效受害行」）。
#   本用例就是把这个交叉**按拍重叠**地跑出来，而不是分段落串行做。
#
# 构造（不依赖替换策略的随机性）:
#   X      = 0x8000_4000（cacheable + shareable，64 B 行对齐）
#   填充行  = X + k·0x4000（k=1..32）：stride 0x4000 只改 PA[39:14]，
#            PA[13:6] 不变 ⇒ 33 条行映射到**同一个 L2 set/bank**（16 way）。
#   hart0：先把 X 读进本核 L1D（建立 presence），随后 **amoadd.w X, 1 × 128 次**
#          并在寄存器里累加「观察到的旧值」及其平方（旧值必须是 0..127 的排列）；
#   hart1：**同时**在 X 所在的 L2 set 上做 4 轮 × 32 条填充，并在每轮尾部回读校验
#          自己的 32 条行未被一致性风暴破坏。
#   32 条填充 > 16 way ⇒ X 的 L2 行在这种交叉下**必定**被驱逐（至少一次），
#   而此刻 hart0 的 AMO 正在飞 ⇒ 恰好压到 `S_INCD` 的 ack 等待窗口。
#
# 判据（位图，0 = 全过；失败码 0xC0DC0000|bitmap）:
#   bit0  X 终值 == 128            （AMO 与驱逐交叉时的丢失更新/旧值回写）
#   bit1  hart1 的填充行失配数 == 0（一致性风暴不得破坏无关行）
#   bit2  旧值和 == 0+1+…+127 = 8128
#   bit3  旧值平方和 == Σi² = 690880（二阶矩：集合不同但和相同也能抓住）
#   另：日志里 `[l2][INCL_TO]` 计数 MUST 为 0（不超时 ⇒ 无环），见 check.sh。
#
# 其它 hart（2/3）不进本用例：只做 `mhartid` 分流后自旋，不碰 NC/CMO/AMO。
#
# 存储器映射（RAM 1 MiB @ 0x8000_0000；NC 窗口 = 0x80002000..0x8000_2FFF）:
#   0x80002000  signature（32 × 32 bit，NC）
#   0x8000_1100  握手（NC）：GO/R0/R1/D0/D1/MIS
#   0x80001000  tohost（NC）
#   0x8000_4000  X（cacheable + shareable）
#   0x8000_8000..32 条同 set 填充行（stride 0x4000）
#
# @spec-ref: spec/design/mas_l2.md §10（inclusive 反标 / dirty 写回）
# @spec-ref: spec/design/mas_cluster.md §4.5（C2-2 一致性序列）
# @spec-ref: spec/ip/isa.md §2.3（LSU 阻塞式读-改-写）、§2.10（写穿等价）
# @spec-ref: R3S1 p.91–92（shareable 页由硬件维护一致性）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ SYN,      0x80001100
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ FILL0,    0x80008000          # = X + 1·0x4000
    .equ NFILL,    32
    .equ STRIDE,   0x4000
    .equ NAMO,     128
    .equ NROUND,   4
    .equ MSMPR,    0x7f3

    .equ S_GO,     0x00
    .equ S_R0,     0x08
    .equ S_R1,     0x10
    .equ S_D0,     0x18
    .equ S_D1,     0x20
    .equ S_MIS,    0x28

    .equ SUM_EXP,  8128                # 0+1+…+127
    .equ SQS_EXP,  690880              # Σ_{i=0..127} i²

_start:
    csrr    s0, mhartid
    li      t0, 2
    bltu    s0, t0, 1f
spin0:                                 # hart2/3：不参与，纯自旋
    j       spin0
1:
    csrrsi  zero, MSMPR, 1             # MSMPR.SMPEN = 1（复位 0；否则不收监听）
    bnez    s0, worker_h1
    j       master

# ---------------------------------------------------------------------------
# hart0：持行 hart —— 清场、放行，然后做 AMO（与 hart1 的填充**并发**）
# ---------------------------------------------------------------------------
master:
    li      t0, SYN
    sd      zero, S_GO(t0)
    sd      zero, S_R0(t0)
    sd      zero, S_R1(t0)
    sd      zero, S_D0(t0)
    sd      zero, S_D1(t0)
    sd      zero, S_MIS(t0)

    li      t1, SIG_BASE
    sd      zero, 0x00(t1)
    sd      zero, 0x08(t1)
    sd      zero, 0x10(t1)
    sd      zero, 0x18(t1)
    sd      zero, 0x20(t1)
    sd      zero, 0x28(t1)
    sd      zero, 0x30(t1)
    sd      zero, 0x38(t1)

    li      t2, XVAR
    sd      zero, 0(t2)
    fence   rw, rw

    li      t3, 1
    sd      t3, S_R0(t0)               # 本核就绪

wait_r1:
    ld      a0, S_R1(t0)               # 等 hart1 就绪 ⇒ 两个循环真正重叠
    beqz    a0, wait_r1
    li      t3, 1
    sd      t3, S_GO(t0)
    fence   rw, rw

    # ---- X 先进本核 L1D（建立 presence），再自增 NAMO 次 ----
    li      t1, XVAR
    ld      a0, 0(t1)
    fence   rw, rw

    li      s1, NAMO
    li      s2, 0                      # 旧值和
    li      s3, 0                      # 旧值平方和
    li      t3, 1
    li      t4, XVAR
amo_loop:
    amoadd.w a0, t3, (t4)              # a0 = 旧值
    add     s2, s2, a0
    mul     a1, a0, a0
    add     s3, s3, a1
    addi    s1, s1, -1
    bnez    s1, amo_loop
    fence   rw, rw
    li      t0, SYN
    li      t3, 1
    sd      t3, S_D0(t0)

wait_d1:
    ld      a0, S_D1(t0)
    beqz    a0, wait_d1

    # ---- 终检：X 终值 / hart1 失配数 ----
    fence   rw, rw
    li      t1, XVAR
    ld      a2, 0(t1)
    ld      a4, S_MIS(t0)

    li      s4, SIG_BASE
    sw      a2, 0x00(s4)               # SIG[0] X 终值
    sw      s2, 0x04(s4)               # SIG[1] 旧值和
    sw      s3, 0x08(s4)               # SIG[2] 旧值平方和
    sw      a4, 0x0c(s4)               # SIG[3] 填充行失配计数

    li      t0, 0
    li      t4, NAMO
    beq     a2, t4, c_sum
    ori     t0, t0, 1                  # bit0
c_sum:
    li      t4, SUM_EXP
    beq     s2, t4, c_sqs
    ori     t0, t0, 4                  # bit2
c_sqs:
    li      t4, SQS_EXP
    beq     s3, t4, c_mis
    ori     t0, t0, 8                  # bit3
c_mis:
    beqz    a4, c_done
    ori     t0, t0, 2                  # bit1
c_done:
    sw      t0, 0x10(s4)               # SIG[4] 位图
    bnez    t0, fail
    j       pass

fail:
    li      t1, TOHOST
    li      t2, 0xC0DC0000
    or      t2, t2, t0
    sd      t2, 0(t1)
fspin:
    j       fspin

pass:
    li      t1, TOHOST
    li      t2, 1
    sd      t2, 0(t1)
pspin:
    j       pspin

# ---------------------------------------------------------------------------
# hart1：填充 hart —— 在 X 的同一个 L2 set 上做 4 轮 × 32 条填充（与 AMO 并发）
# ---------------------------------------------------------------------------
worker_h1:
    li      t0, SYN
    li      t3, 1
    sd      t3, S_R1(t0)
    fence   rw, rw

wait_go:
    ld      a0, S_GO(t0)
    beqz    a0, wait_go

    li      s1, NROUND                 # 轮数
    li      s2, 0                      # 失配计数
    li      s5, 0                      # 轮号
    li      t5, STRIDE
round:
    li      s3, FILL0
    li      s6, NFILL
    slli    s7, s5, 8
    ori     s7, s7, 1                  # 本轮基值 = (r<<8)|1（非 0）
fill_w:
    sd      s7, 0(s3)
    add     s3, s3, t5
    addi    s7, s7, 1
    addi    s6, s6, -1
    bnez    s6, fill_w
    fence   rw, rw

    li      s3, FILL0
    li      s6, NFILL
    slli    s7, s5, 8
    ori     s7, s7, 1
fill_v:
    ld      a0, 0(s3)
    beq     a0, s7, v_ok
    addi    s2, s2, 1
v_ok:
    add     s3, s3, t5
    addi    s7, s7, 1
    addi    s6, s6, -1
    bnez    s6, fill_v
    addi    s5, s5, 1
    blt     s5, s1, round

    li      t0, SYN
    sd      s2, S_MIS(t0)
    fence   rw, rw
    li      t3, 1
    sd      t3, S_D1(t0)
wspin:
    j       wspin
