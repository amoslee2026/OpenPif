/* ABI varargs probe: printf("%d %ld %f %u").  In the RISC-V psABI unnamed
 * floating-point arguments travel in integer registers, so this is also the
 * libc-side test: newlib's vfprintf must move the double into an FP register
 * to format it, which the hard-float multilib does with F/D instructions.
 *
 * -mabi=lp64 (soft-float newlib): must pass on the integer-only ISS.
 * -mabi=lp64d (hard-float newlib): expected-red ISS-GAP (cause 2) until the
 * ISS/RTL implements F/D arithmetic.
 */
#include <stdint.h>
#include <stdio.h>

#define TOHOST ((volatile uint64_t *)0x80001000UL)

int main(void) {
    int a = 7;
    long b = 11;
    double d = 2.5;
    unsigned u = 0xdeadbeefu;
    printf("VA %d %ld %f %u\n", a, b, d, u);
    printf("RESULT %d %ld %u\n", a, b, u);
    *TOHOST = 1;
    return 0;
}
