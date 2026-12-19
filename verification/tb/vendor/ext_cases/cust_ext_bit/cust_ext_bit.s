# cust_ext_bit.s — XTheadBit 8 条逐条语义用例（边界/符号扩展/空位段）
#
# 目的
#   参考 TB 全量例只有一个 ISA_THEAD 冒烟用例粗测厂商扩展；本用例把 XTheadBit 族 8 条
#   指令逐条语义钉住，作为 337 条 ISA 矩阵的"已执行 + 结果正确"证据。
#
# 覆盖点（8 条，逐条 >= 2 组边界向量）
#   th.rev    : 64 bit 字节逆序；全 0 / 全 1 / 单字节
#   th.revw   : 低 32 bit 逆序后 **符号扩展**（as-built 口径，spec/ip/isa.md §2.8）
#   th.ff0    : 从 bit63 起连续 1 的个数（全 1 = 64，MSB=0 = 0）
#   th.ff1    : 从 bit63 起连续 0 的个数（= clz；全 0 = 64）
#   th.tst    : (rs1 >> imm6) & 1，imm6 = 6 bit 立即数（0..63）
#   th.tstnbz : 逐字节，源字节 == 0 → 结果字节 0xff，否则 0x00
#   th.ext    : sext(rs1[imm1:imm2])；imm1 < imm2（空位段）→ 0
#   th.extu   : zext(rs1[imm1:imm2])；空位段 → 0
#
# 期望结果
#   print 流 == "01234567"（每族一个字符，检查通过后才继续）；随后 PASS。
#   任一向量不符 → 打印 '!' 再 __fail；TB 输出 RESULT ... FAIL + fault_pc。
#
# ISA 依据
#   R3S1 表 3.6/3.7（PDF p51）；spec/ip/isa.md §2.8（编码与 as-built 语义冻结）；
#   spec/design/iss_matrix_isa.md §2 的 EXT/EXTU/FF0/FF1/REV/REVW/TST/TSTNBZ 行。
#   编码：厂商 A-900-gcc V2.8.1 汇编器实测（opcode custom-0 = 0x0b，funct3 = 001）。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_bit

  .include "ext_common.inc"

  .text
  .global main
main:

#------------------------------ 0) th.rev ------------------------------------
  PRINTCH 0x30                    # '0'
  li      t2, 0x0123456789abcdef
  rev     t3, t2
  li      t4, 0xefcdab8967452301
  bne     t3, t4, bad

  li      t2, 0
  rev     t3, t2
  bne     t3, zero, bad

  li      t2, -1
  rev     t3, t2
  bne     t3, t2, bad

  li      t2, 0x00000000000000ff
  rev     t3, t2
  li      t4, 0xff00000000000000
  bne     t3, t4, bad

#------------------------------ 1) th.revw -----------------------------------
  PRINTCH 0x31                    # '1'
  li      t2, 0x0123456789abcdef
  revw    t3, t2                  # low32 = 0x89abcdef -> 0xefcdab89，bit31=1 ⇒ 符号扩展
  li      t4, 0xffffffffefcdab89
  bne     t3, t4, bad

  li      t2, 0x0000000001234567
  revw    t3, t2                  # -> 0x0000000067452301
  li      t4, 0x0000000067452301
  bne     t3, t4, bad

  li      t2, 0xffffffff00000000
  revw    t3, t2                  # low32 = 0 -> 0
  bne     t3, zero, bad

  li      t2, 0x0000000080000000
  revw    t3, t2                  # 0x80000000 -> 0x00000080, bit31=0
  li      t4, 0x0000000000000080
  bne     t3, t4, bad

#------------------------------ 2) th.ff0 ------------------------------------
  PRINTCH 0x32                    # '2'
  li      t2, -1
  ff0     t3, t2
  li      t4, 64
  bne     t3, t4, bad

  li      t2, 0x7fffffffffffffff  # MSB=0
  ff0     t3, t2
  bne     t3, zero, bad

  li      t2, 0xfff0000000000000  # 12 个前导 1
  ff0     t3, t2
  li      t4, 12
  bne     t3, t4, bad

  li      t2, 0x8000000000000000
  ff0     t3, t2
  li      t4, 1
  bne     t3, t4, bad

#------------------------------ 3) th.ff1 ------------------------------------
  PRINTCH 0x33                    # '3'
  li      t2, 0
  ff1     t3, t2
  li      t4, 64
  bne     t3, t4, bad

  li      t2, -1
  ff1     t3, t2
  bne     t3, zero, bad

  li      t2, 0x0000ffffffffffff
  ff1     t3, t2
  li      t4, 16
  bne     t3, t4, bad

  li      t2, 1
  ff1     t3, t2
  li      t4, 63
  bne     t3, t4, bad

#------------------------------ 4) th.tst ------------------------------------
  PRINTCH 0x34                    # '4'
  li      t2, 0x8000000000000000
  tst     t3, t2, 63
  li      t4, 1
  bne     t3, t4, bad

  li      t2, 0x8000000000000000
  tst     t3, t2, 62
  bne     t3, zero, bad

  li      t2, 0x5
  tst     t3, t2, 2
  li      t4, 1
  bne     t3, t4, bad

  li      t2, 0x5
  tst     t3, t2, 1
  bne     t3, zero, bad

#------------------------------ 5) th.tstnbz ---------------------------------
  PRINTCH 0x35                    # '5'
  li      t2, 0x00ff0000000000aa  # 字节: aa 00 00 00 00 00 ff 00
  tstnbz  t3, t2
  li      t4, 0xff00ffffffffff00
  bne     t3, t4, bad

  li      t2, 0
  tstnbz  t3, t2
  li      t4, -1                   # 全 0 → 全 0xff
  bne     t3, t4, bad

  li      t2, -1
  tstnbz  t3, t2
  bne     t3, zero, bad

  li      t2, 0x0102030405060708
  tstnbz  t3, t2
  bne     t3, zero, bad

#------------------------------ 6) th.ext ------------------------------------
  PRINTCH 0x36                    # '6'
  li      t2, 0xfedcba9876543210
  ext     t3, t2, 63, 0           # 全宽：原值
  bne     t3, t2, bad

  li      t2, 0xfedcba9876543210
  ext     t3, t2, 7, 4            # bits[7:4] = 1
  li      t4, 1
  bne     t3, t4, bad

  li      t2, 0xfedcba9876543210
  ext     t3, t2, 63, 60          # bits[63:60] = 0xf ⇒ 符号扩展
  li      t4, -1
  bne     t3, t4, bad

  li      t2, 0xfedcba9876543210
  ext     t3, t2, 11, 8           # bits[11:8] = 0x2
  li      t4, 2
  bne     t3, t4, bad

  li      t2, 0x8000000000000000
  ext     t3, t2, 63, 63          # 单 bit 63 = 1 ⇒ -1
  li      t4, -1
  bne     t3, t4, bad

  li      t2, 0xffffffffffffffff
  ext     t3, t2, 3, 4            # 空位段 imm1<imm2 ⇒ 0
  bne     t3, zero, bad

#------------------------------ 7) th.extu -----------------------------------
  PRINTCH 0x37                    # '7'
  li      t2, 0xfedcba9876543210
  extu    t3, t2, 63, 60          # 0xf 零扩展
  li      t4, 0xf
  bne     t3, t4, bad

  li      t2, 0xfedcba9876543210
  extu    t3, t2, 7, 0            # 0x10
  li      t4, 0x10
  bne     t3, t4, bad

  li      t2, 0x8000000000000000
  extu    t3, t2, 63, 63          # 1
  li      t4, 1
  bne     t3, t4, bad

  li      t2, 0xffffffffffffffff
  extu    t3, t2, 3, 4            # 空位段 ⇒ 0
  bne     t3, zero, bad

  DONE

bad:
  FAILC 0x21                      # '!'
