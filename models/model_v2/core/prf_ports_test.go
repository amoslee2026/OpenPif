package core

import (
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
)

// aluTrace returns n independent single-source ALU writes (addi rd, x0, imm).
// x0 is always ready, so only the issue-port/read-port structure bounds the
// group; each uop writes one int PRF entry.
func aluTrace(n int, class isa.Class) []Op {
	tr := make([]Op, n)
	for i := range n {
		pc := uint64(0x80000000 + 4*i)
		tr[i] = Op{
			PC: pc,
			Inst: isa.Inst{
				PC: pc, Len: 4, Class: class,
				Rd: uint8(1 + i%31), Rs1: 0, Rs2: 0, Imm: 1,
			},
		}
	}
	return tr
}

func runPRFTrace(t *testing.T, c cfg.Config, trace []Op) Stats {
	t.Helper()
	if err := c.Validate(); err != nil {
		t.Fatalf("cfg invalid: %v", err)
	}
	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	return st
}

// TestPrfReadPortsBoundIssueStream pins the structural read-port limit: a
// 6-wide dispatch stream on a 1R int PRF can issue one single-source uop per
// cycle, while the RTL 14R array issues the whole group.
func TestPrfReadPortsBoundIssueStream(t *testing.T) {
	narrow := cfg.Default()
	narrow.PrfIntReadPorts = 1
	narrow.PrfIntWritePorts = 8
	wide := cfg.Default()

	trace := aluTrace(60, isa.ClassOpImm)
	sn := runPRFTrace(t, narrow, trace)
	sw := runPRFTrace(t, wide, trace)

	if sn.Retired != uint64(len(trace)) || sw.Retired != uint64(len(trace)) {
		t.Fatalf("retired %d/%d, want %d", sn.Retired, sw.Retired, len(trace))
	}
	if sn.PrfReadStalls == 0 {
		t.Fatal("1R: no read-port stall recorded")
	}
	if sw.PrfReadStalls != 0 {
		t.Fatalf("14R: %d read-port stalls, want 0", sw.PrfReadStalls)
	}
	// 1R can never grant two uops in one cycle.
	for g := 2; g < len(sn.IssueHist); g++ {
		if sn.IssueHist[g] != 0 {
			t.Fatalf("1R issued %d uops in one cycle (%d times)", g, sn.IssueHist[g])
		}
	}
	if sn.Cycles <= sw.Cycles {
		t.Fatalf("1R cycles=%d not above 14R cycles=%d", sn.Cycles, sw.Cycles)
	}
}

// TestPrfTwoSourceNeedsTwoPorts pins that a 2-source uop consumes two read
// ports: with 2R only one such uop can issue per cycle, while 14R lets the
// group through.
func TestPrfTwoSourceNeedsTwoPorts(t *testing.T) {
	two := cfg.Default()
	two.PrfIntReadPorts = 2
	wide := cfg.Default()

	trace := aluTrace(60, isa.ClassOp) // add rd, x0, x0 -> 2 sources
	s2 := runPRFTrace(t, two, trace)
	sw := runPRFTrace(t, wide, trace)
	if s2.PrfReadStalls == 0 || sw.PrfReadStalls != 0 {
		t.Fatalf("read stalls 2R=%d 14R=%d, want >0 and 0", s2.PrfReadStalls, sw.PrfReadStalls)
	}
	for g := 2; g < len(s2.IssueHist); g++ {
		if s2.IssueHist[g] != 0 {
			t.Fatalf("2R issued %d two-source uops in one cycle", g)
		}
	}
	if s2.Cycles <= sw.Cycles {
		t.Fatalf("2R cycles=%d not above 14R cycles=%d", s2.Cycles, sw.Cycles)
	}
}

// TestPrfWritePortsQueueResults pins that a narrow write port defers
// writebacks instead of dropping them: every uop still retires, and the
// deferral is reported as a write-port stall.
func TestPrfWritePortsQueueResults(t *testing.T) {
	narrow := cfg.Default()
	narrow.PrfIntWritePorts = 1
	wide := cfg.Default()

	trace := aluTrace(60, isa.ClassOpImm)
	sn := runPRFTrace(t, narrow, trace)
	sw := runPRFTrace(t, wide, trace)

	if sn.Retired != uint64(len(trace)) || sw.Retired != uint64(len(trace)) {
		t.Fatalf("dropped a write: retired %d/%d, want %d", sn.Retired, sw.Retired, len(trace))
	}
	if sn.PrfWriteStalls == 0 {
		t.Fatal("1W: no write-port stall recorded")
	}
	if sw.PrfWriteStalls != 0 {
		t.Fatalf("8W: %d write-port stalls, want 0", sw.PrfWriteStalls)
	}
	if sn.Cycles <= sw.Cycles {
		t.Fatalf("1W cycles=%d not above 8W cycles=%d", sn.Cycles, sw.Cycles)
	}
}

// TestPrfRTLDefaults pins the RTL contract values on every preset and checks
// that the contract port count is inert on a single-instruction trace: the
// pre-port model is reproduced exactly.
func TestPrfRTLDefaults(t *testing.T) {
	names := []string{"openpif_cand_b", "openpif"}
	for _, name := range names {
		c, err := cfg.ByName(name)
		if err != nil {
			t.Fatal(err)
		}
		if c.PrfIntReadPorts != 14 || c.PrfIntWritePorts != 8 ||
			c.PrfFpReadPorts != 2 || c.PrfFpWritePorts != 2 {
			t.Fatalf("%s ports %dR%dW/%dR%dW, want 14R8W/2R2W",
				name, c.PrfIntReadPorts, c.PrfIntWritePorts,
				c.PrfFpReadPorts, c.PrfFpWritePorts)
		}
		if err := c.Validate(); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}

	rtl := cfg.Default()
	unlimited := cfg.Default()
	unlimited.PrfIntReadPorts = 2 * (cfg.MaxIssuePorts + 2)
	unlimited.PrfIntWritePorts = 32
	unlimited.PrfFpReadPorts = 2 * (cfg.MaxIssuePorts + 2)
	unlimited.PrfFpWritePorts = 8

	trace := []Op{{
		PC:   0x80000000,
		Inst: isa.Inst{PC: 0x80000000, Len: 4, Class: isa.ClassOpImm, Rd: 1, Imm: 1},
	}}
	sr := runPRFTrace(t, rtl, trace)
	su := runPRFTrace(t, unlimited, trace)
	if sr.Cycles != su.Cycles || sr.Retired != su.Retired {
		t.Fatalf("RTL ports changed the single-instruction run: %d cyc/%d ret vs %d/%d",
			sr.Cycles, sr.Retired, su.Cycles, su.Retired)
	}
	if sr.PrfReadStalls != 0 || sr.PrfWriteStalls != 0 {
		t.Fatalf("single instruction stalled on ports: R=%d W=%d",
			sr.PrfReadStalls, sr.PrfWriteStalls)
	}
}

// TestPrfPortValidation rejects port geometries that cannot describe a
// working register file.
func TestPrfPortValidation(t *testing.T) {
	if err := cfg.Default().Validate(); err != nil {
		t.Fatalf("default config invalid: %v", err)
	}
	bad := []struct {
		name string
		set  func(*cfg.Config)
	}{
		{"zero int read port", func(c *cfg.Config) { c.PrfIntReadPorts = 0 }},
		{"negative int read port", func(c *cfg.Config) { c.PrfIntReadPorts = -1 }},
		{"zero int write port", func(c *cfg.Config) { c.PrfIntWritePorts = 0 }},
		{"zero fp read port", func(c *cfg.Config) { c.PrfFpReadPorts = 0 }},
		{"negative fp write port", func(c *cfg.Config) { c.PrfFpWritePorts = -1 }},
		{"unreachable read demand", func(c *cfg.Config) { c.PrfIntReadPorts = 2*(cfg.MaxIssuePorts+2) + 1 }},
		{"unreachable fp read demand", func(c *cfg.Config) { c.PrfFpReadPorts = 2*(cfg.MaxIssuePorts+2) + 1 }},
	}
	for _, b := range bad {
		c := cfg.Default()
		b.set(&c)
		if err := c.Validate(); err == nil {
			t.Fatalf("%s: Validate accepted an impossible geometry", b.name)
		}
	}
}

// TestPrfFileSplit pins the int/fp operand split used by port arbitration.
func TestPrfFileSplit(t *testing.T) {
	c := New(cfg.Default())
	cases := []struct {
		name      string
		in        isa.Inst
		intS, fpS int
		fpDst     bool
	}{
		{"addi", isa.Inst{Class: isa.ClassOpImm, Rs1: 1, Rd: 2}, 1, 0, false},
		{"add", isa.Inst{Class: isa.ClassOp, Rs1: 1, Rs2: 2, Rd: 3}, 2, 0, false},
		{"flh", isa.Inst{Class: isa.ClassLoad, Rs1: 1, Rd: 2, FpOp: isa.FpLoadH}, 1, 0, true},
		{"fsh", isa.Inst{Class: isa.ClassStore, Rs1: 1, Rs2: 2, FpOp: isa.FpStoreH}, 1, 1, false},
		{"fadd.h", isa.Inst{Class: isa.ClassOp, Rs1: 1, Rs2: 2, Rd: 3, FpOp: isa.FpAddH}, 0, 2, true},
		{"fmv.x.h", isa.Inst{Class: isa.ClassOp, Rs1: 1, Rd: 2, FpOp: isa.FpMvXH}, 0, 1, false},
		{"fmv.h.x", isa.Inst{Class: isa.ClassOp, Rs1: 1, Rd: 2, FpOp: isa.FpMvHX}, 1, 0, true},
		{"feq.h", isa.Inst{Class: isa.ClassOp, Rs1: 1, Rs2: 2, Rd: 3, FpOp: isa.FpEqH}, 0, 2, false},
	}
	for _, tc := range cases {
		i, f, d := c.prfOperands(tc.in)
		if i != tc.intS || f != tc.fpS || d != tc.fpDst {
			t.Fatalf("%s: split int=%d fp=%d dst=%v, want %d/%d/%v",
				tc.name, i, f, d, tc.intS, tc.fpS, tc.fpDst)
		}
	}
}
