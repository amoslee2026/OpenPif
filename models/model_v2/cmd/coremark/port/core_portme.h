/*
 * CoreMark port for the OPENPIF cycle model / RTL testbench.
 *
 * Bare-metal RV64IMA+C, no libc, no floating point.  Console output is a
 * memory mapped UART (byte write to 0x1000_0000) which the model drains into
 * its stdout buffer.  Completion is signalled through `tohost`
 * (0x8000_1000) using the same convention as the RTL testbench:
 * iterations+1 == pass, 0 == fail.
 *
 * MEM_STATIC keeps the CoreMark working set in .bss so the run does not
 * depend on stack layout.  MAIN_HAS_NOARGC makes core_main() use the
 * compile-time seed volatiles (2K performance run: seed1=seed2=0, seed3=0x66).
 */
#ifndef CORE_PORTME_H
#define CORE_PORTME_H

#include <stddef.h>

/************************/
/* Data types and settings */
/************************/
#ifndef HAS_FLOAT
#define HAS_FLOAT 0
#endif
#ifndef HAS_TIME_H
#define HAS_TIME_H 0
#endif
#ifndef USE_CLOCK
#define USE_CLOCK 0
#endif
#ifndef HAS_STDIO
#define HAS_STDIO 0
#endif
#ifndef HAS_PRINTF
#define HAS_PRINTF 0
#endif

#ifndef COMPILER_VERSION
#define COMPILER_VERSION "GCC " __VERSION__
#endif
#ifndef COMPILER_FLAGS
#ifndef FLAGS_STR
#define FLAGS_STR "rv64imac -O2 -funroll-loops"
#endif
#define COMPILER_FLAGS FLAGS_STR
#endif
#ifndef MEM_LOCATION
#define MEM_LOCATION "STATIC"
#endif

typedef signed short   ee_s16;
typedef unsigned short ee_u16;
typedef signed int     ee_s32;
typedef unsigned int   ee_u32;
typedef unsigned char  ee_u8;
typedef double         ee_f32;
typedef unsigned long  ee_ptr_int;
typedef size_t         ee_size_t;

#define NULL ((void *)0)

#define align_mem(x) (void *)(4 + (((ee_ptr_int)(x)-1) & ~3))

/* Optional overrides (used to run the same program under spike, where
 * 0x1000_0000 is a device): -DUART_BASE=0x81000000 */
#ifndef UART_BASE
#define UART_BASE 0x10000000UL
#endif

/* 64-bit free running cycle counter (rdcycle) */
typedef unsigned long CORETIMETYPE;
typedef unsigned long CORE_TICKS;

/* 1 MHz effective tick: the model's architectural clock is 1 GHz in the
 * cycle-accuracy sense, but CoreMark's "must run >= 10 s" legality guard is
 * meaningless for a deterministic ISS run, so the harness clock is scaled
 * (EE_TICKS_PER_SEC below).  The reported score is CoreMark/MHz computed
 * from the model's real cycle count, never from this clock. */
#define EE_TICKS_PER_SEC 1000UL

#ifndef SEED_METHOD
#define SEED_METHOD SEED_VOLATILE
#endif
#ifndef MEM_METHOD
#define MEM_METHOD MEM_STATIC
#endif
#ifndef MULTITHREAD
#define MULTITHREAD 1
#define USE_PTHREAD 0
#define USE_FORK    0
#define USE_SOCKET  0
#endif
#ifndef MAIN_HAS_NOARGC
#define MAIN_HAS_NOARGC 1
#endif
#ifndef MAIN_HAS_NORETURN
#define MAIN_HAS_NORETURN 0
#endif

extern ee_u32 default_num_contexts;

typedef struct CORE_PORTABLE_S
{
    ee_u8 portable_id;
} core_portable;

void portable_init(core_portable *p, int *argc, char *argv[]);
void portable_fini(core_portable *p);

#if !defined(PROFILE_RUN) && !defined(PERFORMANCE_RUN) \
    && !defined(VALIDATION_RUN)
#if (TOTAL_DATA_SIZE == 1200)
#define PROFILE_RUN 1
#elif (TOTAL_DATA_SIZE == 2000)
#define PERFORMANCE_RUN 1
#else
#define VALIDATION_RUN 1
#endif
#endif

int ee_printf(const char *fmt, ...);

#endif /* CORE_PORTME_H */
