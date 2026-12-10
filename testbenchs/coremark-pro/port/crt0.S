/* OPENPIF bare-metal CoreMark-PRO startup (upstream: models/model_v2/cmd/coremark/port/crt0.S).
 * Sets sp/gp, zeroes .bss, calls main(argc, argv) with build-time-fixed args
 * (bm_argc/bm_argv from port/syscalls.c), and signals tohost=1 when main
 * returns normally.  Failures go through th_exit -> al_exit -> bm_exit()
 * (syscalls.c), which writes a nonzero tohost code.
 */
    .section .text.init, "ax", @progbits
    .globl  _start
    .type   _start, @function
_start:
    .option push
    .option norelax
    la      sp, _stack_top
    la      gp, __global_pointer$
    .option pop

    la      t0, __bss_start
    la      t1, __bss_end
1:  bgeu    t0, t1, 2f
    sd      zero, 0(t0)
    addi    t0, t0, 8
    j       1b
2:
    /* MSTATUS.FS = Dirty (bits 14:13): FP workloads (linpack) otherwise
       trap illegal on the first fadd/fmadd — mstatus.FS gating is modeled
       by the ISS (and spec-compliant RTL). */
    li      t0, 0x6000
    csrs    mstatus, t0

    lw      a0, bm_argc
    la      a1, bm_argv
    call    main

    /* main() returned: workload finished OK -> tohost=1 (TB pass convention). */
    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
3:  j       3b
    .size   _start, . - _start
