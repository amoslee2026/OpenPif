#=============================================================================
# m5_cmo_mp_conc.S —— 4 核**并发**整表 CMO（簇级 CMO 授权的定向用例）
#
# 背景（用户报的硬件缺陷，2026-11-13）：
#   4 个 hart 同时执行整表 CMO（`dcache.ciall`）时，各自经 CIU 向其它核广播失效
#   并等全部 ack；`openpif_l2` 又要求 flush 类请求「另一 bank 空闲」才受理 ⇒
#   多个核同时压 flush 会互相等（hart 卡在 `CMO_DRAIN`、`flush_hold=1` 永久，
#   别的核 load `mem_busy=1` 永不返回）。
#   修复：cluster 侧加**簇级 CMO 授权**（`openpif_cluster` 的 `g_coh_shared`，
#   任一时刻只有一路整表 CMO 进 L2，其余挡在闸门外）。见 `mas_cluster.md §4.6`。
#
# 本用例就是那个复现件：**不使用任何令牌**，4 个 hart 同时开跑，
#   每个 hart 连做 NROUND 次 `dcache.ciall`（+ 每次之间写一份自己的
#   数据区并 clean，保证 CMO 有真实脏数据要处理），
#   然后写 done[hart]=1；hart0 等 4 个 done 后写 tohost。
#
# 判据（程序内自检）：
#   * 4 个 hart 都走完 NROUND 次 CMO（done 全 1）⇒ tohost = 1；
#   * 任一 hart 卡住 ⇒ 花完 max-cycles 超时（判 FAIL，不会「假 PASS」）。
#
# 存储器映射:
#   0x8000_0000 程序        0x80002000 signature（32 × 32 bit）
#   0x8000_1180 done[hart]（NC）   0x80001000 tohost
#   0x8000_4000 + 256*hart  每 hart 的私有脏数据区（**cacheable + shareable**）
#
# @spec-ref: spec/design/mas_cluster.md §4.6（整表 CMO 的簇级互斥）
# @spec-ref: spec/design/mas_l2.md §10.1.4
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ DONE,     0x80001180
    .equ TOHOST,   0x80001000
    .equ DATA,     0x80004000
    .equ MSMPR,    0x7f3
    .equ MXSTATUS, 0x7c0
    .equ NROUND,   8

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
    # mxstatus.CUSTISAEE（CMO 门控；bit 号按 csr.md，本用例只置位不读回）
    li      t0, 1
    slli    t0, t0, 22
    csrs    MXSTATUS, t0

    li      t2, DONE                   # 清 done（NC）
    li      t3, 4
    li      t4, 0
2:  slli    t5, t4, 3
    add     t5, t2, t5
    sd      zero, 0(t5)
    addi    t4, t4, 1
    bltu    t4, t3, 2b

    # 本 hart 私有脏数据区基址：DATA + 256*hart
    li      t6, DATA
    slli    t5, s0, 8
    add     t6, t6, t5

    li      s1, NROUND
3:
    # 写一行脏数据（cacheable + shareable ⇒ 参与一致性）
    sd      s0, 0(t6)
    sd      s1, 8(t6)

    # ---- 整表 CMO（被测点）：4 个 hart 同时发，**无令牌** ----
    #   th.dcache.ciall 编码：0x0b | (op << 20)，op=0x003（同 m5_cmo.S）
    .word   (0x0b | (0x003 << 20))

    addi    s1, s1, -1
    bnez    s1, 3b

    # done[hart] = 1（NC）
    li      t2, DONE
    slli    t5, s0, 3
    add     t2, t2, t5
    li      t3, 1
    sd      t3, 0(t2)

    bnez    s0, spin

    # hart0：等 4 个 done
    li      t2, DONE
wait_all:
    ld      a0, 0(t2)
    ld      a1, 8(t2)
    ld      a2, 16(t2)
    ld      a3, 24(t2)
    and     a4, a0, a1
    and     a5, a2, a3
    and     a4, a4, a5
    beqz    a4, wait_all

    li      t1, SIG_BASE
    sd      a0, 0x00(t1)
    sd      a1, 0x08(t1)
    sd      a2, 0x10(t1)
    sd      a3, 0x18(t1)

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
5:  j       5b

spin:
6:  j       6b
