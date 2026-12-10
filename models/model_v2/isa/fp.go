package isa

import (
	"math"
	"math/big"
)

// This file implements the Zfh (binary16) functional semantics: the
// half-precision loads/stores, arithmetic, sign-injection, min/max, compares,
// classify, moves and conversions, including the Zfhmin conversions to and
// from single and double precision.
//
// Everything is computed with an exact big.Float intermediate at 200 bits of
// precision and rounded to binary16 exactly once, for every rounding mode.
//
// @spec-why: A float32 intermediate is *not* sufficient for binary16.  The
// exact sum of two halves needs up to 11 significand bits plus the exponent
// distance between 2^16 and 2^-24, i.e. 51 bits; half×half is a 22-bit
// product; a fused half multiply-add needs up to 65 bits.  All of those fit
// in a float64 significand, so add/sub/mul/fma are single-rounded when the
// intermediate is double.  A float32 intermediate (24 bits) would round in
// add-alignment and produce a second rounding on the narrowing step, which
// breaks `_Float16` (IEEE 754 binary16 arithmetic requires one rounding).
// div/sqrt cannot be exact in any fixed-width intermediate; they are computed
// at 200 bits, which puts the residual error far below the minimum distance
// of any binary16 rounding boundary for operands that a half can hold, so the
// 200-bit intermediate is indistinguishable from an exact one here.
//
// Flags (fflags.NV/DZ/OF/UF/NX) are accumulated per instruction, tininess is
// detected after rounding (IEEE 754-2008 / RISC-V 2.2), and NaN results are
// always the canonical binary16 NaN 0x7e00 as required by the RISC-V NaN
// generation rule.

const (
	// fpPrec is the working precision of the intermediate.  200 bits exceed
	// every exact result a binary16 operation can produce (<= 65 bits) and
	// make the div/sqrt approximation exact to far below the distance between
	// two adjacent binary16 values.
	fpPrec = 200

	hSignBit  = uint16(0x8000)
	hMantMask = uint16(0x03ff)
	hCanon    = uint16(0x7e00) // canonical binary16 NaN
	hInf      = uint16(0x7c00)

	// upperMask is what the top 48 bits of a NaN-boxed half must be.
	upperMask = uint64(0xffff_ffff_ffff_0000)
	// upper32 masks the top 32 bits of a NaN-boxed single, which must be
	// all ones (a narrower value is stored in the low 32 bits).
	upper32 = uint64(0xffff_ffff_0000_0000)

	singleCanon = uint64(0xffff_ffff_7fc0_0000) // boxed canonical single NaN
	doubleCanon = uint64(0x7ff8_0000_0000_0000) // canonical double NaN
)

// Floating-point exception flags (fcsr.fflags bit positions).
const (
	ffNV uint8 = 1 << 4
	ffDZ uint8 = 1 << 3
	ffOF uint8 = 1 << 2
	ffUF uint8 = 1 << 1
	ffNX uint8 = 1 << 0
)

// Rounding modes as encoded in rm/frm.
const (
	rmRNE uint8 = 0
	rmRTZ uint8 = 1
	rmRDN uint8 = 2
	rmRUP uint8 = 3
	rmRMM uint8 = 4
	rmDyn uint8 = 7
)

// ---------------------------------------------------------------------------
// binary16 bit helpers
// ---------------------------------------------------------------------------

func hExp(b uint16) int     { return int(b>>10) & 0x1f }
func hMant(b uint16) uint16 { return b & hMantMask }
func hNeg(b uint16) bool    { return b&hSignBit != 0 }

func hIsNaN(b uint16) bool  { return hExp(b) == 0x1f && hMant(b) != 0 }
func hIsSNaN(b uint16) bool { return hIsNaN(b) && b&0x0200 == 0 }
func hIsInf(b uint16) bool  { return hExp(b) == 0x1f && hMant(b) == 0 }
func hIsZero(b uint16) bool { return hExp(b) == 0 && hMant(b) == 0 }

// hBig returns the exact value of a finite half as a big.Float.
func hBig(b uint16) *big.Float {
	var mant uint64
	var exp int
	if e := hExp(b); e == 0 {
		mant, exp = uint64(hMant(b)), -24
	} else {
		mant, exp = 1024+uint64(hMant(b)), e-25
	}
	z := new(big.Float).SetPrec(fpPrec).SetUint64(mant)
	z.SetMantExp(z, exp)
	if hNeg(b) {
		z.Neg(z)
	}
	return z
}

// hFclass implements fclass.h: exactly one of the ten class bits is set.
func hFclass(b uint16) uint64 {
	neg := hNeg(b)
	switch {
	case hIsNaN(b):
		if hIsSNaN(b) {
			return 1 << 8
		}
		return 1 << 9
	case hIsInf(b):
		if neg {
			return 1 << 0
		}
		return 1 << 7
	case hIsZero(b):
		if neg {
			return 1 << 3
		}
		return 1 << 4
	case hExp(b) == 0:
		if neg {
			return 1 << 2
		}
		return 1 << 5
	default:
		if neg {
			return 1 << 1
		}
		return 1 << 6
	}
}

// hToF32Bits widens a half to the exact single-precision bit pattern.  Only
// called for non-NaN values (NaN results are canonicalised by the caller).
func hToF32Bits(b uint16) uint32 {
	sign := uint32(b&hSignBit) << 16
	e := hExp(b)
	m := uint32(hMant(b))
	switch {
	case e == 0x1f:
		return sign | 0x7f80_0000 | m<<13
	case e == 0:
		if m == 0 {
			return sign
		}
		// Subnormal half: normalise into the single format.
		ex := -14
		for m&0x400 == 0 {
			m <<= 1
			ex--
		}
		m &= 0x3ff
		return sign | uint32(ex+127)<<23 | m<<13
	default:
		return sign | uint32(e-15+127)<<23 | m<<13
	}
}

// hToF64Bits widens a half to the exact double-precision bit pattern.
func hToF64Bits(b uint16) uint64 {
	sign := uint64(b&hSignBit) << 48
	e := hExp(b)
	m := uint64(hMant(b))
	switch {
	case e == 0x1f:
		return sign | 0x7ff0_0000_0000_0000 | m<<42
	case e == 0:
		if m == 0 {
			return sign
		}
		ex := -14
		for m&0x400 == 0 {
			m <<= 1
			ex--
		}
		m &= 0x3ff
		return sign | uint64(ex+1023)<<52 | m<<42
	default:
		return sign | uint64(e-15+1023)<<52 | m<<42
	}
}

// ---------------------------------------------------------------------------
// Rounding
// ---------------------------------------------------------------------------

// roundH rounds the finite value v to binary16 with mode rm and returns the
// encoding plus the raised flags.  v must be exact (or, for div/sqrt, accurate
// to fpPrec bits).
func roundH(v *big.Float, rm uint8) (uint16, uint8) {
	var flags uint8
	var sign uint16
	if v.Signbit() {
		sign = hSignBit
	}
	if v.IsInf() {
		// Infinities convert to the matching infinity with no flags.
		return sign | hInf, 0
	}
	av := new(big.Float).SetPrec(fpPrec).Abs(v)
	if av.Sign() == 0 {
		return sign, 0
	}
	// av = f*2^e with 0.5 <= f < 1, so av is in [2^(e-1), 2^e).
	e := av.MantExp(nil)
	q := e - 11 // quantum exponent: 10 fraction bits below the leading one
	if q < -24 {
		q = -24 // subnormal quantum
	}
	s := new(big.Float).SetPrec(fpPrec).SetMantExp(av, -q)
	n, acc := s.Int(nil)
	inexact := acc != big.Exact
	up := false
	if inexact {
		fr := new(big.Float).SetPrec(fpPrec).Sub(s,
			new(big.Float).SetPrec(fpPrec).SetInt(n))
		half := new(big.Float).SetPrec(fpPrec).SetFloat64(0.5)
		switch rm {
		case rmRNE:
			c := fr.Cmp(half)
			up = c > 0 || (c == 0 && n.Bit(0) == 1)
		case rmRMM:
			up = fr.Cmp(half) >= 0
		case rmRUP:
			up = sign == 0
		case rmRDN:
			up = sign != 0
		}
	}
	if up {
		n.Add(n, big.NewInt(1))
	}
	// Rounding up may carry out of the 11-bit significand (2047 -> 2048):
	// 2048 * 2^q is the next binade, 1024 * 2^(q+1).
	if n.BitLen() > 11 {
		n.Rsh(n, 1)
		q++
	}
	if n.BitLen() > 11 || q+25 > 30 {
		// The rounded result does not fit the largest finite half.
		return sign | hInf, ffOF | ffNX
	}
	if n.Sign() == 0 || (q == -24 && n.BitLen() <= 10) {
		// Zero or subnormal.
		if inexact {
			flags |= ffUF | ffNX
		}
		return sign | uint16(n.Uint64()), flags
	}
	if inexact {
		flags |= ffNX
	}
	return sign | uint16(q+25)<<10 | uint16(n.Uint64()-1024), flags
}

// roundInt rounds the finite value v to an integer with mode rm.
func roundInt(v *big.Float, rm uint8) (*big.Int, bool) {
	neg := v.Signbit()
	av := new(big.Float).SetPrec(fpPrec).Abs(v)
	n, acc := av.Int(nil)
	if acc == big.Exact {
		if neg {
			n.Neg(n)
		}
		return n, false
	}
	fr := new(big.Float).SetPrec(fpPrec).Sub(av,
		new(big.Float).SetPrec(fpPrec).SetInt(n))
	half := new(big.Float).SetPrec(fpPrec).SetFloat64(0.5)
	up := false
	switch rm {
	case rmRNE:
		c := fr.Cmp(half)
		up = c > 0 || (c == 0 && n.Bit(0) == 1)
	case rmRMM:
		up = fr.Cmp(half) >= 0
	case rmRUP:
		up = !neg
	case rmRDN:
		up = neg
	}
	if up {
		n.Add(n, big.NewInt(1))
	}
	if neg {
		n.Neg(n)
	}
	return n, true
}

// ---------------------------------------------------------------------------
// Execution
// ---------------------------------------------------------------------------

type fpu struct {
	st    *State
	in    Inst
	rm    uint8
	flags uint8
}

func (f *fpu) setF(rd uint8, b uint16) { f.st.F[rd] = upperMask | uint64(b) }

// hArg reads an f register as a half operand.  A value that is not NaN-boxed
// is replaced by the canonical NaN (which is quiet, hence raises no NV).
func (f *fpu) hArg(reg uint8) (uint16, bool) {
	v := f.st.F[reg]
	if v>>16 != upperMask>>16 {
		return hCanon, false
	}
	b := uint16(v)
	return b, hIsSNaN(b)
}

func (f *fpu) result(rd uint8, v *big.Float) {
	bits, fl := roundH(v, f.rm)
	f.flags |= fl
	f.setF(rd, bits)
}

func resolveRM(st *State, rm uint8) (uint8, bool) {
	if rm == rmDyn {
		rm = uint8(st.CSR[CsrFrm] & 7)
	}
	if rm > rmRMM {
		return 0, false
	}
	return rm, true
}

// execFP executes one floating-point instruction.  A non-nil trap means the
// instruction did not retire (reserved rounding mode, misaligned or faulting
// memory access).
func execFP(st *State, in Inst, bus Bus) *Trap {
	if (in.FpWidth == 32 || in.FpWidth == 64) && in.FpDstWidth != 16 {
		return execFD(st, in, bus)
	}
	addr := func() uint64 { return st.X[in.Rs1] + uint64(in.Imm) }

	// mstatus.FS becomes dirty as soon as floating-point state is touched.
	st.CSR[CsrMstatus] |= MstatusFS

	switch in.FpOp {
	case FpLoadH:
		a := addr()
		if !aligned(a, 2) {
			return &Trap{Cause: CauseLoadMisalign, Tval: a}
		}
		v, err := bus.Read(a, 2)
		if err != nil {
			return &Trap{Cause: CauseLoadAccess, Tval: a}
		}
		st.F[in.Rd] = upperMask | v&0xffff
		return nil
	case FpStoreH:
		a := addr()
		if !aligned(a, 2) {
			return &Trap{Cause: CauseStoreMisalign, Tval: a}
		}
		if err := bus.Write(a, 2, st.F[in.Rs2]&0xffff); err != nil {
			return &Trap{Cause: CauseStoreAccess, Tval: a}
		}
		st.noteStore(a, 2)
		return nil
	case FpMvXH: // bit transfer, no NaN-boxing check, sign-extended
		st.X[in.Rd] = uint64(int64(int16(uint16(st.F[in.Rs1]))))
		return nil
	case FpMvHX: // bit transfer, result NaN-boxed
		st.F[in.Rd] = upperMask | st.X[in.Rs1]&0xffff
		return nil
	}

	rm, ok := resolveRM(st, in.Rm)
	if !ok {
		return &Trap{Cause: CauseIllegal, Tval: uint64(in.Raw)}
	}
	f := &fpu{st: st, in: in, rm: rm}
	f.run()
	st.CSR[CsrFflags] = (st.CSR[CsrFflags] | uint64(f.flags)) & 0x1f
	return nil
}

func (f *fpu) run() {
	switch f.in.FpOp {
	case FpAddH:
		f.arith(0)
	case FpSubH:
		f.arith(1)
	case FpMulH:
		f.mul()
	case FpDivH:
		f.div()
	case FpSqrtH:
		f.sqrt()
	case FpSgnjH, FpSgnjnH, FpSgnjxH:
		f.sgnj()
	case FpMinH, FpMaxH:
		f.minmax(f.in.FpOp == FpMaxH)
	case FpEqH, FpLtH, FpLeH:
		f.cmp()
	case FpClassH:
		a, _ := f.hArg(f.in.Rs1)
		f.st.X[f.in.Rd] = hFclass(a)
	case FpCvtWH:
		f.cvtToInt(true, 32)
	case FpCvtWuH:
		f.cvtToInt(false, 32)
	case FpCvtLH:
		f.cvtToInt(true, 64)
	case FpCvtLuH:
		f.cvtToInt(false, 64)
	case FpCvtHW:
		f.cvtFromInt(true, 32)
	case FpCvtHWu:
		f.cvtFromInt(false, 32)
	case FpCvtHL:
		f.cvtFromInt(true, 64)
	case FpCvtHLu:
		f.cvtFromInt(false, 64)
	case FpCvtSH, FpCvtDH:
		f.widen()
	case FpCvtHS, FpCvtHD:
		f.narrow()
	case FpMaddH, FpMsubH, FpNmsubH, FpNmaddH:
		f.fma()
	}
}

// arith implements fadd.h / fsub.h (sub == add with the second sign flipped).
func (f *fpu) arith(flipB int) {
	a, as := f.hArg(f.in.Rs1)
	b, bs := f.hArg(f.in.Rs2)
	if flipB != 0 {
		b ^= hSignBit
	}
	if as || bs {
		f.flags |= ffNV
	}
	if hIsNaN(a) || hIsNaN(b) {
		f.setF(f.in.Rd, hCanon)
		return
	}
	an, bn := hNeg(a), hNeg(b)
	if hIsInf(a) && hIsInf(b) {
		if an != bn {
			f.flags |= ffNV
			f.setF(f.in.Rd, hCanon)
			return
		}
		f.setF(f.in.Rd, a)
		return
	}
	if hIsInf(a) {
		f.setF(f.in.Rd, a)
		return
	}
	if hIsInf(b) {
		f.setF(f.in.Rd, b)
		return
	}
	v := new(big.Float).SetPrec(fpPrec).Add(hBig(a), hBig(b))
	if v.Sign() == 0 {
		// @spec-why: big.Float loses the sign of an exact zero, so the IEEE
		// rule is applied explicitly: the sum of two zeros keeps a common
		// sign; every other exact zero is +0 except under roundTowardNegative.
		neg := f.rm == rmRDN
		if hIsZero(a) && hIsZero(b) {
			neg = an && bn
			if an != bn {
				neg = f.rm == rmRDN
			}
		}
		if neg {
			f.setF(f.in.Rd, hSignBit)
		} else {
			f.setF(f.in.Rd, 0)
		}
		return
	}
	f.result(f.in.Rd, v)
}

func (f *fpu) mul() {
	a, as := f.hArg(f.in.Rs1)
	b, bs := f.hArg(f.in.Rs2)
	if as || bs {
		f.flags |= ffNV
	}
	neg := hNeg(a) != hNeg(b)
	if hIsInf(a) && hIsZero(b) || hIsZero(a) && hIsInf(b) {
		f.flags |= ffNV
		f.setF(f.in.Rd, hCanon)
		return
	}
	if hIsNaN(a) || hIsNaN(b) {
		f.setF(f.in.Rd, hCanon)
		return
	}
	if hIsInf(a) || hIsInf(b) {
		f.setF(f.in.Rd, infBits(neg))
		return
	}
	if hIsZero(a) || hIsZero(b) {
		f.setF(f.in.Rd, zeroBits(neg))
		return
	}
	v := new(big.Float).SetPrec(fpPrec).Mul(hBig(a), hBig(b))
	f.result(f.in.Rd, v)
}

func (f *fpu) div() {
	a, as := f.hArg(f.in.Rs1)
	b, bs := f.hArg(f.in.Rs2)
	if as || bs {
		f.flags |= ffNV
	}
	neg := hNeg(a) != hNeg(b)
	switch {
	case hIsNaN(a) || hIsNaN(b):
		f.setF(f.in.Rd, hCanon)
	case hIsInf(a) && hIsInf(b), hIsZero(a) && hIsZero(b):
		f.flags |= ffNV
		f.setF(f.in.Rd, hCanon)
	case hIsInf(a):
		f.setF(f.in.Rd, infBits(neg))
	case hIsZero(b):
		f.flags |= ffDZ
		f.setF(f.in.Rd, infBits(neg))
	case hIsInf(b), hIsZero(a):
		f.setF(f.in.Rd, zeroBits(neg))
	default:
		v := new(big.Float).SetPrec(fpPrec).Quo(hBig(a), hBig(b))
		f.result(f.in.Rd, v)
	}
}

func (f *fpu) sqrt() {
	a, as := f.hArg(f.in.Rs1)
	if as {
		f.flags |= ffNV
	}
	switch {
	case hIsNaN(a):
		f.setF(f.in.Rd, hCanon)
	case hNeg(a) && !hIsZero(a):
		f.flags |= ffNV
		f.setF(f.in.Rd, hCanon)
	case hIsZero(a):
		f.setF(f.in.Rd, a) // sqrt(-0) = -0
	case hIsInf(a):
		f.setF(f.in.Rd, hInf)
	default:
		v := new(big.Float).SetPrec(fpPrec).Sqrt(hBig(a))
		f.result(f.in.Rd, v)
	}
}

func (f *fpu) sgnj() {
	a, _ := f.hArg(f.in.Rs1)
	b, _ := f.hArg(f.in.Rs2)
	var sign uint16
	switch f.in.FpOp {
	case FpSgnjH:
		sign = b & hSignBit
	case FpSgnjnH:
		sign = b&hSignBit ^ hSignBit
	default:
		sign = (a ^ b) & hSignBit
	}
	// Sign-injection never raises exceptions and never canonicalises NaNs;
	// the payload comes from rs1 after the NaN-boxing check.
	f.setF(f.in.Rd, a&^hSignBit|sign)
}

func (f *fpu) minmax(max bool) {
	a, as := f.hArg(f.in.Rs1)
	b, bs := f.hArg(f.in.Rs2)
	if as || bs {
		f.flags |= ffNV
	}
	switch {
	case hIsNaN(a) && hIsNaN(b):
		f.setF(f.in.Rd, hCanon)
		return
	case hIsNaN(a):
		f.setF(f.in.Rd, b)
		return
	case hIsNaN(b):
		f.setF(f.in.Rd, a)
		return
	}
	if hIsZero(a) && hIsZero(b) {
		// -0 compares equal to +0: fmin returns -0, fmax returns +0.
		negA, negB := hNeg(a), hNeg(b)
		var neg bool
		if max {
			neg = negA && negB
		} else {
			neg = negA || negB
		}
		f.setF(f.in.Rd, zeroBits(neg))
		return
	}
	c := hBig(a).Cmp(hBig(b))
	if (max && c < 0) || (!max && c > 0) {
		f.setF(f.in.Rd, b)
	} else {
		f.setF(f.in.Rd, a)
	}
}

func (f *fpu) cmp() {
	a, as := f.hArg(f.in.Rs1)
	b, bs := f.hArg(f.in.Rs2)
	nan := hIsNaN(a) || hIsNaN(b)
	// feq is quiet: only a signaling NaN raises NV.  flt/fle raise NV for any
	// NaN operand.
	if as || bs || (nan && f.in.FpOp != FpEqH) {
		f.flags |= ffNV
	}
	var r uint64
	if !nan {
		c := hBig(a).Cmp(hBig(b))
		switch f.in.FpOp {
		case FpEqH:
			if c == 0 {
				r = 1
			}
		case FpLtH:
			if c < 0 {
				r = 1
			}
		case FpLeH:
			if c <= 0 {
				r = 1
			}
		}
	}
	f.st.X[f.in.Rd] = r
}

// intSaturations returns the saturation values (as XLEN register contents) of
// the float-to-integer conversions.
func intSaturations(signed bool, width uint) (max, min uint64) {
	switch {
	case !signed:
		// 0xffffffff / 0xffffffffffffffff; the 32-bit form is
		// sign-extended to XLEN like every other fcvt.w[u] result.
		return ^uint64(0), 0
	case width == 64:
		return 1<<63 - 1, 1 << 63
	default:
		return 1<<31 - 1, ^uint64(0x7fffffff)
	}
}

func (f *fpu) cvtToInt(signed bool, width uint) {
	a, as := f.hArg(f.in.Rs1)
	if as {
		f.flags |= ffNV
	}
	max, min := intSaturations(signed, width)
	set := func(v uint64) { f.st.X[f.in.Rd] = v }
	switch {
	case hIsNaN(a):
		f.flags |= ffNV
		set(max)
		return
	case hIsInf(a):
		f.flags |= ffNV
		if hNeg(a) {
			set(min)
		} else {
			set(max)
		}
		return
	case hIsZero(a):
		set(0)
		return
	}
	n, inexact := roundInt(hBig(a), f.rm)
	// Valid range check after rounding.
	lo := new(big.Int)
	hi := new(big.Int)
	if signed {
		if width == 32 {
			lo.SetInt64(-1 << 31)
			hi.SetInt64(1<<31 - 1)
		} else {
			lo.SetInt64(-1 << 63)
			hi.SetUint64(1<<63 - 1)
		}
	} else {
		lo.SetInt64(0)
		if width == 32 {
			hi.SetUint64(1<<32 - 1)
		} else {
			hi.SetUint64(^uint64(0))
		}
	}
	if n.Cmp(lo) < 0 {
		f.flags |= ffNV
		set(min)
		return
	}
	if n.Cmp(hi) > 0 {
		f.flags |= ffNV
		set(max)
		return
	}
	if inexact {
		f.flags |= ffNX
	}
	if signed {
		set(uint64(n.Int64()))
		return
	}
	if width == 32 {
		set(uint64(int64(int32(uint32(n.Uint64())))))
		return
	}
	set(n.Uint64())
}

func (f *fpu) cvtFromInt(signed bool, width uint) {
	x := f.st.X[f.in.Rs1]
	var v *big.Float
	if signed {
		n := int64(x)
		if width == 32 {
			n = int64(int32(x))
		}
		v = new(big.Float).SetPrec(fpPrec).SetInt64(n)
	} else {
		u := x
		if width == 32 {
			u = uint64(uint32(x))
		}
		v = new(big.Float).SetPrec(fpPrec).SetUint64(u)
	}
	f.result(f.in.Rd, v)
}

// widen implements fcvt.s.h (FpCvtSH) and fcvt.d.h (FpCvtDH).
func (f *fpu) widen() {
	a, as := f.hArg(f.in.Rs1)
	if as {
		f.flags |= ffNV
	}
	if hIsNaN(a) {
		if f.in.FpOp == FpCvtSH {
			f.st.F[f.in.Rd] = singleCanon
		} else {
			f.st.F[f.in.Rd] = doubleCanon
		}
		return
	}
	if f.in.FpOp == FpCvtSH {
		f.st.F[f.in.Rd] = upper32 | uint64(hToF32Bits(a))
		return
	}
	f.st.F[f.in.Rd] = hToF64Bits(a)
}

// narrow implements fcvt.h.s (FpCvtHS) and fcvt.h.d (FpCvtHD).
func (f *fpu) narrow() {
	v := f.st.F[f.in.Rs1]
	var val *big.Float
	if f.in.FpOp == FpCvtHS {
		if v>>32 != 0xffff_ffff {
			// Not a NaN-boxed single: treated as the canonical NaN.
			f.setF(f.in.Rd, hCanon)
			return
		}
		b := uint32(v)
		if b&0x7f80_0000 == 0x7f80_0000 && b&0x007f_ffff != 0 {
			if b&0x0040_0000 == 0 {
				f.flags |= ffNV
			}
			f.setF(f.in.Rd, hCanon)
			return
		}
		val = new(big.Float).SetPrec(fpPrec).SetFloat64(float64(math.Float32frombits(b)))
	} else {
		b := v
		if b&0x7ff0_0000_0000_0000 == 0x7ff0_0000_0000_0000 && b&0x000f_ffff_ffff_ffff != 0 {
			if b&0x0008_0000_0000_0000 == 0 {
				f.flags |= ffNV
			}
			f.setF(f.in.Rd, hCanon)
			return
		}
		val = new(big.Float).SetPrec(fpPrec).SetFloat64(math.Float64frombits(b))
	}
	f.result(f.in.Rd, val)
}

func (f *fpu) fma() {
	a, as := f.hArg(f.in.Rs1)
	b, bs := f.hArg(f.in.Rs2)
	c, cs := f.hArg(f.in.Rs3)
	if as || bs || cs {
		f.flags |= ffNV
	}
	// ∞ × 0 is invalid even when the addend is a quiet NaN.
	badProduct := (hIsInf(a) && hIsZero(b)) || (hIsZero(a) && hIsInf(b))
	if badProduct {
		f.flags |= ffNV
	}
	if badProduct || hIsNaN(a) || hIsNaN(b) || hIsNaN(c) {
		f.setF(f.in.Rd, hCanon)
		return
	}

	// The four fused forms differ only in which of the two terms is negated;
	// negating a half is an exact sign-bit flip, so the operands are rewritten
	// once and the rest of the routine is the plain a*b+c path.
	if f.in.FpOp == FpNmsubH || f.in.FpOp == FpNmaddH {
		a ^= hSignBit
	}
	if f.in.FpOp == FpMsubH || f.in.FpOp == FpNmaddH {
		c ^= hSignBit
	}
	pneg := hNeg(a) != hNeg(b)
	cneg := hNeg(c)

	// Infinite product.
	if hIsInf(a) || hIsInf(b) {
		if hIsInf(c) && hNeg(c) != pneg {
			f.flags |= ffNV
			f.setF(f.in.Rd, hCanon)
			return
		}
		f.setF(f.in.Rd, infBits(pneg))
		return
	}
	if hIsInf(c) {
		f.setF(f.in.Rd, c)
		return
	}

	prod := new(big.Float).SetPrec(fpPrec)
	if hIsZero(a) || hIsZero(b) {
		prod.SetInt64(0)
	} else {
		prod.Mul(hBig(a), hBig(b))
	}
	v := new(big.Float).SetPrec(fpPrec).Add(prod, hBig(c))
	if v.Sign() == 0 {
		// The sign of an exact zero: two zeros keep a common sign, otherwise
		// +0 except under roundTowardNegative.
		neg := f.rm == rmRDN
		if (hIsZero(a) || hIsZero(b)) && hIsZero(c) {
			neg = pneg && cneg
			if pneg != cneg {
				neg = f.rm == rmRDN
			}
		}
		if neg {
			f.setF(f.in.Rd, hSignBit)
		} else {
			f.setF(f.in.Rd, 0)
		}
		return
	}
	f.result(f.in.Rd, v)
}

func infBits(neg bool) uint16 {
	if neg {
		return hSignBit | hInf
	}
	return hInf
}

func zeroBits(neg bool) uint16 {
	if neg {
		return hSignBit
	}
	return 0
}
