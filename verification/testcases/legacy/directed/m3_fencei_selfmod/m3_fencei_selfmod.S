#=============================================================================
# m3_fencei_selfmod.S —— 纯 `fence.i` 的自修改代码语义（回归用例）
#
# 判据（RISC-V 语义，非「本核历史行为」）：
#   `fence.i` MUST 让**本 hart 之前的 store 对随后取指可见**。
#   本核 L1D 是 write-back（脏行经 WBUF 异步落到 L2），L1I 失效后重新填充读的是
#   L2/存储器 ⇒ 若 `fence.i` 只失效 L1I、不把 L1D 的脏行先写回并等其排空，
#   会取到**旧指令**。Linux 的 `patch_insn_write()` 恰好只发 `fence.i`
#   （arch/riscv/mm/cacheflush.c），所以这条路径必须有硬件兜底。
#
# 覆盖：
#   ① 先执行桩一次（把旧指令装进 L1I）
#   ② `sw` 改写桩 → `fence.i`（**只有 fence.i**，不带 dcache.call / sync.i）
#      → 再执行 → 必须取到新指令
#   ③ 再改写一次（0x333）→ `fence.i` → 必须取到新指令（可重复）
#
# 自检：失败位图写 SIG[0]；程序内判定，任一位非 0 → tohost = 0xC0DE0000|mask。
#   golden（expected.txt）由 ISS 生成：ISS 无 cache，store 立即可见，
#   因此 ①②③ 的结果与 RTL 的**正确**行为一致。
#
# 运行：bash utils/rtl_sim.sh --case verification/testcases/directed/m3_fencei_selfmod
# 重建：RISCV_PREFIX=... bash verification/testcases/directed/m3_fencei_selfmod/build.sh
#=============================================================================

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000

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

    la      x31, code_buf           # 可写代码桩（cacheable 普通区）

    # ① 旧指令：addi x5, x0, 0x111
    li      x5, 0
    jalr    ra, 0(x31)
    li      x15, 0x111
    CHKR    x5, x15, 0              # bit0：旧指令执行过

    # ② sw 改写为 addi x5,x0,0x222 → **只有 fence.i** → 再执行
    li      x14, 0x22200293
    sw      x14, 0(x31)
    fence.i
    li      x5, 0
    jalr    ra, 0(x31)
    li      x15, 0x222
    CHKR    x5, x15, 1              # bit1：fence.i 之后取到新指令

    # ③ 再改写为 addi x5,x0,0x333 → fence.i → 再执行（可重复性）
    li      x14, 0x33300293
    sw      x14, 0(x31)
    fence.i
    li      x5, 0
    jalr    ra, 0(x31)
    li      x15, 0x333
    CHKR    x5, x15, 2              # bit2：第二次 fence.i 同样生效

    # ④ 归位桩（避免影响后续/复用），再 fence.i 一次
    li      x14, 0x11100293
    sw      x14, 0(x31)
    fence.i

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
# 非预期 trap：写 tohost 报因（有限拍内干净 FAIL，不会表现为 hang）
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
    .globl code_buf
code_buf:
    .word 0x11100293                # addi x5, x0, 0x111（旧指令）
    .word 0x00008067                # jalr x0, 0(ra)
