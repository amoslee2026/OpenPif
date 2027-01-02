// 最小启动：清 .bss → 设 sp → main → 写 tohost=1
    .section .text.start
    .globl _start
_start:
    // 清 .bss（CoreMark 的静态状态必须为 0，否则会跑飞）
    la      t0, __bss_start
    la      t1, __bss_end
1:  bgeu    t0, t1, 2f
    sd      zero, 0(t0)
    addi    t0, t0, 8
    j       1b
2:  la      sp, __stack_top
    // @spec-why 安装最小 trap handler（2026-11-16）：本环境无 OS，newlib 的
    //   `_fstat/_write` 会发 `ecall`；mtvec 复位为 0 时第一次 ecall 就跳到地址 0
    //   （实测 MEMERR dmem addr=0x0 we=0 last_retire_pc=0x8000e0d2 = _fstat 的 ecall 前一条）。
    //   即使有系统调用桩兜底，这里仍需一个 handler：漏桩时不至于跑飞成「地址 0 访问」。
    la      t0, trap_entry
    csrw    mtvec, t0
    // @spec-why argc/argv 必须显式清零（2026-11-16 实测）：CoreMark 的 main 在
    //   `argc > 1` 时会读 `argv[1]`；crt0 不置 a0/a1 时寄存器是随机值，
    //   实测导致对地址 0 的访问（MEMERR dmem address out of RAM 0x0）。
    li      a0, 0
    li      a1, 0
    call    main
    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
3:  j       3b

// ---------------------------------------------------------------------------
// 最小 trap handler（见上面 @spec-why）：
//   * ecall / ebreak ⇒ mepc += 4 继续执行（系统调用被"吞掉"，输出已由 portme_glue 的
//     `_write` 桩接走，不会再走 ecall 路径）；
//   * 其它异常 ⇒ 把「1<<16 | mcause 低位」写 tohost 作为失败码，然后自陷。
// ---------------------------------------------------------------------------
    .section .text.start
    .align  2
trap_entry:
    csrr    t0, mcause
    li      t1, 11                 // MCAUSE_ECALL_M = 11
    beq     t0, t1, .Lskip
    li      t1, 3                  // MCAUSE_BREAKPOINT = 3
    beq     t0, t1, .Lskip
    // 非 ecall/ebreak：写失败码到 tohost（0x80001000），编码 1<<16 | (mcause & 0xFFFF)
    li      t1, 0x80001000
    // @spec-why 用 slli/srli 取低 16 位：`andi` 立即数只有 12 bit，0xffff 会报
    //   "illegal operands"（2026-11-16 构建实测）。
    slli    t0, t0, 48
    srli    t0, t0, 48
    li      t2, 1
    slli    t2, t2, 16
    or      t0, t0, t2
    sw      t0, 0(t1)
.Lhang:
    j       .Lhang
.Lskip:
    csrr    t0, mepc
    addi    t0, t0, 4
    csrw    mepc, t0
    mret
