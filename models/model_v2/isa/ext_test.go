package isa

import "testing"

// Encodings in this file were produced by 厂商 A GCC 10.4.0
// (riscv64-unknown-elf-gcc -march=rv64gc_zba_zbb_zbc_zbs_zicond).
// They pin the decode paths that the CoreMark S-ELF depends on.

var extDecodeCases = []struct {
	name  string
	word  uint32
	class Class
}{
	{"sh1add", 0x20c5a533, ClassOp},
	{"sh2add", 0x20c5c533, ClassOp},
	{"sh3add", 0x20c5e533, ClassOp},
	{"add.uw", 0x08c5853b, ClassOp32},
	{"slli.uw", 0x0875951b, ClassOpImm32},
	{"sh1add.uw", 0x20c5a53b, ClassOp32},
	{"zext.h", 0x0805c53b, ClassOp32},
	{"andn", 0x40c5f533, ClassOp},
	{"orn", 0x40c5e533, ClassOp},
	{"xnor", 0x40c5c533, ClassOp},
	{"clz", 0x60059513, ClassOpImm},
	{"ctz", 0x60159513, ClassOpImm},
	{"cpop", 0x60259513, ClassOpImm},
	{"sext.b", 0x60459513, ClassOpImm},
	{"sext.h", 0x60559513, ClassOpImm},
	{"min", 0x0ac5c533, ClassOp},
	{"minu", 0x0ac5d533, ClassOp},
	{"max", 0x0ac5e533, ClassOp},
	{"maxu", 0x0ac5f533, ClassOp},
	{"rol", 0x60c59533, ClassOp},
	{"ror", 0x60c5d533, ClassOp},
	{"rori", 0x6075d513, ClassOpImm},
	{"rev8", 0x6b85d513, ClassOpImm},
	{"orc.b", 0x2875d513, ClassOpImm},
	{"bclr", 0x48c59533, ClassOp},
	{"bclri", 0x48759513, ClassOpImm},
	{"bext", 0x48c5d533, ClassOp},
	{"bexti", 0x4875d513, ClassOpImm},
	{"binv", 0x68c59533, ClassOp},
	{"binvi", 0x68759513, ClassOpImm},
	{"bset", 0x28c59533, ClassOp},
	{"bseti", 0x28759513, ClassOpImm},
	{"clmul", 0x0ac59533, ClassMul},
	{"clmulr", 0x0ac5a533, ClassMul},
	{"clmulh", 0x0ac5b533, ClassMul},
	{"czero.eqz", 0x0ec5d533, ClassOp},
	{"czero.nez", 0x0ec5f533, ClassOp},
}

func TestExtDecode(t *testing.T) {
	for _, c := range extDecodeCases {
		in, err := Decode(0x1000, c.word)
		if err != nil {
			t.Fatalf("%s: decode %#08x: %v", c.name, c.word, err)
		}
		if in.Class != c.class {
			t.Errorf("%s: class=%v want %v", c.name, in.Class, c.class)
		}
	}
}

func exec1(t *testing.T, word uint32, rs1, rs2 uint64) uint64 {
	t.Helper()
	st := NewState(0x1000)
	in, err := Decode(0x1000, word)
	if err != nil {
		t.Fatalf("decode %#08x: %v", word, err)
	}
	st.X[in.Rs1], st.X[in.Rs2] = rs1, rs2
	if err != nil {
		t.Fatalf("decode %#08x: %v", word, err)
	}
	if _, tr := Exec(st, in, nil); tr != nil {
		t.Fatalf("exec %#08x: trap %+v", word, tr)
	}
	return st.X[in.Rd]
}

func TestExtExec(t *testing.T) {
	type tc struct {
		name     string
		word     uint32
		rs1, rs2 uint64
		want     uint64
	}
	neg1 := ^uint64(0)
	cases := []tc{
		{"sh1add", 0x20c5a533, 0x10, 0x3, 0x23},
		{"sh2add", 0x20c5c533, 0x10, 0x3, 0x43},
		{"sh3add", 0x20c5e533, 0x10, 0x3, 0x83},
		{"sh1add -1", 0x20c5a533, neg1, 0, neg1 - 1},
		{"add.uw", 0x08c5853b, neg1, 1, 0x1_0000_0000},
		{"sh1add.uw", 0x20c5a53b, 0xffff_ffff_0000_0001, 0, 0x2},
		{"sh2add.uw", 0x20c5c53b, 0xffff_ffff_0000_0001, 0, 0x4},
		{"sh3add.uw", 0x20c5e53b, 0xffff_ffff_0000_0001, 0, 0x8},
		{"slli.uw 1", 0x0805951b | 1<<20, 0x1_0000_0001, 0, 0x2},
		{"slli.uw 63", 0x0805951b | 63<<20, 1, 0, 0x8000_0000_0000_0000},
		{"slli.uw 32", 0x0805951b | 32<<20, 1, 0, 0x1_0000_0000},
		{"zext.h", 0x0805c53b, 0xffff_ffff_ffff_8001, 0, 0x8001},
		{"andn", 0x40c5f533, 0xffff, 0xff, 0xff00},
		{"orn", 0x40c5e533, 0xf0f0, 0xf0f, 0xffff_ffff_ffff_f0f0},
		{"xnor", 0x40c5c533, 0xff00, 0xff0, 0xffff_ffff_ffff_0f0f},
		{"clz 1", 0x60059513, 1, 0, 63},
		{"clz 0", 0x60059513, 0, 0, 64},
		{"ctz 0x1000", 0x60159513, 0x1000, 0, 12},
		{"cpop", 0x60259513, 0x8000_0000_0000_0003, 0, 3},
		{"sext.b", 0x60459513, 0x1ff, 0, neg1},
		{"sext.h", 0x60559513, 0x18000, 0, 0xffff_ffff_ffff_8000},
		{"min", 0x0ac5c533, neg1, 1, neg1},
		{"minu", 0x0ac5d533, neg1, 1, 1},
		{"max", 0x0ac5e533, neg1, 1, 1},
		{"maxu", 0x0ac5f533, neg1, 1, neg1},
		{"rol", 0x60c59533, 0x8000_0000_0000_0001, 1, 3},
		{"ror", 0x60c5d533, 0x8000_0000_0000_0001, 1, 0xc000_0000_0000_0000},
		{"rori", 0x6005d513 | 1<<20, 1, 0, 0x8000_0000_0000_0000},
		{"rev8", 0x6b85d513, 0x0102_0304_0506_0708, 0, 0x0807_0605_0403_0201},
		{"orc.b", 0x2875d513, 0x0100_0300_0000_0800, 0, 0xff00_ff00_0000_ff00},
		{"bset 63", 0x28c59533, 0, 63, 0x8000_0000_0000_0000},
		{"bclr", 0x48c59533, neg1, 0, neg1 - 1},
		{"binv", 0x68c59533, 0xff, 8, 0x1ff},
		{"bext 63", 0x48c5d533, neg1, 63, 1},
		{"bexti", 0x4805d513 | 8<<20, 0xff, 0, 0},
		{"bseti", 0x28059513 | 63<<20, 0, 0, 0x8000_0000_0000_0000},
		{"clmul 3*3", 0x0ac59533, 3, 3, 5},
		{"clmulh", 0x0ac5b533, 1 << 63, 1 << 63, 0x4000_0000_0000_0000},
		{"clmulr", 0x0ac5a533, 1 << 63, 1 << 63, 0x8000_0000_0000_0000},
		{"czero.eqz zero", 0x0ec5d533, 0x1234, 0, 0},
		{"czero.eqz set", 0x0ec5d533, 0x1234, 1, 0x1234},
		{"czero.nez set", 0x0ec5f533, 0x1234, 1, 0},
	}
	for _, c := range cases {
		if got := exec1(t, c.word, c.rs1, c.rs2); got != c.want {
			t.Errorf("%s: got %#x want %#x", c.name, got, c.want)
		}
	}
}
