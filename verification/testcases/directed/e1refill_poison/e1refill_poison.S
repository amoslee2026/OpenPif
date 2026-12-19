# =============================================================================
# e1refill_poison.S — 最小定向复现：OOB 取指误差响应在场时，cacheable store→load
#   回读必须等于写入值（I-CMP-SHA-MAIN 的值级 0 读候选复现）
#
# 背景（VERIFIED，sha-test +gold 对拍）：idx=46,362,713、cycle=28,921,631 的
#   `lw t2,32(s6)`（pc=0x80001540，va=pa=0x800F_04C0，sysmap DRAM 内 ⇒ cacheable）
#   RTL 读回 0，ISS 读回 0xFFFF_FFFF_BFED_1DD1；同点之前 46.36M 条退休 pc/inst/rd 与
#   265 万条提交 store 全部一致 ⇒ 存储内容正确、错在 load 取数。去掉不合法激励
#   （TB ERR_ON_OOB=0 / 修后 TB）即转绿 ⇒ 触发源与 **PA=0 的取指误差响应**相关。
#
# 本用例不依赖 sha，也不依赖 ISS：期望值由程序现算（写什么读什么）。
#   1) 每轮先把 1 MiB cacheable buf（0x8060_0000，sysmap 段 5 内）写满 pattern；
#   2) 触发一次 PA=0 的架构取指（`jalr x0,0(x0)`）：TB 越界回 SLVERR ⇒ 取指
#      access fault（cause 1，affault 通路）；回 0 ⇒ 非法指令（cause 2）。两档都
#      只 trap 一次，handler 把 mepc 指回 resume2；
#   3) 接着整段回读比较（1 MiB > L1D，必然大量 miss/refill，与误差响应同窗口）；
#   4) 任一不等 ⇒ 记第一条 (addr, actual, expect)，tohost=(1<<16)|1。
#
# signature: w0=误差条数, w1=首错地址, w2=首错实际值, w3=首错期望值, w4=PA0 trap 次数
# 判据：tohost == 1。
# =============================================================================

    .section .text.init
    .globl _start

    .equ TOHOST,   0x80001000
    .equ SIG,      0x80002000
    .equ BUF,      0x80600000
    .equ BUF_SZ,   0x100000          # 1 MiB = 16384 条 64 B 行
    .equ ROUNDS,   8
    .equ GOLDEN,   0x9E3779B97F4A7C15

_start:
    li      tp, SIG
    la      t0, trap
    csrw    mtvec, t0
    li      s0, 0                    # 误差条数
    li      s1, 0                    # 首错地址
    li      s2, 0                    # 首错实际值
    li      s3, 0                    # 首错期望值
    li      s4, 0                    # 轮次
    li      s5, 0                    # PA=0 取指 trap 次数

round_loop:
    # ---- 写相：buf[off] = (off*GOLDEN) ^ (round<<32) | 1 --------------------
    li      t0, BUF
    li      t1, 0                    # 字节偏移
    li      t6, GOLDEN
1:
    add     t2, t0, t1
    mul     t3, t1, t6
    slli    t4, s4, 32
    xor     t3, t3, t4
    ori     t3, t3, 1
    sd      t3, 0(t2)
    addi    t1, t1, 8
    li      t3, BUF_SZ
    blt     t1, t3, 1b

    # ---- 触发一次 PA=0 取指（OOB 误差响应），trap 后回 resume2 --------------
    jalr    x0, 0(x0)                # PC ← 0
resume2:

    # ---- 读相：整段回读比较 ------------------------------------------------
    li      t0, BUF
    li      t1, 0
    li      t6, GOLDEN
2:
    add     t2, t0, t1
    ld      t3, 0(t2)                # 实际值
    mul     t4, t1, t6
    slli    t5, s4, 32
    xor     t4, t4, t5
    ori     t4, t4, 1                # 期望值
    beq     t3, t4, 3f
    bnez    s0, 4f                   # 只记第一条
    mv      s1, t2
    mv      s2, t3
    mv      s3, t4
4:
    addi    s0, s0, 1
3:
    addi    t1, t1, 8
    li      t5, BUF_SZ
    blt     t1, t5, 2b

    addi    s4, s4, 1
    li      t5, ROUNDS
    blt     s4, t5, round_loop

    # ---- 结果 --------------------------------------------------------------
    li      t0, SIG
    sd      s0, 0(t0)
    sd      s1, 8(t0)
    sd      s2, 16(t0)
    sd      s3, 24(t0)
    sd      s5, 32(t0)

    beqz    s0, pass
    li      t1, (1 << 16) | 1
    j       done
pass:
    li      t1, 1
done:
    li      t0, TOHOST
    sd      t1, 0(t0)
5:  j       5b

# ---- trap handler：PA=0 取指后回 resume2 ----
trap:
    addi    s5, s5, 1
    la      t0, resume2
    csrw    mepc, t0
    mret
