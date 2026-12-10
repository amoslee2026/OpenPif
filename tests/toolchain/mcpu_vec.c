/* -mcpu=c920v2 mismatch probe.
 *
 * The toolchain's openpifv2 CPU profile selects
 *   rv64imafdcv_zfh_xtheadc/libc  (attribute arch: ...v1p0...xtheadc2p0,
 *   plus zca/zcb/zcd), so the generated image is outside our scalar contract.
 * This program is compiled with -mcpu=c920v2 and no libc; the gate requires
 * the run to be rejected with cause 2.  (For this scalar loop the compiler
 * emits 厂商 A custom-0 words rather than RVV; the explicit vadd.vv case
 * covers the V rejection separately.)
 */
#include <stdint.h>

#define TOHOST ((volatile uint64_t *)0x80001000UL)

volatile int32_t a[64];

int main(void) {
    int32_t s = 0;
    for (int i = 0; i < 64; i++) a[i] = i * 3;
    for (int i = 0; i < 64; i++) s += a[i];
    *TOHOST = 1;
    return s;
}
