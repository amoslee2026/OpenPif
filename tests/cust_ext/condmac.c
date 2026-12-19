/* condmac.c — XTheadCondMov + XTheadMac end-to-end ELF test (GCC -march driven).
 *
 * The pinned 厂商 A V2.8.1 binutils (2.35) predates the final th.* mnemonics
 * (its opcode table still carries the pre-standard XTheadMac encodings), so the
 * instructions are emitted with the generic `.insn r` directive.  The image is
 * still compiled by GCC with -march=rv64gc(gcv)_xtheadcondmov_xtheadmac, and
 * the ELF arch attribute records both extensions (see run.sh).
 *
 * Encoding (custom-0 0x0b, funct3=1, funct7 = bits31:25, rd/rs1/rs2 standard):
 *   th.mula  0x10   th.muls  0x11   th.mulaw 0x12   th.mulsw 0x13
 *   th.mulah 0x14   th.mulsh 0x15   th.mveqz 0x20   th.mvnez 0x21
 *
 * Checks: normal path, boundary (±0 / INT64_MIN / INT64_MAX / -1), sign
 * combinations, condition flip, and third-source read timing (rd old value
 * produced by the immediately preceding instruction, incl. back-to-back
 * accumulator chains).
 */
typedef unsigned long u64;
typedef long          s64;

#define TOHOST (*(volatile u64 *)0x80001000UL)
#define MX_XT  0x400000UL        /* mxstatus.CUSTISAEE (bit22) */
#define MX_MM  0x8000UL          /* mxstatus.MM (bit15) */

static volatile u64 g_cause, g_tval;
static u64 g_fail;               /* failing check number (0 = all pass) */
static u64 g_nchk;

__attribute__((used, noreturn)) void trap_fail(void);

__asm__(
    ".section .text\n"
    ".p2align 2\n"
    ".globl m_trap\n"
    "m_trap:\n"
    "  csrr t0, mcause\n"
    "  csrr t1, mtval\n"
    "  la   t2, g_cause\n"
    "  sd   t0, 0(t2)\n"
    "  la   t2, g_tval\n"
    "  sd   t1, 0(t2)\n"
    "  li   t2, 2\n"
    "  bne  t0, t2, 2f\n"      /* not illegal-instruction: hard fail */
    "  csrr t0, mepc\n"
    "  addi t0, t0, 4\n"
    "  csrw mepc, t0\n"
    "  mret\n"
    "2:\n"
    "  la   t3, trap_fail\n"
    "  jr   t3\n");

__attribute__((used, noreturn)) void trap_fail(void)
{
    TOHOST = 0xDEAD0000UL | (g_tval << 32) | g_cause;
    for (;;)
        ;
}

#define CHK(cond, id)                    \
    do {                                 \
        g_nchk++;                        \
        if (!(cond) && !g_fail)          \
            g_fail = (id);               \
    } while (0)

/* ---- direct encodings; x5 = rd (also third source), x6 = rs1, x7 = rs2 ---- */
#define T_MULA   ".insn r 0x0b, 1, 0x10, x5, x6, x7\n"
#define T_MULS   ".insn r 0x0b, 1, 0x11, x5, x6, x7\n"
#define T_MULAW  ".insn r 0x0b, 1, 0x12, x5, x6, x7\n"
#define T_MULSW  ".insn r 0x0b, 1, 0x13, x5, x6, x7\n"
#define T_MULAH  ".insn r 0x0b, 1, 0x14, x5, x6, x7\n"
#define T_MULSH  ".insn r 0x0b, 1, 0x15, x5, x6, x7\n"
#define T_MVEQZ  ".insn r 0x0b, 1, 0x20, x5, x6, x7\n"
#define T_MVNEZ  ".insn r 0x0b, 1, 0x21, x5, x6, x7\n"

/* each helper: x5 := rd_old, x6 := a, x7 := b, execute, return x5 */
#define DEF1(name, insn)                                                   \
    static s64 name(s64 rd_old, s64 a, s64 b)                              \
    {                                                                      \
        s64 out;                                                           \
        __asm__ volatile("mv x5,%1\n mv x6,%2\n mv x7,%3\n" insn           \
                         "mv %0,x5\n"                                      \
                         : "=r"(out)                                       \
                         : "r"(rd_old), "r"(a), "r"(b)                     \
                         : "x5", "x6", "x7");                              \
        return out;                                                        \
    }
DEF1(run_mula,  T_MULA)
DEF1(run_muls,  T_MULS)
DEF1(run_mulaw, T_MULAW)
DEF1(run_mulsw, T_MULSW)
DEF1(run_mulah, T_MULAH)
DEF1(run_mulsh, T_MULSH)
DEF1(run_mveqz, T_MVEQZ)
DEF1(run_mvnez, T_MVNEZ)

/* reference models (independent of the RTL datapath) */
static s64 ref_mula(s64 acc, s64 a, s64 b)  { return (s64)((u64)acc + (u64)a * (u64)b); }
static s64 ref_muls(s64 acc, s64 a, s64 b)  { return (s64)((u64)acc - (u64)a * (u64)b); }
static s64 ref_mulw(s64 acc, s64 a, s64 b, int sub)
{
    s64 p = (s64)(int)a * (s64)(int)b;
    s64 s = sub ? acc - p : acc + p;
    return (s64)(int)s;                  /* sext.w of low 32 bits */
}
static s64 ref_mulh(s64 acc, s64 a, s64 b, int sub)
{
    s64 p = (s64)(short)a * (s64)(short)b;
    s64 s = sub ? acc - p : acc + p;
    return (s64)(int)s;
}
static s64 ref_mveqz(s64 rd, s64 rs1, s64 rs2) { return rs2 == 0 ? rs1 : rd; }
static s64 ref_mvnez(s64 rd, s64 rs1, s64 rs2) { return rs2 != 0 ? rs1 : rd; }

static const s64 VEC[] = {
    0, 1, -1, 2, -2, 3, -3, 7, 9,
    0x7fffffffffffffffL, (s64)0x8000000000000000UL,
    0x00000000ffffffffL, 0x0000000080000000L, 0xffffffff00000001L,
    0x0000ffffL, 0x00008000L, 0xffff8000L, 0x123456789abcdefL,
};
#define NVEC ((int)(sizeof(VEC) / sizeof(VEC[0])))

int main(void)
{
    s64 got, want;
    int i;

    /* ---- phase 0: gate off must trap (illegal instruction, cause 2) ---- */
    __asm__ volatile("la t0, m_trap\n csrw mtvec, t0" ::: "t0");
    g_cause = 0;
    g_tval  = 0xdeadbeef;
    {
        /* plain opcode 0x4033138b = th.mveqz x7,x6,x3 (encoding anchored) */
        __asm__ volatile(".word 0x4033138b" ::: "x7", "x6", "x3");
    }
    CHK(g_cause == 2, 1);                       /* cause = illegal instruction */
    CHK((u64)g_tval == 0x4033138bUL, 2);        /* mtval = original encoding */

    /* ---- phase 1: enable CUSTISAEE and read it back ---- */
    {
        u64 mx = MX_MM | MX_XT;
        __asm__ volatile("csrs mxstatus, %0\n csrr %0, mxstatus"
                         : "+r"(mx) :: "memory");
        CHK((mx & MX_XT) != 0, 3);
    }

    /* ---- phase 1b: with the gate ON neither op may trap (gap evidence) ----
     * On a core whose decode lacks these encodings the instruction is illegal
     * even with CUSTISAEE=1; the tohost payload then carries (mtval<<32)|cause
     * so the failure names the exact encoding. */
    {
        s64 dummy;
        g_cause = 0;
        __asm__ volatile("li x5, 1\n li x6, 2\n li x7, 3\n"
                         ".insn r 0x0b, 1, 0x20, x5, x6, x7\n"
                         "mv %0, x5\n" : "=r"(dummy) :: "x5", "x6", "x7");
        if (g_cause != 0) {
            TOHOST = 0xDEAD0000UL | (g_tval << 32) | (g_cause << 1) | 1;
            for (;;) ;
        }
        g_cause = 0;
        __asm__ volatile("li x5, 1\n li x6, 2\n li x7, 3\n"
                         ".insn r 0x0b, 1, 0x10, x5, x6, x7\n"
                         "mv %0, x5\n" : "=r"(dummy) :: "x5", "x6", "x7");
        if (g_cause != 0) {
            TOHOST = 0xDEAD0000UL | (g_tval << 32) | (g_cause << 1) | 1;
            for (;;) ;
        }
        CHK(dummy == 1 + 6, 4);      /* mula: 1 + 2*3 */
    }

    /* ---- phase 2: CondMov, condition flip + boundary + register aliasing --- */
    {
        struct { s64 rd, a, b, exp; } cv[] = {
            { 100,  7,      0, 7   },   /* mveqz, cond true          */
            { 100,  7,      1, 100 },   /* mveqz, cond false -> old  */
            { -1,   0,      0, 0   },   /* take zero source value    */
            { 5,    -1,     0, -1  },
            { 0x7fffffffffffffffL, (s64)0x8000000000000000UL, 0,
              (s64)0x8000000000000000UL },
            { 41,   42,    -1, 41  },   /* fail path keeps old       */
        };
        for (i = 0; i < (int)(sizeof(cv) / sizeof(cv[0])); i++) {
            got = run_mveqz(cv[i].rd, cv[i].a, cv[i].b);
            CHK(got == cv[i].exp, 10 + i);
            got = run_mvnez(cv[i].rd, cv[i].a, cv[i].b);
            want = cv[i].b != 0 ? cv[i].a : cv[i].rd;
            CHK(got == want, 20 + i);
        }
        /* rd == rs2 (condition taken from the old rd itself) */
        {
            s64 out;
            __asm__ volatile("li x5, 0x55\n mv x6, %1\n"
                             ".insn r 0x0b, 1, 0x21, x5, x6, x5\n"
                             "mv %0, x5\n" : "=r"(out) : "r"(0xabcL) : "x5", "x6");
            CHK(out == 0xabcL, 30);             /* mvnez x5,x6,x5, rs2!=0 */
            out = run_mveqz(0x77, 0x99, 0x77);
            CHK(out == 0x77, 31);
        }
    }

    /* ---- phase 3: Mac normal + boundary + sign combinations ---- */
    {
        CHK(run_mula(100, 7, 9)   == 163, 40);
        CHK(run_muls(100, 7, 9)   == 37,  41);
        CHK(run_mula((s64)0xffffffffffffffffUL, 2, 1) == 1, 42);  /* wrap */
        CHK(run_mula((s64)0x8000000000000000UL, 1, 1) ==
            (s64)0x8000000000000001UL, 43);                       /* INT64_MIN */
        CHK(run_mula(0, -1, -1) == 1, 44);
        CHK(run_muls(0, -2, 3) == 6, 45);
        /* word form: operands sext.w, result sext.w */
        CHK(run_mulaw(0x100000000L, 3, 4) == 12, 46);
        CHK(run_mulaw(0, -1, 2) == -2, 47);
        CHK(run_mulaw(0, 0xffffffffL, 2) == -2, 48);
        CHK(run_mulaw(0x7fffffffL, 1, 1) == (s64)(int)0x80000000UL, 49);
        CHK(run_mulsw(100, 3, 4) == 88, 50);
        /* half form: operands sext.h */
        CHK(run_mulah(1, 0x10003L, 4) == 13, 51);
        CHK(run_mulah(0, 0xffffL, 2) == -2, 52);
        CHK(run_mulsh(20, 3, 4) == 8, 53);
    }

    /* ---- phase 3b: consistency with the base ISA MUL ---- */
    {
        int k;
        static const s64 CV[] = { 0, 1, -1, 0x7fffffffffffffffL,
                                  (s64)0x8000000000000000UL,
                                  0x00000000ffffffffL, 0xffff8000L, 12345 };
        for (k = 0; k < (int)(sizeof(CV) / sizeof(CV[0])); k++) {
            s64 a = CV[k], b = CV[(k + 3) % 8], m, mw;
            __asm__ volatile("mul %0, %1, %2" : "=r"(m) : "r"(a), "r"(b));
            __asm__ volatile("mulw %0, %1, %2" : "=r"(mw) : "r"(a), "r"(b));
            /* mula with acc 0 is exactly MUL's low 64 bits */
            CHK(run_mula(0, a, b) == m, 54);
            /* mulaw with acc 0 is sext.w(sext.w(a) * sext.w(b)) = mulw */
            CHK(run_mulaw(0, a, b) == mw, 55);
        }
    }

    /* ---- phase 4: exhaustive small grid vs reference model ---- */
    {
        int a, b, k;
        for (a = 0; a < NVEC; a++)
        for (b = 0; b < NVEC; b++)
        for (k = 0; k < NVEC; k += 5) {
            s64 acc = VEC[k], x = VEC[a], y = VEC[b];
            CHK(run_mula(acc, x, y)  == ref_mula(acc, x, y),  60);
            CHK(run_muls(acc, x, y)  == ref_muls(acc, x, y),  61);
            CHK(run_mulaw(acc, x, y) == ref_mulw(acc, x, y, 0), 62);
            CHK(run_mulsw(acc, x, y) == ref_mulw(acc, x, y, 1), 63);
            CHK(run_mulah(acc, x, y) == ref_mulh(acc, x, y, 0), 64);
            CHK(run_mulsh(acc, x, y) == ref_mulh(acc, x, y, 1), 65);
            CHK(run_mveqz(acc, x, y) == ref_mveqz(acc, x, y), 66);
            CHK(run_mvnez(acc, x, y) == ref_mvnez(acc, x, y), 67);
        }
    }

    /* ---- phase 5: third-source timing, back-to-back chains ---- */
    {
        s64 out;
        /* (a) rd old value produced by the immediately preceding instr */
        __asm__ volatile(
            "li   x5, 100\n"
            "addi x5, x5, 1\n"                    /* producer, in flight */
            "mv   x6, %1\n"
            "mv   x7, %2\n"
            ".insn r 0x0b, 1, 0x20, x5, x6, x7\n" /* mveqz: cond false keeps 101 */
            "mv   %0, x5\n"
            : "=r"(out) : "r"(7L), "r"(1L) : "x5", "x6", "x7");
        CHK(out == 101, 70);

        /* (b) 3 consecutive accumulations: rd + 3*M */
        __asm__ volatile(
            "li x5, 1000\n mv x6, %1\n mv x7, %2\n"
            ".insn r 0x0b, 1, 0x10, x5, x6, x7\n"
            ".insn r 0x0b, 1, 0x10, x5, x6, x7\n"
            ".insn r 0x0b, 1, 0x10, x5, x6, x7\n"
            "mv %0, x5\n"
            : "=r"(out) : "r"(6L), "r"(7L) : "x5", "x6", "x7");
        CHK(out == 1126, 71);

        /* (c) mveqz result feeds the next mveqz's rd-old (src2 dependency) */
        __asm__ volatile(
            "li x5, 0x1111\n"
            "mv x6, %1\n"
            "mv x7, %2\n"
            ".insn r 0x0b, 1, 0x20, x5, x6, x7\n" /* x5 := 0xdead (cond true) */
            "li x7, 0\n"
            "li x6, 0\n"
            ".insn r 0x0b, 1, 0x20, x5, x6, x7\n" /* cond true -> x5 := x6 = 0 */
            "mv %0, x5\n"
            : "=r"(out) : "r"(0xdeadL), "r"(0L) : "x5", "x6", "x7");
        CHK(out == 0, 72);

        /* (d) mula x5,x5,x7: rd is also the multiplicand (old value) */
        __asm__ volatile(
            "li x5, 3\n mv x7, %1\n"
            ".insn r 0x0b, 1, 0x10, x5, x5, x7\n" /* 3 + 3*5 = 18 */
            "mv %0, x5\n"
            : "=r"(out) : "r"(5L) : "x5", "x7");
        CHK(out == 18, 73);

        /* (e) rd-old produced by a LOAD (w5 forward into the third-source port) */
        {
            volatile s64 mem = 0x123456789abcdef0L;
            __asm__ volatile(
                "ld   x5, 0(%1)\n"
                "li   x7, 1\n"
                ".insn r 0x0b, 1, 0x20, x5, x6, x7\n" /* mveqz, cond false */
                "mv   %0, x5\n"
                : "=r"(out) : "r"(&mem) : "x5", "x6", "x7", "memory");
            CHK(out == 0x123456789abcdef0L, 75);
        }

        /* (f) fail path of an accumulating op keeps rd when the MAC traps?
         *     not applicable (no trap) — instead check x0 as rd-old target. */
        __asm__ volatile(
            "mv x6, %1\n mv x7, %2\n"
            ".insn r 0x0b, 1, 0x20, x0, x6, x7\n" /* writes x0: discarded */
            "mv %0, x0\n" : "=r"(out) : "r"(0x55L), "r"(0L) : "x0", "x6", "x7");
        CHK(out == 0, 74);
    }

    TOHOST = g_fail ? (0xDEAD0000UL | (g_fail << 32) | 0x5a) : 1UL;
    for (;;)
        ;
    return 0;
}
