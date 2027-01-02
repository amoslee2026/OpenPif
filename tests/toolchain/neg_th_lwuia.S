/* Negative case: XTheadMemIdx th.lwuia must be rejected by the ISS.
 *
 * Encoded word for `lwuia a0, (a1), 0, 2` as produced by V2.8.1 with
 * -march=..._xtheadc: 0xdc05c50b (custom-0 opcode 0x0b).  Expected: cause 2.
 */
    .section .text.init, "ax", @progbits
    .globl _start
    .type _start, @function
_start:
    .insn r 0x0b, 4, 0x6e, a0, a1, x0 /* th.lwuia a0, (a1), 0, 2 */

    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b
    .size _start, . - _start
