# =============================================================================
# csr_edge.s — openpif_csr.sv 边界分支定向用例
#
# 目标：覆盖 csr_illegal 未触及的 openpif_csr.sv 分支：
#   388  f_cnt_read_ok: idx != 5'h1F  — mhpmcounter31(0xB1F) 走 idx==0x1F
#   402  f_cnt_write_ok: prv == PRV_M — M 态写计数器恒允许
#   442  f_pmu_trig_active: unique case (tme) — mhpmcr.TME 0/1 写读
#   548  i_commit_valid — 每次提交都走（隐式覆盖）
#   605  unique case (i_commit_op) — csrrw/rs/rc/wi/si/ci 六种 op 写 mscratch
#   643  f_scountovf: mcen[0]/mcen[2] 门控 — mcounteren 门控后读 scountovf
#   650  i_ext_hit: rdata_c = i_ext_rdata — 写 vendor/hpm CSR 命中 ext 认领
#   810  n_ecc: MCIP IRQ — 无 ECC 注入口 ⇒ 只读 mcer（不触发 IRQ）
#   908  mstatus 写路径 — csrrs/csrrc mstatus 的 MIE/SIE 位并读回
# =============================================================================
  .include "ext_common.inc"

  .equ MSCRASH,  0x340
  .equ MHPMC3,   0xb03
  .equ MHPMC31,  0xb1f
  .equ MCOUNTINH,0x320
  .equ MCOUNTEREN,0x306
  .equ SCOUNTEREN,0x106
  .equ MHPMCR,  0x7f0
  .equ SCOUNTOVF,0xda0
  .equ SHPMCR,  0x5c9
  .equ RVBR,    0x7c7
  .equ VENDOR,  0xf11
  .equ PMPADDR0,0x3b0
  .equ PMPADDR7,0x3b7
  .equ MEDELEG, 0x302
  .equ MSTATUS, 0x300
  .equ SSTATUS, 0x100
  .equ MCYCLE,  0xb00
  .equ MINSTRET,0xb02
  .equ HPMC3,   0xc03
  .equ SHPMC3,  0x5e3
  .equ MHPMEV3, 0x323
  .equ MCER,    0x7c8
  .equ MIE,     0x304

  .equ MS_MIE,  3
  .equ MS_SIE,  1
  .equ MS_SPP,  8
  .equ PM_TS,  63

  .text
  .global main
main:
  csrc    mstatus, 8
  la      t0, m_handler
  csrw    mtvec, t0
  la      t0, s_handler
  csrw    stvec, t0

  # =========================================================================
  # A) 605: 六种 CSR op 写 mscratch
  # =========================================================================
  # csrrw
  li      t0, 0x1234567
  csrw    MSCRASH, t0
  csrr    t1, MSCRASH
  bne     t1, t0, fail_a1

  # csrrs (OR)
  li      t0, 0xf
  csrs    MSCRASH, t0
  csrr    t1, MSCRASH
  li      t2, 0x1234567
  or      t2, t2, t0
  bne     t1, t2, fail_a2

  # csrrc (AND ~)
  li      t0, 0xf
  csrs    MSCRASH, t0
  csrrc   t3, MSCRASH, t0
  csrr    t1, MSCRASH
  li      t2, 0x1234560
  bne     t1, t2, fail_a3

  # csrrwi (uimm=5 => 写 5)
  csrrwi  t3, MSCRASH, 5
  csrr    t1, MSCRASH
  li      t2, 5
  bne     t1, t2, fail_a4

  # csrrsi (uimm=2 => 置值 2; 5|2=7)
  csrrsi  t3, MSCRASH, 2
  csrr    t1, MSCRASH
  li      t2, 7
  bne     t1, t2, fail_a5

  # csrrci (uimm=2 => 清值 2; 7&~2=5)
  csrrci  t3, MSCRASH, 2
  csrr    t1, MSCRASH
  li      t2, 5
  bne     t1, t2, fail_a6

  # 固定值供后续
  li      t0, 0xa5a5a5a5
  csrw    MSCRASH, t0

  # =========================================================================
  # B) 908: mstatus csrrs/csrrc MIE/SIE
  # =========================================================================
  li      t0, 1 << MS_MIE
  csrs    MSTATUS, t0
  csrr    t1, MSTATUS
  srli    t1, t1, MS_MIE
  andi    t1, t1, 1
  li      t2, 1
  bne     t1, t2, fail_b1

  li      t0, 1 << MS_MIE
  csrc    MSTATUS, t0
  csrr    t1, MSTATUS
  srli    t1, t1, MS_MIE
  andi    t1, t1, 1
  bnez    t1, fail_b2

  li      t0, 1 << MS_SIE
  csrs    MSTATUS, t0
  csrr    t1, MSTATUS
  srli    t1, t1, MS_SIE
  andi    t1, t1, 1
  li      t2, 1
  bne     t1, t2, fail_b3

  li      t0, 1 << MS_SIE
  csrc    MSTATUS, t0
  csrr    t1, MSTATUS
  srli    t1, t1, MS_SIE
  andi    t1, t1, 1
  bnez    t1, fail_b4

  # 重开 MIE
  li      t0, 1 << MS_MIE
  csrs    MSTATUS, t0

  # =========================================================================
  # C) 388/402: counteren 门控 — M 态 mhpmcounter31 vs mhpmcounter3
  # =========================================================================
  csrr    t1, MHPMC31
  csrr    t1, MHPMC3
  csrw    MCOUNTEREN, zero
  csrr    t1, MCYCLE
  csrr    t1, MINSTRET

  # 402: M 态写 mhpmcounter3
  li      t0, 0x42
  csrw    MHPMC3, t0
  csrr    t1, MHPMC3
  bne     t1, t0, fail_c1

  # =========================================================================
  # D) 442: mhpmcr TME 编码
  # =========================================================================
  csrrwi  t3, MHPMCR, 0
  csrr    t1, MHPMCR
  li      t2, 0
  andi    t1, t1, 3
  bne     t1, t2, fail_d1

  csrrwi  t3, MHPMCR, 1
  csrr    t1, MHPMCR
  li      t2, 1
  andi    t1, t1, 3
  bne     t1, t2, fail_d2

  li      t0, (1 << PM_TS) | 1
  csrw    MHPMCR, t0
  csrr    t1, MHPMCR
  li      t2, (1 << PM_TS) | 1
  bne     t1, t2, fail_d3

  csrrwi  t3, MHPMCR, 0

  # =========================================================================
  # E) 643: scountovf 门控
  # =========================================================================
  csrw    MCOUNTEREN, zero
  csrr    t1, SCOUNTOVF
  bnez    t1, fail_e1

  li      t0, 0x7f
  csrw    MCOUNTEREN, t0
  csrr    t1, SCOUNTOVF
  bnez    t1, fail_e2

  # =========================================================================
  # F) 650: ext_hit 读路径
  # =========================================================================
  li      t0, 0x40000000
  csrw    PMPADDR0, t0
  csrr    t1, PMPADDR0
  beqz    t1, fail_f1

  csrr    t1, RVBR
  li      t2, 0x80000000
  bne     t1, t2, fail_f2

  csrr    t1, VENDOR
  li      t2, 0x5b7
  bne     t1, t2, fail_f3

  csrr    t1, PMPADDR7
  beqz    t1, fail_f4

  # =========================================================================
  # G) 810: MCIP ECC — 无注入口 ⇒ 读 mcer 恒 0
  # =========================================================================
  csrr    t1, MCER
  li      t2, 0
  bne     t1, t2, fail_g1

  # =========================================================================
  # H) 388 S 态下潜：mcounteren[3]=0 → S 态读 mhpmcounter3 非法
  # =========================================================================
  li      s2, 0x12345678
  csrw    MHPMC3, s2
  csrr    t1, MHPMC3
  bne     t1, s2, fail_h0

  csrw    MCOUNTEREN, zero
  csrw    SCOUNTEREN, zero
  li      t0, 1 << 2
  csrs    MEDELEG, t0

  la      t0, s_phase
  csrw    0x341, t0
  li      t0, 0x1800
  csrc    MSTATUS, t0
  li      t0, 0x800
  csrs    MSTATUS, t0
  mret

s_phase:
  li      s3, 0x77
  csrr    t1, MHPMC3
  ecall

  .align 2
m_done:
  li      t0, 1
  bne     s3, t0, bad_s3
  csrr    t1, MSCRASH
  li      t2, 0xa5a5a5a5
  bne     t1, t2, fail_final
  DONE

fail_a1: FAILC 0x30
fail_a2: FAILC 0x31
fail_a3: FAILC 0x32
fail_a4: FAILC 0x33
fail_a5: FAILC 0x34
fail_a6: FAILC 0x35
fail_b1: FAILC 0x36
fail_b2: FAILC 0x37
fail_b3: FAILC 0x38
fail_b4: FAILC 0x39
fail_c1: FAILC 0x3a
fail_d1: FAILC 0x3b
fail_d2: FAILC 0x3c
fail_d3: FAILC 0x3d
fail_e1: FAILC 0x3e
fail_e2: FAILC 0x3f
fail_f1: FAILC 0x40
fail_f2: FAILC 0x41
fail_f3: FAILC 0x42
fail_f4: FAILC 0x43
fail_g1: FAILC 0x44
fail_h0: FAILC 0x45
bad_s3: FAILC 0x46
fail_final: FAILC 0x47

  .align 6
m_handler:
  csrr    t1, mcause
  li      t2, 9
  bne     t1, t2, m_bad
  li      t0, 1
  bne     s3, t0, m_bad_s3
  la      t0, m_done
  csrw    0x341, t0
  li      t0, 0x1800
  csrc    MSTATUS, t0
  li      t0, 0x1800
  csrs    MSTATUS, t0
  mret
m_bad:
  FAILC 0x4d
m_bad_s3:
  FAILC 0x4e

  .align 6
s_handler:
  csrr    t1, scause
  li      t2, 2
  bne     t1, t2, s_bad
  li      s3, 1
s_skip:
  csrr    t1, sepc
  addi    t1, t1, 4
  csrw    sepc, t1
  sret
s_bad:
  li      s3, 0x7f
  j       s_skip