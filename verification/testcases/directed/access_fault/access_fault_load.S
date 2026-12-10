# =============================================================================
# access_fault_load.S — load 总线错误（SLVERR/DECERR）必须走架构 access fault
#
# 判据（bare M 态，VA == PA）：
#   1) 先做一次普通 DRAM 读写自检（确认用例环境/转发正常）；
#   2) 对 0x2000_0000（不在任何 sysmap 段 ⇒ Device/NC；TB 对越界回 SLVERR）执行
#      `ld`，必须陷入：mcause = 5（load access fault）、mepc = 该 ld 的地址、
#      mtval = 0x2000_0000（访问 VA）；
#   3) 只允许这一次 trap；成功后向 tohost 写 1（PASS）。
#
# 失败码（tohost = (1<<16) | ERR）：
#   ERR 1 = 普通 DRAM 读写自检失败
#   ERR 2 = mcause != 5
#   ERR 3 = mepc != ld 的地址
#   ERR 4 = mtval != 0x2000_0000
#   ERR 5 = trap 次数 != 1
#
# -march=rv64ima（不带 C）：故障指令固定 4 B，trap 返回按 mepc+4 前进。
# =============================================================================

    .section .text.init
    .globl _start

    .equ SIG,       0x80002000
    .equ TOHOST,    0x80001000
    .equ SCRATCH,   0x80003000
    .equ FAULT_PA,  0x20000000

_start:
    li      tp, SIG
    la      t0, trap
    csrw    mtvec, t0

    # ---- 普通 DRAM 读写自检 ------------------------------------------------
    li      t0, SCRATCH
    li      t1, 0x1122334455667788
    sd      t1, 0(t0)
    ld      t2, 0(t0)
    beq     t1, t2, 1f
    li      t1, (1 << 16) | 1
    j       fail
1:

    # ---- 期望值 ------------------------------------------------------------
    li      s2, 0                        # trap 计数
    la      s3, fault_ld                 # 期望 mepc
    li      s4, FAULT_PA                 # 期望 mtval
    li      s5, FAULT_PA

    # ---- 触发 load access fault -------------------------------------------
fault_ld:
    ld      t3, 0(s5)
    nop

    # ---- 检查（trap 返回后执行）-------------------------------------------
    li      t0, 5
    bne     s6, t0, cause_bad
    bne     s7, s3, epc_bad
    bne     s8, s4, tval_bad
    li      t0, 1
    bne     s2, t0, count_bad

    # ---- signature（便于失败现场）-----------------------------------------
    li      t0, SIG
    sd      s6, 0(t0)
    sd      s7, 8(t0)
    sd      s8, 16(t0)
    sd      s2, 24(t0)

    li      t1, 1
    j       done

cause_bad:
    li      t1, (1 << 16) | 2
    j       sig_dump
epc_bad:
    li      t1, (1 << 16) | 3
    j       sig_dump
tval_bad:
    li      t1, (1 << 16) | 4
    j       sig_dump
count_bad:
    li      t1, (1 << 16) | 5
sig_dump:
    li      t0, SIG
    sd      s6, 0(t0)
    sd      s7, 8(t0)
    sd      s8, 16(t0)
    sd      s2, 24(t0)
    j       fail

    # ---- trap 处理：记录 CSRs，跳过故障指令 --------------------------------
trap:
    addi    s2, s2, 1
    csrr    s6, mcause
    csrr    s7, mepc
    csrr    s8, mtval
    addi    t0, s7, 4
    csrw    mepc, t0
    mret

done:
    li      t0, TOHOST
    sd      t1, 0(t0)
1:  j       1b

fail:
    li      t0, TOHOST
    sd      t1, 0(t0)
1:  j       1b
