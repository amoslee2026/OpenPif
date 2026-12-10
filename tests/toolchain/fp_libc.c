/* F/D libc path probe: printf("%f %g"), strtod(), sqrt() from libm, and a
 * double-returning function.  The 厂商 A default multilib links a hard-float
 * newlib, so this program is the compatibility boundary between "our ISA
 * contract" (integer + Zfh, no F/D) and "the toolchain's default C library".
 *
 * -mabi=lp64 (soft-float newlib): must pass on the integer-only ISS.
 * -mabi=lp64d (hard-float newlib): expected-red ISS-GAP (cause 2) until the
 * ISS/RTL implements F/D arithmetic (requirements.md O-08).
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define TOHOST ((volatile uint64_t *)0x80001000UL)

volatile double gd = 2.25;

__attribute__((noinline)) static double dret(double x) { return x * 2.0 + 0.5; }

int main(void) {
    char *end = 0;
    double v = strtod("1.5", &end);
    double s = sqrt(gd);
    double r = dret(v);
    printf("FP %f %g %f %d\n", v, s, r, end && *end == 0);
    *TOHOST = 1;
    return 0;
}
