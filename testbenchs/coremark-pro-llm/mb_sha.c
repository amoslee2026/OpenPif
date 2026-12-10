/* mb_sha.c -- cycle micro-benchmark for the SHA-256 block-compression kernel.
 *
 * Hashing 64*NBLK bytes through the public sha2() entry point measures the
 * compression loop (plus one call per block), so the C and asm variants are
 * compared apples-to-apples on the same API.  cycles/block is what the full
 * sha-test workload spends ~all of its time in.
 *
 *   build: build.sh mb   ->  mb-sha.elf (NBLK from -DMB_NBLK, default 512)
 *   run:   run_mb.sh <elf>   (RTL; a few minutes)
 */
#include <stdint.h>
#include <stdio.h>

extern unsigned long long bm_cycle(void);
extern void bm_exit(int code);
extern void sha2(unsigned char *data, unsigned int length, unsigned char *digest);

#ifndef MB_NBLK
#define MB_NBLK 512
#endif

static unsigned char buf[64 * MB_NBLK];
static unsigned char digest[32];

int
main(void)
{
    unsigned long long t0, t1, d;
    int i;

    for (i = 0; i < (int)sizeof buf; i++)
        buf[i] = (unsigned char)(i * 7 + 3);

    t0 = bm_cycle();
    sha2(buf, (unsigned int)sizeof buf, digest);
    t1 = bm_cycle();
    d = t1 - t0;

    printf("MB blocks=%d cycles=%llu cycles_per_block=%llu digest0=%02x%02x%02x%02x\n",
           (int)MB_NBLK, d, d / MB_NBLK, digest[0], digest[1], digest[2], digest[3]);
    bm_exit(0);
    return 0;
}
