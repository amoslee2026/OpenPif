/* Negative case: an invalid RVV encoding must trap.
 *
 * 0x030562A7 is `vse32.v v5, (a0)` with sumop=0b10000.  Fault-only-first is
 * defined ONLY for unit-stride loads (RVV 1.0 §7.5); a store carrying the FFO
 * sumop is not an implemented form ⇒ decode must raise cause 2.
 * (The older `vle32ff.v` negative is obsolete: FFO loads are implemented since
 * 2026-12-04.  The even older `vadd.vv` negative predates V-by-default.)
 */
    .section .text.init, "ax", @progbits
    .globl _start
    .type _start, @function
_start:
    .word 0x030562A7                   /* vse32.v v5, (a0) with sumop=0b10000 */

    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b
    .size _start, . - _start
