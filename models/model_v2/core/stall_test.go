package core

import (
	"fmt"
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
)

// stallProg builds a straight-line trace of n dependent or independent ALU ops.
func stallProg(pc0 uint64, n int, dep bool) []Op {
	out := make([]Op, 0, n)
	for i := range n {
		pc := pc0 + 4*uint64(i)
		src := uint8(0)
		if dep {
			src = 1
		}
		out = append(out, Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: src, Imm: 1}, NextPC: pc + 4})
	}
	return out
}

// TestStallInvariant checks that every cycle is either an issue cycle or
// charged to exactly one primary cause, and that a cause's primary count never
// exceeds its overlap count.
func TestStallInvariant(t *testing.T) {
	for _, tracen := range []int{64, 400} {
		c := cfg.OPENPIF()
		m := New(c)
		st, err := m.Run(stallProg(0x800A0000, tracen, true))
		if err != nil {
			t.Fatalf("run: %v", err)
		}
		sb := st.Stall
		if sb.IssueCycles+sb.StalledCycles != st.Cycles {
			t.Fatalf("%d uops: issue %d + stalled %d != cycles %d",
				tracen, sb.IssueCycles, sb.StalledCycles, st.Cycles)
		}
		var primary uint64
		for i := range sb.Primary {
			primary += sb.Primary[i]
			if sb.Primary[i] > sb.Overlap[i] {
				t.Fatalf("cause %v primary %d > overlap %d", StallCause(i), sb.Primary[i], sb.Overlap[i])
			}
		}
		if primary != sb.StalledCycles {
			t.Fatalf("primary total %d != stalled %d", primary, sb.StalledCycles)
		}
	}
}

// TestStallCausesDirected triggers individual attribution buckets with
// configurations and streams that can only stress that structure.
func TestStallCausesDirected(t *testing.T) {
	dir := func(mut func(*cfg.Config), trace []Op) StallStats {
		c := cfg.OPENPIF()
		mut(&c)
		m := New(c)
		st, err := m.Run(trace)
		if err != nil {
			t.Fatalf("run: %v", err)
		}
		return st.Stall
	}
	report := func(tag string, sb StallStats) {
		var s string
		for i := 1; i < int(StallCauseCount); i++ {
			if sb.Primary[i] > 0 || sb.Overlap[i] > 0 {
				s += fmt.Sprintf(" %s=%d/%d", StallCause(i), sb.Primary[i], sb.Overlap[i])
			}
		}
		t.Logf("%s:%s", tag, s)
	}

	// load_use: every op consumes the previous load's value.
	loads := make([]Op, 0, 64)
	for i := range 64 {
		pc := 0x800B0000 + 4*uint64(i)
		loads = append(loads, Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassLoad, Rd: 1, Rs1: 1, MemSize: 8, Signed: true},
			NextPC: pc + 4, Addr: 0x800C0000 + uint64(i%4)*8, HasMem: true})
	}
	sbLoads := dir(func(*cfg.Config) {}, loads)
	report("loads", sbLoads)
	if sb := sbLoads; sb.Primary[StallLoadUse] == 0 && sb.Overlap[StallLoadUse] == 0 {
		t.Errorf("load-use chain produced no load_use attribution")
	}

	// branch_flush: a cold taken branch mispredicts and bubbles the front end.
	br := []Op{
		{PC: 0x800D0000, Inst: isa.Inst{PC: 0x800D0000, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: 0x800D0004},
		{PC: 0x800D0004, Inst: isa.Inst{PC: 0x800D0004, Len: 4, Class: isa.ClassBranch, Rs1: 0, Rs2: 0, Imm: 16}, NextPC: 0x800D0014, Taken: true},
		{PC: 0x800D0014, Inst: isa.Inst{PC: 0x800D0014, Len: 4, Class: isa.ClassOpImm, Rd: 2, Rs1: 0, Imm: 2}, NextPC: 0x800D0018},
	}
	sbBr := dir(func(*cfg.Config) {}, br)
	report("br", sbBr)
	if sb := sbBr; sb.Overlap[StallBranchFlush] == 0 {
		t.Errorf("mispredicting branch produced no branch_flush attribution")
	}

	// prf_read: a single read port cannot feed a 6-wide ALU stream.
	sbPrf := dir(func(c *cfg.Config) { c.PrfIntReadPorts = 1 }, aluTrace(60, isa.ClassOpImm))
	report("prfrd", sbPrf)
	if sb := sbPrf; sb.Overlap[StallPrfRead] == 0 {
		t.Errorf("single PRF read port produced no prf_read attribution")
	}

	// prf_write: one write port with many completions in flight.
	sbPrfW := dir(func(c *cfg.Config) { c.PrfIntWritePorts = 1 }, stallProg(0x800F0000, 64, false))
	report("prfwr", sbPrfW)
	if sb := sbPrfW; sb.Overlap[StallPrfWrite] == 0 {
		t.Errorf("single PRF write port produced no prf_write attribution")
	}

	// l1d_rmw: one data port makes stores contend with loads.
	mix := make([]Op, 0, 64)
	for i := range 32 {
		pc := 0x80100000 + 8*uint64(i)
		mix = append(mix,
			Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassLoad, Rd: 1, Rs1: 0, MemSize: 8, Signed: true}, NextPC: pc + 4, Addr: 0x80110000 + uint64(i%4)*8, HasMem: true},
			Op{PC: pc + 4, Inst: isa.Inst{PC: pc + 4, Len: 4, Class: isa.ClassStore, Rs1: 0, Rs2: 1, MemSize: 8}, NextPC: pc + 8, Addr: 0x80110000 + uint64(i%4)*8, HasMem: true},
		)
	}
	sbMix := dir(func(c *cfg.Config) { c.L1DDataPorts = 1 }, mix)
	report("mix", sbMix)
	if sb := sbMix; sb.Overlap[StallL1DRMW] == 0 && sb.Overlap[StallL1DPort] == 0 {
		t.Errorf("single L1D data port produced no l1d_port/l1d_rmw attribution")
	}

	// l2_port: one request port with two misses in the same cycle.
	misses := stallProg(0x80120000, 8, false)
	for i := range misses {
		misses[i].Inst.Class = isa.ClassLoad
		misses[i].Inst.MemSize, misses[i].Inst.Signed = 8, true
		misses[i].Addr, misses[i].HasMem = 0x80130000+uint64(i)*64, true
	}
	sbL2 := dir(func(c *cfg.Config) { c.L2ReqPorts, c.L2RetPorts = 1, 1 }, misses)
	report("l2", sbL2)
	if sb := sbL2; sb.Overlap[StallL2Port] == 0 {
		t.Errorf("one L2 request port produced no l2_port attribution")
	}

	// mshr_full: one L1D MSHR with two misses.
	sbMs := dir(func(c *cfg.Config) { c.MshrD = 1 }, misses)
	report("mshr", sbMs)
	if sb := sbMs; sb.Overlap[StallMshrFull] == 0 {
		t.Errorf("single MSHR produced no mshr_full attribution")
	}
}
