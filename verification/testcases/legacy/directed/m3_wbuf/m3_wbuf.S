# =============================================================================
# m3_wbuf.S —— L1D 写回缓冲（WBUF）同址快照顺序定向用例（L2-U-07 回归）
#
# 缺陷（spec/design/mas_l2.md §11 L2-U-07）：
#   `openpif_l1d` 的 WBUF 用「最小 entry 号出队 + 最小空号分配」。同一行的两份
#   整行快照同时在队里时，若**新快照落在更小的 entry 号**（低号 entry 先释放再
#   被重分配），旧快照会后写、覆盖新数据（旧现象：m1_csr_trap 签名尾部归零）。
#
# 本用例的可观测点：L2 的副本（不是存储器）
#   L1D 是写回式 cache，但 **LSU 在每笔 store 之后发一次「按 PA 单行 clean」**
#   （`cacheop op=3`，见 openpif_core.sv / openpif_lsu_m3.sv），所以每一笔 store 都会
#   把该行的整行快照推进 WBUF，再由 L2 的写回通路（`l1d_l2 type=1`）落到 L2 行。
#   于是「WBUF 的出队顺序」直接决定 L2 副本的内容：
#     顺序正确 → L2 行 = 最新快照（offset0 = A、offset8 = B）；
#     顺序反转 → 旧快照后到，L2 行里的 offset8 退回旧值（本用例的 FAIL）。
#   观测方式：把被测行挤出 L1D（同 set 另两行），再 `ld` 回填 —— 回填数据来自
#   L2 副本；L1D 的 bank 引擎「WB 优先于 fill」，所以回填一定发生在该行的 WBUF
#   快照出队之后（顺序确定，不是碰运气）。
#   signature（0x80002000，NC 窗口）记录每轮回读值，ISS 给出的 golden 是
#   「架构上应有的值」（ISS 无 cache 模型），顺序反转时 MATCH 也会失败。
#
# 激励：每轮
#   1) 三条同 set 压力行连续「读-写」，制造驱逐 + clean 快照，把 WBUF 压到多份
#      pending（连续两笔 store 到同一行的间隔内写回组未排空是缺陷触发条件）；
#   2) 被测行 store A（offset 0）→ clean，产生旧快照 v1；
#   3) 中间插一次 L2 miss（冷行，L2 也没有 → 存储器取数，拉长写回组）；
#   4) 被测行 store B（offset 8）→ clean，产生新快照 v2；
#   5) 把被测行挤出 L1D，回填读回两处偏移并与 A/B 比较。
#
# 地址选择：bank = PA[6] = set[0]，L1D set = PA[13:6]（2 路/256 set，64B 行）。
#   全部行落在 bank0（PA[6]=0），set 用 0x80 步长在轮间轮换，压力行/中间 miss 行
#   用 0x4000 步长撞同一个 set（驱逐 + 脏行写回）。
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref spec/design/mas_memory.md §5.3（缺失/MSHR/写回）、§5.7（写回缓冲）
# @spec-ref spec/design/mas_l2.md §11 L2-U-07
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000

    # 压力行：set 0（PA[13:6]=0）、bank0 —— 三条行撞同一个 2 路 set
    .equ P_A,       0x80020000
    .equ P_B,       0x80030000
    .equ P_C,       0x80040000
    # 被测行基址：set 2、bank0；轮间步长 0x80 → set +2（仍是 bank0）
    .equ X_BASE,    0x80010080
    # 中间插的 miss 行：set 0、bank0（轮间步长 0x80）
    .equ MS_BASE,   0x80060000

    .equ A_VAL,     0x1111111100000001
    .equ B_VAL,     0x2222222200000002

    .equ ERR_WBUF,  1

_start:
    li      tp, SIG_BASE

    # ---- 压力行预热：写成脏行（后续轮转读写会不断驱逐它们）----
    li      s9, P_A
    li      s10, P_B
    li      s11, P_C
    li      t0, 0xAAAA0000AAAA0000
    sd      t0, 0(s9)
    sd      t0, 0(s10)
    sd      t0, 0(s11)

    li      s0, X_BASE              # 被测行
    li      s5, 0                   # 中间 miss 行的轮转偏移
    li      s1, 8                   # 轮数（signature 8 + 8 字）
    li      s2, 0
1:
    # ---- 1) 压力：三条同 set 行轮转「读-写」（驱逐 + 每笔 store 一次 clean）----
    ld      t1, 0(s9)
    sd      t1, 8(s9)
    ld      t1, 0(s10)
    sd      t1, 8(s10)
    ld      t1, 0(s11)
    sd      t1, 8(s11)

    # ---- 2) store1（offset 0）→ clean → 旧快照 v1 ----
    ld      t2, 0(s0)               # 先把被测行装进 cache
    li      t0, A_VAL
    sd      t0, 0(s0)

    # ---- 3) 中间插一次 L2 miss：冷行（L2 也没有）→ 存储器取数，拉长写回组 ----
    li      t3, MS_BASE
    add     t3, t3, s5
    ld      t4, 0(t3)

    # ---- 4) store2（offset 8，同一 cache line 的另一偏移）→ clean → 新快照 v2 ----
    li      t0, B_VAL
    sd      t0, 8(s0)

    # ---- 5) 把被测行挤出 L1D（同 set 另两行），再回填读回 ----
    li      t5, 0x4000
    add     t5, t5, s0
    ld      t5, 0(t5)
    li      t6, 0x8000
    add     t6, t6, s0
    ld      t6, 0(t6)
    ld      t1, 8(s0)               # 回填读：数据来自 L2 副本
    ld      t2, 0(s0)

    sd      t1, 0(tp)               # w[i]     = offset8 回读
    sd      t2, 64(tp)              # w[8 + i] = offset0 回读

    li      t0, B_VAL
    bne     t1, t0, err_wbuf
    li      t0, A_VAL
    bne     t2, t0, err_wbuf

    addi    tp, tp, 8
    addi    s0, s0, 0x80
    addi    s5, s5, 0x80
    addi    s1, s1, -1
    bnez    s1, 1b

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
2:
    j       2b

# =============================================================================
# 错误出口：tohost = (1<<16) | code
# =============================================================================
    .balign 4
err_wbuf:
    li      a0, ERR_WBUF
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
3:
    j       3b
