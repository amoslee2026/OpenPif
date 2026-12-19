#=============================================================================
# m3_exc_sq_drain.S —— drain 判据「按程序序截断」判别用例（精确例外 × SQ）
#
# 目的（回归门禁）：ROB head 是**同步例外**（非法指令，mcause=2）时，比 head
#   年轻的 store 只是推测执行的、永不退休。若 drain 判据取「整个 SQ 为空」
#   （`sq_idle`），这些年轻项的 `vld` 恒 1 ⇒ `drain_ok` 恒 0 ⇒ trap 取不走
#   ⇒ 死锁。正确判据 MUST 按程序序截断到 head（`sq_idle_upto`）。
#
# 结构（必须让「年轻 store 已在 SQ 中」真的发生）：
#   ① `div`（多拍执行体）先把 ROB head 顶住若干拍，给前端时间把后面的
#      「非法指令 + 2 笔 store」译码/重命名（store 在**重命名期**就入 SQ，
#      不等执行）；
#   ② head 变成非法指令，其后**紧跟 ≥2 笔 store**（覆盖「多笔未退休 store」
#      这条回潮路径）；
#   ③ trap handler 记录 mcause/mepc 并跳过 4 B 非法指令；
#   ④ 主流自检 mcause==2，写 tohost=1（PASS），并把 mcause/mepc/魔数写进
#      signature 区供与 expected.txt 比对。
#
# 判别力（改回旧判据必红）：把 `openpif_core.sv` 的 `drain_ok` 改回
#   `lsu_idle && sq_idle && !ser_busy` 后，本用例在 --max-cycles 内**到不了
#   tohost**（harness 判 timeout FAIL）。见同目录 README.md。
#
# 期望：RESULT PASS + signature MATCH
#   signature[0] = 2（mcause）  signature[1] = 0x8000003C（非法指令 PC）
#   signature[2] = 0x5a5a（走到自检之后）
#
# @spec-ref: spec/design/mas_frontend.md §5.4（精确例外）、§7.4（store queue）
#=============================================================================

    .section .text
    .globl _start







_start:
    li      s0, 0x80002000        # x8 = signature 基址
    li      t0, 0x80000080        # mtvec = trap_handler
    csrw    mtvec, t0              # 例外入口
    li      a0, 0x80000800        # x10 = 擦写区（年轻 store 的目标）
    li      a1, 0x1111
    li      a2, 0x2222
    li      s1, 100
    li      s2, 7
    .word   0x0324c9b3             # div s3, s1, s2（多拍：撑开推测窗口）
    .word   0xFFFFFFFF             # ← ROB head 的同步例外（mcause=2），@0x8000003C
    sd      a1, 0(a0)              # 年轻 store #1（推测执行，永不退休）
    sd      a2, 8(a0)              # 年轻 store #2
    j       after
    .align  7                      # 0x80000080

#---------------------------------------------------------------------------
# trap handler：记录 mcause/mepc，跳过 4 B 的非法指令
#---------------------------------------------------------------------------
trap_handler:
    csrr    t1, mcause
    sd      t1, 0(s0)              # signature[0] = mcause (2)
    csrr    t2, mepc
    sd      t2, 8(s0)              # signature[1] = 非法指令 PC
    addi    t2, t2, 4
    csrw    mepc, t2
    mret

after:
    li      t3, 2
    ld      t4, 0(s0)
    bne     t3, t4, fail           # mcause 必须是 2
    li      t5, 0x5a5a
    sd      t5, 16(s0)             # signature[2] = 0x5a5a（走到这里）
    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)              # tohost = 1 → PASS
hang:
    j       hang

fail:
    li      t0, 0x80001000
    li      t1, 0x10001
    sd      t1, 0(t0)
fail_hang:
    j       fail_hang
