package core

import (
	"strings"
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/elf"
	"openpif/modelv2/mem"
)

// iBne encodes a conditional branch on "not equal".
func iBne(rs1, rs2 uint32, imm int32) uint32 { return encB(1, rs1, rs2, imm) }

// loopProg builds the same short loop program on a fresh memory image: it runs
// x2 = 0..8 in a three-instruction body closed by one backward taken branch.
func loopProg() *prog {
	p := newProg()
	p.emitLi(1, 8) // iteration counter
	p.emitLi(2, 0) // accumulator
	p.emit(
		iAddi(2, 2, 1),
		iAddi(1, 1, -1),
		iBne(1, 0, -8), // back to loop (the branch itself is loop+8)
	)
	p.haltVia(3, 2)
	return p
}

// TestFullLoopBufferServes drives the dynamic loop buffer over a real loop and
// checks the three contract points: the body is served from the buffer, the
// retired PC sequence equals the trace oracle, and the loop exits (no replay).
func TestFullLoopBufferServes(t *testing.T) {
	// Trace oracle: the architectural PC sequence, in program order.
	m := loopProg().m
	trace, _, err := BuildTrace(m, testEntry, func() bool { return m.ToHostSet }, 1<<16)
	if err != nil {
		t.Fatalf("trace: %v", err)
	}

	p := loopProg()
	conf := cfg.Default()
	conf.LoopBufFull = true
	c := New(conf)
	c.TraceRetire = true
	st, err := c.RunFull(p.m, testEntry, func(a uint64) bool { return a == p.m.HaltAddr }, 50_000)
	if err != nil {
		t.Fatalf("RunFull: %v", err)
	}
	if got := c.Arch().X[2]; got != 8 {
		t.Fatalf("x2 = %d, want 8", got)
	}
	if st.Retired != uint64(len(trace)) {
		t.Fatalf("retired %d, trace %d", st.Retired, len(trace))
	}
	if len(c.RetireLog) != len(trace) {
		t.Fatalf("retire log %d, trace %d", len(c.RetireLog), len(trace))
	}
	for i := range trace {
		if c.RetireLog[i].PC != trace[i].PC {
			t.Fatalf("committed PC[%d] = %#x, trace %#x", i, c.RetireLog[i].PC, trace[i].PC)
		}
	}
	if st.LoopFills == 0 || st.LoopServed == 0 {
		t.Fatalf("loop buffer never filled/served: fills=%d served=%d", st.LoopFills, st.LoopServed)
	}
	if st.LoopServed%3 != 0 {
		t.Fatalf("served=%d is not a whole number of 3-instruction bodies", st.LoopServed)
	}
	// The loop exited: the fill must be discarded, never replayed.
	if c.flb.valid {
		t.Fatalf("loop buffer still armed after the loop exit")
	}
	if c.flb.disarmed == 0 {
		t.Fatalf("loop buffer was never disarmed on exit")
	}
}

// TestFullLoopBufferCoreMark is the acceptance check on a real image: with the
// full-mode loop buffer enabled the dynamic pipeline must retire the golden
// count, validate CRC through tohost, serve loop bodies (LoopServed > 0) and
// still terminate.
func TestFullLoopBufferCoreMark(t *testing.T) {
	m := mem.New()
	info, err := elf.Load("../cmd/coremark/testdata/coremark-i1.elf", m)
	if err != nil {
		t.Skipf("coremark image not available: %v", err)
	}
	conf := cfg.Default()
	conf.LoopBufFull = true
	c := New(conf)
	st, err := c.RunFull(m, info.Entry, func(a uint64) bool { return a == m.HaltAddr }, 500_000)
	if err != nil {
		t.Fatalf("RunFull: %v", err)
	}
	if st.Retired != 359_294 {
		t.Fatalf("retired %d, want 359294", st.Retired)
	}
	if m.ToHost != 2 {
		t.Fatalf("tohost %d, want 2", m.ToHost)
	}
	if !strings.Contains(string(m.Out), "Correct operation validated") {
		t.Fatalf("CRC check missing from UART output: %q", string(m.Out))
	}
	if st.LoopServed == 0 || st.LoopFills == 0 {
		t.Fatalf("loop buffer never served: fills=%d served=%d", st.LoopFills, st.LoopServed)
	}
	t.Logf("i1 full loop: cycles=%d retired=%d fills=%d served=%d hits=%d mispredicts=%d",
		st.Cycles, st.Retired, st.LoopFills, st.LoopServed, st.LoopHits, st.Mispredicts)
}

// TestFullLoopBufferDisabled confirms the shipped default: with the full-mode
// enable off the buffer never arms, so the dynamic pipeline keeps its
// published timing point.
func TestFullLoopBufferDisabled(t *testing.T) {
	p := loopProg()
	c := New(cfg.Default())
	st, err := c.RunFull(p.m, testEntry, func(a uint64) bool { return a == p.m.HaltAddr }, 50_000)
	if err != nil {
		t.Fatalf("RunFull: %v", err)
	}
	if st.LoopFills != 0 || st.LoopServed != 0 {
		t.Fatalf("loop buffer armed with the full-mode enable off: fills=%d served=%d", st.LoopFills, st.LoopServed)
	}
}
