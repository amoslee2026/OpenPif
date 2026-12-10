/*
 * OPENPIF CoreMark port implementation.  See core_portme.h for conventions.
 */
#include "coremark.h"
#include "core_portme.h"

#if VALIDATION_RUN
volatile ee_s32 seed1_volatile = 0x3415;
volatile ee_s32 seed2_volatile = 0x3415;
volatile ee_s32 seed3_volatile = 0x66;
#endif
#if PERFORMANCE_RUN
volatile ee_s32 seed1_volatile = 0x0;
volatile ee_s32 seed2_volatile = 0x0;
volatile ee_s32 seed3_volatile = 0x66;
#endif
#if PROFILE_RUN
volatile ee_s32 seed1_volatile = 0x8;
volatile ee_s32 seed2_volatile = 0x8;
volatile ee_s32 seed3_volatile = 0x8;
#endif
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;

/* ------------------------------------------------------------------ */
/* Harness ABI: MMIO UART + tohost                                     */
/* ------------------------------------------------------------------ */
#ifndef UART_BASE
#define UART_BASE 0x10000000UL   /* MMIO byte port in the model/RTL TB */
#endif
#ifndef TOHOST_BASE
#define TOHOST_BASE 0x80001000UL
#endif
#define UART_TX (*(volatile unsigned char *)UART_BASE)
#define TOHOST  (*(volatile unsigned int *)TOHOST_BASE)

/* Instruction/cycle snapshots of the timed region.  `cmd/iss` and
 * `cmd/coremark` read these symbols out of the ELF to report the exact
 * dynamic instruction count and cycle count per iteration. */
/* Kept in the image: the model reads these out of the ELF symbol table. */
__attribute__((used)) volatile unsigned long long g_start_instret;
__attribute__((used)) volatile unsigned long long g_stop_instret;
__attribute__((used)) volatile unsigned long long g_start_cycle;
__attribute__((used)) volatile unsigned long long g_stop_cycle;
__attribute__((used)) volatile unsigned long long g_iterations = ITERATIONS;

static inline unsigned long rdcycle_lo(void)
{
    unsigned long v;
    __asm__ volatile("rdcycle %0" : "=r"(v));
    return v;
}

static inline unsigned long rdinstret_lo(void)
{
    unsigned long v;
    __asm__ volatile("rdinstret %0" : "=r"(v));
    return v;
}

/* Function : portable_init */
void
portable_init(core_portable *p, int *argc, char *argv[])
{
    (void)argc;
    (void)argv;
    p->portable_id = 1;
}

/* Function : portable_fini */
void
portable_fini(core_portable *p)
{
    p->portable_id = 0;
    /* RTL testbench convention: iterations+1 means "finished". */
    TOHOST = (unsigned int)(ITERATIONS + 1);
}

/* ------------------------------------------------------------------ */
/* Timing                                                              */
/* ------------------------------------------------------------------ */
CORETIMETYPE
barebones_clock()
{
    return (CORETIMETYPE)rdcycle_lo();
}
#define GETMYTIME(_t)              (*_t = barebones_clock())
#define MYTIMEDIFF(fin, ini)       ((fin) - (ini))
#define TIMER_RES_DIVIDER          1
#define SAMPLE_TIME_IMPLEMENTATION 1
#define CLOCKS_PER_SEC             EE_TICKS_PER_SEC

static CORETIMETYPE start_time_val, stop_time_val;

void
start_time(void)
{
    GETMYTIME(&start_time_val);
    g_start_cycle   = rdcycle_lo();
    g_start_instret = rdinstret_lo();
}

void
stop_time(void)
{
    GETMYTIME(&stop_time_val);
    g_stop_cycle   = rdcycle_lo();
    g_stop_instret = rdinstret_lo();
}

CORE_TICKS
get_time(void)
{
    CORE_TICKS elapsed
        = (CORE_TICKS)(MYTIMEDIFF(stop_time_val, start_time_val));
    return elapsed;
}

secs_ret
time_in_secs(CORE_TICKS ticks)
{
    secs_ret retval = ((secs_ret)ticks) / (secs_ret)EE_TICKS_PER_SEC;
    return retval;
}

ee_u32 default_num_contexts = 1;

/* ------------------------------------------------------------------ */
/* Console                                                            */
/* ------------------------------------------------------------------ */
void
uart_send_char(char c)
{
    UART_TX = (unsigned char)c;
}

/* ------------------------------------------------------------------ */
/* Minimal printf: %s %c %d %i %u %x %X %p with width/zero padding and  */
/* l/ll/h length modifiers.  Enough for core_main()'s report.           */
/* ------------------------------------------------------------------ */
static int
fmt_putc(char *buf, int n, int cap, char c)
{
    if (n < cap - 1)
        buf[n] = c;
    return n + 1;
}

static int
fmt_num(char *buf, int n, int cap, unsigned long long v, int base, int upper,
        int width, char pad, int neg)
{
    const char *digits = upper ? "0123456789ABCDEF" : "0123456789abcdef";
    char        tmp[32];
    int         i = 0, len;

    if (v == 0)
        tmp[i++] = '0';
    while (v) {
        tmp[i++] = digits[v % (unsigned)base];
        v /= (unsigned)base;
    }
    len = i + (neg ? 1 : 0);
    for (; len < width; len++)
        n = fmt_putc(buf, n, cap, pad);
    if (neg)
        n = fmt_putc(buf, n, cap, '-');
    while (i--)
        n = fmt_putc(buf, n, cap, tmp[i]);
    return n;
}

static int
fmt_vsn(char *buf, int cap, const char *fmt, __builtin_va_list ap)
{
    int n = 0;

    while (*fmt) {
        int         width = 0, lflag = 0, neg = 0;
        char        pad = ' ', c;
        unsigned long long v;

        if (*fmt != '%') {
            n = fmt_putc(buf, n, cap, *fmt++);
            continue;
        }
        fmt++;
        if (*fmt == '0') {
            pad = '0';
            fmt++;
        }
        while (*fmt >= '0' && *fmt <= '9')
            width = width * 10 + (*fmt++ - '0');
        while (*fmt == 'l' || *fmt == 'h') {
            if (*fmt == 'l')
                lflag++;
            fmt++;
        }
        switch (*fmt++) {
        case 's': {
            const char *s = __builtin_va_arg(ap, const char *);
            if (!s)
                s = "(null)";
            while (*s)
                n = fmt_putc(buf, n, cap, *s++);
            break;
        }
        case 'c':
            n = fmt_putc(buf, n, cap, (char)__builtin_va_arg(ap, int));
            break;
        case 'd':
        case 'i': {
            long long sv = (lflag >= 2) ? __builtin_va_arg(ap, long long)
                                        : (long long)__builtin_va_arg(ap, int);
            if (sv < 0) {
                neg = 1;
                v   = (unsigned long long)(-sv);
            } else
                v = (unsigned long long)sv;
            n = fmt_num(buf, n, cap, v, 10, 0, width, pad, neg);
            break;
        }
        case 'u':
            v = (lflag >= 2) ? __builtin_va_arg(ap, unsigned long long)
                             : (unsigned long long)__builtin_va_arg(ap,
                                                                    unsigned int);
            n = fmt_num(buf, n, cap, v, 10, 0, width, pad, 0);
            break;
        case 'x':
        case 'X':
            v = (lflag >= 2) ? __builtin_va_arg(ap, unsigned long long)
                             : (unsigned long long)__builtin_va_arg(ap,
                                                                    unsigned int);
            n = fmt_num(buf, n, cap, v, 16, *fmt == 'X' || *(fmt - 1) == 'X',
                        width, pad, 0);
            break;
        case 'p': {
            unsigned long pv = (unsigned long)__builtin_va_arg(ap, void *);
            n = fmt_putc(buf, n, cap, '0');
            n = fmt_putc(buf, n, cap, 'x');
            n = fmt_num(buf, n, cap, pv, 16, 0, 0, pad, 0);
            break;
        }
        case '%':
            n = fmt_putc(buf, n, cap, '%');
            break;
        default:
            n = fmt_putc(buf, n, cap, '?');
            break;
        }
    }
    if (cap > 0)
        buf[n < cap ? n : cap - 1] = '\0';
    return n;
}

int
ee_printf(const char *fmt, ...)
{
    char              buf[1024];
    int               n;
    __builtin_va_list ap;

    __builtin_va_start(ap, fmt);
    n = fmt_vsn(buf, sizeof(buf), fmt, ap);
    __builtin_va_end(ap);
    for (int i = 0; buf[i]; i++)
        uart_send_char(buf[i]);
    return n;
}
