# =============================================================================
# m1_load_ext.S —— 各宽度 load 的**符号扩展 vs 零扩展**定向用例
#
# 目的：既有用例（m3_cov / m3_core_cov）只用 bit31=0 的图案（0x55667788）
#   覆盖 lb/lh/lw/lbu/lhu/lwu，无法区分「符号扩展」与「零扩展」——若 RTL 把
#   lwu 实现成符号扩展（或在 lw 上漏掉符号扩展），那些用例仍然 PASS。
#   本用例用「每个被读字段的符号位都是 1」的图案把六条 load 逐条钉死。
#
# 背景：boot oops 现场落在 `serial8250_early_out` 的 `jr a5`（跳表间接跳），
#   故障目标 = 表基 − 0x20，候选成因之一即「lwu 被实现成符号扩展」。
#
# 测试数据：sd 值 0x8000_8000_8000_8000，小端字节序列
#   00 80 00 80 00 80 00 80（偏移 0..7）
#
#   ！偏移说明：本用例的六条期望值要在「字面量 0x8000800080008000」下同时成立，
#   必须让 lb/lbu 取偏移 1（小端下 byte[0] 是 0x00，只有 byte[1] 是 0x80）：
#     lb  1 ⇒ 0xFFFF_FFFF_FFFF_FF80   (byte[1] = 0x80，bit7  = 1 → 符号扩展)
#     lbu 1 ⇒ 0x0000_0000_0000_0080   (零扩展)
#     lh  0 ⇒ 0xFFFF_FFFF_FFFF_8000   (half[0] = 0x8000，bit15 = 1 → 符号扩展)
#     lhu 0 ⇒ 0x0000_0000_0000_8000   (零扩展)
#     lw  0 ⇒ 0xFFFF_FFFF_8000_8000   (word[0] = 0x8000_8000，bit31 = 1 → 符号扩展)
#     lwu 0 ⇒ 0x0000_0000_8000_8000   (零扩展；**本轮重点**)
#   lb/lbu 在偏移 1 对字节粒度访问完全合法（无对齐约束），且保住了「符号位 = 1」
#   这一判据。若换成 0x0080_0080_0080_0080（字节序列 80 00 80 00 …）让 lb 落在
#   偏移 0，则 lh/lhu/lw/lwu 读到的字段 bit15/bit31 全为 0，反而测不出扩展差异。
#
# 注：lbu/lhu 在 RV64 上不会出错（RTL 里是 {56'b0, rdata[7:0]} / {48'b0,
#   rdata[15:0]}）；真正的判据在别处：lwu 若误用 lw 的符号扩展路径，会给出
#   0xFFFF_FFFF_8000_8000（= lw 的结果），本用例第 6 个字与第 5 个字相同即暴露。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000 程序/数据 RAM（1 MiB）
#   0x8000_0800 测试图案
#   0x80002000 signature（6 个字 × 8 B = 48 B，其余按默认 128 B 补 0）
#   0x80001000 tohost
#
# 退出协议：
#   6 条结果逐条与规范值比较，全部相等 → tohost = 1（PASS）；
#   任一不等 → tohost = (1<<16)|n（n = 失败序号 1..6，见 ERR_*）。
#
# golden：expected.txt 里的值按 **RISC-V 规范**手算（不由 RTL 输出固化）；
#   与仿真结果不符即为 RTL 缺陷，不得改 expected 迁就。
#
# @spec-ref RISC-V Unprivileged ISA §2.6（load 扩展语义）
# @spec-ref spec/design/mas_memory.md（LSU 各宽度扩展路径）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ DATA_PA,   0x80000800

    .equ ERR_LB,    1
    .equ ERR_LBU,   2
    .equ ERR_LH,    3
    .equ ERR_LHU,   4
    .equ ERR_LW,    5
    .equ ERR_LWU,   6

_start:
    li      tp, SIG_BASE
    li      s0, DATA_PA

    # ---- 测试图案：小端字节序列 00 80 00 80 00 80 00 80 ----
    li      t0, 0x8000800080008000
    sd      t0, 0(s0)

    # ---- 六条 load（被读字段的符号位全为 1）----
    lb      a0, 1(s0)                 # byte[1] = 0x80
    lbu     a1, 1(s0)
    lh      a2, 0(s0)                 # half[0] = 0x8000
    lhu     a3, 0(s0)
    lw      a4, 0(s0)                 # word[0] = 0x8000_8000
    lwu     a5, 0(s0)                 # word[0] = 0x8000_8000（零扩展）

    # ---- 结果 → signature（每字 8 B，顺序 = 上表）----
    sd      a0,  0(tp)                # w0 = lb
    sd      a1,  8(tp)                # w1 = lbu
    sd      a2, 16(tp)                # w2 = lh
    sd      a3, 24(tp)                # w3 = lhu
    sd      a4, 32(tp)                # w4 = lw
    sd      a5, 40(tp)                # w5 = lwu

    # ---- 逐条自检（失败序号 = signature 下标 + 1）----
    li      t1, 0xffffffffffffff80
    bne     a0, t1, err_lb
    li      t1, 0x80
    bne     a1, t1, err_lbu
    li      t1, 0xffffffffffff8000
    bne     a2, t1, err_lh
    li      t1, 0x8000
    bne     a3, t1, err_lhu
    li      t1, 0xffffffff80008000
    bne     a4, t1, err_lw
    li      t1, 0x80008000
    bne     a5, t1, err_lwu

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
9:  j       9b

err_lb:                 li  a0, ERR_LB
    j   err_exit
err_lbu:                li  a0, ERR_LBU
    j   err_exit
err_lh:                 li  a0, ERR_LH
    j   err_exit
err_lhu:                li  a0, ERR_LHU
    j   err_exit
err_lw:                 li  a0, ERR_LW
    j   err_exit
err_lwu:                li  a0, ERR_LWU
    j   err_exit
err_exit:
    li      t0, TOHOST
    li      t1, 0x10000
    or      t1, t1, a0                # tohost = (1<<16)|n
    sd      t1, 0(t0)
8:  j       8b
