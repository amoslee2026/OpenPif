package isa

import "math/big"

// This file implements the RV64F (binary32) and RV64D (binary64) functional
// semantics on top of the same infinities/NaN/flags/rounding rules as the Zfh
// path in fp.go.  All arithmetic is performed in a 4096-bit big.Float and
// rounded exactly once to the destination format with the selected rounding
// mode, so directed rounding and subnormals are bit-exact.
//
// Narrow (binary32) values are NaN-boxed in the 64-bit f register; a value
// that is not NaN-boxed reads as the canonical NaN.  binary64 values occupy
// the whole register.
//
// The instruction selectors reuse the historical Zfh FpOp names (FpAddH,
// FpCvtWH, ...); the operation class is width-independent and FpWidth /
// FpDstWidth carry the precision.  This keeps the core's PRF port
// classification valid without touching core/**.

// fdFmt is one IEEE 754 binary interchange format.
type fdFmt struct {
	width    uint8
	prec     int // significand bits, including the implicit leading one
	expBits  uint
	mantBits int
	bias     int
	emax     int
	emin     int
}

var (
	fdSingle = fdFmt{width: 32, prec: 24, expBits: 8, mantBits: 23, bias: 127, emax: 127, emin: -126}
	fdDouble = fdFmt{width: 64, prec: 53, expBits: 11, mantBits: 52, bias: 1023, emax: 1023, emin: -1022}
)

const (
	// fdWorkPrec is far above any exact F/D operation (a fused double
	// multiply-add needs ~3300 bits including exponent alignment).
	fdWorkPrec = 4096
	// fdSingleBox is the NaN-box of a binary32 value in an f register.
	fdSingleBox = uint64(0xffff_ffff) << 32
)

func fdFormat(width uint8) (fdFmt, bool) {
	switch width {
	case 32:
		return fdSingle, true
	case 64:
		return fdDouble, true
	}
	return fdFmt{}, false
}

func (f fdFmt) signBit() uint64  { return uint64(1) << (f.width - 1) }
func (f fdFmt) fracMask() uint64 { return uint64(1)<<f.mantBits - 1 }
func (f fdFmt) expMask() uint64  { return uint64(1)<<f.expBits - 1 }
func (f fdFmt) infBits() uint64  { return f.expMask() << f.mantBits }
func (f fdFmt) canon() uint64 {
	return f.infBits() | uint64(1)<<(f.mantBits-1)
}
func (f fdFmt) exp(b uint64) uint64  { return b >> f.mantBits & f.expMask() }
func (f fdFmt) frac(b uint64) uint64 { return b & f.fracMask() }
func (f fdFmt) isNaN(b uint64) bool {
	return f.exp(b) == f.expMask() && f.frac(b) != 0
}
func (f fdFmt) isSNaN(b uint64) bool {
	return f.isNaN(b) && b&(uint64(1)<<(f.mantBits-1)) == 0
}
func (f fdFmt) isInf(b uint64) bool {
	return f.exp(b) == f.expMask() && f.frac(b) == 0
}
func (f fdFmt) isZero(b uint64) bool { return b&^f.signBit() == 0 }
func (f fdFmt) neg(b uint64) uint64  { return b ^ f.signBit() }

// set writes a result into the f register, NaN-boxing binary32 values.
func (f fdFmt) set(st *State, rd uint8, bits uint64) {
	if f.width == 32 {
		st.F[rd] = fdSingleBox | bits&0xffff_ffff
		return
	}
	st.F[rd] = bits
}

// arg reads an operand.  A non-NaN-boxed binary32 value reads as the
// canonical NaN with no invalid flag (RISC-V NaN-boxing rule).
func (f fdFmt) arg(st *State, reg uint8) (uint64, bool) {
	v := st.F[reg]
	if f.width == 32 {
		if v>>32 != 0xffff_ffff {
			return f.canon(), false
		}
		b := v & 0xffff_ffff
		return b, f.isSNaN(b)
	}
	return v, f.isSNaN(v)
}

// bigOf returns the exact value of a finite encoding.
func (f fdFmt) bigOf(b uint64) *big.Float {
	e := int(f.exp(b))
	m := f.frac(b)
	q := 1 - f.bias - f.mantBits // subnormal quantum exponent
	sig := m
	if e != 0 {
		sig = m | uint64(1)<<f.mantBits
		q = e - f.bias - f.mantBits
	}
	v := new(big.Float).SetPrec(fdWorkPrec)
	v.SetMantExp(new(big.Float).SetPrec(fdWorkPrec).SetUint64(sig), q)
	if b&f.signBit() != 0 {
		v.Neg(v)
	}
	return v
}

// round rounds a finite value to f with mode rm, returning the encoding and
// the raised flags.
func (f fdFmt) round(v *big.Float, rm uint8) (uint64, uint8) {
	sign := uint64(0)
	if v.Signbit() {
		sign = f.signBit()
	}
	if v.IsInf() {
		return sign | f.infBits(), 0
	}
	av := new(big.Float).SetPrec(fdWorkPrec).Abs(v)
	if av.Sign() == 0 {
		return sign, 0
	}
	e := av.MantExp(nil)
	q := e - f.prec
	minq := f.emin - (f.prec - 1)
	if q < minq {
		q = minq
	}
	s := new(big.Float).SetPrec(fdWorkPrec).SetMantExp(av, -q)
	n, acc := s.Int(nil)
	inexact := acc != big.Exact
	if inexact {
		fr := new(big.Float).SetPrec(fdWorkPrec).Sub(s,
			new(big.Float).SetPrec(fdWorkPrec).SetInt(n))
		half := new(big.Float).SetPrec(fdWorkPrec).SetFloat64(0.5)
		up := false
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
		if up {
			n.Add(n, big.NewInt(1))
		}
	}
	if n.BitLen() > f.prec {
		n.Rsh(n, 1)
		q++
	}
	if n.Sign() == 0 {
		if inexact {
			return sign, ffUF | ffNX
		}
		return sign, 0
	}
	if q+n.BitLen()-1 > f.emax {
		return sign | f.infBits(), ffOF | ffNX
	}
	if n.BitLen() < f.prec {
		// Subnormal (or zero, handled above).  Tininess is detected after
		// rounding, per RISC-V/IEEE 754-2008.
		fl := uint8(0)
		if inexact {
			fl = ffUF | ffNX
		}
		return sign | n.Uint64(), fl
	}
	be := q + f.prec - 1 + f.bias
	frac := n.Uint64() - uint64(1)<<(f.prec-1)
	fl := uint8(0)
	if inexact {
		fl = ffNX
	}
	return sign | uint64(be)<<f.mantBits | frac, fl
}

func fdIsNaNAny(a, b uint64, f fdFmt) bool {
	return f.isNaN(a) || f.isNaN(b)
}

// fdAdd implements fadd/fsub (b is already sign-flipped for fsub).
func fdAdd(f fdFmt, a, b uint64, rm uint8) (uint64, uint8) {
	if f.isNaN(a) || f.isNaN(b) {
		fl := uint8(0)
		if f.isSNaN(a) || f.isSNaN(b) {
			fl = ffNV
		}
		return f.canon(), fl
	}
	if f.isInf(a) || f.isInf(b) {
		if f.isInf(a) && f.isInf(b) &&
			(a&f.signBit()) != (b&f.signBit()) {
			return f.canon(), ffNV
		}
		if f.isInf(a) {
			return a, 0
		}
		return b, 0
	}
	v := new(big.Float).SetPrec(fdWorkPrec).Add(f.bigOf(a), f.bigOf(b))
	return f.round(v, rm)
}

// fdMul implements fmul.
func fdMul(f fdFmt, a, b uint64, rm uint8) (uint64, uint8) {
	if f.isNaN(a) || f.isNaN(b) {
		fl := uint8(0)
		if f.isSNaN(a) || f.isSNaN(b) {
			fl = ffNV
		}
		return f.canon(), fl
	}
	if (f.isInf(a) && f.isZero(b)) || (f.isZero(a) && f.isInf(b)) {
		return f.canon(), ffNV
	}
	sign := (a ^ b) & f.signBit()
	if f.isInf(a) || f.isInf(b) {
		return sign | f.infBits(), 0
	}
	if f.isZero(a) || f.isZero(b) {
		return sign, 0
	}
	v := new(big.Float).SetPrec(fdWorkPrec).Mul(f.bigOf(a), f.bigOf(b))
	return f.round(v, rm)
}

// fdDiv implements fdiv.
func fdDiv(f fdFmt, a, b uint64, rm uint8) (uint64, uint8) {
	if f.isNaN(a) || f.isNaN(b) {
		fl := uint8(0)
		if f.isSNaN(a) || f.isSNaN(b) {
			fl = ffNV
		}
		return f.canon(), fl
	}
	if (f.isInf(a) && f.isInf(b)) || (f.isZero(a) && f.isZero(b)) {
		return f.canon(), ffNV
	}
	sign := (a ^ b) & f.signBit()
	if f.isInf(a) {
		return sign | f.infBits(), 0
	}
	if f.isInf(b) {
		return sign, 0
	}
	if f.isZero(b) {
		return sign | f.infBits(), ffDZ
	}
	if f.isZero(a) {
		return sign, 0
	}
	v := new(big.Float).SetPrec(fdWorkPrec).Quo(f.bigOf(a), f.bigOf(b))
	return f.round(v, rm)
}

// fdSqrt implements fsqrt.
func fdSqrt(f fdFmt, a uint64, rm uint8) (uint64, uint8) {
	if f.isNaN(a) {
		fl := uint8(0)
		if f.isSNaN(a) {
			fl = ffNV
		}
		return f.canon(), fl
	}
	if (a & f.signBit()) != 0 {
		if f.isZero(a) {
			return a, 0 // -0 -> -0
		}
		return f.canon(), ffNV
	}
	if f.isInf(a) {
		return a, 0
	}
	if f.isZero(a) {
		return a, 0
	}
	v := new(big.Float).SetPrec(fdWorkPrec).Sqrt(f.bigOf(a))
	return f.round(v, rm)
}

// fdFMA implements the four fused forms.  The product is exact in the working
// precision and the sum is rounded once.
func fdFMA(f fdFmt, a, b, c uint64, op uint8, rm uint8) (uint64, uint8) {
	negProd := op == FpNmsubH || op == FpNmaddH
	negAdd := op == FpMsubH || op == FpNmaddH

	// 0 * inf is invalid even when the addend is a (quiet) NaN.
	if (f.isInf(a) && f.isZero(b)) || (f.isZero(a) && f.isInf(b)) {
		return f.canon(), ffNV
	}
	if f.isNaN(a) || f.isNaN(b) || f.isNaN(c) {
		fl := uint8(0)
		if f.isSNaN(a) || f.isSNaN(b) || f.isSNaN(c) {
			fl = ffNV
		}
		return f.canon(), fl
	}

	psign := (a ^ b) & f.signBit()
	if negProd {
		psign = f.neg(psign)
	}
	if f.isInf(a) || f.isInf(b) {
		if f.isInf(c) {
			csign := c & f.signBit()
			if negAdd {
				csign = f.neg(csign)
			}
			if csign != psign {
				return f.canon(), ffNV // inf - inf
			}
			return psign | f.infBits(), 0
		}
		return psign | f.infBits(), 0
	}
	if f.isInf(c) {
		out := c
		if negAdd {
			out = f.neg(out)
		}
		return out, 0
	}

	p := new(big.Float).SetPrec(fdWorkPrec).Mul(f.bigOf(a), f.bigOf(b))
	if negProd {
		p.Neg(p)
	}
	add := f.bigOf(c)
	if negAdd {
		add.Neg(add)
	}
	v := new(big.Float).SetPrec(fdWorkPrec).Add(p, add)
	return f.round(v, rm)
}

// fdMinMax implements fmin/fmax with the RISC-V NaN and signed-zero rules.
func fdMinMax(f fdFmt, a uint64, as bool, b uint64, bs bool, isMax bool) (uint64, uint8) {
	fl := uint8(0)
	if as || bs {
		fl = ffNV
	}
	an, bn := f.isNaN(a), f.isNaN(b)
	switch {
	case an && bn:
		return f.canon(), fl
	case an:
		return b, fl
	case bn:
		return a, fl
	}
	asign := a&f.signBit() != 0
	bsign := b&f.signBit() != 0
	if f.isZero(a) && f.isZero(b) {
		if asign == bsign {
			return a, fl
		}
		// -0 is less than +0.
		neg := a
		if !asign {
			neg = b
		}
		if isMax {
			return f.neg(neg), fl
		}
		return neg, fl
	}
	if f.isInf(a) || f.isInf(b) {
		// Both infinite is handled here too; only the sign matters.
		if f.isInf(a) {
			if (isMax && !asign) || (!isMax && asign) {
				return a, fl
			}
			return b, fl
		}
		if (isMax && !bsign) || (!isMax && bsign) {
			return b, fl
		}
		return a, fl
	}
	c := f.bigOf(a).Cmp(f.bigOf(b))
	if isMax {
		if c >= 0 {
			return a, fl
		}
		return b, fl
	}
	if c <= 0 {
		return a, fl
	}
	return b, fl
}

func fdBool(b bool) uint64 {
	if b {
		return 1
	}
	return 0
}

// fdClass implements fclass for a format.
func fdClass(f fdFmt, b uint64) uint64 {
	neg := b&f.signBit() != 0
	switch {
	case f.isNaN(b):
		if f.isSNaN(b) {
			return 1 << 8
		}
		return 1 << 9
	case f.isInf(b):
		if neg {
			return 1 << 0
		}
		return 1 << 7
	case f.isZero(b):
		if neg {
			return 1 << 3
		}
		return 1 << 4
	case f.exp(b) == 0:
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

// fdToInt converts a floating value to a 32- or 64-bit integer.  NaN and
// out-of-range values saturate per the RISC-V rules and set NV.
func fdToInt(f fdFmt, a uint64, rm uint8, signed bool, bits uint) (uint64, uint8) {
	var fl uint8
	nanMax := uint64(1)<<(bits-1) - 1
	if !signed {
		nanMax = uint64(1)<<bits - 1
	}
	if f.isNaN(a) {
		return nanMax, ffNV
	}
	if f.isInf(a) {
		if a&f.signBit() != 0 {
			if signed {
				return uint64(1) << (bits - 1), ffNV
			}
			return 0, ffNV
		}
		return nanMax, ffNV
	}
	n, inexact := roundInt(f.bigOf(a), rm)
	if inexact {
		fl |= ffNX
	}
	lo := new(big.Int).Neg(new(big.Int).Lsh(big.NewInt(1), bits-1))
	hi := new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), bits-1), big.NewInt(1))
	if !signed {
		lo = big.NewInt(0)
		hi = new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), bits), big.NewInt(1))
	}
	if n.Cmp(lo) < 0 {
		if signed {
			return uint64(1) << (bits - 1), fl | ffNV
		}
		return 0, fl | ffNV
	}
	if n.Cmp(hi) > 0 {
		return nanMax, fl | ffNV
	}
	v := n.Uint64()
	if signed && bits == 32 {
		v = uint64(int64(int32(v)))
	}
	if !signed && bits == 32 {
		v &= 0xffff_ffff
	}
	return v, fl
}

// fdFromInt converts an integer to a floating value.
func fdFromInt(f fdFmt, x uint64, signed bool, bits uint, rm uint8) (uint64, uint8) {
	var v *big.Float
	switch {
	case signed && bits == 32:
		v = new(big.Float).SetPrec(fdWorkPrec).SetInt64(int64(int32(x)))
	case signed && bits == 64:
		v = new(big.Float).SetPrec(fdWorkPrec).SetInt64(int64(x))
	case !signed && bits == 32:
		v = new(big.Float).SetPrec(fdWorkPrec).SetUint64(uint64(uint32(x)))
	default:
		v = new(big.Float).SetPrec(fdWorkPrec).SetUint64(x)
	}
	return f.round(v, rm)
}

// fdConvert converts between two floating formats.
func fdConvert(src, dst fdFmt, a uint64, rm uint8) (uint64, uint8) {
	if src.isNaN(a) {
		fl := uint8(0)
		if src.isSNaN(a) {
			fl = ffNV
		}
		return dst.canon(), fl
	}
	sign := uint64(0)
	if a&src.signBit() != 0 {
		sign = dst.signBit()
	}
	if src.isInf(a) {
		return sign | dst.infBits(), 0
	}
	return dst.round(src.bigOf(a), rm)
}

// execFD executes F/D instructions (FpWidth 32 or 64).  execFP keeps the Zfh
// (FpWidth 16) path.
func execFD(st *State, in Inst, bus Bus) *Trap {
	f, ok := fdFormat(in.FpWidth)
	if !ok {
		return &Trap{Cause: CauseIllegal, Tval: uint64(in.Raw)}
	}
	st.CSR[CsrMstatus] |= MstatusFS

	switch in.FpOp {
	case FpLoadH:
		a := st.X[in.Rs1] + uint64(in.Imm)
		size := uint8(4)
		if f.width == 64 {
			size = 8
		}
		if !aligned(a, size) {
			return &Trap{Cause: CauseLoadMisalign, Tval: a}
		}
		v, err := bus.Read(a, size)
		if err != nil {
			return &Trap{Cause: CauseLoadAccess, Tval: a}
		}
		f.set(st, in.Rd, v)
		return nil
	case FpStoreH:
		a := st.X[in.Rs1] + uint64(in.Imm)
		size := uint8(4)
		if f.width == 64 {
			size = 8
		}
		if !aligned(a, size) {
			return &Trap{Cause: CauseStoreMisalign, Tval: a}
		}
		v := st.F[in.Rs2]
		if f.width == 32 {
			v &= 0xffff_ffff // FSW stores the low 32 bits unconditionally
		}
		if err := bus.Write(a, size, v); err != nil {
			return &Trap{Cause: CauseStoreAccess, Tval: a}
		}
		st.noteStore(a, size)
		return nil
	case FpMvXH:
		if f.width == 32 {
			st.X[in.Rd] = uint64(int64(int32(st.F[in.Rs1])))
		} else {
			st.X[in.Rd] = st.F[in.Rs1]
		}
		return nil
	case FpMvHX:
		f.set(st, in.Rd, st.X[in.Rs1])
		return nil
	}

	a, as := f.arg(st, in.Rs1)
	switch in.FpOp {
	case FpSgnjH, FpSgnjnH, FpSgnjxH:
		b, _ := f.arg(st, in.Rs2)
		sign := f.signBit()
		var s uint64
		switch in.FpOp {
		case FpSgnjH:
			s = b & sign
		case FpSgnjnH:
			s = ^b & sign
		default:
			s = (a ^ b) & sign
		}
		f.set(st, in.Rd, a&^sign|s)
		return nil
	case FpMinH, FpMaxH:
		b, bs := f.arg(st, in.Rs2)
		v, fl := fdMinMax(f, a, as, b, bs, in.FpOp == FpMaxH)
		st.CSR[CsrFflags] = (st.CSR[CsrFflags] | uint64(fl)) & 0x1f
		f.set(st, in.Rd, v)
		return nil
	case FpEqH, FpLtH, FpLeH:
		b, bs := f.arg(st, in.Rs2)
		var fl uint8
		nan := f.isNaN(a) || f.isNaN(b)
		switch in.FpOp {
		case FpEqH:
			if as || bs {
				fl = ffNV
			}
		default:
			if nan {
				fl = ffNV
			}
		}
		res := uint64(0)
		if !nan {
			c := f.bigOf(a).Cmp(f.bigOf(b))
			switch in.FpOp {
			case FpEqH:
				res = fdBool(c == 0)
			case FpLtH:
				res = fdBool(c < 0)
			case FpLeH:
				res = fdBool(c <= 0)
			}
		}
		st.CSR[CsrFflags] = (st.CSR[CsrFflags] | uint64(fl)) & 0x1f
		if in.Rd != 0 {
			st.X[in.Rd] = res
		}
		return nil
	case FpClassH:
		if in.Rd != 0 {
			st.X[in.Rd] = fdClass(f, a)
		}
		return nil
	}

	rm, ok := resolveRM(st, in.Rm)
	if !ok {
		return &Trap{Cause: CauseIllegal, Tval: uint64(in.Raw)}
	}
	var bits uint64
	var fl uint8
	switch in.FpOp {
	case FpAddH:
		b, _ := f.arg(st, in.Rs2)
		bits, fl = fdAdd(f, a, b, rm)
	case FpSubH:
		b, _ := f.arg(st, in.Rs2)
		bits, fl = fdAdd(f, a, f.neg(b), rm)
	case FpMulH:
		b, _ := f.arg(st, in.Rs2)
		bits, fl = fdMul(f, a, b, rm)
	case FpDivH:
		b, _ := f.arg(st, in.Rs2)
		bits, fl = fdDiv(f, a, b, rm)
	case FpSqrtH:
		bits, fl = fdSqrt(f, a, rm)
	case FpMaddH, FpMsubH, FpNmsubH, FpNmaddH:
		b, _ := f.arg(st, in.Rs2)
		c, _ := f.arg(st, in.Rs3)
		bits, fl = fdFMA(f, a, b, c, in.FpOp, rm)
	case FpCvtWH, FpCvtWuH, FpCvtLH, FpCvtLuH:
		signed := in.FpOp == FpCvtWH || in.FpOp == FpCvtLH
		bitsN := uint(32)
		if in.FpOp == FpCvtLH || in.FpOp == FpCvtLuH {
			bitsN = 64
		}
		var fl2 uint8
		bits, fl2 = fdToInt(f, a, rm, signed, bitsN)
		fl = fl2
		st.CSR[CsrFflags] = (st.CSR[CsrFflags] | uint64(fl)) & 0x1f
		if in.Rd != 0 {
			st.X[in.Rd] = bits
		}
		return nil
	case FpCvtHW, FpCvtHWu, FpCvtHL, FpCvtHLu:
		signed := in.FpOp == FpCvtHW || in.FpOp == FpCvtHL
		bitsN := uint(32)
		if in.FpOp == FpCvtHL || in.FpOp == FpCvtHLu {
			bitsN = 64
		}
		bits, fl = fdFromInt(f, st.X[in.Rs1], signed, bitsN, rm)
	case FpCvtSH, FpCvtDH, FpCvtHS, FpCvtHD:
		dw := in.FpDstWidth
		if dw == 0 {
			dw = in.FpWidth
		}
		dst, ok := fdFormat(dw)
		if !ok {
			return &Trap{Cause: CauseIllegal, Tval: uint64(in.Raw)}
		}
		var fl2 uint8
		bits, fl2 = fdConvert(f, dst, a, rm)
		fl = fl2
		st.CSR[CsrFflags] = (st.CSR[CsrFflags] | uint64(fl)) & 0x1f
		dst.set(st, in.Rd, bits)
		return nil
	default:
		return &Trap{Cause: CauseIllegal, Tval: uint64(in.Raw)}
	}
	st.CSR[CsrFflags] = (st.CSR[CsrFflags] | uint64(fl)) & 0x1f
	f.set(st, in.Rd, bits)
	return nil
}
