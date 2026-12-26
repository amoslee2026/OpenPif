# cust_ext_arith.s — XTheadArith / XTheadMac / XTheadCondMov 11 条逐条语义用例
#
# 目的
#   参考 TB 全量例没有逐条覆盖厂商算术族；tests/cust_ext 只测了 condmov+mac 端到端。
#   本用例把矩阵里 XTheadArith 的 11 条一次钉住（含 rd 作为累积源/兜底值的语义）。
#
# 覆盖点（11 条）
#   th.mula  : rd = rd + rs1*rs2（64 bit，结果截低 64）
#   th.muls  : rd = rd - rs1*rs2
#   th.mulaw : 操作数 sext.w，结果 sext.w
#   th.mulsw : 同上，减法
#   th.mulah : 操作数 sext.h（再 sext.w），结果 sext.w
#   th.mulsh : 同上，减法
#   th.addsl : rd = rs1 + (rs2 << imm2)
#   th.srri  : 64 bit 循环右移 imm6
#   th.srriw : 低 32 bit 循环右移 imm5 后 sext.w
#   th.mveqz : rs2 == 0 时 rd = rs1，否则 rd 不变（不是写 0）
#   th.mvnez : rs2 != 0 时 rd = rs1，否则 rd 不变
#
# 期望结果
#   print 流 == "0123456789A"；随后 PASS。
#
# ISA 依据
#   R3S1 表 3.6（PDF p51）/ §18.3；thead-extension-spec §5/§12；
#   spec/ip/isa.md §2.7/§2.8；spec/design/iss_matrix_isa.md 的
#   MULA/MULS/MULAW/MULSW/MULAH/MULSH/ADDSL/SRRI/SRRIW/MVEQZ/MVNEZ 行。
#   golden 口径与 models/iss/internal/cpu/exec_cust_ext.go 的 xtMac/execThSrri*/CondMov 一致
#   （见该文件 §xtMac 的 Operation 注释）。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_arith

  .include "ext_common.inc"

  .text
  .global main
main:

#------------------------------ 0) th.mula -----------------------------------
  PRINTCH 0x30                    # '0'
  li      t2, 7
  li      t3, 9
  li      t4, 5
  mula    t4, t2, t3              # 5 + 63
  li      t5, 68
  bne     t4, t5, bad

  li      t2, -1
  li      t3, 1
  li      t4, 0
  mula    t4, t2, t3
  li      t5, -1
  bne     t4, t5, bad

  li      t2, 0x8000000000000000  # 2^63 * 2 = 2^64 ⇒ 低 64 位 0
  li      t3, 2
  li      t4, 0
  mula    t4, t2, t3
  bne     t4, zero, bad

#------------------------------ 1) th.muls -----------------------------------
  PRINTCH 0x31                    # '1'
  li      t2, 7
  li      t3, 9
  li      t4, 100
  muls    t4, t2, t3
  li      t5, 37
  bne     t4, t5, bad

  li      t2, 2
  li      t3, 3
  li      t4, -1
  muls    t4, t2, t3
  li      t5, -7
  bne     t4, t5, bad

  li      t2, 0x8000000000000000
  li      t3, 2
  li      t4, 0
  muls    t4, t2, t3
  bne     t4, zero, bad

#------------------------------ 2) th.mulaw ----------------------------------
  PRINTCH 0x32                    # '2'
  li      t2, 0xffffffff          # sext.w = -1
  li      t3, 2
  li      t4, 1
  mulaw   t4, t2, t3              # 1 + (-2) = -1（sext.w）
  li      t5, -1
  bne     t4, t5, bad

  li      t2, 2
  li      t3, 3
  li      t4, 0x1234567800000000  # 低 32 位 = 0 ⇒ 结果 sext.w(6)
  mulaw   t4, t2, t3
  li      t5, 6
  bne     t4, t5, bad

  li      t2, 0x80000000          # sext.w = -2^31
  li      t3, 2                   # 乘积 = -2^32 ⇒ 低 32 位 0
  li      t4, 0
  mulaw   t4, t2, t3
  bne     t4, zero, bad

#------------------------------ 3) th.mulsw ----------------------------------
  PRINTCH 0x33                    # '3'
  li      t2, 2
  li      t3, 3
  li      t4, 5
  mulsw   t4, t2, t3
  li      t5, -1
  bne     t4, t5, bad

  li      t2, -1
  li      t3, 1
  li      t4, 0
  mulsw   t4, t2, t3              # 0 - (-1) = 1
  li      t5, 1
  bne     t4, t5, bad

  li      t2, 1
  li      t3, 1
  li      t4, 0x7fffffff
  mulsw   t4, t2, t3
  li      t5, 0x7ffffffe
  bne     t4, t5, bad

#------------------------------ 4) th.mulah ----------------------------------
  PRINTCH 0x34                    # '4'
  li      t2, 0xffff              # sext.h = -1
  li      t3, 2
  li      t4, 0
  mulah   t4, t2, t3
  li      t5, -2
  bne     t4, t5, bad

  li      t2, 0x7fff
  li      t3, 2
  li      t4, 0x7fffffff          # + 0xfffe = 0x8000fffd ⇒ sext.w 负
  mulah   t4, t2, t3
  li      t5, 0xffffffff8000fffd
  bne     t4, t5, bad

  li      t2, 0x00000000ffff0001  # low16 = 1
  li      t3, 3
  li      t4, 0
  mulah   t4, t2, t3
  li      t5, 3
  bne     t4, t5, bad

#------------------------------ 5) th.mulsh ----------------------------------
  PRINTCH 0x35                    # '5'
  li      t2, 3
  li      t3, 4
  li      t4, 100
  mulsh   t4, t2, t3
  li      t5, 88
  bne     t4, t5, bad

  li      t2, 0xffff
  li      t3, 1
  li      t4, 0
  mulsh   t4, t2, t3              # 0 - (-1) = 1
  li      t5, 1
  bne     t4, t5, bad

  li      t2, 1
  li      t3, 1
  li      t4, 0x80000000
  mulsh   t4, t2, t3
  li      t5, 0x7fffffff
  bne     t4, t5, bad

#------------------------------ 6) th.addsl ----------------------------------
  PRINTCH 0x36                    # '6'
  li      t2, 5
  li      t3, 3
  addsl   t4, t2, t3, 2           # 5 + 3<<2 = 17
  li      t5, 17
  bne     t4, t5, bad

  li      t2, -1
  li      t3, 1
  addsl   t4, t2, t3, 0           # -1 + 1 = 0
  bne     t4, zero, bad

  li      t2, 1
  li      t3, 0x8000000000000000
  addsl   t4, t2, t3, 1           # 左移 1 溢出 ⇒ 1
  li      t5, 1
  bne     t4, t5, bad

#------------------------------ 7) th.srri -----------------------------------
  PRINTCH 0x37                    # '7'
  li      t2, 0x0123456789abcdef
  srri    t3, t2, 13
  li      t4, 0x6f78091a2b3c4d5e
  bne     t3, t4, bad

  li      t2, 0x0123456789abcdef
  srri    t3, t2, 0
  bne     t3, t2, bad

  li      t2, 0x0123456789abcdef
  srri    t3, t2, 63
  li      t4, 0x02468acf13579bde
  bne     t3, t4, bad

#------------------------------ 8) th.srriw ----------------------------------
  PRINTCH 0x38                    # '8'
  li      t2, 0x80000001
  srriw   t3, t2, 1
  li      t4, 0xffffffffc0000000
  bne     t3, t4, bad

  li      t2, 0x80000001
  srriw   t3, t2, 0
  li      t4, 0xffffffff80000001
  bne     t3, t4, bad

  li      t2, 0x80000001
  srriw   t3, t2, 31
  li      t4, 3
  bne     t3, t4, bad

#------------------------------ 9) th.mveqz ----------------------------------
  PRINTCH 0x39                    # '9'
  li      t4, 0x111
  li      t2, 0x222
  li      t3, 0
  mveqz   t4, t2, t3
  li      t5, 0x222
  bne     t4, t5, bad

  li      t4, 0x111
  li      t2, 0x222
  li      t3, 5
  mveqz   t4, t2, t3
  li      t5, 0x111
  bne     t4, t5, bad

  li      t4, 0x333
  li      t2, 0x333
  li      t3, 0
  mveqz   t4, t2, t3
  li      t5, 0x333
  bne     t4, t5, bad

#------------------------------ A) th.mvnez ----------------------------------
  PRINTCH 0x41                    # 'A'
  li      t4, 0x111
  li      t2, 0x222
  li      t3, 5
  mvnez   t4, t2, t3
  li      t5, 0x222
  bne     t4, t5, bad

  li      t4, 0x111
  li      t2, 0x222
  li      t3, 0
  mvnez   t4, t2, t3
  li      t5, 0x111
  bne     t4, t5, bad

  li      t4, 0x111
  li      t2, 0x333
  li      t3, -1                  # 非 0 即可
  mvnez   t4, t2, t3
  li      t5, 0x333
  bne     t4, t5, bad

  DONE

bad:
  FAILC 0x21                      # '!'
