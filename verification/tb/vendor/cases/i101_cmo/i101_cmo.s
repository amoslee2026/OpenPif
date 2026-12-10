# i101_cmo.s — I-101 最小验证集之二：XTheadCmo（`dcache.call` / `icache.iall`）
#
# 目的：I-101（XTheadCmo 22 条译码缺失）补齐后 10 秒判绿。
#   未实现时：`dcache.call`（0x0010000b，opcode 0x0b）触发 cause=2 → __fail；
#             sleep 用例正文的 `dcache.call` 就是因此卡住的（见 TRIAGE §3）。
#   实现后：这几条 CMO 不产生数据结果，只验证"能译码、能退休、不陷入"。
#
# 说明：`sync*` 家族由 harness 在编译期映射为 fence*（A-134 口径），所以这里只留
#       CMO 本身；若 RTL 补齐了 CMO，可把 build_case.sh 里的 sync 映射去掉。
#
# 输出协议：进入 CMO 块前打 'M'；**成功时 print.log 恰为 "M"**。
#   · CMO 未实现：cause=2 → __fail，print.log = "M" 且 fault_pc 指向第一条 CMO；
#   · CMO 后读回数据不对：'M' 之后跟 'C'。
#
# 编译：xthead profile（需要 `dcache.call` 等助记符可汇编）：
#   bash verification/tb/vendor/build_case.sh i101_cmo
#   bash utils/run_vendor_tb.sh --local --cases i101_cmo --max-cycles 50000

.macro PRINTCH ch
  li      t0, 0x01fffff0
  li      t1, \ch
  sw      t1, 0(t0)
.endm

  .text
  .global main
main:

  PRINTCH 0x4d                    # 'M'
  li      t0, 0x80007000          # 一段 DRAM 地址（不会被解释为 MMIO）
  sw      zero, 0(t0)             # 先落一次普通 store，确保 D-cache 有 dirty 行
  fence

  dcache.call                     # 按 VA 清/写回该行（XTheadCmo）
  fence
  dcache.ciall                    # 整个 D-cache 无效
  fence
  icache.iall                     # 整个 I-cache 无效
  fence.i

  lw      t1, 0(t0)               # CMO 之后仍能正常读回
  bnez    t1, fail

  la      x1, __exit
  jr      x1

fail:   PRINTCH 0x43              # 'C' → CMO 之后读回数据不对
        j __fail
