#=============================================================================
# m5_bus_mlp.S —— 8 路并发总线（G1）定向用例：多 outstanding refill
#
# 被测点（plan/gc28_perf_plan.md §G1、spec/design/mas_backend.md §7.3）：
#   * `openpif_busif` 的 8 个读 tag（7 refill + 1 NC 保留）真的能同时在飞；
#   * `openpif_axi8_ram_bridge` 的 AR 队列收下多笔读、R 可以按 ID 乱序返回；
#   * `openpif_l2` 每 bank 事务项数组（`L2_OST`）+ 按 `fill_rtag` 组合分发，
#     **乱序回填的数据落到正确的行**（数据错一行即失败）。
#
# 用例结构（4 hart，每 hart 2 笔）：
#   1. 图案表在镜像里 `.data`（0x8000_4000 起，cacheable+shareable），
#      复位后 cache 全空 ⇒ 每行第一次读必然是 refill，数据来自 RAM；
#   2. 4 个 hart 用 NC 屏障（`ARRIVE`，0x8000_1100）对齐到同一拍附近；
#   3. 每 hart 对 **PA[6]=0 / PA[6]=1** 两行各发一笔 `ld` ⇒ 2 个 L1D bank
#      引擎 + 2 个 L2 bank 同时在飞；4 hart ⇒ 最多 8 笔同时在飞；
#   4. 逐字校验两行共 16 个 8 B 字：正确值 = 0xA0000000|(hart<<20)|(bank<<16)|k
#      ⇒ 任何一笔回填数据串到别的行/别的 hart 都会被抓住。
#
# 判据：
#   * 程序内自检：16 个字全对 + 4 个 done 全 1 ⇒ tohost = 1（否则 0xDEAD00xx）；
#   * 日志探针（`ifndef SYNTHESIS`，只在仿真里存在）：
#       `[busif][G1] MLP max = N (refill tags in flight)`
#     满配判据 N ≥ 4 必过；`BIU_FILL_BUF=8`（默认）时 N 应到 7（7 个 refill tag）；
#     `-GBUS_FILL_BUF=1`（单 outstanding 对照）时 N == 1，数据仍全对。
#
# 存储器映射:
#   0x8000_0000 程序/镜像          0x80002000 signature（32 × 32 bit）
#   0x8000_1100 arrive[hart]（NC）  0x8000_1180 done[hart]（NC）
#   0x80001000 tohost（NC）        0x8000_4000 图案表（cacheable+shareable）
#
# @spec-ref: spec/design/mas_backend.md §7.3（读 tag / 行缓冲 / I-BIU-NC-SERIAL）
# @spec-ref: spec/design/mas_l2.md（fill tag/rtag 与 I-L2-RSP-ORDER）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ ARRIVE,   0x80001100
    .equ DONE,     0x80001180
    .equ TOHOST,   0x80001000
    .equ DATA,     0x80004000
    .equ MSMPR,    0x7f3
    .equ BASEVAL,  0xA0000000

_start:
    csrr    s0, mhartid                # s0 = hart id
    li      t0, 4
    bltu    s0, t0, 1f
    li      t0, 0xDEAD0000
    or      t0, t0, s0
    li      t1, TOHOST
    sd      t0, 0(t1)
9:  j       9b
1:
    csrrsi  zero, MSMPR, 1             # SMPEN：参与硬件一致性

    # ---- 屏障前：清自己的 arrive/done ----
    li      t0, ARRIVE
    slli    t1, s0, 3
    add     t0, t0, t1
    sd      zero, 0(t0)
    li      t0, DONE
    slli    t1, s0, 3
    add     t0, t0, t1
    sd      zero, 0(t0)

    # ---- 屏障 1：4 个 hart 到齐（NC 轮询；强序，程序序可见）----
    li      t0, ARRIVE
    slli    t1, s0, 3
    add     t0, t0, t1
    li      t2, 1
    sd      t2, 0(t0)
wait_arrive:
    li      t0, ARRIVE
    ld      t1, 0(t0)
    ld      t2, 8(t0)
    ld      t3, 16(t0)
    ld      t4, 24(t0)
    and     t1, t1, t2
    and     t3, t3, t4
    and     t1, t1, t3
    beqz    t1, wait_arrive

    # ---- 被测点：两笔 cacheable miss（PA[6]=0 / PA[6]=1 ⇒ 不同 bank）----
    li      t6, DATA
    slli    t5, s0, 7                  # +128*hart ⇒ 每组 2 行各占一个 set
    add     t6, t6, t5
    ld      a0, 0(t6)                  # bank 0：触发 refill
    ld      a1, 64(t6)                 # bank 1：同时触发另一笔 refill

    # ---- 自检：两行 16 个字逐个比对 ----
    li      t3, BASEVAL
    slli    t4, s0, 20
    or      t3, t3, t4                 # t3 = 0xA0000000|(hart<<20)
    slli    t4, s0, 1                  # signature 槽：2*hart / 2*hart+1
    slli    t4, t4, 3
    li      t5, SIG_BASE
    add     t5, t5, t4
    sd      a0, 0(t5)
    sd      a1, 8(t5)

    # bank 0（PA[6]=0）：期望 = t3 + k
    mv      s3, t6
    mv      s4, t3
    li      s5, 8
b0chk:
    ld      t1, 0(s3)
    bne     t1, s4, fail
    addi    s3, s3, 8
    addi    s4, s4, 1
    addi    s5, s5, -1
    bnez    s5, b0chk

    # bank 1（PA[6]=1）：期望 = t3 | (1<<16) + k
    addi    s3, t6, 64
    li      t4, 0x10000
    or      s4, t3, t4
    li      s5, 8
b1chk:
    ld      t1, 0(s3)
    bne     t1, s4, fail
    addi    s3, s3, 8
    addi    s4, s4, 1
    addi    s5, s5, -1
    bnez    s5, b1chk

    # ---- done[hart] = 1（NC）----
    li      t0, DONE
    slli    t1, s0, 3
    add     t0, t0, t1
    li      t2, 1
    sd      t2, 0(t0)

    bnez    s0, spin

    # ---- hart0：等 4 个 done ----
    li      t0, DONE
wait_all:
    ld      t1, 0(t0)
    ld      t2, 8(t0)
    ld      t3, 16(t0)
    ld      t4, 24(t0)
    and     t1, t1, t2
    and     t3, t3, t4
    and     t1, t1, t3
    beqz    t1, wait_all

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
5:  j       5b

# ---- 失败：tohost = 0xDEAD0000 | (hart<<8) | 1，signature 里留痕 ----
fail:
    li      t0, TOHOST
    li      t2, 0xDEAD0000
    slli    t3, s0, 8
    or      t2, t2, t3
    ori     t2, t2, 1
    sd      t2, 0(t0)
7:  j       7b

spin:
6:  j       6b

#-----------------------------------------------------------------------------
# 图案表：line(hart, bank) 位于 0x8000_4000 + 128*hart + 64*bank，每行 8 个 8 B 字
#   值 = 0xA0000000 | (hart<<20) | (bank<<16) | k
#   **MUST** 放在 cacheable 窗口（≥ 0x8000_3000，TEST_OBS 之外），且程序在读之前
#   绝不触碰 ⇒ 首次读必然是 refill，数据来自 RAM 镜像。
#-----------------------------------------------------------------------------
    .section .data
    .align 6
patterns:
    .quad 0xa0000000
    .quad 0xa0000001
    .quad 0xa0000002
    .quad 0xa0000003
    .quad 0xa0000004
    .quad 0xa0000005
    .quad 0xa0000006
    .quad 0xa0000007
    .quad 0xa0010000
    .quad 0xa0010001
    .quad 0xa0010002
    .quad 0xa0010003
    .quad 0xa0010004
    .quad 0xa0010005
    .quad 0xa0010006
    .quad 0xa0010007
    .quad 0xa0100000
    .quad 0xa0100001
    .quad 0xa0100002
    .quad 0xa0100003
    .quad 0xa0100004
    .quad 0xa0100005
    .quad 0xa0100006
    .quad 0xa0100007
    .quad 0xa0110000
    .quad 0xa0110001
    .quad 0xa0110002
    .quad 0xa0110003
    .quad 0xa0110004
    .quad 0xa0110005
    .quad 0xa0110006
    .quad 0xa0110007
    .quad 0xa0200000
    .quad 0xa0200001
    .quad 0xa0200002
    .quad 0xa0200003
    .quad 0xa0200004
    .quad 0xa0200005
    .quad 0xa0200006
    .quad 0xa0200007
    .quad 0xa0210000
    .quad 0xa0210001
    .quad 0xa0210002
    .quad 0xa0210003
    .quad 0xa0210004
    .quad 0xa0210005
    .quad 0xa0210006
    .quad 0xa0210007
    .quad 0xa0300000
    .quad 0xa0300001
    .quad 0xa0300002
    .quad 0xa0300003
    .quad 0xa0300004
    .quad 0xa0300005
    .quad 0xa0300006
    .quad 0xa0300007
    .quad 0xa0310000
    .quad 0xa0310001
    .quad 0xa0310002
    .quad 0xa0310003
    .quad 0xa0310004
    .quad 0xa0310005
    .quad 0xa0310006
    .quad 0xa0310007
