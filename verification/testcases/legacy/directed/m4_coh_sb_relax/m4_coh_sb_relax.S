#=============================================================================
# m4_coh_sb_relax.S —— 裸 SB litmus：**只断言 RVWMO 禁止项 (0,0)**
#
# 与 `m4_coh_sb` 的区别（两者分工，见各自 README）：
#   * 本用例**不加 fence、不加第二轮握手** —— 保留 SB 的原始竞态形状：
#     hart0 写 x 后读 y、hart1 写 y 后读 x，两侧只有 ready 握手；
#   * 判据只有一条架构约束：**禁止 (res0==0 && res1==0)**。
#     RVWMO 允许 (1,1)/(1,0)/(0,1) 任一组合 —— 本用例对它们**全部放行**。
#
# 为什么签名是确定性的：
#   把「是否出现禁止项」这一个布尔写进 signature（正常为 1），
#   `(res0,res1)` 的具体取值**不参与**对拍 ⇒ 任何合法多解都 PASS，
#   只有 (0,0) 会失败。这是「litmus 的 expected 只固定架构禁止项」的落地。
#
# 判据（程序内自检 + signature）:
#   bad = (res0 == 0) && (res1 == 0)
#   signature[0] = bad ? 0 : 1     ⇒ 正常恒为 1（确定性）
#   tohost = 1（未出现禁止项）/ 0xC0DE5B00（出现 (0,0)）
#
# 同步（全部走 NC 窗口，避免把「同步变量本身」的可见性问题混进来）:
#   0x8000_1100 ready[h] / 0x8000_1180 done[h] / 0x8000_1200 res[h]
#   0x8000_1280 go（放行）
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

    # ---- 关键段：写 x = 1，然后读 y ----
    li      t6, XVAR
    li      a4, 1
    sd      a4, 0(t6)               # x = 1（触发广播失效）

    li      t6, YVAR
    ld      a0, 0(t6)               # r0 = y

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

    # 唯一断言：禁止 (0,0)。签名只固定这一个确定性字（其余保持 0）。
    or      a2, a0, a1              # a2 = 0 ⇔ 两个都读到 0 = 禁止项
    beqz    a2, sb_fail
    li      t1, SIG_BASE
    li      a3, 1
    sd      a3, 0x00(t1)            # sig[0] = 1（未出现禁止项）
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

    # ---- 关键段：写 y = 1，然后读 x ----
    li      t6, YVAR
    li      a4, 1
    sd      a4, 0(t6)               # y = 1（触发广播失效）

    li      t6, XVAR
    ld      a0, 0(t6)               # r1 = x

    li      t4, RES
    sd      a0, 8(t4)               # res1

    li      t3, DONE
    li      t6, 1
    sd      t6, 8(t3)               # done[1] = 1

2:  j       2b
