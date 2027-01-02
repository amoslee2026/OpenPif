/* Named floating-point argument/return ABI probe (static check only).
 *
 * The object code shows the ABI class without any newlib noise:
 *   -mabi=lp64  : arguments and result travel in integer registers, calls to
 *                 __adddf3/__divdf3; the object contains no FP-register
 *                 instruction at all.
 *   -mabi=lp64d : arguments arrive in fa0-fa7 (spilling the rest with fsd),
 *                 the result returns in fa0.
 * Only the object file is inspected; this program is never linked or run.
 */
double fp_args(double a, double b, double c, double d, double e, double f,
               double g, double h, double i, double j) {
    return a + b + c + d + e + f + g + h + i + j;
}

double fp_mix(long x, double y) { return (double)x + y; }
