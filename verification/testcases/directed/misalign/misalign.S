# =============================================================================
# misalign.S — 跨 4 KiB 页的非对齐访存 + mxstatus.MM 门控（I-100a / I-100b）
#
# 口径（spec/ip/csr.md §3：MM = 非对齐访问使能，复位 1）
#   MM=1：普通整数 ld/sd/l*/s* 的非对齐访问由硬件完成；**跨 4 KiB 页**时
#         两段各在自己的页内完成（低半在页尾、高半在下一页页首）。
#         本用例覆盖 lh/lhu/lw/ld/sw/sd 的跨页组合（含 1+1、1+3、2+2、4+4、
#         1+7、2+6 等切分），并逐字节核对 store 不越界改写。
#   MM=0：任何非对齐普通 load/store 都必须 trap：
#         load  → cause 4，store → cause 6，mtval = 起始 VA，且**无部分写入**。
#         跨页与页内两种形态都要 trap（跨页不允许"顺带拆页"）。
#   AMO/LR/SC 不放宽，不在本用例范围（m2_amo / T14 已锁）。
#
# 数据布局（bare M 态，VA == PA）：
#   pg = 0x80008000（4 KiB 对齐，DRAM），两页共 8 KiB。
#     pg+0xFF8..0xFFF = 11 22 33 44 55 66 77 88
#     pg+0x1000..0x1007 = 11 00 FF EE DD CC BB AA
#   跨页访问的起点都在 0xFF8..0xFFF（页尾），终点落在下一页页首。
#
# 判据：全部检查通过 → tohost = 1；失败 → tohost = (1<<16) | ERR。
#   ERR 1  mxstatus.MM 位不可写/清零后读回非 0
#   ERR 2  MM=1 跨页 lh（符号扩展）值错
#   ERR 3  MM=1 跨页 lh（零扩展）值错
#   ERR 4  MM=1 跨页 lw（页内 4 B）值错
#   ERR 5  MM=1 跨页 lw（2+2）值错
#   ERR 6  MM=1 跨页 ld（2+6）值错
#   ERR 7  MM=1 跨页 ld（4+4）值错
#   ERR 8  MM=1 跨页 ld（2+6 且起点 0xFFE）值错
#   ERR 9  MM=1 跨页 ld（1+7，起点 0xFFF）值错
#   ERR 10 MM=1 跨页 sw（2+2）逐字节写错/越界
#   ERR 11 MM=1 跨页 sd（1+7，起点 0xFFF）逐字节写错/越界
#   ERR 12 MM=1 跨页 sd（4+4，起点 0xFFC）逐字节写错/越界
#   ERR 13 MM=0 跨页 ld 未按 cause 4 / mtval 报错
#   ERR 14 MM=0 跨页 lh 未按 cause 4 / mtval 报错
#   ERR 15 MM=0 跨页 sd 未按 cause 6 / mtval 报错（或发生了写入）
#   ERR 16 MM=0 跨页 sw 未按 cause 6 / mtval 报错（或发生了写入）
#   ERR 17 MM=0 页内 ld 未按 cause 4 / mtval 报错
#   ERR 18 MM=0 页内 sd 未按 cause 6 / mtval 报错（或发生了写入）
#   ERR 19 恢复 MM=1 后跨页 ld 仍 trap / 值错
#   ERR 20 MM=1 跨页 lh 正数（1+1，页首字节 0x11）值错
#   ERR 21 同页 lh 与跨页 lh（相同字节）结果不一致
#   ERR 22 lb/lbu 页边界两侧符号/零扩展错
#   ERR 23 MM=1 跨页 lw 正数（3+1）值错
#   ERR 24 MM=1 跨页 lwu（3+1）零扩展错
#   ERR 25 MM=1 跨页 lw 负数（1+3）符号扩展错
#
# 编译 / 运行：
#   bash verification/testcases/directed/misalign/build.sh
#   bash verification/testcases/directed/misalign/run.sh          # RTL + ISS 逐退休/逐 store 对拍
#
# @spec-ref spec/ip/csr.md（mxstatus.MM = 非对齐访问使能）
# @spec-ref spec/design/microarch/memory.md §11（非对齐 / 跨 4 KiB）
# @spec-ref spec/ip/exceptions.md §2.7（MM=0 的 cause 4/6 与 mtval）
# =============================================================================

    .equ TOHOST, 0x80001000
    .equ SIG,    0x80002000

# =============================================================================
# 宏
# =============================================================================
# 失败码：a1 = (1<<16) | ERR，跳到公共 fail
.macro FAIL code
    li      t0, (1 << 16) | \code
    mv      a1, t0
    j       fail
.endm

# 校验刚发生的 trap：s0 == 1、s1 == cause、s2 == a0（期望 VA）
.macro CHK_TRAP cause, code
    li      t0, 1
    bne     s0, t0, 30f
    li      t0, \cause
    bne     s1, t0, 30f
    beq     s2, a0, 31f
30: FAIL    \code
31:
.endm


    .section .text.init
    .globl _start
_start:
    la      t0, trap
    csrw    mtvec, t0
    li      s0, 0                   # trap 次数
    li      s1, 0                   # 最近一次 mcause
    li      s2, 0                   # 最近一次 mtval
    li      s3, 0                   # 最近一次 mepc

    li      s4, 0x80008000          # pg：4 KiB 对齐的 DRAM 数据区
    li      t0, 0x1000
    add     s5, s4, t0              # s5 = pg + 0x1000（下一页页首，恒 4 KiB 对齐）

    # ---- 预置：页尾 8 B 与下一页页首 8 B --------------------------------
    li      t0, 0x8877665544332211
    sd      t0, -8(s5)              # pg+0xFF8
    li      t0, 0xAABBCCDDEEFF0011
    sd      t0, 0(s5)               # pg+0x1000

    # ---- MM 位可写性 ------------------------------------------------------
    li      t0, 0x8000
    csrs    mxstatus, t0            # 确保 MM=1（复位值即 1，这里显式置位）

    # =====================================================================
    # MM=1：跨 4 KiB 的 load（切分：1+1 / 1+3 / 2+2 / 2+6 / 4+4 / 1+7）
    # =====================================================================
    li      s0, 0

    # lh @pg+0xFFE：字节 77 88 → 0x8877（符号扩展）
    addi    a0, s5, -2
    lh      a1, 0(a0)
    li      t0, 0xFFFFFFFFFFFF8877
    beq     a1, t0, 3f
    FAIL    2
3:
    # lhu @pg+0xFFE：0x8877
    lhu     a1, 0(a0)
    li      t0, 0x8877
    beq     a1, t0, 4f
    FAIL    3
4:
    # lh @pg+0xFFF（1+1）：88 11 → 0x1188（正数；页首字节 0x11）
    addi    a0, s5, -1
    lh      a1, 0(a0)
    li      t0, 0x1188
    beq     a1, t0, 40f
    FAIL    20
40:
    # 同页对照：把相同的 88 11 写到页内，lh 结果必须与跨页逐位一致
    li      t0, 0x1188
    sh      t0, 0x200(s4)
    lh      a2, 0x200(s4)
    beq     a2, a1, 42f
41: FAIL    21
42:
    # lb/lbu 页边界两侧：0xFFF=0x88（负），0x1000=0x11（正）
    lb      a1, -1(s5)
    li      t0, 0xFFFFFFFFFFFFFF88
    beq     a1, t0, 43f
    FAIL    22
43:
    lb      a1, 0(s5)
    li      t0, 0x11
    beq     a1, t0, 44f
    FAIL    22
44:
    lbu     a1, -1(s5)
    li      t0, 0x88
    beq     a1, t0, 45f
    FAIL    22
45:
    # lw @pg+0xFFD（3+1）：66 77 88 11 → 0x11887766（正）
    addi    a0, s5, -3
    lw      a1, 0(a0)
    li      t0, 0x11887766
    beq     a1, t0, 46f
    FAIL    23
46:
    # lwu @pg+0xFFD：0x11887766（零扩展）
    lwu     a1, 0(a0)
    li      t0, 0x11887766
    beq     a1, t0, 47f
    FAIL    24
47:
    # lw @pg+0xFFF（1+3）：88 11 00 FF → 0xFF001188（负，符号扩展）
    addi    a0, s5, -1
    lw      a1, 0(a0)
    li      t0, 0xFFFFFFFFFF001188
    beq     a1, t0, 48f
    FAIL    25
48:
    # lw @pg+0xFFC：55 66 77 88 → 0xFFFF_FFFF_8877_6655（lw 符号扩展）
    addi    a0, s5, -4
    lw      a1, 0(a0)
    li      t0, 0xFFFFFFFF88776655
    beq     a1, t0, 5f
    FAIL    4
5:
    # lw @pg+0xFFE：2+2 → 77 88 11 00 → 0x00118877
    addi    a0, s5, -2
    lw      a1, 0(a0)
    li      t0, 0x00118877
    beq     a1, t0, 6f
    FAIL    5
6:
    # ld @pg+0xFFA：2+6 → 33 44 55 66 77 88 11 00
    addi    a0, s5, -6
    ld      a1, 0(a0)
    li      t0, 0x0011887766554433
    beq     a1, t0, 7f
    FAIL    6
7:
    # ld @pg+0xFFC：4+4 → 55 66 77 88 11 00 FF EE
    addi    a0, s5, -4
    ld      a1, 0(a0)
    li      t0, 0xEEFF001188776655
    beq     a1, t0, 8f
    FAIL    7
8:
    # ld @pg+0xFFE：2+6 → 77 88 11 00 FF EE DD CC
    addi    a0, s5, -2
    ld      a1, 0(a0)
    li      t0, 0xCCDDEEFF00118877
    beq     a1, t0, 9f
    FAIL    8
9:
    # ld @pg+0xFFF：1+7 → 88 11 00 FF EE DD CC BB
    addi    a0, s5, -1
    ld      a1, 0(a0)
    li      t0, 0xBBCCDDEEFF001188
    beq     a1, t0, 10f
    FAIL    9
10:

    # =====================================================================
    # MM=1：跨 4 KiB 的 store（2+2 / 1+7 / 4+4），逐字节核对
    # =====================================================================
    # sw 0xDEADBEEF @pg+0xFFE：FE=EF FF=BE 1000=AD 1001=DE
    addi    a0, s5, -2
    li      a1, 0xDEADBEEF
    sw      a1, 0(a0)
    lbu     a2, -2(s5)
    li      t0, 0xEF
    bne     a2, t0, 11f
    lbu     a2, -1(s5)
    li      t0, 0xBE
    bne     a2, t0, 11f
    lbu     a2, 0(s5)
    li      t0, 0xAD
    bne     a2, t0, 11f
    lbu     a2, 1(s5)
    li      t0, 0xDE
    bne     a2, t0, 11f
    j       12f
11: FAIL    10
12:

    # sd 0x1122334455667788 @pg+0xFFF：1+7
    #   FF=88 1000=77 1001=66 1002=55 1003=44 1004=33 1005=22 1006=11
    addi    a0, s5, -1
    li      a1, 0x1122334455667788
    sd      a1, 0(a0)
    li      t0, 0x88
    lbu     a2, -1(s5)
    bne     a2, t0, 13f
    li      t0, 0x77
    lbu     a2, 0(s5)
    bne     a2, t0, 13f
    li      t0, 0x66
    lbu     a2, 1(s5)
    bne     a2, t0, 13f
    li      t0, 0x55
    lbu     a2, 2(s5)
    bne     a2, t0, 13f
    li      t0, 0x44
    lbu     a2, 3(s5)
    bne     a2, t0, 13f
    li      t0, 0x33
    lbu     a2, 4(s5)
    bne     a2, t0, 13f
    li      t0, 0x22
    lbu     a2, 5(s5)
    bne     a2, t0, 13f
    li      t0, 0x11
    lbu     a2, 6(s5)
    bne     a2, t0, 13f
    lbu     a2, 7(s5)              # 越界字节必须保持原值 0xAA
    li      t0, 0xAA
    bne     a2, t0, 13f
    j       14f
13: FAIL    11
14:

    # sd 0xA1B2C3D4E5F60718 @pg+0xFFC：4+4
    #   FC=18 FD=07 FE=F6 FF=E5 1000=D4 1001=C3 1002=B2 1003=A1
    addi    a0, s5, -4
    li      a1, 0xA1B2C3D4E5F60718
    sd      a1, 0(a0)
    li      t0, 0x18
    lbu     a2, -4(s5)
    bne     a2, t0, 15f
    li      t0, 0x07
    lbu     a2, -3(s5)
    bne     a2, t0, 15f
    li      t0, 0xF6
    lbu     a2, -2(s5)
    bne     a2, t0, 15f
    li      t0, 0xE5
    lbu     a2, -1(s5)
    bne     a2, t0, 15f
    li      t0, 0xD4
    lbu     a2, 0(s5)
    bne     a2, t0, 15f
    li      t0, 0xC3
    lbu     a2, 1(s5)
    bne     a2, t0, 15f
    li      t0, 0xB2
    lbu     a2, 2(s5)
    bne     a2, t0, 15f
    li      t0, 0xA1
    lbu     a2, 3(s5)
    bne     a2, t0, 15f
    lbu     a2, 4(s5)              # 越界字节必须保持 0x33（上一笔 sd 写的）
    li      t0, 0x33
    bne     a2, t0, 15f
    j       16f
15: FAIL    12
16:

    # 存下当前状态，供 MM=0 的"无部分写入"检查
    ld      a2, -8(s5)             # pg+0xFF8
    ld      a3, 0(s5)              # pg+0x1000
    ld      a6, 0(s4)              # pg+0（页内 store 无部分写入检查）

    # =====================================================================
    # MM=0：页内与跨页的非对齐 ld/lh/sd/sw 都必须 trap（cause 4/6）
    # =====================================================================
    li      t0, 0x8000
    csrc    mxstatus, t0            # MM=0

    # (a) 跨页 ld @pg+0xFFE → cause 4
    addi    a0, s5, -2
    li      s0, 0
    ld      a1, 0(a0)
    CHK_TRAP 4, 13

    # (b) 跨页 lh @pg+0xFFF → cause 4
    addi    a0, s5, -1
    li      s0, 0
    lh      a1, 0(a0)
    CHK_TRAP 4, 14

    # (c) 跨页 sd @pg+0xFFF → cause 6，且页尾/页首两字都不得变
    addi    a0, s5, -1
    li      s0, 0
    li      a1, 0xDEADBEEFCAFEF00D
    sd      a1, 0(a0)
    CHK_TRAP 6, 15
    ld      a4, -8(s5)
    bne     a4, a2, 18f
    ld      a4, 0(s5)
    bne     a4, a3, 18f
    j       19f
18: FAIL    15
19:

    # (d) 跨页 sw @pg+0xFFE → cause 6，且两字都不得变
    addi    a0, s5, -2
    li      s0, 0
    li      a1, 0x0BADF00D
    sw      a1, 0(a0)
    CHK_TRAP 6, 16
    ld      a4, -8(s5)
    bne     a4, a2, 20f
    ld      a4, 0(s5)
    bne     a4, a3, 20f
    j       21f
20: FAIL    16
21:

    # (e) 页内 ld @pg+4 → cause 4
    addi    a0, s4, 4
    li      s0, 0
    ld      a1, 0(a0)
    CHK_TRAP 4, 17

    # (f) 页内 sd @pg+4 → cause 6，且 [pg+0] 不得变
    addi    a0, s4, 4
    li      s0, 0
    li      a1, 0x0102030405060708
    sd      a1, 0(a0)
    CHK_TRAP 6, 18
    ld      a4, 0(s4)
    bne     a4, a6, 22f
    j       23f
22: FAIL    18
23:

    # =====================================================================
    # 恢复 MM=1：跨页 ld 必须重新正常完成（无 trap，值正确）
    # =====================================================================
    li      t0, 0x8000
    csrs    mxstatus, t0            # 恢复 MM=1
    addi    a0, s5, -2
    li      s0, 0
    ld      a1, 0(a0)
    bnez    s0, 25f
    li      t0, 0x2233A1B2C3D4E5F6  # 经上面三笔跨页 store 后的 pg+0xFFE
    beq     a1, t0, 26f
25: FAIL    19
26:
    li      t0, 0                   # 尾部无 trap
    bne     s0, t0, 27f
    j       pass
27: FAIL    19

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# =============================================================================
# 失败：tohost = (1<<16) | ERR，然后自环（TB 以 tohost 判 FAIL）
# =============================================================================
fail:
    li      t0, TOHOST
    sd      a1, 0(t0)
1:  j       1b

# =============================================================================
# trap handler：记录 mcause/mepc/mtval，跳过故障指令（norvc ⇒ 4 B）
# =============================================================================
    .p2align 2
trap:
    csrr    t3, mcause
    csrr    t4, mepc
    csrr    t5, mtval
    mv      s1, t3
    mv      s3, t4
    mv      s2, t5
    addi    s0, s0, 1
    addi    t4, t4, 4
    csrw    mepc, t4
    mret
