package isa

import (
	"math"
	"math/rand/v2"
	"testing"
)

// F (binary32) and D (binary64) functional tests.  Expected encodings are
// derived independently (Go's math package for round-to-nearest results and
// hand-computed boundaries for directed rounding, flags and conversions).

const (
	ffNVBit = 1 << 4
	ffDZBit = 1 << 3
	ffOFBit = 1 << 2
	ffUFBit = 1 << 1
	ffNXBit = 1 << 0
)

func fdBin(f5 uint32, fmtv uint32) uint32             { return encFP(f5, 10, 7, 11, 12, fmtv) }
func fdBinRM(f5 uint32, rm uint8, fmtv uint32) uint32 { return encFP(f5, 10, rm, 11, 12, fmtv) }
func fdUn(f5 uint32, fmtv uint32) uint32              { return encFP(f5, 10, 7, 11, 0, fmtv) }
func fdCvt(f5 uint32, rs2 uint8, fmtv uint32) uint32  { return encFP(f5, 10, 7, 11, rs2, fmtv) }

func fdFMAWord(op uint32, fmtv uint32, rm uint8) uint32 {
	return op | uint32(10)<<7 | uint32(rm)<<12 | uint32(11)<<15 |
		uint32(12)<<20 | fmtv<<25 | uint32(13)<<27
}

// fdMem assembles FLW/FLD (rs2 is the destination rd) and FSW/FSD (rs2 is
// the data register).  The immediate occupies bits 31:20 for loads and
// 31:25/11:7 for stores.
func fdMem(f3 uint8, store bool, rs2, rs1 uint8, imm uint32) uint32 {
	if !store {
		return 0x07 | uint32(rs2&0x1f)<<7 | uint32(f3&7)<<12 |
			uint32(rs1&0x1f)<<15 | (imm&0xfff)<<20
	}
	return 0x27 | (imm&0x1f)<<7 | uint32(f3&7)<<12 | uint32(rs1&0x1f)<<15 |
		uint32(rs2&0x1f)<<20 | (imm>>5)<<25
}

// fdExec runs one word with F/X[11], F[12] and F[13] preset and returns the
// f10 bits, the integer x10 value and the accumulated fflags.
func fdExec(t *testing.T, w uint32, f11, f12, f13 uint64) (uint64, uint64, uint8) {
	t.Helper()
	st := NewState(0x8000_1000)
	st.F[11], st.F[12], st.F[13] = f11, f12, f13
	st.X[11] = f11 // integer-source forms (fcvt.*.w, fmv.*.x) use x11
	in, err := Decode(st.PC, w)
	if err != nil {
		t.Fatalf("decode %#x: %v", w, err)
	}
	if _, tr := Exec(st, in, &plainBus{}); tr != nil {
		t.Fatalf("exec %#x: trap %+v", w, *tr)
	}
	return st.F[10], st.X[10], uint8(st.CSR[CsrFflags])
}

func sbits(v float32) uint64 { return fdSingleBox | uint64(math.Float32bits(v)) }
func dbits(v float64) uint64 { return math.Float64bits(v) }

type plainBus struct{}

func (*plainBus) Read(addr uint64, size uint8) (uint64, error)    { return 0, nil }
func (*plainBus) Write(addr uint64, size uint8, val uint64) error { return nil }

func TestFDArithmeticRNE(t *testing.T) {
	cases := []struct {
		name string
		w    uint32
		a, b uint64
		want uint64
		nx   bool
	}{
		{"fadd.s 1+2", fdBin(0x00, 0), sbits(1), sbits(2), sbits(3), false},
		{"fadd.d 1+2", fdBin(0x00, 1), dbits(1), dbits(2), dbits(3), false},
		{"fsub.s 5-2", fdBin(0x01, 0), sbits(5), sbits(2), sbits(3), false},
		{"fsub.d 5-2", fdBin(0x01, 1), dbits(5), dbits(2), dbits(3), false},
		{"fmul.s 1.5*4", fdBin(0x02, 0), sbits(1.5), sbits(4), sbits(6), false},
		{"fmul.d 1.5*4", fdBin(0x02, 1), dbits(1.5), dbits(4), dbits(6), false},
		{"fdiv.s 1/3", fdBin(0x03, 0), sbits(1), sbits(3), sbits(float32(1.0 / 3.0)), true},
		{"fdiv.d 1/3", fdBin(0x03, 1), dbits(1), dbits(3), dbits(1.0 / 3.0), true},
	}
	for _, c := range cases {
		got, _, fl := fdExec(t, c.w, c.a, c.b, 0)
		if got != c.want {
			t.Errorf("%s: got %#x want %#x (flags %#x)", c.name, got, c.want, fl)
		}
		wantFl := uint8(0)
		if c.nx {
			wantFl = ffNXBit
		}
		if fl != wantFl {
			t.Errorf("%s: flags %#x, want %#x", c.name, fl, wantFl)
		}
	}
}

func TestFDSqrtAndFMA(t *testing.T) {
	if got, _, fl := fdExec(t, fdUn(0x0b, 0), sbits(2), 0, 0); got != sbits(float32(math.Sqrt2)) || fl != ffNXBit {
		t.Fatalf("fsqrt.s 2: %#x flags %#x", got, fl)
	}
	if got, _, fl := fdExec(t, fdUn(0x0b, 1), dbits(2), 0, 0); got != dbits(math.Sqrt2) || fl != ffNXBit {
		t.Fatalf("fsqrt.d 2: %#x flags %#x", got, fl)
	}
	if got, _, fl := fdExec(t, fdUn(0x0b, 0), sbits(float32(math.Copysign(0, -1))), 0, 0); got != sbits(float32(math.Copysign(0, -1))) || fl != 0 {
		t.Fatalf("fsqrt.s -0: %#x flags %#x", got, fl)
	}
	if got, _, fl := fdExec(t, fdUn(0x0b, 1), dbits(-1), 0, 0); got != 0x7ff8_0000_0000_0000 || fl != ffNVBit {
		t.Fatalf("fsqrt.d -1: %#x flags %#x", got, fl)
	}

	// Fused: (1+2^-23)*(1-2^-23)-1 = -2^-46.  The unfused product rounds to 1
	// in binary32, so the result would be 0.
	a := sbits(1 + float32(math.Pow(2, -23)))
	b := sbits(1 - float32(math.Pow(2, -23)))
	if got, _, fl := fdExec(t, fdFMAWord(0x43, 0, 0), a, b, sbits(-1)); got != sbits(float32(-math.Pow(2, -46))) || fl != 0 {
		t.Fatalf("fmadd.s fused: %#x flags %#x", got, fl)
	}
	da := dbits(1 + math.Pow(2, -52))
	db := dbits(1 - math.Pow(2, -52))
	if got, _, fl := fdExec(t, fdFMAWord(0x43, 1, 0), da, db, dbits(-1)); got != dbits(-math.Pow(2, -104)) || fl != 0 {
		t.Fatalf("fmadd.d fused: %#x flags %#x", got, fl)
	}
	// fmsub / fnmsub / fnmadd signs.
	if got, _, _ := fdExec(t, fdFMAWord(0x47, 0, 0), sbits(2), sbits(3), sbits(1)); got != sbits(5) {
		t.Fatalf("fmsub.s 2*3-1: %#x", got)
	}
	if got, _, _ := fdExec(t, fdFMAWord(0x4b, 0, 0), sbits(2), sbits(3), sbits(1)); got != sbits(-5) {
		t.Fatalf("fnmsub.s -2*3+1: %#x", got)
	}
	if got, _, _ := fdExec(t, fdFMAWord(0x4f, 0, 0), sbits(2), sbits(3), sbits(1)); got != sbits(-7) {
		t.Fatalf("fnmadd.s -2*3-1: %#x", got)
	}
}

func TestFDDirectedRounding(t *testing.T) {
	// 1 + 2^-24 is exactly halfway between 1 and the next binary32 value.
	one := sbits(1)
	half := sbits(float32(math.Pow(2, -24)))
	next := 1 + float32(math.Pow(2, -23))
	cases := []struct {
		rm   uint8
		want float32
	}{
		{rmRNE, 1},
		{rmRTZ, 1},
		{rmRDN, 1},
		{rmRUP, next},
		{rmRMM, next},
	}
	for _, c := range cases {
		got, _, fl := fdExec(t, fdBinRM(0x00, c.rm, 0), one, half, 0)
		if got != sbits(c.want) {
			t.Errorf("fadd.s rm=%d: got %#x want %#x", c.rm, got, sbits(c.want))
		}
		if fl != ffNXBit {
			t.Errorf("fadd.s rm=%d: flags %#x, want NX", c.rm, fl)
		}
	}
	// Dynamic rounding via frm: RTZ keeps -1 - 2^-24 at -1.
	st := NewState(0x8000_1000)
	st.CSR[CsrFrm] = uint64(rmRTZ)
	st.F[11], st.F[12] = sbits(-1), sbits(-float32(math.Pow(2, -24)))
	in, err := Decode(st.PC, fdBinRM(0x00, rmDyn, 0))
	if err != nil {
		t.Fatal(err)
	}
	if _, tr := Exec(st, in, &plainBus{}); tr != nil {
		t.Fatal(tr)
	}
	if st.F[10] != sbits(-1) {
		t.Fatalf("frm=RTZ -1-2^-24: %#x", st.F[10])
	}
	// Reserved rounding modes are illegal encodings.
	for _, rm := range []uint8{5, 6} {
		if _, err := Decode(0x1000, fdBinRM(0x00, rm, 0)); err == nil {
			t.Fatalf("rm=%d decoded", rm)
		}
	}
}

func TestFDNaNBoxingAndFlags(t *testing.T) {
	canonS := fdSingleBox | 0x7fc0_0000
	canonD := uint64(0x7ff8_0000_0000_0000)
	// A non-NaN-boxed single reads as the canonical quiet NaN, no NV.
	if got, _, fl := fdExec(t, fdBin(0x00, 0), 0x3f80_0000, sbits(1), 0); got != canonS || fl != 0 {
		t.Fatalf("unboxed add: %#x flags %#x", got, fl)
	}
	// A signaling NaN raises NV.
	snan := fdSingleBox | 0x7f80_0001
	if got, _, fl := fdExec(t, fdBin(0x00, 0), snan, sbits(1), 0); got != canonS || fl != ffNVBit {
		t.Fatalf("snan add: %#x flags %#x", got, fl)
	}
	if got, _, fl := fdExec(t, fdBin(0x00, 1), 0x7ff0_0000_0000_0001, dbits(1), 0); got != canonD || fl != ffNVBit {
		t.Fatalf("snan.d add: %#x flags %#x", got, fl)
	}
	// 0/0 invalid, 1/0 divide-by-zero.
	if got, _, fl := fdExec(t, fdBin(0x03, 0), sbits(0), sbits(0), 0); got != canonS || fl != ffNVBit {
		t.Fatalf("0/0: %#x flags %#x", got, fl)
	}
	if got, _, fl := fdExec(t, fdBin(0x03, 1), dbits(1), dbits(0), 0); got != dbits(math.Inf(1)) || fl != ffDZBit {
		t.Fatalf("1/0.d: %#x flags %#x", got, fl)
	}
	// Overflow and underflow.
	max := sbits(math.MaxFloat32)
	if got, _, fl := fdExec(t, fdBin(0x00, 0), max, max, 0); got != sbits(float32(math.Inf(1))) || fl != ffOFBit|ffNXBit {
		t.Fatalf("overflow: %#x flags %#x", got, fl)
	}
	tiny := sbits(math.SmallestNonzeroFloat32)
	if got, _, fl := fdExec(t, fdBin(0x03, 0), tiny, sbits(2), 0); got != sbits(0) || fl != ffUFBit|ffNXBit {
		t.Fatalf("underflow: %#x flags %#x", got, fl)
	}
	// inf - inf.
	if got, _, fl := fdExec(t, fdBin(0x01, 0), sbits(float32(math.Inf(1))), sbits(float32(math.Inf(1))), 0); got != canonS || fl != ffNVBit {
		t.Fatalf("inf-inf: %#x flags %#x", got, fl)
	}
	// 0*inf, including with a qNaN addend, is invalid.
	if got, _, fl := fdExec(t, fdFMAWord(0x43, 0, 0), sbits(0), sbits(float32(math.Inf(1))), canonS); got != canonS || fl != ffNVBit {
		t.Fatalf("fma 0*inf: %#x flags %#x", got, fl)
	}
}

func TestFDMinMaxCompareClass(t *testing.T) {
	neg0, pos0 := sbits(float32(math.Copysign(0, -1))), sbits(0)
	if got, _, fl := fdExec(t, encFP(0x05, 10, 0, 11, 12, 0), neg0, pos0, 0); got != neg0 || fl != 0 {
		t.Fatalf("fmin.s(-0,+0): %#x flags %#x", got, fl)
	}
	if got, _, fl := fdExec(t, encFP(0x05, 10, 1, 11, 12, 0), neg0, pos0, 0); got != pos0 || fl != 0 {
		t.Fatalf("fmax.s(-0,+0): %#x flags %#x", got, fl)
	}
	snan := fdSingleBox | 0x7f80_0001
	if got, _, fl := fdExec(t, encFP(0x05, 10, 0, 11, 12, 0), snan, sbits(1), 0); got != sbits(1) || fl != ffNVBit {
		t.Fatalf("fmin.s(snan,1): %#x flags %#x", got, fl)
	}
	canon := fdSingleBox | 0x7fc0_0000
	if got, _, fl := fdExec(t, encFP(0x05, 10, 0, 11, 12, 0), canon, canon, 0); got != canon || fl != 0 {
		t.Fatalf("fmin.s(nan,nan): %#x flags %#x", got, fl)
	}
	if got, _, _ := fdExec(t, encFP(0x05, 10, 0, 11, 12, 1), dbits(3), dbits(2), 0); got != dbits(2) {
		t.Fatalf("fmin.d: %#x", got)
	}

	// feq is quiet; flt/fle signal on any NaN.
	for _, c := range []struct {
		name string
		w    uint32
		a, b uint64
		want uint64
		fl   uint8
	}{
		{"feq 1,1", encFP(0x14, 10, 2, 11, 12, 0), sbits(1), sbits(1), 1, 0},
		{"feq nan,1", encFP(0x14, 10, 2, 11, 12, 0), canon, sbits(1), 0, 0},
		{"feq snan,1", encFP(0x14, 10, 2, 11, 12, 0), snan, sbits(1), 0, ffNVBit},
		{"flt 1,2", encFP(0x14, 10, 1, 11, 12, 0), sbits(1), sbits(2), 1, 0},
		{"flt nan,1", encFP(0x14, 10, 1, 11, 12, 0), canon, sbits(1), 0, ffNVBit},
		{"fle -0,+0", encFP(0x14, 10, 0, 11, 12, 0), neg0, pos0, 1, 0},
		{"feq.d", encFP(0x14, 10, 2, 11, 12, 1), dbits(2), dbits(2), 1, 0},
	} {
		_, x, fl := fdExec(t, c.w, c.a, c.b, 0)
		if x != c.want || fl != c.fl {
			t.Errorf("%s: x=%d flags=%#x, want %d/%#x", c.name, x, fl, c.want, c.fl)
		}
	}

	// fclass classes: -0 bit 3, +inf bit 7, qNaN bit 9, sNaN bit 8,
	// positive subnormal bit 5.
	for _, c := range []struct {
		name string
		v    uint64
		want uint64
	}{
		{"-0", neg0, 1 << 3},
		{"+inf", sbits(float32(math.Inf(1))), 1 << 7},
		{"qnan", canon, 1 << 9},
		{"snan", snan, 1 << 8},
		{"subnormal", sbits(math.SmallestNonzeroFloat32), 1 << 5},
	} {
		_, x, _ := fdExec(t, encFP(0x1c, 10, 1, 11, 0, 0), c.v, 0, 0)
		if x != c.want {
			t.Errorf("fclass.s %s: %#x want %#x", c.name, x, c.want)
		}
	}
}

func TestFDMovesAndConversions(t *testing.T) {
	if _, x, _ := fdExec(t, encFP(0x1c, 10, 0, 11, 0, 0), 0xffff_ffff_8000_0000, 0, 0); x != 0xffff_ffff_8000_0000 {
		t.Fatalf("fmv.x.w: %#x", x)
	}
	if _, x, _ := fdExec(t, encFP(0x1c, 10, 0, 11, 0, 1), 0x8000_0000_0000_0001, 0, 0); x != 0x8000_0000_0000_0001 {
		t.Fatalf("fmv.x.d: %#x", x)
	}
	if got, _, _ := fdExec(t, encFP(0x1e, 10, 0, 11, 0, 0), 0, 0, 0); got != fdSingleBox {
		t.Fatalf("fmv.w.x zero boxing: %#x", got)
	}

	if _, x, fl := fdExec(t, fdCvt(0x18, 0, 0), sbits(float32(math.Inf(1))), 0, 0); x != 0x7fff_ffff || fl != ffNVBit {
		t.Fatalf("fcvt.w.s +inf: %#x flags %#x", x, fl)
	}
	if _, x, fl := fdExec(t, fdCvt(0x18, 0, 0), fdSingleBox|0x7fc0_0000, 0, 0); x != 0x7fff_ffff || fl != ffNVBit {
		t.Fatalf("fcvt.w.s NaN: %#x flags %#x", x, fl)
	}
	if _, x, fl := fdExec(t, fdCvt(0x18, 1, 0), sbits(-1), 0, 0); x != 0 || fl != ffNVBit {
		t.Fatalf("fcvt.wu.s -1: %#x flags %#x", x, fl)
	}
	if _, x, fl := fdExec(t, fdCvt(0x18, 2, 1), dbits(math.Pow(2, 63)), 0, 0); x != 0x7fff_ffff_ffff_ffff || fl != ffNVBit {
		t.Fatalf("fcvt.l.d 2^63: %#x flags %#x", x, fl)
	}
	if _, x, fl := fdExec(t, fdCvt(0x18, 0, 0), sbits(1.75), 0, 0); x != 2 || fl != ffNXBit {
		t.Fatalf("fcvt.w.s 1.75: %#x flags %#x", x, fl)
	}
	if got, _, _ := fdExec(t, fdCvt(0x1a, 0, 0), 0xffff_ffff_ffff_fffe, 0, 0); got != sbits(-2) {
		t.Fatalf("fcvt.s.w -2: %#x", got)
	}
	if got, _, fl := fdExec(t, fdCvt(0x1a, 1, 0), 0xffff_ffff, 0, 0); got != sbits(float32(0xffff_ffff)) || fl != ffNXBit {
		t.Fatalf("fcvt.s.wu 0xffffffff: %#x flags %#x", got, fl)
	}
	if got, _, _ := fdExec(t, fdCvt(0x1a, 3, 1), 0xffff_ffff_ffff_fffe, 0, 0); got != dbits(float64(0xffff_ffff_ffff_fffe)) {
		t.Fatalf("fcvt.d.lu: %#x", got)
	}
	third := dbits(1.0 / 3.0)
	if got, _, fl := fdExec(t, fdCvt(0x08, 1, 0), third, 0, 0); got != sbits(float32(1.0/3.0)) || fl != ffNXBit {
		t.Fatalf("fcvt.s.d: %#x flags %#x", got, fl)
	}
	if got, _, fl := fdExec(t, fdCvt(0x08, 0, 1), sbits(1.5), 0, 0); got != dbits(1.5) || fl != 0 {
		t.Fatalf("fcvt.d.s: %#x flags %#x", got, fl)
	}
	if _, x, fl := fdExec(t, fdCvt(0x18, 0, 0), 0x3f80_0000, 0, 0); x != 0x7fff_ffff || fl != ffNVBit {
		t.Fatalf("fcvt.w.s unboxed: %#x flags %#x", x, fl)
	}
}

func TestFDLoadStoreAndTraps(t *testing.T) {
	bus := &testBus{}
	bus.Write(0x4000, 4, 0x3f80_0000) // 1.0f
	st := NewState(0x1000)
	st.X[11] = 0x4000
	run(t, st, bus, fdMem(2, false, 10, 11, 0))
	if st.F[10] != fdSingleBox|0x3f80_0000 {
		t.Fatalf("flw: %#x", st.F[10])
	}
	run(t, st, bus, fdMem(2, true, 10, 11, 4))
	if v, _ := bus.Read(0x4004, 4); v != 0x3f80_0000 {
		t.Fatalf("fsw: %#x", v)
	}
	bus.Write(0x4010, 8, 0x3ff0_0000_0000_0000)
	st.X[11] = 0x4010
	run(t, st, bus, fdMem(3, false, 10, 11, 0))
	if st.F[10] != 0x3ff0_0000_0000_0000 {
		t.Fatalf("fld: %#x", st.F[10])
	}
	run(t, st, bus, fdMem(3, true, 10, 11, 8))
	if v, _ := bus.Read(0x4018, 8); v != 0x3ff0_0000_0000_0000 {
		t.Fatalf("fsd: %#x", v)
	}
	st.X[11] = 0x4002
	in, _ := Decode(st.PC, fdMem(2, false, 10, 11, 0))
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseLoadMisalign {
		t.Fatalf("flw misaligned: %+v", tr)
	}
	in, _ = Decode(st.PC, fdMem(3, true, 10, 11, 0))
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseStoreMisalign {
		t.Fatalf("fsd misaligned: %+v", tr)
	}
}

func TestFDComputeIsCommitOnly(t *testing.T) {
	for _, w := range []uint32{
		fdBin(0x00, 0), fdBin(0x02, 1), fdUn(0x0b, 1), fdCvt(0x18, 0, 0),
		encFP(0x05, 10, 0, 11, 12, 1),
	} {
		in, err := Decode(0x1000, w)
		if err != nil {
			t.Fatalf("%#x: %v", w, err)
		}
		if in.FpOp == FpNone {
			t.Fatalf("%#x: not decoded as FP", w)
		}
		if _, _, _, ok := Compute(in, 0, 0); ok {
			t.Fatalf("%#x: Compute claimed an FP datapath result", w)
		}
	}
}

func TestFCvtIllegalEncodings(t *testing.T) {
	bad := []uint32{
		fdBinRM(0x00, 5, 0),           // reserved rounding mode
		fdBinRM(0x00, 6, 1),           // reserved rounding mode
		encFP(0x04, 10, 3, 11, 12, 0), // fsgnj f3=3
		encFP(0x05, 10, 2, 11, 12, 1), // fmin f3=2
		encFP(0x14, 10, 3, 11, 12, 0), // compare f3=3
		encFP(0x0b, 10, 7, 11, 1, 0),  // fsqrt rs2!=0
		encFP(0x08, 10, 7, 11, 0, 0),  // fcvt.s.s
		encFP(0x18, 10, 7, 11, 4, 0),  // fcvt.w.s rs2=4
		encFP(0x1c, 10, 0, 11, 1, 0),  // fmv.x.w rs2!=0
		encFP(0x00, 10, 5, 11, 12, 2), // fadd.h reserved rm (Zfh)
	}
	for _, w := range bad {
		if _, err := Decode(0x1000, w); err == nil {
			t.Errorf("%#x decoded without error", w)
		}
	}
	if _, err := Decode(0x1000, encFP(0x00, 10, 7, 11, 12, 3)); err == nil {
		t.Errorf("fmt=3 OP-FP decoded")
	}
	if _, err := Decode(0x1000, fdFMAWord(0x43, 3, 0)); err == nil {
		t.Errorf("fmt=3 FMA decoded")
	}
}

// ---------------------------------------------------------------------------
// Bit-manipulation (Zba/Zbb/Zbc/Zbs/Zicond) directed edge cases
// ---------------------------------------------------------------------------

func aluExec(t *testing.T, w uint32, rs1, rs2 uint64) uint64 {
	t.Helper()
	st := NewState(0x1000)
	st.X[11], st.X[12] = rs1, rs2
	in, err := Decode(st.PC, w)
	if err != nil {
		t.Fatalf("decode %#x: %v", w, err)
	}
	if _, tr := Exec(st, in, &plainBus{}); tr != nil {
		t.Fatalf("trap %+v for %#x", *tr, w)
	}
	return st.X[10]
}

func TestBitmanipEdges(t *testing.T) {
	const all = ^uint64(0)
	cases := []struct {
		name string
		w    uint32
		a, b uint64
		want uint64
	}{
		// Zba
		{"sh1add", encodeR(0x33, 10, 2, 11, 12, 0x10), 5, 7, 5*2 + 7},
		{"sh2add", encodeR(0x33, 10, 4, 11, 12, 0x10), 5, 7, 5*4 + 7},
		{"sh3add", encodeR(0x33, 10, 6, 11, 12, 0x10), 5, 7, 5*8 + 7},
		{"add.uw", encodeR(0x3b, 10, 0, 11, 12, 0x04), all, 1, 0xffff_ffff + 1},
		{"slli.uw 63", encodeI(0x1b, 10, 1, 11, 0x02<<6|63), 1, 0, 1 << 63},
		{"sh1add.uw", encodeR(0x3b, 10, 2, 11, 12, 0x10), 3, 1, 7},
		// Zbb
		{"andn", encodeR(0x33, 10, 7, 11, 12, 0x20), 0xf0f0, 0x00ff, 0xf000},
		{"orn", encodeR(0x33, 10, 6, 11, 12, 0x20), 0xf000, 0x000f, 0xf000 | ^uint64(0x000f)},
		{"xnor", encodeR(0x33, 10, 4, 11, 12, 0x20), 0x0f0f, 0x00ff, ^uint64(0x0f0f ^ 0x00ff)},
		{"clz 0", encodeI(0x13, 10, 1, 11, 0x600), 0, 0, 64},
		{"clz 1", encodeI(0x13, 10, 1, 11, 0x600), 1, 0, 63},
		{"ctz 0", encodeI(0x13, 10, 1, 11, 0x601), 0, 0, 64},
		{"ctz 1<<63", encodeI(0x13, 10, 1, 11, 0x601), 1 << 63, 0, 63},
		{"cpop all", encodeI(0x13, 10, 1, 11, 0x602), all, 0, 64},
		{"sext.b", encodeI(0x13, 10, 1, 11, 0x604), 0x7f, 0, 0x7f},
		{"sext.b -1", encodeI(0x13, 10, 1, 11, 0x604), 0x80, 0, 0xffff_ffff_ffff_ff80},
		{"sext.h", encodeI(0x13, 10, 1, 11, 0x605), 0x8000, 0, 0xffff_ffff_ffff_8000},
		{"zext.h", encodeR(0x3b, 10, 4, 11, 0, 0x04), 0xffff_ffff_dead_beef, 0, 0xbeef},
		{"min signed", encodeR(0x33, 10, 4, 11, 12, 0x05), all, 1, all},
		{"max signed", encodeR(0x33, 10, 6, 11, 12, 0x05), all, 1, 1},
		{"min unsigned", encodeR(0x33, 10, 5, 11, 12, 0x05), all, 1, 1},
		{"max unsigned", encodeR(0x33, 10, 7, 11, 12, 0x05), all, 1, all},
		{"rol 0", encodeR(0x33, 10, 1, 11, 12, 0x30), 0x8000_0000_0000_0001, 0, 0x8000_0000_0000_0001},
		{"rol 64&63", encodeR(0x33, 10, 1, 11, 12, 0x30), 0x8000_0000_0000_0001, 64, 0x8000_0000_0000_0001},
		{"ror 63", encodeR(0x33, 10, 5, 11, 12, 0x30), 1, 63, 2},
		{"rori 63", encodeI(0x13, 10, 5, 11, 0x600|63), 1, 0, 2},
		// Zbs
		{"bset 63", encodeR(0x33, 10, 1, 11, 12, 0x14), 0, 63, 1 << 63},
		{"bclr 63", encodeR(0x33, 10, 1, 11, 12, 0x24), all, 63, ^(uint64(1) << 63)},
		{"bext 63", encodeR(0x33, 10, 5, 11, 12, 0x24), 1 << 63, 63, 1},
		{"binv 0", encodeR(0x33, 10, 1, 11, 12, 0x34), 1, 0, 0},
		{"bseti 63", encodeI(0x13, 10, 1, 11, 0x0a<<6|63), 0, 0, 1 << 63},
		{"bclri 0", encodeI(0x13, 10, 1, 11, 0x12<<6|0), 1, 0, 0},
		{"binvi 63", encodeI(0x13, 10, 1, 11, 0x1a<<6|63), 1 << 63, 0, 0},
		{"bexti 63", encodeI(0x13, 10, 5, 11, 0x12<<6|63), 1 << 63, 0, 1},
		// Zicond
		{"czero.eqz zero", encodeR(0x33, 10, 5, 11, 12, 0x07), 0x1234, 0, 0},
		{"czero.eqz nz", encodeR(0x33, 10, 5, 11, 12, 0x07), 0x1234, 1, 0x1234},
		{"czero.nez zero", encodeR(0x33, 10, 7, 11, 12, 0x07), 0x1234, 0, 0x1234},
		{"czero.nez nz", encodeR(0x33, 10, 7, 11, 12, 0x07), 0x1234, 1, 0},
		// Zbc
		{"clmul", encodeR(0x33, 10, 1, 11, 12, 0x05), 3, 5, 15},
		{"clmulh", encodeR(0x33, 10, 3, 11, 12, 0x05), 1 << 63, 2, 1},
		// Shifts and immediates
		{"slli 0", encodeI(0x13, 10, 1, 11, 0), 7, 0, 7},
		{"srli 63", encodeI(0x13, 10, 5, 11, 63), 1 << 63, 0, 1},
		{"srai 63", encodeI(0x13, 10, 5, 11, 0x400|63), 1 << 63, 0, all},
		{"slti -1", encodeI(0x13, 10, 2, 11, 0xfff), 0, 0, 0},
		{"sltiu -1", encodeI(0x13, 10, 3, 11, 0xfff), 0, 0, 1},
		{"xori -1", encodeI(0x13, 10, 4, 11, 0xfff), 0, 0, all},
		{"ori -1", encodeI(0x13, 10, 6, 11, 0xfff), 0, 0, all},
		{"andi -256", encodeI(0x13, 10, 7, 11, 0xf00), all, 0, all &^ 0xff},
		{"addiw 0x80000000", encodeI(0x1b, 10, 0, 11, 0), 0x8000_0000, 0, 0xffff_ffff_8000_0000},
		{"sllw 33", encodeR(0x3b, 10, 1, 11, 12, 0x00), 1, 33, 2},
		{"sraw 32", encodeR(0x3b, 10, 5, 11, 12, 0x20), 0x8000_0000, 32, 0xffff_ffff_8000_0000},
		// Division specials
		{"div 0", encodeR(0x33, 10, 4, 11, 12, 0x01), 7, 0, all},
		{"divu 0", encodeR(0x33, 10, 5, 11, 12, 0x01), 7, 0, all},
		{"rem 0", encodeR(0x33, 10, 6, 11, 12, 0x01), 7, 0, 7},
		{"div min/-1", encodeR(0x33, 10, 4, 11, 12, 0x01), 1 << 63, all, 1 << 63},
		{"rem min/-1", encodeR(0x33, 10, 6, 11, 12, 0x01), 1 << 63, all, 0},
		{"mulhu", encodeR(0x33, 10, 3, 11, 12, 0x01), all, all, all - 1},
	}
	for _, c := range cases {
		if got := aluExec(t, c.w, c.a, c.b); got != c.want {
			t.Errorf("%s: got %#x want %#x", c.name, got, c.want)
		}
	}
}

func TestMisaAdvertisesFD(t *testing.T) {
	// I M A F D C S U, no H (hypervisor) and no V.
	want := uint64(1)<<0 | 1<<2 | 1<<3 | 1<<5 | 1<<8 | 1<<12 | 1<<18 | 1<<20
	if MisaValue&0x3fff_ffff != want {
		t.Fatalf("MISA %#x, want extension bits %#x", MisaValue, want)
	}
	if MisaValue&(1<<7) != 0 {
		t.Fatalf("MISA advertises H (bit 7)")
	}
	if MisaValue>>62 != 2 {
		t.Fatalf("MISA MXL=%d, want 2 (RV64)", MisaValue>>62)
	}
}

// TestFDRandomAgainstMath cross-checks the RNE results of add/sub/mul/div/
// sqrt against Go's IEEE float32/float64 arithmetic over random finite
// operands (including zeros and subnormals).
func TestFDRandomAgainstMath(t *testing.T) {
	rng := rand.New(rand.NewPCG(0x5eed, 0xf00d))
	randSingle := func() float32 {
		for {
			b := uint32(rng.Uint32())
			if b&0x7f80_0000 != 0x7f80_0000 { // finite
				return math.Float32frombits(b)
			}
		}
	}
	randDouble := func() float64 {
		for {
			b := rng.Uint64()
			if b&0x7ff0_0000_0000_0000 != 0x7ff0_0000_0000_0000 {
				return math.Float64frombits(b)
			}
		}
	}
	eq32 := func(got uint64, want float32, name string, a, b float32) {
		t.Helper()
		w := math.Float32bits(want)
		if got != fdSingleBox|uint64(w) {
			t.Fatalf("%s(%#x,%#x): got %#x want %#x", name, math.Float32bits(a), math.Float32bits(b), got, fdSingleBox|uint64(w))
		}
	}
	eq64 := func(got uint64, want float64, name string, a, b float64) {
		t.Helper()
		w := math.Float64bits(want)
		if got != w {
			t.Fatalf("%s(%#x,%#x): got %#x want %#x", name, math.Float64bits(a), math.Float64bits(b), got, w)
		}
	}
	for i := 0; i < 400; i++ {
		a, b := randSingle(), randSingle()
		eq32(mustExecFD(t, fdBin(0x00, 0), sbits(a), sbits(b)), a+b, "fadd.s", a, b)
		eq32(mustExecFD(t, fdBin(0x01, 0), sbits(a), sbits(b)), a-b, "fsub.s", a, b)
		eq32(mustExecFD(t, fdBin(0x02, 0), sbits(a), sbits(b)), a*b, "fmul.s", a, b)
		eq32(mustExecFD(t, fdBin(0x03, 0), sbits(a), sbits(b)), a/b, "fdiv.s", a, b)

		da, db := randDouble(), randDouble()
		eq64(mustExecFD(t, fdBin(0x00, 1), dbits(da), dbits(db)), da+db, "fadd.d", da, db)
		eq64(mustExecFD(t, fdBin(0x01, 1), dbits(da), dbits(db)), da-db, "fsub.d", da, db)
		eq64(mustExecFD(t, fdBin(0x02, 1), dbits(da), dbits(db)), da*db, "fmul.d", da, db)
		eq64(mustExecFD(t, fdBin(0x03, 1), dbits(da), dbits(db)), da/db, "fdiv.d", da, db)
	}
	for i := 0; i < 200; i++ {
		a := randSingle()
		if a < 0 {
			a = -a
		}
		eq32(mustExecFD(t, fdUn(0x0b, 0), sbits(a), 0), float32(math.Sqrt(float64(a))), "fsqrt.s", a, 0)
		d := randDouble()
		if d < 0 {
			d = -d
		}
		eq64(mustExecFD(t, fdUn(0x0b, 1), dbits(d), 0), math.Sqrt(d), "fsqrt.d", d, 0)
	}
}

func mustExecFD(t *testing.T, w uint32, a, b uint64) uint64 {
	t.Helper()
	got, _, _ := fdExec(t, w, a, b, 0)
	return got
}

func TestFDMinMaxInfinity(t *testing.T) {
	pinf, ninf := sbits(float32(math.Inf(1))), sbits(float32(math.Inf(-1)))
	for _, c := range []struct {
		name string
		w    uint32
		a, b uint64
		want uint64
	}{
		{"max(-inf,1)", encFP(0x05, 10, 1, 11, 12, 0), ninf, sbits(1), sbits(1)},
		{"min(+inf,1)", encFP(0x05, 10, 0, 11, 12, 0), pinf, sbits(1), sbits(1)},
		{"max(+inf,1)", encFP(0x05, 10, 1, 11, 12, 0), pinf, sbits(1), pinf},
		{"min(-inf,1)", encFP(0x05, 10, 0, 11, 12, 0), ninf, sbits(1), ninf},
		{"max(-inf,+inf)", encFP(0x05, 10, 1, 11, 12, 0), ninf, pinf, pinf},
	} {
		got, _, _ := fdExec(t, c.w, c.a, c.b, 0)
		if got != c.want {
			t.Errorf("%s: %#x want %#x", c.name, got, c.want)
		}
	}
}

// FS is now a real field: software can set it, SD follows FS==Dirty, an FP
// instruction makes it Dirty, and an sstatus write does not clobber it.
func TestFDStatusFS(t *testing.T) {
	st := NewState(0)
	if !CSRWrite(st, CsrMstatus, 0) {
		t.Fatal("mstatus not writable")
	}
	ms, _ := CSRRead(st, CsrMstatus)
	if ms&MstatusFS != 0 || ms&MstatusSD != 0 {
		t.Fatalf("FS=Off: mstatus %#x", ms)
	}
	if !CSRWrite(st, CsrMstatus, MstatusFS) {
		t.Fatal("mstatus FS not writable")
	}
	ms, _ = CSRRead(st, CsrMstatus)
	if ms&MstatusFS != MstatusFS || ms&MstatusSD == 0 {
		t.Fatalf("FS=Dirty: mstatus %#x, want SD set", ms)
	}
	// sstatus write with FS=Initial keeps FS and does not re-add SD.
	if !CSRWrite(st, CsrSstatus, uint64(1)<<13) {
		t.Fatal("sstatus not writable")
	}
	ms, _ = CSRRead(st, CsrMstatus)
	if ms&MstatusFS != uint64(1)<<13 || ms&MstatusSD != 0 {
		t.Fatalf("sstatus FS=Initial: mstatus %#x", ms)
	}
	// Executing an FP instruction marks FS Dirty again.
	run(t, st, &plainBus{}, fdBin(0x00, 0)) // f11/f12 are zero here
	ms, _ = CSRRead(st, CsrMstatus)
	if ms&MstatusFS != MstatusFS || ms&MstatusSD == 0 {
		t.Fatalf("after FP use: mstatus %#x", ms)
	}
}
