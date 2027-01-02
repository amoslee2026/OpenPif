# =============================================================================
# csr_ro_matrix.s — 已实现 CSR 的整表读矩阵（CSR 边界 / 与官方 `csr` 用例等价）
#
# 参考 TB 全量例的 `csr` 用例主体就是"把 CSR 逐个读一遍并比对读值"。ACT 的 csr 类
# 用例按功能点分散读取（mstatus/mie/mip/mtvec…），并不会走到 `openpif_csr` 的
# `rdata_c` 大 case 的每个分支。本用例补这条**整表读路径**：
#
#   A) 逐条 `csrr` 读 M 态可读的架构 CSR + 厂商扩展 CSR（约 55 笔），
#      结果 XOR 进 s0（防止被优化掉），最后落 DRAM。
#   B) 关键读值的语义断言（这些值在 spec 里是固定/WARL 确定的）：
#        mvendorid = 0x5B7 · mhartid = 0 · marchid = mimpid = 0
#        mrvbr = 0x8000_0000（复位向量只读镜像）
#        misa 的 I(bit8) 与 M(bit12) 为 1
#   C) 整表读**不得**产生任何非法指令异常（陷阱计数必须为 0）——
#      这一条把"实现集与读路径一致"也钉住了。
#
# 判据：全过 → DONE；任一不符 → FAILC <char>；若有意外陷阱，先打 mtval 的
#   16 进制（便于定位是哪个 CSR），再 FAILC。
#
# @spec-ref spec/ip/csr.md（CSR 实现集与 WARL 读值）
# @spec-ref spec/ip/system.md（厂商扩展 CSR 地址表）
# =============================================================================
  .include "ext_common.inc"

.macro RD a
  csrr    t0, \a
  xor     s0, s0, t0
.endm

.macro HEXPRINT reg
  mv      t5, \reg
  li      t6, 60
9:
  srl     t4, t5, t6
  andi    t4, t4, 0xf
  li      t3, 0x30
  add     t4, t4, t3
  li      t3, 0x39
  ble     t4, t3, 8f
  addi    t4, t4, 7
8:
  li      t3, 0x01fffff0
  sb      t4, 0(t3)
  addi    t6, t6, -4
  bgez    t6, 9b
  li      t4, 0x20
  li      t3, 0x01fffff0
  sb      t4, 0(t3)
.endm

  .data
  .align 6
scratch:
  .dword 0

  .text
  .global main
main:
  csrc    mstatus, 8           # 本用例不看中断
  la      t0, m_handler
  csrw    mtvec, t0
  li      s0, 0                # 读值累加
  li      s1, 0                # 陷阱计数
  li      s2, 0                # 最后一个 mtval

  # ---- A) 整表读（架构 CSR）------------------------------------------------
  RD      0x100                # sstatus
  RD      0x001                # fflags
  RD      0x002                # frm
  RD      0x003                # fcsr
  RD      0x301                # misa
  RD      0x302                # medeleg
  RD      0x303                # mideleg
  RD      0x304                # mie
  RD      0x104                # sie
  RD      0x305                # mtvec
  RD      0x105                # stvec
  RD      0x306                # mcounteren
  RD      0x106                # scounteren
  RD      0x30a                # menvcfg
  RD      0x10a                # senvcfg
  RD      0x340                # mscratch
  RD      0x140                # sscratch
  RD      0x341                # mepc
  RD      0x141                # sepc
  RD      0x342                # mcause
  RD      0x142                # scause
  RD      0x343                # mtval
  RD      0x143                # stval
  RD      0x344                # mip
  RD      0x144                # sip
  RD      0x320                # mcountinhibit
  RD      0x180                # satp
  RD      0x7c9                # mcounterwen
  RD      0x7f0                # mhpmcr
  RD      0x7f1                # mhpmsr
  RD      0x7f2                # mhpmer
  RD      0xda0                # scountovf
  RD      0xb03                # mhpmcounter3
  RD      0xc03                # hpmcounter3
  RD      0x5e3                # shpmcounter3（厂商）
  RD      0xb00                # mcycle
  RD      0xc00                # cycle
  RD      0xc01                # time
  RD      0xc02                # instret
  # ---- A) 厂商扩展 CSR ------------------------------------------------------
  RD      0x7c0                # mxstatus
  RD      0x7c5                # mhint
  RD      0x7c1                # mhcr
  RD      0x7c2                # mcor（读恒 0）
  RD      0x7c3                # mccr2
  RD      0x7c6                # mscratch2（mrmr）
  RD      0x7c7                # mrvbr
  RD      0x7a8                # mcontext
  RD      0x7d8                # mbeaddr
  RD      0x7d9                # mcper
  RD      0x7f5                # mzoneid
  RD      0x7f6                # mllcpid
  RD      0x7f7                # mllwp
  RD      0x800                # fxcr
  RD      0x7a0                # tselect
  RD      0x7a1                # tdata1
  RD      0x7a2                # tdata2
  RD      0x7a3                # tdata3
  RD      0x7a4                # tinfo
  RD      0x7a5                # tcontrol
  RD      0x7d2                # mcins
  RD      0x7d3                # mcindex
  RD      0x7d4                # mcdata0
  RD      0x7d5                # mcdata1
  RD      0x5a8                # scontext
  RD      0xfc0                # mcpuid
  RD      0xfc1                # mapbaddr
  RD      0xfc3                # mapbaddr2
  RD      0xfe0                # mhaltcause
  RD      0xfe1                # mdbginfo
  RD      0xfe2                # mpcififo
  RD      0xfe3                # mdbginfo2
  RD      0xf11                # mvendorid
  RD      0xf12                # marchid
  RD      0xf13                # mimpid
  RD      0xf14                # mhartid
  RD      0xf15                # mconfigptr

  # 读值落地（让编译器/流水都无法丢掉这些读）
  la      t0, scratch
  sd      s0, 0(t0)

  # ---- C) 不得有意外非法指令 ------------------------------------------------
  bnez    s1, bad_trap

  # ---- B) 固定读值断言 ------------------------------------------------------
  csrr    t0, 0xf11
  li      t1, 0x5b7
  bne     t0, t1, bad_vendor
  csrr    t0, 0xf14
  bnez    t0, bad_hartid
  csrr    t0, 0xf12
  bnez    t0, bad_archid
  csrr    t0, 0xf13
  bnez    t0, bad_impid
  csrr    t0, 0x7c7
  li      t1, 0x80000000
  bne     t0, t1, bad_rvbr
  csrr    t0, 0x301
  srli    t1, t0, 8
  andi    t1, t1, 1
  beqz    t1, bad_misa_i
  srli    t1, t0, 12
  andi    t1, t1, 1
  beqz    t1, bad_misa_m
  DONE

bad_trap:
  mv      t0, s2
  HEXPRINT t0                  # 打 mtval（CSR 编码不在这里，但便于分辨批次）
  FAILC   0x54                 # 'T'
bad_vendor: FAILC 0x56         # 'V'
bad_hartid: FAILC 0x48         # 'H'
bad_archid: FAILC 0x41         # 'A'
bad_impid:  FAILC 0x49         # 'I'
bad_rvbr:   FAILC 0x52         # 'R'
bad_misa_i: FAILC 0x4d         # 'M'
bad_misa_m: FAILC 0x4b         # 'K'

  .align 6
m_handler:
  addi    s1, s1, 1
  csrr    s2, mtval
  csrr    t0, mepc
  addi    t0, t0, 4
  csrw    mepc, t0
  mret
