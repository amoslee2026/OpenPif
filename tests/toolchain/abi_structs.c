/* ABI structural probe: 16-byte and 24-byte structs returned by value,
 * structs passed by value, and a small mixed struct.  Everything is integer
 * only, so the same program must pass with -mabi=lp64 and -mabi=lp64d and the
 * folded checksum must be identical (the ABI changes the calling convention,
 * not the arithmetic).
 *
 * The program also prints sizeof(long double): on RV64 it is 16 bytes (IEEE
 * quad), which is why long-double ABI coverage is recorded as not-applicable
 * for the M1-M3 contract (newlib has no %Lf, the ISS has no quad FP).
 */
#include <stdint.h>
#include <stdio.h>

#define TOHOST ((volatile uint64_t *)0x80001000UL)

typedef struct {
    long a, b;
} s16;
typedef struct {
    long a, b, c;
} s24;
typedef struct {
    int a;
    short b;
    char c;
} small;

__attribute__((noinline)) static s16 mk16(long x) {
    s16 s = {x, x * 2 + 1};
    return s;
}
__attribute__((noinline)) static s24 mk24(long x) {
    s24 s = {x, x + 1, x + 2};
    return s;
}
__attribute__((noinline)) static long take16(s16 s) { return s.a * 3 + s.b; }
__attribute__((noinline)) static long take24(s24 s) { return s.a + s.b * 5 + s.c * 7; }
__attribute__((noinline)) static long takesmall(small s) {
    return s.a + s.b * 2 + s.c * 3;
}

static uint64_t fnv(uint64_t h, uint64_t v) {
    h ^= v;
    h *= 1099511628211ULL;
    return h;
}

int main(void) {
    s16 a = mk16(11);
    s24 b = mk24(5);
    small c = {7, 9, 3};
    uint64_t h = 1469598103934665603ULL;
    h = fnv(h, (uint64_t)take16(a));
    h = fnv(h, (uint64_t)take16(mk16(21)));
    h = fnv(h, (uint64_t)take24(b));
    h = fnv(h, (uint64_t)take24(mk24(13)));
    h = fnv(h, (uint64_t)takesmall(c));
    printf("ABI %ld %ld %d\n", (long)sizeof(s16), (long)sizeof(s24),
           (int)sizeof(long double));
    printf("RESULT %016lx\n", (unsigned long)h);
    *TOHOST = 1;
    return 0;
}
