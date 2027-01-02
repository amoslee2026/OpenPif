/* Minimal newlib system-call layer for the tests/toolchain matrix.
 *
 * The matrix links real newlib (libc + libm) so that the toolchain's default
 * multilib is exercised, not just freestanding user code.  Output goes to the
 * model's UART; a successful program writes tohost = 1, which is also what the
 * functional ISS treats as a normal pass termination.
 */
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/stat.h>

#define UART ((volatile unsigned char *)0x10000000UL)
#define TOHOST ((volatile uint64_t *)0x80001000UL)

static unsigned char heap[1 << 20];
static size_t heap_used;

void *_sbrk(ptrdiff_t incr) {
    if (incr < 0 || heap_used + (size_t)incr > sizeof(heap)) {
        errno = ENOMEM;
        return (void *)-1;
    }
    void *p = heap + heap_used;
    heap_used += (size_t)incr;
    return p;
}

int _write(int fd, const void *buf, size_t len) {
    (void)fd;
    const unsigned char *p = buf;
    for (size_t i = 0; i < len; i++) *UART = p[i];
    return (int)len;
}

int _read(int fd, void *buf, size_t len) {
    (void)fd;
    (void)buf;
    (void)len;
    return 0;
}

int _close(int fd) {
    (void)fd;
    return -1;
}

int _fstat(int fd, struct stat *st) {
    (void)fd;
    st->st_mode = S_IFCHR;
    return 0;
}

int _isatty(int fd) {
    (void)fd;
    return 1;
}

int _lseek(int fd, long off, int whence) {
    (void)fd;
    (void)off;
    (void)whence;
    return 0;
}

void _exit(int code) {
    *TOHOST = (uint64_t)(0x100 | code);
    for (;;) {
    }
}

int _getpid(void) { return 1; }

int _kill(int pid, int sig) {
    (void)pid;
    (void)sig;
    return -1;
}
