/* OPENPIF bare-metal CoreMark startup.
 * Sets sp, zeroes .bss, calls main(), and finally signals tohost=0 (failure)
 * if main ever returns.  Success is signalled by portable_fini() with
 * iterations+1 per the RTL testbench convention.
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
    call    main

    /* main() returned: no tohost write seen -> report failure. */
    li      t0, 0x80001000
    sw      zero, 0(t0)
3:  j       3b
    .size   _start, . - _start
