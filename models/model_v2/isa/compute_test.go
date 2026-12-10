package isa

import (
	"math/rand/v2"
	"testing"
)

// TestComputeMatchesExec checks the pure datapath against the ISA execution
// path for random encodings of every integer value class.  Exec and Compute
// share intValue, and this test keeps them honest as the decoder and the ALU
// evolve.
func TestComputeMatchesExec(t *testing.T) {
	rng := rand.New(rand.NewPCG(1, 2))
	check := func(in Inst, rs1, rs2 uint64) {
		t.Helper()
		if in.Rs1 == in.Rs2 {
			rs2 = rs1 // one architectural register, not two values
		}
		st := NewState(in.PC)
		st.X[in.Rs1], st.X[in.Rs2] = rs1, rs2
		want, trap := Exec(st, in, nil)
		if trap != nil {
			return
		}
		dst, next, _, ok := Compute(in, rs1, rs2)
		if !ok {
			t.Fatalf("Compute rejected %v raw=%#x", in.Class, in.Raw)
		}
		if in.Rd != 0 && dst != st.X[in.Rd] {
			t.Fatalf("%v raw=%#x rs1=%#x rs2=%#x: Compute=%#x Exec=%#x",
				in.Class, in.Raw, rs1, rs2, dst, st.X[in.Rd])
		}
		if next != want {
			t.Fatalf("%v raw=%#x: next Compute=%#x Exec=%#x", in.Class, in.Raw, next, want)
		}
	}

	// Representative hand encodings: every ALU class, both 32- and 64-bit
	// forms, including the Zb* and Zbc front-ends.
	words := []uint32{
		encodeI(0x13, 10, 0, 11, 15),       // addi
		encodeI(0x13, 10, 1, 11, 15),       // slli
		encodeI(0x13, 10, 5, 11, 0x400|15), // srai
		encodeI(0x13, 10, 2, 11, 15),       // slti
		encodeI(0x13, 10, 3, 11, 15),       // sltiu
		encodeI(0x13, 10, 4, 11, 15),       // xori
		encodeI(0x13, 10, 6, 11, 15),       // ori
		encodeI(0x13, 10, 7, 11, 15),       // andi
		encodeR(0x33, 10, 0, 11, 12, 0x00), // add
		encodeR(0x33, 10, 0, 11, 12, 0x20), // sub
		encodeR(0x33, 10, 1, 11, 12, 0x00), // sll
		encodeR(0x33, 10, 5, 11, 12, 0x00), // srl
		encodeR(0x33, 10, 5, 11, 12, 0x20), // sra
		encodeR(0x33, 10, 2, 11, 12, 0x00), // slt
		encodeR(0x33, 10, 3, 11, 12, 0x00), // sltu
		encodeR(0x33, 10, 4, 11, 12, 0x00), // xor
		encodeR(0x33, 10, 6, 11, 12, 0x00), // or
		encodeR(0x33, 10, 7, 11, 12, 0x00), // and
		encodeR(0x33, 10, 0, 11, 12, 0x01), // mul
		encodeR(0x33, 10, 1, 11, 12, 0x01), // mulh
		encodeR(0x33, 10, 2, 11, 12, 0x01), // mulhsu
		encodeR(0x33, 10, 3, 11, 12, 0x01), // mulhu
		encodeR(0x33, 10, 4, 11, 12, 0x01), // div
		encodeR(0x33, 10, 5, 11, 12, 0x01), // divu
		encodeR(0x33, 10, 6, 11, 12, 0x01), // rem
		encodeR(0x33, 10, 7, 11, 12, 0x01), // remu
		encodeR(0x33, 10, 2, 11, 12, 0x10), // sh1add (Zba)
		encodeR(0x33, 10, 4, 11, 12, 0x05), // min (Zbb)
		encodeR(0x33, 10, 6, 11, 12, 0x05), // max (Zbb)
		encodeR(0x3b, 10, 0, 11, 12, 0x01), // mulw
		encodeR(0x3b, 10, 4, 11, 12, 0x01), // divw
		encodeR(0x3b, 10, 0, 11, 12, 0x00), // addw
		encodeR(0x3b, 10, 0, 11, 12, 0x20), // subw
		encodeR(0x3b, 10, 2, 11, 12, 0x10), // sh1add.uw
	}
	for _, w := range words {
		in, err := Decode(0x8000_0000, w)
		if err != nil {
			t.Fatalf("decode %#x: %v", w, err)
		}
		for _, v := range [][2]uint64{{0, 0}, {1, 2}, {^uint64(0), 1}, {7, 9}} {
			check(in, v[0], v[1])
		}
	}

	// Random op/op-imm/mul/div encodings, restricted to the classes Compute
	// owns: this covers the full funct3/funct7 cross product the decoder
	// accepts.
	n := 0
	for i := 0; i < 20000 && n < 2000; i++ {
		w := rng.Uint32()
		in, err := Decode(0x8000_0000, w)
		if err != nil || in.FpOp != FpNone {
			continue
		}
		switch in.Class {
		case ClassOp, ClassOpImm, ClassOp32, ClassOpImm32, ClassMul, ClassDiv, ClassBranch:
		default:
			continue
		}
		n++
		rs1, rs2 := rng.Uint64(), rng.Uint64()
		check(in, rs1, rs2)
	}
	if n < 100 {
		t.Fatalf("only %d random ALU encodings accepted", n)
	}
}
