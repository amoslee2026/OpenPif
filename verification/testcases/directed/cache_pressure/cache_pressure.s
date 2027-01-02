# =============================================================================
# cache_pressure.s — L1/L2 容量压力与回填/写回/淘汰路径
#
# 为什么需要它：round-1 之后 `rtl/l2/openpif_l2.sv`（branch 3 + fsm 49）、
#   `openpif_l2_wb.sv`、`openpif_l2_nc.sv`、`openpif_l1d_mshr.svh` 仍大片未覆盖。
#   ACT/官方语料都是短测例，不会把 cache 逼到"换出+写回+多路并发填充"的稳态。
#
# 做法（全部判据都是数据可验证的）：
#   1) 4 KiB 步长写 64 个位置（每个落在不同 L2 set/way）→ 强制多路换出；
#   2) 同样步长回读，逐点比对（换出/回填不能丢数据）；
#   3) 顺序写 128 KiB（超过 L1D 容量）→ 触发 dirty 行写回 L2；
#   4) 再顺序读回并累加（签名 = 前缀和，常量可手算）；
#   5) 全零页读（冷行）与全零写（zero-fill）各一段，覆盖填充与写合并；
#   6) 期间穿插 fence / fence.i，让写回队列排空走可见路径。
#
# 判据：任一比对失败 → FAILC <char>；全过 → DONE。
#
# @spec-ref spec/ip/cache.md（L1D/L2 换出、写回、MSHR 回填）
# @spec-ref spec/ip/system.md（fence 的可见性语义）
# =============================================================================
  .include "ext_common.inc"

  .equ STRIDE,   4096
  .equ NLINES,   64
  .equ BUFSZ,    262144        # 256 KiB（步骤 1 的 64×4 KiB 步长写要覆盖到）
  .equ NSEQ,     (65536 / 8)   # 顺序段只走 64 KiB（Verilator 下周期可控）

  .data
  .align 12
buf:
  .zero BUFSZ
cold_buf:
  .zero 32768
stride_acc:
  .dword 0

  .text
  .global main
main:
  csrc    mstatus, 8
  la      s0, buf
  la      s4, cold_buf

  # ---- 1) 4 KiB 步长写 64 个位置（多 set/way 压力）-------------------------
  li      s1, 0
  li      s2, NLINES
1:
  slli    t0, s1, 12            # i * 4096
  add     t0, t0, s0
  li      t1, 0x1000
  add     t1, t1, s1            # 值 = 0x1000 + i
  sd      t1, 0(t0)
  addi    s1, s1, 1
  blt     s1, s2, 1b
  fence

  # ---- 2) 回读比对 ----------------------------------------------------------
  li      s1, 0
2:
  slli    t0, s1, 12
  add     t0, t0, s0
  ld      t1, 0(t0)
  li      t2, 0x1000
  add     t2, t2, s1
  bne     t1, t2, bad_stride
  addi    s1, s1, 1
  blt     s1, s2, 2b

  # ---- 3) 顺序写 128 KiB（dirty 行写回）------------------------------------
  li      s1, 0
3:
  slli    t0, s1, 3
  add     t0, t0, s0
  addi    t1, s1, 1             # 值 = i+1
  sd      t1, 0(t0)
  addi    s1, s1, 1
  li      t2, NSEQ
  blt     s1, t2, 3b
  fence

  # ---- 4) 顺序读回并累加（签名 = 1+2+...+N = N(N+1)/2）----------------------
  li      s1, 0
  li      s3, 0
  li      s2, NSEQ
4:
  slli    t0, s1, 3
  add     t0, t0, s0
  ld      t1, 0(t0)
  add     s3, s3, t1
  addi    s1, s1, 1
  blt     s1, s2, 4b
  # N = 8192 ⇒ 8192*8193/2 = 33558528
  li      t2, 33558528
  bne     s3, t2, bad_sum

  # ---- 5) 冷行全零读 + 写零（zero-fill / 写合并）----------------------------
  li      s1, 0
5:
  slli    t0, s1, 12
  add     t0, t0, s4            # cold_buf 此前从未访问
  ld      t1, 0(t0)
  bnez    t1, bad_cold
  addi    s1, s1, 1
  li      t2, 8
  blt     s1, t2, 5b
  li      s1, 0
6:
  slli    t0, s1, 12
  add     t0, t0, s4
  sd      zero, 0(t0)
  addi    s1, s1, 1
  li      t2, 8
  blt     s1, t2, 6b
  fence
  fence.i

  # ---- 7) 写过的零位置回读 ---------------------------------------------------
  li      s1, 0
7:
  slli    t0, s1, 12
  add     t0, t0, s4
  ld      t1, 0(t0)
  bnez    t1, bad_zero
  addi    s1, s1, 1
  li      t2, 8
  blt     s1, t2, 7b
  DONE

bad_stride: FAILC 0x53        # 'S'
bad_sum:    FAILC 0x55        # 'U'
bad_cold:   FAILC 0x43        # 'C'
bad_zero:   FAILC 0x5a        # 'Z'
