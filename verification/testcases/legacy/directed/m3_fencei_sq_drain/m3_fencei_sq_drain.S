#=============================================================================
# m3_fencei_sq_drain.S —— drain 判据「按程序序截断」判别用例（fence.i × SQ）
#
# 目的（回归门禁）：`fence.i` 是退休点串行动作，进入条件用 `drain_ok`。
#   它后面（更年轻）的 store 是推测执行的、永不退休；若 `drain_ok` 用「整个
#   SQ 为空」（`sq_idle`）⇒ `drain_ok` 恒 0 ⇒ `fence.i` 永不完成 ⇒ 死锁。
#   正确判据 MUST 按程序序截断到 head（`sq_idle_upto`）。
#
# 结构：
#   ① `div`（多拍）撑开推测窗口，让后面的「fence.i + 2 笔 store」在 fence.i
#      成为 head 之前就译码/重命名（store 在重命名期入 SQ）；
#   ② `fence.i` 成为 head，其后紧跟 ≥2 笔未退休 store；
#   ③ fence.i 完成后写 tohost=1（PASS）。
#
# 判别力（改回旧判据必红）：把 `openpif_core.sv` 的 `drain_ok` 改回
#   `lsu_idle && sq_idle && !ser_busy` 后，本用例在 --max-cycles 内到不了
#   tohost（harness 判 timeout FAIL）。见同目录 README.md。
#
# 期望：RESULT PASS + signature MATCH（signature[2] = 0x5a5a）
#
# @spec-ref: spec/design/mas_frontend.md §5.4（串行退休动作）、§7.4（store queue）
#=============================================================================

    .section .text
    .globl _start

_start:
    li      s0, 0x80002000         # x8  = signature 基址
    li      a0, 0x80000800         # x10 = 擦写区
    li      a1, 0x1111
    li      s1, 100
    li      s2, 7
    .word   0x0324c9b3             # div s3, s1, s2（多拍：撑开推测窗口）
    .word   0x0000100f             # fence.i（串行退休动作，gated by drain_ok）
    sd      a1, 0(a0)              # 年轻 store #1（推测执行，永不退休）
    sd      a1, 8(a0)              # 年轻 store #2
    li      t5, 0x5a5a
    sd      t5, 16(s0)             # signature[2] = 0x5a5a（fence.i 之后走到了）
    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)              # tohost = 1 → PASS
hang:
    j       hang
