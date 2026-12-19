# cust_ext_cmo.s — XTheadCmo 7 条 cache 维护指令用例（D 侧 5 条 + I 侧 2 条）
#
# 目的
#   官方 cache_op/i101_cmo 只覆盖 dcache.call/ciall/iall/icache.iall 的"能退休"；
#   本用例覆盖 D 侧整表/按 PA 行两类维护 + I 侧整表/按 VA 行两类，并**每次维护后
#   读回数据**，确认 clean 不丢 dirty 数据、invalidate 后能重新回填。
#
# 覆盖点（7 条，全部在 M 态、MXSTATUS.CUSTISAEE=1 下合法）
#   th.dcache.call  : 整表 clean（dirty 行写回 L2，数据保留）
#   th.dcache.ciall : 整表 clean + invalidate
#   th.dcache.iall  : 整表 invalidate（先 call 清干净再失效）
#   th.dcache.cpa R : 按 PA 单行 clean
#   th.dcache.ipa R : 按 PA 单行 invalidate（先 cpa 再 ipa）
#   th.icache.iall  : 整表 I-cache 失效
#   th.icache.iva R : 按 VA 单行 I-cache 失效
#
# 期望结果
#   print 流 == "mnopqrs"（每条 CMO 前一个字符）；随后 PASS。
#
# ISA 依据
#   R3S1 表 3.9（PDF p54）/ §18.4；spec/ip/isa.md §2.10；
#   spec/design/iss_matrix_isa.md 的 DCACHE.CALL/CIALL/IALL/CPA/IPA 与
#   ICACHE.IALL/IVA 行。真实维护类型见 rtl/decode/openpif_decode_pkg.sv 的
#   xth_cmo_kind()/xth_dcmo_line()。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_cmo

  .include "ext_common.inc"

  .data
  .align 6                        # 64 B（单 cache line 内）
cbuf:
  .dword 0, 0, 0, 0, 0, 0, 0, 0

  .text
icall:                            # I-cache 行的样本函数
  li      a0, 0x5aa5
  ret

  .global main
main:
  la      s0, cbuf

#------------------------------ m) dcache.call -------------------------------
  PRINTCH 0x6d                    # 'm'
  li      t0, 0x1122334455667788
  sd      t0, 0(s0)               # 制造 dirty 行
  fence
  dcache.call                     # clean all：写回但保留
  fence
  ld      t2, 0(s0)
  bne     t2, t0, bad

#------------------------------ n) dcache.ciall ------------------------------
  PRINTCH 0x6e                    # 'n'
  li      t0, 0x99aabbccddeeff00
  sd      t0, 0(s0)
  fence
  dcache.ciall                    # clean + invalidate all
  fence
  ld      t2, 0(s0)
  bne     t2, t0, bad

#------------------------------ o) dcache.iall -------------------------------
  PRINTCH 0x6f                    # 'o'
  li      t0, 0x0f1e2d3c4b5a6978
  sd      t0, 0(s0)
  fence
  dcache.call                     # 先清干净，避免 iall 丢弃 dirty 数据
  fence
  dcache.iall                     # invalidate all
  fence
  ld      t2, 0(s0)
  bne     t2, t0, bad

#------------------------------ p) dcache.cpa --------------------------------
  PRINTCH 0x70                    # 'p'
  li      t0, 0x0123456789abcdef
  sd      t0, 8(s0)
  fence
  addi    t1, s0, 8               # PA = VA（satp=bare）
  dcache.cpa t1                   # 单行 clean
  fence
  ld      t2, 8(s0)
  bne     t2, t0, bad

#------------------------------ q) dcache.ipa --------------------------------
  PRINTCH 0x71                    # 'q'
  li      t0, 0xfedcba9876543210
  sd      t0, 8(s0)
  fence
  addi    t1, s0, 8
  dcache.cpa t1                   # 先 clean
  fence
  dcache.ipa t1                   # 再 invalidate 单行
  fence
  ld      t2, 8(s0)               # 从 L2 重新回填
  bne     t2, t0, bad

#------------------------------ r) icache.iall -------------------------------
  PRINTCH 0x72                    # 'r'
  fence.i
  icache.iall                     # I-cache 整表失效
  fence.i
  jal     ra, icall               # 重新取指并执行
  li      t3, 0x5aa5
  bne     a0, t3, bad

#------------------------------ s) icache.iva --------------------------------
  PRINTCH 0x73                    # 's'
  la      t1, icall
  icache.iva t1                   # 按 VA 失效该行
  fence.i
  li      a0, 0
  jal     ra, icall
  li      t3, 0x5aa5
  bne     a0, t3, bad

  DONE

bad:
  FAILC 0x21                      # '!'
