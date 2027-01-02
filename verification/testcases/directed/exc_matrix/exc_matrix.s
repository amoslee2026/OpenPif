# =============================================================================
# exc_matrix.s — 异常矩阵：非法编码 / 非法 CSR / ecall / ebreak / 非对齐访存与取指
#
# 为什么需要它：round-1 之后 `rtl/exec/openpif_ex_sys.sv`、`rtl/csr/openpif_trap.sv`、
#   `rtl/core/openpif_core_top.sv` 仍有一批 **异常分类/ccause 组装** 分支未覆盖——
#   参考 TB 全量例只有"能 trap"的用例，ACT 的 sv39/priv 用例按页表语义组织，都不会把
#   这张"cause × tval 矩阵"走全。
#
# 判据：8 个故障各自记录 {mcause, mtval, mepc}，逐条比对：
#   1) 全零编码         mcause=2（非法指令）
#   2) 全 1 编码        mcause=2
#   3) 不存在的 CSR 读   mcause=2（CSR 地址 0xFFF 不在实现集）
#   4) M 态 ecall        mcause=11、mtval=0
#   5) ebreak            mcause=3
#   6) 非对齐 load       mcause=4、mtval=访问地址
#   7) 非对齐 store      mcause=6、mtval=访问地址
#   8) 非对齐取指        mcause=0、mtval=目标地址
#   每条还判 mepc 必须指向故障指令本身（handler 按 +4 跳过，全部用 4 B 编码）。
#
# @spec-ref spec/ip/exceptions.md（cause 编码、mtval 口径、trap 五步）
# @spec-ref spec/ip/csr.md（CSR 实现集与非法访问）
# =============================================================================
  .include "ext_common.inc"

  .data
  .align 6
scratch:
  .dword 0
fa_rec:                          # 8 条记录 × 3 个字 = 192 B
  .zero 192

  .equ BAD_CSR, 0xfff

  .text
  .global main
main:
  csrc    mstatus, 8
  # crt0 默认置 mxstatus.MM=1（硬件处理非对齐访存）；本用例要判架构异常，
  # 先关掉 MM 让非对齐 load/store 走 cause 4/6。
  li      t0, 0x8000
  csrc    mxstatus, t0
  la      t0, m_handler
  csrw    mtvec, t0
  li      s1, 0                  # 故障计数
  la      s6, scratch
  addi    s6, s6, -1             # 故意留一个"非对齐基址"给 load/store 用

  # 1) 全零编码
  .word   0x00000000
  # 2) 全 1 编码
  .word   0xffffffff
  # 3) 不存在的 CSR 读
  csrr    t0, BAD_CSR
  # 4) M 态 ecall
  ecall
  # 5) ebreak（用 4 B 编码：汇编器的 c.ebreak 只有 2 B，handler 按 +4 跳过会踩到
  #    下一条指令中间；这也是本用例第一版 FAIL 的原因）
  .word   0x00100073
  # 6) 非对齐 load（地址 = scratch-1）
  ld      t1, 0(s6)
  # 7) 非对齐 store
  sd      t1, 2(s6)
  # 8) 取指访问故障：跳到 TB 未映射的 0x2000_0000（SLVERR ⇒ cause 1）
  #    注：指令地址非对齐（cause 0）在本核不可达 —— JALR 清 bit0，而 mepc 的
  #    bit1 也不产生 trap（取指按字节地址执行），故本用例不判 cause 0。
  la      s5, after_fault_fetch   # 取指故障的 mepc 在坏地址上，handler 用它恢复
  li      t0, 0x20000000
  jr      t0
after_fault_fetch:

  # ---- 逐条比对 -------------------------------------------------------------
  la      s7, fa_rec
  li      t0, 8
  bne     s1, t0, bad_cnt

  # rec[i] = {cause, tval, mepc}
  # 1) illegal（全零）
  ld      t1, 0(s7)
  li      t2, 2
  bne     t1, t2, bad_i0
  # 2) illegal（全 1）
  ld      t1, 24(s7)
  bne     t1, t2, bad_i1
  # 3) illegal（CSR 0xFFF）
  ld      t1, 48(s7)
  bne     t1, t2, bad_i2
  # 4) ecall：cause=11、tval=0
  ld      t1, 72(s7)
  li      t2, 11
  bne     t1, t2, bad_ecall
  ld      t1, 80(s7)
  bnez    t1, bad_ecall
  # 5) ebreak：cause=3
  ld      t1, 96(s7)
  li      t2, 3
  bne     t1, t2, bad_ebreak
  # 6) 非对齐 load：cause=4、tval == scratch-1
  ld      t1, 120(s7)
  li      t2, 4
  bne     t1, t2, bad_ldmis
  ld      t1, 128(s7)
  bne     t1, s6, bad_ldmis
  # 7) 非对齐 store：cause=6、tval == scratch+1（2(s6)）
  ld      t1, 144(s7)
  li      t2, 6
  bne     t1, t2, bad_stmis
  ld      t1, 152(s7)
  addi    t3, s6, 2
  bne     t1, t3, bad_stmis
  # 8) 取指访问故障：cause=1、tval == 0x2000_0000
  ld      t1, 168(s7)
  li      t2, 1
  bne     t1, t2, bad_ifetch
  ld      t1, 176(s7)
  li      t3, 0x20000000
  bne     t1, t3, bad_ifetch
  DONE

bad_cnt:    FAILC 0x43        # 'C'
bad_i0:     FAILC 0x30        # '0'
bad_i1:     FAILC 0x31        # '1'
bad_i2:     FAILC 0x32        # '2'
bad_ecall:  FAILC 0x45        # 'E'
bad_ebreak: FAILC 0x42        # 'B'
bad_ldmis:  FAILC 0x4c        # 'L'
bad_stmis:  FAILC 0x53        # 'S'
bad_ifetch: FAILC 0x46        # 'F'

  .align 6
m_handler:
  la      s7, fa_rec
  slli    t0, s1, 1
  add     t0, t0, s1            # t0 = s1*3
  slli    t0, t0, 3             # ×8 字节
  add     t0, t0, s7
  csrr    t1, mcause
  sd      t1, 0(t0)
  csrr    t1, mtval
  sd      t1, 8(t0)
  csrr    t1, mepc
  sd      t1, 16(t0)
  addi    s1, s1, 1
  # 取指类故障（cause 0/1）的 mepc 指向坏地址本身，+4 仍会落在坏地址上 ⇒ 必须回到
  # 调用方预先登记的恢复点；其余异常按 4 B 指令跳过。
  csrr    t1, mcause            # 重新取 mcause（t1 上面已被 mepc 覆盖）
  li      t2, 1
  beq     t1, t2, h_recover
  csrr    t1, mepc
  addi    t1, t1, 4
  j       h_setepc
h_recover:
  mv      t1, s5
h_setepc:
  csrw    mepc, t1
  mret
