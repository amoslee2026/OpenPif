# m2_issue —— G-ISSUE-1（宽度）判据用例
#   4 条互相独立的 ALU 链 × 64 轮 + 短分支循环：静态可多发射窗口 = 4×64 = 256 对。
#
#   判据（**4 发射树口径**，探针 = rtl/core/openpif_core.sv 的 `[M1W]` 快照行）：
#     ① multi_ex >= 32  —— 同拍「≥2 槽真的在执行」的拍数（口径见
#        spec/design/missue_4wide.md §7：`1'(ex_valid_q)+countones(sx_vld&~sx_done)`）；
#     ② ret_max  >= 2   —— 实测退休窗最大宽度（RETIRE_W=4 / 每拍实退上限 3）；
#     ③ signature 与 ISS 金标准逐字一致（跑用例的 PASS 判据之一）。
#   阈值来历：wt/p2-4wide-full（eeaa6344）实测 multi_ex=88、ret_max=2、iss_max=3、
#     dec_max=4（本目录 check_issue_w.sh 从 VCS 日志里取最后一条 `[M1W]` 断言）。
#     32 = 实测的 ~36%：既排除「恒 0」的退化实现，又留出跨配置/换 RTL 的余量。
#   为什么不再是 dual_issue_cnt / retire2_cnt：双发中间态的两个 `o_perf_*` 探针在
#     4 宽重构后**已不存在**（4 宽树里 0 命中），旧阈值 64 无从成立；同理
#     `ISSUE_W` / `MULTI_ISSUE_EN` 在 P2-4g 已无功能作用 ⇒ 「-DISSUE_W 反证归零」
#     这条负向判据也随之作废（详见 README「判据」一节）。
    .section .text
    .globl _start
_start:
    li      s0, 0x80002000
    li      t1, 64
    li      a0, 0
    li      a1, 0
    li      a2, 0
    li      a3, 0
LOOP1:
    addi    a0, a0, 1
    addi    a1, a1, 3
    addi    a2, a2, 5
    addi    a3, a3, 7
    xor     a4, a0, a1
    xor     a5, a2, a3
    add     a6, a4, a5
    addi    t1, t1, -1
    bnez    t1, LOOP1

    sd      a0, 0(s0)
    sd      a1, 8(s0)
    sd      a2, 16(s0)
    sd      a3, 24(s0)
    sd      a4, 32(s0)
    sd      a5, 40(s0)
    sd      a6, 48(s0)

    li      t2, 16
    li      t3, 0
LOOP2:
    addi    t3, t3, 1
    addi    t4, t3, 1
    addi    t5, t4, 1
    addi    t2, t2, -1
    bnez    t2, LOOP2
    sd      t3, 56(s0)
    sd      t5, 64(s0)

    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)
HANG:  j       HANG
    .equ CHECKSUM, 0x0000000000000000
