/* Zfh (binary16) end-to-end acceptance program.
 *
 * Built with the 厂商 A V2.8.1 toolchain for
 *   -march=rv64gc_zba_zbb_zbc_zbs_zicond_zfh -mabi=lp64d
 * and executed on the functional ISS (models/model_v2/cmd/iss).  main() folds the
 * results of a fixed set of half-precision operations into a 64-bit FNV-1a
 * checksum, prints it on the UART and writes it to tohost.  tests/zfh/run.sh
 * recomputes the same checksum from an independent exact binary16 model
 * (tests/zfh/zfh_ref.py) and compares the two.
 *
 * The inputs live in volatile memory so the compiler cannot constant-fold the
 * arithmetic away, and every value that the checksum consumes is produced by a
 * real instruction of the Zfh subset (fadd/fsub/fmul/fdiv/fsqrt/fmadd/
 * fmin/fmax/fsgnj/fcvt/fclass/flh/fsh).
 */

typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long u64;

#define UART ((volatile unsigned char *)0x10000000UL)
#define TOHOST ((volatile u64 *)0x80001000UL)
#define NIN 12

static volatile _Float16 in[NIN];

static void putch(char c) { *UART = (unsigned char)c; }

static void puts_(const char *s) {
    while (*s) putch(*s++);
}

static void puthex(u64 v) {
    int i;
    for (i = 60; i >= 0; i -= 4) putch("0123456789abcdef"[(v >> i) & 0xf]);
}

static u16 h2b(_Float16 h) {
    union { _Float16 h; u16 u; } v;
    v.h = h;
    return v.u;
}

static _Float16 b2h(u16 b) {
    union { _Float16 h; u16 u; } v;
    v.u = b;
    return v.h;
}

/* The compiler has no builtins for these in this toolchain version. */
static _Float16 hsqrt(_Float16 a) {
    _Float16 r;
    __asm__ volatile("fsqrt.h %0, %1" : "=f"(r) : "f"(a));
    return r;
}

static _Float16 hfma(_Float16 a, _Float16 b, _Float16 c) {
    _Float16 r;
    __asm__ volatile("fmadd.h %0, %1, %2, %3" : "=f"(r) : "f"(a), "f"(b), "f"(c));
    return r;
}

static _Float16 hmin(_Float16 a, _Float16 b) {
    _Float16 r;
    __asm__ volatile("fmin.h %0, %1, %2" : "=f"(r) : "f"(a), "f"(b));
    return r;
}

static _Float16 hmax(_Float16 a, _Float16 b) {
    _Float16 r;
    __asm__ volatile("fmax.h %0, %1, %2" : "=f"(r) : "f"(a), "f"(b));
    return r;
}

static int h2i(_Float16 a) {
    int r;
    __asm__ volatile("fcvt.w.h %0, %1" : "=r"(r) : "f"(a));
    return r;
}

static _Float16 i2h(int v) {
    _Float16 r;
    __asm__ volatile("fcvt.h.w %0, %1" : "=f"(r) : "r"(v));
    return r;
}

static u32 hclass(_Float16 a) {
    u32 r;
    __asm__ volatile("fclass.h %0, %1" : "=r"(r) : "f"(a));
    return r;
}

/* fflags_take reads and clears fflags.  dep pins it after every result of the
 * iteration, and the memory clobber pins the volatile input loads. */
static u32 fflags_take(u64 dep) {
    u32 f;
    __asm__ volatile("csrr %0, fflags\n\tcsrw fflags, zero"
                     : "=r"(f)
                     : "r"(dep)
                     : "memory");
    return f;
}

static u64 mix16(u64 acc, u32 v) {
    return (acc ^ (u64)(v & 0xffffUL)) * 1099511628211UL;
}

static u64 mix32(u64 acc, u32 v) {
    return (acc ^ (u64)v) * 1099511628211UL;
}

int main(void) {
    static const u16 bits[NIN] = {
        0x0001, /* smallest subnormal 2^-24      */
        0x03ff, /* largest subnormal             */
        0x0400, /* smallest normal 2^-14         */
        0x2e66, /* 0.1 rounded to binary16       */
        0x3555, /* 1/3 rounded to binary16       */
        0x3c00, /* 1.0                           */
        0x3e00, /* 1.5                           */
        0x4200, /* 3.0                           */
        0x4900, /* 10.0                          */
        0x7bff, /* largest finite 65504          */
        0x8000, /* -0.0                          */
        0x7e00, /* canonical quiet NaN           */
    };
    u64 acc = 1469598103934665603UL; /* FNV-1a 64 offset basis */
    int i;

    for (i = 0; i < NIN; i++) in[i] = b2h(bits[i]);
    fflags_take(0);

    for (i = 0; i < NIN; i++) {
        _Float16 a = in[i];
        _Float16 b = in[(i + 1) % NIN];
        _Float16 c = in[(i + 2) % NIN];
        int ai;

        acc = mix16(acc, h2b(a + b));
        acc = mix16(acc, h2b(a - b));
        acc = mix16(acc, h2b(a * b));
        acc = mix16(acc, h2b(a / b));
        acc = mix16(acc, h2b(hsqrt(a)));
        acc = mix16(acc, h2b(hfma(a, b, c)));
        acc = mix16(acc, h2b(hmin(a, b)));
        acc = mix16(acc, h2b(hmax(a, b)));
        acc = mix16(acc, h2b(-a));

        ai = h2i(a);
        acc = mix32(acc, (u32)ai);
        acc = mix16(acc, h2b(i2h(ai)));
        acc = mix32(acc, hclass(a));
        acc = mix32(acc, ((u32)(a == b)) | ((u32)(a < b) << 1) |
                          ((u32)(a <= b) << 2));
        acc = mix32(acc, fflags_take(acc));
    }

    puts_("zfh checksum: 0x");
    puthex(acc);
    puts_("\n");
    *TOHOST = acc;
    for (;;) {
    }
    return 0;
}
