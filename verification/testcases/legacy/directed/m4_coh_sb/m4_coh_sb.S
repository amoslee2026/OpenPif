#=============================================================================
# m4_coh_sb.S —— 多核一致性「最终双向可见性」用例（SB 形状 + 硬化同步）
#
# 形状（保留 SB 的本质）：hart0 写 x；hart1 写 y；然后各自读对方。
#
# 为什么要硬化（2026-11-16）：
#   原始的裸 SB（两 hart 只做 ready 握手就各自 store→load）在 RVWMO 下是**多解**的
#   —— (1,1)/(1,0)/(0,1) 都合法，只有 (0,0) 被禁止。4 发射树把 hart0 的轮询放宽了
#   16 拍，临界区提前进入，于是同一份 RTL 合法地给出 (0,1)，而旧的 expected.txt
#   把当时 RTL 的偶然取值 (1,1) 固化成判据 ⇒ 假红。
#   本用例的定位改为「**最终双向可见性**」：在两段 store 之后各加 `fence rw,rw`
#   + 一轮 done2 握手，保证「本 hart 的 store 已对对方可见」之后才做 load，
#   因此 (1,1) 是**确定性**结果。
#   裸 SB 的架构约束（禁止 (0,0)、允许多解）由 `m4_coh_sb_relax` 覆盖。
#
# 判据（程序内自检 + signature）:
#   `!(res0 == 0 && res1 == 0)` → tohost=1；否则 tohost=0xC0DE_SB00。
#   signature 记录 res0/res1（硬化后恒为 1/1）。
#
# 同步（全部走 NC 窗口，避免把「同步变量本身」的可见性问题混进来）:
#   0x8000_1100 ready[h] / 0x8000_1180 done[h] / 0x8000_1200 res[h]
#   0x8000_1280 go（放行） / 0x8000_1300 done2[h]（本轮 store 已可见的握手）
# 共享数据（**cacheable + shareable**）:
#   0x8000_4000 x / 0x8000_4040 y（不同 64 B 行，避免伪共享掩盖问题）
#
# 所有参与的 hart 必须先把 `MSMPR.SMPEN` 置 1（R3S1 PDF p157；复位 0）。
#
# @spec-ref: spec/design/mas_cluster.md §4.5、§6
# @spec-ref: spec/design/assumptions.md A-154（shareable = PMA 窗口）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ READY,    0x80001100
    .equ DONE,     0x80001180
    .equ RES,      0x80001200
    .equ GOBASE,   0x80001280
    .equ DONE2,    0x80001300       # done2[h]：本 hart 的 store 已对对方可见
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ YVAR,     0x80004040
    .equ MSMPR,    0x7f3

_start:
    csrr    s0, mhartid
    li      t0, 2
    bltu    s0, t0, 1f
    # hart2/3：本用例不使用 → 直接停住
6:  j       6b
1:
    csrrsi  zero, MSMPR, 1          # 本核加入多核一致性

    bnez    s0, sb_hart1

# ---------------------------------------------------------------------------
# hart0
# ---------------------------------------------------------------------------
sb_hart0:
    li      t2, READY               # 清同步变量
    sd      zero,  0(t2)
    sd      zero,  8(t2)
    li      t3, DONE
    sd      zero,  0(t3)
    sd      zero,  8(t3)
    li      t4, RES
    sd      zero,  0(t4)
    sd      zero,  8(t4)
    li      t5, GOBASE
    sd      zero, 0(t5)
    li      t5, DONE2
    sd      zero, 0(t5)
    sd      zero, 8(t5)

    li      t6, XVAR                # x = 0, y = 0（cacheable 写）
    sd      zero, 0(t6)
    li      t6, YVAR
    sd      zero, 0(t6)

    li      t5, GOBASE              # 放行
    li      t6, 1
    sd      t6, 0(t5)

    li      t2, READY               # ready[0] = 1
    sd      t6, 0(t2)

wait_peer_ready:
    ld      a0, 8(t2)               # ready[1]
    beqz    a0, wait_peer_ready

    # ---- 关键段：写 x = 1 → 发布 → 等对方发布 → 读 y ----
    li      t6, XVAR
    li      a4, 1
    sd      a4, 0(t6)               # x = 1（触发广播失效）
    fence   rw, rw                  # store 先于 done2 可见（其它实现用；本核 store
                                    #   在 MEM 级等一致性完成，天然满足）

    li      a5, DONE2
    li      a4, 1
    sd      a4, 0(a5)               # done2[0] = 1

wait_peer_done2:
    ld      a0, 8(a5)               # done2[1]
    beqz    a0, wait_peer_done2
    fence   rw, rw                  # 观察到对方发布之后才做 load

    li      t6, YVAR
    ld      a0, 0(t6)               # r0 = y（此时 y=1 已可见）

    li      t4, RES
    sd      a0, 0(t4)               # res0

    li      t3, DONE
    li      t6, 1
    sd      t6, 0(t3)               # done[0] = 1

wait_peer_done:
    ld      a1, 8(t3)               # done[1]
    beqz    a1, wait_peer_done

    li      t4, RES
    ld      a0, 0(t4)               # res0
    ld      a1, 8(t4)               # res1

    li      t1, SIG_BASE
    sd      a0, 0x00(t1)
    sd      a1, 0x08(t1)

    # 禁止 res0 == 0 && res1 == 0
    or      a2, a0, a1
    beqz    a2, sb_fail
    j       sb_pass

sb_fail:
    li      t0, TOHOST
    li      t1, 0xC0DE5B00
    sd      t1, 0(t0)
5:  j       5b

sb_pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
4:  j       4b

# ---------------------------------------------------------------------------
# hart1
# ---------------------------------------------------------------------------
sb_hart1:
    li      t5, GOBASE
1:  ld      t6, 0(t5)               # 等 go
    beqz    t6, 1b

    li      t2, READY               # ready[1] = 1
    li      t6, 1
    sd      t6, 8(t2)

wait_peer_ready1:
    ld      a0, 0(t2)               # ready[0]
    beqz    a0, wait_peer_ready1

    # ---- 关键段：写 y = 1 → 发布 → 等对方发布 → 读 x ----
    li      t6, YVAR
    li      a4, 1
    sd      a4, 0(t6)               # y = 1（触发广播失效）
    fence   rw, rw                  # store 先于 done2 可见

    li      a5, DONE2
    li      a4, 1
    sd      a4, 8(a5)               # done2[1] = 1

wait_peer_done20:
    ld      a0, 0(a5)               # done2[0]
    beqz    a0, wait_peer_done20
    fence   rw, rw                  # 观察到对方发布之后才做 load

    li      t6, XVAR
    ld      a0, 0(t6)               # r1 = x（此时 x=1 已可见）

    li      t4, RES
    sd      a0, 8(t4)               # res1

    li      t3, DONE
    li      t6, 1
    sd      t6, 8(t3)               # done[1] = 1

2:  j       2b
