#!/usr/bin/env python3
"""Independent exact binary16 model of tests/zfh/zfh.c.

The program under test computes a 64-bit FNV-1a checksum over a fixed list of
Zfh operations.  This module recomputes the same checksum with exact
integer/Fraction IEEE 754-2008 arithmetic (no floats, no reuse of the Go
implementation) so that the ISS result can be trusted end to end.

Usage: python3 tests/zfh/zfh_ref.py   -> prints the 16-digit checksum
"""
from fractions import Fraction as Fr

NV, DZ, OF, UF, NX = 16, 8, 4, 2, 1
RNE = "rne"

BITS = [
    0x0001,  # smallest subnormal 2^-24
    0x03ff,  # largest subnormal
    0x0400,  # smallest normal 2^-14
    0x2e66,  # 0.1
    0x3555,  # 1/3
    0x3c00,  # 1.0
    0x3e00,  # 1.5
    0x4200,  # 3.0
    0x4900,  # 10.0
    0x7bff,  # 65504
    0x8000,  # -0
    0x7e00,  # canonical qNaN
]


def exp(b):
    return (b >> 10) & 0x1f


def mant(b):
    return b & 0x3ff


def is_nan(b):
    return exp(b) == 0x1f and mant(b) != 0


def is_snan(b):
    return is_nan(b) and not (b & 0x200)


def is_inf(b):
    return exp(b) == 0x1f and mant(b) == 0


def is_zero(b):
    return exp(b) == 0 and mant(b) == 0


def neg(b):
    return b & 0x8000 != 0


def mag(b):
    if exp(b) == 0:
        return Fr(mant(b), 1 << 24)
    return Fr(1024 + mant(b)) * Fr(2) ** (exp(b) - 25)


def val(b):
    return -mag(b) if neg(b) else mag(b)


def ilog2(v):
    e = v.numerator.bit_length() - v.denominator.bit_length()
    while Fr(2) ** e > v:
        e -= 1
    while Fr(2) ** (e + 1) <= v:
        e += 1
    return e


def isqrt(n):
    x = int(n ** 0.5)
    while x * x > n:
        x -= 1
    while (x + 1) * (x + 1) <= n:
        x += 1
    return x


def encode(negative, q, n):
    if n == 0:
        return 0x8000 if negative else 0
    if q == -24 and n < 1024:
        bits = n
    else:
        assert 1024 <= n <= 2047, (n, q)
        bits = (q + 25) << 10 | (n - 1024)
    return bits | (0x8000 if negative else 0)


def round_mag(v, mode, negative):
    """Round the exact magnitude v >= 0 to binary16."""
    if v == 0:
        return (0x8000 if negative else 0), 0
    e = ilog2(v)
    q = max(e - 10, -24)
    s = v / Fr(2) ** q
    n = s.numerator // s.denominator
    frac = s - n
    inexact = frac != 0
    up = False
    if inexact:
        if mode == "rne":
            up = frac > Fr(1, 2) or (frac == Fr(1, 2) and n % 2 == 1)
        elif mode == "rmm":
            up = frac >= Fr(1, 2)
        elif mode == "rup":
            up = not negative
        elif mode == "rdn":
            up = negative
    if up:
        n += 1
    if n > 2047:
        n >>= 1
        q += 1
    if n > 2047 or q + 10 > 15:
        return (0x8000 if negative else 0) | 0x7c00, OF | NX
    flags = NX if inexact else 0
    if n == 0 or (q == -24 and n < 1024):
        if inexact:
            flags |= UF | NX
        return encode(negative, q, n), flags
    return encode(negative, q, n), flags


def round_sqrt(x, mode):
    if x == 0:
        return 0, 0
    e = ilog2(x) // 2
    while Fr(2) ** (2 * e) > x:
        e -= 1
    while Fr(2) ** (2 * e + 2) <= x:
        e += 1
    q = max(e - 10, -24)
    m = x / Fr(2) ** (2 * q)
    n = isqrt(m.numerator // m.denominator)
    thr = Fr(2 * n + 1, 2) ** 2
    inexact = n * n != m
    up = False
    if inexact:
        if mode == "rne":
            up = m > thr or (m == thr and n % 2 == 1)
        elif mode == "rmm":
            up = m >= thr
        elif mode == "rup":
            up = True
    if up:
        n += 1
    if n > 2047:
        n >>= 1
        q += 1
    if n > 2047 or q + 10 > 15:
        return 0x7c00, OF | NX
    flags = NX if inexact else 0
    if n == 0 or (q == -24 and n < 1024):
        if inexact:
            flags |= UF | NX
        return encode(False, q, n), flags
    return encode(False, q, n), flags


def add(a, b, mode=RNE):
    flags = 0
    if is_snan(a) or is_snan(b):
        flags |= NV
    if is_nan(a) or is_nan(b):
        return 0x7e00, flags
    if is_inf(a) and is_inf(b):
        if neg(a) != neg(b):
            return 0x7e00, flags | NV
        return a, flags
    if is_inf(a):
        return a, flags
    if is_inf(b):
        return b, flags
    x = val(a) + val(b)
    if x == 0:
        if is_zero(a) and is_zero(b):
            if neg(a) == neg(b):
                return (0x8000 if neg(a) else 0), flags
            return (0x8000 if mode == "rdn" else 0), flags
        return (0x8000 if mode == "rdn" else 0), flags
    bits, fl = round_mag(abs(x), mode, x < 0)
    return bits, flags | fl


def mul(a, b, mode=RNE):
    flags = 0
    if is_snan(a) or is_snan(b):
        flags |= NV
    n = neg(a) != neg(b)
    if (is_inf(a) and is_zero(b)) or (is_zero(a) and is_inf(b)):
        return 0x7e00, flags | NV
    if is_nan(a) or is_nan(b):
        return 0x7e00, flags
    if is_inf(a) or is_inf(b):
        return (0x8000 if n else 0) | 0x7c00, flags
    if is_zero(a) or is_zero(b):
        return 0x8000 if n else 0, flags
    bits, fl = round_mag(mag(a) * mag(b), mode, n)
    return bits, flags | fl


def div(a, b, mode=RNE):
    flags = 0
    if is_snan(a) or is_snan(b):
        flags |= NV
    n = neg(a) != neg(b)
    if is_nan(a) or is_nan(b):
        return 0x7e00, flags
    if (is_inf(a) and is_inf(b)) or (is_zero(a) and is_zero(b)):
        return 0x7e00, flags | NV
    if is_inf(a):
        return (0x8000 if n else 0) | 0x7c00, flags
    if is_zero(b):
        return (0x8000 if n else 0) | 0x7c00, flags | DZ
    if is_inf(b) or is_zero(a):
        return 0x8000 if n else 0, flags
    bits, fl = round_mag(mag(a) / mag(b), mode, n)
    return bits, flags | fl


def sqrt(a, mode=RNE):
    flags = 0
    if is_snan(a):
        flags |= NV
    if is_nan(a):
        return 0x7e00, flags
    if neg(a) and not is_zero(a):
        return 0x7e00, flags | NV
    if is_zero(a):
        return a, flags
    if is_inf(a):
        return 0x7c00, flags
    bits, fl = round_sqrt(mag(a), mode)
    return bits, flags | fl


def fma(a, b, c, mode=RNE):
    """fmadd.h: a*b + c with a single rounding."""
    flags = 0
    if is_snan(a) or is_snan(b) or is_snan(c):
        flags |= NV
    if (is_inf(a) and is_zero(b)) or (is_zero(a) and is_inf(b)):
        return 0x7e00, flags | NV
    if is_nan(a) or is_nan(b) or is_nan(c):
        return 0x7e00, flags
    pn = neg(a) != neg(b)
    if is_inf(a) or is_inf(b):
        if is_inf(c) and neg(c) != pn:
            return 0x7e00, flags | NV
        return (0x8000 if pn else 0) | 0x7c00, flags
    if is_inf(c):
        return c, flags
    p = Fr(0) if (is_zero(a) or is_zero(b)) else mag(a) * mag(b)
    if pn:
        p = -p
    x = p + val(c)
    if x == 0:
        if (is_zero(a) or is_zero(b)) and is_zero(c):
            if pn == neg(c):
                return (0x8000 if pn else 0), flags
            return (0x8000 if mode == "rdn" else 0), flags
        return (0x8000 if mode == "rdn" else 0), flags
    bits, fl = round_mag(abs(x), mode, x < 0)
    return bits, flags | fl


def fmin(a, b):
    flags = 0
    if is_snan(a) or is_snan(b):
        flags |= NV
    if is_nan(a) and is_nan(b):
        return 0x7e00, flags
    if is_nan(a):
        return b, flags
    if is_nan(b):
        return a, flags
    if is_zero(a) and is_zero(b):
        return (0x8000 if (neg(a) or neg(b)) else 0), flags
    return (a if val(a) <= val(b) else b), flags


def fmax(a, b):
    flags = 0
    if is_snan(a) or is_snan(b):
        flags |= NV
    if is_nan(a) and is_nan(b):
        return 0x7e00, flags
    if is_nan(a):
        return b, flags
    if is_nan(b):
        return a, flags
    if is_zero(a) and is_zero(b):
        return (0x8000 if (neg(a) and neg(b)) else 0), flags
    return (a if val(a) >= val(b) else b), flags


def cvt_w_h(a, mode=RNE):
    """fcvt.w.h: half -> signed 32-bit, sign-extended to XLEN."""
    flags = 0
    if is_snan(a):
        flags |= NV
    mx, mn = (1 << 31) - 1, -(1 << 31)
    if is_nan(a):
        n = mx
        flags |= NV
    elif is_inf(a):
        n = mn if neg(a) else mx
        flags |= NV
    elif is_zero(a):
        n, flags = 0, flags
    else:
        x = mag(a)
        k = x.numerator // x.denominator
        frac = x - k
        inexact = frac != 0
        up = False
        if inexact:
            if mode == "rne":
                up = frac > Fr(1, 2) or (frac == Fr(1, 2) and k % 2 == 1)
            elif mode == "rmm":
                up = frac >= Fr(1, 2)
            elif mode == "rup":
                up = not neg(a)
            elif mode == "rdn":
                up = neg(a)
        if up:
            k += 1
        n = -k if neg(a) else k
        if n < mn:
            n, flags = mn, flags | NV
        elif n > mx:
            n, flags = mx, flags | NV
        elif inexact:
            flags |= NX
    n = ((n & 0xffffffff) ^ 0x80000000) - 0x80000000
    return n & 0xffffffffffffffff, flags


def cvt_h_w(v, mode=RNE):
    """fcvt.h.w: signed 32-bit -> half."""
    if v == 0:
        return 0, 0
    negative = v < 0
    bits, fl = round_mag(Fr(abs(v)), mode, negative)
    return bits, fl


def fclass(a):
    if is_nan(a):
        return 1 << (8 if is_snan(a) else 9)
    if is_inf(a):
        return 1 << (0 if neg(a) else 7)
    if is_zero(a):
        return 1 << (3 if neg(a) else 4)
    if exp(a) == 0:
        return 1 << (2 if neg(a) else 5)
    return 1 << (1 if neg(a) else 6)


def fcmp(op, a, b):
    """op is 0: ==, 1: <, 2: <= (C semantics, RISC-V flags)."""
    nan = is_nan(a) or is_nan(b)
    flags = 0
    if is_snan(a) or is_snan(b) or (nan and op != 0):
        flags |= NV
    if nan:
        return 0, flags
    x, y = val(a), val(b)
    if op == 0:
        return (1 if x == y else 0), flags
    if op == 1:
        return (1 if x < y else 0), flags
    return (1 if x <= y else 0), flags


def main():
    acc = 1469598103934665603
    mask = (1 << 64) - 1
    nin = len(BITS)
    for i in range(nin):
        a = BITS[i]
        b = BITS[(i + 1) % nin]
        c = BITS[(i + 2) % nin]
        flags = 0
        for bits, fl in (
            add(a, b), add(a, b ^ 0x8000), mul(a, b), div(a, b),
            sqrt(a), fma(a, b, c), fmin(a, b), fmax(a, b),
            (a ^ 0x8000, 0),  # -a
        ):
            acc = ((acc ^ bits) * 1099511628211) & mask
            flags |= fl
        ai, fl = cvt_w_h(a)
        acc = ((acc ^ (ai & 0xffffffff)) * 1099511628211) & mask
        flags |= fl
        i32 = ((ai & 0xffffffff) ^ 0x80000000) - 0x80000000
        back, fl = cvt_h_w(i32)
        acc = ((acc ^ back) * 1099511628211) & mask
        flags |= fl
        acc = ((acc ^ fclass(a)) * 1099511628211) & mask
        cmpf = 0
        for op in (0, 1, 2):
            r, fl = fcmp(op, a, b)
            cmpf |= r << op
            flags |= fl
        acc = ((acc ^ cmpf) * 1099511628211) & mask
        acc = ((acc ^ (flags & 0x1f)) * 1099511628211) & mask
    return acc


if __name__ == "__main__":
    print("%016x" % main())
