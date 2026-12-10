#=============================================================================
# m3_fencei_patch_next.S —— ACT4 `Zifencei/Fencei` part A 的最小复现（W-09）
#
# 与 m3_fencei_selfmod 的差别（**这就是复现条件**）：
#   * 被改写的指令是 **紧跟在 fence.i 后面那一条**（顺序执行路径上的下一条），
#     而不是像 selfmod 那样先执行几条无关指令再 `jalr` 跳过去；
#   * 因此 fence.i 提交后前端立刻按顺序取「刚被 patch 的这条」，L1D 脏行的
#     写回 / WBUF 排空 与 L1I 的重新回填之间**没有**任何富余指令可以掩盖时序。
#
# ACT 序列（riscv-arch-test rv64i_m/Zifencei/src/Fencei.S part A）：
#     lw  x15, 0(instr_A_src)     # 0x001101b3 = add x3, x2, x1
#     sw  x15, 0(instr_A_dst)
#     fence.i
# instr_A_dst:
#     lui x2, 0                   # ← 旧指令；MUST 被上面的 sw 覆盖
#   期望：执行到的是 `add x3, x2, x1` ⇒ x3 = 0x12 + 0x30 = 0x42，x2 保持 0x12。
#   实测（修复前 RTL）：执行的是旧 `lui x2, 0` ⇒ x3 = 0，x2 = 0。
#
# 判据：自检位图 SIG[0]（0 = 全过），失败时 tohost = 0xC0DE0000|mask。
#   bit0：x3 != 0x42（没执行到新指令）
#   bit1：x2 != 0x12（执行到了旧 `lui`）
#   bit2：第二次 patch + fence.i（可重复性）失败
#
# 运行：bash utils/rtl_sim.sh --case verification/testcases/directed/m3_fencei_patch_next
# 重建：RISCV_PREFIX=... bash verification/testcases/directed/m3_fencei_patch_next/build.sh
# @spec-ref: spec/ip/isa.md（fence.i：让本 hart 之前的 store 对随后取指可见）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 9f
    li    x15, (1 << \idx)
    or    x20, x20, x15
9:
    .endm

    .section .text
    .globl _start
_start:
    la      x6, trap_vec
    csrw    mtvec, x6               # trap 不许掉到 0（PA=0 会变成 out-of-RAM）
    li      x20, 0                  # 失败位图

    la      x16, test_A_data
    la      x17, test_A_res
    li      x3, 0
    lw      x1, 0(x16)              # 0x30
    lw      x2, 4(x16)              # 0x12

    # ---- 第一次：patch 紧跟 fence.i 的那条指令 ----
    la      x21, instr_A_src
    la      x22, instr_A_dst
    lw      x15, 0(x21)
    sw      x15, 0(x22)
    fence.i
instr_A_dst:
    lui     x2, 0                   # ← 应被覆盖成 `add x3, x2, x1`

    li      x23, 0x42
    CHKR    x3, x23, 0              # bit0：执行到了新指令
    li      x23, 0x12
    CHKR    x2, x23, 1              # bit1：没有执行旧 lui

    # ---- 第二次：再 patch 成 addi x3,x0,0x99（可重复性） ----
    la      x21, instr_B_src
    la      x22, instr_B_dst
    li      x15, 0x09900193         # addi x3, x0, 0x99
    sw      x15, 0(x22)
    fence.i
instr_B_dst:
    lui     x2, 0                   # 应被覆盖成上面那条 addi
    li      x23, 0x99
    CHKR    x3, x23, 2              # bit2：第二次 fence.i 同样生效

    # ---- 汇总 ----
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

#=============================================================================
    .section .data
    .balign 64
    .globl instr_A_src
instr_A_src:
    .word 0x001101b3                # add x3, x2, x1（ACT 的新指令）
instr_B_src:
    .word 0x09900193                # addi x3, x0, 0x99

    .balign 8
test_A_data:
    .word 0x30
    .word 0x12

    .balign 8
test_A_res:
    .word 0
    .word 0
    .word 0
    .word 0
