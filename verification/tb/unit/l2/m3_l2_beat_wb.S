#=============================================================================
# m3_l2_beat_wb.S —— L1D 脏行 victim 写回的 16 B beat 落地位置（I-83）
#
# 目的（独立于 fence.i 的回归门禁）：
#   L1D 的写回通道每拍送 **一个 16 B beat**（128 bit 数据 + 16 B 掩码，地址是
#   本拍 16 B 的字节地址）。L2 的 cacheable 写端口按 **32 B 半区** 组织：
#   `c_addr[5]` 选半区，`l2_merge_line/l2_merge_strb` 的位号是「半区内的字节号」。
#   因此 16 B beat 的数据与掩码都必须按 `addr[4]` 放到半区的高/低 16 B。
#
#   旧实现（core_top 对 wb 通道恒给 `wstrb=0x0000FFFF`、数据恒放低 128 bit）只用了
#   `addr[5]`：0x..10 / 0x..30 两个 beat 会落到 0x..00 / 0x..20 上，把同一条脏行
#   里已经写进去的前两个 16 B 覆盖掉。**所有脏行 victim 写回**（不只是 fence.i 的
#   clean）都会把 L2 的副本写坏；以前没有用例从 L2 重新取这条线，所以看不出来
#   （m3_fencei_selfmod / m3_fencei_patch_next 在 L1I 能失效之后才偶然暴露）。
#
# 判别结构（不依赖 fence/fence.i/CMO）：
#   ① 往一行 64 B 写 4 个互不相同的 16 B 图案（8 条 sd）；
#   ② 用同一 L1D set 的 9 条线（stride = 8 KB = 2^13，PA[12:6] 不变，8-way）
#      把这些行连同目标行一起挤出 L1D ⇒ 目标脏行走**普通 victim 写回**进 L2；
#   ③ 稍等（让写回排空）后重新读回目标行 —— L1D 已无该行，必然从 L2 取；
#      逐 8 B 与写前比对。
#
# 判据：SIG[0]（失败位图，0 = 全过）；失败时 tohost = 0xC0DE0000|mask。
#   bit i（i=0..7）：第 i 个 8 B 字读回值 != 写入值。
#   旧实现下必然全红（byte 0..15 变成 chunk1、32..47 变成 chunk3、16..31/48..63
#   保持 L2 旧内容），因此本用例对 I-83 有判别力。
#
# @spec-ref spec/design/microarch/l2_bus.md §L1D→L2 写通道（16 B beat 定位）
# @spec-ref spec/design/microarch/memory.md §（脏行写回契约）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ WB_BASE,  0x80100000       # cacheable DRAM 里的 64 B 目标行
    .equ WB_STRIDE, 0x2000          # 8 KB：PA[12:6] 不变 ⇒ 同一 L1D set

    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 9f
    li    x15, (1 << \idx)
    or    x20, x20, x15
9:
    .endm

#=============================================================================
    .section .text
    .globl _start
_start:
    la      x6, trap_vec
    csrw    mtvec, x6               # trap 不许掉到 0
    li      x20, 0                  # 失败位图
    li      x21, WB_BASE

    # 先把目标行读进 L1D（clean fill），再写 → 保证写是「命中且置脏」，
    # 不依赖 store-miss 的分配路径。
    ld      x9, 0(x21)

    # ---- ① 写满一行 64 B：4 个 16 B chunk 各不相同 -----------------------
    li      x5, 0x1111111111111111
    sd      x5, 0(x21)
    li      x5, 0x2222222222222222
    sd      x5, 8(x21)
    li      x5, 0x3333333333333333
    sd      x5, 16(x21)
    li      x5, 0x4444444444444444
    sd      x5, 24(x21)
    li      x5, 0x5555555555555555
    sd      x5, 32(x21)
    li      x5, 0x6666666666666666
    sd      x5, 40(x21)
    li      x5, 0x7777777777777777
    sd      x5, 48(x21)
    li      x5, 0x8888888888888888
    sd      x5, 56(x21)

    # 自读一遍（此时 L1D 命中）：确认写入本身没问题
    ld      x9, 0(x21)
    li      x10, 0x1111111111111111
    CHKR    x9, x10, 0
    ld      x9, 56(x21)
    li      x10, 0x8888888888888888
    CHKR    x9, x10, 1

    # ---- ② 同一 set 的 9 条线（8-way）⇒ 目标行被 victim 挤出 ---------------
    li      x6, 0
    li      x7, 40
1:
    addi    x6, x6, 1
    slli    x8, x6, 13              # i * 8192
    add     x8, x21, x8
    ld      x9, 0(x8)               # 分配该 set 的一条新行
    bne     x6, x7, 1b

    # 让写回/填充排空（纯 ALU 延时）
    li      x6, 0
    li      x7, 200
2:
    addi    x6, x6, 1
    add     x9, x6, x7
    bne     x6, x7, 2b

    # ---- ③ 从 L2 读回并逐 8 B 比对 ---------------------------------------
    ld      x9, 0(x21)
    li      x10, 0x1111111111111111
    CHKR    x9, x10, 2
    ld      x9, 8(x21)
    li      x10, 0x2222222222222222
    CHKR    x9, x10, 3
    ld      x9, 16(x21)
    li      x10, 0x3333333333333333
    CHKR    x9, x10, 4
    ld      x9, 24(x21)
    li      x10, 0x4444444444444444
    CHKR    x9, x10, 5
    ld      x9, 32(x21)
    li      x10, 0x5555555555555555
    CHKR    x9, x10, 6
    ld      x9, 40(x21)
    li      x10, 0x6666666666666666
    CHKR    x9, x10, 7
    ld      x9, 48(x21)
    li      x10, 0x7777777777777777
    CHKR    x9, x10, 8
    ld      x9, 56(x21)
    li      x10, 0x8888888888888888
    CHKR    x9, x10, 9

    # ---- 汇总 ------------------------------------------------------------
    li      x7, SIG_BASE
    sd      x20, 0(x7)              # SIG[0] = 失败位图（期望 0）
    bnez    x20, fail
pass:
    li      x6, TOHOST
    li      x7, 1
    sd      x7, 0(x6)
7:  j       7b

fail:
    li      x6, TOHOST
    li      x7, 0xC0DE0000
    or      x7, x7, x20
    sd      x7, 0(x6)
6:  j       6b

# ---------------------------------------------------------------------------
# 非预期 trap：写 tohost 报因（有限拍内干净 FAIL）
# ---------------------------------------------------------------------------
    .balign 4
trap_vec:
    csrr    x14, mcause
    csrr    x15, mepc
    li      x7, SIG_BASE
    sd      x14, 8(x7)              # SIG[1] = mcause
    sd      x15, 16(x7)             # SIG[2] = mepc
    li      x6, TOHOST
    li      x7, 0xC0DE0000
    or      x7, x7, x14
    sd      x7, 0(x6)
2:  j       2b
