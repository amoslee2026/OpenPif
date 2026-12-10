# cust_ext_sync.s — XTheadSync 4 条内存序/指令序屏障用例
#
# 目的
#   参考 TB 全量例的 crt0 在 `__exit` 里只执行 `sync`（SYNC 行）；其余 3 条没有退休证据。
#   本用例把 4 条都执行一遍，并在每条屏障后做 store→load 读回，确认屏障不改变
#   数据可见性、不产生异常。
#
# 覆盖点（4 条）
#   sync    : 全序屏障（≈ fence iorw,iorw）
#   sync.s  : store 序屏障（本核单核下取更强全序）
#   sync.i  : 指令同步（≈ fence.i；后续取指看到最新存储）
#   sync.is : 指令 + store 同步
#
# 期望结果
#   print 流 == "0123"；随后 PASS。
#
# ISA 依据
#   R3S1 表 3.10（PDF p54–55）/ §18.3；编码冻结值 0x0180_000b / 0x0190_000b /
#   0x01a0_000b / 0x01b0_000b（spec/ip/isa.md §2.11）；RTL 执行面见
#   rtl/decode/openpif_decode_pkg.sv 的 custom-0 SYNC 精确匹配分支。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_sync

  .include "ext_common.inc"

  .data
  .align 3
sbuf:
  .dword 0, 0

  .text
icall:
  li      a0, 0x0badf00d
  ret

  .global main
main:
  la      s0, sbuf

#------------------------------ 0) sync -------------------------------------
  PRINTCH 0x30                    # '0'
  li      t0, 0x1122334455667788
  sd      t0, 0(s0)
  sync
  ld      t1, 0(s0)
  bne     t1, t0, bad

#------------------------------ 1) sync.s -----------------------------------
  PRINTCH 0x31                    # '1'
  li      t0, 0x99aabbccddeeff00
  sd      t0, 0(s0)
  sync.s
  ld      t1, 0(s0)
  bne     t1, t0, bad

#------------------------------ 2) sync.i -----------------------------------
  PRINTCH 0x32                    # '2'
  sync.i                          # 指令同步后仍能正常取指/调用
  jal     ra, icall
  li      t2, 0x0badf00d
  bne     a0, t2, bad

#------------------------------ 3) sync.is ----------------------------------
  PRINTCH 0x33                    # '3'
  li      t0, 0x0f1e2d3c4b5a6978
  sd      t0, 8(s0)
  sync.is
  ld      t1, 8(s0)
  bne     t1, t0, bad
  jal     ra, icall
  li      t2, 0x0badf00d
  bne     a0, t2, bad

  DONE

bad:
  FAILC 0x21                      # '!'
