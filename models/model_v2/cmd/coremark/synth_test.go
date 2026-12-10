package main

// Second-workload check: the synthetic branch/memory image in
// cmd/coremark/testdata/synth.elf is not CoreMark.  It has near-random
// data-dependent branches, an indirect call through a four-entry function
// table, returns, and a random 128 KB pointer chase.  The test asserts that
// the structural predictor is sensitive to the implementation (F1-only vs F3,
// i.e. the legacy shipped tree against the candidate) and that the workload
// really exercises the memory side, so a predictor result cannot be a CoreMark
// artefact.

import (
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/core"
)

type synthResult struct {
	cycles, retired, mispred, misDir, misTarget, misRet, loadUse, l1dMiss uint64
}

func runSynth(t *testing.T, c cfg.Config) synthResult {
	t.Helper()
	m, entry, _, err := loadELF("testdata/synth.elf")
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	trace, _, err := core.BuildTrace(m, entry, func() bool { return m.ToHostSet }, traceLimit)
	if err != nil {
		t.Fatalf("functional run: %v", err)
	}
	if !m.ToHostSet || m.ToHost != 2 {
		t.Fatalf("synth tohost=%d set=%v, want 2", m.ToHost, m.ToHostSet)
	}
	mdl := core.New(c)
	st, err := mdl.Run(trace)
	if err != nil {
		t.Fatalf("timing run: %v", err)
	}
	return synthResult{
		cycles: st.Cycles, retired: st.Retired, mispred: st.Mispredicts,
		misDir: st.MisDir, misTarget: st.MisTarget, misRet: st.MisRet,
		loadUse: st.LoadUseStalls, l1dMiss: st.L1DMiss,
	}
}

func TestSynthWorkloadPredictor(t *testing.T) {
	// The model point consumes the F3 result; the counterfactual baseline is
	// the same structure with the prediction path cut back to F1.
	f1 := cfg.OPENPIF()
	f1.PredPath = cfg.PredStructF1
	shipped := runSynth(t, f1)
	best := runSynth(t, cfg.OPENPIF())
	if shipped.retired != best.retired {
		t.Fatalf("retired differs between configs: %d vs %d", shipped.retired, best.retired)
	}
	if shipped.retired < 1_000_000 {
		t.Fatalf("workload too small: %d retired", shipped.retired)
	}
	t.Logf("shipped(F1): cycles=%d mispred=%d dir=%d tgt=%d ret=%d loaduse=%d l1d_miss=%d",
		shipped.cycles, shipped.mispred, shipped.misDir, shipped.misTarget, shipped.misRet,
		shipped.loadUse, shipped.l1dMiss)
	t.Logf("cand_b(F3): cycles=%d mispred=%d dir=%d tgt=%d ret=%d loaduse=%d l1d_miss=%d",
		best.cycles, best.mispred, best.misDir, best.misTarget, best.misRet,
		best.loadUse, best.l1dMiss)

	// The F3 structural path must be measurably better on direction, and the
	// memory side must actually be exercised (not an L1-resident toy).
	if best.misDir >= shipped.misDir {
		t.Errorf("F3 direction mispredicts %d not better than F1 %d", best.misDir, shipped.misDir)
	}
	if best.cycles >= shipped.cycles {
		t.Errorf("F3 cycles %d not better than F1 %d", best.cycles, shipped.cycles)
	}
	if shipped.l1dMiss < 50_000 {
		t.Errorf("only %d L1D misses: workload does not exercise memory", shipped.l1dMiss)
	}
	if shipped.loadUse == 0 {
		t.Error("no load-use stalls: workload does not exercise the load-use path")
	}
	// The structural predictor must still see a material mispredict rate on
	// this branch-heavy workload (sanity: it is not silently perfect).
	if best.mispred == 0 || best.mispred > best.retired/5 {
		t.Errorf("implausible F3 mispredict count %d over %d retired", best.mispred, best.retired)
	}
}
