package isa

import "testing"

// ---------------------------------------------------------------------------
// Decode
// ---------------------------------------------------------------------------

type decCase struct {
	name    string
	word    uint32
	class   Class
	rd      uint8
	rs1     uint8
	rs2     uint8
	imm     int64
	memSize uint8
	signed  bool
	len     uint8
	comp    bool
}

// Compressed encodings were produced by the project toolchain
// (riscv64-unknown-elf-as -march=rv64imac) so they are authoritative.
var rvcCases = []decCase{
	{"c.addi4spn", 0x0808, ClassOpImm, 10, 2, 0, 16, 0, false, 2, true},
	{"c.lw", 0x414c, ClassLoad, 11, 10, 0, 4, 4, true, 2, true},
	{"c.ld", 0x6590, ClassLoad, 12, 11, 0, 8, 8, true, 2, true},
	{"c.sw", 0xc54c, ClassStore, 0, 10, 11, 12, 4, false, 2, true},
	{"c.sd", 0xe990, ClassStore, 0, 11, 12, 16, 8, false, 2, true},
	{"c.addi", 0x157d, ClassOpImm, 10, 10, 0, -1, 0, false, 2, true},
	{"c.addiw", 0x2595, ClassOpImm32, 11, 11, 0, 5, 0, false, 2, true},
	{"c.li", 0x5675, ClassOpImm, 12, 0, 0, -3, 0, false, 2, true},
	{"c.addi16sp", 0x713d, ClassOpImm, 2, 2, 0, -32, 0, false, 2, true},
	{"c.lui-negative", 0x76e1, ClassLui, 13, 0, 0, -32768, 0, false, 2, true},
	{"c.srli", 0x810d, ClassOpImm, 10, 10, 0, 3, 0, false, 2, true},
	{"c.srai", 0x8595, ClassOpImm, 11, 11, 0, 5, 0, false, 2, true},
	{"c.andi", 0x9a61, ClassOpImm, 12, 12, 0, -8, 0, false, 2, true},
	{"c.sub", 0x8d0d, ClassOp, 10, 10, 11, 0, 0, false, 2, true},
	{"c.xor", 0x8d2d, ClassOp, 10, 10, 11, 0, 0, false, 2, true},
	{"c.or", 0x8d4d, ClassOp, 10, 10, 11, 0, 0, false, 2, true},
	{"c.and", 0x8d6d, ClassOp, 10, 10, 11, 0, 0, false, 2, true},
	{"c.subw", 0x9d0d, ClassOp32, 10, 10, 11, 0, 0, false, 2, true},
	{"c.addw", 0x9d2d, ClassOp32, 10, 10, 11, 0, 0, false, 2, true},
	{"c.slli", 0x051e, ClassOpImm, 10, 10, 0, 7, 0, false, 2, true},
	{"c.lwsp", 0x4512, ClassLoad, 10, 2, 0, 4, 4, true, 2, true},
	{"c.ldsp", 0x7582, ClassLoad, 11, 2, 0, 32, 8, true, 2, true},
	{"c.jr", 0x8502, ClassJalr, 0, 10, 0, 0, 0, false, 2, true},
	{"c.mv", 0x852e, ClassOp, 10, 0, 11, 0, 0, false, 2, true},
	{"c.jalr", 0x9502, ClassJalr, 1, 10, 0, 0, 0, false, 2, true},
	{"c.add", 0x952e, ClassOp, 10, 10, 11, 0, 0, false, 2, true},
	{"c.swsp", 0xc42e, ClassStore, 0, 2, 11, 8, 4, false, 2, true},
	{"c.sdsp", 0xec32, ClassStore, 0, 2, 12, 24, 8, false, 2, true},
	{"c.beqz", 0xc119, ClassBranch, 0, 10, 0, 6, 0, false, 2, true},
	{"c.bnez", 0xe191, ClassBranch, 0, 11, 0, 4, 0, false, 2, true},
	{"c.j", 0xa001, ClassJal, 0, 0, 0, 0, 0, false, 2, true},
	{"c.nop", 0x0001, ClassNop, 0, 0, 0, 0, 0, false, 2, true},
}

func TestDecodeRVC(t *testing.T) {
	for _, c := range rvcCases {
		in, err := Decode(0x1000, c.word)
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if in.Class != c.class || in.Rd != c.rd || in.Rs1 != c.rs1 ||
			in.Rs2 != c.rs2 || in.Imm != c.imm || in.Len != c.len ||
			in.IsCompressed != c.comp || in.MemSize != c.memSize {
			t.Errorf("%s: got class=%v rd=%d rs1=%d rs2=%d imm=%d size=%d len=%d comp=%v, want %v rd=%d rs1=%d rs2=%d imm=%d size=%d len=%d",
				c.name, in.Class, in.Rd, in.Rs1, in.Rs2, in.Imm, in.MemSize,
				in.Len, in.IsCompressed, c.class, c.rd, c.rs1, c.rs2, c.imm,
				c.memSize, c.len)
		}
	}
	// The two shift-vs-arithmetic forms must differ only in the shift type.
	srli, _ := Decode(0, 0x810d)
	srai, _ := Decode(0, 0x8595)
	if srli.Raw>>12&7 != 5 || srli.Raw>>26 != 0 {
		t.Errorf("c.srli expanded to %#08x, want funct3=5 funct6=0", srli.Raw)
	}
	if srai.Raw>>12&7 != 5 || srai.Raw>>26 != 0x10 {
		t.Errorf("c.srai expanded to %#08x, want funct3=5 funct6=0x10", srai.Raw)
	}
}

func TestDecodeBase(t *testing.T) {
	cases := []decCase{
		// lui a0, 0x12345
		{"lui", 0x12345537, ClassLui, 10, 0, 0, 0x12345000, 0, false, 4, false},
		// addi a0, a1, -5
		{"addi", 0xffb58513, ClassOpImm, 10, 11, 0, -5, 0, false, 4, false},
		// add a0, a1, a2
		{"add", 0x00c58533, ClassOp, 10, 11, 12, 0, 0, false, 4, false},
		// addw a0, a1, a2
		{"addw", 0x00c5853b, ClassOp32, 10, 11, 12, 0, 0, false, 4, false},
		// mulh a0, a1, a2
		{"mulh", 0x02c59533, ClassMul, 10, 11, 12, 0, 0, false, 4, false},
		// divu a0, a1, a2
		{"divu", 0x02c5d533, ClassDiv, 10, 11, 12, 0, 0, false, 4, false},
		// ld a0, 16(a1)
		{"ld", 0x0105b503, ClassLoad, 10, 11, 0, 16, 8, true, 4, false},
		// lwu a0, 4(a1)
		{"lwu", 0x0045e503, ClassLoad, 10, 11, 0, 4, 4, false, 4, false},
		// sd a0, -8(sp)
		{"sd", 0xfea13c23, ClassStore, 0, 2, 10, -8, 8, false, 4, false},
		// beq a0, a1, -16
		{"beq", encodeB(0x63, 0, 10, 11, 0xfffff0), ClassBranch, 0, 10, 11, -16, 0, false, 4, false},
		// jal ra, -2048
		{"jal", encodeJ(0x6f, 1, 0xffff800), ClassJal, 1, 0, 0, -2048, 0, false, 4, false},
		// jalr ra, 4(a0)
		{"jalr", 0x004500e7, ClassJalr, 1, 10, 0, 4, 0, false, 4, false},
		// amoadd.d a0, a1, (a2)
		{"amoadd.d", 0x00b6352f, ClassAmo, 10, 12, 11, 0, 8, false, 4, false},
		// lr.d a0, (a1)
		{"lr.d", 0x1005b52f, ClassLrSc, 10, 11, 0, 0, 8, false, 4, false},
		// sc.d a0, a1, (a2)
		{"sc.d", 0x18b6352f, ClassLrSc, 10, 12, 11, 0, 8, false, 4, false},
		// csrrw a0, mstatus, a1
		{"csrrw", 0x30059573, ClassCsr, 10, 11, 0, 0, 0, false, 4, false},
		// fence
		{"fence", 0x0ff0000f, ClassFence, 0, 0, 0, 0, 0, false, 4, false},
		// fence.i
		{"fence.i", 0x0000100f, ClassFence, 0, 0, 0, 0, 0, false, 4, false},
		// ecall
		{"ecall", 0x00000073, ClassSystem, 0, 0, 0, 0, 0, false, 4, false},
		// mret
		{"mret", 0x30200073, ClassSystem, 0, 0, 0, 2, 0, false, 4, false},
		// nop
		{"nop", 0x00000013, ClassNop, 0, 0, 0, 0, 0, false, 4, false},
	}
	for _, c := range cases {
		in, err := Decode(0x2000, c.word)
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if in.Class != c.class || in.Rd != c.rd || in.Rs1 != c.rs1 ||
			in.Rs2 != c.rs2 || in.Imm != c.imm || in.MemSize != c.memSize ||
			in.Signed != c.signed || in.Len != c.len {
			t.Errorf("%s: got %v rd=%d rs1=%d rs2=%d imm=%d size=%d signed=%v len=%d; want %v rd=%d rs1=%d rs2=%d imm=%d size=%d signed=%v len=%d",
				c.name, in.Class, in.Rd, in.Rs1, in.Rs2, in.Imm, in.MemSize,
				in.Signed, in.Len, c.class, c.rd, c.rs1, c.rs2, c.imm,
				c.memSize, c.signed, c.len)
		}
	}
	if _, err := Decode(0, 0x00000000); err == nil {
		t.Error("all-zero encoding decoded without error")
	}
	if _, err := Decode(0, 0xffffffff); err == nil {
		t.Error("0xffffffff decoded without error")
	}
}

// ---------------------------------------------------------------------------
// Execution helpers
// ---------------------------------------------------------------------------

type testBus struct{ mem [1 << 14]byte }

func (b *testBus) off(addr uint64) int { return int(addr & 0x3fff) }

func (b *testBus) Read(addr uint64, size uint8) (uint64, error) {
	var v uint64
	for i := uint8(0); i < size; i++ {
		v |= uint64(b.mem[b.off(addr+uint64(i))]) << (8 * i)
	}
	return v, nil
}

func (b *testBus) Write(addr uint64, size uint8, val uint64) error {
	for i := uint8(0); i < size; i++ {
		b.mem[b.off(addr+uint64(i))] = byte(val >> (8 * i))
	}
	return nil
}

func run(t *testing.T, st *State, bus Bus, words ...uint32) {
	t.Helper()
	for _, w := range words {
		in, err := Decode(st.PC, w)
		if err != nil {
			t.Fatalf("decode %#08x: %v", w, err)
		}
		if _, tr := Exec(st, in, bus); tr != nil {
			t.Fatalf("trap %+v executing %#08x", *tr, w)
		}
	}
}

func encodeI(op, rd, f3, rs1, imm uint32) uint32 {
	return op | rd<<7 | f3<<12 | rs1<<15 | (imm&0xfff)<<20
}
func encodeU(op, rd, imm uint32) uint32 { return op | rd<<7 | imm&0xfffff000 }
func encodeB(op, f3, rs1, rs2, imm uint32) uint32 {
	return op | (imm>>11&1)<<7 | (imm>>1&0xf)<<8 | f3<<12 | rs1<<15 |
		rs2<<20 | (imm>>5&0x3f)<<25 | (imm>>12&1)<<31
}
func encodeAmo(f5, f3, rd, rs1, rs2 uint32) uint32 {
	return 0x2f | rd<<7 | f3<<12 | rs1<<15 | rs2<<20 | f5<<27
}
func encodeJ(op, rd, imm uint32) uint32 {
	return op | rd<<7 | (imm>>12&0xff)<<12 | (imm>>11&1)<<20 |
		(imm>>1&0x3ff)<<21 | (imm>>20&1)<<31
}
func encodeR(op, rd, f3, rs1, rs2, f7 uint32) uint32 {
	return op | rd<<7 | f3<<12 | rs1<<15 | rs2<<20 | f7<<25
}

func TestExecX0WriteIgnored(t *testing.T) {
	st := NewState(0)
	bus := &testBus{}
	// addi x0, x0, 5 ; add x0, x3, x4 ; ld x0, 0(sp)
	st.X[3], st.X[4], st.X[2] = 7, 9, 0
	run(t, st, bus,
		encodeI(0x13, 0, 0, 0, 5),
		encodeR(0x33, 0, 0, 3, 4, 0),
		encodeI(0x03, 0, 3, 2, 0))
	if st.X[0] != 0 {
		t.Fatalf("x0 = %#x, must stay 0", st.X[0])
	}
	if st.Retired != 3 {
		t.Fatalf("retired = %d, want 3", st.Retired)
	}
}

func TestExecALU(t *testing.T) {
	bus := &testBus{}
	type c struct {
		name string
		w    uint32
		a, b uint64
		want uint64
	}
	cases := []c{
		{"add", encodeR(0x33, 1, 0, 2, 3, 0), 5, 7, 12},
		{"sub", encodeR(0x33, 1, 0, 2, 3, 0x20), 5, 7, ^uint64(1)},
		{"and", encodeR(0x33, 1, 7, 2, 3, 0), 0xf0, 0x3c, 0x30},
		{"or", encodeR(0x33, 1, 6, 2, 3, 0), 0xf0, 0x0f, 0xff},
		{"xor", encodeR(0x33, 1, 4, 2, 3, 0), 0xff, 0x0f, 0xf0},
		{"sll", encodeR(0x33, 1, 1, 2, 3, 0), 1, 63, 1 << 63},
		{"srl", encodeR(0x33, 1, 5, 2, 3, 0), 1 << 63, 63, 1},
		{"sra", encodeR(0x33, 1, 5, 2, 3, 0x20), 1 << 63, 63, ^uint64(0)},
		{"slt", encodeR(0x33, 1, 2, 2, 3, 0), 5, 7, 1},
		{"slt-neg", encodeR(0x33, 1, 2, 2, 3, 0), ^uint64(6), 7, 1},
		{"sltu", encodeR(0x33, 1, 3, 2, 3, 0), ^uint64(6), 7, 0},
		{"addiw", encodeI(0x1b, 1, 0, 2, 1), 0xffffffff, 0, 0},
		{"slliw", encodeI(0x1b, 1, 1, 2, 31), 1, 0, 0xffffffff80000000},
		{"srliw", encodeI(0x1b, 1, 5, 2, 31), 0x80000000, 0, 1},
		{"sraiw", encodeR(0x1b, 1, 5, 2, 31, 0x20), 0x80000000, 0, ^uint64(0)},
		{"addw", encodeR(0x3b, 1, 0, 2, 3, 0), 0x7fffffff, 1, 0xffffffff80000000},
		{"subw", encodeR(0x3b, 1, 0, 2, 3, 0x20), 0, 1, ^uint64(0)},
		{"addi-neg", encodeI(0x13, 1, 0, 2, 0xffb), 10, 0, 5},
		{"sltiu", encodeI(0x13, 1, 3, 2, 0xfff), 0, 0, 1},
		{"auipc", encodeU(0x17, 1, 0), 0, 0, 0x2000},
		{"lui", encodeU(0x37, 1, 0xffff8000), 0, 0, 0xffffffffffff8000},
	}
	for _, tc := range cases {
		st := NewState(0x2000)
		st.X[2], st.X[3] = tc.a, tc.b
		run(t, st, bus, tc.w)
		if st.X[1] != tc.want {
			t.Errorf("%s: x1 = %#x, want %#x", tc.name, st.X[1], tc.want)
		}
	}
}

func TestExecMulDiv(t *testing.T) {
	bus := &testBus{}
	type c struct {
		name string
		w    uint32
		a, b uint64
		want uint64
	}
	cases := []c{
		{"mul", encodeR(0x33, 1, 0, 2, 3, 1), 6, 7, 42},
		{"mulh", encodeR(0x33, 1, 1, 2, 3, 1), ^uint64(0), 2, ^uint64(0)},
		{"mulhsu", encodeR(0x33, 1, 2, 2, 3, 1), ^uint64(0), 2, ^uint64(0)},
		{"mulhu", encodeR(0x33, 1, 3, 2, 3, 1), ^uint64(0), 2, 1},
		{"mulw", encodeR(0x3b, 1, 0, 2, 3, 1), 0x100000000, 1, 0},
		{"div", encodeR(0x33, 1, 4, 2, 3, 1), 7, 2, 3},
		{"div-neg", encodeR(0x33, 1, 4, 2, 3, 1), ^uint64(6), 2, ^uint64(2)},
		{"div0", encodeR(0x33, 1, 4, 2, 3, 1), 7, 0, ^uint64(0)},
		{"divu0", encodeR(0x33, 1, 5, 2, 3, 1), 7, 0, ^uint64(0)},
		{"rem", encodeR(0x33, 1, 6, 2, 3, 1), 7, 2, 1},
		{"rem-neg", encodeR(0x33, 1, 6, 2, 3, 1), ^uint64(6), 2, ^uint64(0)},
		{"rem0", encodeR(0x33, 1, 6, 2, 3, 1), 7, 0, 7},
		{"divu", encodeR(0x33, 1, 5, 2, 3, 1), 1 << 63, 2, 1 << 62},
		{"remu", encodeR(0x33, 1, 7, 2, 3, 1), 1<<63 + 1, 2, 1},
		{"divw", encodeR(0x3b, 1, 4, 2, 3, 1), 0xffffffff, 1, ^uint64(0)},
		{"divuw", encodeR(0x3b, 1, 5, 2, 3, 1), 0xffffffff, 2, 0x7fffffff},
		{"remw", encodeR(0x3b, 1, 6, 2, 3, 1), 0xffffffff, 2, ^uint64(0)},
		{"remuw", encodeR(0x3b, 1, 7, 2, 3, 1), 0xffffffff, 2, 1},
	}
	for _, tc := range cases {
		st := NewState(0)
		st.X[2], st.X[3] = tc.a, tc.b
		run(t, st, bus, tc.w)
		if st.X[1] != tc.want {
			t.Errorf("%s(%#x,%#x): got %#x, want %#x", tc.name, tc.a, tc.b,
				st.X[1], tc.want)
		}
	}
}

func TestExecLoadStoreExtend(t *testing.T) {
	bus := &testBus{}
	bus.mem[0] = 0x85
	bus.mem[1] = 0x7f
	bus.mem[4] = 0xff
	bus.mem[5] = 0xff
	bus.mem[6] = 0xff
	bus.mem[7] = 0xff

	st := NewState(0)
	// sp = 0
	for _, tc := range []struct {
		name string
		w    uint32
		want uint64
	}{
		{"lb", encodeI(0x03, 1, 0, 2, 0), ^uint64(0x7a)},
		{"lbu", encodeI(0x03, 1, 4, 2, 0), 0x85},
		{"lh", encodeI(0x03, 1, 1, 2, 0), 0x7f85},
		{"lhu", encodeI(0x03, 1, 5, 2, 0), 0x7f85},
		{"lw", encodeI(0x03, 1, 2, 2, 4), ^uint64(0)},
		{"lwu", encodeI(0x03, 1, 6, 2, 4), 0xffffffff},
		{"ld", encodeI(0x03, 1, 3, 2, 0), 0xffffffff00007f85},
	} {
		run(t, st, bus, tc.w)
		if st.X[1] != tc.want {
			t.Errorf("%s: got %#x, want %#x", tc.name, st.X[1], tc.want)
		}
	}

}

func TestExecStoreWidths(t *testing.T) {
	bus := &testBus{}
	st := NewState(0)
	st.X[2] = 0x100
	st.X[3] = 0x1122334455667788
	// sd x3, 0(sp); sb x3, 8(sp); sh x3, 10(sp); sw x3, 12(sp)
	run(t, st, bus,
		0x00313023, // sd x3, 0(sp)
		0x00310423, // sb x3, 8(sp)
		0x00311523, // sh x3, 10(sp)
		0x00312623, // sw x3, 12(sp)
	)
	if got, _ := bus.Read(0x100, 8); got != 0x1122334455667788 {
		t.Errorf("sd: %#x", got)
	}
	if got, _ := bus.Read(0x108, 1); got != 0x88 {
		t.Errorf("sb: %#x", got)
	}
	if got, _ := bus.Read(0x10a, 2); got != 0x7788 {
		t.Errorf("sh: %#x", got)
	}
	if got, _ := bus.Read(0x10c, 4); got != 0x55667788 {
		t.Errorf("sw: %#x", got)
	}
}

func TestExecAmoLrSc(t *testing.T) {
	bus := &testBus{}
	st := NewState(0)
	st.X[2] = 0x40 // address
	st.X[3] = 5
	run(t, st, bus, 0x00312023) // sw x3, 0(x2) -> mem[0x40] = 5

	// amoadd.d x1, x3, (x2): x1 = 5, mem = 10
	st.X[3] = 5
	run(t, st, bus, encodeAmo(0x00, 3, 1, 2, 3))
	if st.X[1] != 5 {
		t.Errorf("amoadd old = %d, want 5", st.X[1])
	}
	if got, _ := bus.Read(0x40, 8); got != 10 {
		t.Errorf("amoadd mem = %d, want 10", got)
	}
	// amomaxu.d x1, x3, (x2) with x3 = 3 -> stays 10
	st.X[3] = 3
	run(t, st, bus, encodeAmo(0x1c, 3, 1, 2, 3))
	if got, _ := bus.Read(0x40, 8); got != 10 {
		t.Errorf("amomaxu mem = %d, want 10", got)
	}
	// amomin.d with -1 -> -1
	st.X[3] = ^uint64(0)
	run(t, st, bus, encodeAmo(0x10, 3, 1, 2, 3))
	if got, _ := bus.Read(0x40, 8); got != ^uint64(0) {
		t.Errorf("amomin mem = %#x, want -1", got)
	}

	// LR/SC
	run(t, st, bus, encodeAmo(0x02, 3, 1, 2, 0)) // lr.d x1, (x2)
	if st.X[1] != ^uint64(0) {
		t.Errorf("lr value = %#x", st.X[1])
	}
	st.X[3] = 0x1234
	run(t, st, bus, encodeAmo(0x03, 3, 1, 2, 3)) // sc.d x1, x3, (x2)
	if st.X[1] != 0 {
		t.Errorf("sc (reserved) = %d, want 0", st.X[1])
	}
	if got, _ := bus.Read(0x40, 8); got != 0x1234 {
		t.Errorf("sc mem = %#x", got)
	}
	// Second SC without an intervening LR must fail.
	run(t, st, bus, encodeAmo(0x03, 3, 1, 2, 3))
	if st.X[1] != 1 {
		t.Errorf("sc (no reservation) = %d, want 1", st.X[1])
	}
}

func TestExecAtomicMisalign(t *testing.T) {
	const addr = uint64(0x40)

	execWord := func(t *testing.T, st *State, bus Bus, w uint32) *Trap {
		t.Helper()
		in, err := Decode(st.PC, w)
		if err != nil {
			t.Fatalf("decode %#08x: %v", w, err)
		}
		_, tr := Exec(st, in, bus)
		return tr
	}

	// LR is a load: a misaligned lr.w raises the load-misalign cause and must
	// not arm the reservation.
	t.Run("lr-misaligned-is-cause-4", func(t *testing.T) {
		st := NewState(0)
		bus := &testBus{}
		st.X[2] = addr + 2
		tr := execWord(t, st, bus, encodeAmo(0x02, 2, 1, 2, 0)) // lr.w x1, (x2)
		if tr == nil || tr.Cause != CauseLoadMisalign || tr.Tval != addr+2 {
			t.Fatalf("lr.w misaligned: trap = %+v, want cause %d tval %#x",
				tr, CauseLoadMisalign, addr+2)
		}
		if st.resvValid {
			t.Fatal("misaligned lr.w armed the reservation")
		}
	})

	// SC is a store: a misaligned sc.d raises the store-misalign cause, even
	// when a live reservation covers the address, and writes no memory.
	t.Run("sc-misaligned-is-cause-6", func(t *testing.T) {
		st := NewState(0)
		bus := &testBus{}
		bus.Write(addr, 8, 0x1122334455667788)
		st.X[2] = addr
		if tr := execWord(t, st, bus, encodeAmo(0x02, 3, 1, 2, 0)); tr != nil { // lr.d
			t.Fatalf("lr.d: trap = %+v", tr)
		}
		st.X[2] = addr + 4
		st.X[3] = 0xdeadbeefcafebabe
		tr := execWord(t, st, bus, encodeAmo(0x03, 3, 1, 2, 3)) // sc.d x1, x3, (x2)
		if tr == nil || tr.Cause != CauseStoreMisalign || tr.Tval != addr+4 {
			t.Fatalf("sc.d misaligned: trap = %+v, want cause %d tval %#x",
				tr, CauseStoreMisalign, addr+4)
		}
		if got, _ := bus.Read(addr, 8); got != 0x1122334455667788 {
			t.Fatalf("misaligned sc.d wrote memory: %#x", got)
		}
	})

	// AMOs are stores too: the read-modify-write raises cause 6 and leaves
	// memory untouched.
	t.Run("amo-misaligned-is-cause-6", func(t *testing.T) {
		st := NewState(0)
		bus := &testBus{}
		bus.Write(addr, 8, 0x1122334455667788)
		st.X[2] = addr + 4
		st.X[3] = 1
		tr := execWord(t, st, bus, encodeAmo(0x00, 3, 1, 2, 3)) // amoadd.d x1, x3, (x2)
		if tr == nil || tr.Cause != CauseStoreMisalign || tr.Tval != addr+4 {
			t.Fatalf("amoadd.d misaligned: trap = %+v, want cause %d tval %#x",
				tr, CauseStoreMisalign, addr+4)
		}
		if got, _ := bus.Read(addr, 8); got != 0x1122334455667788 {
			t.Fatalf("misaligned amoadd.d wrote memory: %#x", got)
		}
	})

	// mxstatus.MM only relaxes ordinary loads/stores; atomic accesses are never
	// split, so the trap stays.
	t.Run("mm-does-not-split-atomics", func(t *testing.T) {
		st := NewState(0)
		bus := &testBus{}
		st.CSR[CsrMxstatus] |= MxstatusMM
		st.X[2] = addr + 4
		st.X[3] = 1
		tr := execWord(t, st, bus, encodeAmo(0x00, 3, 1, 2, 3)) // amoadd.d
		if tr == nil || tr.Cause != CauseStoreMisalign {
			t.Fatalf("amoadd.d with MM=1: trap = %+v, want cause %d",
				tr, CauseStoreMisalign)
		}
	})
}

func TestExecLrScReservation(t *testing.T) {
	const addr = uint64(0x40)

	newState := func() (*State, *testBus) {
		st := NewState(0)
		st.X[2] = addr
		return st, &testBus{}
	}

	// scWithoutLr: a fresh state has no reservation, so the SC fails with rd=1
	// and performs no store.
	t.Run("sc-without-lr-fails", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0x1122334455667788)
		st.X[3] = 0xdeadbeefcafebabe
		run(t, st, bus, encodeAmo(0x03, 3, 1, 2, 3)) // sc.d x1, x3, (x2)
		if st.X[1] != 1 {
			t.Fatalf("sc without lr: rd = %d, want 1", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x1122334455667788 {
			t.Fatalf("sc without lr wrote memory: %#x", got)
		}
	})

	// lr then sc on the same address succeeds and stores.
	t.Run("lr-sc-same-address-succeeds", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0x1122334455667788)
		st.X[3] = 0xdeadbeefcafebabe
		run(t, st, bus,
			encodeAmo(0x02, 3, 1, 2, 0), // lr.d x1, (x2)
			encodeAmo(0x03, 3, 1, 2, 3)) // sc.d x1, x3, (x2)
		if st.X[1] != 0 {
			t.Fatalf("sc after lr: rd = %d, want 0", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0xdeadbeefcafebabe {
			t.Fatalf("sc after lr: mem = %#x", got)
		}
	})

	// A store to the reserved bytes, younger than the LR and older than the SC,
	// kills the reservation: the SC fails and leaves the store value in memory.
	t.Run("lr-store-same-address-then-sc-fails", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0x1111111122222222)
		st.X[3] = 0x3333333344444444
		run(t, st, bus,
			encodeAmo(0x02, 3, 1, 2, 0), // lr.d x1, (x2)
			0x00313023,                  // sd x3, 0(x2)
		)
		st.X[4] = 0x5555555566666666
		run(t, st, bus, encodeAmo(0x03, 3, 1, 2, 4)) // sc.d x1, x4, (x2)
		if st.X[1] != 1 {
			t.Fatalf("sc after same-address store: rd = %d, want 1", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x3333333344444444 {
			t.Fatalf("sc after same-address store: mem = %#x", got)
		}
	})

	// A store that touches only part of the reserved byte set also kills it.
	t.Run("lr-partial-overlap-store-then-sc-fails", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0)
		st.X[3] = 0x33333333
		run(t, st, bus,
			encodeAmo(0x02, 3, 1, 2, 0), // lr.d x1, (x2)
			0x00313223,                  // sw x3, 4(x2)
		)
		run(t, st, bus, encodeAmo(0x03, 3, 1, 2, 3)) // sc.d
		if st.X[1] != 1 {
			t.Fatalf("sc after overlapping store: rd = %d, want 1", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x3333333300000000 {
			t.Fatalf("sc after overlapping store: mem = %#x", got)
		}
	})

	// A store to a disjoint address leaves the reservation alone.
	t.Run("lr-disjoint-store-then-sc-succeeds", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0xaaaa0000bbbb0000)
		st.X[3] = 0x5555ffff44440000
		st.X[4] = 0x0011223344556677
		run(t, st, bus,
			encodeAmo(0x02, 3, 1, 2, 0), // lr.d x1, (x2)
			0x00313423,                  // sd x3, 8(x2)
			encodeAmo(0x03, 3, 1, 2, 4), // sc.d x1, x4, (x2)
		)
		if st.X[1] != 0 {
			t.Fatalf("sc after disjoint store: rd = %d, want 0", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x0011223344556677 {
			t.Fatalf("sc after disjoint store: mem = %#x", got)
		}
	})

	// lr.w reserves four bytes: sc.d needs eight and must fail.
	t.Run("lr-w-sc-d-size-mismatch-fails", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0x0000000040000000)
		st.X[3] = ^uint64(0)
		run(t, st, bus,
			encodeAmo(0x02, 2, 1, 2, 0), // lr.w x1, (x2)
			encodeAmo(0x03, 3, 1, 2, 3), // sc.d x1, x3, (x2)
		)
		if st.X[1] != 1 {
			t.Fatalf("sc.d after lr.w: rd = %d, want 1", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x0000000040000000 {
			t.Fatalf("sc.d after lr.w wrote memory: %#x", got)
		}
	})

	// lr.d reserves eight bytes: a following sc.w writes a subset and succeeds,
	// updating only the low word.
	t.Run("lr-d-sc-w-subset-succeeds", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0x1122334455667788)
		st.X[3] = 0xaabbccdd
		run(t, st, bus,
			encodeAmo(0x02, 3, 1, 2, 0), // lr.d x1, (x2)
			encodeAmo(0x03, 2, 1, 2, 3), // sc.w x1, x3, (x2)
		)
		if st.X[1] != 0 {
			t.Fatalf("sc.w after lr.d: rd = %d, want 0", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x11223344aabbccdd {
			t.Fatalf("sc.w after lr.d: mem = %#x", got)
		}
	})

	// An AMO to the reserved bytes is a store and kills the reservation.
	t.Run("lr-amo-same-address-then-sc-fails", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0x0f0f0f0f0f0f0f0f)
		st.X[4] = 1
		st.X[3] = 0x7777777788888888
		run(t, st, bus,
			encodeAmo(0x02, 3, 1, 2, 0), // lr.d x1, (x2)
			encodeAmo(0x00, 3, 5, 2, 4), // amoadd.d x5, x4, (x2)
			encodeAmo(0x03, 3, 1, 2, 3), // sc.d x1, x3, (x2)
		)
		if st.X[1] != 1 {
			t.Fatalf("sc after amo: rd = %d, want 1", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x0f0f0f0f0f0f0f10 {
			t.Fatalf("sc after amo: mem = %#x", got)
		}
	})

	// An FP store to the reserved bytes is a store too and kills the reservation.
	t.Run("lr-fp-store-same-address-then-sc-fails", func(t *testing.T) {
		st, bus := newState()
		bus.Write(addr, 8, 0x1111111122222222)
		st.F[0] = 0x0123456789abcdef
		run(t, st, bus,
			encodeAmo(0x02, 3, 1, 2, 0), // lr.d x1, (x2)
			0x00013027,                  // fsd f0, 0(x2)
		)
		if got, _ := bus.Read(addr, 8); got != 0x0123456789abcdef {
			t.Fatalf("fsd: mem = %#x", got)
		}
		st.X[3] = 0x7777777788888888
		run(t, st, bus, encodeAmo(0x03, 3, 1, 2, 3)) // sc.d
		if st.X[1] != 1 {
			t.Fatalf("sc after fp store: rd = %d, want 1", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x0123456789abcdef {
			t.Fatalf("sc after fp store: mem = %#x", got)
		}
	})

	// Trap entry breaks the sequence: an ebreak between the LR and the SC
	// invalidates the reservation.
	t.Run("trap-between-lr-and-sc-fails", func(t *testing.T) {
		st, bus := newState()
		st.CSR[CsrMtvec] = 0x1000
		bus.Write(addr, 8, 0x1000000020000000)
		st.X[3] = 0x99999999aaaaaaaa
		run(t, st, bus, encodeAmo(0x02, 3, 1, 2, 0)) // lr.d
		in, err := Decode(st.PC, 0x00100073)         // ebreak
		if err != nil {
			t.Fatalf("decode ebreak: %v", err)
		}
		if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseBreakpoint {
			t.Fatalf("ebreak: trap = %+v", tr)
		} else {
			EnterTrap(st, tr.Cause, tr.Tval)
		}
		run(t, st, bus, encodeAmo(0x03, 3, 1, 2, 3)) // sc.d at mtvec
		if st.X[1] != 1 {
			t.Fatalf("sc after trap: rd = %d, want 1", st.X[1])
		}
		if got, _ := bus.Read(addr, 8); got != 0x1000000020000000 {
			t.Fatalf("sc after trap wrote memory: %#x", got)
		}
	})
}

func TestExecBranch(t *testing.T) {
	bus := &testBus{}
	type c struct {
		name string
		w    uint32
		a, b uint64
		take bool
	}
	// encodeB(op, f3, rs1, rs2, imm) with imm=8
	b := func(f3 uint32) uint32 {
		return 0x63 | f3<<12 | 2<<15 | 3<<20 | (8>>1&0xf)<<8
	}
	cases := []c{
		{"beq", b(0), 1, 1, true},
		{"beq", b(0), 1, 2, false},
		{"bne", b(1), 1, 2, true},
		{"blt", b(4), ^uint64(0), 1, true},
		{"blt", b(4), 1, ^uint64(0), false},
		{"bge", b(5), 1, ^uint64(0), true},
		{"bltu", b(6), 1, ^uint64(0), true},
		{"bgeu", b(7), ^uint64(0), 1, true},
	}
	for _, tc := range cases {
		st := NewState(0x4000)
		st.X[2], st.X[3] = tc.a, tc.b
		run(t, st, bus, tc.w)
		want := uint64(0x4004)
		if tc.take {
			want = 0x4008
		}
		if st.PC != want {
			t.Errorf("%s(%#x,%#x): pc = %#x, want %#x", tc.name, tc.a, tc.b,
				st.PC, want)
		}
	}
}

func TestExecCsrAndTraps(t *testing.T) {
	bus := &testBus{}
	st := NewState(0)
	// csrrw a0, mstatus, a1
	st.X[11] = 0xffffffffffffffff
	run(t, st, bus, 0x30059573)
	if st.X[10] != 0 {
		t.Errorf("mstatus old = %#x", st.X[10])
	}
	if st.CSR[CsrMstatus]&MstatusMIE == 0 {
		t.Error("mstatus.MIE not set by csrrw")
	}
	// csrrs a0, 0x7d0 (unimplemented) -> illegal trap
	in, err := Decode(0, 0x7d002573)
	if err != nil {
		t.Fatal(err)
	}
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseIllegal {
		t.Errorf("unimplemented CSR should trap illegal, got %+v", tr)
	}
	// ecall
	in, _ = Decode(0, 0x00000073)
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseEcallM {
		t.Errorf("ecall should trap, got %+v", tr)
	}
	// ebreak
	in, _ = Decode(0, 0x00100073)
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseBreakpoint {
		t.Errorf("ebreak should trap, got %+v", tr)
	}
	// misaligned load: lw a0, 2(zero) traps when mxstatus.MM=0
	st.CSR[CsrMxstatus] = 0
	in, _ = Decode(0, encodeI(0x03, 10, 2, 0, 2))
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseLoadMisalign {
		t.Errorf("misaligned load should trap, got %+v", tr)
	}
	// misaligned store: sw a0, 1(zero) traps when mxstatus.MM=0
	in, _ = Decode(0, 0x00a01023|1<<7)
	if _, tr := Exec(st, in, bus); tr == nil || tr.Cause != CauseStoreMisalign {
		t.Errorf("misaligned store should trap, got %+v", tr)
	}
	// with mxstatus.MM=1 (reset value) the access is split byte-by-byte
	st.CSR[CsrMxstatus] = MxstatusMM
	bus.mem[0x1000], bus.mem[0x1001], bus.mem[0x1002], bus.mem[0x1003] = 0x11, 0x22, 0x33, 0x44
	st.X[5] = 0x1000
	in, _ = Decode(0, encodeI(0x03, 10, 2, 5, 2)) // lw a0, 2(a0)
	if _, tr := Exec(st, in, bus); tr != nil {
		t.Errorf("misaligned load with MM=1 trapped: %+v", tr)
	}
	if st.X[10] != 0x4433 {
		t.Errorf("misaligned load with MM=1 = %#x", st.X[10])
	}
	// mret returns to mepc
	st.CSR[CsrMepc] = 0x900
	st.CSR[CsrMstatus] = MstatusMPIE
	in, _ = Decode(0, 0x30200073)
	next, tr := Exec(st, in, bus)
	if tr != nil || next != 0x900 {
		t.Errorf("mret next = %#x trap=%+v", next, tr)
	}
	if st.CSR[CsrMstatus]&MstatusMIE == 0 {
		t.Error("mret did not restore MIE from MPIE")
	}
}

func TestExecJumps(t *testing.T) {
	bus := &testBus{}
	st := NewState(0x100)
	run(t, st, bus, 0x008000ef) // jal ra, +8
	if st.PC != 0x108 || st.X[1] != 0x104 {
		t.Fatalf("jal: pc=%#x ra=%#x", st.PC, st.X[1])
	}
	st.X[5] = 0x200
	run(t, st, bus, encodeI(0x67, 0, 0, 5, 0x10)) // jalr x0, 16(a0=x5)
	if st.PC != 0x210 {
		t.Fatalf("jalr: pc=%#x", st.PC)
	}
}
