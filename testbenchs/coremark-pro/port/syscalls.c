/* OPENPIF bare-metal newlib syscall stubs for CoreMark-PRO (RV64).
 *
 * - Console: bytes go to the TB's UART MMIO at 0x1000_0000.
 * - Heap:    _sbrk walks __heap_start..__heap_end from port/link.ld.
 * - Exit:    tohost (0x8000_1000) word write: code==0 -> 1 (TB pass);
 *            nonzero -> (code<<1)|1 so the harness --tohost-expect 1 fails.
 * - Time:    bm_cycle() = rdcycle (used by port/th_al.c); _gettimeofday/_times
 *            report cycles under the same nominal 1e8 ticks-per-second.
 *
 * argv is fixed at build time via -DBM_PROGNAME / -DBM_ARGV1..3.
 */
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/times.h>
#include <sys/types.h>
#include <stdio.h>
#include <errno.h>
#include <stdint.h>

#define UART_BASE 0x10000000UL
#define UART_TX   (*(volatile unsigned char *)UART_BASE)
#define TOHOST    (*(volatile unsigned int  *)0x80001000UL)

extern char __heap_start[];
extern char __heap_end[];
static char *bm_brk = __heap_start;

unsigned long long
bm_cycle(void)
{
    unsigned long long c;
    __asm__ volatile ("rdcycle %0" : "=r"(c));
    return c;
}

void bm_exit(int code) __attribute__((noreturn, used));

void
bm_exit(int code)
{
    /* bm_exit bypasses libc exit(): flush stdio buffers (newlib keeps
       stdout buffered) before the tohost word freezes the TB. */
    fflush(NULL);
    TOHOST = (code == 0) ? 1u : (unsigned int)(((unsigned)code << 1) | 1u);
    for (;;)
        ;
}

/* newlib exit() lands here (assert/abort/any libc-internal exit path);
 * without this override libgloss's HTIF _exit would write a syscall magic
 * into tohost (0x8000_1000) and the TB would misread it as the verdict. */
void _exit(int code) __attribute__((noreturn, used));

void
_exit(int code)
{
    bm_exit(code);
}

/* ---- build-time argv -------------------------------------------------- */
#ifndef BM_PROGNAME
#define BM_PROGNAME "coremark-pro"
#endif
#ifndef BM_ARGV1
#define BM_ARGV1 "-v1"
#endif
#ifdef BM_ARGV2
static char bm_a2[] = BM_ARGV2;
#else
static char bm_a2[] = "";
#endif
#ifdef BM_ARGV3
static char bm_a3[] = BM_ARGV3;
#else
static char bm_a3[] = "";
#endif
static char bm_a0[] = BM_PROGNAME;
static char bm_a1[] = BM_ARGV1;

char *bm_argv[] = { bm_a0, bm_a1, bm_a2, bm_a3 };
int   bm_argc   = 2
#ifdef BM_ARGV2
    + 1
#endif
#ifdef BM_ARGV3
    + 1
#endif
    ;

/* ---- newlib syscalls --------------------------------------------------- */
ssize_t
_write(int fd, const void *buf, size_t len)
{
    (void)fd;
    const char *p = (const char *)buf;
    for (size_t i = 0; i < len; i++)
        UART_TX = (unsigned char)p[i];
    return (ssize_t)len;
}

ssize_t
_read(int fd, void *buf, size_t len)
{
    (void)fd;
    (void)buf;
    (void)len;
    return 0; /* EOF */
}

void *
_sbrk(intptr_t incr)
{
    char    *old = bm_brk;
    char    *nw  = bm_brk + incr;

    if (nw > __heap_end || nw < __heap_start) {
        errno = ENOMEM;
        return (void *)-1;
    }
    bm_brk = nw;
    return old;
}

int
_close(int fd)
{
    (void)fd;
    return -1;
}

int
_fstat(int fd, struct stat *st)
{
    (void)fd;
    st->st_mode = S_IFCHR;
    return 0;
}

int
_isatty(int fd)
{
    (void)fd;
    return 1;
}

off_t
_lseek(int fd, off_t off, int whence)
{
    (void)fd;
    (void)off;
    (void)whence;
    errno = ESPIPE;
    return (off_t)-1;
}

int
_open(const char *path, int flags, ...)
{
    (void)path;
    (void)flags;
    errno = ENOENT;
    return -1;
}

int
_unlink(const char *path)
{
    (void)path;
    errno = ENOENT;
    return -1;
}

int
_getpid(void)
{
    return 1;
}

int
_kill(int pid, int sig)
{
    (void)pid;
    (void)sig;
    errno = EINVAL;
    return -1;
}

int
_gettimeofday(struct timeval *tv, void *tz)
{
    (void)tz;
    if (tv) {
        unsigned long long c = bm_cycle();
        tv->tv_sec  = (time_t)(c / 100000000ULL);
        tv->tv_usec = (suseconds_t)((c % 100000000ULL) / 100ULL);
    }
    return 0;
}

clock_t
_times(struct tms *t)
{
    if (t) {
        unsigned long long c = bm_cycle();
        t->tms_utime = t->tms_stime = t->tms_cutime = t->tms_cstime = (clock_t)c;
    }
    return (clock_t)bm_cycle();
}
