#=============================================================================
# m5_bus_mlp_cap.S —— 总线容量用例：L1I 取指 miss 与 D-miss 同时压总线
#
# 与 m5_bus_mlp 的分工：
#   m5_bus_mlp     —— 交付线：4 hart × 每核 1 笔 miss 的自然重叠峰值（win16 ≥ 3）
#   m5_bus_mlp_cap —— 容量线：给每个 hart 加**第二个 miss 源（I-fetch）**，看总线能同时
#                     挂几笔 refill（判据 win16 ≥ 4）
#
# 做法（方案①，plan/gc28_perf_plan.md §3.1.2）：
#   * 每个 hart 有自己的 256 B 代码副本（`cap0 + hart*256`），副本内 4 个块按 64 B（= I 行）对齐；
#   * 屏障放行后 `fence.i`（I-cache 全清）→ `jr` 进自己的副本 → 4 个块依次执行，
#     每块一条 `ld`（D-miss，目标行互不相同）紧跟 `jr` 到下一块（I-miss，目标块从未执行过）
#     ⇒ 同一时刻 I 与 D 两条 refill 在飞，4 hart 叠加 ⇒ 期望 win16 ≥ 4；
#   * 之后逐字校验（4 行 × 8 字/hart，命中，不再产生 refill）。
#
# 判据：
#   * `[busif][G1] MLP win16 max ≥ 4`（满配 8/8/4）+ `MLP max` 时刻表可核查；
#   * 数据全对（32 字/hart）+ 4 个 done 全 1 ⇒ tohost = 1；
#   * 负对照（`-GBUS_RD_OST=2 -GBUS_FILL_BUF=1 -GL2_OST=1`）win16 必须为 1。
#
# 存储器映射:
#   0x8000_0000 +0x0000..0x1FFF  4 × 2 KB 代码副本（每 hart 一份）
#   0x80002000 signature（NC）   0x8000_1100 arrive[]（NC）
#   0x8000_1180 done[]（NC）      0x8000_1188 release（NC）
#   0x80001000 tohost（NC）      0x8000_4000 图案表（cacheable，16 行 × 64 B）
#
# @spec-ref: plan/gc28_perf_plan.md §3.1.2（B1/B2 判据）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ ARRIVE,   0x80001100
    .equ DONE,     0x80001180
    .equ RELEASE,  0x800011A0
    .equ TOHOST,   0x80001000
    .equ DATA,     0x80004000
    .equ MSMPR,    0x7f3
    .equ BASEVAL,  0xA0000000

# 一个代码块：一条 D-miss 读 + 跳到下一块（最后一块跳回公共收尾）
.macro BLK off, dst, last=0
    .align 6
    ld      \dst, \off(s9)
.if \last
    j       after_blocks
.else
    addi    s10, s10, 64
    jr      s10
.endif
.endm



_start:
    csrr    s0, mhartid
    li      t0, 4
    bltu    s0, t0, 1f
    li      t0, 0xDEAD0000
    or      t0, t0, s0
    li      t1, TOHOST
    sd      t0, 0(t1)
9:  j       9b
1:
    csrrsi  zero, MSMPR, 1             # SMPEN
    li      t0, ARRIVE
    slli    t1, s0, 3
    add     t0, t0, t1
    sd      zero, 0(t0)
    li      t0, DONE
    add     t0, t0, t1
    sd      zero, 0(t0)

    # ---- 屏障：各自置 arrive → hart0 集合后写单个 RELEASE → 其余轮询它 ----
    li      t0, ARRIVE
    add     t0, t0, t1
    li      t2, 1
    sd      t2, 0(t0)
    bnez    s0, wait_release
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
    # hart0 用 arrive[0] 当 release 字（值 2）：复用已知可用的 NC 地址，
    # 不要另开新地址 —— 0x11A0 在 NC 窗口里没有从设备，读回恒 0，会死等。
    li      t0, ARRIVE
    li      t2, 2
    sd      t2, 0(t0)
    j       go
wait_release:
    li      t0, ARRIVE
    li      t2, 2
2:  ld      t1, 0(t0)
    bne     t1, t2, 2b

go:
    # ---- 本 hart 的 D 读基址（4 行 × 64 B / hart）与代码副本基址（2 KB / hart）----
    li      s9, DATA
    slli    t0, s0, 8
    add     s9, s9, t0                 # s9 = DATA + hart*256
    la      s10, cap0
    slli    t0, s0, 8
    add     s10, s10, t0               # s10 = cap0 + hart*256（4 块 × 64 B）

    jr      s10                        # 进入本 hart 的代码副本（块 0）

after_blocks:
    # ---- 校验：4 行 × 8 字 = 32 字 ----
    li      t3, BASEVAL
    slli    t4, s0, 20
    or      t3, t3, t4                 # t3 = 0xA0000000 | (hart<<20)
    mv      s3, s9
    li      s5, 4                      # 4 行
bline:
    mv      s4, t3
    li      s6, 8
bword:
    ld      t1, 0(s3)
    bne     t1, s4, fail
    addi    s3, s3, 8
    addi    s4, s4, 1
    addi    s6, s6, -1
    bnez    s6, bword
    li      t0, 0x10000
    add     t3, t3, t0                 # 下一行：+0x1_0000（与图案表 bank 编码一致）
    addi    s5, s5, -1
    bnez    s5, bline

    # ---- signature：每 hart 4 个字（块 0..3 的首字）----
    li      t5, SIG_BASE
    slli    t4, s0, 5
    add     t5, t5, t4
    sd      a0, 0(t5)
    sd      a1, 8(t5)
    sd      a2, 16(t5)
    sd      a3, 24(t5)

    # ---- done[hart] = 1 ----
    li      t0, DONE
    slli    t1, s0, 3
    add     t0, t0, t1
    li      t2, 1
    sd      t2, 0(t0)
    bnez    s0, spin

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
spin:
    j       spin

fail:
    li      t0, TOHOST
    slli    t1, s0, 8
    li      t2, 0xDEAD0000
    or      t1, t1, t2
    ori     t1, t1, 1
    sd      t1, 0(t0)
3:  j       3b

# ---- 4 份代码副本（每份 2 KB：4 块 × 512 B）----
    .align 8
cap0:
    BLK 0,   a0
    BLK 64,  a1
    BLK 128, a2
    BLK 192, a3, 1
cap1:
    BLK 0,   a0
    BLK 64,  a1
    BLK 128, a2
    BLK 192, a3, 1
cap2:
    BLK 0,   a0
    BLK 64,  a1
    BLK 128, a2
    BLK 192, a3, 1
cap3:
    BLK 0,   a0
    BLK 64,  a1
    BLK 128, a2
    BLK 192, a3, 1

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
    .quad 0xa0020000
    .quad 0xa0020001
    .quad 0xa0020002
    .quad 0xa0020003
    .quad 0xa0020004
    .quad 0xa0020005
    .quad 0xa0020006
    .quad 0xa0020007
    .quad 0xa0030000
    .quad 0xa0030001
    .quad 0xa0030002
    .quad 0xa0030003
    .quad 0xa0030004
    .quad 0xa0030005
    .quad 0xa0030006
    .quad 0xa0030007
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
    .quad 0xa0120000
    .quad 0xa0120001
    .quad 0xa0120002
    .quad 0xa0120003
    .quad 0xa0120004
    .quad 0xa0120005
    .quad 0xa0120006
    .quad 0xa0120007
    .quad 0xa0130000
    .quad 0xa0130001
    .quad 0xa0130002
    .quad 0xa0130003
    .quad 0xa0130004
    .quad 0xa0130005
    .quad 0xa0130006
    .quad 0xa0130007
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
    .quad 0xa0220000
    .quad 0xa0220001
    .quad 0xa0220002
    .quad 0xa0220003
    .quad 0xa0220004
    .quad 0xa0220005
    .quad 0xa0220006
    .quad 0xa0220007
    .quad 0xa0230000
    .quad 0xa0230001
    .quad 0xa0230002
    .quad 0xa0230003
    .quad 0xa0230004
    .quad 0xa0230005
    .quad 0xa0230006
    .quad 0xa0230007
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
    .quad 0xa0320000
    .quad 0xa0320001
    .quad 0xa0320002
    .quad 0xa0320003
    .quad 0xa0320004
    .quad 0xa0320005
    .quad 0xa0320006
    .quad 0xa0320007
    .quad 0xa0330000
    .quad 0xa0330001
    .quad 0xa0330002
    .quad 0xa0330003
    .quad 0xa0330004
    .quad 0xa0330005
    .quad 0xa0330006
    .quad 0xa0330007
