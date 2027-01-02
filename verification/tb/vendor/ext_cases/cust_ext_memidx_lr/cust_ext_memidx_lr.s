# cust_ext_memidx_lr.s — XTheadMemIdx 索引 load 7 条逐条语义用例
#
# 目的
#   索引寻址 load 的地址 = rs1 + (rs2 << imm2)，其中 rs2 是**有符号** 64 bit 索引；
#   结果按宽度做符号（lr*）或零（lr*u）扩展。参考 TB 全量例只在 ISA_THEAD/ISA_IMAC
#   里零散用到，这里逐条钉死语义（含负索引、非零 imm2、符号/零扩展边界）。
#
# 覆盖点（7 条）
#   th.lrb  / th.lrbu  : 1 B，符号 / 零扩展；byte 0xef 边界
#   th.lrh  / th.lrhu  : 2 B；0xcdef 边界
#   th.lrw  / th.lrwu  : 4 B；0x89abcdef 边界
#   th.lrd            : 8 B；负索引 (idx=-1, imm2=3) 命中 base-8
#
# 期望结果
#   print 流 == "ABCDEFG"（A..G 各对应一组指令）；随后 PASS。
#
# ISA 依据
#   R3S1 表 3.8（PDF p52）/ §18.3；thead-extension-spec §9.1；
#   spec/ip/isa.md §2.9（位域与地址公式）；spec/design/iss_matrix_isa.md 的
#   LRB/LRH/LRW/LRD/LRBU/LRHU/LRWU 行。
#   编码：`lrb rd, rs1(base), rs2(idx), imm2`（厂商 A-2.8.1 汇编器实测）。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_memidx_lr

  .include "ext_common.inc"

# buf[0..7]  = 0x0123456789abcdef  (bytes: ef cd ab 89 67 45 23 01)
# buf[8..15] = 0xfedcba9876543210  (bytes: 10 32 54 76 98 ba dc fe)
  .data
  .align 3
buf:
  .dword 0x0123456789abcdef
  .dword 0xfedcba9876543210

  .text
  .global main
main:
  la      s0, buf

#------------------------------ A) th.lrb（符号）-----------------------------
  PRINTCH 0x41                    # 'A'
  lrb     t2, s0, zero, 0         # byte0 = 0xef ⇒ -17
  li      t3, -17
  bne     t2, t3, bad

  li      t4, 3
  lrb     t2, s0, t4, 0           # byte3 = 0x89 ⇒ -119
  li      t3, -119
  bne     t2, t3, bad

  li      t4, 1
  lrb     t2, s0, t4, 1           # addr = buf+2, byte 0xab ⇒ -85
  li      t3, -85
  bne     t2, t3, bad

#------------------------------ B) th.lrbu（零扩展）--------------------------
  PRINTCH 0x42                    # 'B'
  lrbu    t2, s0, zero, 0         # 0xef
  li      t3, 0xef
  bne     t2, t3, bad

  li      t4, 7
  lrbu    t2, s0, t4, 0           # byte7 = 0x01
  li      t3, 1
  bne     t2, t3, bad

  li      t4, 2
  lrbu    t2, s0, t4, 2           # addr = buf+8, byte 0x10
  li      t3, 0x10
  bne     t2, t3, bad

#------------------------------ C) th.lrh（符号）-----------------------------
  PRINTCH 0x43                    # 'C'
  lrh     t2, s0, zero, 0         # half0 = 0xcdef ⇒ 0xffff_ffff_ffff_cdef
  li      t3, -12817
  bne     t2, t3, bad

  li      t4, 3
  lrh     t2, s0, t4, 1           # addr = buf+6, half = 0x0123
  li      t3, 0x123
  bne     t2, t3, bad

  li      t4, -1
  addi    s1, s0, 2
  lrh     t2, s1, t4, 1           # addr = buf+2-2 = buf+0 ⇒ 0xcdef 符号扩展
  li      t3, -12817
  bne     t2, t3, bad

#------------------------------ D) th.lrhu（零扩展）--------------------------
  PRINTCH 0x44                    # 'D'
  lrhu    t2, s0, zero, 0         # 0xcdef
  li      t3, 0xcdef
  bne     t2, t3, bad

  li      t4, 3
  lrhu    t2, s0, t4, 1           # 0x0123
  li      t3, 0x123
  bne     t2, t3, bad

  li      t4, 1
  lrhu    t2, s0, t4, 2           # addr = buf+4, half = 0x4567
  li      t3, 0x4567
  bne     t2, t3, bad

#------------------------------ E) th.lrw（符号）-----------------------------
  PRINTCH 0x45                    # 'E'
  lrw     t2, s0, zero, 0         # word0 = 0x89abcdef ⇒ sext
  li      t3, 0xffffffff89abcdef
  bne     t2, t3, bad

  li      t4, 1
  lrw     t2, s0, t4, 2           # addr = buf+4, 0x01234567
  li      t3, 0x01234567
  bne     t2, t3, bad

#------------------------------ F) th.lrwu（零扩展）--------------------------
  PRINTCH 0x46                    # 'F'
  lrwu    t2, s0, zero, 0         # 0x89abcdef
  li      t3, 0x89abcdef
  bne     t2, t3, bad

  li      t4, 1
  lrwu    t2, s0, t4, 2           # 0x01234567
  li      t3, 0x01234567
  bne     t2, t3, bad

#------------------------------ G) th.lrd ------------------------------------
  PRINTCH 0x47                    # 'G'
  lrd     t2, s0, zero, 0         # 0x0123456789abcdef
  li      t3, 0x0123456789abcdef
  bne     t2, t3, bad

  li      t4, -1
  addi    s1, s0, 8
  lrd     t2, s1, t4, 3           # addr = (buf+8) + (-1<<3) = buf
  li      t3, 0x0123456789abcdef
  bne     t2, t3, bad

  lrd     t2, s1, zero, 0         # buf+8
  li      t3, 0xfedcba9876543210
  bne     t2, t3, bad

  DONE

bad:
  FAILC 0x21                      # '!'
