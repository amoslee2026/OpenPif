/* suite_main.c -- merged CoreMark-PRO suite (EXPLORATORY, non-official shape).
 *
 * The official CoreMark-PRO score is computed from nine separately built
 * workload binaries; this merged binary exists only so the LLM-optimized
 * variant can be shipped/validated as one ELF.  Cycle numbers for the score
 * are taken from the per-workload ELFs, not from this binary.
 *
 * Each workload main is compiled with -Dmain=wl_<tag>_main and gets the same
 * argv the per-workload perf tags embed (-i1 -v0, ITERS=1).
 *
 * -DSUITE_PROBE shrinks every data set (sha 128 B, lin n=20, parser 414 B) so
 * the whole suite can be exercised end-to-end in a few million cycles; the
 * self-check (Done / ERRORS) is the same code path, only smaller inputs.
 */
extern int wl_sha_main(int argc, char *argv[]);
extern int wl_lin_main(int argc, char *argv[]);
extern int wl_par_main(int argc, char *argv[]);

static char a0[] = "coremark-pro";
static char sha1[] = "-i1", sha2[] = "-v0";
static char lin1[] = "-i1", lin2[] = "-v0";
static char par1[] = "-i1", par2[] = "-v0";

#ifdef SUITE_PROBE
static char sha3[] = "-D=-i2";     /* preset[2]: 128-byte message    */
static char lin3[] = "-D=-n20";    /* 20x20 matrix instead of 100x100 */
static char par3[] = "-D=-i2";     /* preset[2]: 414-byte XML        */
static char *argv_sha[] = { a0, sha1, sha2, sha3 };
static char *argv_lin[] = { a0, lin1, lin2, lin3 };
static char *argv_par[] = { a0, par1, par2, par3 };
#define ARGC 4
#else
static char *argv_sha[] = { a0, sha1, sha2 };
static char *argv_lin[] = { a0, lin1, lin2 };
static char *argv_par[] = { a0, par1, par2 };
#define ARGC 3
#endif

int
main(void)
{
    wl_sha_main(ARGC, argv_sha);
    wl_lin_main(ARGC, argv_lin);
    wl_par_main(ARGC, argv_par);
    return 0;
}
