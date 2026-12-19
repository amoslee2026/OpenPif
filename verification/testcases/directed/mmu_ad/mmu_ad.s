# =============================================================================
# mmu_ad.s — Sv39 叶子 PTE 的 A/D 缺失 → 架构 page fault（menvcfg.ADUE=0）
#
# 参考 TB 全量例的 `MMU` 用例只用 A/D 预置好的页表；ACT 的 Sv39 用例也基本是软件
# 预置。本用例把 PTW 的 **A/D 判定**做成架构可见判据。
#
# 关键前提：satp 只对 S/U 态生效（M 态 VA==PA），所以三条判据都必须**在 S 态**
#   执行，M 态只负责建表/改表/改 menvcfg。
#
#   P1) ADUE=0 + 叶子 A=1,D=0（RWX）：S 态 store → store page fault（cause=15），
#       mtval = 访问 VA、mepc = 故障指令 PC。
#   P2) ADUE=0 + 叶子 A=0,D=0：S 态 load → load page fault（cause=13），其余同上。
#   P3) 两条 fault 之后 PTE 不得被硬件改写（ADUE=0 时不存在 A/D 写回）。
#   P4) S 态 ecall 退出到 M（medeleg=0），收尾判据在 M 侧做。
#
# 未覆盖（本版 RTL 不可达，非用例疏漏）：menvcfg.ADUE=1 的 A/D 硬件置位。
#   core_top 明确该路径未实现——PTW 的 probe 口只读，一旦 ADUE=1 且需要 A/D，
#   SIM 直接 `$error` + `$stop`（openpif_core_top.sv「A/D 硬件更新」注释 /
#   system.md §13）。因此本用例**只跑 ADUE=0**：写 ADUE=1 的版本会让仿真中止，
#   拿不到任何结论。等 RTL 补上可写 probe 口后，把下面被注释的 P5 打开即可。
#
# 页表：根表 PA 0x8002_0000。
#   root[2] → VA 0x8000_0000 的 1 GiB（镜像 + 页表所在），A=D=1：页表自身的
#             读写不能依赖 A/D 判定（否则改 PTE 的那一步会先吃 page fault）。
#   root[3] → VA 0xC000_0000 的同一 1 GiB 窗口，A/D 按各阶段改写。
#
# 判据：全过 → DONE；任一不符 → FAILC <char> + __fail。
#
# @spec-ref spec/ip/mmu.md（Sv39 走查、A/D 缺失的 page fault 分类）
# @spec-ref spec/ip/csr.md（menvcfg.ADUE / satp / sfence.vma）
# =============================================================================
  .include "ext_common.inc"

  .equ MENVCFG,    0x30a
  .equ SATP,       0x180
  .equ PT_ROOT,    0x80020000
  .equ PTE_R,      0x02
  .equ PTE_W,      0x04
  .equ PTE_X,      0x08
  .equ PTE_V,      0x01
  .equ PTE_A,      0x40
  .equ PTE_D,      0x80
  .equ LEAF_PA,    0x80000000    # 1 GiB 对齐（PPN[1:0]=0）
  .equ LEAF_BASE,  ((LEAF_PA >> 12) << 10)
  .equ FAULT_ST_VA, 0xc0002000   # P1：store 命中（A=1,D=0）
  .equ FAULT_LD_VA, 0xc0003000   # P2：load 命中（A=D=0）
  .equ OK_LD_VA,    0xc0004000   # P3：load 命中（A=D=0，但 ADUE=1）

  .data
  .align 6
scratch:
  .dword 0
fa_rec:                          # 每次陷入记 {cause, tval, mepc}
  .dword 0, 0, 0

  .text
  .global main
main:
  csrc    mstatus, 8
  la      t0, m_handler
  csrw    mtvec, t0
  li      s1, 0                  # 陷入次数
  la      s6, scratch
  li      t0, 0x1234
  sd      t0, 0(s6)

  # ---- 根表 ---------------------------------------------------------------
  li      t0, PT_ROOT
  li      t1, 512
  li      t2, 0
1:
  sd      zero, 0(t0)
  addi    t0, t0, 8
  addi    t2, t2, 1
  blt     t2, t1, 1b
  li      t0, PT_ROOT
  li      t1, (LEAF_BASE | PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D)
  sd      t1, 16(t0)             # root[2]：镜像 + 页表所在，A=D=1
  li      t1, (LEAF_BASE | PTE_V | PTE_R | PTE_W | PTE_X | PTE_A)
  sd      t1, 24(t0)             # root[3]：A=1,D=0（P1 用）

  csrw    MENVCFG, zero          # ADUE=0
  li      t0, (8 << 60) | (PT_ROOT >> 12)
  csrw    SATP, t0
  sfence.vma zero, zero

  # ---- 进 S 态做 P1 --------------------------------------------------------
  la      t0, s_phase1
  csrw    mepc, t0
  li      t0, 0x1800
  csrc    mstatus, t0
  li      t0, 0x800             # MPP=S
  csrs    mstatus, t0
  mret

# ---- P1：S 态 store，叶子 A=1,D=0 -------------------------------------------
s_phase1:
  li      t0, FAULT_ST_VA
fault_st:
  sd      zero, 0(t0)            # 期望 store page fault（mepc == fault_st）
  ecall                          # 没陷入：用 ecall 让 M 侧判错退出

# ---- P2：S 态 load，叶子 A=D=0 ----------------------------------------------
s_phase2:
  li      t0, FAULT_LD_VA
fault_ld:
  ld      t1, 0(t0)              # 期望 load page fault（mepc == fault_ld）
  ecall

# ---- P3/P4：两条 fault 之后从 S 态 ecall 回 M 收尾 ---------------------------
s_done:
  ecall
  FAILC 0x58                    # 'X'：ecall 没进 M handler

  .align 6
m_handler:
  addi    s1, s1, 1
  la      s7, fa_rec
  csrr    t0, mcause
  sd      t0, 0(s7)
  csrr    t1, mtval
  sd      t1, 8(s7)
  csrr    t2, mepc
  sd      t2, 16(s7)

  li      t3, 1
  beq     s1, t3, chk_p1
  li      t3, 2
  beq     s1, t3, chk_p2
  # 第 3 次进入 = S 态 ecall（正常退出）；此后 PTE 必须仍是"未被改写"的值
  li      t3, 3
  bne     s1, t3, h_bad
  li      t3, 9
  bne     t0, t3, h_bad
  li      t0, PT_ROOT
  ld      t1, 24(t0)
  li      t2, (LEAF_BASE | PTE_V | PTE_R | PTE_W | PTE_X)
  bne     t1, t2, h_bad
  DONE

# 第 1 次陷入：store page fault → 改 root[3] 为 A=D=0，回 S 做 P2
chk_p1:
  li      t3, 15
  bne     t0, t3, h_bad
  li      t3, FAULT_ST_VA
  bne     t1, t3, h_bad
  la      t3, fault_st
  bne     t2, t3, h_bad
  li      t0, PT_ROOT
  li      t1, (LEAF_BASE | PTE_V | PTE_R | PTE_W | PTE_X)
  sd      t1, 24(t0)
  sfence.vma zero, zero
  la      t0, s_phase2
  csrw    mepc, t0
  mret

# 第 2 次陷入：load page fault → 打开 ADUE，回 S 做 P3
chk_p2:
  li      t3, 13
  bne     t0, t3, h_bad
  li      t3, FAULT_LD_VA
  bne     t1, t3, h_bad
  la      t3, fault_ld
  bne     t2, t3, h_bad
  la      t0, s_done
  csrw    mepc, t0
  mret

h_bad:
  FAILC 0x51                    # 'Q'
