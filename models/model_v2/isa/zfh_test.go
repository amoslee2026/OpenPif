package isa

import (
	"math/bits"
	"testing"
)

// Zfh (binary16) functional tests.
//
// The instruction words in zfhDecodeCases come verbatim from the 厂商 A
// V2.8.1 assembler/objdump (`riscv64-unknown-elf-as -march=rv64gc_zfh`).
// Every expected value in the execution tables was derived independently with
// an exact integer/Fraction binary16 oracle implementing IEEE 754-2008
// arithmetic and the five rounding modes; none of them was produced by this
// implementation.

// encFP assembles an OP-FP word.  TestZfhDecode pins this layout against the
// assembler output for every mnemonic in the table.
func encFP(f5 uint32, rd, rm, rs1, rs2 uint8, fmtv uint32) uint32 {
	return 0x53 | uint32(rd)<<7 | uint32(rm)<<12 | uint32(rs1)<<15 |
		uint32(rs2)<<20 | fmtv<<25 | f5<<27
}

func encFMA(op uint32, rd, rm, rs1, rs2, rs3 uint8) uint32 {
	return op | uint32(rd)<<7 | uint32(rm)<<12 | uint32(rs1)<<15 |
		uint32(rs2)<<20 | 2<<25 | uint32(rs3)<<27
}

func encFLH(rd, rs1 uint8, imm uint32) uint32 {
	return 0x07 | uint32(rd)<<7 | 1<<12 | uint32(rs1)<<15 | (imm&0xfff)<<20
}

func encFSH(rs2, rs1 uint8, imm uint32) uint32 {
	return 0x27 | (imm&0x1f)<<7 | 1<<12 | uint32(rs1)<<15 | uint32(rs2)<<20 |
		(imm>>5)<<25
}

func zfhBox(b uint16) uint64 { return 0xffff_ffff_ffff_0000 | uint64(b) }

// ---------------------------------------------------------------------------
// Decode
// ---------------------------------------------------------------------------

var zfhDecodeCases = []struct {
	name  string
	word  uint32
	class Class
	op    uint8
	rd    uint8
	rs1   uint8
	rs2   uint8
	rs3   uint8
	rm    uint8
	imm   int64
	mem   uint8
	f5    uint32
	fmtv  uint32
}{
	{"flh", 0x00851507, ClassLoad, FpLoadH, 10, 10, 0, 0, 0, 8, 2, 0, 0},
	{"fsh", 0x00b59627, ClassStore, FpStoreH, 0, 11, 11, 0, 0, 12, 2, 0, 0},
	{"fadd.h", 0x04c5f553, ClassOp, FpAddH, 10, 11, 12, 0, 7, 0, 0, 0x00, 2},
	{"fsub.h", 0x0cc5f553, ClassOp, FpSubH, 10, 11, 12, 0, 7, 0, 0, 0x01, 2},
	{"fmul.h", 0x14c5f553, ClassOp, FpMulH, 10, 11, 12, 0, 7, 0, 0, 0x02, 2},
	{"fdiv.h", 0x1cc5f553, ClassOp, FpDivH, 10, 11, 12, 0, 7, 0, 0, 0x03, 2},
	{"fsqrt.h", 0x5c05f553, ClassOp, FpSqrtH, 10, 11, 0, 0, 7, 0, 0, 0x0b, 2},
	{"fsgnj.h", 0x24c58553, ClassOp, FpSgnjH, 10, 11, 12, 0, 0, 0, 0, 0x04, 2},
	{"fsgnjn.h", 0x24c59553, ClassOp, FpSgnjnH, 10, 11, 12, 0, 1, 0, 0, 0x04, 2},
	{"fsgnjx.h", 0x24c5a553, ClassOp, FpSgnjxH, 10, 11, 12, 0, 2, 0, 0, 0x04, 2},
	{"fmin.h", 0x2cc58553, ClassOp, FpMinH, 10, 11, 12, 0, 0, 0, 0, 0x05, 2},
	{"fmax.h", 0x2cc59553, ClassOp, FpMaxH, 10, 11, 12, 0, 1, 0, 0, 0x05, 2},
	{"feq.h", 0xa4c5a553, ClassOp, FpEqH, 10, 11, 12, 0, 2, 0, 0, 0x14, 2},
	{"flt.h", 0xa4c59553, ClassOp, FpLtH, 10, 11, 12, 0, 1, 0, 0, 0x14, 2},
	{"fle.h", 0xa4c58553, ClassOp, FpLeH, 10, 11, 12, 0, 0, 0, 0, 0x14, 2},
	{"fclass.h", 0xe4059553, ClassOp, FpClassH, 10, 11, 0, 0, 1, 0, 0, 0x1c, 2},
	{"fmv.x.h", 0xe4058553, ClassOp, FpMvXH, 10, 11, 0, 0, 0, 0, 0, 0x1c, 2},
	{"fmv.h.x", 0xf4058553, ClassOp, FpMvHX, 10, 11, 0, 0, 0, 0, 0, 0x1e, 2},
	{"fcvt.w.h", 0xc405f553, ClassOp, FpCvtWH, 10, 11, 0, 0, 7, 0, 0, 0x18, 2},
	{"fcvt.wu.h", 0xc415f553, ClassOp, FpCvtWuH, 10, 11, 1, 0, 7, 0, 0, 0x18, 2},
	{"fcvt.l.h", 0xc425f553, ClassOp, FpCvtLH, 10, 11, 2, 0, 7, 0, 0, 0x18, 2},
	{"fcvt.lu.h", 0xc435f553, ClassOp, FpCvtLuH, 10, 11, 3, 0, 7, 0, 0, 0x18, 2},
	{"fcvt.h.w", 0xd405f553, ClassOp, FpCvtHW, 10, 11, 0, 0, 7, 0, 0, 0x1a, 2},
	{"fcvt.h.wu", 0xd415f553, ClassOp, FpCvtHWu, 10, 11, 1, 0, 7, 0, 0, 0x1a, 2},
	{"fcvt.h.l", 0xd425f553, ClassOp, FpCvtHL, 10, 11, 2, 0, 7, 0, 0, 0x1a, 2},
	{"fcvt.h.lu", 0xd435f553, ClassOp, FpCvtHLu, 10, 11, 3, 0, 7, 0, 0, 0x1a, 2},
	{"fcvt.s.h", 0x40258553, ClassOp, FpCvtSH, 10, 11, 2, 0, 0, 0, 0, 0x08, 0},
	{"fcvt.h.s", 0x4405f553, ClassOp, FpCvtHS, 10, 11, 0, 0, 7, 0, 0, 0x08, 2},
	{"fcvt.d.h", 0x42258553, ClassOp, FpCvtDH, 10, 11, 2, 0, 0, 0, 0, 0x08, 1},
	{"fcvt.h.d", 0x4415f553, ClassOp, FpCvtHD, 10, 11, 1, 0, 7, 0, 0, 0x08, 2},
	{"fmadd.h", 0x6cc5f543, ClassMul, FpMaddH, 10, 11, 12, 13, 7, 0, 0, 0x43, 2},
	{"fmsub.h", 0x6cc5f547, ClassMul, FpMsubH, 10, 11, 12, 13, 7, 0, 0, 0x47, 2},
	{"fnmsub.h", 0x6cc5f54b, ClassMul, FpNmsubH, 10, 11, 12, 13, 7, 0, 0, 0x4b, 2},
	{"fnmadd.h", 0x6cc5f54f, ClassMul, FpNmaddH, 10, 11, 12, 13, 7, 0, 0, 0x4f, 2},
	// explicit rounding modes
	{"fcvt.w.h rtz", 0xc4059553, ClassOp, FpCvtWH, 10, 11, 0, 0, 1, 0, 0, 0x18, 2},
	{"fcvt.w.h rup", 0xc405b5d3, ClassOp, FpCvtWH, 11, 11, 0, 0, 3, 0, 0, 0x18, 2},
	{"fcvt.w.h rdn", 0xc405a653, ClassOp, FpCvtWH, 12, 11, 0, 0, 2, 0, 0, 0x18, 2},
	{"fcvt.w.h rmm", 0xc405c6d3, ClassOp, FpCvtWH, 13, 11, 0, 0, 4, 0, 0, 0x18, 2},
	{"fadd.h rtz", 0x04c59753, ClassOp, FpAddH, 14, 11, 12, 0, 1, 0, 0, 0x00, 2},
	{"fadd.h rup", 0x04c5b7d3, ClassOp, FpAddH, 15, 11, 12, 0, 3, 0, 0, 0x00, 2},
	{"fadd.h rdn", 0x04c5a853, ClassOp, FpAddH, 16, 11, 12, 0, 2, 0, 0, 0x00, 2},
	{"fadd.h rmm", 0x04c5c8d3, ClassOp, FpAddH, 17, 11, 12, 0, 4, 0, 0, 0x00, 2},
	{"fdiv.h rtz", 0x1cc59453, ClassOp, FpDivH, 8, 11, 12, 0, 1, 0, 0, 0x03, 2},
	{"fsqrt.h rup", 0x5c05b4d3, ClassOp, FpSqrtH, 9, 11, 0, 0, 3, 0, 0, 0x0b, 2},
	{"fmadd.h rdn", 0x6cc5a943, ClassMul, FpMaddH, 18, 11, 12, 13, 2, 0, 0, 0x43, 2},
}

func TestZfhDecode(t *testing.T) {
	for _, c := range zfhDecodeCases {
		in, err := Decode(0x1000, c.word)
		if err != nil {
			t.Fatalf("%s: decode %#08x: %v", c.name, c.word, err)
		}
		if in.Class != c.class || in.FpOp != c.op || in.Rd != c.rd ||
			in.Rs1 != c.rs1 || in.Rs2 != c.rs2 || in.Rs3 != c.rs3 ||
			in.Rm != c.rm || in.Imm != c.imm || in.MemSize != c.mem {
			t.Fatalf("%s (%#08x): got class=%v op=%d rd=%d rs1=%d rs2=%d rs3=%d rm=%d imm=%d size=%d",
				c.name, c.word, in.Class, in.FpOp, in.Rd, in.Rs1, in.Rs2,
				in.Rs3, in.Rm, in.Imm, in.MemSize)
		}
		// The decoded fields must reproduce the assembler's word.
		var got uint32
		switch c.class {
		case ClassLoad:
			got = encFLH(c.rd, c.rs1, uint32(c.imm))
		case ClassStore:
			got = encFSH(c.rs2, c.rs1, uint32(c.imm))
		case ClassMul:
			got = encFMA(c.f5, c.rd, c.rm, c.rs1, c.rs2, c.rs3)
		default:
			got = encFP(c.f5, c.rd, c.rm, c.rs1, c.rs2, c.fmtv)
		}
		if got != c.word {
			t.Errorf("%s: rebuilt %#08x, assembler says %#08x", c.name, got, c.word)
		}
	}
}

func TestZfhDecodeIllegal(t *testing.T) {
	bad := map[string]uint32{
		"fadd.h rm=5":  encFP(0x00, 10, 5, 11, 12, 2),
		"fadd.h rm=6":  encFP(0x00, 10, 6, 11, 12, 2),
		"fsqrt.h rs2":  encFP(0x0b, 10, 7, 11, 3, 2),
		"fcvt.h.h":     encFP(0x08, 10, 7, 11, 2, 2),
		"fmv.x.h rs2":  encFP(0x1c, 10, 0, 11, 1, 2),
		"fclass.h rs2": encFP(0x1c, 10, 1, 11, 1, 2),
		"fmv.h.x rs2":  encFP(0x1e, 10, 0, 11, 1, 2),
		"sgnj f3=3":    encFP(0x04, 10, 3, 11, 12, 2),
		"minmax f3=2":  encFP(0x05, 10, 2, 11, 12, 2),
		"cmp f3=3":     encFP(0x14, 10, 3, 11, 12, 2),
		"fcvt.w.h rs2": encFP(0x18, 10, 7, 11, 4, 2),
		"fcvt.h.w rs2": encFP(0x1a, 10, 7, 11, 4, 2),
		"funct5=0x1f":  encFP(0x1f, 10, 7, 11, 12, 2),
	}
	for name, w := range bad {
		if _, err := Decode(0x1000, w); err == nil {
			t.Errorf("%s (%#08x) decoded without error", name, w)
		}
	}

	// S/D forms are part of the implemented F/D extension: they must decode
	// with the width/operation the execution path expects (the old Zfh-only
	// test rejected them).
	legal := []struct {
		name  string
		w     uint32
		width uint8
		op    uint8
	}{
		{"flw", 0x00052507, 32, FpLoadH},
		{"fsw", 0x00b5a027, 32, FpStoreH},
		{"fadd.s", encFP(0x00, 10, 7, 11, 12, 0), 32, FpAddH},
		{"fadd.d", encFP(0x00, 10, 7, 11, 12, 1), 64, FpAddH},
		{"fmadd.s", 0x68c5f543, 32, FpMaddH},
	}
	for _, c := range legal {
		in, err := Decode(0x1000, c.w)
		if err != nil {
			t.Errorf("%s (%#08x): %v", c.name, c.w, err)
			continue
		}
		if in.FpWidth != c.width || in.FpOp != c.op {
			t.Errorf("%s (%#08x): width=%d op=%d, want width=%d op=%d",
				c.name, c.w, in.FpWidth, in.FpOp, c.width, c.op)
		}
	}
}

// ---------------------------------------------------------------------------
// Execution helpers
// ---------------------------------------------------------------------------

var zfhF5 = map[string]uint32{
	"fadd.h": 0x00, "fsub.h": 0x01, "fmul.h": 0x02, "fdiv.h": 0x03,
	"fsqrt.h": 0x0b,
}

func zfhBinWord(name string, rm uint8) uint32 {
	rs2 := uint8(12)
	if name == "fsqrt.h" {
		rs2 = 0
	}
	return encFP(zfhF5[name], 10, rm, 11, rs2, 2)
}

var zfhFmaOp = map[string]uint32{
	"madd": 0x43, "msub": 0x47, "nmsub": 0x4b, "nmadd": 0x4f,
}

var zfhCvtOp = map[string]uint8{
	"fcvt.w.h": FpCvtWH, "fcvt.wu.h": FpCvtWuH,
	"fcvt.l.h": FpCvtLH, "fcvt.lu.h": FpCvtLuH,
	"fcvt.h.w": FpCvtHW, "fcvt.h.wu": FpCvtHWu,
	"fcvt.h.l": FpCvtHL, "fcvt.h.lu": FpCvtHLu,
}

func zfhCvtWord(op uint8, rm uint8) uint32 {
	rs2 := map[uint8]uint8{
		FpCvtWH: 0, FpCvtWuH: 1, FpCvtLH: 2, FpCvtLuH: 3,
		FpCvtHW: 0, FpCvtHWu: 1, FpCvtHL: 2, FpCvtHLu: 3,
	}[op]
	f5 := uint32(0x18)
	if op >= FpCvtHW && op <= FpCvtHLu {
		f5 = 0x1a
	}
	return encFP(f5, 10, rm, 11, rs2, 2)
}

func zfhExec(t *testing.T, st *State, bus Bus, w uint32) Inst {
	t.Helper()
	in, err := Decode(st.PC, w)
	if err != nil {
		t.Fatalf("decode %#08x: %v", w, err)
	}
	if _, tr := Exec(st, in, bus); tr != nil {
		t.Fatalf("trap %+v executing %#08x (%v)", *tr, w, in.FpOp)
	}
	return in
}

func zfhF(t *testing.T, st *State, r uint8) uint16 {
	t.Helper()
	if v := st.F[r]; v>>16 != 0xffff_ffff_ffff {
		t.Fatalf("f%d = %#x is not NaN-boxed", r, v)
	}
	return uint16(st.F[r])
}

// ---------------------------------------------------------------------------
// Arithmetic, fflags and rounding modes
// ---------------------------------------------------------------------------

type zfhBinCase struct {
	name  string
	a, b  uint16
	rm    uint8
	want  uint16
	flags uint8
}

var zfhBinCases = []zfhBinCase{
	{"fadd.h", 0x3c00, 0x3c00, rmRNE, 0x4000, 0},
	{"fadd.h", 0x3c00, 0x3c00, rmRTZ, 0x4000, 0},
	{"fadd.h", 0x3c00, 0x3c00, rmRDN, 0x4000, 0},
	{"fadd.h", 0x3c00, 0x3c00, rmRUP, 0x4000, 0},
	{"fadd.h", 0x3c00, 0x3c00, rmRMM, 0x4000, 0},
	{"fadd.h", 0x3c00, 0x3800, rmRNE, 0x3e00, 0},
	{"fadd.h", 0x3c00, 0x3800, rmRTZ, 0x3e00, 0},
	{"fadd.h", 0x3c00, 0x3800, rmRDN, 0x3e00, 0},
	{"fadd.h", 0x3c00, 0x3800, rmRUP, 0x3e00, 0},
	{"fadd.h", 0x3c00, 0x3800, rmRMM, 0x3e00, 0},
	{"fadd.h", 0x3c00, 0x3c01, rmRNE, 0x4000, 1},
	{"fadd.h", 0x3c00, 0x3c01, rmRTZ, 0x4000, 1},
	{"fadd.h", 0x3c00, 0x3c01, rmRDN, 0x4000, 1},
	{"fadd.h", 0x3c00, 0x3c01, rmRUP, 0x4001, 1},
	{"fadd.h", 0x3c00, 0x3c01, rmRMM, 0x4001, 1},
	{"fadd.h", 0x3c00, 0x1000, rmRNE, 0x3c00, 1},
	{"fadd.h", 0x3c00, 0x1000, rmRTZ, 0x3c00, 1},
	{"fadd.h", 0x3c00, 0x1000, rmRDN, 0x3c00, 1},
	{"fadd.h", 0x3c00, 0x1000, rmRUP, 0x3c01, 1},
	{"fadd.h", 0x3c00, 0x1000, rmRMM, 0x3c01, 1},
	{"fadd.h", 0x3c00, 0x0800, rmRNE, 0x3c00, 1},
	{"fadd.h", 0x3c00, 0x0800, rmRTZ, 0x3c00, 1},
	{"fadd.h", 0x3c00, 0x0800, rmRDN, 0x3c00, 1},
	{"fadd.h", 0x3c00, 0x0800, rmRUP, 0x3c01, 1},
	{"fadd.h", 0x3c00, 0x0800, rmRMM, 0x3c00, 1},
	{"fadd.h", 0x7bff, 0x7bff, rmRNE, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x7bff, rmRTZ, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x7bff, rmRDN, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x7bff, rmRUP, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x7bff, rmRMM, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x5000, rmRNE, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x5000, rmRTZ, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x5000, rmRDN, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x5000, rmRUP, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x5000, rmRMM, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x4c00, rmRNE, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x4c00, rmRTZ, 0x7bff, 1},
	{"fadd.h", 0x7bff, 0x4c00, rmRDN, 0x7bff, 1},
	{"fadd.h", 0x7bff, 0x4c00, rmRUP, 0x7c00, 5},
	{"fadd.h", 0x7bff, 0x4c00, rmRMM, 0x7c00, 5},
	{"fadd.h", 0x0001, 0x0001, rmRNE, 0x0002, 0},
	{"fadd.h", 0x0001, 0x0001, rmRTZ, 0x0002, 0},
	{"fadd.h", 0x0001, 0x0001, rmRDN, 0x0002, 0},
	{"fadd.h", 0x0001, 0x0001, rmRUP, 0x0002, 0},
	{"fadd.h", 0x0001, 0x0001, rmRMM, 0x0002, 0},
	{"fadd.h", 0x0001, 0x0002, rmRNE, 0x0003, 0},
	{"fadd.h", 0x0001, 0x0002, rmRTZ, 0x0003, 0},
	{"fadd.h", 0x0001, 0x0002, rmRDN, 0x0003, 0},
	{"fadd.h", 0x0001, 0x0002, rmRUP, 0x0003, 0},
	{"fadd.h", 0x0001, 0x0002, rmRMM, 0x0003, 0},
	{"fadd.h", 0x03ff, 0x0001, rmRNE, 0x0400, 0},
	{"fadd.h", 0x03ff, 0x0001, rmRTZ, 0x0400, 0},
	{"fadd.h", 0x03ff, 0x0001, rmRDN, 0x0400, 0},
	{"fadd.h", 0x03ff, 0x0001, rmRUP, 0x0400, 0},
	{"fadd.h", 0x03ff, 0x0001, rmRMM, 0x0400, 0},
	{"fadd.h", 0x3c00, 0xbc00, rmRNE, 0x0000, 0},
	{"fadd.h", 0x3c00, 0xbc00, rmRTZ, 0x0000, 0},
	{"fadd.h", 0x3c00, 0xbc00, rmRDN, 0x8000, 0},
	{"fadd.h", 0x3c00, 0xbc00, rmRUP, 0x0000, 0},
	{"fadd.h", 0x3c00, 0xbc00, rmRMM, 0x0000, 0},
	{"fadd.h", 0x8000, 0x8000, rmRNE, 0x8000, 0},
	{"fadd.h", 0x8000, 0x8000, rmRTZ, 0x8000, 0},
	{"fadd.h", 0x8000, 0x8000, rmRDN, 0x8000, 0},
	{"fadd.h", 0x8000, 0x8000, rmRUP, 0x8000, 0},
	{"fadd.h", 0x8000, 0x8000, rmRMM, 0x8000, 0},
	{"fadd.h", 0x0000, 0x8000, rmRNE, 0x0000, 0},
	{"fadd.h", 0x0000, 0x8000, rmRTZ, 0x0000, 0},
	{"fadd.h", 0x0000, 0x8000, rmRDN, 0x8000, 0},
	{"fadd.h", 0x0000, 0x8000, rmRUP, 0x0000, 0},
	{"fadd.h", 0x0000, 0x8000, rmRMM, 0x0000, 0},
	{"fadd.h", 0x7c00, 0xfc00, rmRNE, 0x7e00, 16},
	{"fadd.h", 0x7c00, 0xfc00, rmRTZ, 0x7e00, 16},
	{"fadd.h", 0x7c00, 0xfc00, rmRDN, 0x7e00, 16},
	{"fadd.h", 0x7c00, 0xfc00, rmRUP, 0x7e00, 16},
	{"fadd.h", 0x7c00, 0xfc00, rmRMM, 0x7e00, 16},
	{"fadd.h", 0x7c00, 0x3c00, rmRNE, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x3c00, rmRTZ, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x3c00, rmRDN, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x3c00, rmRUP, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x3c00, rmRMM, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x7c00, rmRNE, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x7c00, rmRTZ, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x7c00, rmRDN, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x7c00, rmRUP, 0x7c00, 0},
	{"fadd.h", 0x7c00, 0x7c00, rmRMM, 0x7c00, 0},
	{"fadd.h", 0x7e01, 0x3c00, rmRNE, 0x7e00, 0},
	{"fadd.h", 0x7e01, 0x3c00, rmRTZ, 0x7e00, 0},
	{"fadd.h", 0x7e01, 0x3c00, rmRDN, 0x7e00, 0},
	{"fadd.h", 0x7e01, 0x3c00, rmRUP, 0x7e00, 0},
	{"fadd.h", 0x7e01, 0x3c00, rmRMM, 0x7e00, 0},
	{"fadd.h", 0x7c01, 0x3c00, rmRNE, 0x7e00, 16},
	{"fadd.h", 0x7c01, 0x3c00, rmRTZ, 0x7e00, 16},
	{"fadd.h", 0x7c01, 0x3c00, rmRDN, 0x7e00, 16},
	{"fadd.h", 0x7c01, 0x3c00, rmRUP, 0x7e00, 16},
	{"fadd.h", 0x7c01, 0x3c00, rmRMM, 0x7e00, 16},
	{"fadd.h", 0xfc00, 0x7c01, rmRNE, 0x7e00, 16},
	{"fadd.h", 0xfc00, 0x7c01, rmRTZ, 0x7e00, 16},
	{"fadd.h", 0xfc00, 0x7c01, rmRDN, 0x7e00, 16},
	{"fadd.h", 0xfc00, 0x7c01, rmRUP, 0x7e00, 16},
	{"fadd.h", 0xfc00, 0x7c01, rmRMM, 0x7e00, 16},
	{"fadd.h", 0x3c00, 0xfbff, rmRNE, 0xfbff, 1},
	{"fadd.h", 0x3c00, 0xfbff, rmRTZ, 0xfbfe, 1},
	{"fadd.h", 0x3c00, 0xfbff, rmRDN, 0xfbff, 1},
	{"fadd.h", 0x3c00, 0xfbff, rmRUP, 0xfbfe, 1},
	{"fadd.h", 0x3c00, 0xfbff, rmRMM, 0xfbff, 1},
	{"fadd.h", 0x3c00, 0x3bff, rmRNE, 0x4000, 1},
	{"fadd.h", 0x3c00, 0x3bff, rmRTZ, 0x3fff, 1},
	{"fadd.h", 0x3c00, 0x3bff, rmRDN, 0x3fff, 1},
	{"fadd.h", 0x3c00, 0x3bff, rmRUP, 0x4000, 1},
	{"fadd.h", 0x3c00, 0x3bff, rmRMM, 0x4000, 1},
	{"fadd.h", 0x3fff, 0x3c01, rmRNE, 0x4200, 0},
	{"fadd.h", 0x3fff, 0x3c01, rmRTZ, 0x4200, 0},
	{"fadd.h", 0x3fff, 0x3c01, rmRDN, 0x4200, 0},
	{"fadd.h", 0x3fff, 0x3c01, rmRUP, 0x4200, 0},
	{"fadd.h", 0x3fff, 0x3c01, rmRMM, 0x4200, 0},
	{"fadd.h", 0x0400, 0x0400, rmRNE, 0x0800, 0},
	{"fadd.h", 0x0400, 0x0400, rmRTZ, 0x0800, 0},
	{"fadd.h", 0x0400, 0x0400, rmRDN, 0x0800, 0},
	{"fadd.h", 0x0400, 0x0400, rmRUP, 0x0800, 0},
	{"fadd.h", 0x0400, 0x0400, rmRMM, 0x0800, 0},
	{"fadd.h", 0x0200, 0x0200, rmRNE, 0x0400, 0},
	{"fadd.h", 0x0200, 0x0200, rmRTZ, 0x0400, 0},
	{"fadd.h", 0x0200, 0x0200, rmRDN, 0x0400, 0},
	{"fadd.h", 0x0200, 0x0200, rmRUP, 0x0400, 0},
	{"fadd.h", 0x0200, 0x0200, rmRMM, 0x0400, 0},
	{"fadd.h", 0x7bff, 0xfbff, rmRNE, 0x0000, 0},
	{"fadd.h", 0x7bff, 0xfbff, rmRTZ, 0x0000, 0},
	{"fadd.h", 0x7bff, 0xfbff, rmRDN, 0x8000, 0},
	{"fadd.h", 0x7bff, 0xfbff, rmRUP, 0x0000, 0},
	{"fadd.h", 0x7bff, 0xfbff, rmRMM, 0x0000, 0},
	{"fsub.h", 0x3c00, 0x3c00, rmRNE, 0x0000, 0},
	{"fsub.h", 0x3c00, 0x3c00, rmRTZ, 0x0000, 0},
	{"fsub.h", 0x3c00, 0x3c00, rmRDN, 0x8000, 0},
	{"fsub.h", 0x3c00, 0x3c00, rmRUP, 0x0000, 0},
	{"fsub.h", 0x3c00, 0x3c00, rmRMM, 0x0000, 0},
	{"fsub.h", 0x3c00, 0x3800, rmRNE, 0x3800, 0},
	{"fsub.h", 0x3c00, 0x3800, rmRTZ, 0x3800, 0},
	{"fsub.h", 0x3c00, 0x3800, rmRDN, 0x3800, 0},
	{"fsub.h", 0x3c00, 0x3800, rmRUP, 0x3800, 0},
	{"fsub.h", 0x3c00, 0x3800, rmRMM, 0x3800, 0},
	{"fsub.h", 0x0000, 0x0000, rmRNE, 0x0000, 0},
	{"fsub.h", 0x0000, 0x0000, rmRTZ, 0x0000, 0},
	{"fsub.h", 0x0000, 0x0000, rmRDN, 0x8000, 0},
	{"fsub.h", 0x0000, 0x0000, rmRUP, 0x0000, 0},
	{"fsub.h", 0x0000, 0x0000, rmRMM, 0x0000, 0},
	{"fsub.h", 0x8000, 0x0000, rmRNE, 0x8000, 0},
	{"fsub.h", 0x8000, 0x0000, rmRTZ, 0x8000, 0},
	{"fsub.h", 0x8000, 0x0000, rmRDN, 0x8000, 0},
	{"fsub.h", 0x8000, 0x0000, rmRUP, 0x8000, 0},
	{"fsub.h", 0x8000, 0x0000, rmRMM, 0x8000, 0},
	{"fsub.h", 0x0001, 0x0001, rmRNE, 0x0000, 0},
	{"fsub.h", 0x0001, 0x0001, rmRTZ, 0x0000, 0},
	{"fsub.h", 0x0001, 0x0001, rmRDN, 0x8000, 0},
	{"fsub.h", 0x0001, 0x0001, rmRUP, 0x0000, 0},
	{"fsub.h", 0x0001, 0x0001, rmRMM, 0x0000, 0},
	{"fsub.h", 0x7bff, 0xfbff, rmRNE, 0x7c00, 5},
	{"fsub.h", 0x7bff, 0xfbff, rmRTZ, 0x7c00, 5},
	{"fsub.h", 0x7bff, 0xfbff, rmRDN, 0x7c00, 5},
	{"fsub.h", 0x7bff, 0xfbff, rmRUP, 0x7c00, 5},
	{"fsub.h", 0x7bff, 0xfbff, rmRMM, 0x7c00, 5},
	{"fsub.h", 0x7bff, 0x3800, rmRNE, 0x7bff, 1},
	{"fsub.h", 0x7bff, 0x3800, rmRTZ, 0x7bfe, 1},
	{"fsub.h", 0x7bff, 0x3800, rmRDN, 0x7bfe, 1},
	{"fsub.h", 0x7bff, 0x3800, rmRUP, 0x7bff, 1},
	{"fsub.h", 0x7bff, 0x3800, rmRMM, 0x7bff, 1},
	{"fsub.h", 0x7c00, 0x7c00, rmRNE, 0x7e00, 16},
	{"fsub.h", 0x7c00, 0x7c00, rmRTZ, 0x7e00, 16},
	{"fsub.h", 0x7c00, 0x7c00, rmRDN, 0x7e00, 16},
	{"fsub.h", 0x7c00, 0x7c00, rmRUP, 0x7e00, 16},
	{"fsub.h", 0x7c00, 0x7c00, rmRMM, 0x7e00, 16},
	{"fsub.h", 0x3c00, 0x4000, rmRNE, 0xbc00, 0},
	{"fsub.h", 0x3c00, 0x4000, rmRTZ, 0xbc00, 0},
	{"fsub.h", 0x3c00, 0x4000, rmRDN, 0xbc00, 0},
	{"fsub.h", 0x3c00, 0x4000, rmRUP, 0xbc00, 0},
	{"fsub.h", 0x3c00, 0x4000, rmRMM, 0xbc00, 0},
	{"fmul.h", 0x3c00, 0x3c00, rmRNE, 0x3c00, 0},
	{"fmul.h", 0x3c00, 0x3c00, rmRTZ, 0x3c00, 0},
	{"fmul.h", 0x3c00, 0x3c00, rmRDN, 0x3c00, 0},
	{"fmul.h", 0x3c00, 0x3c00, rmRUP, 0x3c00, 0},
	{"fmul.h", 0x3c00, 0x3c00, rmRMM, 0x3c00, 0},
	{"fmul.h", 0x3e00, 0x3e00, rmRNE, 0x4080, 0},
	{"fmul.h", 0x3e00, 0x3e00, rmRTZ, 0x4080, 0},
	{"fmul.h", 0x3e00, 0x3e00, rmRDN, 0x4080, 0},
	{"fmul.h", 0x3e00, 0x3e00, rmRUP, 0x4080, 0},
	{"fmul.h", 0x3e00, 0x3e00, rmRMM, 0x4080, 0},
	{"fmul.h", 0x3c00, 0xbc00, rmRNE, 0xbc00, 0},
	{"fmul.h", 0x3c00, 0xbc00, rmRTZ, 0xbc00, 0},
	{"fmul.h", 0x3c00, 0xbc00, rmRDN, 0xbc00, 0},
	{"fmul.h", 0x3c00, 0xbc00, rmRUP, 0xbc00, 0},
	{"fmul.h", 0x3c00, 0xbc00, rmRMM, 0xbc00, 0},
	{"fmul.h", 0x7bff, 0x4000, rmRNE, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x4000, rmRTZ, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x4000, rmRDN, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x4000, rmRUP, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x4000, rmRMM, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x3c01, rmRNE, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x3c01, rmRTZ, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x3c01, rmRDN, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x3c01, rmRUP, 0x7c00, 5},
	{"fmul.h", 0x7bff, 0x3c01, rmRMM, 0x7c00, 5},
	{"fmul.h", 0x0001, 0x0001, rmRNE, 0x0000, 3},
	{"fmul.h", 0x0001, 0x0001, rmRTZ, 0x0000, 3},
	{"fmul.h", 0x0001, 0x0001, rmRDN, 0x0000, 3},
	{"fmul.h", 0x0001, 0x0001, rmRUP, 0x0001, 3},
	{"fmul.h", 0x0001, 0x0001, rmRMM, 0x0000, 3},
	{"fmul.h", 0x0001, 0x3c00, rmRNE, 0x0001, 0},
	{"fmul.h", 0x0001, 0x3c00, rmRTZ, 0x0001, 0},
	{"fmul.h", 0x0001, 0x3c00, rmRDN, 0x0001, 0},
	{"fmul.h", 0x0001, 0x3c00, rmRUP, 0x0001, 0},
	{"fmul.h", 0x0001, 0x3c00, rmRMM, 0x0001, 0},
	{"fmul.h", 0x0400, 0x0400, rmRNE, 0x0000, 3},
	{"fmul.h", 0x0400, 0x0400, rmRTZ, 0x0000, 3},
	{"fmul.h", 0x0400, 0x0400, rmRDN, 0x0000, 3},
	{"fmul.h", 0x0400, 0x0400, rmRUP, 0x0001, 3},
	{"fmul.h", 0x0400, 0x0400, rmRMM, 0x0000, 3},
	{"fmul.h", 0x7c00, 0x0000, rmRNE, 0x7e00, 16},
	{"fmul.h", 0x7c00, 0x0000, rmRTZ, 0x7e00, 16},
	{"fmul.h", 0x7c00, 0x0000, rmRDN, 0x7e00, 16},
	{"fmul.h", 0x7c00, 0x0000, rmRUP, 0x7e00, 16},
	{"fmul.h", 0x7c00, 0x0000, rmRMM, 0x7e00, 16},
	{"fmul.h", 0x7c00, 0xbc00, rmRNE, 0xfc00, 0},
	{"fmul.h", 0x7c00, 0xbc00, rmRTZ, 0xfc00, 0},
	{"fmul.h", 0x7c00, 0xbc00, rmRDN, 0xfc00, 0},
	{"fmul.h", 0x7c00, 0xbc00, rmRUP, 0xfc00, 0},
	{"fmul.h", 0x7c00, 0xbc00, rmRMM, 0xfc00, 0},
	{"fmul.h", 0x7e01, 0x3c00, rmRNE, 0x7e00, 0},
	{"fmul.h", 0x7e01, 0x3c00, rmRTZ, 0x7e00, 0},
	{"fmul.h", 0x7e01, 0x3c00, rmRDN, 0x7e00, 0},
	{"fmul.h", 0x7e01, 0x3c00, rmRUP, 0x7e00, 0},
	{"fmul.h", 0x7e01, 0x3c00, rmRMM, 0x7e00, 0},
	{"fmul.h", 0x7c00, 0x0001, rmRNE, 0x7c00, 0},
	{"fmul.h", 0x7c00, 0x0001, rmRTZ, 0x7c00, 0},
	{"fmul.h", 0x7c00, 0x0001, rmRDN, 0x7c00, 0},
	{"fmul.h", 0x7c00, 0x0001, rmRUP, 0x7c00, 0},
	{"fmul.h", 0x7c00, 0x0001, rmRMM, 0x7c00, 0},
	{"fmul.h", 0xbbff, 0x3c01, rmRNE, 0xbc00, 1},
	{"fmul.h", 0xbbff, 0x3c01, rmRTZ, 0xbc00, 1},
	{"fmul.h", 0xbbff, 0x3c01, rmRDN, 0xbc01, 1},
	{"fmul.h", 0xbbff, 0x3c01, rmRUP, 0xbc00, 1},
	{"fmul.h", 0xbbff, 0x3c01, rmRMM, 0xbc00, 1},
	{"fmul.h", 0x3fff, 0x3c01, rmRNE, 0x4000, 1},
	{"fmul.h", 0x3fff, 0x3c01, rmRTZ, 0x4000, 1},
	{"fmul.h", 0x3fff, 0x3c01, rmRDN, 0x4000, 1},
	{"fmul.h", 0x3fff, 0x3c01, rmRUP, 0x4001, 1},
	{"fmul.h", 0x3fff, 0x3c01, rmRMM, 0x4000, 1},
	{"fmul.h", 0x0200, 0x0200, rmRNE, 0x0000, 3},
	{"fmul.h", 0x0200, 0x0200, rmRTZ, 0x0000, 3},
	{"fmul.h", 0x0200, 0x0200, rmRDN, 0x0000, 3},
	{"fmul.h", 0x0200, 0x0200, rmRUP, 0x0001, 3},
	{"fmul.h", 0x0200, 0x0200, rmRMM, 0x0000, 3},
	{"fmul.h", 0x0400, 0x0002, rmRNE, 0x0000, 3},
	{"fmul.h", 0x0400, 0x0002, rmRTZ, 0x0000, 3},
	{"fmul.h", 0x0400, 0x0002, rmRDN, 0x0000, 3},
	{"fmul.h", 0x0400, 0x0002, rmRUP, 0x0001, 3},
	{"fmul.h", 0x0400, 0x0002, rmRMM, 0x0000, 3},
	{"fdiv.h", 0x3c00, 0x4000, rmRNE, 0x3800, 0},
	{"fdiv.h", 0x3c00, 0x4000, rmRTZ, 0x3800, 0},
	{"fdiv.h", 0x3c00, 0x4000, rmRDN, 0x3800, 0},
	{"fdiv.h", 0x3c00, 0x4000, rmRUP, 0x3800, 0},
	{"fdiv.h", 0x3c00, 0x4000, rmRMM, 0x3800, 0},
	{"fdiv.h", 0x3c00, 0x4200, rmRNE, 0x3555, 1},
	{"fdiv.h", 0x3c00, 0x4200, rmRTZ, 0x3555, 1},
	{"fdiv.h", 0x3c00, 0x4200, rmRDN, 0x3555, 1},
	{"fdiv.h", 0x3c00, 0x4200, rmRUP, 0x3556, 1},
	{"fdiv.h", 0x3c00, 0x4200, rmRMM, 0x3555, 1},
	{"fdiv.h", 0x3c00, 0x0000, rmRNE, 0x7c00, 8},
	{"fdiv.h", 0x3c00, 0x0000, rmRTZ, 0x7c00, 8},
	{"fdiv.h", 0x3c00, 0x0000, rmRDN, 0x7c00, 8},
	{"fdiv.h", 0x3c00, 0x0000, rmRUP, 0x7c00, 8},
	{"fdiv.h", 0x3c00, 0x0000, rmRMM, 0x7c00, 8},
	{"fdiv.h", 0x3c00, 0x8000, rmRNE, 0xfc00, 8},
	{"fdiv.h", 0x3c00, 0x8000, rmRTZ, 0xfc00, 8},
	{"fdiv.h", 0x3c00, 0x8000, rmRDN, 0xfc00, 8},
	{"fdiv.h", 0x3c00, 0x8000, rmRUP, 0xfc00, 8},
	{"fdiv.h", 0x3c00, 0x8000, rmRMM, 0xfc00, 8},
	{"fdiv.h", 0x0000, 0x0000, rmRNE, 0x7e00, 16},
	{"fdiv.h", 0x0000, 0x0000, rmRTZ, 0x7e00, 16},
	{"fdiv.h", 0x0000, 0x0000, rmRDN, 0x7e00, 16},
	{"fdiv.h", 0x0000, 0x0000, rmRUP, 0x7e00, 16},
	{"fdiv.h", 0x0000, 0x0000, rmRMM, 0x7e00, 16},
	{"fdiv.h", 0x7c00, 0x7c00, rmRNE, 0x7e00, 16},
	{"fdiv.h", 0x7c00, 0x7c00, rmRTZ, 0x7e00, 16},
	{"fdiv.h", 0x7c00, 0x7c00, rmRDN, 0x7e00, 16},
	{"fdiv.h", 0x7c00, 0x7c00, rmRUP, 0x7e00, 16},
	{"fdiv.h", 0x7c00, 0x7c00, rmRMM, 0x7e00, 16},
	{"fdiv.h", 0x7c00, 0x3c00, rmRNE, 0x7c00, 0},
	{"fdiv.h", 0x7c00, 0x3c00, rmRTZ, 0x7c00, 0},
	{"fdiv.h", 0x7c00, 0x3c00, rmRDN, 0x7c00, 0},
	{"fdiv.h", 0x7c00, 0x3c00, rmRUP, 0x7c00, 0},
	{"fdiv.h", 0x7c00, 0x3c00, rmRMM, 0x7c00, 0},
	{"fdiv.h", 0x3c00, 0x7c00, rmRNE, 0x0000, 0},
	{"fdiv.h", 0x3c00, 0x7c00, rmRTZ, 0x0000, 0},
	{"fdiv.h", 0x3c00, 0x7c00, rmRDN, 0x0000, 0},
	{"fdiv.h", 0x3c00, 0x7c00, rmRUP, 0x0000, 0},
	{"fdiv.h", 0x3c00, 0x7c00, rmRMM, 0x0000, 0},
	{"fdiv.h", 0x0000, 0x3c00, rmRNE, 0x0000, 0},
	{"fdiv.h", 0x0000, 0x3c00, rmRTZ, 0x0000, 0},
	{"fdiv.h", 0x0000, 0x3c00, rmRDN, 0x0000, 0},
	{"fdiv.h", 0x0000, 0x3c00, rmRUP, 0x0000, 0},
	{"fdiv.h", 0x0000, 0x3c00, rmRMM, 0x0000, 0},
	{"fdiv.h", 0x7bff, 0x0001, rmRNE, 0x7c00, 5},
	{"fdiv.h", 0x7bff, 0x0001, rmRTZ, 0x7c00, 5},
	{"fdiv.h", 0x7bff, 0x0001, rmRDN, 0x7c00, 5},
	{"fdiv.h", 0x7bff, 0x0001, rmRUP, 0x7c00, 5},
	{"fdiv.h", 0x7bff, 0x0001, rmRMM, 0x7c00, 5},
	{"fdiv.h", 0x0001, 0x7bff, rmRNE, 0x0000, 3},
	{"fdiv.h", 0x0001, 0x7bff, rmRTZ, 0x0000, 3},
	{"fdiv.h", 0x0001, 0x7bff, rmRDN, 0x0000, 3},
	{"fdiv.h", 0x0001, 0x7bff, rmRUP, 0x0001, 3},
	{"fdiv.h", 0x0001, 0x7bff, rmRMM, 0x0000, 3},
	{"fdiv.h", 0x3c01, 0x3c00, rmRNE, 0x3c01, 0},
	{"fdiv.h", 0x3c01, 0x3c00, rmRTZ, 0x3c01, 0},
	{"fdiv.h", 0x3c01, 0x3c00, rmRDN, 0x3c01, 0},
	{"fdiv.h", 0x3c01, 0x3c00, rmRUP, 0x3c01, 0},
	{"fdiv.h", 0x3c01, 0x3c00, rmRMM, 0x3c01, 0},
	{"fdiv.h", 0x7e01, 0x3c00, rmRNE, 0x7e00, 0},
	{"fdiv.h", 0x7e01, 0x3c00, rmRTZ, 0x7e00, 0},
	{"fdiv.h", 0x7e01, 0x3c00, rmRDN, 0x7e00, 0},
	{"fdiv.h", 0x7e01, 0x3c00, rmRUP, 0x7e00, 0},
	{"fdiv.h", 0x7e01, 0x3c00, rmRMM, 0x7e00, 0},
	{"fsqrt.h", 0x4000, 0, rmRNE, 0x3da8, 1},
	{"fsqrt.h", 0x4000, 0, rmRTZ, 0x3da8, 1},
	{"fsqrt.h", 0x4000, 0, rmRDN, 0x3da8, 1},
	{"fsqrt.h", 0x4000, 0, rmRUP, 0x3da9, 1},
	{"fsqrt.h", 0x4000, 0, rmRMM, 0x3da8, 1},
	{"fsqrt.h", 0x3c00, 0, rmRNE, 0x3c00, 0},
	{"fsqrt.h", 0x3c00, 0, rmRTZ, 0x3c00, 0},
	{"fsqrt.h", 0x3c00, 0, rmRDN, 0x3c00, 0},
	{"fsqrt.h", 0x3c00, 0, rmRUP, 0x3c00, 0},
	{"fsqrt.h", 0x3c00, 0, rmRMM, 0x3c00, 0},
	{"fsqrt.h", 0x4080, 0, rmRNE, 0x3e00, 0},
	{"fsqrt.h", 0x4080, 0, rmRTZ, 0x3e00, 0},
	{"fsqrt.h", 0x4080, 0, rmRDN, 0x3e00, 0},
	{"fsqrt.h", 0x4080, 0, rmRUP, 0x3e00, 0},
	{"fsqrt.h", 0x4080, 0, rmRMM, 0x3e00, 0},
	{"fsqrt.h", 0x3980, 0, rmRNE, 0x3aa2, 1},
	{"fsqrt.h", 0x3980, 0, rmRTZ, 0x3aa2, 1},
	{"fsqrt.h", 0x3980, 0, rmRDN, 0x3aa2, 1},
	{"fsqrt.h", 0x3980, 0, rmRUP, 0x3aa3, 1},
	{"fsqrt.h", 0x3980, 0, rmRMM, 0x3aa2, 1},
	{"fsqrt.h", 0x0001, 0, rmRNE, 0x0c00, 0},
	{"fsqrt.h", 0x0001, 0, rmRTZ, 0x0c00, 0},
	{"fsqrt.h", 0x0001, 0, rmRDN, 0x0c00, 0},
	{"fsqrt.h", 0x0001, 0, rmRUP, 0x0c00, 0},
	{"fsqrt.h", 0x0001, 0, rmRMM, 0x0c00, 0},
	{"fsqrt.h", 0x0000, 0, rmRNE, 0x0000, 0},
	{"fsqrt.h", 0x0000, 0, rmRTZ, 0x0000, 0},
	{"fsqrt.h", 0x0000, 0, rmRDN, 0x0000, 0},
	{"fsqrt.h", 0x0000, 0, rmRUP, 0x0000, 0},
	{"fsqrt.h", 0x0000, 0, rmRMM, 0x0000, 0},
	{"fsqrt.h", 0x8000, 0, rmRNE, 0x8000, 0},
	{"fsqrt.h", 0x8000, 0, rmRTZ, 0x8000, 0},
	{"fsqrt.h", 0x8000, 0, rmRDN, 0x8000, 0},
	{"fsqrt.h", 0x8000, 0, rmRUP, 0x8000, 0},
	{"fsqrt.h", 0x8000, 0, rmRMM, 0x8000, 0},
	{"fsqrt.h", 0x0004, 0, rmRNE, 0x1000, 0},
	{"fsqrt.h", 0x0004, 0, rmRTZ, 0x1000, 0},
	{"fsqrt.h", 0x0004, 0, rmRDN, 0x1000, 0},
	{"fsqrt.h", 0x0004, 0, rmRUP, 0x1000, 0},
	{"fsqrt.h", 0x0004, 0, rmRMM, 0x1000, 0},
	{"fsqrt.h", 0x7bff, 0, rmRNE, 0x5bff, 1},
	{"fsqrt.h", 0x7bff, 0, rmRTZ, 0x5bff, 1},
	{"fsqrt.h", 0x7bff, 0, rmRDN, 0x5bff, 1},
	{"fsqrt.h", 0x7bff, 0, rmRUP, 0x5c00, 1},
	{"fsqrt.h", 0x7bff, 0, rmRMM, 0x5bff, 1},
	{"fsqrt.h", 0x7c00, 0, rmRNE, 0x7c00, 0},
	{"fsqrt.h", 0x7c00, 0, rmRTZ, 0x7c00, 0},
	{"fsqrt.h", 0x7c00, 0, rmRDN, 0x7c00, 0},
	{"fsqrt.h", 0x7c00, 0, rmRUP, 0x7c00, 0},
	{"fsqrt.h", 0x7c00, 0, rmRMM, 0x7c00, 0},
	{"fsqrt.h", 0xfc00, 0, rmRNE, 0x7e00, 16},
	{"fsqrt.h", 0xfc00, 0, rmRTZ, 0x7e00, 16},
	{"fsqrt.h", 0xfc00, 0, rmRDN, 0x7e00, 16},
	{"fsqrt.h", 0xfc00, 0, rmRUP, 0x7e00, 16},
	{"fsqrt.h", 0xfc00, 0, rmRMM, 0x7e00, 16},
	{"fsqrt.h", 0x3c01, 0, rmRNE, 0x3c00, 1},
	{"fsqrt.h", 0x3c01, 0, rmRTZ, 0x3c00, 1},
	{"fsqrt.h", 0x3c01, 0, rmRDN, 0x3c00, 1},
	{"fsqrt.h", 0x3c01, 0, rmRUP, 0x3c01, 1},
	{"fsqrt.h", 0x3c01, 0, rmRMM, 0x3c00, 1},
}

func TestZfhArith(t *testing.T) {
	bus := &testBus{}
	for _, c := range zfhBinCases {
		st := NewState(0x1000)
		st.F[11] = zfhBox(c.a)
		st.F[12] = zfhBox(c.b)
		zfhExec(t, st, bus, zfhBinWord(c.name, c.rm))
		if got := zfhF(t, st, 10); got != c.want {
			t.Errorf("%s(%#04x,%#04x,rm=%d) = %#04x, want %#04x",
				c.name, c.a, c.b, c.rm, got, c.want)
		}
		if got := uint8(st.CSR[CsrFflags]); got != c.flags {
			t.Errorf("%s(%#04x,%#04x,rm=%d) fflags = %d, want %d",
				c.name, c.a, c.b, c.rm, got, c.flags)
		}
		if st.CSR[CsrMstatus]&MstatusFS != MstatusFS {
			t.Errorf("%s: mstatus.FS not dirty", c.name)
		}
	}
}

type zfhFmaCase struct {
	kind  string
	a, b  uint16
	c     uint16
	rm    uint8
	want  uint16
	flags uint8
}

var zfhFmaCases = []zfhFmaCase{
	{"madd", 0x3c00, 0x3c00, 0x3c00, rmRNE, 0x4000, 0},
	{"madd", 0x3c00, 0x3c00, 0x3c00, rmRTZ, 0x4000, 0},
	{"madd", 0x3c00, 0x3c00, 0x3c00, rmRDN, 0x4000, 0},
	{"madd", 0x3c00, 0x3c00, 0x3c00, rmRUP, 0x4000, 0},
	{"madd", 0x3c00, 0x3c00, 0x3c00, rmRMM, 0x4000, 0},
	{"madd", 0x3c01, 0x3bff, 0xbc00, rmRNE, 0x0ffe, 0},
	{"madd", 0x3c01, 0x3bff, 0xbc00, rmRTZ, 0x0ffe, 0},
	{"madd", 0x3c01, 0x3bff, 0xbc00, rmRDN, 0x0ffe, 0},
	{"madd", 0x3c01, 0x3bff, 0xbc00, rmRUP, 0x0ffe, 0},
	{"madd", 0x3c01, 0x3bff, 0xbc00, rmRMM, 0x0ffe, 0},
	{"msub", 0x3c01, 0x3bff, 0x3c00, rmRNE, 0x0ffe, 0},
	{"msub", 0x3c01, 0x3bff, 0x3c00, rmRTZ, 0x0ffe, 0},
	{"msub", 0x3c01, 0x3bff, 0x3c00, rmRDN, 0x0ffe, 0},
	{"msub", 0x3c01, 0x3bff, 0x3c00, rmRUP, 0x0ffe, 0},
	{"msub", 0x3c01, 0x3bff, 0x3c00, rmRMM, 0x0ffe, 0},
	{"madd", 0x3c00, 0x3c00, 0x0001, rmRNE, 0x3c00, 1},
	{"madd", 0x3c00, 0x3c00, 0x0001, rmRTZ, 0x3c00, 1},
	{"madd", 0x3c00, 0x3c00, 0x0001, rmRDN, 0x3c00, 1},
	{"madd", 0x3c00, 0x3c00, 0x0001, rmRUP, 0x3c01, 1},
	{"madd", 0x3c00, 0x3c00, 0x0001, rmRMM, 0x3c00, 1},
	{"madd", 0x7bff, 0x3c00, 0x7bff, rmRNE, 0x7c00, 5},
	{"madd", 0x7bff, 0x3c00, 0x7bff, rmRTZ, 0x7c00, 5},
	{"madd", 0x7bff, 0x3c00, 0x7bff, rmRDN, 0x7c00, 5},
	{"madd", 0x7bff, 0x3c00, 0x7bff, rmRUP, 0x7c00, 5},
	{"madd", 0x7bff, 0x3c00, 0x7bff, rmRMM, 0x7c00, 5},
	{"madd", 0x7c00, 0x0000, 0x7e01, rmRNE, 0x7e00, 16},
	{"madd", 0x7c00, 0x0000, 0x7e01, rmRTZ, 0x7e00, 16},
	{"madd", 0x7c00, 0x0000, 0x7e01, rmRDN, 0x7e00, 16},
	{"madd", 0x7c00, 0x0000, 0x7e01, rmRUP, 0x7e00, 16},
	{"madd", 0x7c00, 0x0000, 0x7e01, rmRMM, 0x7e00, 16},
	{"nmsub", 0x3c00, 0x3c00, 0x3c00, rmRNE, 0x0000, 0},
	{"nmsub", 0x3c00, 0x3c00, 0x3c00, rmRTZ, 0x0000, 0},
	{"nmsub", 0x3c00, 0x3c00, 0x3c00, rmRDN, 0x8000, 0},
	{"nmsub", 0x3c00, 0x3c00, 0x3c00, rmRUP, 0x0000, 0},
	{"nmsub", 0x3c00, 0x3c00, 0x3c00, rmRMM, 0x0000, 0},
	{"nmadd", 0x3c00, 0x3c00, 0x3c00, rmRNE, 0xc000, 0},
	{"nmadd", 0x3c00, 0x3c00, 0x3c00, rmRTZ, 0xc000, 0},
	{"nmadd", 0x3c00, 0x3c00, 0x3c00, rmRDN, 0xc000, 0},
	{"nmadd", 0x3c00, 0x3c00, 0x3c00, rmRUP, 0xc000, 0},
	{"nmadd", 0x3c00, 0x3c00, 0x3c00, rmRMM, 0xc000, 0},
	{"msub", 0x3c00, 0x3c00, 0x3c00, rmRNE, 0x0000, 0},
	{"msub", 0x3c00, 0x3c00, 0x3c00, rmRTZ, 0x0000, 0},
	{"msub", 0x3c00, 0x3c00, 0x3c00, rmRDN, 0x8000, 0},
	{"msub", 0x3c00, 0x3c00, 0x3c00, rmRUP, 0x0000, 0},
	{"msub", 0x3c00, 0x3c00, 0x3c00, rmRMM, 0x0000, 0},
	{"madd", 0x0001, 0x0001, 0x0001, rmRNE, 0x0001, 3},
	{"madd", 0x0001, 0x0001, 0x0001, rmRTZ, 0x0001, 3},
	{"madd", 0x0001, 0x0001, 0x0001, rmRDN, 0x0001, 3},
	{"madd", 0x0001, 0x0001, 0x0001, rmRUP, 0x0002, 3},
	{"madd", 0x0001, 0x0001, 0x0001, rmRMM, 0x0001, 3},
	{"madd", 0x7c01, 0x3c00, 0x3c00, rmRNE, 0x7e00, 16},
	{"madd", 0x7c01, 0x3c00, 0x3c00, rmRTZ, 0x7e00, 16},
	{"madd", 0x7c01, 0x3c00, 0x3c00, rmRDN, 0x7e00, 16},
	{"madd", 0x7c01, 0x3c00, 0x3c00, rmRUP, 0x7e00, 16},
	{"madd", 0x7c01, 0x3c00, 0x3c00, rmRMM, 0x7e00, 16},
}

func TestZfhFma(t *testing.T) {
	bus := &testBus{}
	for _, c := range zfhFmaCases {
		st := NewState(0x1000)
		st.F[11], st.F[12], st.F[13] = zfhBox(c.a), zfhBox(c.b), zfhBox(c.c)
		zfhExec(t, st, bus, encFMA(zfhFmaOp[c.kind], 10, c.rm, 11, 12, 13))
		if got := zfhF(t, st, 10); got != c.want {
			t.Errorf("%s.h(%#04x,%#04x,%#04x,rm=%d) = %#04x, want %#04x",
				c.kind, c.a, c.b, c.c, c.rm, got, c.want)
		}
		if got := uint8(st.CSR[CsrFflags]); got != c.flags {
			t.Errorf("%s.h(%#04x,%#04x,%#04x,rm=%d) fflags = %d, want %d",
				c.kind, c.a, c.b, c.c, c.rm, got, c.flags)
		}
	}
}

// ---------------------------------------------------------------------------
// Conversions
// ---------------------------------------------------------------------------

type zfhToIntCase struct {
	name  string
	a     uint16
	rm    uint8
	want  uint64
	flags uint8
}

var zfhToIntCases = []zfhToIntCase{
	{"fcvt.w.h", 0x3e00, rmRNE, 0x2, 1},
	{"fcvt.w.h", 0x3e00, rmRTZ, 0x1, 1},
	{"fcvt.w.h", 0x3e00, rmRDN, 0x1, 1},
	{"fcvt.w.h", 0x3e00, rmRUP, 0x2, 1},
	{"fcvt.w.h", 0x3e00, rmRMM, 0x2, 1},
	{"fcvt.w.h", 0x3c00, rmRNE, 0x1, 0},
	{"fcvt.w.h", 0x3c00, rmRTZ, 0x1, 0},
	{"fcvt.w.h", 0x3c00, rmRDN, 0x1, 0},
	{"fcvt.w.h", 0x3c00, rmRUP, 0x1, 0},
	{"fcvt.w.h", 0x3c00, rmRMM, 0x1, 0},
	{"fcvt.w.h", 0x4200, rmRNE, 0x3, 0},
	{"fcvt.w.h", 0x4200, rmRTZ, 0x3, 0},
	{"fcvt.w.h", 0x4200, rmRDN, 0x3, 0},
	{"fcvt.w.h", 0x4200, rmRUP, 0x3, 0},
	{"fcvt.w.h", 0x4200, rmRMM, 0x3, 0},
	{"fcvt.w.h", 0x4100, rmRNE, 0x2, 1},
	{"fcvt.w.h", 0x4100, rmRTZ, 0x2, 1},
	{"fcvt.w.h", 0x4100, rmRDN, 0x2, 1},
	{"fcvt.w.h", 0x4100, rmRUP, 0x3, 1},
	{"fcvt.w.h", 0x4100, rmRMM, 0x3, 1},
	{"fcvt.w.h", 0xbac0, rmRNE, 0xffffffffffffffff, 1},
	{"fcvt.w.h", 0xbac0, rmRTZ, 0x0, 1},
	{"fcvt.w.h", 0xbac0, rmRDN, 0xffffffffffffffff, 1},
	{"fcvt.w.h", 0xbac0, rmRUP, 0x0, 1},
	{"fcvt.w.h", 0xbac0, rmRMM, 0xffffffffffffffff, 1},
	{"fcvt.w.h", 0x7c00, rmRNE, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7c00, rmRTZ, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7c00, rmRDN, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7c00, rmRUP, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7c00, rmRMM, 0x7fffffff, 16},
	{"fcvt.w.h", 0xfc00, rmRNE, 0xffffffff80000000, 16},
	{"fcvt.w.h", 0xfc00, rmRTZ, 0xffffffff80000000, 16},
	{"fcvt.w.h", 0xfc00, rmRDN, 0xffffffff80000000, 16},
	{"fcvt.w.h", 0xfc00, rmRUP, 0xffffffff80000000, 16},
	{"fcvt.w.h", 0xfc00, rmRMM, 0xffffffff80000000, 16},
	{"fcvt.w.h", 0x7e00, rmRNE, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7e00, rmRTZ, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7e00, rmRDN, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7e00, rmRUP, 0x7fffffff, 16},
	{"fcvt.w.h", 0x7e00, rmRMM, 0x7fffffff, 16},
	{"fcvt.w.h", 0xbc00, rmRNE, 0xffffffffffffffff, 0},
	{"fcvt.w.h", 0xbc00, rmRTZ, 0xffffffffffffffff, 0},
	{"fcvt.w.h", 0xbc00, rmRDN, 0xffffffffffffffff, 0},
	{"fcvt.w.h", 0xbc00, rmRUP, 0xffffffffffffffff, 0},
	{"fcvt.w.h", 0xbc00, rmRMM, 0xffffffffffffffff, 0},
	{"fcvt.w.h", 0x7bff, rmRNE, 0xffe0, 0},
	{"fcvt.w.h", 0x7bff, rmRTZ, 0xffe0, 0},
	{"fcvt.w.h", 0x7bff, rmRDN, 0xffe0, 0},
	{"fcvt.w.h", 0x7bff, rmRUP, 0xffe0, 0},
	{"fcvt.w.h", 0x7bff, rmRMM, 0xffe0, 0},
	{"fcvt.w.h", 0x0001, rmRNE, 0x0, 1},
	{"fcvt.w.h", 0x0001, rmRTZ, 0x0, 1},
	{"fcvt.w.h", 0x0001, rmRDN, 0x0, 1},
	{"fcvt.w.h", 0x0001, rmRUP, 0x1, 1},
	{"fcvt.w.h", 0x0001, rmRMM, 0x0, 1},
	{"fcvt.w.h", 0x8000, rmRNE, 0x0, 0},
	{"fcvt.w.h", 0x8000, rmRTZ, 0x0, 0},
	{"fcvt.w.h", 0x8000, rmRDN, 0x0, 0},
	{"fcvt.w.h", 0x8000, rmRUP, 0x0, 0},
	{"fcvt.w.h", 0x8000, rmRMM, 0x0, 0},
	{"fcvt.wu.h", 0x3e00, rmRNE, 0x2, 1},
	{"fcvt.wu.h", 0x3e00, rmRTZ, 0x1, 1},
	{"fcvt.wu.h", 0x3e00, rmRDN, 0x1, 1},
	{"fcvt.wu.h", 0x3e00, rmRUP, 0x2, 1},
	{"fcvt.wu.h", 0x3e00, rmRMM, 0x2, 1},
	{"fcvt.wu.h", 0x3c00, rmRNE, 0x1, 0},
	{"fcvt.wu.h", 0x3c00, rmRTZ, 0x1, 0},
	{"fcvt.wu.h", 0x3c00, rmRDN, 0x1, 0},
	{"fcvt.wu.h", 0x3c00, rmRUP, 0x1, 0},
	{"fcvt.wu.h", 0x3c00, rmRMM, 0x1, 0},
	{"fcvt.wu.h", 0x4200, rmRNE, 0x3, 0},
	{"fcvt.wu.h", 0x4200, rmRTZ, 0x3, 0},
	{"fcvt.wu.h", 0x4200, rmRDN, 0x3, 0},
	{"fcvt.wu.h", 0x4200, rmRUP, 0x3, 0},
	{"fcvt.wu.h", 0x4200, rmRMM, 0x3, 0},
	{"fcvt.wu.h", 0x4100, rmRNE, 0x2, 1},
	{"fcvt.wu.h", 0x4100, rmRTZ, 0x2, 1},
	{"fcvt.wu.h", 0x4100, rmRDN, 0x2, 1},
	{"fcvt.wu.h", 0x4100, rmRUP, 0x3, 1},
	{"fcvt.wu.h", 0x4100, rmRMM, 0x3, 1},
	{"fcvt.wu.h", 0xbac0, rmRNE, 0x0, 16},
	{"fcvt.wu.h", 0xbac0, rmRTZ, 0x0, 1},
	{"fcvt.wu.h", 0xbac0, rmRDN, 0x0, 16},
	{"fcvt.wu.h", 0xbac0, rmRUP, 0x0, 1},
	{"fcvt.wu.h", 0xbac0, rmRMM, 0x0, 16},
	{"fcvt.wu.h", 0x7c00, rmRNE, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7c00, rmRTZ, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7c00, rmRDN, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7c00, rmRUP, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7c00, rmRMM, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0xfc00, rmRNE, 0x0, 16},
	{"fcvt.wu.h", 0xfc00, rmRTZ, 0x0, 16},
	{"fcvt.wu.h", 0xfc00, rmRDN, 0x0, 16},
	{"fcvt.wu.h", 0xfc00, rmRUP, 0x0, 16},
	{"fcvt.wu.h", 0xfc00, rmRMM, 0x0, 16},
	{"fcvt.wu.h", 0x7e00, rmRNE, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7e00, rmRTZ, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7e00, rmRDN, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7e00, rmRUP, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0x7e00, rmRMM, 0xffffffffffffffff, 16},
	{"fcvt.wu.h", 0xbc00, rmRNE, 0x0, 16},
	{"fcvt.wu.h", 0xbc00, rmRTZ, 0x0, 16},
	{"fcvt.wu.h", 0xbc00, rmRDN, 0x0, 16},
	{"fcvt.wu.h", 0xbc00, rmRUP, 0x0, 16},
	{"fcvt.wu.h", 0xbc00, rmRMM, 0x0, 16},
	{"fcvt.wu.h", 0x7bff, rmRNE, 0xffe0, 0},
	{"fcvt.wu.h", 0x7bff, rmRTZ, 0xffe0, 0},
	{"fcvt.wu.h", 0x7bff, rmRDN, 0xffe0, 0},
	{"fcvt.wu.h", 0x7bff, rmRUP, 0xffe0, 0},
	{"fcvt.wu.h", 0x7bff, rmRMM, 0xffe0, 0},
	{"fcvt.wu.h", 0x0001, rmRNE, 0x0, 1},
	{"fcvt.wu.h", 0x0001, rmRTZ, 0x0, 1},
	{"fcvt.wu.h", 0x0001, rmRDN, 0x0, 1},
	{"fcvt.wu.h", 0x0001, rmRUP, 0x1, 1},
	{"fcvt.wu.h", 0x0001, rmRMM, 0x0, 1},
	{"fcvt.wu.h", 0x8000, rmRNE, 0x0, 0},
	{"fcvt.wu.h", 0x8000, rmRTZ, 0x0, 0},
	{"fcvt.wu.h", 0x8000, rmRDN, 0x0, 0},
	{"fcvt.wu.h", 0x8000, rmRUP, 0x0, 0},
	{"fcvt.wu.h", 0x8000, rmRMM, 0x0, 0},
	{"fcvt.l.h", 0x3e00, rmRNE, 0x2, 1},
	{"fcvt.l.h", 0x3e00, rmRTZ, 0x1, 1},
	{"fcvt.l.h", 0x3e00, rmRDN, 0x1, 1},
	{"fcvt.l.h", 0x3e00, rmRUP, 0x2, 1},
	{"fcvt.l.h", 0x3e00, rmRMM, 0x2, 1},
	{"fcvt.l.h", 0x3c00, rmRNE, 0x1, 0},
	{"fcvt.l.h", 0x3c00, rmRTZ, 0x1, 0},
	{"fcvt.l.h", 0x3c00, rmRDN, 0x1, 0},
	{"fcvt.l.h", 0x3c00, rmRUP, 0x1, 0},
	{"fcvt.l.h", 0x3c00, rmRMM, 0x1, 0},
	{"fcvt.l.h", 0x4200, rmRNE, 0x3, 0},
	{"fcvt.l.h", 0x4200, rmRTZ, 0x3, 0},
	{"fcvt.l.h", 0x4200, rmRDN, 0x3, 0},
	{"fcvt.l.h", 0x4200, rmRUP, 0x3, 0},
	{"fcvt.l.h", 0x4200, rmRMM, 0x3, 0},
	{"fcvt.l.h", 0x4100, rmRNE, 0x2, 1},
	{"fcvt.l.h", 0x4100, rmRTZ, 0x2, 1},
	{"fcvt.l.h", 0x4100, rmRDN, 0x2, 1},
	{"fcvt.l.h", 0x4100, rmRUP, 0x3, 1},
	{"fcvt.l.h", 0x4100, rmRMM, 0x3, 1},
	{"fcvt.l.h", 0xbac0, rmRNE, 0xffffffffffffffff, 1},
	{"fcvt.l.h", 0xbac0, rmRTZ, 0x0, 1},
	{"fcvt.l.h", 0xbac0, rmRDN, 0xffffffffffffffff, 1},
	{"fcvt.l.h", 0xbac0, rmRUP, 0x0, 1},
	{"fcvt.l.h", 0xbac0, rmRMM, 0xffffffffffffffff, 1},
	{"fcvt.l.h", 0x7c00, rmRNE, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7c00, rmRTZ, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7c00, rmRDN, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7c00, rmRUP, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7c00, rmRMM, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0xfc00, rmRNE, 0x8000000000000000, 16},
	{"fcvt.l.h", 0xfc00, rmRTZ, 0x8000000000000000, 16},
	{"fcvt.l.h", 0xfc00, rmRDN, 0x8000000000000000, 16},
	{"fcvt.l.h", 0xfc00, rmRUP, 0x8000000000000000, 16},
	{"fcvt.l.h", 0xfc00, rmRMM, 0x8000000000000000, 16},
	{"fcvt.l.h", 0x7e00, rmRNE, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7e00, rmRTZ, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7e00, rmRDN, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7e00, rmRUP, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0x7e00, rmRMM, 0x7fffffffffffffff, 16},
	{"fcvt.l.h", 0xbc00, rmRNE, 0xffffffffffffffff, 0},
	{"fcvt.l.h", 0xbc00, rmRTZ, 0xffffffffffffffff, 0},
	{"fcvt.l.h", 0xbc00, rmRDN, 0xffffffffffffffff, 0},
	{"fcvt.l.h", 0xbc00, rmRUP, 0xffffffffffffffff, 0},
	{"fcvt.l.h", 0xbc00, rmRMM, 0xffffffffffffffff, 0},
	{"fcvt.l.h", 0x7bff, rmRNE, 0xffe0, 0},
	{"fcvt.l.h", 0x7bff, rmRTZ, 0xffe0, 0},
	{"fcvt.l.h", 0x7bff, rmRDN, 0xffe0, 0},
	{"fcvt.l.h", 0x7bff, rmRUP, 0xffe0, 0},
	{"fcvt.l.h", 0x7bff, rmRMM, 0xffe0, 0},
	{"fcvt.l.h", 0x0001, rmRNE, 0x0, 1},
	{"fcvt.l.h", 0x0001, rmRTZ, 0x0, 1},
	{"fcvt.l.h", 0x0001, rmRDN, 0x0, 1},
	{"fcvt.l.h", 0x0001, rmRUP, 0x1, 1},
	{"fcvt.l.h", 0x0001, rmRMM, 0x0, 1},
	{"fcvt.l.h", 0x8000, rmRNE, 0x0, 0},
	{"fcvt.l.h", 0x8000, rmRTZ, 0x0, 0},
	{"fcvt.l.h", 0x8000, rmRDN, 0x0, 0},
	{"fcvt.l.h", 0x8000, rmRUP, 0x0, 0},
	{"fcvt.l.h", 0x8000, rmRMM, 0x0, 0},
	{"fcvt.lu.h", 0x3e00, rmRNE, 0x2, 1},
	{"fcvt.lu.h", 0x3e00, rmRTZ, 0x1, 1},
	{"fcvt.lu.h", 0x3e00, rmRDN, 0x1, 1},
	{"fcvt.lu.h", 0x3e00, rmRUP, 0x2, 1},
	{"fcvt.lu.h", 0x3e00, rmRMM, 0x2, 1},
	{"fcvt.lu.h", 0x3c00, rmRNE, 0x1, 0},
	{"fcvt.lu.h", 0x3c00, rmRTZ, 0x1, 0},
	{"fcvt.lu.h", 0x3c00, rmRDN, 0x1, 0},
	{"fcvt.lu.h", 0x3c00, rmRUP, 0x1, 0},
	{"fcvt.lu.h", 0x3c00, rmRMM, 0x1, 0},
	{"fcvt.lu.h", 0x4200, rmRNE, 0x3, 0},
	{"fcvt.lu.h", 0x4200, rmRTZ, 0x3, 0},
	{"fcvt.lu.h", 0x4200, rmRDN, 0x3, 0},
	{"fcvt.lu.h", 0x4200, rmRUP, 0x3, 0},
	{"fcvt.lu.h", 0x4200, rmRMM, 0x3, 0},
	{"fcvt.lu.h", 0x4100, rmRNE, 0x2, 1},
	{"fcvt.lu.h", 0x4100, rmRTZ, 0x2, 1},
	{"fcvt.lu.h", 0x4100, rmRDN, 0x2, 1},
	{"fcvt.lu.h", 0x4100, rmRUP, 0x3, 1},
	{"fcvt.lu.h", 0x4100, rmRMM, 0x3, 1},
	{"fcvt.lu.h", 0xbac0, rmRNE, 0x0, 16},
	{"fcvt.lu.h", 0xbac0, rmRTZ, 0x0, 1},
	{"fcvt.lu.h", 0xbac0, rmRDN, 0x0, 16},
	{"fcvt.lu.h", 0xbac0, rmRUP, 0x0, 1},
	{"fcvt.lu.h", 0xbac0, rmRMM, 0x0, 16},
	{"fcvt.lu.h", 0x7c00, rmRNE, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7c00, rmRTZ, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7c00, rmRDN, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7c00, rmRUP, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7c00, rmRMM, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0xfc00, rmRNE, 0x0, 16},
	{"fcvt.lu.h", 0xfc00, rmRTZ, 0x0, 16},
	{"fcvt.lu.h", 0xfc00, rmRDN, 0x0, 16},
	{"fcvt.lu.h", 0xfc00, rmRUP, 0x0, 16},
	{"fcvt.lu.h", 0xfc00, rmRMM, 0x0, 16},
	{"fcvt.lu.h", 0x7e00, rmRNE, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7e00, rmRTZ, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7e00, rmRDN, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7e00, rmRUP, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0x7e00, rmRMM, 0xffffffffffffffff, 16},
	{"fcvt.lu.h", 0xbc00, rmRNE, 0x0, 16},
	{"fcvt.lu.h", 0xbc00, rmRTZ, 0x0, 16},
	{"fcvt.lu.h", 0xbc00, rmRDN, 0x0, 16},
	{"fcvt.lu.h", 0xbc00, rmRUP, 0x0, 16},
	{"fcvt.lu.h", 0xbc00, rmRMM, 0x0, 16},
	{"fcvt.lu.h", 0x7bff, rmRNE, 0xffe0, 0},
	{"fcvt.lu.h", 0x7bff, rmRTZ, 0xffe0, 0},
	{"fcvt.lu.h", 0x7bff, rmRDN, 0xffe0, 0},
	{"fcvt.lu.h", 0x7bff, rmRUP, 0xffe0, 0},
	{"fcvt.lu.h", 0x7bff, rmRMM, 0xffe0, 0},
	{"fcvt.lu.h", 0x0001, rmRNE, 0x0, 1},
	{"fcvt.lu.h", 0x0001, rmRTZ, 0x0, 1},
	{"fcvt.lu.h", 0x0001, rmRDN, 0x0, 1},
	{"fcvt.lu.h", 0x0001, rmRUP, 0x1, 1},
	{"fcvt.lu.h", 0x0001, rmRMM, 0x0, 1},
	{"fcvt.lu.h", 0x8000, rmRNE, 0x0, 0},
	{"fcvt.lu.h", 0x8000, rmRTZ, 0x0, 0},
	{"fcvt.lu.h", 0x8000, rmRDN, 0x0, 0},
	{"fcvt.lu.h", 0x8000, rmRUP, 0x0, 0},
	{"fcvt.lu.h", 0x8000, rmRMM, 0x0, 0},
}

func TestZfhCvtToInt(t *testing.T) {
	bus := &testBus{}
	for _, c := range zfhToIntCases {
		st := NewState(0x1000)
		st.F[11] = zfhBox(c.a)
		zfhExec(t, st, bus, zfhCvtWord(zfhCvtOp[c.name], c.rm))
		if got := st.X[10]; got != c.want {
			t.Errorf("%s(%#04x,rm=%d) = %#x, want %#x",
				c.name, c.a, c.rm, got, c.want)
		}
		if got := uint8(st.CSR[CsrFflags]); got != c.flags {
			t.Errorf("%s(%#04x,rm=%d) fflags = %d, want %d",
				c.name, c.a, c.rm, got, c.flags)
		}
	}
}

type zfhFromIntCase struct {
	name  string
	x     uint64
	rm    uint8
	want  uint16
	flags uint8
}

var zfhFromIntCases = []zfhFromIntCase{
	{"fcvt.h.w", 0x0, rmRNE, 0x0000, 0},
	{"fcvt.h.w", 0x0, rmRTZ, 0x0000, 0},
	{"fcvt.h.w", 0x0, rmRDN, 0x0000, 0},
	{"fcvt.h.w", 0x0, rmRUP, 0x0000, 0},
	{"fcvt.h.w", 0x0, rmRMM, 0x0000, 0},
	{"fcvt.h.w", 0x1, rmRNE, 0x3c00, 0},
	{"fcvt.h.w", 0x1, rmRTZ, 0x3c00, 0},
	{"fcvt.h.w", 0x1, rmRDN, 0x3c00, 0},
	{"fcvt.h.w", 0x1, rmRUP, 0x3c00, 0},
	{"fcvt.h.w", 0x1, rmRMM, 0x3c00, 0},
	{"fcvt.h.w", 0x801, rmRNE, 0x6800, 1},
	{"fcvt.h.w", 0x801, rmRTZ, 0x6800, 1},
	{"fcvt.h.w", 0x801, rmRDN, 0x6800, 1},
	{"fcvt.h.w", 0x801, rmRUP, 0x6801, 1},
	{"fcvt.h.w", 0x801, rmRMM, 0x6801, 1},
	{"fcvt.h.w", 0x802, rmRNE, 0x6801, 0},
	{"fcvt.h.w", 0x802, rmRTZ, 0x6801, 0},
	{"fcvt.h.w", 0x802, rmRDN, 0x6801, 0},
	{"fcvt.h.w", 0x802, rmRUP, 0x6801, 0},
	{"fcvt.h.w", 0x802, rmRMM, 0x6801, 0},
	{"fcvt.h.w", 0xffe0, rmRNE, 0x7bff, 0},
	{"fcvt.h.w", 0xffe0, rmRTZ, 0x7bff, 0},
	{"fcvt.h.w", 0xffe0, rmRDN, 0x7bff, 0},
	{"fcvt.h.w", 0xffe0, rmRUP, 0x7bff, 0},
	{"fcvt.h.w", 0xffe0, rmRMM, 0x7bff, 0},
	{"fcvt.h.w", 0xffff, rmRNE, 0x7c00, 5},
	{"fcvt.h.w", 0xffff, rmRTZ, 0x7bff, 1},
	{"fcvt.h.w", 0xffff, rmRDN, 0x7bff, 1},
	{"fcvt.h.w", 0xffff, rmRUP, 0x7c00, 5},
	{"fcvt.h.w", 0xffff, rmRMM, 0x7c00, 5},
	{"fcvt.h.w", 0xffffffff, rmRNE, 0xbc00, 0},
	{"fcvt.h.w", 0xffffffff, rmRTZ, 0xbc00, 0},
	{"fcvt.h.w", 0xffffffff, rmRDN, 0xbc00, 0},
	{"fcvt.h.w", 0xffffffff, rmRUP, 0xbc00, 0},
	{"fcvt.h.w", 0xffffffff, rmRMM, 0xbc00, 0},
	{"fcvt.h.w", 0xfffff7ff, rmRNE, 0xe800, 1},
	{"fcvt.h.w", 0xfffff7ff, rmRTZ, 0xe800, 1},
	{"fcvt.h.w", 0xfffff7ff, rmRDN, 0xe801, 1},
	{"fcvt.h.w", 0xfffff7ff, rmRUP, 0xe800, 1},
	{"fcvt.h.w", 0xfffff7ff, rmRMM, 0xe801, 1},
	{"fcvt.h.w", 0xffff0020, rmRNE, 0xfbff, 0},
	{"fcvt.h.w", 0xffff0020, rmRTZ, 0xfbff, 0},
	{"fcvt.h.w", 0xffff0020, rmRDN, 0xfbff, 0},
	{"fcvt.h.w", 0xffff0020, rmRUP, 0xfbff, 0},
	{"fcvt.h.w", 0xffff0020, rmRMM, 0xfbff, 0},
	{"fcvt.h.w", 0x7fff, rmRNE, 0x7800, 1},
	{"fcvt.h.w", 0x7fff, rmRTZ, 0x77ff, 1},
	{"fcvt.h.w", 0x7fff, rmRDN, 0x77ff, 1},
	{"fcvt.h.w", 0x7fff, rmRUP, 0x7800, 1},
	{"fcvt.h.w", 0x7fff, rmRMM, 0x7800, 1},
	{"fcvt.h.w", 0xffff8000, rmRNE, 0xf800, 0},
	{"fcvt.h.w", 0xffff8000, rmRTZ, 0xf800, 0},
	{"fcvt.h.w", 0xffff8000, rmRDN, 0xf800, 0},
	{"fcvt.h.w", 0xffff8000, rmRUP, 0xf800, 0},
	{"fcvt.h.w", 0xffff8000, rmRMM, 0xf800, 0},
	{"fcvt.h.w", 0x100000, rmRNE, 0x7c00, 5},
	{"fcvt.h.w", 0x100000, rmRTZ, 0x7c00, 5},
	{"fcvt.h.w", 0x100000, rmRDN, 0x7c00, 5},
	{"fcvt.h.w", 0x100000, rmRUP, 0x7c00, 5},
	{"fcvt.h.w", 0x100000, rmRMM, 0x7c00, 5},
	{"fcvt.h.wu", 0x0, rmRNE, 0x0000, 0},
	{"fcvt.h.wu", 0x0, rmRTZ, 0x0000, 0},
	{"fcvt.h.wu", 0x0, rmRDN, 0x0000, 0},
	{"fcvt.h.wu", 0x0, rmRUP, 0x0000, 0},
	{"fcvt.h.wu", 0x0, rmRMM, 0x0000, 0},
	{"fcvt.h.wu", 0x1, rmRNE, 0x3c00, 0},
	{"fcvt.h.wu", 0x1, rmRTZ, 0x3c00, 0},
	{"fcvt.h.wu", 0x1, rmRDN, 0x3c00, 0},
	{"fcvt.h.wu", 0x1, rmRUP, 0x3c00, 0},
	{"fcvt.h.wu", 0x1, rmRMM, 0x3c00, 0},
	{"fcvt.h.wu", 0x801, rmRNE, 0x6800, 1},
	{"fcvt.h.wu", 0x801, rmRTZ, 0x6800, 1},
	{"fcvt.h.wu", 0x801, rmRDN, 0x6800, 1},
	{"fcvt.h.wu", 0x801, rmRUP, 0x6801, 1},
	{"fcvt.h.wu", 0x801, rmRMM, 0x6801, 1},
	{"fcvt.h.wu", 0xffe0, rmRNE, 0x7bff, 0},
	{"fcvt.h.wu", 0xffe0, rmRTZ, 0x7bff, 0},
	{"fcvt.h.wu", 0xffe0, rmRDN, 0x7bff, 0},
	{"fcvt.h.wu", 0xffe0, rmRUP, 0x7bff, 0},
	{"fcvt.h.wu", 0xffe0, rmRMM, 0x7bff, 0},
	{"fcvt.h.wu", 0xffff, rmRNE, 0x7c00, 5},
	{"fcvt.h.wu", 0xffff, rmRTZ, 0x7bff, 1},
	{"fcvt.h.wu", 0xffff, rmRDN, 0x7bff, 1},
	{"fcvt.h.wu", 0xffff, rmRUP, 0x7c00, 5},
	{"fcvt.h.wu", 0xffff, rmRMM, 0x7c00, 5},
	{"fcvt.h.wu", 0xffffffff, rmRNE, 0x7c00, 5},
	{"fcvt.h.wu", 0xffffffff, rmRTZ, 0x7c00, 5},
	{"fcvt.h.wu", 0xffffffff, rmRDN, 0x7c00, 5},
	{"fcvt.h.wu", 0xffffffff, rmRUP, 0x7c00, 5},
	{"fcvt.h.wu", 0xffffffff, rmRMM, 0x7c00, 5},
	{"fcvt.h.l", 0x0, rmRNE, 0x0000, 0},
	{"fcvt.h.l", 0x0, rmRTZ, 0x0000, 0},
	{"fcvt.h.l", 0x0, rmRDN, 0x0000, 0},
	{"fcvt.h.l", 0x0, rmRUP, 0x0000, 0},
	{"fcvt.h.l", 0x0, rmRMM, 0x0000, 0},
	{"fcvt.h.l", 0x1, rmRNE, 0x3c00, 0},
	{"fcvt.h.l", 0x1, rmRTZ, 0x3c00, 0},
	{"fcvt.h.l", 0x1, rmRDN, 0x3c00, 0},
	{"fcvt.h.l", 0x1, rmRUP, 0x3c00, 0},
	{"fcvt.h.l", 0x1, rmRMM, 0x3c00, 0},
	{"fcvt.h.l", 0x801, rmRNE, 0x6800, 1},
	{"fcvt.h.l", 0x801, rmRTZ, 0x6800, 1},
	{"fcvt.h.l", 0x801, rmRDN, 0x6800, 1},
	{"fcvt.h.l", 0x801, rmRUP, 0x6801, 1},
	{"fcvt.h.l", 0x801, rmRMM, 0x6801, 1},
	{"fcvt.h.l", 0xffffffffffff8000, rmRNE, 0xf800, 0},
	{"fcvt.h.l", 0xffffffffffff8000, rmRTZ, 0xf800, 0},
	{"fcvt.h.l", 0xffffffffffff8000, rmRDN, 0xf800, 0},
	{"fcvt.h.l", 0xffffffffffff8000, rmRUP, 0xf800, 0},
	{"fcvt.h.l", 0xffffffffffff8000, rmRMM, 0xf800, 0},
	{"fcvt.h.l", 0x10000000000, rmRNE, 0x7c00, 5},
	{"fcvt.h.l", 0x10000000000, rmRTZ, 0x7c00, 5},
	{"fcvt.h.l", 0x10000000000, rmRDN, 0x7c00, 5},
	{"fcvt.h.l", 0x10000000000, rmRUP, 0x7c00, 5},
	{"fcvt.h.l", 0x10000000000, rmRMM, 0x7c00, 5},
	{"fcvt.h.l", 0xc000000000000000, rmRNE, 0xfc00, 5},
	{"fcvt.h.l", 0xc000000000000000, rmRTZ, 0xfc00, 5},
	{"fcvt.h.l", 0xc000000000000000, rmRDN, 0xfc00, 5},
	{"fcvt.h.l", 0xc000000000000000, rmRUP, 0xfc00, 5},
	{"fcvt.h.l", 0xc000000000000000, rmRMM, 0xfc00, 5},
	{"fcvt.h.lu", 0x0, rmRNE, 0x0000, 0},
	{"fcvt.h.lu", 0x0, rmRTZ, 0x0000, 0},
	{"fcvt.h.lu", 0x0, rmRDN, 0x0000, 0},
	{"fcvt.h.lu", 0x0, rmRUP, 0x0000, 0},
	{"fcvt.h.lu", 0x0, rmRMM, 0x0000, 0},
	{"fcvt.h.lu", 0x1, rmRNE, 0x3c00, 0},
	{"fcvt.h.lu", 0x1, rmRTZ, 0x3c00, 0},
	{"fcvt.h.lu", 0x1, rmRDN, 0x3c00, 0},
	{"fcvt.h.lu", 0x1, rmRUP, 0x3c00, 0},
	{"fcvt.h.lu", 0x1, rmRMM, 0x3c00, 0},
	{"fcvt.h.lu", 0xffe0, rmRNE, 0x7bff, 0},
	{"fcvt.h.lu", 0xffe0, rmRTZ, 0x7bff, 0},
	{"fcvt.h.lu", 0xffe0, rmRDN, 0x7bff, 0},
	{"fcvt.h.lu", 0xffe0, rmRUP, 0x7bff, 0},
	{"fcvt.h.lu", 0xffe0, rmRMM, 0x7bff, 0},
	{"fcvt.h.lu", 0x8000000000000001, rmRNE, 0x7c00, 5},
	{"fcvt.h.lu", 0x8000000000000001, rmRTZ, 0x7c00, 5},
	{"fcvt.h.lu", 0x8000000000000001, rmRDN, 0x7c00, 5},
	{"fcvt.h.lu", 0x8000000000000001, rmRUP, 0x7c00, 5},
	{"fcvt.h.lu", 0x8000000000000001, rmRMM, 0x7c00, 5},
}

func TestZfhCvtFromInt(t *testing.T) {
	bus := &testBus{}
	for _, c := range zfhFromIntCases {
		st := NewState(0x1000)
		st.X[11] = c.x
		zfhExec(t, st, bus, zfhCvtWord(zfhCvtOp[c.name], c.rm))
		if got := zfhF(t, st, 10); got != c.want {
			t.Errorf("%s(%#x,rm=%d) = %#04x, want %#04x",
				c.name, c.x, c.rm, got, c.want)
		}
		if got := uint8(st.CSR[CsrFflags]); got != c.flags {
			t.Errorf("%s(%#x,rm=%d) fflags = %d, want %d",
				c.name, c.x, c.rm, got, c.flags)
		}
	}
}

func TestZfhCvtSingleDouble(t *testing.T) {
	bus := &testBus{}
	// fcvt.s.h widens exactly; fcvt.d.h widens exactly.
	for _, c := range []struct {
		a    uint16
		f32  uint64
		f64  uint64
		op   uint8
		word uint32
	}{
		{0x3c00, 0xffff_ffff_3f80_0000, 0x3ff0_0000_0000_0000, FpCvtSH,
			encFP(0x08, 10, 7, 11, 2, 0)},
		{0xc000, 0xffff_ffff_c000_0000, 0xc000_0000_0000_0000, FpCvtSH,
			encFP(0x08, 10, 7, 11, 2, 0)},
		{0x0001, 0xffff_ffff_3380_0000, 0x3e70_0000_0000_0000, FpCvtSH,
			encFP(0x08, 10, 7, 11, 2, 0)},
		{0x7bff, 0xffff_ffff_477f_e000, 0x40ef_fc00_0000_0000, FpCvtSH,
			encFP(0x08, 10, 7, 11, 2, 0)},
		{0x7c00, 0xffff_ffff_7f80_0000, 0x7ff0_0000_0000_0000, FpCvtSH,
			encFP(0x08, 10, 7, 11, 2, 0)},
		{0x0000, 0xffff_ffff_0000_0000, 0x0000_0000_0000_0000, FpCvtSH,
			encFP(0x08, 10, 7, 11, 2, 0)},
	} {
		st := NewState(0x1000)
		st.F[11] = zfhBox(c.a)
		zfhExec(t, st, bus, c.word)
		if st.F[10] != c.f32 {
			t.Errorf("fcvt.s.h(%#04x) = %#x, want %#x", c.a, st.F[10], c.f32)
		}
		if st.CSR[CsrFflags] != 0 {
			t.Errorf("fcvt.s.h(%#04x) raised %d", c.a, st.CSR[CsrFflags])
		}
		st = NewState(0x1000)
		st.F[11] = zfhBox(c.a)
		zfhExec(t, st, bus, encFP(0x08, 10, 7, 11, 2, 1))
		if st.F[10] != c.f64 {
			t.Errorf("fcvt.d.h(%#04x) = %#x, want %#x", c.a, st.F[10], c.f64)
		}
	}
	// NaN widening canonicalises and raises NV only for signaling NaNs.
	st := NewState(0x1000)
	st.F[11] = zfhBox(0x7c01)
	zfhExec(t, st, bus, encFP(0x08, 10, 7, 11, 2, 0))
	if st.F[10] != 0xffff_ffff_7fc0_0000 || st.CSR[CsrFflags] != uint64(ffNV) {
		t.Errorf("fcvt.s.h(sNaN) = %#x flags=%d", st.F[10], st.CSR[CsrFflags])
	}
	st = NewState(0x1000)
	st.F[11] = zfhBox(0x7e01)
	zfhExec(t, st, bus, encFP(0x08, 10, 7, 11, 2, 1))
	if st.F[10] != 0x7ff8_0000_0000_0000 || st.CSR[CsrFflags] != 0 {
		t.Errorf("fcvt.d.h(qNaN) = %#x flags=%d", st.F[10], st.CSR[CsrFflags])
	}

	// fcvt.h.s / fcvt.h.d narrow with a single rounding.
	for _, c := range []struct {
		name  string
		src   uint64
		op    uint8
		rm    uint8
		want  uint16
		flags uint8
	}{
		{"fcvt.h.s 1.0", 0xffff_ffff_3f80_0000, FpCvtHS, 7, 0x3c00, 0},
		{"fcvt.h.s 0.1", 0xffff_ffff_3dcc_cccd, FpCvtHS, 7, 0x2e66, ffNX},
		{"fcvt.h.s 0.1 rt z", 0xffff_ffff_3dcc_cccd, FpCvtHS, 1, 0x2e66, ffNX},
		{"fcvt.h.s unboxed", 0x0000_0000_3f80_0000, FpCvtHS, 7, 0x7e00, 0},
		{"fcvt.h.d 1.0", 0x3ff0_0000_0000_0000, FpCvtHD, 7, 0x3c00, 0},
		{"fcvt.h.d 1e-8", 0x3e57_98e2_3000_0000, FpCvtHD, 7, 0x0000, ffUF | ffNX},
		{"fcvt.h.d 1e-5", 0x3ee4_f765_8000_0000, FpCvtHD, 7, 0x00a8, ffUF | ffNX},
		{"fcvt.h.d 1e5", 0x40f8_6a00_0000_0000, FpCvtHD, 7, 0x7c00, ffOF | ffNX},
		{"fcvt.h.d qNaN", 0x7ff8_0000_0000_0001, FpCvtHD, 7, 0x7e00, 0},
		{"fcvt.h.d sNaN", 0x7ff0_0000_0000_0001, FpCvtHD, 7, 0x7e00, ffNV},
		{"fcvt.h.d +Inf", 0x7ff0_0000_0000_0000, FpCvtHD, 7, 0x7c00, 0},
		{"fcvt.h.d -Inf", 0xfff0_0000_0000_0000, FpCvtHD, 7, 0xfc00, 0},
		{"fcvt.h.s +Inf", 0xffff_ffff_7f80_0000, FpCvtHS, 7, 0x7c00, 0},
		{"fcvt.h.s -Inf", 0xffff_ffff_ff80_0000, FpCvtHS, 7, 0xfc00, 0},
	} {
		src := uint8(0) // fcvt.h.s
		if c.op == FpCvtHD {
			src = 1
		}
		st := NewState(0x1000)
		st.F[11] = c.src
		zfhExec(t, st, bus, encFP(0x08, 10, c.rm, 11, src, 2))
		if got := zfhF(t, st, 10); got != c.want {
			t.Errorf("%s = %#04x, want %#04x", c.name, got, c.want)
		}
		if got := uint8(st.CSR[CsrFflags]); got != c.flags {
			t.Errorf("%s fflags = %d, want %d", c.name, got, c.flags)
		}
	}
}

// ---------------------------------------------------------------------------
// fclass, fmin/fmax, sign injection, compares, moves
// ---------------------------------------------------------------------------

func TestZfhClass(t *testing.T) {
	bus := &testBus{}
	cases := []struct {
		a    uint16
		want uint64
	}{
		{0xfc00, 1 << 0}, // -Inf
		{0xbc00, 1 << 1}, // -1
		{0x8001, 1 << 2}, // -subnormal
		{0x8000, 1 << 3}, // -0
		{0x0000, 1 << 4}, // +0
		{0x0001, 1 << 5}, // +subnormal
		{0x3c00, 1 << 6}, // +1
		{0x7c00, 1 << 7}, // +Inf
		{0x7c01, 1 << 8}, // sNaN
		{0x7e00, 1 << 9}, // qNaN
		{0xffff, 1 << 9}, // negative qNaN classifies as qNaN
	}
	for _, c := range cases {
		st := NewState(0x1000)
		st.F[11] = zfhBox(c.a)
		zfhExec(t, st, bus, encFP(0x1c, 10, 1, 11, 0, 2))
		if st.X[10] != c.want {
			t.Errorf("fclass.h(%#04x) = %#x, want %#x", c.a, st.X[10], c.want)
		}
		if st.CSR[CsrFflags] != 0 {
			t.Errorf("fclass.h(%#04x) raised fflags %d", c.a, st.CSR[CsrFflags])
		}
	}
}

func TestZfhMinMax(t *testing.T) {
	bus := &testBus{}
	cases := []struct {
		a, b uint16
		max  bool
		want uint16
		fl   uint8
	}{
		{0x3c00, 0x4000, false, 0x3c00, 0},
		{0x3c00, 0x4000, true, 0x4000, 0},
		{0x8000, 0x0000, false, 0x8000, 0}, // fmin(-0,+0) = -0
		{0x8000, 0x0000, true, 0x0000, 0},  // fmax(-0,+0) = +0
		{0x7e00, 0x3c00, false, 0x3c00, 0}, // qNaN loses quietly
		{0x7e00, 0x3c00, true, 0x3c00, 0},
		{0x7c01, 0x3c00, false, 0x3c00, ffNV}, // sNaN raises NV
		{0x7e00, 0x7c01, false, 0x7e00, ffNV}, // both NaN -> canonical
		{0xbc00, 0xfbff, false, 0xfbff, 0},
		{0x0001, 0x0002, true, 0x0002, 0},
	}
	for _, c := range cases {
		st := NewState(0x1000)
		st.F[11], st.F[12] = zfhBox(c.a), zfhBox(c.b)
		f5 := uint32(0x05)
		rm := uint8(0)
		if c.max {
			rm = 1
		}
		zfhExec(t, st, bus, encFP(f5, 10, rm, 11, 12, 2))
		if got := zfhF(t, st, 10); got != c.want {
			t.Errorf("fmin/fmax(%#04x,%#04x,max=%v) = %#04x, want %#04x",
				c.a, c.b, c.max, got, c.want)
		}
		if got := uint8(st.CSR[CsrFflags]); got != c.fl {
			t.Errorf("fmin/fmax(%#04x,%#04x) fflags = %d, want %d",
				c.a, c.b, got, c.fl)
		}
	}
}

func TestZfhSignInject(t *testing.T) {
	bus := &testBus{}
	cases := []struct {
		f3   uint8
		a, b uint16
		want uint16
	}{
		{0, 0x3c00, 0x8000, 0xbc00}, // fsgnj
		{1, 0x3c00, 0x8000, 0x3c00}, // fsgnjn
		{2, 0xbc00, 0x8000, 0x3c00}, // fsgnjx
		{0, 0x7e01, 0x3c00, 0x7e01}, // payload preserved, no canonicalisation
		{1, 0x7c01, 0x3c00, 0xfc01}, // sNaN never raises
	}
	for _, c := range cases {
		st := NewState(0x1000)
		st.F[11], st.F[12] = zfhBox(c.a), zfhBox(c.b)
		zfhExec(t, st, bus, encFP(0x04, 10, c.f3, 11, 12, 2))
		if got := zfhF(t, st, 10); got != c.want {
			t.Errorf("fsgnj%d.h(%#04x,%#04x) = %#04x, want %#04x",
				c.f3, c.a, c.b, got, c.want)
		}
		if st.CSR[CsrFflags] != 0 {
			t.Errorf("fsgnj%d.h(%#04x,%#04x) raised %d", c.f3, c.a, c.b,
				st.CSR[CsrFflags])
		}
	}
}

func TestZfhCompare(t *testing.T) {
	bus := &testBus{}
	cases := []struct {
		f3   uint8
		a, b uint16
		want uint64
		fl   uint8
	}{
		{2, 0x3c00, 0x3c00, 1, 0}, // feq
		{2, 0x3c00, 0x4000, 0, 0},
		{1, 0x3c00, 0x4000, 1, 0}, // flt
		{1, 0x4000, 0x3c00, 0, 0},
		{0, 0x3c00, 0x3c00, 1, 0}, // fle
		{0, 0x4000, 0x3c00, 0, 0},
		{2, 0x8000, 0x0000, 1, 0}, // -0 == +0
		{2, 0x7e00, 0x7e00, 0, 0}, // feq on qNaN: false, no NV
		{2, 0x7c01, 0x7c01, 0, ffNV},
		{1, 0x7e00, 0x3c00, 0, ffNV}, // flt raises NV on any NaN
		{0, 0x7e00, 0x3c00, 0, ffNV},
		{1, 0xfc00, 0x7c00, 1, 0}, // -Inf < +Inf
	}
	for _, c := range cases {
		st := NewState(0x1000)
		st.F[11], st.F[12] = zfhBox(c.a), zfhBox(c.b)
		zfhExec(t, st, bus, encFP(0x14, 10, c.f3, 11, 12, 2))
		if st.X[10] != c.want {
			t.Errorf("fcmp%d.h(%#04x,%#04x) = %d, want %d",
				c.f3, c.a, c.b, st.X[10], c.want)
		}
		if got := uint8(st.CSR[CsrFflags]); got != c.fl {
			t.Errorf("fcmp%d.h(%#04x,%#04x) fflags = %d, want %d",
				c.f3, c.a, c.b, got, c.fl)
		}
	}
}

func TestZfhMove(t *testing.T) {
	bus := &testBus{}
	// fmv.x.h: raw low 16 bits, sign-extended, no NaN-boxing check.
	for _, c := range []struct{ f, x uint64 }{
		{0xffff_ffff_ffff_3c00, 0x3c00},
		{0xffff_ffff_ffff_bc00, 0xffff_ffff_ffff_bc00},
		{0x0000_0000_0000_bc00, 0xffff_ffff_ffff_bc00},
	} {
		st := NewState(0x1000)
		st.F[11] = c.f
		zfhExec(t, st, bus, encFP(0x1c, 10, 0, 11, 0, 2))
		if st.X[10] != c.x {
			t.Errorf("fmv.x.h(%#x) = %#x, want %#x", c.f, st.X[10], c.x)
		}
	}
	// fmv.h.x: NaN-boxes the low 16 bits.
	st := NewState(0x1000)
	st.X[11] = 0xffff_ffff_0000_3c00
	zfhExec(t, st, bus, encFP(0x1e, 10, 0, 11, 0, 2))
	if st.F[10] != 0xffff_ffff_ffff_3c00 {
		t.Errorf("fmv.h.x = %#x", st.F[10])
	}
}

// ---------------------------------------------------------------------------
// Loads, stores and NaN boxing
// ---------------------------------------------------------------------------

func TestZfhLoadStore(t *testing.T) {
	bus := &testBus{}
	bus.mem[0x20], bus.mem[0x21] = 0x00, 0x3c // 1.0 little-endian
	st := NewState(0x1000)
	st.X[11] = 0x20
	zfhExec(t, st, bus, encFLH(10, 11, 0))
	if st.F[10] != 0xffff_ffff_ffff_3c00 {
		t.Errorf("flh = %#x, want NaN-boxed 0x3c00", st.F[10])
	}
	// fsh stores only the low 16 bits.
	st.F[12] = zfhBox(0x4000)
	zfhExec(t, st, bus, encFSH(12, 11, 2))
	if got, _ := bus.Read(0x22, 2); got != 0x4000 {
		t.Errorf("fsh wrote %#x", got)
	}
	// A value that is not NaN-boxed is still stored truncated, per the ISA.
	st.F[12] = 0x0000_0000_0000_4000
	zfhExec(t, st, bus, encFSH(12, 11, 4))
	if got, _ := bus.Read(0x24, 2); got != 0x4000 {
		t.Errorf("fsh(unboxed) wrote %#x", got)
	}
	// Misaligned half load/store trap.
	in, err := Decode(0x1000, encFLH(10, 11, 1))
	if err != nil {
		t.Fatal(err)
	}
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseLoadMisalign {
		t.Errorf("misaligned flh trap = %+v", tr)
	}
	in, err = Decode(0x1000, encFSH(12, 11, 1))
	if err != nil {
		t.Fatal(err)
	}
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseStoreMisalign {
		t.Errorf("misaligned fsh trap = %+v", tr)
	}
}

func TestZfhNaNBoxing(t *testing.T) {
	bus := &testBus{}
	// An operand whose upper 48 bits are not all ones is the canonical NaN:
	// the arithmetic result is the canonical NaN and no flag is raised.
	st := NewState(0x1000)
	st.F[11] = 0x0000_0000_0000_3c00 // not boxed
	st.F[12] = zfhBox(0x3c00)
	zfhExec(t, st, bus, encFP(0x00, 10, 7, 11, 12, 2))
	if got := zfhF(t, st, 10); got != hCanon {
		t.Errorf("fadd.h(unboxed) = %#04x, want canonical NaN", got)
	}
	if st.CSR[CsrFflags] != 0 {
		t.Errorf("fadd.h(unboxed) raised %d", st.CSR[CsrFflags])
	}
	// fclass sees a quiet NaN.
	st = NewState(0x1000)
	st.F[11] = 0x0000_0000_0000_3c00
	zfhExec(t, st, bus, encFP(0x1c, 10, 1, 11, 0, 2))
	if st.X[10] != 1<<9 {
		t.Errorf("fclass.h(unboxed) = %#x", st.X[10])
	}
	// Sign injection reads rs1 after the NaN-boxing check.
	st = NewState(0x1000)
	st.F[11] = 0x0000_0000_0000_3c00
	st.F[12] = zfhBox(0x8000)
	zfhExec(t, st, bus, encFP(0x04, 10, 0, 11, 12, 2))
	if got := zfhF(t, st, 10); got != 0xfe00 {
		t.Errorf("fsgnj.h(unboxed) = %#04x, want 0xfe00", got)
	}
	// Every Zfh result writes ones to the upper 48 bits.
	st = NewState(0x1000)
	st.F[11] = zfhBox(0x3c00)
	st.F[12] = zfhBox(0xbc00)
	zfhExec(t, st, bus, encFP(0x00, 10, 7, 11, 12, 2))
	if st.F[10]>>16 != 0xffff_ffff_ffff {
		t.Errorf("result not NaN-boxed: %#x", st.F[10])
	}
}

// ---------------------------------------------------------------------------
// fcsr / frm plumbing
// ---------------------------------------------------------------------------

func TestZfhRoundingModeCSR(t *testing.T) {
	bus := &testBus{}
	// 1.0 + 2^-11 is an exact tie: the dynamic mode decides the result.
	// rne -> 1.0, rup -> 1+2^-10, rdn -> 1.0, rmm -> 1+2^-10.
	for _, c := range []struct {
		frm  uint64
		want uint16
	}{
		{uint64(rmRNE), 0x3c00}, {uint64(rmRTZ), 0x3c00},
		{uint64(rmRDN), 0x3c00}, {uint64(rmRUP), 0x3c01},
		{uint64(rmRMM), 0x3c01},
	} {
		st := NewState(0x1000)
		st.CSR[CsrFrm] = c.frm
		st.F[11], st.F[12] = zfhBox(0x3c00), zfhBox(0x1000)
		zfhExec(t, st, bus, encFP(0x00, 10, uint8(rmDyn), 11, 12, 2))
		if got := zfhF(t, st, 10); got != c.want {
			t.Errorf("fadd.h with frm=%d = %#04x, want %#04x",
				c.frm, got, c.want)
		}
	}
	// A reserved dynamic rounding mode is an illegal instruction.
	st := NewState(0x1000)
	st.CSR[CsrFrm] = 5
	in, err := Decode(0x1000, encFP(0x00, 10, uint8(rmDyn), 11, 12, 2))
	if err != nil {
		t.Fatal(err)
	}
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseIllegal {
		t.Errorf("reserved frm trap = %+v", tr)
	}
	// fflags accumulate across instructions and are cleared by csrw fflags.
	st = NewState(0x1000)
	st.F[11], st.F[12] = zfhBox(0x3c00), zfhBox(0x3c01)
	zfhExec(t, st, bus, encFP(0x00, 10, rmRNE, 11, 12, 2))
	zfhExec(t, st, bus, encFP(0x00, 10, rmRNE, 11, 12, 2))
	if got := st.CSR[CsrFflags]; got != uint64(ffNX) {
		t.Errorf("accumulated fflags = %d, want %d", got, ffNX)
	}
	if !CSRWrite(st, CsrFcsr, 0) {
		t.Fatal("fcsr not writable")
	}
	if got := st.CSR[CsrFflags]; got != 0 {
		t.Errorf("fcsr clear left fflags = %d", got)
	}
	// fcsr packs frm in bits 7:5.
	CSRWrite(st, CsrFcsr, 3<<5|uint64(ffNV))
	if v, _ := CSRRead(st, CsrFcsr); v != 3<<5|uint64(ffNV) {
		t.Errorf("fcsr readback = %#x", v)
	}
	if v, _ := CSRRead(st, CsrFrm); v != 3 {
		t.Errorf("frm readback = %d", v)
	}
	if v, _ := CSRRead(st, CsrFflags); v != uint64(ffNV) {
		t.Errorf("fflags readback = %d", v)
	}
}

// ---------------------------------------------------------------------------
// Exhaustive checks over the whole 16-bit pattern space
// ---------------------------------------------------------------------------

// TestZfhTransferExhaustive checks that flh NaN-boxes every pattern and that
// fsh recovers it bit for bit: half transfers are exact, including NaN
// payloads and subnormals.
func TestZfhTransferExhaustive(t *testing.T) {
	bus := &testBus{}
	st := NewState(0x1000)
	st.X[11] = 0x10
	flh, err := Decode(0x1000, encFLH(10, 11, 0))
	if err != nil {
		t.Fatal(err)
	}
	fsh, err := Decode(0x1000, encFSH(10, 11, 0))
	if err != nil {
		t.Fatal(err)
	}
	for b := 0; b < 1<<16; b++ {
		bus.mem[0x10], bus.mem[0x11] = byte(b), byte(b>>8)
		st.F[10] = 0
		if _, tr := Exec(st, flh, bus); tr != nil {
			t.Fatalf("flh(%#04x): trap %+v", b, *tr)
		}
		if want := zfhBox(uint16(b)); st.F[10] != want {
			t.Fatalf("flh(%#04x) = %#x, want %#x", b, st.F[10], want)
		}
		bus.mem[0x10], bus.mem[0x11] = 0, 0
		if _, tr := Exec(st, fsh, bus); tr != nil {
			t.Fatalf("fsh(%#04x): trap %+v", b, *tr)
		}
		if got := uint16(bus.mem[0x10]) | uint16(bus.mem[0x11])<<8; got != uint16(b) {
			t.Fatalf("fsh(%#04x) stored %#04x", b, got)
		}
	}
}

// TestZfhWidenNarrowExhaustive round-trips every non-NaN pattern through the
// single and double widening/narrowing conversions.  Both directions are
// exact, so a mismatch is a format layout bug.
func TestZfhWidenNarrowExhaustive(t *testing.T) {
	bus := &testBus{}
	st := NewState(0x1000)
	dec := func(w uint32) Inst {
		in, err := Decode(0x1000, w)
		if err != nil {
			t.Fatalf("decode %#08x: %v", w, err)
		}
		return in
	}
	cvtDH := dec(encFP(0x08, 10, 7, 11, 2, 1)) // fcvt.d.h
	cvtHD := dec(encFP(0x08, 10, 7, 11, 1, 2)) // fcvt.h.d
	cvtSH := dec(encFP(0x08, 10, 7, 11, 2, 0)) // fcvt.s.h
	cvtHS := dec(encFP(0x08, 10, 7, 11, 0, 2)) // fcvt.h.s
	for b := 0; b < 1<<16; b++ {
		if hIsNaN(uint16(b)) {
			continue // NaN results are canonicalised, covered elsewhere
		}
		st.CSR[CsrFflags] = 0
		st.F[11] = zfhBox(uint16(b))
		Exec(st, cvtDH, bus)
		st.F[11] = st.F[10]
		if _, tr := Exec(st, cvtHD, bus); tr != nil {
			t.Fatalf("fcvt.h.d(%#04x): trap %+v", b, *tr)
		}
		if got := uint16(st.F[10]); got != uint16(b) {
			t.Fatalf("double round-trip %#04x -> %#04x", b, got)
		}
		st.F[11] = zfhBox(uint16(b))
		Exec(st, cvtSH, bus)
		st.F[11] = st.F[10]
		if _, tr := Exec(st, cvtHS, bus); tr != nil {
			t.Fatalf("fcvt.h.s(%#04x): trap %+v", b, *tr)
		}
		if got := uint16(st.F[10]); got != uint16(b) {
			t.Fatalf("single round-trip %#04x -> %#04x", b, got)
		}
		if st.CSR[CsrFflags] != 0 {
			t.Fatalf("%#04x: exact conversion raised fflags %d", b,
				st.CSR[CsrFflags])
		}
	}
}

// TestZfhFclassExhaustive verifies that fclass.h always reports exactly one of
// the ten classes, split by sign, over every possible half pattern.
func TestZfhFclassExhaustive(t *testing.T) {
	bus := &testBus{}
	st := NewState(0x1000)
	in, err := Decode(0x1000, encFP(0x1c, 10, 1, 11, 0, 2))
	if err != nil {
		t.Fatal(err)
	}
	for b := 0; b < 1<<16; b++ {
		st.F[11] = zfhBox(uint16(b))
		if _, tr := Exec(st, in, bus); tr != nil {
			t.Fatalf("fclass.h(%#04x): trap %+v", b, *tr)
		}
		r := st.X[10]
		if bits.OnesCount64(r) != 1 {
			t.Fatalf("fclass.h(%#04x) = %#x: not one-hot", b, r)
		}
		// The sign must select the negative/positive member of the pair, and
		// the class must follow the exponent/mantissa split.
		e, m := (b>>10)&0x1f, b&0x3ff
		neg := b&0x8000 != 0
		var want uint64
		switch {
		case e == 0x1f && m != 0:
			if b&0x200 == 0 {
				want = 1 << 8
			} else {
				want = 1 << 9
			}
		case e == 0x1f:
			want = 1 << map[bool]uint{false: 7, true: 0}[neg]
		case e == 0 && m == 0:
			want = 1 << map[bool]uint{false: 4, true: 3}[neg]
		case e == 0:
			want = 1 << map[bool]uint{false: 5, true: 2}[neg]
		default:
			want = 1 << map[bool]uint{false: 6, true: 1}[neg]
		}
		if r != want {
			t.Fatalf("fclass.h(%#04x) = %#x, want %#x", b, r, want)
		}
	}
}
