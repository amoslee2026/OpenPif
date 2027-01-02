# csr_exc_edge.s — CSR / 异常 / 非对齐 / xThead 门控 边界用例
#
# 目的
#   参考 TB 全量例（csr/M)/(MMU/M) 与 ACT 语料没有覆盖以下边界组合；本用例在官方 TB
#   同一 pass/fail 协议下钉住它们（全部 M 态）：
#
# 覆盖点
#   C 组：未实现 CSR 读 (0x7ff) / 只读 CSR 写 (mhartid) → cause 2，
#         mepc = 该指令 PC，mtval = 指令码（system.md §4 / trap.sv 口径）
#   E 组：ecall（M 态，cause 11，mtval=0）/ ebreak（32 bit，cause 3，mtval=PC）/
#         c.ebreak（2 字节指令，cause 3，mepc 精确指向压缩指令）
#   T 组：MXSTATUS.MM=1 时非对齐 sd/ld/lw 必须不陷入且数据正确（与 i100_unalign
#         的 MM=0 必须陷入互为反面）
#   G 组：清 MXSTATUS.CUSTISAEE(bit22) 后，XThead 算术(rev)与 CMO(dcache.call)
#         都必须 cause 2；恢复后 rev 语义立即恢复（门控是组合判据，不是粘滞）
#
# 期望结果
#   print 流 == "CETG"；随后 PASS。
#
# ISA 依据
#   priv spec §3.1.16（ecall/ebreak 的 cause/mtval）；spec/ip/csr.md:311；
#   spec/ip/isa.md §1.3（xThead 双选门控）与 §2.10（Cache 族门控 ee^cop）；
#   rtl/csr/openpif_trap.sv 的异常合成顺序；rtl/exec/openpif_ex_sys.sv I-3；
#   verification/tb/vendor/cases/PROBES.md 的 i100_unalign（MM=0 反面口径）。
#
# 编译/运行：utils/run_vendor_ext.sh --cases csr_exc_edge

  .include "ext_common.inc"

#------------------------------ 陷阱记录 -------------------------------------
  .data
  .align 3
trap_cause: .dword 0
trap_epc:   .dword 0
trap_tval:  .dword 0
xbuf:       .dword 0, 0, 0, 0
saved_mx:   .dword 0

  .text

  .align 2
my_trap:
  addi    sp, sp, -32
  sd      t3, 0(sp)
  sd      t4, 8(sp)
  sd      t5, 16(sp)
  sd      t6, 24(sp)

  la      t4, trap_cause
  csrr    t3, mcause
  sd      t3, 0(t4)
  csrr    t3, mepc
  sd      t3, 8(t4)
  csrr    t3, mtval
  sd      t3, 16(t4)

  csrr    t3, mepc
  lhu     t5, 0(t3)
  andi    t5, t5, 3
  li      t6, 3
  beq     t5, t6, 1f
  addi    t3, t3, 2
  j       2f
1:
  addi    t3, t3, 4
2:
  csrw    mepc, t3

  ld      t3, 0(sp)
  ld      t4, 8(sp)
  ld      t5, 16(sp)
  ld      t6, 24(sp)
  addi    sp, sp, 32
  mret

.macro EXPECT_ILLEGAL
  la      t0, trap_cause
  ld      t1, 0(t0)
  li      t2, 2
  bne     t1, t2, bad
  la      t0, trap_epc
  ld      t1, 0(t0)
  bne     t1, s1, bad
  lwu     t2, 0(s1)
  la      t0, trap_tval
  ld      t1, 0(t0)
  bne     t1, t2, bad
.endm

.macro EXPECT_ECALL
  la      t0, trap_cause
  ld      t1, 0(t0)
  li      t2, 11
  bne     t1, t2, bad
  la      t0, trap_epc
  ld      t1, 0(t0)
  bne     t1, s1, bad
  la      t0, trap_tval
  ld      t1, 0(t0)
  bnez    t1, bad
.endm

.macro EXPECT_EBREAK
  la      t0, trap_cause
  ld      t1, 0(t0)
  li      t2, 3
  bne     t1, t2, bad
  la      t0, trap_epc
  ld      t1, 0(t0)
  bne     t1, s1, bad
  la      t0, trap_tval
  ld      t1, 0(t0)
  bne     t1, s1, bad             # as-built：ebreak 的 mtval = 断点 PC
.endm

  .global main
main:

  csrr    s2, mtvec
  la      t0, my_trap
  csrw    mtvec, t0

#------------------------------ C) CSR 非法 ----------------------------------
  PRINTCH 0x43                    # 'C'
  li      s3, 0x61
  la      s1, 1f
1: csrr    t0, 0x7ff              # 未实现 CSR
  EXPECT_ILLEGAL

  li      s3, 0x62
  la      s1, 1f
1: csrw    mhartid, zero          # 只读 CSR（csr[11:10]=2'b11 的通用规则）
  EXPECT_ILLEGAL

#------------------------------ E) ecall / ebreak ----------------------------
  PRINTCH 0x45                    # 'E'
  li      s3, 0x63
  la      s1, 1f
1: ecall
  EXPECT_ECALL

  li      s3, 0x64
  la      s1, 1f
1: .word 0x00100073               # ebreak（强制 32 bit；汇编器默认会压成 c.ebreak）
  EXPECT_EBREAK

  li      s3, 0x65
  la      s1, 1f
1: c.ebreak                       # 16 bit 压缩断点
  EXPECT_EBREAK

#------------------------------ T) MM=1 非对齐访存 ---------------------------
  PRINTCH 0x54                    # 'T'
  csrr    t0, mxstatus
  srli    t1, t0, 15
  andi    t1, t1, 1
  li      t2, 1
  li      s3, 0x66
  bne     t1, t2, bad             # crt0 必须已置 MM=1

  la      s0, xbuf
  li      t0, 0xa1b2c3d4e5f60718
  sd      t0, 0(s0)
  li      t0, 0x5566778899aabbcc
  sd      t0, 9(s0)               # 非对齐 store（跨 8 B 边界）
  ld      t1, 9(s0)               # 非对齐 load 读回
  li      s3, 0x67
  bne     t1, t0, bad

  lw      t1, 2(s0)               # 非对齐 32 bit load（sext）
  li      t2, 0xffffffffc3d4e5f6
  li      s3, 0x68
  bne     t1, t2, bad

#------------------------------ G) xThead 门控关闭 ---------------------------
  PRINTCH 0x47                    # 'G'
  csrr    s4, mxstatus            # 诊断码用 s3，原值必须放别的寄存器
  li      t1, 0x400000            # bit22 = CUSTISAEE
  not     t1, t1
  and     t0, s4, t1
  csrw    mxstatus, t0
  csrr    t2, mxstatus
  srli    t2, t2, 22
  andi    t2, t2, 1
  li      s3, 0x69
  bnez    t2, bad                 # 清 bit22 失败

  li      s3, 0x6a
  la      s1, 1f
1: rev     t2, t2                 # 算术族门控 ee && !cop ⇒ 非法
  EXPECT_ILLEGAL

  li      s3, 0x6b
  la      s1, 1f
1: dcache.call                    # Cache 族门控 ee ^ cop ⇒ 非法
  EXPECT_ILLEGAL

  csrw    mxstatus, s4            # 恢复原值
  csrr    t0, mxstatus
  srli    t0, t0, 22
  andi    t0, t0, 1
  li      s3, 0x6d
  beqz    t0, bad                 # 恢复后 bit22 必须回到 1
  li      t2, 0x0123456789abcdef
  rev     t3, t2
  li      t4, 0xefcdab8967452301
  li      s3, 0x6c
  bne     t3, t4, bad             # 恢复后语义立即可用

  csrw    mtvec, s2
  DONE

bad:
  li      t0, 0x01fffff0
  sw      s3, 0(t0)
  FAILC 0x21                      # '!'
