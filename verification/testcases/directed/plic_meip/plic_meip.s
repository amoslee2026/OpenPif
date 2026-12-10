# =============================================================================
# plic_meip.s — PLIC M context 外部中断：优先级/使能/阈值 → MEIP → claim/complete
#
# 覆盖的参考 TB 全量例域：`plic_int`（M 态外部中断经 PLIC 送核）
#   官方用例走 wfi + 源 16；本用例走**忙等 + 源 5**，把 PLIC 的
#   priority/enable/threshold/claim/complete 四段各自变成可判据的架构可见结果。
#
# 判据（全过 → crt0 __exit magic → TB PASS；任一不符 → FAILC + __fail）
#   1) mcause == 0x8000_0000_0000_000B（Interrupt|11 = machine external）
#   2) 中断入口 mepc 落在等待循环内（非 0、非 handler）
#   3) claim 读回 == 注入源号 5（阈值 0、优先级 7 ⇒ 必被选中）
#   4) complete 之后 mip.MEIP 撤销；handler 只**有效**处理 1 次
#      （PLIC complete 是退休后 drain 的 store，mret 后可能出现 claim==0 的
#       重入窗口 —— handler 按"claim==0 即空返回"处理，这是 PLIC 语义要求的）
#   5) 中断期间普通 DRAM 的 RMW 一笔不丢：rmw 计数 == 实际循环次数
#
# 注入：TB plusarg `+plic_src=5 +plic_delay=200`（vendor_axi_ram 的 PLIC 模型
#   把单拍脉冲锁存为 pending）；`+require_claim=1` 让 TB 自己核对 claim 真发生过。
#   与 run.sh / args.txt 同一份注入串（覆盖率通道读 `<case>/args.txt`）。
#
# @spec-ref spec/ip/exceptions.md §1.2/§5.3（中断 cause、入口语义）
# @spec-ref spec/ip/system.md（PLIC 寄存器线性地址与 claim/complete 语义）
# =============================================================================
  .include "ext_common.inc"

  .equ PLIC,     0xb0000000
  .equ SRC,      5
  .equ PRIO,     (4 * SRC)
  .equ EN_M,     0x2000        # enable，M context（bits31:0）
  .equ THR_M,    0x200000      # 优先级阈值
  .equ CLAIM_M,  0x200004      # claim/complete
  .equ NITER,    300000

  .data
  .align 6
rmw_area:
  .dword 0

  .text
  .global main
main:
  # crt0 已置 mstatus.MIE=1。先关中断再把 PLIC/flag 配好，否则优先级一写就可能
  # 进 handler，而 main 后面的清零会把 handler 的结论覆盖掉。
  csrc    mstatus, 8
  la      t0, m_handler
  csrw    mtvec, t0

  li      s1, 0                # done
  li      s2, 0                # claim 读回
  li      s3, 0                # 有效处理次数
  li      s4, 0                # 中断入口 mepc
  la      s5, rmw_area
  li      t0, 0
  sd      t0, 0(s5)

  # ---- PLIC M context -------------------------------------------------------
  li      s0, (PLIC + PRIO)
  li      t0, 7
  sw      t0, 0(s0)            # 优先级 7 > 阈值 0
  li      s0, (PLIC + EN_M)
  li      t0, (1 << SRC)
  sw      t0, 0(s0)            # 只使能源 5
  li      s0, (PLIC + THR_M)
  sw      zero, 0(s0)          # 阈值 0
  li      s0, (PLIC + CLAIM_M)

  li      t0, (1 << 11)        # mie.MEIE
  csrs    mie, t0
  csrs    mstatus, 8           # 从这里开始才可能进中断

  li      a0, NITER
wait:
  bnez    s1, checks
  ld      t0, 0(s5)
  addi    t0, t0, 1
  sd      t0, 0(s5)
  addi    a0, a0, -1
  bnez    a0, wait
  FAILC   0x41                 # 'A'：中断没来

checks:
  li      t0, 1
  bne     s3, t0, bad_cnt      # 1) 有效处理只一次
  li      t0, SRC
  bne     s2, t0, bad_claim    # 2) claim == 5
  beqz    s4, bad_epc          # 3) 入口 mepc 非 0
  # 4) MEIP 已撤销
  csrr    t1, mip
  li      t0, (1 << 11)
  and     t1, t1, t0
  bnez    t1, bad_meip
  # 5) RMW 计数 == 已执行循环次数（NITER - 剩余 a0）
  ld      t1, 0(s5)
  li      t0, NITER
  sub     t0, t0, a0
  bne     t1, t0, bad_rmw
  DONE

bad_cnt:   FAILC 0x43            # 'C'
bad_claim: FAILC 0x44            # 'D'
bad_epc:   FAILC 0x45            # 'E'
bad_meip:  FAILC 0x46            # 'F'
bad_rmw:   FAILC 0x52            # 'R'

  .align 6                     # 直接模式 mtvec
m_handler:
  csrr    t3, mcause
  li      t4, 0x800000000000000b
  bne     t3, t4, h_bad
  lw      t1, 0(s0)            # claim
  beqz    t1, h_out            # 空 claim：complete 还没 drain 的重入窗口
  li      t3, SRC
  bne     t1, t3, h_bad
  sw      t1, 0(s0)            # complete
  csrr    s4, mepc
  mv      s2, t1
  addi    s3, s3, 1
  li      s1, 1
h_out:
  mret

h_bad:
  li      s3, 0x7f             # 记错，让 checks 报 bad_cnt
  li      s1, 1
  mret
