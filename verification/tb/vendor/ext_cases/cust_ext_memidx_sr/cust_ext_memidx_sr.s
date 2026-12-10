# cust_ext_memidx_sr.s — XTheadMemIdx 索引 store 4 条逐条语义用例
#
# 目的
#   索引 store 的地址 = rs1 + (rs2 << imm2)，被存值在 **rd 槽位**（不是 rs2），
#   只写宽度的低 N 字节。参考 TB 全量例没有逐条钉住"只写低 N 字节 + 负索引 + imm2"。
#
# 覆盖点（4 条）
#   th.srb : 只写 1 B（0xf0），其余字节不变
#   th.srh : 只写 2 B（0xdef0）；imm2=0/1 两种
#   th.srw : 只写 4 B（0x9abcdef0），高 4 B 保持 0
#   th.srd : 写 8 B；负索引 (idx=-1, imm2=3) 命中 base-8
#
# 期望结果
#   print 流 == "HIJK"；随后 PASS。
#   每组做完立即用普通 load 读回比较，避免用例内部互相覆盖造成假绿。
#
# ISA 依据
#   R3S1 表 3.8 / §18.3；thead-extension-spec §9.1；spec/ip/isa.md §2.9；
#   spec/design/iss_matrix_isa.md 的 SRB/SRH/SRW/SRD 行。
#   编码：`srb rd(value), rs1(base), rs2(idx), imm2`。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_memidx_sr

  .include "ext_common.inc"

  .data
  .align 3
sbuf:
  .dword 0, 0, 0, 0

  .text
  .global main
main:
  la      s0, sbuf

#------------------------------ H) th.srb ------------------------------------
  PRINTCH 0x48                    # 'H'
  li      s2, 0x123456789abcdef0
  li      t4, 1
  srb     s2, s0, t4, 0           # buf+1 := 0xf0
  lbu     t2, 1(s0)
  li      t3, 0xf0
  bne     t2, t3, bad
  lbu     t2, 2(s0)               # 相邻字节必须仍为 0
  bne     t2, zero, bad

  addi    s1, s0, 4
  li      t4, -1
  srb     s2, s1, t4, 0           # (buf+4) + (-1) = buf+3
  lbu     t2, 3(s0)
  li      t3, 0xf0
  bne     t2, t3, bad

#------------------------------ I) th.srh ------------------------------------
  PRINTCH 0x49                    # 'I'
  li      s2, 0x123456789abcdef0
  srh     s2, s0, zero, 0         # buf+0 := 0xdef0（高字节不变）
  lhu     t2, 0(s0)
  li      t3, 0xdef0
  bne     t2, t3, bad
  lbu     t2, 2(s0)
  bne     t2, zero, bad

  li      t4, 1
  srh     s2, s0, t4, 1           # (buf) + (1<<1) = buf+2
  lhu     t2, 2(s0)
  bne     t2, t3, bad

#------------------------------ J) th.srw ------------------------------------
  PRINTCH 0x4a                    # 'J'
  li      s2, 0x123456789abcdef0
  li      t4, 1
  srw     s2, s0, t4, 2           # buf+4 := 0x9abcdef0
  ld      t2, 8(s0)               # buf+8 必须仍为 0（不能写 8 B）
  bne     t2, zero, bad
  lwu     t2, 4(s0)
  li      t3, 0x9abcdef0
  bne     t2, t3, bad

  li      t4, 2
  srw     s2, s0, t4, 0           # buf+2 := 0x9abcdef0（未对齐，MM=1 允许）
  lwu     t2, 2(s0)
  bne     t2, t3, bad

#------------------------------ K) th.srd ------------------------------------
  PRINTCH 0x4b                    # 'K'
  li      s2, 0x0f1e2d3c4b5a6978
  li      t4, 1
  srd     s2, s0, t4, 3           # (buf) + (1<<3) = buf+8
  ld      t2, 8(s0)
  bne     t2, s2, bad

  li      s2, 0xa1b2c3d4e5f60718
  addi    s1, s0, 16
  li      t4, -1
  srd     s2, s1, t4, 3           # (buf+16) - 8 = buf+8
  ld      t2, 8(s0)
  bne     t2, s2, bad

  DONE

bad:
  FAILC 0x21                      # '!'
