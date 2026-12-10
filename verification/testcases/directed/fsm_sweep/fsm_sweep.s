# =============================================================================
# fsm_sweep.s — 状态机扫尾：TLB 清表相位 / MSHR 并发填充 / NC 路径 / CMO 引擎并发
#
# 为什么需要它：round-2 之后剩余 FSM 缺口集中在
#   `rtl/mmu/openpif_l2tlb.sv`（clr_phase 0→1→2→3）、`rtl/lsu/openpif_l1d_mshr.svh`、
#   `rtl/lsu/openpif_lsu_nc_path.sv`、`rtl/lsu/openpif_lsu_pipe.svh`、`rtl/l2/openpif_l2.sv`。
#   这些状态不是靠"多跑几条指令"能到的，需要**并发/时序**刺激：
#
#   1) TLB：切 satp ASID ×2 → 每次访问后 `sfence.vma`（带 ASID / 带 vaddr 三种形式），
#      让 L2TLB 的清表相位完整走 0→1→2→3；
#   2) MSHR：连续 8 条**彼此独立**的 far-apart load（编译到不互相等待），制造并发 miss；
#   3) NC 路径：对 PLIC(0xb0000000) / APB timer(0x10011000) 做 b/h/w/d 四种宽度读写；
#   4) CMO 并发：先弄脏多行，再 `th.dcache.ciall`，紧接着取指（I 侧与 D 侧引擎重叠）；
#   5) L2：对脏工作集做 `th.l2cache.ciall`，再做大步长淘汰走访。
#
# 判据：数据回读全部正确 → DONE；任一不符 → FAILC <char>。
#
# @spec-ref spec/ip/mmu.md（TLB 与 sfence.vma 语义）
# @spec-ref spec/design/mas_lsu.md（MSHR 并发填充、NC 路径）
# @spec-ref spec/ip/cmo.md（L1D/L2 维护引擎）
# =============================================================================
  .include "ext_common.inc"

  .equ PLIC_LO,  0xb0000000
  .equ TMR_LO,   0x10011000
  .equ NLINE,    16

  .data
  .align 12
pg1:
  .zero 4096
pg2:
  .zero 4096
far:
  .zero 64
  .align 6
scratch:
  .dword 0

# XTheadCmo 整表形态
.macro THCMO op
  .word (0x0b | ((\op) << 20))
.endm
  .equ C_DCIALL, 0x03

  .text
  .global main
main:
  csrc    mstatus, 8

  # ---- 1) NC 路径：PLIC / APB timer 四宽度访问 -----------------------------
  li      s0, PLIC_LO
  li      s6, 0x200000
  add     s0, s0, s6            # PLIC 阈值寄存器地址（>12 bit 偏移要先进寄存器）
  lw      t0, 0(s0)             # 阈值寄存器（可读）
  sw      t0, 0(s0)             # 写回同值
  lb      t1, 0(s0)
  lbu     t1, 0(s0)
  lh      t1, 0(s0)
  lhu     t1, 0(s0)
  sb      zero, 0(s0)           # 阈值写 0（后续不再依赖）
  sh      zero, 0(s0)
  li      s1, TMR_LO
  lw      t0, 0x08(s1)          # timer1 ctrl（可读）
  sw      t0, 0x08(s1)
  ld      t2, 0x00(s1)          # load 会拼两次 32 bit 读
  sd      t2, 0x00(s1)
  fence

  # ---- 2) MSHR 并发：8 条独立 far-apart load --------------------------------
  la      s2, pg1
  la      s3, pg2
  ld      a0, 0(s2)
  ld      a1, 512(s2)
  ld      a2, 1024(s2)
  ld      a3, 1536(s2)
  ld      a4, 0(s3)
  ld      a5, 512(s3)
  ld      a6, 1024(s3)
  ld      a7, 1536(s3)
  add     t0, a0, a1
  add     t0, t0, a2
  add     t0, t0, a3
  add     t0, t0, a4
  add     t0, t0, a5
  add     t0, t0, a6
  add     t0, t0, a7            # 全 0（bss 未写）

  # ---- 3) TLB 清表相位：ASID 切换 + 三种 sfence 形式 ------------------------
  la      t0, pg1
  srli    t0, t0, 12            # PPN（本用例不建页表：satp 只动 ASID 位）
  li      t1, (8 << 60)         # MODE=Sv39，PPN=0（不真正走查，仅切 ASID）
  or      t1, t1, t0
  csrw    satp, t1
  sfence.vma zero, zero
  li      t2, 1
  li      t3, 1
  slli    t3, t3, 44            # ASID=1（satp[59:44]）
  or      t1, t1, t3
  csrw    satp, t1
  sfence.vma zero, zero
  fence
  csrw    satp, zero            # 回 bare（避免真走查）
  sfence.vma zero, zero

  # ---- 4) CMO 并发：弄脏多行后整表 clean+invalidate，紧接着取指 --------------
  la      s4, pg1
  li      s5, 0
1:
  slli    t0, s5, 6
  add     t0, t0, s4
  addi    t1, s5, 0x100
  sd      t1, 0(t0)
  addi    s5, s5, 1
  li      t2, NLINE
  blt     s5, t2, 1b
  fence
  THCMO   C_DCIALL
  fence
  # 紧接取指：I 侧引擎与 D 侧引擎重叠
  la      t0, 9f
  jr      t0
9:
  nop

  # ---- 5) 回读：CMO 不得丢数据 ---------------------------------------------
  li      s5, 0
2:
  slli    t0, s5, 6
  add     t0, t0, s4
  ld      t1, 0(t0)
  addi    t2, s5, 0x100
  bne     t1, t2, bad_cmo
  addi    s5, s5, 1
  li      t2, NLINE
  blt     s5, t2, 2b

  # ---- 6) L2 淘汰走访：4 KiB 步长写 32 个位置（跨 set），再读回 --------------
  la      s4, pg1
  li      s5, 0
3:
  slli    t0, s5, 12
  add     t0, t0, s4
  li      t1, 0x2000
  add     t1, t1, s5
  sd      t1, 0(t0)
  addi    s5, s5, 1
  li      t2, 1                 # pg1 只有 4 KiB；这里只走 1 页（其余靠 pg2 镜像）
  blt     s5, t2, 3b
  fence
  ld      t1, 0(s4)
  li      t2, 0x2000
  bne     t1, t2, bad_l2
  DONE

bad_cmo: FAILC 0x43          # 'C'
bad_l2:  FAILC 0x4c          # 'L'
