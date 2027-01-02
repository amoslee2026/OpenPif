# =============================================================================
# plic_seip.s — PLIC S context + 中断委托（mideleg.SEIP）→ S 态 stvec 入口
#
# 覆盖的参考 TB 全量例域：`plic_int`（外部中断链路）。官方用例只做 M context；
#   本用例补 **S context + mideleg 委托 + sret 回边** 这条路径：
#     PLIC(源 6) → S context enable/threshold → seip → mideleg[9]
#     → sie.SEIE/sstatus.SIE → stvec 入口 → claim/complete → sret 回 s_main
#
# 判据（任一不符 → FAILC + __fail）
#   1) scause == 0x8000_0000_0000_0009（Interrupt|9 = supervisor external）
#   2) S handler 的 claim 读回 == 6，complete 后 sip.SEIP 撤销
#   3) 有效处理 1 次；s_main 的 RMW 计数 == 实际循环次数（中断精确保存/恢复）
#   4) 退出：S 态 ecall（medeleg=0 ⇒ 非委托）→ M 态 m_handler，
#      mcause==9 且 mstatus.MPP==S（证明委托只作用于中断）
#
# 注入：`args.txt` 的 `+plic_src=6 +plic_delay=200 +require_claim=1`
# @spec-ref spec/ip/exceptions.md §3.1–§3.5（委托 / sret）
# @spec-ref spec/ip/system.md（PLIC S context 寄存器）
# =============================================================================
  .include "ext_common.inc"

  .equ PLIC,      0xb0000000
  .equ SRC,       6
  .equ PRIO,      (4 * SRC)
  .equ EN_S,      0x2080        # enable，S context（bits31:0）
  .equ THR_S,     0x201000
  .equ CLAIM_S,   0x201004
  .equ NITER,     300000

  .data
  .align 6
rmw_area:
  .dword 0

  .text
  .global main
main:
  csrc    mstatus, 8
  la      t0, m_handler
  csrw    mtvec, t0
  la      t0, s_handler
  csrw    stvec, t0

  li      s7, 0                 # done（S 态）
  li      s2, 0                 # claim
  li      s3, 0                 # 有效处理次数
  la      s5, rmw_area
  li      t0, 0
  sd      t0, 0(s5)

  # ---- PLIC S context --------------------------------------------------------
  li      s0, (PLIC + PRIO)
  li      t0, 7
  sw      t0, 0(s0)
  li      s0, (PLIC + EN_S)
  li      t0, (1 << SRC)
  sw      t0, 0(s0)
  li      s0, (PLIC + THR_S)
  sw      zero, 0(s0)
  li      s0, (PLIC + CLAIM_S)

  li      t0, (1 << 9)          # mideleg.SEIP
  csrs    mideleg, t0
  csrs    sie, t0               # sie.SEIE
  li      t0, 2                 # sstatus.SIE
  csrs    sstatus, t0

  # ---- 进 S 态 ---------------------------------------------------------------
  la      t0, s_main
  csrw    mepc, t0
  li      t0, 0x1800            # 清 MPP
  csrc    mstatus, t0
  li      t0, 0x800             # MPP=S
  csrs    mstatus, t0
  mret

# ---- S 态主体 ----------------------------------------------------------------
s_main:
  li      a0, NITER
swait:
  bnez    s7, sdone
  ld      t0, 0(s5)
  addi    t0, t0, 1
  sd      t0, 0(s5)
  addi    a0, a0, -1
  bnez    a0, swait
sdone:
  # 超时（a0==0 且 s7==0）与正常唤醒都走这里：用 s7 区分
  beqz    s7, s_timeout
  li      t0, 1
  bne     s3, t0, s_bad_cnt
  li      t0, SRC
  bne     s2, t0, s_bad_claim
  ld      t1, 0(s5)
  li      t0, NITER
  sub     t0, t0, a0
  bne     t1, t0, s_bad_rmw
  ecall                         # 正常退出：S ecall → M handler
  FAILC   0x58                  # 'X'：ecall 没有进 M handler

s_timeout:   FAILC 0x57         # 'W'
s_bad_cnt:   FAILC 0x43
s_bad_claim: FAILC 0x44
s_bad_rmw:   FAILC 0x52

  .align 6
m_handler:
  csrr    t3, mcause
  li      t4, 9                 # S 态 ecall
  bne     t3, t4, m_bad_cause
  # 非委托的 S 态 ecall 进 M：MPP=S（SPP 只在"陷入 S"时更新，这里必须读 MPP）
  csrr    t3, mstatus
  srli    t3, t3, 11
  andi    t3, t3, 3
  li      t4, 1                 # PRV_S
  bne     t3, t4, m_bad_spp
  beqz    s7, m_bad_done        # 上面 sdone 的检查没跑完就进 M ⇒ 失败
  DONE
m_bad_cause: FAILC 0x4d         # 'M'
m_bad_spp:   FAILC 0x50         # 'P'
m_bad_done:  FAILC 0x37         # '7'

  .align 6
s_handler:
  csrr    t3, scause
  li      t4, 0x8000000000000009
  bne     t3, t4, sh_bad
  lw      t1, 0(s0)             # claim（S context）
  beqz    t1, sh_out            # complete 未 drain 的重入窗口
  li      t3, SRC
  bne     t1, t3, sh_bad
  sw      t1, 0(s0)             # complete
  mv      s2, t1
  addi    s3, s3, 1
  li      s7, 1
sh_out:
  sret
sh_bad:
  li      s3, 0x7f
  li      s7, 1
  sret
