package core

import (
	"debug/elf"
	"fmt"
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
	"openpif/modelv2/mem"
)

// idealTAGEConfig is the model point with the ideal-history TAGE path forced
// on.  The quality gates below test that predictor in isolation; the shipped
// point consumes the structural (F3 / TAGE-SC-L metadata) path.
func idealTAGEConfig() cfg.Config {
	c := cfg.OPENPIF()
	c.PredPath = cfg.PredIdeal
	return c
}

// offlineTAGE replays branch outcomes in program order with a *golden*
// (actual-outcome) history, which isolates predictor quality from pipeline
// effects such as flush/refill history repair.
func offlineTAGE(t *testing.T, pc uint64, outcomes []bool) int {
	t.Helper()
	b := newBPU(idealTAGEConfig())
	in := isa.Inst{PC: pc, Len: 4, Class: isa.ClassBranch}
	var h ghr
	miss := 0
	for _, actual := range outcomes {
		b.hist = h
		pred := prediction{predHist: h}
		pred.th = b.dirPredict(pc)
		pred.taken = pred.th.taken
		if pred.taken != actual {
			miss++
		}
		b.update(pc, in, pred, actual, pc+16, pred.taken != actual)
		h.push(actual)
	}
	return miss
}

// TestTAGECorrelated checks that the folded-history tables learn patterns that
// a per-PC 2-bit counter cannot: a strict alternation and a period-3 loop.
func TestTAGECorrelated(t *testing.T) {
	alt := make([]bool, 600)
	for i := range alt {
		alt[i] = i%2 == 1
	}
	if miss := offlineTAGE(t, 0x80001234, alt); miss > 20 {
		t.Fatalf("alternating pattern: %d/600 mispredicts", miss)
	}
	p3 := make([]bool, 600)
	for i := range p3 {
		p3[i] = i%3 != 2
	}
	if miss := offlineTAGE(t, 0x80001234, p3); miss > 20 {
		t.Fatalf("period-3 pattern: %d/600 mispredicts", miss)
	}
	// A data-dependent 50/50 pattern (pseudo-random) must stay unlearned.
	rnd := make([]bool, 600)
	x := uint32(12345)
	for i := range rnd {
		x = x*1103515245 + 12345
		rnd[i] = x>>31 != 0
	}
	if miss := offlineTAGE(t, 0x80001234, rnd); miss < 150 {
		t.Fatalf("random pattern: %d/600 mispredicts, predictor is cheating", miss)
	}
}

func loadCoreMark(t *testing.T) []Op {
	return loadTrace(t, "/tmp/newtest/coremark-hp/coremark-1.elf")
}

func loadTrace(t *testing.T, path string) []Op {
	f, err := elf.Open(path)
	if err != nil {
		t.Skip("no S-ELF at", path)
	}
	defer f.Close()
	m := mem.New()
	for _, p := range f.Progs {
		if p.Type != elf.PT_LOAD {
			continue
		}
		buf := make([]byte, p.Filesz)
		p.ReadAt(buf, 0)
		m.LoadBytes(p.Vaddr, buf)
		if p.Memsz > p.Filesz {
			m.ZeroBytes(p.Vaddr+p.Filesz, p.Memsz-p.Filesz)
		}
	}
	tr, _, err := BuildTrace(m, f.Entry, func() bool { return m.ToHostSet }, 60_000_000)
	if err != nil {
		t.Fatal(err)
	}
	return tr
}

// TestTAGECoreMarkQuality pins the direction-predictor accuracy on the
// reference CoreMark image.  This is a regression gate on the TAGE-SC-L
// implementation, not a performance target.
func TestTAGECoreMarkQuality(t *testing.T) {
	tr := loadCoreMark(t)
	b := newBPU(idealTAGEConfig())
	var h ghr
	var n, miss int
	for i := range tr {
		op := &tr[i]
		if op.Inst.Class != isa.ClassBranch {
			continue
		}
		n++
		b.hist = h
		p := b.predict(op.PC, op.Inst)
		if p.taken != op.Taken {
			miss++
		}
		b.update(op.PC, op.Inst, p, op.Taken, op.NextPC, p.taken != op.Taken)
		h.push(op.Taken)
	}
	rate := 100 * float64(miss) / float64(n)
	fmt.Printf("TAGE ideal-history: %d/%d = %.2f%%\n", miss, n, rate)
	if rate > 6 {
		t.Fatalf("TAGE mispredict rate %.2f%% exceeds the 6%% quality gate", rate)
	}
}
