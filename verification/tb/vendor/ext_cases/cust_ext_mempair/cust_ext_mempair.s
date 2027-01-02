# cust_ext_mempair.s — XTheadMemPair 5 条双寄存器访存用例
#
# 目的
#   参考 TB 全量例未逐条覆盖 MemPair；本用例钉住"两笔独立访存 + rd1/rd2 方向 +
#   imm2 是位移量（<<4 / <<3，不是 MemIdx 的移位次数）"。
#
# 覆盖点（5 条）
#   th.ldd  : rd1 ← mem[a], rd2 ← mem[a+8]（a = rs1 + imm2<<4）
#   th.lwd  : 两个 32 bit 符号扩展
#   th.lwud : 两个 32 bit 零扩展
#   th.sdd  : mem[a] ← rd1, mem[a+8] ← rd2
#   th.swd  : 两笔低 32 bit store
#
# 期望结果
#   print 流 == "01234"；随后 PASS。
#
# ISA 依据
#   R3S1 §18.3.13/34/37/42/57；thead-extension-spec §10；spec/ip/isa.md §2.9
#   （含 `rd2 = x0` 合法形态说明）；spec/design/iss_matrix_isa.md 的 LDD/LWD/LWUD/SDD/SWD 行。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_mempair

  .include "ext_common.inc"

  .data
  .align 4
pbuf:
  .dword 0, 0, 0, 0, 0, 0, 0, 0

  .text
  .global main
main:
  la      s0, pbuf

#------------------------------ 0) th.ldd ------------------------------------
  PRINTCH 0x30                    # '0'
  li      t0, 0x1111222233334444
  sd      t0, 0(s0)
  li      t0, 0x5555666677778888
  sd      t0, 8(s0)
  ldd     t2, t3, (s0), 0, 4
  li      t4, 0x1111222233334444
  bne     t2, t4, bad
  li      t4, 0x5555666677778888
  bne     t3, t4, bad

  li      t0, 0xaaaabbbbccccdddd
  sd      t0, 16(s0)
  li      t0, 0xeeeeffff00001111
  sd      t0, 24(s0)
  ldd     t2, t3, (s0), 1, 4     # a = base + 16
  li      t4, 0xaaaabbbbccccdddd
  bne     t2, t4, bad
  li      t4, 0xeeeeffff00001111
  bne     t3, t4, bad

#------------------------------ 1) th.lwd ------------------------------------
  PRINTCH 0x31                    # '1'
  li      t0, 0xffffffff
  sw      t0, 0(s0)               # -1 signed
  li      t0, 0x80000000
  sw      t0, 4(s0)               # -2^31 signed
  lwd     t2, t3, (s0), 0, 3
  li      t4, -1
  bne     t2, t4, bad
  li      t4, 0xffffffff80000000
  bne     t3, t4, bad

  li      t0, 0x0000007f
  sw      t0, 8(s0)
  li      t0, 0x00000080
  sw      t0, 12(s0)
  lwd     t2, t3, (s0), 1, 3     # a = base + 8
  li      t4, 0x7f
  bne     t2, t4, bad
  li      t4, 0x80
  bne     t3, t4, bad

#------------------------------ 2) th.lwud -----------------------------------
  PRINTCH 0x32                    # '2'
  li      t0, 0xffffffff
  sw      t0, 8(s0)
  li      t0, 0x80000000
  sw      t0, 12(s0)
  lwud    t2, t3, (s0), 1, 3     # 32 bit 对的 imm2 步长 = 8 B ⇒ a = base + 8
  li      t4, 0xffffffff
  li      s3, 0x21
  bne     t2, t4, bad
  li      t4, 0x80000000
  li      s3, 0x22
  bne     t3, t4, bad

#------------------------------ 3) th.sdd ------------------------------------
  PRINTCH 0x33                    # '3'
  li      t2, 0x0123456789abcdef
  li      t3, 0xfedcba9876543210
  sdd     t2, t3, (s0), 0, 4
  ld      t4, 0(s0)
  li      s3, 0x31
  bne     t4, t2, bad
  ld      t4, 8(s0)
  li      s3, 0x32
  bne     t4, t3, bad

  li      t2, 0x0f0f0f0f0f0f0f0f
  li      t3, 0xf0f0f0f0f0f0f0f0
  sdd     t2, t3, (s0), 1, 4     # a = base + 16
  ld      t4, 16(s0)
  li      s3, 0x33
  bne     t4, t2, bad
  ld      t4, 24(s0)
  li      s3, 0x34
  bne     t4, t3, bad

#------------------------------ 4) th.swd ------------------------------------
  PRINTCH 0x34                    # '4'
  sd      zero, 8(s0)             # 哨兵：swd 不得触碰第三字
  li      t2, 0xaaaaaaaabbbbcccc
  li      t3, 0xddddddddeeeeffff
  swd     t2, t3, (s0), 0, 3
  lwu     t4, 0(s0)
  li      t5, 0xbbbbcccc
  li      s3, 0x41
  bne     t4, t5, bad
  lwu     t4, 4(s0)
  li      t5, 0xeeeeffff
  li      s3, 0x42
  bne     t4, t5, bad
  lwu     t4, 8(s0)               # 第三字不能被写
  li      s3, 0x43
  bne     t4, zero, bad

  DONE

bad:
  li      t0, 0x01fffff0
  sw      s3, 0(t0)
  FAILC 0x21                      # '!'
