#=============================================================================
# m4_coh_lrsc.S —— M4-C2-2 litmus：跨核 LR/SC 全局监视器
#
# 被测对象（mas_cluster.md §7 / openpif_coh_l2 的 LRSC 监视器）:
#   * 某核 `lr.d` 建立保留（行粒度 PA[PAW-1:6]）；
#   * **别的核**写同一行 → 该核的保留必须被清（`o_rsv_clr` → LSU 的
#     `i_rsv_clr_ext`），随后的 `sc.d` 必须失败（rd = 1）；
#   * 没有别人干扰时 `sc.d` 必须成功（rd = 0）——防「监视器被卡死」。
#
# 两阶段协议（全部用 NC 窗口的握手变量定序，避免时序依赖）:
#   P1（负向）：hart1 lr.d X；hart2 对 X 写 2；hart1 等 hart2 的 `seq1` 之后
#              再 sc.d → **必须失败**（res1 = 1），且 X 仍是 2。
#   P2（正向）：hart1 先 lr.d X，无人干扰，立刻 sc.d → **必须成功**
#              （res2 = 0），X 变 7。
#
# 为什么 `seq1` 的写一定在 hart2 的 store 之后:
#   hart2 的 `sd 2, 0(X)` 是 cacheable+shareable ⇒ 触发写前失效广播；广播
#   完成前该核的 L1D 被序列器冻结，紧随其后的 `sd seq1`（NC）一定在
#   「保留已清」之后才发出。
#
# 存储器映射:
#   0x8000_0000  程序/数据
#   0x80002000  signature（32 × 32 bit）
#   0x8000_1100  ready[HART]（NC）
#   0x8000_1140  done[HART]（NC）
#   0x8000_1180  res[HART]（NC）
#   0x8000_1200  go / seq1 / seq2（NC）
#   0x80001000  tohost
#   0x8000_4000  X（**cacheable + shareable**，64 B 行对齐）
#
# @spec-ref: spec/design/mas_cluster.md §7（LR/SC 全局监视器）
# @spec-ref: spec/design/mas_l2.md §10（inclusive 反标与一致性面）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ READY,    0x80001100
    .equ DONE,     0x80001140
    .equ RES,      0x80001180
    .equ GOBASE,   0x80001200          # +0x00 go, +0x08 seq1, +0x10 seq2
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ MSMPR,    0x7f3
    .equ PROG,     0x80001040          # 进度标记：PROG + 4*hart

# 进度标记（调试用：卡住时 signature 里能看到每核走到哪一步）
.macro PROG_STEP hreg, val
    li      s7, PROG
    slli    s8, \hreg, 2
    add     s7, s7, s8
    li      s6, \val
    sw      s6, 0(s7)
.endm

# RV64A 的 lr.d / sc.d（工具链用 -march=rv64ia 编译）
.macro LR_D rd, rs1
    lr.d \rd, (\rs1)
.endm
.macro SC_D rd, rs2, rs1
    sc.d \rd, \rs2, (\rs1)
.endm

_start:
    csrr    s0, mhartid
    li      t0, 4
    bltu    s0, t0, 1f
    li      t0, 0xDEAD0000
    or      t0, t0, s0
    li      t1, TOHOST
    sd      t0, 0(t1)
9:  j       9b
1:
    csrrsi  zero, MSMPR, 1             # MSMPR.SMPEN = 1（复位 0）

    # 分派：hart1 → LR/SC 侧；hart2 → 写者侧；hart3 → 空闲；hart0 → 主核
    li      t0, 1
    beq     s0, t0, worker_h1
    li      t0, 2
    beq     s0, t0, worker_h2
    bnez    s0, idle
    j       master

# ---------------------------------------------------------------------------
# hart0：主核
# ---------------------------------------------------------------------------
master:
    PROG_STEP zero, 1
    # 清同步变量（NC）
    li      t2, READY
    sd      zero,  0(t2)
    sd      zero,  8(t2)
    sd      zero, 16(t2)
    li      t3, DONE
    sd      zero,  0(t3)
    sd      zero,  8(t3)
    sd      zero, 16(t3)
    li      t4, GOBASE
    sd      zero,  0(t4)
    sd      zero,  8(t4)
    sd      zero, 16(t4)

    # X = 1（cacheable + shareable）
    li      t5, XVAR
    li      t6, 1
    sd      t6, 0(t5)

    # 放行
    li      t6, 1
    sd      t6, 0(t4)                  # go
    PROG_STEP zero, 2

    # 等两个 worker ready
wait_ready:
    PROG_STEP zero, 3
    li      t2, READY
    ld      a0,  8(t2)
    ld      a1, 16(t2)
    and     a3, a0, a1
    beqz    a3, wait_ready

    # 等两个 worker done
wait_done:
    PROG_STEP zero, 4
    li      t3, DONE
    ld      a0,  8(t3)
    ld      a1, 16(t3)
    and     a3, a0, a1
    beqz    a3, wait_done

    PROG_STEP zero, 5
    # 自检：res1 == 1（P1 的 SC 必须失败）、res2 == 0（P2 的 SC 必须成功）、
    #       X 最终 == 7
    li      t2, RES
    ld      a0,  8(t2)                 # res[1]：P1，1 = SC 失败（期望）
    ld      a1, 16(t2)                 # res[2]：P2，0 = SC 成功（期望）
    li      t5, XVAR
    ld      a2, 0(t5)                  # X 终值，期望 7

    li      t1, SIG_BASE
    sd      a0, 0x00(t1)
    sd      a1, 0x08(t1)
    sd      a2, 0x10(t1)

    li      t6, 0
    li      t0, 1
    bne     a0, t0, fail
    bnez    a1, fail
    li      t0, 7
    bne     a2, t0, fail
    li      t6, 1
    sd      t6, 0x18(t1)

    beqz    t6, fail
    j       pass

fail:
    li      t0, TOHOST
    li      t1, 0xC0DE0000
    sd      t1, 0(t0)
6:  j       6b

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
5:  j       5b

idle:
    li      t3, DONE
    sd      zero, 24(t3)               # hart3 的 done 槽恒 0（主核只看 hart1/2）
4:  j       4b

# ---------------------------------------------------------------------------
# hart1：LR/SC 侧
# ---------------------------------------------------------------------------
worker_h1:
    PROG_STEP s0, 1
    li      t0, GOBASE
1:  ld      t1, 0(t0)                  # 等 go
    beqz    t1, 1b
    PROG_STEP s0, 2

    # ---- P1：lr.d X（此时 X == 1）----
    li      t2, XVAR
    LR_D    s1, t2                     # s1 = 旧值（应为 1）
    PROG_STEP s0, 3

    # 报 ready[1]
    li      t3, READY
    li      t5, 1
    sd      t5, 8(t3)

    PROG_STEP s0, 4
    # 等 hart2 的 store 完成（seq1）
    li      t0, GOBASE
2:  ld      t1, 8(t0)
    beqz    t1, 2b

    # ---- 保留应已被清空 ⇒ sc.d 必须失败（s2 = 1，且不写）----
    li      t6, 3
    SC_D    s2, t6, t2                 # s2 = 1 ⇒ 失败
    li      t3, RES
    sd      s2, 8(t3)
    PROG_STEP s0, 5

    # ---- P2：无人干扰的 lr.d/sc.d 必须成功 ----
    LR_D    s3, t2
    PROG_STEP s0, 6
    li      t6, 7
    SC_D    s4, t6, t2                 # s4 = 0 ⇒ 成功
    ld      s5, 16(t3)
    sd      s4, 16(t3)                 # res[2] = s4
    PROG_STEP s0, 7

    # done[1]
    li      t3, DONE
    li      t5, 1
    sd      t5, 8(t3)
3:  j       3b

# ---------------------------------------------------------------------------
# hart2：写者侧（打断 hart1 的保留）
# ---------------------------------------------------------------------------
worker_h2:
    PROG_STEP s0, 1
    li      t0, GOBASE
1:  ld      t1, 0(t0)                  # 等 go
    beqz    t1, 1b

    PROG_STEP s0, 2
    li      t3, READY
    li      t5, 1
    sd      t5, 16(t3)                 # ready[2] = 1（本核已就绪，主核要等这一位）
2:  ld      t1, 8(t3)                  # 等 hart1 建立保留
    beqz    t1, 2b

    # ---- 写 X（cacheable+shareable）⇒ 必须打断 hart1 的保留 ----
    li      t2, XVAR
    li      t5, 2
    sd      t5, 0(t2)
    PROG_STEP s0, 3

    # ---- 放行 hart1 的 SC（NC；写这里时本核 L1D 已解冻 ⇒ 广播已完成）----
    li      t0, GOBASE
    li      t5, 1
    sd      t5, 8(t0)                  # seq1
    PROG_STEP s0, 4

    # done[2]
    li      t3, DONE
    sd      t5, 16(t3)
3:  j       3b
