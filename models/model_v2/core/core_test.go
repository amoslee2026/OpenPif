package core

import (
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
)

func ctrlInst(pc uint64, class isa.Class, imm int64) isa.Inst {
	return isa.Inst{PC: pc, Len: 4, Class: class, Imm: imm}
}

func TestBPUUpdate(t *testing.T) {
	for _, name := range []string{"openpif"} {
		c, err := cfg.ByName(name)
		if err != nil {
			t.Fatal(err)
		}
		b := newBPU(c)
		pc := uint64(0x80001040)
		in := isa.Inst{PC: pc, Len: 4, Class: isa.ClassBranch}
		target := pc + 16
		p := b.predict(pc, in)
		if p.taken {
			t.Fatalf("%s: cold prediction already taken", name)
		}
		for range 40 {
			p = b.predict(pc, in)
			b.update(pc, in, p, true, target, p.taken != true)
		}
		p = b.predict(pc, in)
		if !p.taken {
			t.Fatalf("%s: direction did not train taken", name)
		}
		if p.target != target {
			t.Fatalf("%s: BTB target = %#x, want %#x", name, p.target, target)
		}
	}
}

func TestCacheMissTiming(t *testing.T) {
	c := newCache("t", 1, 2, 64, 2, 1)
	addr := uint64(0x1000)
	ready, miss, newMiss, ok := c.lookup(addr, 10, 40)
	if !ok || !miss || !newMiss || ready != 50 {
		t.Fatalf("first lookup ready=%d miss=%v new=%v ok=%v", ready, miss, newMiss, ok)
	}
	if c.resident(addr) {
		t.Fatal("line resident before fill")
	}
	ready2, miss2, new2, ok2 := c.lookup(addr, 20, 40)
	if !ok2 || !miss2 || new2 || ready2 != 50 {
		t.Fatalf("secondary miss ready=%d miss=%v new=%v ok=%v", ready2, miss2, new2, ok2)
	}
	// MSHR exhausted for a different line.
	if _, _, _, ok3 := c.lookup(0x2000, 20, 40); ok3 {
		t.Fatal("MSHR exhaustion not reported")
	}
	c.tick(49)
	if c.resident(addr) {
		t.Fatal("line installed before fill latency")
	}
	c.tick(50)
	if !c.resident(addr) {
		t.Fatal("line not installed at fill")
	}
	if ready3, miss3, _, ok3 := c.lookup(addr, 51, 40); !ok3 || miss3 || ready3 != 53 {
		t.Fatalf("hit after fill ready=%d miss=%v ok=%v", ready3, miss3, ok3)
	}
}

// TestROBFlush drives a cold taken branch through the pipeline: the first
// occurrence mispredicts, flushes the younger uop and re-fetches it.
func TestROBFlush(t *testing.T) {
	c := cfg.OPENPIF()
	brPC := uint64(0x80000004)
	target := uint64(0x80000010)
	trace := []Op{
		{PC: 0x80000000, Inst: isa.Inst{PC: 0x80000000, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: 0x80000004},
		{PC: brPC, Inst: isa.Inst{PC: brPC, Len: 4, Class: isa.ClassBranch, Rs1: 0, Rs2: 0, Imm: 12}, NextPC: target, Taken: true},
		{PC: target, Inst: isa.Inst{PC: target, Len: 4, Class: isa.ClassOpImm, Rd: 2, Rs1: 0, Imm: 2}, NextPC: target + 4},
	}
	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.Retired != 3 {
		t.Fatalf("retired=%d, want 3", st.Retired)
	}
	if st.Mispredicts != 1 {
		t.Fatalf("mispredicts=%d, want 1", st.Mispredicts)
	}
	if st.Branches != 1 {
		t.Fatalf("branches=%d, want 1", st.Branches)
	}
	if st.Cycles <= uint64(c.MispredictPenalty) {
		t.Fatalf("cycles=%d: flush did not cost the mispredict penalty", st.Cycles)
	}
	if len(m.free) != c.PrfInt-32 {
		t.Fatalf("freelist=%d after flush/retire, want %d", len(m.free), c.PrfInt-32)
	}
}

// TestStoreToLoadForwarding checks that a load younger than a same-address
// store is forwarded instead of reading L1D.
func TestStoreToLoadForwarding(t *testing.T) {
	c := cfg.OPENPIF()
	const addr = 0x80002000
	trace := []Op{
		{PC: 0x80000100, Inst: isa.Inst{PC: 0x80000100, Len: 4, Class: isa.ClassStore, Rs1: 0, Rs2: 0, MemSize: 8, Imm: 0}, Addr: addr, HasMem: true},
		{PC: 0x80000104, Inst: isa.Inst{PC: 0x80000104, Len: 4, Class: isa.ClassLoad, Rd: 1, Rs1: 0, MemSize: 8, Signed: true, Imm: 0}, NextPC: 0x80000108, Addr: addr, HasMem: true},
	}
	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.Retired != 2 {
		t.Fatalf("retired=%d", st.Retired)
	}
	if st.Forwarded != 1 {
		t.Fatalf("forwarded=%d, want 1", st.Forwarded)
	}
	if st.Replays != 0 {
		t.Fatalf("replays=%d, want 0", st.Replays)
	}
}

// TestLoopBufferShortLoop drives a 5-instruction body with a taken backward
// branch: the loop accelerator fills on the first backedge and serves the
// remaining iterations without an L1I/BPU lookup.  It also pins the exit path:
// the final (not-taken) backedge must not advance fetch past the trace.
func TestLoopBufferShortLoop(t *testing.T) {
	c := cfg.OPENPIF()
	const body uint64 = 0x80001000
	var trace []Op
	addi := func(pc uint64) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: pc + 4}
	}
	for it := 0; it < 4; it++ {
		for k := 0; k < 4; k++ {
			trace = append(trace, addi(body+uint64(4*k)))
		}
		brPC := body + 16
		taken := it < 3
		next := brPC + 4
		if taken {
			next = body
		}
		trace = append(trace, Op{
			PC: brPC, Inst: isa.Inst{PC: brPC, Len: 4, Class: isa.ClassBranch, Rs1: 0, Rs2: 0, Imm: -16},
			NextPC: next, Taken: taken,
		})
	}
	exitPC := body + 20
	trace = append(trace, addi(exitPC))

	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.Retired != uint64(len(trace)) {
		t.Fatalf("retired=%d, want %d (fetch skipped trace entries)", st.Retired, len(trace))
	}
	if st.LoopFills == 0 || st.LoopServed == 0 {
		t.Fatalf("loop accelerator never filled/served: fills=%d served=%d", st.LoopFills, st.LoopServed)
	}
	if st.LoopServed%5 != 0 {
		t.Fatalf("served=%d is not a whole number of 5-instruction bodies", st.LoopServed)
	}
}

// TestFastJumpPair checks the F1 fast-jump table: a taken direct jump whose
// target is another taken direct jump is folded into one fetch slot.
func TestFastJumpPair(t *testing.T) {
	// The pair fold is a front-end structure; the "predicted exactly" half of
	// the assertion needs the idealised golden front end, and the model point
	// must still fold the pair (checked below).
	c := cfg.LegacyGoldenAnchor()
	jal := func(pc, target uint64) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassJal, Rd: 0, Imm: int64(target) - int64(pc)},
			NextPC: target, Taken: true}
	}
	trace := []Op{
		jal(0x80002000, 0x80002020),
		jal(0x80002020, 0x80002040),
		{PC: 0x80002040, Inst: isa.Inst{PC: 0x80002040, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: 0x80002044},
	}
	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.Retired != 3 {
		t.Fatalf("retired=%d, want 3", st.Retired)
	}
	if st.FastJumps != 1 {
		t.Fatalf("fast_jumps=%d, want 1", st.FastJumps)
	}
	if st.Mispredicts != 0 {
		t.Fatalf("mispredicts=%d, want 0 (direct jumps are predicted exactly)", st.Mispredicts)
	}
	// The shipped structural predictor may mispredict the cold pair, but the
	// fold itself must still happen.
	m2 := New(cfg.OPENPIF())
	st2, err := m2.Run(trace)
	if err != nil {
		t.Fatalf("run(model point): %v", err)
	}
	if st2.Retired != 3 || st2.FastJumps != 1 {
		t.Fatalf("model point retired=%d fast_jumps=%d, want 3/1", st2.Retired, st2.FastJumps)
	}
}

// TestFastJumpAcrossGroups pins fast-jump coverage when the pair spans two
// aligned 64 B fetch groups: forward from the last slot of a group, forward
// from its first slot, and backward into the previous group.  The fold must
// not consult the fetch-group boundary.
func TestFastJumpAcrossGroups(t *testing.T) {
	c := cfg.OPENPIF()
	jal := func(pc, target uint64) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassJal, Rd: 0, Imm: int64(target) - int64(pc)},
			NextPC: target, Taken: true}
	}
	cases := []struct {
		name string
		a, b uint64 // first and second taken jump PC
		end  uint64 // first instruction after the second jump
	}{
		{"forward_from_group_start", 0x80005000, 0x80005080, 0x800050c0},
		{"forward_from_last_slot", 0x8000503c, 0x80005080, 0x800050c0},
		{"backward_into_prev_group", 0x80006080, 0x80006000, 0x80006040},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			trace := []Op{
				jal(tc.a, tc.b),
				jal(tc.b, tc.end),
				{PC: tc.end, Inst: isa.Inst{PC: tc.end, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: tc.end + 4},
			}
			m := New(c)
			m.FastJumpCover = true
			st, err := m.Run(trace)
			if err != nil {
				t.Fatalf("run: %v", err)
			}
			if st.Retired != 3 || st.FastJumps != 1 {
				t.Fatalf("retired=%d fast_jumps=%d, want 3/1", st.Retired, st.FastJumps)
			}
			if st.FastJumpCross != 1 || st.FastJumpIn != 0 {
				t.Fatalf("in=%d cross=%d, want 0/1", st.FastJumpIn, st.FastJumpCross)
			}
			if elig, missed, chained := m.FastJumpMisses(trace); elig != 1 || missed != 0 || chained != 0 {
				t.Fatalf("coverage eligible=%d missed=%d chained=%d, want 1/0/0", elig, missed, chained)
			}
		})
	}
}

// TestFastJumpPairDirection pins the F1 direction resolution: the second jump
// of a taken-taken pair is predicted taken/targeted from the pair entry, so an
// untrained direction predictor cannot mispredict it.
func TestFastJumpPairDirection(t *testing.T) {
	jal := func(pc, target uint64) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassJal, Rd: 0, Imm: int64(target) - int64(pc)},
			NextPC: target, Taken: true}
	}
	br := func(pc, target uint64) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassBranch, Rs1: 0, Rs2: 0, Imm: int64(target) - int64(pc)},
			NextPC: target, Taken: true}
	}
	trace := []Op{
		jal(0x80008000, 0x80008040),
		br(0x80008040, 0x80008080),
		{PC: 0x80008080, Inst: isa.Inst{PC: 0x80008080, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: 0x80008084},
	}
	for _, want := range []struct {
		dir        bool
		mispreds   uint64
		pairSecond uint64
	}{
		{true, 0, 0},
		{false, 1, 1},
	} {
		c := cfg.LegacyGoldenAnchor()
		c.FastJumpDir = want.dir
		m := New(c)
		st, err := m.Run(trace)
		if err != nil {
			t.Fatalf("run(dir=%v): %v", want.dir, err)
		}
		if st.Retired != 3 || st.FastJumps != 1 {
			t.Fatalf("dir=%v retired=%d fast_jumps=%d, want 3/1", want.dir, st.Retired, st.FastJumps)
		}
		if st.Mispredicts != want.mispreds || st.MispredPairSecond != want.pairSecond {
			t.Fatalf("dir=%v mispredicts=%d pair_second=%d, want %d/%d",
				want.dir, st.Mispredicts, st.MispredPairSecond, want.mispreds, want.pairSecond)
		}
	}
}

// TestFastJumpLoopBackedgePair pins the interaction of the loop accelerator
// and the fast-jump table: the buffer serves the body and its taken backedge,
// and the next body start is itself taken.  The pair must still cost one fetch
// slot, exactly as the F1 table would provide across the backedge.
func TestFastJumpLoopBackedgePair(t *testing.T) {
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
	// Two full iterations arm and then exercise the buffer; in the third the
	// body entry is a taken branch, forming the backedge pair.
	trace := []Op{
		br(body, body+4, false), alu(body + 4), alu(body + 8), br(body+12, body, true),
		br(body, body+4, false), alu(body + 4), alu(body + 8), br(body+12, body, true),
		br(body, exit, true), alu(exit),
	}
	m := New(c)
	m.FastJumpCover = true
	// Perfect prediction keeps a redirect from refetching the pair, so the
	// loop-buffer handout is the only path that can fold it.
	m.PerfectPred = true
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.LoopServed == 0 {
		t.Fatalf("loop accelerator never served the body")
	}
	if st.Retired != uint64(len(trace)) {
		t.Fatalf("retired=%d, want %d", st.Retired, len(trace))
	}
	if st.FastJumps != 1 || st.FastJumpIn != 1 || st.FastJumpCross != 0 {
		t.Fatalf("fast_jumps=%d in=%d cross=%d, want 1/1/0 (backedge pair)",
			st.FastJumps, st.FastJumpIn, st.FastJumpCross)
	}
	if elig, missed, chained := m.FastJumpMisses(trace); elig != 1 || missed != 0 || chained != 0 {
		t.Fatalf("coverage eligible=%d missed=%d chained=%d, want 1/0/0", elig, missed, chained)
	}
	if st.Mispredicts != 0 {
		t.Fatalf("mispredicts=%d, want 0", st.Mispredicts)
	}
}

// TestFastJumpWithinBlock pins fast-jump coverage when the second taken jump
// sits in the same aligned fetch block as the first (here the same 32 B
// half): the F1 table still folds the pair into one fetch slot.
func TestFastJumpWithinBlock(t *testing.T) {
	c := cfg.OPENPIF()
	jal := func(pc, target uint64) Op {
		return Op{PC: pc, Inst: isa.Inst{PC: pc, Len: 4, Class: isa.ClassJal, Rd: 0, Imm: int64(target) - int64(pc)},
			NextPC: target, Taken: true}
	}
	trace := []Op{
		jal(0x80004000, 0x80004004),
		jal(0x80004004, 0x80004040),
		{PC: 0x80004040, Inst: isa.Inst{PC: 0x80004040, Len: 4, Class: isa.ClassOpImm, Rd: 1, Rs1: 0, Imm: 1}, NextPC: 0x80004044},
	}
	m := New(c)
	st, err := m.Run(trace)
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if st.Retired != 3 || st.FastJumps != 1 {
		t.Fatalf("retired=%d fast_jumps=%d, want 3/1", st.Retired, st.FastJumps)
	}
}
