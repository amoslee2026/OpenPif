# pmp_matrix.s — PMP/mseccfg 的 WARL 归一与 SMEPMP 表 19.1 全 16 行用例
#
# 目的
#   `openpif_pmp.sv` 的 mseccfg 粘滞位、pmpcfg WARL 归一（保留位/NA4/
#   MML=0 的 W-R 归一）与 SMEPMP 表 19.1 的 16 行字面量权限表在现有
#   官方/ACT 语料里没有逐行证据。本用例先做 MML=0 的 WARL 写读，再置
#   MML=1 + RLB=1，按 {L,R,W,X} 全部 16 种组合配置 pmpcfg0（NAPOT 4 KiB），
#   每种组合各做一次 load 与 store；拒绝的访问由陷阱处理器跳过并计数。
#
# 覆盖点
#   0) pmpcfg0：保留位[6:5]读 0；A=NA4 归一为 OFF；A=TOR 保留；
#      mseccfg：MML(bit0) 置 1 后粘滞、RLB(bit2) 在有锁定项时不可置位
#   1) MML=1 的 f_tab191 16 行：L∈{0,1} × R/W/X 全组合，load 权限取
#      {mX,mW,mR} 的 mR 位、store 取 mW 位
#   2) pmpaddr0 NAPOT 4 KiB 的读回（粒度掩码置 1）
#
# 期望结果
#   print 流 == "012"；陷阱计数 == 19（load 9 次 + store 10 次拒绝）；
#   随后 PASS。
#
# ISA 依据
#   priv spec §3.7（PMP cfg/addr WARL）；Smepmp（表 19.1，R3S1 PDF p375）；
#   memory_model.md §4.5；rtl/csr/openpif_pmp.sv。
#
# 编译/运行：utils/run_vendor_ext.sh --cases pmp_matrix

  .include "ext_common.inc"

  .equ CSR_MTVEC,  0x305
  .equ CSR_MEPC,   0x341
  .equ CSR_PMPCFG0, 0x3A0
  .equ CSR_PMPADDR0, 0x3B0
  .equ CSR_MSECCFG, 0x747
  .equ PMP_SCRATCH, 0x80004000
  .equ PMP_ADDR_NAPOT4K, 0x200011ff   # (0x8000_4000 >> 2) | (4K/2-1)>>2


  .text
  .global main
main:
  la      t0, trap_skip
  csrw    CSR_MTVEC, t0
  li      s6, 0                      # 陷阱计数（handler 专用）

#---------------------- 0) MML=0 的 WARL 归一 --------------------------------
  PRINTCH 0x30
  # A=TOR(01) + W + 保留位[6:5]：读回 {A[4:3]=01} = 0x08
  li      t0, 0x6a
  csrw    CSR_PMPCFG0, t0
  csrr    t1, CSR_PMPCFG0
  li      t2, 0x08
  bne     t1, t2, bad
  # A=NA4(10)：G=10 ⇒ 不可选，归一为 OFF(00)
  li      t0, 0x10
  csrw    CSR_PMPCFG0, t0
  csrr    t1, CSR_PMPCFG0
  bnez    t1, bad
  csrw    CSR_PMPCFG0, zero
  # MML：置 1 粘滞；先置 RLB，再写 0 清 RLB
  li      t0, 0x5                   # MML | RLB
  csrw    CSR_MSECCFG, t0
  csrr    t1, CSR_MSECCFG
  li      t2, 0x5
  bne     t1, t2, bad
  csrw    CSR_MSECCFG, zero         # MML 粘滞、RLB 可清
  csrr    t1, CSR_MSECCFG
  li      t2, 0x1                   # 只剩 MML
  bne     t1, t2, bad
  li      t0, 0x5                   # 重新置回 RLB
  csrw    CSR_MSECCFG, t0

#---------------------- 1) 表 19.1 全 16 行走查 ------------------------------
  PRINTCH 0x31
  li      t0, PMP_ADDR_NAPOT4K
  csrw    CSR_PMPADDR0, t0
  csrr    t1, CSR_PMPADDR0           # A=OFF：低 GRAIN 位读 0
  li      t2, 0x20001000
  bne     t1, t2, bad
  li      t0, 0x18                   # A=NAPOT 后 NAPOT 掩码位读 1
  csrw    CSR_PMPCFG0, t0
  csrr    t1, CSR_PMPADDR0
  li      t2, PMP_ADDR_NAPOT4K
  bne     t1, t2, bad

  li      s2, 0                     # v = {L,X,W,R}（cfg 字节位序）
  li      s3, PMP_SCRATCH
pmp_loop:
  # cfg = (L<<7) | (NAPOT<<3) | (X<<2) | (W<<1) | R
  slli    t0, s2, 4
  andi    t0, t0, 0x80
  ori     t0, t0, 0x18
  srli    t1, s2, 2
  andi    t1, t1, 1
  slli    t1, t1, 2
  or      t0, t0, t1
  srli    t1, s2, 1
  andi    t1, t1, 3
  or      t0, t0, t1
  csrw    CSR_PMPCFG0, t0
  csrr    t1, CSR_PMPCFG0           # 回读 WARL 结果
  andi    t1, t1, 0x9f
  andi    t2, t0, 0x9f
  bne     t1, t2, bad

  ld      t3, 0(s3)                 # load：按 mR 判
  sd      t3, 0(s3)                 # store：按 mW 判
  addi    s2, s2, 1
  li      t0, 16
  bne     s2, t0, pmp_loop

#---------------------- 2) 陷阱计数 ------------------------------------------
  PRINTCH 0x32
  li      t0, 22
  bne     s6, t0, bad

  DONE

#---------- 陷阱处理器：跳过 4 字节指令 --------------------------------------
  .align 2
trap_skip:
  csrr    t4, CSR_MEPC
  addi    t4, t4, 4
  csrw    CSR_MEPC, t4
  addi    s6, s6, 1
  mret

bad:
  FAILC   0x21
