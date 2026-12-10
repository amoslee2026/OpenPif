# =============================================================================
# wfi_wake.s — WFI 睡眠 + PLIC 外部中断唤醒（对应官方 `sleep` 域）
#
# 官方 `sleep` 用 APB timer1 → PLIC 源 18；本用例用 TB 直接注入的 PLIC 源 7，
# 避开 APB timer 模型差异，只判「WFI 不丢中断、能被外部中断唤醒并完成 claim/complete」。
#
# 判据（任一不符 → FAILC + __fail）
#   1) wfi 之后被 MEIP 唤醒，且有效处理 1 次
#   2) mcause == 0x8000_0000_0000_000B，claim == 7
#   3) complete 后 mip.MEIP 撤销
#   4) rdtime 单调：唤醒后时间晚于进 wfi 之前（mtime 由 TB 自由计数）
#   5) WFI 之后普通访存正常（醒来不是假唤醒：DRAM 读回写入值）
#
# 注入：`args.txt` 的 `+plic_src=7 +plic_delay=200 +require_claim=1`
# @spec-ref spec/ip/system.md §3（wfi / 睡眠与中断唤醒）
# =============================================================================
  .include "ext_common.inc"

  .equ PLIC,     0xb0000000
  .equ SRC,      7
  .equ PRIO,     (4 * SRC)
  .equ EN_M,     0x2000
  .equ THR_M,    0x200000
  .equ CLAIM_M,  0x200004

  .data
  .align 6
scratch:
  .dword 0

  .text
  .global main
main:
  csrc    mstatus, 8           # crt0 已开 MIE：配置完成前必须关
  la      t0, m_handler
  csrw    mtvec, t0

  li      s3, 0                # 有效处理次数
  li      s2, 0                # claim
  li      s7, 0                # done
  la      s5, scratch

  li      s0, (PLIC + PRIO)
  li      t0, 7
  sw      t0, 0(s0)
  li      s0, (PLIC + EN_M)
  li      t0, (1 << SRC)
  sw      t0, 0(s0)
  li      s0, (PLIC + THR_M)
  sw      zero, 0(s0)
  li      s0, (PLIC + CLAIM_M)

  li      t0, (1 << 11)        # MEIE
  csrs    mie, t0
  csrs    mstatus, 8           # MIE

  rdtime  s8                   # 进 wfi 之前的时间戳
  li      a0, 8                # 允许多次 wfi（注入可能晚于首次 wfi）
wfi_loop:
  bnez    s7, after
  wfi
  addi    a0, a0, -1
  bnez    a0, wfi_loop
  j       wfi_timeout

after:
  li      t0, 1
  bne     s3, t0, bad_cnt
  li      t0, SRC
  bne     s2, t0, bad_claim
  csrr    t1, mip
  li      t0, (1 << 11)
  and     t1, t1, t0
  bnez    t1, bad_meip
  rdtime  t1
  bgeu    s8, t1, bad_time      # 时间必须前进
  li      t0, 0x5a5a5a5a
  sd      t0, 0(s5)
  ld      t1, 0(s5)
  bne     t0, t1, bad_mem
  DONE

wfi_timeout: FAILC 0x57          # 'W'
bad_cnt:     FAILC 0x43
bad_claim:   FAILC 0x44
bad_meip:    FAILC 0x46
bad_time:    FAILC 0x54
bad_mem:     FAILC 0x52

  .align 6
m_handler:
  csrr    t3, mcause
  li      t4, 0x800000000000000b
  bne     t3, t4, h_bad
  lw      t1, 0(s0)
  beqz    t1, h_out            # complete 未 drain 的重入窗口
  li      t3, SRC
  bne     t1, t3, h_bad
  sw      t1, 0(s0)
  mv      s2, t1
  addi    s3, s3, 1
  li      s7, 1
h_out:
  mret
h_bad:
  li      s3, 0x7f
  li      s7, 1
  mret
