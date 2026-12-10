#=============================================================================
# m4_soc_smoke.S —— M4-C3：SoC 级 smoke（cluster + 存储器 + PLIC/CLINT + 双核并发同
#                   一 shareable 行）
#
# 判据（全部程序内自检，判据失败即写 tohost 失败码）:
#   1. **并发同行走 C2-1 广播路径**：8 轮，hart0 每轮把 `z`（`0x8000_4000`，
#      cacheable+shareable）写成 `0xA0+n`，hart1 在 hart0 之后读同一个 8 B 字，
#      **必须**读到 `0xA0+n`（若广播失效没生效，hart1 会读到上一轮的旧值）。
#      两个 hart 的读值都写进 signature，回归可对照。
#   2. **有界轮询**：所有等待都带计数器上限（`SPIN_MAX`），超限即失败 ——
#      既证明「不挂死」，也证明等待不会无限自旋。
#   3. **PLIC/CLINT 窗口在 cluster 内可用**：每轮读一次 `time`（CLINT MTIME）要求
#      严格递增；最后写读 CLINT `MSIP0`、PLIC source1 的 priority，要求回读一致。
#   4. **一致性使能**：两个 hart 都先置 `MSMPR.SMPEN=1`（R3S1 PDF p157，复位 0）。
#
# 存储器映射:
#   0x8000_0000 程序/数据       0x80002000 signature（32 × 32 bit）
#   0x8000_1100 seq（NC，hart0 → hart1）  0x8000_1180 done（NC，hart1 → hart0）
#   0x8000_1200 res0 / res1（NC）         0x8000_1280 go（NC）
#   0x80001000 tohost          0x8000_4000 z（**cacheable + shareable**）
#   0x4004_0000 CLINT（msip/mtime）  0xB000_0000 PLIC（priority）
#
# @spec-ref: spec/design/mas_cluster.md §4.5（一致性序列）、§6（判据）
# @spec-ref: spec/design/assumptions.md A-154（shareable = PMA 窗口）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ SEQ,      0x80001100
    .equ DONE,     0x80001180
    .equ RES,      0x80001200
    .equ GOBASE,   0x80001280
    .equ TOHOST,   0x80001000
    .equ ZVAR,     0x80004000
    .equ CLINT,    0x40040000
    .equ PLIC,     0xB0000000
    .equ MSMPR,    0x7f3
    .equ NROUND,   8
    .equ SPIN_MAX, 200000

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
    bnez    s0, hart1
    j       hart0

# ---------------------------------------------------------------------------
# hart0：写方 + 汇总裁判
# ---------------------------------------------------------------------------
hart0:
    csrrsi  zero, MSMPR, 1          # 加入多核一致性

    li      t2, SEQ                 # 清同步变量
    sd      zero, 0(t2)
    li      t3, DONE
    sd      zero, 0(t3)
    li      t4, RES
    sd      zero,  0(t4)
    sd      zero,  8(t4)
    li      t5, GOBASE
    sd      zero, 0(t5)
    sd      zero, 8(t5)             # PRIME
    sd      zero, 16(t5)            # PRIMED

    # ---- 预热：让 hart1 先把该行装进它自己的 L1D，再开始并发轮次 ----
    #   这与 m4_coh_mp 的形态一致，也避开一个**已登记的 L2 CMO×首次填充**异常
    #   （见 m4_plan §5.5.1「已知异常」：读者对该行的**首次** cacheable 填充紧跟
    #   一次同 set 的 L2 CMO FLUSH 时，可能取回同 set 其它行的数据）。
    li      t5, GOBASE
    li      t6, 1
    sd      t6, 8(t5)               # PRIME = 1
    li      t4, SPIN_MAX
prime_wait:
    ld      t0, 16(t5)              # PRIMED
    bnez    t0, prime_ok
    addi    t4, t4, -1
    beqz    t4, fail_hang
    j       prime_wait
prime_ok:

    li      a5, 0                   # 轮次 n
    csrr    s3, time                # MTIME 基线

round0:
    li      a0, 0xA0
    add     a0, a0, a5              # 期望值 0xA0+n
    li      t6, ZVAR
    sd      a0, 0(t6)               # 写共享行（触发广播失效）

    li      t0, 0xA0                # 自己读回
    add     t0, t0, a5
    ld      a1, 0(t6)
    bne     a1, t0, fail_read0

    # MTIME 必须严格递增（CLINT 窗口经 cluster 仲裁器 → APB 可达）
    csrr    s4, time
    bgeu    s3, s4, fail_time
    mv      s3, s4

    # 放行 hart1（NC 写：一定发生在广播完成之后，因为本核 L1D 被序列器冻结）
    li      t2, SEQ
    addi    t0, a5, 1
    sd      t0, 0(t2)

    # 有界等待 hart1 完成本轮
    li      t3, DONE
    li      t4, SPIN_MAX
wait_done0:
    ld      t0, 0(t3)
    addi    t1, a5, 1
    beq     t0, t1, done0
    addi    t4, t4, -1
    beqz    t4, fail_hang
    j       wait_done0
done0:
    # 记录本轮 hart1 的读值
    li      t4, RES
    ld      a2, 8(t4)
    li      a0, 0xA0
    add     a0, a0, a5
    bne     a2, a0, fail_read1

    # signature[0..7] 记 hart1 的 8 个读值
    li      t1, SIG_BASE
    slli    t0, a5, 3
    add     t1, t1, t0
    sd      a2, 0(t1)

    addi    a5, a5, 1
    li      t0, NROUND
    blt     a5, t0, round0

    # ---------------- PIC 寄存器回读 ----------------
    # CLINT MSIP0：写 1 读回 1，再写 0 读回 0（当前未开 MIE，不会自陷）
    li      t6, CLINT
    li      t0, 1
    sw      t0, 0(t6)
    lw      t1, 0(t6)
    bne     t1, t0, fail_pic
    sw      zero, 0(t6)
    lw      t1, 0(t6)
    bnez    t1, fail_pic

    # PLIC source1 priority（+0x4）：写 0x5 读回 0x5
    li      t6, PLIC
    li      t0, 5
    sw      t0, 4(t6)
    lw      t1, 4(t6)
    bne     t1, t0, fail_pic

    li      t1, SIG_BASE
    sd      t1, 0x40(t1)            # 占位（保持 signature 形状稳定）
    j       pass

fail_read0:
    li      t0, 0xC0010000
    j       fail_end
fail_read1:
    li      t0, 0xC0020000
    j       fail_end
fail_time:
    li      t0, 0xC0030000
    j       fail_end
fail_hang:
    li      t0, 0xC0040000
    j       fail_end
fail_pic:
    li      t0, 0xC0050000
fail_end:
    or      t0, t0, a5
    li      t1, SIG_BASE
    sd      t0, 0x40(t1)            # 诊断：失败码进 signature 便于定位
    li      t1, TOHOST
    sd      t0, 0(t1)
8:  j       8b

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
7:  j       7b

# ---------------------------------------------------------------------------
# hart1：读方
# ---------------------------------------------------------------------------
hart1:
    csrrsi  zero, MSMPR, 1

    # 预热：等 PRIME 后先读一次该行（把它装进本核 L1D），再置 PRIMED
    li      t2, GOBASE
    li      t4, SPIN_MAX
prime1:
    ld      t0, 8(t2)
    bnez    t0, prime1_ok
    addi    t4, t4, -1
    beqz    t4, hang1
    j       prime1
prime1_ok:
    li      t6, ZVAR
    ld      s1, 0(t6)
    li      t6, 1
    sd      t6, 16(t2)              # PRIMED = 1

    li      a5, 0
round1:
    # 有界等待 hart0 放行本轮
    li      t2, SEQ
    li      t4, SPIN_MAX
wait_seq1:
    ld      t0, 0(t2)
    addi    t1, a5, 1
    beq     t0, t1, go1
    addi    t4, t4, -1
    beqz    t4, hang1
    j       wait_seq1
go1:
    # 读同一个 shareable 行：本核副本应已被 snoop 失效 ⇒ 必须读到新值
    li      t6, ZVAR
    ld      a1, 0(t6)
    li      t4, RES
    sd      a1, 8(t4)               # res1

    li      t3, DONE
    addi    t0, a5, 1
    sd      t0, 0(t3)               # done = n+1

    addi    a5, a5, 1
    li      t0, NROUND
    blt     a5, t0, round1

    # 完成后自旋（不再参与）
1:  j       1b

hang1:
    li      t0, 0xC0060000
    li      t1, TOHOST
    sd      t0, 0(t1)
2:  j       2b
