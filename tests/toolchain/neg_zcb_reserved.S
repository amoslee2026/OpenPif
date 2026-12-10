/* Negative case: a reserved Zcb encoding must always be rejected.
 *
 * 0x8dc8 is a reserved encoding inside Zcb (quadrant 0, funct3=100,
 * 2-bit uimm field = 3 in C.SH space), i.e. it remains illegal even
 * with ENABLE_ZC=1.  c.lbu (0x8188) itself is legal since 2026-12-04.
 * Expected: cause 2.
 */
    .section .text.init, "ax", @progbits
    .globl _start
    .type _start, @function
_start:
    .2byte 0x8dc8                      /* reserved Zcb encoding */

    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b
    .size _start, . - _start
