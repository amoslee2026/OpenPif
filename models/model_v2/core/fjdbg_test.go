package core

import (
	"fmt"
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
)

func TestDbgFJ(t *testing.T) {
	c := cfg.OPENPIF()
	const body uint64 = 0x80007000
	alu := func(pc uint64) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: pc + 4}
	}
	br := func(pc, next uint64, taken bool) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassBranch, Rs1: 0, Rs2: 0, Imm: -12},
			NextPC: next, Taken: taken}
	}
	exit := body + 0x100
	trace := []Op{
		br(body, body+4, false), alu(body + 4), alu(body + 8), br(body+12, body, true),
		br(body, body+4, false), alu(body + 4), alu(body + 8), br(body+12, body, true),
		br(body, exit, true), alu(exit),
	}
	m := New(c)
	m.FastJumpCover = true
	st, _ := m.Run(trace)
	fmt.Printf("cycles=%d loopfills=%d loopserved=%d hits=%d fj=%d in=%d cross=%d misp=%d\n",
		st.Cycles, st.LoopFills, st.LoopServed, st.LoopHits, st.FastJumps, st.FastJumpIn, st.FastJumpCross, st.Mispredicts)
	for i := range trace {
		if m.fjCover[i] {
			fmt.Printf("cover[%d] pc=%#x next=%#x\n", i, trace[i].PC, trace[i].NextPC)
		}
	}
}
