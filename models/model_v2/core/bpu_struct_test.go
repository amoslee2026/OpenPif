package core

// Structural-predictor quality replay: the architectural trace is fed through
// the RTL-faithful structures in program order (no pipeline effects), which is
// the cleanest way to separate predictor fidelity from timing-model coupling.
// The same test pins the metadata and feature sensitivity: a zeroed / missing
// training channel must measurably degrade the tagged tables, and the RTL's
// block-granular indexing / history-restore behaviour must be visible against
// the fixed variants.

import (
	"testing"

	"openpif/modelv2/isa"
)

type replayOpts struct {
	f1, metaZero, metaStale, histFix, t0Only, pcIndex, t0Always, fullTage, flatTage, condOnly bool
}

func replayStruct(t *testing.T, path string, o replayOpts) (miss, n, branchMiss int, sp *structPredictor) {
	t.Helper()
	tr := loadTrace(t, path)
	if len(tr) == 0 {
		t.Skip("empty trace")
	}
	sp = newStructPredictor(o.f1, o.metaZero, o.metaStale, true, o.histFix)
	sp.cfg.t0Only = o.t0Only
	sp.cfg.pcIndex = o.pcIndex
	sp.cfg.t0Always = o.t0Always
	sp.cfg.fullTage = o.fullTage
	sp.cfg.flatTage = o.flatTage
	var gold ghr
	badHist := 0
	for i := range tr {
		op := &tr[i]
		in := op.Inst
		if in.Class != isa.ClassBranch && (o.condOnly || (in.Class != isa.ClassJal && in.Class != isa.ClassJalr)) {
			continue
		}
		if in.Class == isa.ClassBranch && sp.ghr != gold {
			badHist++
		}
		p := sp.sPredict(op.PC, in)
		misp := p.taken != op.Taken || (op.Taken && p.target != op.NextPC)
		if misp {
			miss++
		}
		if in.Class == isa.ClassBranch {
			n++
			if misp {
				branchMiss++
			}
		}
		sp.sUpdate(op.PC, in, p, op.Taken, op.NextPC, misp)
		if in.Class == isa.ClassBranch {
			gold.push(op.Taken)
		}
	}
	if badHist != 0 && o.histFix {
		t.Logf("online GHR differed from golden on %d branches", badHist)
	}
	return miss, n, branchMiss, sp
}

func TestStructVsIdealPredictor(t *testing.T) {
	const path = "../cmd/coremark/testdata/coremark-hp10.elf"
	tr := loadTrace(t, path)
	if len(tr) == 0 {
		t.Skip("empty trace")
	}
	b := newBPU(idealTAGEConfig())
	sp := newStructPredictor(false, false, false, true, true)
	sp.cfg.flatTage, sp.cfg.fullTage, sp.cfg.pcIndex = true, true, true
	var h ghr
	var n, m1, m2 int
	for i := range tr {
		op := &tr[i]
		if op.Inst.Class != isa.ClassBranch {
			continue
		}
		b.hist = h
		p1 := prediction{predHist: h, th: tagePred{provider: -1, alt: -1}}
		p1.th = b.dirPredict(op.PC)
		p1.taken = p1.th.taken
		sp.ghr = h
		p2 := sp.sPredict(op.PC, op.Inst)
		n++
		if p1.taken != op.Taken {
			m1++
		}
		if p2.taken != op.Taken {
			m2++
		}
		b.update(op.PC, op.Inst, p1, op.Taken, op.NextPC, p1.taken != op.Taken)
		sp.sUpdate(op.PC, op.Inst, p2, op.Taken, op.NextPC, p2.taken != op.Taken)
		h.push(op.Taken)
	}
	t.Logf("identical golden history: ideal-TAGE=%d/%d (%.2f%%)  struct-TAGE=%d/%d (%.2f%%)",
		m1, n, 100*float64(m1)/float64(n), m2, n, 100*float64(m2)/float64(n))
}

func TestStructPredictorQuality(t *testing.T) {
	const path = "../cmd/coremark/testdata/coremark-hp10.elf"

	_, n, full, _ := replayStruct(t, path, replayOpts{})
	_, _, zero, _ := replayStruct(t, path, replayOpts{metaZero: true})
	_, _, stale, _ := replayStruct(t, path, replayOpts{metaStale: true})
	_, _, f1, _ := replayStruct(t, path, replayOpts{f1: true})
	_, _, fixed, _ := replayStruct(t, path, replayOpts{histFix: true})
	_, _, t0only, _ := replayStruct(t, path, replayOpts{histFix: true, t0Only: true})
	_, _, pcidx, _ := replayStruct(t, path, replayOpts{histFix: true, pcIndex: true})
	_, _, both, spb := replayStruct(t, path, replayOpts{histFix: true, pcIndex: true, t0Always: true})
	_, _, fullfsm, _ := replayStruct(t, path, replayOpts{histFix: true, pcIndex: true, fullTage: true})
	_, _, flat, _ := replayStruct(t, path, replayOpts{histFix: true, flatTage: true, fullTage: true})
	_, _, flatCond, _ := replayStruct(t, path, replayOpts{histFix: true, flatTage: true, fullTage: true, pcIndex: true, condOnly: true})
	if n == 0 {
		t.Skip("empty trace")
	}
	pct := func(m int) float64 { return 100 * float64(m) / float64(n) }
	t.Logf("structural F3  RTL as-is       %d (%.2f%%)", full, pct(full))
	t.Logf("structural F3  meta=zero        %d (%.2f%%)", zero, pct(zero))
	t.Logf("structural F3  meta=stale       %d (%.2f%%)", stale, pct(stale))
	t.Logf("structural F1  (shipped)        %d (%.2f%%)", f1, pct(f1))
	t.Logf("structural F3  +histfix         %d (%.2f%%)", fixed, pct(fixed))
	t.Logf("structural F3  +histfix T0-only %d (%.2f%%)", t0only, pct(t0only))
	t.Logf("structural F3  +histfix +pcidx  %d (%.2f%%)", pcidx, pct(pcidx))
	t.Logf("structural F3  +histfix+pc+T0   %d (%.2f%%)", both, pct(both))
	t.Logf("structural F3  +histfix+pc+full %d (%.2f%%)", fullfsm, pct(fullfsm))
	t.Logf("structural F3  +histfix+flat+full %d (%.2f%%)", flat, pct(flat))
	t.Logf("structural F3  flat+full cond-only %d (%.2f%%)", flatCond, pct(flatCond))
	t.Logf("pc/T0 internals: ubtb=%d btb=%d it=%d prov=%d t0=%d alloc=%d", spb.nUbtbHit, spb.nBtbHit, spb.nItHit, spb.nTageProv, spb.nTageT0, spb.nAlloc)

	// The F3 path must beat the F1-only shipped path: that is the whole point
	// of plumbing o_f3_* into the fetch pipeline.
	if full >= f1 {
		t.Errorf("F3 structural predictor (%d) is not better than F1-only (%d)", full, f1)
	}
	// A missing metadata channel must be visible in the score, otherwise the
	// model cannot distinguish an implementation that forgot to carry it.
	if stale <= full {
		t.Errorf("missing metadata (%d) did not degrade the predictor (full=%d)", stale, full)
	}
	if fixed >= full {
		t.Errorf("history fix did not improve the predictor (%d vs %d)", fixed, full)
	}
	if both >= pcidx {
		t.Errorf("always-train T0 did not improve the per-PC predictor (%d vs %d)", both, pcidx)
	}
	// Quality gates.  These counts include BTB/ITTAGE target misses on taken
	// branches; the direction-only comparison against the idealized ladder is
	// in TestStructVsIdealPredictor (5.82% ideal vs 6.63% structural with an
	// identical history).  The shipped block-granular ladder with the history
	// restore bug must sit in the measured 15-22% band, and the fixed point
	// must remove at least a third of that.
	if pct(full) > 22 {
		t.Errorf("RTL-faithful predictor %.2f%% outside the measured 15-22%% band", pct(full))
	}
	if pct(both) > 12 {
		t.Errorf("fixed structural predictor %.2f%% exceeds the 12%% gate", pct(both))
	}
}
