# =============================================================================
# zawrs_svinval.s — Zawrs（wrs.nto/wrs.sto）与 Svinval（sinval.vma /
#                   sfence.w.inval / sfence.inval.ir）的核级定向用例
#
# 为什么需要它：Zawrs 在 RTL 里 2026-12-09 才译码（此前 cause 2），Svinval 的
#   `sinval.vma` 此前只译码、retire 侧不认（= 串行化 NOP：不清 TLB、U/TVM 也不 trap）。
#   本用例把两条语义都钉成架构可见判据。
#
# 判据（陷阱序列 + 数据）：
#   Z1  M 态 `wrs.nto`/`wrs.sto` 立即完成、不 trap（Zawrs 全特权级可用；本实现
#       为非驻留退化实现，§13.1.1 允许「complete execution for any reason」）。
#   Z2  保留编码：`wrs.nto rd≠0`、`wrs.sto rs1≠0` ⇒ cause 2，mtval=编码，mepc=本身。
#   S1  S 态 `wrs.nto` 不 trap；读 VA→PA1 得到 MAGIC1（同时把该翻译填进 TLB）。
#   V1  M 态改叶子 PTE 指向 PA2，执行 Svinval 三连
#       `sfence.w.inval ; sinval.vma zero,zero ; sfence.inval.ir`
#       ⇒ 重入 S 后同一 VA 必须读到 MAGIC2（**旧映射失效**；若 sinval.vma 不刷
#       TLB，会读到 PA1 的 MAGIC1）。本档同时暴露了 `sfence.inval.ir` 的编码错误：
#       架构编码是 0x1810_0073（funct7=0x0C, rs2=1），旧译码按 funct7=0x0C/0x0D
#       切分 ⇒ 误判非法（修见 decode_pkg 注释）。
#   V2  TVM=1 的 S 态执行 `sinval.vma` ⇒ cause 2 / mtval=编码 / mepc=本身
#       （与 sfence.vma 同一特权口径）。
#
# 陷阱序列期望（共 6 笔）：[2, 2, 9, 9, 2, 9]
#   1) wrs.nto rd≠0（M） 2) wrs.sto rs1≠0（M） 3) S1 ecall 4) S2 ecall
#   5) TVM 下 sinval.vma（S） 6) S3 ecall
#
# @spec-ref Zawrs 1.0 §13.1.1（wait-on-reservation-set）
# @spec-ref Svinval 1.0（sinval.vma / sfence.w.inval / sfence.inval.ir 的次序语义）
# @spec-ref spec/ip/isa.md §2.6.3（Zawrs / Svinval as-built 判定）
# @spec-ref spec/ip/mmu.md（Sv39 走查、sfence 失效握手）
# =============================================================================
  .include "ext_common.inc"

  .equ ROOT_PT,  0x80020000
  .equ L1_PT,    0x80021000
  .equ L0_PT,    0x80022000
  .equ PA1,      0x80200000
  .equ PA2,      0x80300000
  .equ VA_T,     0xc0001000
  .equ MAGIC1,   0x1111111111111111
  .equ MAGIC2,   0x2222222222222222
  .equ TVM_BIT,  0x100000          # mstatus.TVM = bit20
  .equ PTE_LEAF, 0xcf              # D|A|X|W|R|V
  .equ PTE_NEXT, 0x01              # V

  .data
  .align 6
rec:                              # 每笔陷阱 {mcause, mtval, mepc}
  .zero 192
s_next:                           # 每档 S 态结束后要回到的 M 态地址
  .dword 0

  .text
  .global main
main:
  csrc    mstatus, 8              # MIE=0（陷阱只在同步点上发生）
  la      t0, m_handler
  csrw    mtvec, t0
  csrw    medeleg, zero
  csrw    mideleg, zero
  li      s1, 0                   # 陷阱计数

  # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC) RWX（S 态取指/访存放行）----
  csrw    pmpaddr0, zero
  li      t0, 0x3fffffff
  csrw    pmpaddr1, t0
  li      t0, 0xf00               # entry0=OFF，entry1=TOR|RWX
  csrw    pmpcfg0, t0

  # ---- 两张数据页 ----
  li      t0, PA1
  li      t1, MAGIC1
  sd      t1, 0(t0)
  li      t0, PA2
  li      t1, MAGIC2
  sd      t1, 0(t0)

  # ---- Sv39 页表 ----
  #   root[2] = 0x8000_0000 起 1 GiB 恒等叶（代码/数据/页表自身）
  #   root[3] → L1[0] → L0[1] = VA 0xC000_1000 的 4 KiB 叶（先指 PA1）
  li      s0, ROOT_PT
  sd      zero, 0(s0)
  sd      zero, 8(s0)
  li      t0, (0x80000 << 10) | PTE_LEAF
  sd      t0, 16(s0)              # root[2]
  li      t0, ((L1_PT >> 12) << 10) | PTE_NEXT
  sd      t0, 24(s0)              # root[3]

  li      s0, L1_PT
  li      t0, ((L0_PT >> 12) << 10) | PTE_NEXT
  sd      t0, 0(s0)               # L1[0]

  li      s0, L0_PT
  li      t0, ((PA1 >> 12) << 10) | PTE_LEAF
  sd      t0, 8(s0)               # L0[1]：VA_T → PA1

  li      t0, 8
  slli    t0, t0, 60              # Sv39
  li      t1, (ROOT_PT >> 12)
  or      t0, t0, t1
  csrw    satp, t0
  sfence.vma zero, zero           # 建表对走查可见（握手内等 SQ 排空）

  # ---- Z1：M 态 Zawrs 两条都必须立即完成 ----
  wrs.nto
  wrs.sto

  # ---- Z2：保留编码（rd/rs1 非 0）⇒ cause 2 ----
m_wrs_bad1:
  .word   0x00d000f3              # wrs.nto  rd=x1（保留）
m_wrs_bad2:
  .word   0x01d080f3              # wrs.sto  rs1=x1（保留）

  # ---- S 态第 1 档：读 PA1 ----
  la      t0, m_after_s1
  la      t1, s_next
  sd      t0, 0(t1)
  la      t0, s_phase1
  csrw    mepc, t0
  li      t0, 0x1800
  csrc    mstatus, t0             # MPP=00
  li      t0, 0x800
  csrs    mstatus, t0             # MPP=S
  li      t0, 0x80
  csrs    mstatus, t0             # MPIE=1
  mret

m_after_s1:
  li      t1, MAGIC1
  bne     s6, t1, bad_data1

  # ---- V1：改 PTE 指 PA2 + Svinval 三连 ----
  li      t0, L0_PT
  li      t1, ((PA2 >> 12) << 10) | PTE_LEAF
  sd      t1, 8(t0)               # L0[1]：VA_T → PA2
  sfence.w.inval
  sinval.vma zero, zero           # 全量失效（SFENCE.VMA 的超集语义）
  sfence.inval.ir

  # ---- S 态第 2 档：同一 VA 必须看到新映射 ----
  la      t0, m_after_s2
  la      t1, s_next
  sd      t0, 0(t1)
  la      t0, s_phase2
  csrw    mepc, t0
  li      t0, 0x1800
  csrc    mstatus, t0
  li      t0, 0x800
  csrs    mstatus, t0
  mret

m_after_s2:
  li      t1, MAGIC2
  bne     s6, t1, bad_data2

  # ---- V2：TVM=1 的 S 态 sinval.vma 必须非法 ----
  li      t0, TVM_BIT
  csrs    mstatus, t0
  la      t0, m_after_s3
  la      t1, s_next
  sd      t0, 0(t1)
  la      t0, s_phase3
  csrw    mepc, t0
  li      t0, 0x1800
  csrc    mstatus, t0
  li      t0, 0x800
  csrs    mstatus, t0
  mret

m_after_s3:
  li      t0, TVM_BIT
  csrc    mstatus, t0             # 恢复 TVM

  # ---- 陷阱序列判据：共 6 笔，cause = [2,2,9,9,2,9] ----
  li      t0, 6
  bne     s1, t0, bad_cnt
  la      s7, rec
  # 1) wrs.nto rd!=0（M）
  ld      t1, 0(s7)
  li      t2, 2
  bne     t1, t2, bad_c1
  ld      t1, 8(s7)
  li      t2, 0x00d000f3
  bne     t1, t2, bad_t1
  ld      t1, 16(s7)
  la      t2, m_wrs_bad1
  bne     t1, t2, bad_e1
  # 2) wrs.sto rs1!=0（M）
  ld      t1, 24(s7)
  li      t2, 2
  bne     t1, t2, bad_c2
  ld      t1, 32(s7)
  li      t2, 0x01d080f3
  bne     t1, t2, bad_t2
  ld      t1, 40(s7)
  la      t2, m_wrs_bad2
  bne     t1, t2, bad_e2
  # 3) S1 ecall
  ld      t1, 48(s7)
  li      t2, 9
  bne     t1, t2, bad_c3
  # 4) S2 ecall
  ld      t1, 72(s7)
  li      t2, 9
  bne     t1, t2, bad_c4
  # 5) TVM 下 sinval.vma（S）：cause/mtval/mepc
  ld      t1, 96(s7)
  li      t2, 2
  bne     t1, t2, bad_c5
  ld      t1, 104(s7)
  li      t2, 0x16000073          # sinval.vma zero,zero
  bne     t1, t2, bad_t5
  ld      t1, 112(s7)
  la      t2, s3_sinval
  bne     t1, t2, bad_e5
  # 6) S3 ecall
  ld      t1, 120(s7)
  li      t2, 9
  bne     t1, t2, bad_c6

  DONE

# ---- S 态各档 ----------------------------------------------------------------
  .balign 64
s_phase1:
  wrs.nto                         # S 态合法（Zawrs 全特权级）
  li      t2, VA_T
  ld      s6, 0(t2)
  ecall

  .balign 64
s_phase2:
  wrs.sto
  li      t2, VA_T
  ld      s6, 0(t2)
  ecall

  .balign 64
s_phase3:
s3_sinval:
  sinval.vma zero, zero           # TVM=1 ⇒ cause 2；handler 按 mepc+4 续
  ecall

# ---- 陷阱处理 ----------------------------------------------------------------
  .balign 64
m_handler:
  la      s7, rec
  slli    t0, s1, 1
  add     t0, t0, s1              # t0 = s1*3
  slli    t0, t0, 3               # t0 = s1*24
  add     t0, t0, s7
  csrr    t1, mcause
  sd      t1, 0(t0)
  csrr    t1, mtval
  sd      t1, 8(t0)
  csrr    t1, mepc
  sd      t1, 16(t0)
  addi    s1, s1, 1
  csrr    t1, mcause
  li      t2, 9
  beq     t1, t2, h_phase_end

  # 其余陷阱：跳过 4 B 故障指令，保持原特权级返回
  csrr    t1, mepc
  addi    t1, t1, 4
  csrw    mepc, t1
  mret

h_phase_end:
  la      t0, s_next
  ld      t0, 0(t0)
  csrw    mepc, t0
  # MPP 是 2 bit：清 0x1800 = MPP=00(U) —— 必须再置 11(M)，否则 mret 落到 U 态，
  # 而 U 页（PTE.U=0）取指立刻 page fault（cause 12）成死循环。
  li      t0, 0x1800
  csrs    mstatus, t0             # MPP=M
  mret

# ---- 失败分类 ----------------------------------------------------------------
bad_cnt:   FAILC 0x4e          # 'N' 陷阱笔数
bad_data1: FAILC 0x31          # '1' S1 未读到 MAGIC1
bad_data2: FAILC 0x32          # '2' S2 未读到 MAGIC2（sinval.vma 未失效）
bad_c1:    FAILC 0x41          # 'A' Z2-1 cause
bad_t1:    FAILC 0x42          # 'B' Z2-1 mtval
bad_e1:    FAILC 0x43          # 'C' Z2-1 mepc
bad_c2:    FAILC 0x44          # 'D' Z2-2 cause
bad_t2:    FAILC 0x45          # 'E' Z2-2 mtval
bad_e2:    FAILC 0x46          # 'F' Z2-2 mepc
bad_c3:    FAILC 0x47          # 'G' S1 ecall cause
bad_c4:    FAILC 0x4c          # 'L' S2 ecall cause
bad_c5:    FAILC 0x48          # 'H' TVM sinval cause
bad_t5:    FAILC 0x49          # 'I' TVM sinval mtval
bad_e5:    FAILC 0x4a          # 'J' TVM sinval mepc
bad_c6:    FAILC 0x4b          # 'K' S3 ecall cause
