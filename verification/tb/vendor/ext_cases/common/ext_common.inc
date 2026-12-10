# ext_common.inc — verification/tb/vendor/ext_cases 的共享汇编宏
#
# 协议（与 verification/tb/vendor/tb_vendor_core.sv / crt0_hp.s 一致）：
#   · PASS：main 走 DONE → 向 tohost 窗口写 1（供 ISS 退出），再跳 crt0 __exit
#     （退休 0x444333222 magic → TB 判 PASS）。
#   · FAIL：FAILC <ch> 先向厂商 printf 窗口写一个诊断字符，再跳 __fail。
#   · 进度：PRINTCH <ch> 向 0x01ff_fff0 写一字节；runner 逐字节比对期望流，
#     所以"PASS 但流不对"也能被发现（不会只看 RESULT）。
#
# 期望流（每例一个字符串）登记在 utils/run_vendor_ext.sh 的 EXT_EXPECT。
#
# 注意：PRINTCH 破坏 t0/t1；任何跨 PRINTCH 存活的值不要放这两个寄存器。

.macro PRINTCH ch
.ifndef ISS_BUILD
  li      t0, 0x01fffff0
  li      t1, \ch
  sw      t1, 0(t0)
.endif
.endm

.macro FAILC ch
  PRINTCH \ch
  j       __fail
.endm

# DONE：tohost=1（ISS 的 --tohost 0x8000f000 退出码 0）+ crt0 __exit magic（TB PASS）
.macro DONE
  li      t0, 0x8000f000
  li      t1, 1
  sd      t1, 0(t0)
  la      x1, __exit
  jr      x1
.endm
