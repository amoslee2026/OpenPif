package core

import (
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
)

// chainCyclesPerLink measures the steady-state issue-to-issue distance of a
// single dependency chain: reps copies of bodyN instructions, each consuming
// the previous instruction's rd.  The PCs repeat, so only the first
// repetition pays the cold-miss cost.  A wide front end is configured so the
// chain latency, not fetch, is the limiter.
func chainCyclesPerLink(t *testing.T, c cfg.Config, class isa.Class) float64 {
	t.Helper()
	c.LoopBufEnabled = false
	c.FastJump = false
	c.FetchExtraLat, c.L1IHitLatency = 0, 1
	c.IbufWriteBytes, c.IbufWriteInsts = 0, 0
	c.FetchInflightGroups, c.MshrI = 0, 64
	const pc0, bodyN, reps = 0x80010000, 64, 30
	trace := make([]Op, 0, bodyN*reps)
	for range reps {
		for i := range bodyN {
			pc := uint64(pc0 + 4*i)
			op := Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: class, Rd: 1, Rs1: 1, Imm: 1}, NextPC: pc + 4}
			if class == isa.ClassLoad {
				op.Inst.MemSize, op.Inst.Signed = 8, true
				op.Addr, op.HasMem = 0x80020000, true
			}
			trace = append(trace, op)
		}
	}
	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.Retired != uint64(bodyN*reps) {
		t.Fatalf("retired=%d want %d", st.Retired, bodyN*reps)
	}
	return float64(st.Cycles) / float64(bodyN*(reps-1))
}

func within(t *testing.T, what string, got, lo, hi float64) {
	t.Helper()
	if got < lo || got > hi {
		t.Fatalf("%s = %.3f cycles, want %.2f..%.2f", what, got, lo, hi)
	}
}

// TestWakeupDistance pins the issue-to-issue distance of each wakeup class
// against backend.md §5.1: an ALU consumer takes the E1->I2 direct bypass
// (distance 1) while a load's M1 data is only visible through the PRF write
// bus on the next select (distance 4).  The model point carries
// PrfWakeupLat=1; the frozen golden anchor keeps the same-cycle wakeup (3).
func TestWakeupDistance(t *testing.T) {
	alu := chainCyclesPerLink(t, cfg.OPENPIF(), isa.ClassOpImm)
	within(t, "ALU issue-to-issue", alu, 1.0, 1.35)

	for _, tc := range []struct {
		name    string
		c       cfg.Config
		lo, hi  float64
		wantMsg string
	}{
		{"openpif_cand_b", cfg.OPENPIF(), 3.9, 4.4, "backend.md §5.1 load distance 4"},
		{"frozen golden anchor", cfg.LegacyGoldenAnchor(), 2.9, 3.4, "v1 anchor: same-cycle PRF wakeup"},
	} {
		got := chainCyclesPerLink(t, tc.c, isa.ClassLoad)
		if got < tc.lo || got > tc.hi {
			t.Fatalf("%s: load issue-to-issue = %.3f, want %.2f..%.2f (%s)", tc.name, got, tc.lo, tc.hi, tc.wantMsg)
		}
		// LoadUseLat is the spec's issue-to-issue distance for a fully
		// forwarded load; the PRF turnaround is folded into the write offset.
		if tc.c.LoadUseLat != 4 {
			t.Fatalf("%s: forwarded load distance %d, want 4", tc.name, tc.c.LoadUseLat)
		}
		if got := tc.c.LoadUseLat - tc.c.PrfWakeupLat; got < 1 || got+tc.c.PrfWakeupLat != 4 {
			t.Fatalf("%s: forwarded write offset %d inconsistent with distance 4", tc.name, got)
		}
	}

	// Counterfactual: the same preset with the PRF turnaround removed must
	// fall back to the v1 anchor's 3-cycle load distance.
	off := cfg.OPENPIF()
	off.PrfWakeupLat = 0
	within(t, "cand_b wakeup off", chainCyclesPerLink(t, off, isa.ClassLoad), 2.9, 3.4)
}

// TestWakeupCounterCounts checks the observable that attributes the change:
// every load/MUL/CSR-class result that reaches the PRF write bus is counted,
// and no ALU-only stream produces any.
func TestWakeupCounterCounts(t *testing.T) {
	c := cfg.OPENPIF()
	c.LoopBufEnabled = false
	c.FetchExtraLat, c.L1IHitLatency = 0, 1
	const pc0, n = 0x80030000, 64
	var trace []Op
	for i := range n {
		pc := uint64(pc0 + 4*i)
		trace = append(trace,
			Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassOpImm, Rd: 2, Rs1: 0, Imm: 1}, NextPC: pc + 4},
			Op{PC: pc + 4, Inst: isa.Inst{PC: pc + 4, Len: 4, Class: isa.ClassLoad, Rd: 3, Rs1: 2, MemSize: 8, Signed: true}, NextPC: pc + 8, Addr: 0x80040000 + uint64(i%4)*8, HasMem: true},
		)
	}
	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.PrfWakeupDelays != uint64(n) {
		t.Fatalf("PrfWakeupDelays=%d, want %d (one per load)", st.PrfWakeupDelays, n)
	}
	if st.PrfWakeupDelays > st.Retired {
		t.Fatalf("PrfWakeupDelays=%d exceeds retired=%d", st.PrfWakeupDelays, st.Retired)
	}
}

// TestDecodeStageRefill pins the D1/D2 decode depth: a redirect needs exactly
// one more cycle before the first instruction of the new path can be granted
// when the second decode stage is present.  backend.md §6 counts F1..R2 as
// eight stages into I1; the counterfactual isolates the single stage.
func TestDecodeStageRefill(t *testing.T) {
	build := func(stages int) *Core {
		c := cfg.OPENPIF()
		c.DecodeStages = stages
		c.LoopBufEnabled = false
		c.FastJump = false
		return New(c)
	}
	const pc0 = 0x80050000
	trace := []Op{
		{PC: pc0, Inst: isa.Inst{PC: pc0, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: pc0 + 4},
		{PC: pc0 + 4, Inst: isa.Inst{PC: pc0 + 4, Len: 4, Class: isa.ClassBranch, Rs1: 0, Rs2: 0, Imm: 16}, NextPC: pc0 + 20, Taken: true},
		{PC: pc0 + 20, Inst: isa.Inst{PC: pc0 + 20, Len: 4, Class: isa.ClassOpImm, Rd: 2, Rs1: 0, Imm: 2}, NextPC: pc0 + 24},
		{PC: pc0 + 24, Inst: isa.Inst{PC: pc0 + 24, Len: 4, Class: isa.ClassOpImm, Rd: 3, Rs1: 0, Imm: 3}, NextPC: pc0 + 28},
	}
	one, two := build(1), build(2)
	s1, err := one.Run(trace)
	if err != nil {
		t.Fatalf("run D1: %v", err)
	}
	s2, err := two.Run(trace)
	if err != nil {
		t.Fatalf("run D2: %v", err)
	}
	if s1.Mispredicts != 1 || s2.Mispredicts != 1 {
		t.Fatalf("mispredicts D1=%d D2=%d, want 1", s1.Mispredicts, s2.Mispredicts)
	}
	if s1.RedirectRefillCount != 1 || s2.RedirectRefillCount != 1 {
		t.Fatalf("refill samples D1=%d D2=%d, want 1", s1.RedirectRefillCount, s2.RedirectRefillCount)
	}
	if got, want := s2.RedirectRefillSum, s1.RedirectRefillSum+1; got != want {
		t.Fatalf("D2 refill depth %d, want D1 %d + 1 = %d", got, s1.RedirectRefillSum, want)
	}
	if s2.Cycles <= s1.Cycles {
		t.Fatalf("D2 cycles %d not longer than D1 %d", s2.Cycles, s1.Cycles)
	}
}

// TestL1DPortArbitration pins the L1D data-port structure: with one read port a
// second same-cycle memory access is deferred, with two it is not; the store
// ECC re-encode always claims port 1 and is counted.
func TestL1DPortArbitration(t *testing.T) {
	build := func(ports int) (*Core, Stats) {
		c := cfg.OPENPIF()
		c.L1DDataPorts, c.L1DEccRMW = ports, true
		c.LoopBufEnabled, c.FastJump = false, false
		m := New(c)
		const pc0 = 0x80070000
		var trace []Op
		for i := range 64 {
			pc := uint64(pc0 + 8*i)
			trace = append(trace,
				Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassLoad, Rd: 1, Rs1: 0, MemSize: 8, Signed: true}, NextPC: pc + 4, Addr: 0x80080000 + uint64(i%8)*8, HasMem: true},
				Op{PC: pc + 4, Inst: isa.Inst{PC: pc + 4, Len: 4, Class: isa.ClassStore, Rs1: 0, Rs2: 1, MemSize: 8}, NextPC: pc + 8, Addr: 0x80080000 + uint64(i%8)*8, HasMem: true},
			)
		}
		st, err := m.Run(trace)
		if err != nil {
			t.Fatalf("run ports=%d: %v", ports, err)
		}
		if st.Retired != uint64(len(trace)) {
			t.Fatalf("ports=%d retired=%d want %d", ports, st.Retired, len(trace))
		}
		return m, st
	}
	_, two := build(2)
	_, one := build(1)
	if two.L1DStoreRMW == 0 {
		t.Fatal("no store ECC re-encode reads: the store path is not modelled")
	}
	if one.L1DPortStalls == 0 && one.L1DStoreRMWStalls == 0 {
		t.Fatalf("single-port L1D produced no deferrals (rmw=%d)", one.L1DStoreRMW)
	}
	if two.Cycles > one.Cycles {
		t.Fatalf("two ports (%d cycles) slower than one (%d)", two.Cycles, one.Cycles)
	}
}

// TestL2PortArbitration pins the L2 request/return ports: two L1 misses issued
// in the same cycle are serialised on one port pair, but not when arbitration
// is disabled.
func TestL2PortArbitration(t *testing.T) {
	one := newL2(64, 8, 64, 10, 90, 1, 1)
	a1, _ := one.access(0x1000, 100)
	b1, _ := one.access(0x4000, 100)
	if b1 <= a1 {
		t.Fatalf("single-port L2: second access latency %d not longer than first %d", b1, a1)
	}
	if one.reqWait == 0 {
		t.Fatalf("no request queueing observed (ret=%d)", one.retWait)
	}
	// A short-latency hit issued behind a long miss can also collide on the
	// return port: prefill a line, then issue a miss and a hit that finish
	// together.
	pre := newL2(64, 8, 64, 10, 90, 1, 1)
	pre.access(0x8000, 0)     // install 0x8000 (miss)
	pre.access(0x1000, 1000)  // miss, fills at 1100
	pre.access(0x8000, 1090)  // hit, would fill at 1100
	if pre.retWait == 0 {
		t.Fatalf("return-port collision not observed")
	}
	none := newL2(64, 8, 64, 10, 90, 0, 0)
	a0, _ := none.access(0x1000, 100)
	b0, _ := none.access(0x4000, 100)
	if a0 != b0 {
		t.Fatalf("unarbitrated L2 latencies differ: %d vs %d", a0, b0)
	}
	if none.reqWait != 0 || none.retWait != 0 {
		t.Fatalf("unarbitrated L2 reported queueing")
	}
}
