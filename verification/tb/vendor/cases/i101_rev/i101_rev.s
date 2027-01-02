# i101_rev.s — I-101 最小验证集之一：XTheadBs `rev` / `revw`
#
# 目的：I-101（XTheadCmo + XTheadBs rev/revw 译码缺失）补齐后 10 秒判绿。
#   未实现时：`rev` 的编码 0x8203138b 触发 cause=2 → crt0 trap handler → __fail
#             （TB 的 TRAP 行给出 fault_pc，正好落在 `rev` 上）；
#   实现后：rev/revw 结果与 ISA 定义不符 → 打字符 'R'/'r' 再 __fail。
#
# 语义（厂商 A XTheadBs）：`rev rd,rs` 把 64 bit 寄存器**按字节逆序**；
# `revw rd,rs` 只逆序低 32 bit（高位按符号/零扩展，这里比较低 32 bit）。
#
# 输出协议：进入 rev 前打 'V'，进入 revw 前打 'W'；**成功时 print.log 恰为 "VW"**。
#   · `rev` 未实现：cause=2 → __fail，print.log = "V"；
#   · `revw` 未实现：print.log = "VW" 后 fail（fault_pc 指向 revw）；
#   · 值不对：'V'/'W' 之后跟 'R'/'r'（本文件下方 fail_rev/fail_revw）。
#
# 编译：xthead profile（需要 `rev` 助记符可汇编）：
#   bash verification/tb/vendor/build_case.sh i101_rev
#   bash utils/run_vendor_tb.sh --local --cases i101_rev --max-cycles 50000

.macro PRINTCH ch
  li      t0, 0x01fffff0
  li      t1, \ch
  sw      t1, 0(t0)
.endm

  .text
  .global main
main:

#------------------------------ rev (64 bit) --------------------------------
  PRINTCH 0x56                    # 'V'
  li      t1, 0x0123456789abcdef
  rev     t2, t1
  li      t3, 0xefcdab8967452301
  bne     t2, t3, fail_rev

#------------------------------ revw (低 32 bit) ----------------------------
  PRINTCH 0x57                    # 'W'
  li      t1, 0x01234567
  revw    t3, t1
  srli    t4, t3, 32
  snez    t4, t4                  # revw 结果高 32 bit 必须为 0
  bnez    t4, fail_revw
  slli    t3, t3, 32
  srli    t3, t3, 32
  li      t4, 0x67452301
  bne     t3, t4, fail_revw

  la      x1, __exit
  jr      x1

fail_rev:   PRINTCH 0x52        # 'R' → rev
            j __fail
fail_revw:  PRINTCH 0x72        # 'r' → revw
            j __fail
