#!/usr/bin/env python3
"""gen_vectors.py — 用 fp_ref.py 的独立模型生成 FPU 单元 TB 的向量表

输出（写到 verification/tb/unit/fpu/build/，由 run.sh 在编译前生成，避免把派生金色文件入库）：
  vectors_top.txt   一行一个 case，供 tb_fpu_top.sv 读取：
    op fmt dst_fmt rm cmp_sel signed int_w neg_prod neg_add
    src1 src2 src3 exp_data exp_flags is_int

编号必须与 `rtl/fpu/pkg/openpif_fpu_pkg.sv` 的 `fp_op_e` / `fp_fmt_e` 一致。
fmt/dst 码 3 = bfloat16（FXCR.BP16=1 时的 16 bit）：TB 会把它翻成「译码侧 FMT_H +
`fmt_bf16_i=1`」，与真实路径（decode → `fpu_top::fp_efmt`）一致。
所有随机向量用固定种子，结果完全确定（同一 Python 版本、同一 seed ⇒ 同一文件）；
bf16 用**独立的随机流**，保证 h/s/d 的随机值序列与引入 bf16 之前逐字节相同。

用法
  python3 gen_vectors.py [--out DIR]
"""

import argparse
import os
import random
import sys

import fp_ref as R

OP = {
    "add": 0, "sub": 1, "min": 2, "max": 3,
    "sgnj": 4, "sgnjn": 5, "sgnjx": 6,
    "mul": 7, "fma": 8, "div": 9, "sqrt": 10,
    "cmp": 11, "class": 12, "mv_xf": 13, "mv_fx": 14,
    "cvt_ff": 15, "cvt_i2f": 16, "cvt_f2i": 17,
}
FMT = {"h": 0, "s": 1, "d": 2, "bf": 3}
RMM_ = dict(RNE=0, RTZ=1, RDN=2, RUP=3, RMM=4, DYN=7)


RMM_SKIPPED = [0]


def rmm_ok(rne_result, rmm_result):
    """RMM 只对「与 RNE 相同」的用例比对：生成核只有 4 种 rnd_mode，
    本设计把 RMM 映射到 RNE（tie→even），精确中点的偏差在 TB 里定向声明。"""
    if rne_result[0] != rmm_result[0] or R.flags_bits(rne_result[1]) != R.flags_bits(rmm_result[1]):
        RMM_SKIPPED[0] += 1
        return False
    return True


def fmt_of(name):
    return R.FMT[name]


def box(f, bits):
    return R.box(f, bits)


def bits_of(f, x):
    """精确值 → **装箱后**的位模式（模型对 H 的装箱检查要求操作数已装箱）。"""
    return R.box(f, R.round_value(f, x, R.RNE)[0])


class Vec:
    def __init__(self, op, fmt, dst_fmt, rm, src1, src2, src3,
                 data, flags, is_int=0, cmp_sel=0, signed=1, int_w=1,
                 neg_prod=0, neg_add=0):
        self.f = dict(op=OP[op] if isinstance(op, str) else op,
                      fmt=FMT[fmt] if isinstance(fmt, str) else fmt,
                      dst=FMT[dst_fmt] if isinstance(dst_fmt, str) else dst_fmt,
                      rm=RMM_[rm] if isinstance(rm, str) else rm,
                      cmp=cmp_sel, sg=signed, iw=int_w,
                      np=neg_prod, na=neg_add,
                      a=src1 & (1 << 64) - 1, b=src2 & (1 << 64) - 1, c=src3 & (1 << 64) - 1,
                      d=data & (1 << 64) - 1, fl=flags, ii=is_int)

    def line(self):
        f = self.f
        return ("{op:2d} {fmt:1d} {dst:1d} {rm:1d} {cmp:1d} {sg:1d} {iw:1d} {np:1d} {na:1d} "
                "{a:016x} {b:016x} {c:016x} {d:016x} {fl:02x} {ii:1d}").format(**f)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "build"))
    args = ap.parse_args()

    out = []
    rng = random.Random(20261118)
    # bf16 用**独立的随机流**：h/s/d 的随机值序列必须与引入 bf16 之前逐字节一致，
    # 否则「现有向量不回归」会退化成「换了一批向量、恰好都过」。
    rng_bf = random.Random(20261124)

    def rr(name):
        return rng_bf if name == "bf" else rng

    # ---------------------------------------------------------------- 边界值
    def edge(f):
        w = f.width
        p = f.p
        bias = f.bias
        return [(R.box(f, v), nm) for (v, nm) in [
            (0, "zero+"), (1 << (w - 1), "zero-"),
            (bits_of(f, R.Fraction(1)), "one"),
            (bits_of(f, R.Fraction(-1)), "mone"),
            (bits_of(f, R.Fraction(3, 2)), "1.5"),
            (R.enc_inf(f, 0), "inf+"), (R.enc_inf(f, 1), "inf-"),
            (R.enc_qnan(f), "qnan"),
            (R.enc_inf(f, 0) | 0x1, "snan"),          # 指数全 1 + 尾数非零、quiet 位=0
            (R.enc_max(f, 0), "max"), (R.enc_max(f, 1), "max-"),
            (1, "min_sub"), (-0 + (1 << (w - 1)) + 1, "min_sub-"),
        ]]

    def snan_bits(f):
        # quiet 位（尾数最高位）为 0、其余非零
        return R.box(f, R.enc_inf(f, 0) | 0x1)

    EDGE = {name: edge(f) for name, f in R.FMT.items()}

    def mk_tbl(name):
        return {nm: (bts, nm) for (bts, nm) in EDGE[name]}

    # ---------------------------------------------------------------- add/sub
    for name, f in R.FMT.items():
        ev = EDGE[name]
        # 定向：结合律边界、舍入 tie、溢出/下溢、NaN/Inf、符号零
        # 1.0 + 2^-p 正好落在 1.0 与 1.0+ulp 的中点（tie）；2^-p 自身可精确表示
        half = R.pow2(-f.p)
        pairs = [
            ("one", "one"), ("one", "mone"), ("zero+", "zero-"), ("zero-", "zero-"),
            ("max", "max"), ("min_sub", "min_sub"), ("min_sub", "zero+"),
            ("one", "inf+"), ("inf+", "inf-"), ("qnan", "one"), ("snan", "one"),
            ("1.5", "zero-"), ("max-", "max-"), ("one", "half"), ("mone", "half"), ("one", "above"),
            ("one", "below"), ("1.5", "half"),
        ]
        tbl = dict(mk_tbl(name))
        tbl["half"] = (bits_of(f, half), "half_ulp")
        tbl["above"] = (bits_of(f, half + R.pow2(-(3 * f.p))), "above_half")
        tbl["below"] = (bits_of(f, half - R.pow2(-(3 * f.p))), "below_half")
        for (an, bn) in pairs:
            a, b = tbl[an][0], tbl[bn][0]
            for op in ("add", "sub"):
                for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
                    d, fl = R.fp_add(f, a, b, RMM_[rm], sub=(op == "sub"))   # A-227：RMM 已真实现
                    out.append(Vec(op, name, name, rm, box(f, a), box(f, b), 0,
                                   box(f, d), R.flags_bits(fl)))
        # 随机（含 subnormal 与极端指数）
        for _ in range(26):
            a = R.box(f, rr(name).getrandbits(f.width))
            b = R.box(f, rr(name).getrandbits(f.width))
            rm = rr(name).choice(list(RMM_.values())[:5])
            d, fl = R.fp_add(f, a, b, rm, sub=False)
            out.append(Vec("add", name, name, rm, box(f, a), box(f, b), 0,
                           box(f, d), R.flags_bits(fl)))

    # ---------------------------------------------------------------- mul
    for name, f in R.FMT.items():
        tbl = mk_tbl(name)
        for an, bn in [("one", "1.5"), ("max", "1.5"), ("min_sub", "min_sub"),
                       ("zero+", "inf+"), ("inf+", "1.5"), ("qnan", "1.5"),
                       ("snan", "1.5"), ("max", "max"), ("one", "zero-")]:
            a, b = tbl[an][0], tbl[bn][0]
            for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
                d, fl = R.fp_mul(f, a, b, RMM_[rm])
                out.append(Vec("mul", name, name, rm, box(f, a), box(f, b), 0,
                               box(f, d), R.flags_bits(fl)))
        for _ in range(24):
            a = R.box(f, rr(name).getrandbits(f.width))
            b = R.box(f, rr(name).getrandbits(f.width))
            rm = rr(name).choice(list(RMM_.values())[:5])
            d, fl = R.fp_mul(f, a, b, rm)
            out.append(Vec("mul", name, name, rm, box(f, a), box(f, b), 0,
                           box(f, d), R.flags_bits(fl)))

    # ---------------------------------------------------------------- fma
    for name, f in R.FMT.items():
        tbl = mk_tbl(name)
        tbl["one_s"] = (bits_of(f, R.Fraction(1, 1 << (f.p - 1))), "tiny")
        combos = [
            ("1.5", "one", "one_s"), ("1.5", "one", "mone"), ("1.5", "mone", "one"),
            ("one", "one", "zero-"), ("zero-", "one", "zero-"), ("zero+", "one", "zero-"),
            ("zero+", "inf+", "one"), ("inf+", "one", "inf-"), ("inf+", "one", "inf+"),
            ("qnan", "one", "one"), ("snan", "one", "one"), ("one", "one", "qnan"),
            ("max", "max", "zero+"), ("min_sub", "min_sub", "zero+"),
            ("1.5", "1.5", "zero-"), ("one", "one_s", "mone"),
        ]
        for an, bn, cn in combos:
            a, b, c = tbl[an][0], tbl[bn][0], tbl[cn][0]
            for np_, na_ in ((0, 0), (0, 1), (1, 0), (1, 1)):
                for rm in ("RNE", "RTZ", "RUP"):
                    d, fl = R.fp_fma(f, a, b, c, RMM_[rm], neg_prod=np_, neg_add=na_)
                    out.append(Vec("fma", name, name, rm, box(f, a), box(f, b), box(f, c),
                                   box(f, d), R.flags_bits(fl),
                                   neg_prod=np_, neg_add=na_))
        for _ in range(18):
            a = R.box(f, rr(name).getrandbits(f.width))
            b = R.box(f, rr(name).getrandbits(f.width))
            c = R.box(f, rr(name).getrandbits(f.width))
            rm = rr(name).choice(list(RMM_.values())[:5])
            np_ = rr(name).getrandbits(1)
            na_ = rr(name).getrandbits(1)
            d, fl = R.fp_fma(f, a, b, c, rm, neg_prod=np_, neg_add=na_)
            out.append(Vec("fma", name, name, rm, box(f, a), box(f, b), box(f, c),
                           box(f, d), R.flags_bits(fl), neg_prod=np_, neg_add=na_))

    # ---------------------------------------------------------------- div
    for name, f in R.FMT.items():
        tbl = mk_tbl(name)
        for an, bn in [("1.5", "one"), ("one", "1.5"), ("one", "max"),
                       ("zero+", "zero+"), ("inf+", "inf+"), ("one", "zero+"),
                       ("zero-", "zero+"), ("one", "inf+"), ("inf+", "one"),
                       ("min_sub", "1.5"), ("max", "min_sub"), ("qnan", "one"),
                       ("snan", "one"), ("mone", "zero+"), ("zero+", "one")]:
            a, b = tbl[an][0], tbl[bn][0]
            for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
                d, fl = R.fp_div(f, a, b, RMM_[rm])
                out.append(Vec("div", name, name, rm, box(f, a), box(f, b), 0,
                               box(f, d), R.flags_bits(fl)))
        for _ in range(14):
            a = R.box(f, rr(name).getrandbits(f.width))
            b = R.box(f, rr(name).getrandbits(f.width))
            rm = rr(name).choice(list(RMM_.values())[:5])
            d, fl = R.fp_div(f, a, b, rm)
            out.append(Vec("div", name, name, rm, box(f, a), box(f, b), 0,
                           box(f, d), R.flags_bits(fl)))

    # ---------------------------------------------------------------- sqrt
    for name, f in R.FMT.items():
        tbl = mk_tbl(name)
        tbl["two"] = (bits_of(f, R.Fraction(2)), "2")
        tbl["four"] = (bits_of(f, R.Fraction(4)), "4")
        tbl["three"] = (bits_of(f, R.Fraction(3)), "3")
        tbl["eight"] = (bits_of(f, R.Fraction(8)), "8")
        for an in ["two", "four", "three", "eight", "zero+", "zero-", "mone",
                   "inf+", "inf-", "min_sub", "max", "qnan", "snan", "one"]:
            a = tbl[an][0]
            for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
                d, fl = R.fp_sqrt(f, a, RMM_[rm])
                out.append(Vec("sqrt", name, name, rm, box(f, a), 0, 0,
                               box(f, d), R.flags_bits(fl)))
        # 正数（符号位清零后装箱）
        for _ in range(10):
            a = R.box(f, rr(name).getrandbits(f.width) & ((1 << (f.width - 1)) - 1))
            rm = rr(name).choice(list(RMM_.values())[:5])
            d, fl = R.fp_sqrt(f, a, rm)
            out.append(Vec("sqrt", name, name, rm, box(f, a), 0, 0,
                           box(f, d), R.flags_bits(fl)))

    # ---------------------------------------------------------------- min/max/sgnj/cmp/class
    for name, f in R.FMT.items():
        tbl = mk_tbl(name)
        tbl["two"] = (bits_of(f, R.Fraction(2)), "2")
        tbl["mhalf"] = (bits_of(f, R.Fraction(-1, 2)), "mhalf")
        for an, bn in [("one", "two"), ("two", "one"), ("zero+", "zero-"),
                       ("zero-", "zero+"), ("qnan", "one"), ("one", "qnan"),
                       ("qnan", "qnan"), ("snan", "one"), ("min_sub", "min_sub"),
                       ("inf+", "max"), ("mhalf", "min_sub")]:
            a, b = tbl[an][0], tbl[bn][0]
            for op in ("min", "max"):
                d, fl = R.fp_minmax(f, a, b, op == "max")
                out.append(Vec(op, name, name, "RNE", box(f, a), box(f, b), 0,
                               box(f, d), R.flags_bits(fl)))
            for op, mode in (("sgnj", 0), ("sgnjn", 1), ("sgnjx", 2)):
                d, fl = R.fp_sgnj(f, a, b, mode)
                out.append(Vec(op, name, name, "RNE", box(f, a), box(f, b), 0,
                               box(f, d), R.flags_bits(fl)))
            for sel in (0, 1, 2):
                d, fl = R.fp_cmp(f, a, b, sel)
                out.append(Vec("cmp", name, name, "RNE", box(f, a), box(f, b), 0,
                               d, R.flags_bits(fl), is_int=1, cmp_sel=sel))
            d, fl = R.fp_class(f, a)
            out.append(Vec("class", name, name, "RNE", box(f, a), 0, 0,
                           d, R.flags_bits(fl), is_int=1))
        # fclass 全 10 类
        cls_bits = [R.box(f, v) for v in
                    [R.enc_inf(f, 1), R.enc_max(f, 1), R.enc_zero(f, 1) + 1,
                     R.enc_zero(f, 1), R.enc_zero(f, 0), 1,
                     R.enc_max(f, 0), R.enc_inf(f, 0), snan_bits(f), R.enc_qnan(f)]]
        for a in cls_bits:
            d, fl = R.fp_class(f, a)
            out.append(Vec("class", name, name, "RNE", box(f, a), 0, 0,
                           d, R.flags_bits(fl), is_int=1))
        # mv 位搬移
        M64 = (1 << 64) - 1
        for src_bits in (0xDEAD_BEEF_1234_5678, 0x8000_0000_0000_0001, 0x7FFF_FFFF):
            # fmv.{h,w,d}.x / fmv.x.{h,w,d}：低位搬移 + 符号扩展（fmv.f.x 装箱）
            if name in ("h", "bf"):
                v = src_bits & 0xFFFF
                fx = 0xFFFF_FFFF_FFFF_0000 | v
                xf = (v | (0xFFFF_FFFF_FFFF_0000 if (v >> 15) & 1 else 0)) & M64
            elif name == "s":
                v = src_bits & 0xFFFF_FFFF
                fx = 0xFFFF_FFFF_0000_0000 | v
                xf = (v | (0xFFFF_FFFF_0000_0000 if (v >> 31) & 1 else 0)) & M64
            else:
                fx = src_bits & M64
                xf = src_bits & M64
            out.append(Vec("mv_fx", name, name, "RNE", src_bits, 0, 0, fx, 0))
            out.append(Vec("mv_xf", name, name, "RNE", box(f, src_bits), 0, 0, xf, 0, is_int=1))

    # ---------------------------------------------------------------- 格式互转
    FF_PAIRS = [("h", "s"), ("h", "d"), ("s", "h"), ("s", "d"), ("d", "h"), ("d", "s"),
                ("bf", "s"), ("bf", "d"), ("s", "bf"), ("d", "bf")]
    for srcn, dstn in FF_PAIRS:
        fs, fd = R.FMT[srcn], R.FMT[dstn]
        tbl = mk_tbl(srcn)
        tbl["two"] = (bits_of(fs, R.Fraction(2)), "2")
        tbl["tiny"] = (bits_of(fs, R.Fraction(1, 3)), "1/3")
        tbl["big"] = (bits_of(fs, R.Fraction(1) * R.pow2(fs.emax - 2)), "big")
        for an in ["one", "1.5", "zero+", "zero-", "inf+", "qnan", "snan",
                   "max", "min_sub", "two", "tiny", "big"]:
            a = tbl[an][0]
            for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
                d, fl = R.fp_cvt_ff(fs, fd, a, RMM_[rm])   # RMM：真 tie-away（I-153）
                out.append(Vec("cvt_ff", srcn, dstn, rm, box(fs, a), 0, 0,
                               box(fd, d), R.flags_bits(fl)))

    # ---------------------------------------------------------------- int → FP
    int_vals = [0, 1, -1, 2, 3, 127, 128, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF,
                0x1_0000_0000, 0x7FFF_FFFF_FFFF_FFFF, -0x8000_0000_0000_0000,
                1234567890123, -1234567890123, 0x40_0000_0001]
    for dstn, fd in R.FMT.items():
        for v in int_vals:
            raw64 = v & ((1 << 64) - 1)
            for w in (0, 1):
                for signed in (1, 0):
                    if w == 0:
                        raw = raw64 & 0xFFFF_FFFF
                        if signed and raw & 0x8000_0000:
                            continue
                        if not signed and raw > 0xFFFF_FFFF:
                            continue
                    else:
                        raw = raw64
                        if not signed and raw >> 63 and v < 0:
                            continue
                    rm = "RNE"
                    d, fl = R.int_to_fp(fd, raw, signed, 32 if w == 0 else 64, RMM_[rm])
                    out.append(Vec("cvt_i2f", dstn, dstn, rm, raw, 0, 0,
                                   box(fd, d), R.flags_bits(fl),
                                   signed=signed, int_w=w))
        # 无符号 64-bit bit63=1（u2f 专用通道）
        for raw in (0x8000_0000_0000_0000, 0xFFFF_FFFF_FFFF_FFFF, 0x9_0000_0000_0000_0001):
            for rm in ("RNE", "RTZ", "RDN", "RUP"):
                d, fl = R.int_to_fp(fd, raw, False, 64, RMM_[rm])
                out.append(Vec("cvt_i2f", dstn, dstn, rm, raw, 0, 0,
                               box(fd, d), R.flags_bits(fl), signed=0, int_w=1))

    # ---------------------------------------------------------------- FP → int
    for srcn, fs in R.FMT.items():
        tbl = mk_tbl(srcn)
        cand = [tbl["1.5"][0], bits_of(fs, R.Fraction(-3, 2)), bits_of(fs, R.Fraction(1, 2)),
                bits_of(fs, R.Fraction(-1, 2)), bits_of(fs, R.Fraction(0)), tbl["zero-"][0],
                bits_of(fs, R.Fraction(2 ** 31)), bits_of(fs, R.Fraction(2 ** 31 - 1)),
                bits_of(fs, R.Fraction(2 ** 32)), bits_of(fs, R.Fraction(-2 ** 31)),
                tbl["qnan"][0], tbl["snan"][0], tbl["inf+"][0], tbl["inf-"][0],
                tbl["one"][0], bits_of(fs, R.Fraction(3, 2)),
                bits_of(fs, R.Fraction(2 ** 63)), bits_of(fs, R.Fraction(2 ** 64)),
                bits_of(fs, R.Fraction(-2 ** 63))]
        for a in cand:
            for w in (0, 1):
                for signed in (1, 0):
                    for rm in ("RNE", "RTZ"):
                        d, fl = R.fp_to_int(fs, a, signed, 32 if w == 0 else 64, RMM_[rm])
                        out.append(Vec("cvt_f2i", srcn, srcn, rm, box(fs, a), 0, 0,
                                       d, R.flags_bits(fl), is_int=1,
                                       signed=signed, int_w=w))

    # ---------------------------------------------------------------- I-10 定向
    # 下列用例专门覆盖「decode → IQ FP side-band → FPU 请求旁带」的三类字段：
    # cmp_sel（比较谓词）、int_signed/int_w（fcvt 的整数宽与符号性）、
    # neg_prod/neg_add（FMA 四个取负变体）。取值面按「能让字段接错就失败」挑：
    # 每种取值都出现在该字段能改变结果的数据点上（例如 RDN/RUP 用中点、
    # int_w 用 2^32 与 2^63 边界、neg_prod/neg_add 用 ±0 与 inf 的混合）。
    PREDS = [("feq", 0, 0), ("flt", 1, 0), ("fle", 2, 0),
             ("fgt", 1, 1), ("fge", 2, 1)]   # fgt/fge = 交换 rs1/rs2 的 flt/fle
    for name, f in R.FMT.items():
        tbl = mk_tbl(name)
        lt = (bits_of(f, R.Fraction(1)), bits_of(f, R.Fraction(2)))       # a < b
        gt = (bits_of(f, R.Fraction(2)), bits_of(f, R.Fraction(1)))       # a > b
        eq = (bits_of(f, R.Fraction(3, 2)), bits_of(f, R.Fraction(3, 2)))
        uz = (tbl["qnan"][0], bits_of(f, R.Fraction(1)))                  # unordered
        zz = (tbl["zero+"][0], tbl["zero-"][0])                           # ±0 相等
        for pname, sel, swap in PREDS:
            for (an, bn) in (lt, gt, eq, uz, zz):
                a_, b_ = (bn, an) if swap else (an, bn)
                d, fl = R.fp_cmp(f, a_, b_, sel)
                out.append(Vec("cmp", name, name, "RNE", box(f, a_), box(f, b_), 0,
                               d, R.flags_bits(fl), is_int=1, cmp_sel=sel))

        # fcvt 的 5 种 rm × 4 种 {宽, 符号}：整数边界与中点让 RDN/RUP/RMM 可分辨。
        for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
            for (val, w, signed) in ((R.Fraction(5, 2), 0, 1),
                                     (R.Fraction(9, 4), 0, 0),
                                     (R.Fraction(-5, 2), 0, 1),
                                     (R.Fraction(2 ** 31), 0, 0),
                                     (R.Fraction(7, 2), 1, 1),
                                     (R.Fraction(-9, 4), 1, 0),
                                     (R.Fraction(2 ** 63), 1, 0)):
                a = bits_of(f, val)
                res = R.fp_to_int(f, a, signed, 32 if w == 0 else 64, RMM_[rm])
                out.append(Vec("cvt_f2i", name, name, rm, box(f, a), 0, 0,
                               res[0], R.flags_bits(res[1]), is_int=1,
                               signed=signed, int_w=w))

    # int → FP 的 5 种 rm（S/D 用 2^24+1、2^53+1 这类不可精确表示的值）
    for dstn, fd in R.FMT.items():
        inex = { 32: (1 << 24) + 1, 64: (1 << 53) + 1 }[64 if fd is R.D else 32]
        for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
            for (raw, signed, w) in ((inex, 1, 32 if fd is not R.D else 64),
                                     ((-inex) & ((1 << 64) - 1), 1, 32 if fd is not R.D else 64),
                                     (0xFFFF_FFFF, 0, 32),
                                     (0x7, 1, 32)):
                res = R.int_to_fp(fd, raw, signed, w, RMM_[rm])
                out.append(Vec("cvt_i2f", dstn, dstn, rm, raw, 0, 0,
                               box(fd, res[0]), R.flags_bits(res[1]),
                               signed=1 if signed else 0, int_w=0 if w == 32 else 1))

    # FMA 四个取负变体 × 5 种 rm：±0、inf−inf、0×inf、max×max 让符号与 NV 可分辨
    for name, f in R.FMT.items():
        tbl = mk_tbl(name)
        tbl["two"] = (bits_of(f, R.Fraction(2)), "2")
        sign_combos = [
            ("two", "one", "one"),        # 乘积与加数同号：取负变体翻结果符号
            ("two", "mone", "one"),       # 乘积为负
            ("two", "one", "zero-"),      # 加数是 -0
            ("zero-", "two", "zero-"),    # 乘积是 -0 + -0
            ("inf+", "one", "inf+"),      # inf + (-inf) ⇒ 取负变体出 NV
            ("inf+", "one", "inf-"),
            ("zero+", "inf+", "one"),     # 0×inf ⇒ NV（取负不改变 NV）
            ("max", "max", "zero+"),      # 溢出 ⇒ ±inf / OF
            ("qnan", "one", "one"),
        ]
        for an, bn, cn in sign_combos:
            a, b, c = tbl[an][0], tbl[bn][0], tbl[cn][0]
            for np_ in (0, 1):
                for na_ in (0, 1):
                    for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
                        res = R.fp_fma(f, a, b, c, RMM_[rm],
                                       neg_prod=np_, neg_add=na_)
                        out.append(Vec("fma", name, name, rm, box(f, a), box(f, b),
                                       box(f, c), box(f, res[0]), R.flags_bits(res[1]),
                                       neg_prod=np_, neg_add=na_))

    # ---------------------------------------------------------------- Zfh 定向
    # binary16 专属：次正规尾数（SIG_WIDTH=10 ⇒ 最小次正规 2^-24）、
    # 次正规结果的 UF+NX、5 种 rm 的次正规舍入、以及与 S/D 的互转。
    fh = R.FMT["h"]
    h_min = R.Fraction(1, 1 << 24)
    h_max = R.Fraction(65504)
    tbl_h = mk_tbl("h")
    h_vals = [("min_sub", bits_of(fh, h_min)), ("two_min", bits_of(fh, 2 * h_min)),
              ("max", bits_of(fh, h_max)), ("half_min", bits_of(fh, h_min / 2)),
              ("quarter_min", bits_of(fh, h_min / 4)),
              ("1921", bits_of(fh, R.Fraction(1921)))]
    hb = dict((n, v) for (n, v) in h_vals)
    for n in ("zero+", "zero-", "one", "1.5", "mone", "qnan", "inf+", "inf-"):
        hb[n] = tbl_h[n][0]
    for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
        for an, bn in (("min_sub", "min_sub"), ("min_sub", "zero+"),
                       ("half_min", "zero+"), ("min_sub", "two_min"),
                       ("max", "min_sub"), ("1921", "min_sub")):
            res = R.fp_add(fh, hb[an], hb[bn], RMM_[rm])   # A-227：RMM 已真实现
            out.append(Vec("add", "h", "h", rm, box(fh, hb[an]), box(fh, hb[bn]), 0,
                           box(fh, res[0]), R.flags_bits(res[1])))
        for an, bn in (("min_sub", "min_sub"), ("min_sub", "1.5"),
                       ("quarter_min", "0.5"), ("max", "1.5"), ("1921", "1921")):
            a = hb[an] if an in hb else tbl_h[an][0] if an in tbl_h \
                else bits_of(fh, R.Fraction(3, 2))
            b = hb[bn] if bn in hb else tbl_h[bn][0] if bn in tbl_h \
                else bits_of(fh, R.Fraction(1, 2))
            res = R.fp_mul(fh, a, b, RMM_[rm])
            out.append(Vec("mul", "h", "h", rm, box(fh, a), box(fh, b), 0,
                           box(fh, res[0]), R.flags_bits(res[1])))
        # h→d / h→s / d→h / s→h 的次正规与中点（2^-25 在 H 下溢为 0 或最小次正规）
        for (srcn, sfd, dstn, dfd, v) in (
                ("h", fh, "d", R.D, h_min),
                ("h", fh, "s", R.S, h_min),
                ("d", R.D, "h", fh, R.Fraction(1, 1 << 25)),
                ("s", R.S, "h", fh, R.Fraction(1, 1 << 25)),
                ("s", R.S, "h", fh, R.Fraction(1) + R.pow2(-11))):
            a = bits_of(sfd, v)
            res = R.fp_cvt_ff(sfd, dfd, a, RMM_[rm])
            out.append(Vec("cvt_ff", srcn, dstn, rm, box(sfd, a), 0, 0,
                           box(dfd, res[0]), R.flags_bits(res[1])))

    # ---------------------------------------------------------------- bf16 定向（FXCR.BP16=1）
    # 16 bit 段在 BP16=1 时按 bfloat16（8/7，bias 127）解释：规范 qNaN 0x7FC0、
    # 0x7FA0 是 sNaN、0x7FF8 是 qNaN、装箱规则与 half 相同（D-MAS-BE-23/A-145）。
    # 前 6 条直接对应 official `ct_fpu_smoke.s` 的 BP16_INST*，其余是 16 bit 容器
    # 特有的边界：未装箱、次正规、舍入中点、NaN+Inf、以及 4 个转换方向。
    fbf = R.FMT["bf"]
    BFV = {"qnan": 0x7FC0, "snan": 0x7FA0, "qnan2": 0x7FF8, "one": 0x3F80,
           "two": 0x4000, "half": 0x3FC0, "mhalf": 0xBF00, "tiny": 0x0001,
           "zero+": 0x0000, "zero-": 0x8000, "inf+": 0x7F80, "inf-": 0xFF80,
           "max": 0x7F7F, "tiny_pair": 0x0002}
    bx = lambda v: 0xFFFF_FFFF_FFFF_0000 | (v & 0xFFFF)     # 装箱（高 48 位全 1）
    unboxed_bf = 0x0000_0000_FFFF_300D    # official BP16_INST9 的源（高 32 位非全 1）

    # 精确算术：一次舍入由 fp_ref 给出，不手写期望值
    def bf_add(op, an, bn, rm="RNE", av=None, bv=None):
        a = unboxed_bf if an == "unboxed" else bx(BFV[an])
        b = bx(BFV[bn])
        d, fl = R.fp_add(fbf, a, b, RMM_[rm], sub=(op == "sub"))
        out.append(Vec(op, "bf", "bf", rm, a, b, 0, box(fbf, d), R.flags_bits(fl)))

    for rm in ("RNE", "RTZ", "RDN", "RUP", "RMM"):
        if rm != "RMM" or rmm_ok(R.fp_add(fbf, bx(BFV["snan"]), bx(BFV["snan"]), R.RNE),
                                 R.fp_add(fbf, bx(BFV["snan"]), bx(BFV["snan"]), R.RMM)):
            bf_add("add", "snan", "snan", rm)          # BP16_INST0：→ 0x7FC0 + NV
            bf_add("add", "qnan2", "snan", rm)         # BP16_INST1
            bf_add("add", "inf+", "inf-", rm)          # BP16_INST2：inf-inf → NV
            bf_add("add", "unboxed", "mhalf", rm)      # BP16_INST9：未装箱 ⇒ qNaN，无 NV
            bf_add("add", "tiny", "tiny", rm)          # BP16_INST3/4：次正规
            bf_add("add", "one", "one", rm)            # BP16_INST5 家族：1+1=2
            bf_add("add", "zero-", "zero-", rm)        # -0 + -0 = -0
            bf_add("add", "max", "max", rm)            # 溢出（OF 档随 rm 变）
            bf_add("sub", "half", "half", rm)          # 0.5-0.5 = +0
    # 舍入中点：1.0 + 2^-8（bf16 的 ulp 在 1.0 处是 2^-7 ⇒ 正好 tie）
    tie = R.box(fbf, R.round_value(fbf, R.Fraction(1) + R.pow2(-8), R.RNE)[0])
    for rm in ("RNE", "RDN", "RUP"):
        d, fl = R.fp_add(fbf, bx(BFV["one"]), tie, RMM_[rm])
        out.append(Vec("add", "bf", "bf", rm, bx(BFV["one"]), tie, 0,
                       box(fbf, d), R.flags_bits(fl)))
        d, fl = R.fp_add(fbf, bx(BFV["one"]), tie, RMM_[rm], sub=True)
        out.append(Vec("sub", "bf", "bf", rm, bx(BFV["one"]), tie, 0,
                       box(fbf, d), R.flags_bits(fl)))
    # mul / fma / div / sqrt / min / max / sgnj / cmp / class
    for an, bn, cn, np_, na_ in (("one", "half", "tiny", 0, 0),
                                 ("max", "max", "zero+", 0, 0),
                                 ("inf+", "one", "inf-", 0, 0),
                                 ("one", "half", "zero-", 1, 1),
                                 ("snan", "one", "one", 0, 0),
                                 ("tiny", "one", "zero+", 0, 0)):
        a, b, c = bx(BFV[an]), bx(BFV[bn]), bx(BFV[cn])
        for rm in ("RNE", "RTZ", "RDN"):
            res = R.fp_fma(fbf, a, b, c, RMM_[rm], neg_prod=np_, neg_add=na_)
            out.append(Vec("fma", "bf", "bf", rm, a, b, c, box(fbf, res[0]),
                           R.flags_bits(res[1]), neg_prod=np_, neg_add=na_))
        for rm in ("RNE", "RUP"):
            res = R.fp_mul(fbf, a, b, RMM_[rm])
            out.append(Vec("mul", "bf", "bf", rm, a, b, 0, box(fbf, res[0]),
                           R.flags_bits(res[1])))
    for an, bn in (("one", "mhalf"), ("one", "zero+"), ("inf+", "inf+"),
                   ("snan", "one"), ("tiny", "two"), ("max", "tiny")):
        a, b = bx(BFV[an]), bx(BFV[bn])
        for rm in ("RNE", "RTZ", "RUP"):
            res = R.fp_div(fbf, a, b, RMM_[rm])
            out.append(Vec("div", "bf", "bf", rm, a, b, 0, box(fbf, res[0]),
                           R.flags_bits(res[1])))
    for an in ("two", "half", "tiny", "inf+", "mhalf", "qnan", "snan", "max"):
        a = bx(BFV[an])
        for rm in ("RNE", "RTZ"):
            res = R.fp_sqrt(fbf, a, RMM_[rm])
            out.append(Vec("sqrt", "bf", "bf", rm, a, 0, 0, box(fbf, res[0]),
                           R.flags_bits(res[1])))
    for an, bn in (("snan", "zero-"), ("qnan", "zero-"), ("one", "two"),
                   ("zero-", "zero+"), ("tiny", "zero+")):
        a, b = bx(BFV[an]), bx(BFV[bn])
        for op in ("min", "max"):
            d, fl = R.fp_minmax(fbf, a, b, op == "max")
            out.append(Vec(op, "bf", "bf", "RNE", a, b, 0, box(fbf, d), R.flags_bits(fl)))
        for op, mode in (("sgnj", 0), ("sgnjn", 1), ("sgnjx", 2)):
            d, fl = R.fp_sgnj(fbf, a, b, mode)
            out.append(Vec(op, "bf", "bf", "RNE", a, b, 0, box(fbf, d), R.flags_bits(fl)))
        for sel in (0, 1, 2):
            d, fl = R.fp_cmp(fbf, a, b, sel)
            out.append(Vec("cmp", "bf", "bf", "RNE", a, b, 0, d, R.flags_bits(fl),
                           is_int=1, cmp_sel=sel))
    for an in ("qnan", "snan", "tiny", "zero-", "inf-", "max"):
        a = bx(BFV[an])
        d, fl = R.fp_class(fbf, a)
        out.append(Vec("class", "bf", "bf", "RNE", a, 0, 0, d, R.flags_bits(fl), is_int=1))
    # 4 个格式转换方向（fcvt.h.s / fcvt.s.h / fcvt.h.d / fcvt.d.h 在 BP16=1 下）
    for srcn, sfd, dstn, dfd, raws in (
            ("s", R.S, "bf", fbf, [0x7E00_0000, 0x3F80_0000, 0x3F80_0200, 0x7F80_0000]),
            ("bf", fbf, "s", R.S, [0x7E00, 0x3F80, 0x7FA0, 0x0001]),
            ("d", R.D, "bf", fbf, [0x3FF0_0000_0000_0000, 0x47E0_0000_0000_0000]),
            ("bf", fbf, "d", R.D, [0x7E00, 0x0001, 0x7FC0])):
        for raw in raws:
            a = box(sfd, raw)
            for rm in ("RNE", "RTZ", "RUP"):
                d, fl = R.fp_cvt_ff(sfd, dfd, a, RMM_[rm])
                out.append(Vec("cvt_ff", srcn, dstn, rm, a, 0, 0,
                               box(dfd, d), R.flags_bits(fl)))
    # 未装箱源（装箱违例 ⇒ 规范 qNaN，不置 NV）
    for srcn, sfd in (("bf", fbf), ("s", R.S)):
        for raw in (0x0000_0000_0000_3F80, 0xFFFF_0000_0000_3F80):
            for dstn, dfd in (("s", R.S), ("bf", fbf)):
                if sfd is dfd:
                    continue
                for rm in ("RNE", "RDN"):
                    d, fl = R.fp_cvt_ff(sfd, dfd, raw, RMM_[rm])
                    out.append(Vec("cvt_ff", srcn, dstn, rm, raw, 0, 0,
                                   box(dfd, d), R.flags_bits(fl)))
    # int ↔ bf16（16 bit 目的/源的指数域最窄，溢出与舍入边界最密）
    for raw, signed, w in ((0x7FFF_FFFF, 1, 0), (0xFFFF_FFFF, 0, 0),
                           (0x0100_0001, 1, 1), (0xFFFF_FFFF_FFFF_FFFF, 0, 1),
                           (-1234567 & ((1 << 64) - 1), 1, 1)):
        for rm in ("RNE", "RTZ", "RDN", "RUP"):
            d, fl = R.int_to_fp(fbf, raw, signed, 32 if w == 0 else 64, RMM_[rm])
            out.append(Vec("cvt_i2f", "bf", "bf", rm, raw, 0, 0, box(fbf, d),
                           R.flags_bits(fl), signed=1 if signed else 0, int_w=w))
    for an in ("one", "half", "tiny", "max", "inf+", "qnan", "snan", "zero-"):
        a = bx(BFV[an])
        for w in (0, 1):
            for signed in (1, 0):
                for rm in ("RNE", "RTZ"):
                    d, fl = R.fp_to_int(fbf, a, signed, 32 if w == 0 else 64, RMM_[rm])
                    out.append(Vec("cvt_f2i", "bf", "bf", rm, a, 0, 0, d,
                                   R.flags_bits(fl), is_int=1, signed=signed, int_w=w))

    # 未装箱的 16 bit 源 → 按规范 qNaN 读 ⇒ 整数转换必须给「目标最大值 + NV」
    # （official ISA_FP：`fcvt.l.h(0x0000_FFFF_FFFF_300D)` 后 `FPUEXCHK 0x30`）。
    for srcn, sfd in (("h", R.H), ("bf", fbf)):
        for raw in (0x0000_0000_0000_3F80, 0x0000_0000_FFFF_300D):
            for w in (0, 1):
                for signed in (1, 0):
                    d, fl = R.fp_to_int(sfd, raw, signed, 32 if w == 0 else 64, R.RNE)
                    out.append(Vec("cvt_f2i", srcn, srcn, "RNE", raw, 0, 0, d,
                                   R.flags_bits(fl), is_int=1,
                                   signed=signed, int_w=w))

    # ---------------------------------------------------------------- 动态 rm（frm）
    for name, f in R.FMT.items():
        a = bits_of(f, R.Fraction(1))
        b = bits_of(f, R.Fraction(1) + R.pow2(-(f.p)))
        d, fl = R.fp_add(f, a, b, R.RDN)     # TB 在 rm=7 时把 frm_i 固定为 2 (RDN)
        out.append(Vec("add", name, name, "DYN", box(f, a), box(f, b), 0,
                       box(f, d), R.flags_bits(fl)))

    os.makedirs(args.out, exist_ok=True)
    path = os.path.join(args.out, "vectors_top.txt")
    with open(path, "w") as fh:
        fh.write("# op fmt dst rm cmp sg iw np na src1 src2 src3 exp_data exp_flags is_int\n")
        for v in out:
            fh.write(v.line() + "\n")
    print("wrote %s (%d cases, RMM tie cases skipped=%d)" % (path, len(out), RMM_SKIPPED[0]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
