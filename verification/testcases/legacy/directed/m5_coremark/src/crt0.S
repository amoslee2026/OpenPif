// 最小启动：清 .bss → 设 sp → main → 写 tohost=1
    .section .text.start
    .globl _start
_start:
#ifdef XUAN_ISAEE
    // @spec-why 置 MXSTATUS.CUSTISAEE(bit22)（2026-11-18，计分口径 1-03）：
    //   RTL 复位 `mxstatus = MXSTATUS_MM`（只置 bit15），厂商扩展**默认关闭**；
    //   openpif_core 在 EX 级按该位把 custom0（th.*）判非法（mcause=2，见
    //   rtl/core/openpif_core.sv §77）。厂商工具链 `-march=..._xtheadc_xtheade`
    //   会生成 extu/mveqz/mvnez 等，故必须在进入 main（以及任何 libc 调用）之前打开。
    //   COPINSTEE(bit24) 与 CUSTISAEE 互斥（openpif_csr_m.sv f_mxstatus_wr），
    //   这里只置 bit22、绝不置 bit24。
    //   只由 build.sh 的 xuan 档 `-DXUAN_ISAEE` 打开：默认档（xpack）MUST 保持
    //   hex 字节不变（历史基线 md5 459f29a7 就钉在这份 hex 上）。
    li      t1, 0x00400000         // 1 << 22
    csrs    0x7c0, t1              // CSR_MXSTATUS（CSR 号必须是立即数，不能走 t0）
#endif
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
