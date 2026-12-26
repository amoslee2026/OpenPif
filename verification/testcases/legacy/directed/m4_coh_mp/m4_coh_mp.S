#=============================================================================
# m4_coh_mp.S —— M4-C2-1 多核一致性 litmus：MP（message passing）
#
# 判据（R3S1 p91 / RISC-V RVWMO 的 MP 形状）:
#   hart0 先让从核把 `x = 0` 读进各自的私有 L1D，再写 `x = 1` 并在 NC 窗口
#   放行 `go`。每个从核在 `go` 之后重新读 `x`，**必须**看到 1。
#   看不到 1 ⇒ 说明 C2-1 的「写后失效 + 本核 L2 写回」没有生效。
#
# 为什么 `go` / `ready` / `done` 放在 NC 窗口而 `x` 放在 cacheable 段:
#   * `x` 必须是 **cacheable 且 shareable**（`openpif_pma_sh()`，A-154）才参与硬件
#     一致性——这正是被测对象；
#   * 同步变量放 NC（`0x80002000..0x8000_2FFF`，软件维护）⇒ 不受一致性影响，
#     用例的「放行时刻」本身没有歧义。
#
# 一致性序列（C2-1，mas_cluster.md §4.5）:
#   hart0 的 `x = 1`：L1D 单行 clean 落本核 L2 → 本核 L2 T_CMO FLUSH（写回存储器
#   并失效）→ 对其余每个 SMPEN=1 的核广播 snoop-inval（各自 L2 FLUSH + L1D 失效）
#   → 全 ack 后 hart0 的 L1D 才解冻，因此随后的 `go = 1`（NC 写）一定在
#   「x 的新值已在存储器、各核副本已失效」之后。
#
# 所有 4 个 hart 都必须先把 `MSMPR.SMPEN` 置 1（R3S1 PDF p157；复位 0）。
# `SMPEN=0` 时不广播：RTL 门在 `openpif_coh_l2.i_smpen`，确定性覆盖只有单测
# `verification/tb/unit/tb_openpif_coh.sv` C1/C3 + `+inject=always_bcast`；端到端用例（C2-8）未建。
#
# 存储器映射:
#   0x8000_0000  程序/数据
#   0x80002000  signature（32 × 32 bit）
#   0x8000_1100  ready[h]（NC）
#   0x8000_1180  done[h]（NC）
#   0x8000_1200  res[h]（NC，1 = 该核确实读到 x == 1）
#   0x8000_1280  go（NC，放行）
#   0x80001000  tohost
#   0x8000_4000  x（**cacheable + shareable**，64 B 行对齐）
#
# @spec-ref: spec/design/mas_cluster.md §4.5（as-built 序列）、§6（判据）
# @spec-ref: spec/design/assumptions.md A-154（shareable = PMA 窗口）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ READY,    0x80001100
    .equ DONE,     0x80001180
    .equ RES,      0x80001200
    .equ GOBASE,   0x80001280
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ MSMPR,    0x7f3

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
    # 每核自己把 MSMPR.SMPEN 置 1（M 态）
    csrrsi  zero, MSMPR, 1

    bnez    s0, worker

# ---------------------------------------------------------------------------
# hart0：主核
# ---------------------------------------------------------------------------
master:
    # 清同步变量（NC）
    li      t2, READY
    sd      zero,  0(t2)
    sd      zero,  8(t2)
    sd      zero, 16(t2)
    sd      zero, 24(t2)
    li      t3, DONE
    sd      zero,  0(t3)
    sd      zero,  8(t3)
    sd      zero, 16(t3)
    sd      zero, 24(t3)
    li      t4, GOBASE
    sd      zero, 0(t4)             # go
    sd      zero, 8(t4)             # seq（第二阶段放行）

    # 初始化共享数据（cacheable）：x = 0
    li      t5, XVAR
    sd      zero, 0(t5)

    # 放行从核：让它们先把 x=0 读进各自的私有 L1D
    li      t6, 1
    sd      t6, 0(t4)

    # 等所有从核 ready
wait_ready:
    li      t2, READY
    ld      a0,  8(t2)
    ld      a1, 16(t2)
    ld      a2, 24(t2)
    and     a3, a0, a1
    and     a3, a3, a2
    beqz    a3, wait_ready

    # ---- 关键：写 x = 1（cacheable+shareable ⇒ 触发广播失效）----
    li      t5, XVAR
    li      t6, 1
    sd      t6, 0(t5)

    # ---- 放行读侧：seq = 1（NC；写此变量之前本核 L1D 已被序列器冻结，
    #      所以这一步一定发生在「存储器已更新 + 各核副本已失效」之后）----
    li      t4, GOBASE
    sd      t6, 8(t4)

    # 等所有从核 done
wait_done:
    li      t3, DONE
    ld      a0,  8(t3)
    ld      a1, 16(t3)
    ld      a2, 24(t3)
    and     a3, a0, a1
    and     a3, a3, a2
    beqz    a3, wait_done

    # 汇总：res[1..3] 全 1 才算通过
    li      t2, RES
    ld      a0,  8(t2)
    ld      a1, 16(t2)
    ld      a2, 24(t2)
    and     a3, a0, a1
    and     a3, a3, a2

    li      t1, SIG_BASE
    sd      a0, 0x00(t1)
    sd      a1, 0x08(t1)
    sd      a2, 0x10(t1)
    sd      a3, 0x18(t1)

    beqz    a3, fail
    j       pass

fail:
    li      t0, TOHOST
    li      t1, 0xC0DE0000
    or      t1, t1, a3
    sd      t1, 0(t0)
8:  j       8b

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
7:  j       7b

# ---------------------------------------------------------------------------
# hart1..3：从核
# ---------------------------------------------------------------------------
worker:
    # ---- 1) 等主核放行（go，NC）----
    li      t0, GOBASE
1:  ld      t1, 0(t0)
    beqz    t1, 1b

    # ---- 2) 先把 x 读进本核私有 L1D（此时应为 0）----
    li      t2, XVAR
    ld      s1, 0(t2)

    # ---- 3) 报 ready（NC）----
    li      t3, READY
    slli    t4, s0, 3
    add     t3, t3, t4
    li      t5, 1
    sd      t5, 0(t3)

    # ---- 4) 等主核写完 x 并放行第二阶段（seq，NC）----
    li      t0, GOBASE
2:  ld      t1, 8(t0)
    beqz    t1, 2b

    # ---- 5) 重新读 x：本核副本应已被 snoop 失效 ⇒ 必须读到 1 ----
    li      t2, XVAR
    ld      s2, 0(t2)

    li      t5, 0
    li      t6, 1
    bne     s2, t6, 3f
    li      t5, 1
3:
    li      t3, RES
    slli    t4, s0, 3
    add     t3, t3, t4
    sd      t5, 0(t3)

    # ---- 6) done（NC）→ 自旋等待结束 ----
    li      t3, DONE
    add     t3, t3, t4
    sd      t6, 0(t3)

4:  j       4b
