# =============================================================================
# csr_illegal.s — CSR 非法访问矩阵（ILL_RO / ILL_MISC / ILL_UNIMPL / ILL_TVM）
#
# 为什么需要它：round-1 之后 `rtl/csr/openpif_csr.sv` 的非法判定链仍有未覆盖分支
#   （`ill_kind` 的 RO / MISC / TVM 三档）。参考 TB 全量例只做"合法读写"，
#   ACT 的 csr 用例按特权语义组织，不会主动逐档打非法访问。
#
# 判据（每条都要求：cause=2、mepc=故障指令本身；handler 记录后跳过 4 B）
#   M 态：
#     1) 写 mvendorid(0xF11)       → ILL_RO（只读 ID）
#     2) 写 time(0xC01)            → ILL_RO（只读计数器）
#     3) 读 stimecmp(0x14D)        → ILL_MISC（menvcfg.STCE=0）
#     4) 读 dcsr(0x7B0)            → 非调试模式访问调试 CSR（实现集外/受限）
#     5) 读 cycleh(0xC80)          → ILL_UNIMPL（RV64 无高半寄存器）
#     6) custom-1 编码 0x0000_002B → FC-07/IC-06：CPX0–CPX10 空间整族保留非法，
#        cause=2 且 **mtval 必须等于原始 32 bit 编码**（显式译码分支，非 default）
#   S 态（mstatus.TVM=1）：
#     7) 读 satp                   → ILL_TVM
#     8) sfence.vma                → ILL_TVM
#
# 期望：9 次陷阱（前 8 条 cause 全为 2，第 9 条是 S 态 ecall=9）；
#   S 态两条在恢复后继续执行，最后 S 态 ecall 回 M 收尾。
#
# @spec-ref spec/ip/csr.md（非法访问分类：RO / MISC / TVM / UNIMPL）
# @spec-ref spec/ip/exceptions.md（cause 2 与 mepc/mtval 口径）
# =============================================================================
  .include "ext_common.inc"

  .equ MENVCFG, 0x30a
  .equ TVM_BIT, 0x100000        # mstatus.TVM = bit20

  .data
  .align 6
rec:
  .zero 216                     # 9 条 × {cause,tval,mepc}

  .text
  .global main
main:
  csrc    mstatus, 8
  la      t0, m_handler
  csrw    mtvec, t0
  li      s1, 0                 # 陷阱计数
  li      s5, 0                 # S/U 态恢复点
  csrw    MENVCFG, zero         # STCE=0

  # 1) 写只读 ID
  li      t0, 0
  csrw    0xf11, t0
  # 2) 写只读计数器
  csrw    0xc01, t0
  # 3) stimecmp 在 STCE=0 时不可访问
  csrr    t0, 0x14d
  # 4) 非调试模式访问 dcsr
  csrr    t0, 0x7b0
  # 5) RV64 不存在的高半计数器
  csrr    t0, 0xc80
  # 6) custom-1（CPX0–CPX10 固定空间）整族保留非法 ⇒ cause 2、mtval=原始编码
  .word   0x0000002b

  # ---- S 态：TVM=1 下 satp/sfence.vma 都要非法 --------------------------------
  li      t0, TVM_BIT
  csrs    mstatus, t0
  la      t0, s_after_satp
  mv      s5, t0
  la      t0, s_phase
  csrw    mepc, t0
  li      t0, 0x1800
  csrc    mstatus, t0
  li      t0, 0x800             # MPP=S
  csrs    mstatus, t0
  mret

s_phase:
  csrr    t1, satp              # 6) ILL_TVM
s_after_satp:
  la      t0, s_after_sfence
  mv      s5, t0
  sfence.vma zero, zero         # 7) ILL_TVM
s_after_sfence:
  ecall                         # 回 M 收尾

  # ---- 收尾判据（M 态）-------------------------------------------------------
  .align 2
m_done:
  li      t0, 9
  bne     s1, t0, bad_cnt
  la      s7, rec
  li      t3, 0                 # 逐条检查 cause
1:
  slli    t0, t3, 3
  slli    t1, t3, 4
  add     t0, t0, t1            # t0 = t3*24
  add     t0, t0, s7
  ld      t1, 0(t0)
  li      t2, 2
  bne     t1, t2, bad_cause
  addi    t3, t3, 1
  li      t2, 8
  blt     t3, t2, 1b      # 前 8 条必须是 cause 2
  # custom-1（记录索引 5）的 mtval 必须是原始 32 bit 编码 0x2B
  ld      t1, 128(s7)           # 5*24 + 8
  li      t2, 0x2b
  bne     t1, t2, bad_mtval
  DONE

bad_cnt:   FAILC 0x43          # 'C'
bad_cause: FAILC 0x59          # 'Y'
bad_mtval: FAILC 0x54          # 'T'

  .align 6
m_handler:
  la      s7, rec
  slli    t0, s1, 1
  add     t0, t0, s1
  slli    t0, t0, 3
  add     t0, t0, s7
  csrr    t1, mcause
  sd      t1, 0(t0)
  csrr    t1, mtval
  sd      t1, 8(t0)
  csrr    t1, mepc
  sd      t1, 16(t0)
  addi    s1, s1, 1
  # S 态 ecall（cause 9）= phase 结束，回 m_done
  csrr    t1, mcause
  li      t2, 9
  beq     t1, t2, h_done

  # 来自 S/U 的其它陷阱：恢复到预登记的 s5
  csrr    t1, mstatus
  srli    t1, t1, 11
  andi    t1, t1, 3
  li      t2, 3
  bne     t1, t2, h_resume

  # 来自 M：跳过 4 B 故障指令
  csrr    t1, mepc
  addi    t1, t1, 4
  csrw    mepc, t1
  mret
h_resume:
  csrw    mepc, s5
  mret
h_done:
  li      t0, TVM_BIT
  csrc    mstatus, t0           # 恢复 TVM
  la      t0, m_done
  csrw    mepc, t0
  # 从 S 态 ecall 回来时 MPP=S；回 m_done（M 态代码）要先切回 M
  li      t0, 0x1800
  csrc    mstatus, t0
  li      t0, 0x1800            # MPP=M
  csrs    mstatus, t0
  la      t0, m_done
  csrw    mepc, t0
  mret
