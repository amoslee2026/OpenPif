/* Synthetic branch/memory workload for model_v2.
 *
 * Not a benchmark: it exists to exercise, on a code shape that CoreMark does
 * not have, the things the structural predictor is supposed to be sensitive
 * to -- data-dependent conditional branches with near-random outcomes, an
 * indirect call through a 4-entry function-pointer table (ITTAGE/RAS), a
 * 256 KB random pointer chase (L1D misses), and RVC-dense branches that share
 * 16 B fetch blocks (the RTL TAGE indexes by block, not by PC).
 *
 * Success is signalled by writing 2 to tohost (iterations+1 convention).
 */
typedef unsigned int u32;
typedef unsigned long long u64;

#define N 32768
#define OUTER 2

static u32 tab[N];
static u64 rng = 0x243f6a8885a308d3ull;

static u32 rnd(void) {
  rng = rng * 6364136223846793005ull + 1442695040888963407ull;
  return (u32)(rng >> 33);
}

static u32 f_add(u32 v) { return v + 3; }
static u32 f_xor(u32 v) { return v ^ 0xa5a5u; }
static u32 f_mul(u32 v) { return v * 3u; }
static u32 f_sub(u32 v) { return v - 7u; }

static u32 (*const fns[4])(u32) = {f_add, f_xor, f_mul, f_sub};

int main(void) {
  volatile u32 *tohost = (volatile u32 *)0x80001000;
  u32 i, it;
  u64 sum = 0;

  for (i = 0; i < N; i++) tab[i] = rnd();

  for (it = 0; it < OUTER; it++) {
    for (i = 0; i < N; i++) {
      u32 v = tab[((i * 37u) + (it * 11u)) & (N - 1)];
      /* Two data-dependent direction branches with ~50% outcomes. */
      if (v & 1u) sum += v; else sum -= v;
      if (v > 0x80000000u) sum ^= (u64)v * 3u; else sum += 1;
      /* Random pointer chase: L1D miss stream, MSHR pressure. */
      {
        u32 *p = &tab[(v >> 11) & (N - 1)];
        sum += *p;
      }
      /* Indirect call through 4 targets: ITTAGE + RAS. */
      sum += fns[v & 3u](v);
    }
  }
  /* Keep the accumulate live (so the workload is not dead-code eliminated)
   * and never return: tohost is the only exit the harness understands. */
  if (sum == 0xdeadbeefcafe1234ull) {
    *tohost = 3;
  } else {
    *tohost = 2;
  }
  for (;;) {
  }
  return (int)sum;
}
