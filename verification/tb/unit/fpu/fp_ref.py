#!/usr/bin/env python3
"""fp_ref.py — 独立 IEEE-754 参考模型（H/BF16/S/D、5 种舍入、fflags）

用途
  为 `verification/tb/unit/fpu/` 生成期望值。**不读 RTL、不读生成核、不复用 rtl/gen 的模型**：
  只用 Python 的有理数（`fractions.Fraction`）实现精确算术 + 一次舍入，因此可以
  独立判断 RTL 的正确性（而不是「用被测对象证明被测对象」）。

覆盖
  add/sub、mul、fma（4 种符号组合）、div、sqrt、H/BF16/S/D 互转、int→FP、FP→int、
  min/max、sgnj*、cmp、fclass、fmv 位搬移；以及 NV/DZ/OF/UF/NX 与规范 NaN。

约定（与 spec/design/microarch/fpu_vector.md §3.3 一致）
  - NaN 结果统一规范 qNaN；只有 sNaN 输入或非法运算置 NV。
  - UF = 结果 tiny（换算后小于 2^emin）且不精确；OF = 结果溢出（≥2^(emax+1)）。
  - 有符号零：精确零和的符号按 IEEE（RNE/RUP→+0，RTZ/RDN→−0，两个同号零保持）。
  - 窄格式操作数（half/bf16 高 48 位、single 高 32 位）填充区非全 1 时读作该格式
    规范 qNaN（RISC-V F §11.3 装箱规则），不置 NV。

自检
  `python3 fp_ref.py` 会用 Python 原生 float（binary64、RNE）与 `struct` 的
  binary16/binary32 交叉验证本模型在随机向量上的结果，作为「独立脚本」的第一层证据。
"""

import math
import random
import struct
from fractions import Fraction

RNE, RTZ, RDN, RUP, RMM = 0, 1, 2, 3, 4


class Fmt:
    def __init__(self, name, exp_w, sig_w):
        self.name = name
        self.exp_w = exp_w
        self.sig_w = sig_w
        self.p = sig_w + 1              # 含隐藏位的有效位数
        self.bias = (1 << (exp_w - 1)) - 1
        self.emin = 1 - self.bias
        self.emax = self.bias
        self.width = 1 + exp_w + sig_w

    def __repr__(self):
        return self.name


H = Fmt("h", 5, 10)
BF = Fmt("bf", 8, 7)     # bfloat16：FXCR.BP16=1 时 16 bit 操作数的解释（D-MAS-BE-23）
S = Fmt("s", 8, 23)
D = Fmt("d", 11, 52)
FMT = {"h": H, "bf": BF, "s": S, "d": D}
# 16 bit 容器（共享装箱规则与「未装箱 ⇒ 规范 qNaN」）：规范 qNaN 各自不同
NARROW16 = (H, BF)
NARROW32 = (S,)


def pow2(e):
    return Fraction(1 << e) if e >= 0 else Fraction(1, 1 << (-e))


# ---------------------------------------------------------------- 编码/解码
def enc_zero(f, sign):
    return (sign << (f.width - 1))


def enc_inf(f, sign):
    return (sign << (f.width - 1)) | (((1 << f.exp_w) - 1) << f.sig_w)


def enc_qnan(f):
    return (((1 << f.exp_w) - 1) << f.sig_w) | (1 << (f.sig_w - 1))


def enc_max(f, sign):
    return ((sign << (f.width - 1)) | (((1 << f.exp_w) - 2) << f.sig_w)
            | ((1 << f.sig_w) - 1))


def is_boxed_h(bits):
    return (bits >> 16) == 0xFFFF_FFFF_FFFF


def is_boxed_s(bits):
    return (bits >> 32) == 0xFFFF_FFFF


def is_boxed(f, bits):
    if f in NARROW16:
        return is_boxed_h(bits)
    if f in NARROW32:
        return is_boxed_s(bits)
    return True


def decode(f, bits):
    """→ (kind, sign, value, snan)；kind ∈ {nan, inf, zero, num}。"""
    if not is_boxed(f, bits):
        return ("nan", 0, None, False)   # 未装箱 ⇒ 该格式规范 qNaN（quiet）
    bits &= (1 << f.width) - 1
    sign = (bits >> (f.width - 1)) & 1
    exp = (bits >> f.sig_w) & ((1 << f.exp_w) - 1)
    frac = bits & ((1 << f.sig_w) - 1)
    if exp == (1 << f.exp_w) - 1:
        if frac:
            return ("nan", sign, None, (frac >> (f.sig_w - 1)) == 0)
        return ("inf", sign, None, False)
    if exp == 0:
        if frac == 0:
            return ("zero", sign, Fraction(0), False)
        m, e_q = frac, f.emin - (f.p - 1)
    else:
        m, e_q = (1 << f.sig_w) | frac, exp - f.bias - f.sig_w
    v = Fraction(m) * pow2(e_q)
    return ("num", sign, -v if sign else v, False)


def encode(f, sign, m, e_q):
    """m·2^e_q（m > 0，已量化）→ 位模式。"""
    if m < (1 << (f.p - 1)):          # subnormal：指数域 0
        return (sign << (f.width - 1)) | (m & ((1 << f.sig_w) - 1))
    e = e_q + f.p - 1
    biased = e + f.bias
    assert 1 <= biased < (1 << f.exp_w) - 1, (f, sign, m, e_q)
    frac = m - (1 << (f.p - 1))
    return (sign << (f.width - 1)) | (biased << f.sig_w) | frac


def ilog2(a):
    """floor(log2(a))，a 为 Fraction > 0。"""
    n, d = a.numerator, a.denominator
    e = n.bit_length() - d.bit_length()
    if Fraction(n) < Fraction(d) * pow2(e):
        e -= 1
    while Fraction(n) >= Fraction(d) * pow2(e + 1):
        e += 1
    return e


# ---------------------------------------------------------------- 舍入
def round_int(q, rm, sign):
    """正有理数 q 舍入到整数；rm 的方向按**有符号值**解释（sign 为符号位）。"""
    n, d = q.numerator, q.denominator
    i, rem = divmod(n, d)
    if rem == 0:
        return i
    up = False
    if rm == RNE:
        twice = 2 * rem
        up = (twice > d) or (twice == d and (i & 1) == 1)
    elif rm == RTZ:
        up = False
    elif rm == RDN:
        up = bool(sign)
    elif rm == RUP:
        up = not sign
    else:                              # RMM
        up = (2 * rem) >= d
    return i + (1 if up else 0)


def round_value(f, x, rm):
    """有符号精确值 x（Fraction）→ 目标格式位模式 + 标志集合。"""
    flags = set()
    sign = 1 if x < 0 else 0
    a = -x if sign else x
    if a == 0:
        return enc_zero(f, sign), flags
    e = ilog2(a)
    e_q = max(e, f.emin) - (f.p - 1)
    m = round_int(a / pow2(e_q), rm, sign)
    if m >= (1 << f.p):
        m >>= 1
        e_q += 1
    val = Fraction(m) * pow2(e_q)
    if val != a:
        flags.add("NX")
    if val >= pow2(f.emax + 1):
        flags.add("OF")
        flags.add("NX")            # IEEE 754 / RISC-V：溢出同时置 NX（生成核口径一致）
        to_inf = (rm in (RNE, RMM)) or (rm == RUP and not sign) or (rm == RDN and sign)
        return (enc_inf(f, sign) if to_inf else enc_max(f, sign)), flags
    if val < pow2(f.emin) and val != a:
        flags.add("UF")
    return encode(f, sign, m, e_q), flags


# ---------------------------------------------------------------- 算术
def _nan_result(f, ops, extra_nv=False):
    nv = extra_nv or any(o[3] for o in ops)
    return enc_qnan(f), ({"NV"} if nv else set())


def fp_add(f, a, b, rm, sub=False):
    ka, sa, va, na = decode(f, a)
    kb, sb, vb, nb = decode(f, b)
    if sub:
        sb ^= 1
        vb = None if vb is None else -vb
    if ka == "nan" or kb == "nan":
        return _nan_result(f, [(ka, sa, va, na), (kb, sb, vb, nb)])
    if ka == "inf" or kb == "inf":
        if ka == "inf" and kb == "inf":
            if sa != sb:
                return enc_qnan(f), {"NV"}
            return enc_inf(f, sa), set()
        return enc_inf(f, sa if ka == "inf" else sb), set()
    s = va + vb
    if s == 0:
        both_zero = (ka == "zero") and (kb == "zero")
        # IEEE 754 6.3：完全相消（含异号零相加）得 +0，仅 RDN 得 -0；
        # 同号零相加保留该符号（-0 + -0 = -0）。
        if both_zero and sa == sb:
            sign = sa
        else:
            sign = 1 if rm == RDN else 0
        return enc_zero(f, sign), set()
    return round_value(f, s, rm)


def fp_mul(f, a, b, rm):
    ka, sa, va, na = decode(f, a)
    kb, sb, vb, nb = decode(f, b)
    if ka == "nan" or kb == "nan":
        return _nan_result(f, [(ka, sa, va, na), (kb, sb, vb, nb)])
    sign = sa ^ sb
    if (ka == "inf" and kb == "zero") or (ka == "zero" and kb == "inf"):
        return enc_qnan(f), {"NV"}
    if ka == "inf" or kb == "inf":
        return enc_inf(f, sign), set()
    if ka == "zero" or kb == "zero":
        return enc_zero(f, sign), set()
    return round_value(f, va * vb, rm)


def fp_fma(f, a, b, c, rm, neg_prod=False, neg_add=False):
    ka, sa, va, na = decode(f, a)
    kb, sb, vb, nb = decode(f, b)
    kc, sc, vc, nc = decode(f, c)
    if neg_prod:
        sa ^= 1
        va = -va if va is not None else None
    if neg_add:
        sc ^= 1
        vc = -vc if vc is not None else None
    if "nan" in (ka, kb, kc):
        return _nan_result(f, [(ka, sa, va, na), (kb, sb, vb, nb), (kc, sc, vc, nc)])
    if (ka == "zero" and kb == "inf") or (ka == "inf" and kb == "zero"):
        return enc_qnan(f), {"NV"}
    psign = sa ^ sb
    if ka == "inf" or kb == "inf":
        if kc == "inf" and sc != psign:
            return enc_qnan(f), {"NV"}
        return enc_inf(f, psign), set()
    if kc == "inf":
        return enc_inf(f, sc), set()
    prod = (va if va is not None else Fraction(0)) * (vb if vb is not None else Fraction(0))
    s = prod + (vc if vc is not None else Fraction(0))
    if s == 0:
        both_zero = (prod == 0) and (kc == "zero")
        if both_zero and psign == sc:
            sign = psign
        else:
            sign = 1 if rm == RDN else 0
        return enc_zero(f, sign), set()
    return round_value(f, s, rm)


def fp_div(f, a, b, rm):
    ka, sa, va, na = decode(f, a)
    kb, sb, vb, nb = decode(f, b)
    if ka == "nan" or kb == "nan":
        return _nan_result(f, [(ka, sa, va, na), (kb, sb, vb, nb)])
    sign = sa ^ sb
    if (ka == "zero" and kb == "zero") or (ka == "inf" and kb == "inf"):
        return enc_qnan(f), {"NV"}
    if kb == "zero":
        return enc_inf(f, sign), {"DZ"}
    if ka == "inf":
        return enc_inf(f, sign), set()
    if kb == "inf":
        return enc_zero(f, sign), set()
    if ka == "zero":
        return enc_zero(f, sign), set()
    return round_value(f, va / vb, rm)


def isqrt(n):
    """整数平方根（Newton，向下取整）——避免依赖 Python 3.8 的 math.isqrt。"""
    if n < 2:
        return n
    x = 1 << ((n.bit_length() + 1) // 2)
    while True:
        y = (x + n // x) // 2
        if y >= x:
            return x
        x = y


def _isqrt_round(f, a, rm):
    """a > 0 的有理数，返回 sqrt(a) 按 rm 舍入到 f 的位模式 + 标志。"""
    e = ilog2(a) // 2                      # floor(log2(sqrt(a)))
    while pow2(2 * e) > a:
        e -= 1
    while pow2(2 * (e + 1)) <= a:
        e += 1
    e_q = max(e, f.emin) - (f.p - 1)
    # R = a / 4^e_q；k = floor(sqrt(R))，k² 与 R 的比较给出 guard/sticky
    r = a / pow2(2 * e_q)
    k = isqrt(r.numerator // r.denominator)
    if Fraction(k * k) > r:                # 理论上不会发生，保险
        k -= 1
    lo, hi = Fraction(k * k), Fraction((k + 1) * (k + 1))
    inexact = (r != lo)
    if inexact:
        d_lo, d_hi = r - lo, hi - r
        if rm == RNE:
            if d_hi < d_lo:
                k += 1
            elif d_hi == d_lo and (k & 1):
                k += 1
        elif rm == RTZ:
            pass
        elif rm == RUP:
            k += 1
        elif rm == RDN:
            pass
        else:                              # RMM
            if d_hi <= d_lo:
                k += 1
    flags = set()
    if inexact:
        flags.add("NX")
    if k >= (1 << f.p):
        k >>= 1
        e_q += 1
    val_sq = Fraction(k * k) * pow2(2 * e_q)
    if val_sq > a:
        # 只用于 tiny 判定，取值方向无关
        pass
    if k == 0:
        return enc_zero(f, 0), flags
    if ilog2(Fraction(k) * pow2(e_q)) > f.emax:
        flags.add("OF")
        flags.add("NX")
        return (enc_inf(f, 0) if rm in (RNE, RMM, RUP) else enc_max(f, 0)), flags
    if Fraction(k) * pow2(e_q) < pow2(f.emin):
        flags.add("UF")
    return encode(f, 0, k, e_q), flags


def fp_sqrt(f, a, rm):
    ka, sa, va, na = decode(f, a)
    if ka == "nan":
        return enc_qnan(f), ({"NV"} if na else set())
    if ka == "zero":
        return enc_zero(f, sa), set()
    if sa:
        return enc_qnan(f), {"NV"}
    if ka == "inf":
        return enc_inf(f, 0), set()
    return _isqrt_round(f, va, rm)


# ---------------------------------------------------------------- 比较/选择
def _ordval(kind, sign, val):
    """把 (kind, sign, value) 映射成全序可比值（±inf 用 float 的无穷）。"""
    if kind == "inf":
        return float("-inf") if sign else float("inf")
    return val


def fp_cmp(f, a, b, sel):
    """sel: 0 eq, 1 lt, 2 le → 1/0；NaN ⇒ 0。

    NV：F §11.6 —— **FEQ 只有 sNaN 置 NV**（quiet NaN 参与比较不报非法），
    FLT/FLE 是任一 NaN 置 NV。"""
    ka, sa, va, na = decode(f, a)
    kb, sb, vb, nb = decode(f, b)
    if sel == 0:
        nv = {"NV"} if (na or nb) else set()
    else:
        nv = {"NV"} if (ka == "nan" or kb == "nan") else set()
    if ka == "nan" or kb == "nan":
        return 0, nv
    va, vb = _ordval(ka, sa, va), _ordval(kb, sb, vb)
    eq = (va == vb)
    lt = va < vb
    if sel == 0:
        return int(eq), nv
    if sel == 1:
        return int(lt), nv
    return int(lt or eq), nv


def fp_minmax(f, a, b, is_max):
    ka, sa, va, na = decode(f, a)
    kb, sb, vb, nb = decode(f, b)
    nv = {"NV"} if (na or nb) else set()
    if ka == "nan" and kb == "nan":
        return enc_qnan(f), nv
    if ka == "nan":
        return (b & ((1 << f.width) - 1)), nv
    if kb == "nan":
        return (a & ((1 << f.width) - 1)), nv
    va, vb = _ordval(ka, sa, va), _ordval(kb, sb, vb)
    if va == vb:                       # ±0 与等值：min 取 -0，max 取 +0
        if va == 0:
            return enc_zero(f, 0 if is_max else 1), nv
        return (a & ((1 << f.width) - 1)), nv
    return ((a if va > vb else b) if is_max else (a if va < vb else b)), nv


def fp_sgnj(f, a, b, mode):
    """mode: 0 sgnj, 1 sgnjn, 2 sgnjx（未装箱源按规范 qNaN 读，符号位为 0）"""
    a = _unbox_src(f, a)
    b = _unbox_src(f, b)
    sign = (b >> (f.width - 1)) & 1
    s = (a >> (f.width - 1)) & 1
    if mode == 0:
        ns = sign
    elif mode == 1:
        ns = sign ^ 1
    else:
        ns = s ^ sign
    return ((a & ((1 << (f.width - 1)) - 1)) | (ns << (f.width - 1))), set()


def fp_class(f, a):
    ka, sa, va, na = decode(f, a)
    if ka == "nan":
        return (1 << (8 if na else 9)), set()
    if ka == "inf":
        return (1 << (0 if sa else 7)), set()
    if ka == "zero":
        return (1 << (3 if sa else 4)), set()
    # num：subnormal 还是 normal
    bits = a & ((1 << f.width) - 1)
    exp = (bits >> f.sig_w) & ((1 << f.exp_w) - 1)
    if exp == 0:
        return (1 << (2 if sa else 5)), set()
    return (1 << (1 if sa else 6)), set()


# ---------------------------------------------------------------- 转换
def _unbox_src(f, bits):
    """按源格式取出有效位（未装箱窄格式 ⇒ 该格式规范 qNaN）。"""
    return bits & ((1 << f.width) - 1) if is_boxed(f, bits) else enc_qnan(f)


def fp_cvt_ff(src, dst, a, rm):
    ka, sa, va, na = decode(src, a)
    if ka == "nan":
        return enc_qnan(dst), ({"NV"} if na else set())
    if ka == "inf":
        return enc_inf(dst, sa), set()
    if ka == "zero":
        return enc_zero(dst, sa), set()
    return round_value(dst, -va if sa else va, rm)


def int_to_fp(dst, raw, signed, w, rm):
    mask = (1 << w) - 1
    v = raw & mask
    if signed and (v >> (w - 1)):
        v -= (1 << w)
    return round_value(dst, Fraction(v), rm)


def fp_to_int(src, a, signed, w, rm):
    """返回 (64-bit 值, flags)；与 RTL 的口径一致：整数边界舍入 + 饱和。

    flags：**NV 与 NX 互斥** —— 值域外（含 NaN/±Inf）只置 NV（饱和不是舍入，
    softfloat/RISC-V F §11.6 同口径），只有值域内被舍掉小数才置 NX。
    值：RV64 的 W-form 规则 —— 32-bit 目标的结果**符号扩展**到 64 位
    （`fcvt.wu` 也一样：饱和值 0xFFFF_FFFF → 全 1），NaN/±Inf 的极值同样适用。"""
    ka, sa, va, na = decode(src, a)
    flags = set()
    if signed:
        vmax, vmin = (1 << (w - 1)) - 1, -(1 << (w - 1))
    else:
        vmax, vmin = (1 << w) - 1, 0

    def sext32(v):
        v32 = v & 0xFFFF_FFFF
        return v32 - (1 << 32) if (v32 >> 31) else v32

    if ka == "nan":
        k, flags = vmax, {"NV"}
    elif ka == "inf":
        k, flags = (vmin if sa else vmax), {"NV"}
    else:
        a_abs = -va if sa else va
        n = a_abs                    # 精确值
        k = round_int(n, rm, sa)
        nv = False
        if sa:
            k = -k
        if k > vmax:
            k, nv = vmax, True
        elif k < vmin:
            k, nv = vmin, True
        if nv:
            flags.add("NV")          # 饱和：只置 NV，不置 NX
        elif n != Fraction(int(n)):
            flags.add("NX")
    if w == 32:
        k = sext32(k)
    return (k & ((1 << 64) - 1)), flags


# ---------------------------------------------------------------- fflags 打包
def flags_bits(fl):
    b = 0
    if "NX" in fl:
        b |= 1 << 0
    if "UF" in fl:
        b |= 1 << 1
    if "OF" in fl:
        b |= 1 << 2
    if "DZ" in fl:
        b |= 1 << 3
    if "NV" in fl:
        b |= 1 << 4
    return b


def box(f, bits):
    if f in NARROW16:
        return 0xFFFF_FFFF_FFFF_0000 | (bits & 0xFFFF)
    if f is S:
        return 0xFFFF_FFFF_0000_0000 | (bits & 0xFFFF_FFFF)
    return bits & 0xFFFF_FFFF_FFFF_FFFF


# ---------------------------------------------------------------- 自检
def _self_test(n=4000, seed=1):
    rng = random.Random(seed)
    bad = 0
    for _ in range(n):
        a = rng.getrandbits(64)
        b = rng.getrandbits(64)
        fa = struct.unpack(">d", struct.pack(">Q", a))[0]
        fb = struct.unpack(">d", struct.pack(">Q", b))[0]
        for name, got, exp in (
            ("add", fp_add(D, a, b, RNE), fa + fb),
            ("mul", fp_mul(D, a, b, RNE), fa * fb),
        ):
            if math.isnan(exp) and math.isinf(fa) and math.isinf(fb):
                continue
            try:
                want = struct.unpack(">Q", struct.pack(">d", exp))[0]
            except (OverflowError, ValueError):
                want = None
            if want is None:
                continue
            if (got[0] & 0xFFFF_FFFF_FFFF_FFFF) != want:
                # NaN 结果统一为规范 qNaN，比对时只比较「是否 NaN」
                if math.isnan(exp) and ((got[0] >> 52) & 0x7FF) == 0x7FF and (got[0] & ((1 << 52) - 1)):
                    continue
                bad += 1
                print("MISMATCH", name, hex(a), hex(b), hex(got[0]), hex(want))
        # binary32 / binary16 oracle（numpy 不做 RNE 以外的模式）
        try:
            import numpy as np
            a32 = a & 0xFFFF_FFFF
            b32 = b & 0xFFFF_FFFF
            f32a, f32b = np.array([a32], dtype=np.uint32).view(np.float32)[0], \
                np.array([b32], dtype=np.uint32).view(np.float32)[0]
            with np.errstate(all="ignore"):
                prod = np.float32(f32a) * np.float32(f32b)
            if not np.isnan(prod):
                want32 = int(np.array([prod], dtype=np.float32).view(np.uint32)[0])
                got32 = fp_mul(S, 0xFFFF_FFFF_0000_0000 | a32,
                               0xFFFF_FFFF_0000_0000 | b32, RNE)[0]
                if got32 != want32:
                    bad += 1
                    print("MISMATCH mul32", hex(a32), hex(b32), hex(got32), hex(want32))
            h16a = np.array([a & 0xFFFF], dtype=np.uint16).view(np.float16)[0]
            h16b = np.array([b & 0xFFFF], dtype=np.uint16).view(np.float16)[0]
            with np.errstate(all="ignore"):
                p16 = np.float16(h16a) + np.float16(h16b)
            if not np.isnan(p16):
                want16 = int(np.array([p16], dtype=np.float16).view(np.uint16)[0])
                got16 = fp_add(H, 0xFFFF_FFFF_FFFF_0000 | (a & 0xFFFF),
                               0xFFFF_FFFF_FFFF_0000 | (b & 0xFFFF), RNE)[0]
                if got16 != want16:
                    bad += 1
                    print("MISMATCH add16", hex(a & 0xFFFF), hex(b & 0xFFFF), hex(got16), hex(want16))
        except ImportError:
            pass
        # div / sqrt 的 binary64 oracle（Python float 为正确舍入的 IEEE-754 binary64）
        try:
            with_div = fp_div(D, a, b, RNE)
            exp_div = fa / fb
            want = struct.unpack(">Q", struct.pack(">d", exp_div))[0]
            if with_div[0] != want:
                if not (math.isnan(exp_div) and ((with_div[0] >> 52) & 0x7FF) == 0x7FF
                        and (with_div[0] & ((1 << 52) - 1))):
                    bad += 1
                    print("MISMATCH div", hex(a), hex(b), hex(with_div[0]), hex(want))
        except (ZeroDivisionError, OverflowError, ValueError):
            pass
        if fa >= 0 and not math.isnan(fa) and not math.isinf(fa):
            got_sq = fp_sqrt(D, a, RNE)
            want_sq = struct.unpack(">Q", struct.pack(">d", math.sqrt(fa)))[0]
            if got_sq[0] != want_sq:
                bad += 1
                print("MISMATCH sqrt", hex(a), hex(got_sq[0]), hex(want_sq))

    print(f"self-test: {n} vectors, {bad} mismatches")
    return bad


if __name__ == "__main__":
    raise SystemExit(1 if _self_test() else 0)
