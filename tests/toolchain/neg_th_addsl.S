/* Negative case: XTheadBa th.addsl must be rejected by the ISS.
 *
 * The V2.8.1 assembler accepts this word only with -march=..._xtheadc; the
 * encoding below is the one it produces for `addsl a0, a1, a2, 1`
 * (0x02c5950b, custom-0 opcode 0x0b).  Writing it with .insn reproduces the
 * real 厂商 A encoding without asking the gate's -march to enable XThead*.
 *
 * XIE/XTheadC are outside the M1-M3 contract.  Expected: cause 2.
 */
    .section .text.init, "ax", @progbits
    .globl _start
    .type _start, @function
_start:
    .insn r 0x0b, 1, 1, a0, a1, a2    /* th.addsl a0, a1, a2, 1 */

    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b
    .size _start, . - _start
