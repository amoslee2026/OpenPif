package core

import (
	"testing"

	"openpif/modelv2/cfg"
)

// TestScanCostStructure pins the L1I tag-structure cost model:
// parallel tags are free, a serial scan pays (way-start+1)-1 probes, and the
// per-set table (way prediction) removes the cost on the second visit.
func TestScanCostStructure(t *testing.T) {
	par := cfg.Default()
	par.L1ITagParallel = true
	c := New(par)
	if got := c.l1iScanCost(0x8000_0000, 5); got != 0 {
		t.Fatalf("parallel tag scan cost = %d, want 0", got)
	}

	ser := cfg.Default()
	ser.L1ITagParallel = false
	ser.WayScanSim = true
	ser.WayPredEnabled = false
	c = New(ser)
	// No way prediction: every scan starts at way 0, a line in way 5 costs 5.
	if got := c.l1iScanCost(0x8000_0000, 5); got != 5 {
		t.Fatalf("serial scan from way 0 to way 5 = %d, want 5", got)
	}
	if got := c.l1iScanCost(0x8000_0000, 5); got != 5 {
		t.Fatalf("untrained rescan = %d, want 5", got)
	}

	// With way prediction the first visit trains the table and the next one
	// starts on way 5, so it costs nothing.
	wp := ser
	wp.WayPredEnabled = true
	c = New(wp)
	if got := c.l1iScanCost(0x8000_0000, 5); got != 5 {
		t.Fatalf("cold predicted scan = %d, want 5", got)
	}
	if got := c.l1iScanCost(0x8000_0000, 5); got != 0 {
		t.Fatalf("trained predicted scan = %d, want 0", got)
	}
	// A different line in the same set costs the distance from the remembered
	// way (per-set table): 5 -> 6 -> 7 -> 0 -> 1 -> 2 is 6 probes = 5 extra.
	if got := c.l1iScanCost(0x8000_0000, 2); got != 5 {
		t.Fatalf("per-set wrong prediction cost = %d, want 5", got)
	}
}

// TestWayTableIsPerSet pins that two lines in the same set share one entry
// (the RTL's per-set table), which is what makes same-set hot lines thrash.
func TestWayTableIsPerSet(t *testing.T) {
	c0 := cfg.Default()
	c0.L1ITagParallel = false
	c0.WayScanSim = true
	c0.WayPredEnabled = true
	c := New(c0)
	// Same set, different lines (line stride 128 lines = 8 KiB).
	if c.wpSet(0x8000_0000, 8) != c.wpSet(0x8000_2000, 8) {
		t.Fatalf("expected both lines in one set")
	}
	// Train on line A in way 3, then predict for line B: the table gives way 3
	// (per-set, not per-line) -> no false hit, but a wrong start way.
	c.l1iScanCost(0x8000_0000, 3)
	if p := c.wpPred(0x8000_2000); p != 3 {
		t.Fatalf("per-set prediction = %d, want 3", p)
	}
}

// TestPrefetchFillsLine checks the next-line prefetcher allocates an MSHR and
// installs the line without touching demand hit/miss statistics.
func TestPrefetchFillsLine(t *testing.T) {
	c := newCache("l1i", 64, 8, 64, 1, 8, false)
	if !c.prefetch(0x8000_0040, 0, 2) {
		t.Fatalf("prefetch did not allocate")
	}
	c.tick(2)
	if !c.resident(0x8000_0040) {
		t.Fatalf("prefetched line not resident after fill")
	}
	if c.misses != 0 || c.hits != 0 {
		t.Fatalf("prefetch touched demand stats: hits=%d misses=%d", c.hits, c.misses)
	}
}

// TestRoundRobinFillSpreadsWays pins the shipped L1I fill policy: consecutive
// fills rotate ways instead of reusing way 0.
func TestRoundRobinFillSpreadsWays(t *testing.T) {
	c := newCache("l1i", 64, 8, 64, 1, 8, true)
	base := uint64(0x8000_0000)
	for i := range 3 {
		addr := base + uint64(i)*uint64(64)
		if _, _, _, ok := c.lookup(addr, int64(2*i), 1); !ok {
			t.Fatalf("lookup %d failed", i)
		}
	}
	c.tick(10)
	if w0, w1 := c.peekWay(base), c.peekWay(base+64); w0 == w1 {
		t.Fatalf("round-robin fill reused way %d", w0)
	}
}

// TestModelPointShape pins the single model point's structural flags and
// checks that the removed presets are gone from the CLI surface, while the
// golden anchor stays reachable for tests but not selectable by name.
func TestModelPointShape(t *testing.T) {
	c, err := cfg.ByName("openpif_cand_b")
	if err != nil {
		t.Fatal(err)
	}
	if !c.L1ITagParallel || !c.WayPredEnabled || !c.WayScanSim || !c.LoopBufEnabled ||
		!c.MDPEnabled || c.StoreOrderGate || c.FetchInflightGroups != 2 ||
		!c.FetchTagPortShared || !c.L1IFillRoundRobin || c.L1IPrefetch ||
		c.PredictorPenaltyPermille != 0 || c.PenaltyOverride != 0 ||
		c.PredPath != cfg.PredStructF3 || c.PredMeta != cfg.PredMetaFull ||
		!c.PredTageFull || c.L1IHitLatency != 2 || c.PrfWakeupLat != 1 ||
		c.LoadUseLat != 4 || c.LoopBufCoveragePermille != 1000 ||
		c.Name != "openpif_cand_b" {
		t.Fatalf("model point shape wrong: %+v", c)
	}
	// Product-name aliases resolve to the same point; removed presets do not.
	for _, alias := range []string{"", "openpif", "cand", "cand_b"} {
		a, err := cfg.ByName(alias)
		if err != nil {
			t.Fatalf("alias %q: %v", alias, err)
		}
		if a.Name != c.Name || a.PredPath != c.PredPath || a.L1ITagParallel != c.L1ITagParallel {
			t.Fatalf("alias %q drifted from the model point", alias)
		}
	}
	for _, gone := range []string{"openpif_real", "openpif_waypred", "openpif_legacy",
		"legacy_shipped", "openpif_cand_a", "openpif_cand_c", "openpiflike",
		"openpif_rtl_current", "openpif_legacy_anchor"} {
		if _, err := cfg.ByName(gone); err == nil {
			t.Fatalf("removed preset %q is still selectable", gone)
		}
	}
	// The golden anchor is a test-only timing point: it must stay runnable and
	// keep the v1 front end (1-cycle-idealised tag path, no PRF turnaround).
	a := cfg.LegacyGoldenAnchor()
	if !a.L1ITagParallel || a.PrfWakeupLat != 0 || a.Name == c.Name {
		t.Fatalf("golden anchor drifted: %+v", a)
	}
}

// TestCandidatePreset pins the recommended architecture's flags.
func TestCandidatePreset(t *testing.T) {
	c, err := cfg.ByName("openpif_cand_b")
	if err != nil {
		t.Fatal(err)
	}
	if !c.L1ITagParallel || !c.WayPredEnabled || !c.LoopBufEnabled ||
		!c.MDPEnabled || c.StoreOrderGate || c.PredictorPenaltyPermille != 0 ||
		c.FetchInflightGroups != 2 || !c.FetchTagPortShared ||
		!c.L1IFillRoundRobin || c.L1IPrefetch || c.PredPath != cfg.PredStructF3 ||
		!c.PredHistFix || !c.PredTagePC || !c.PredTageFull || !c.PredBtbTwoSlot ||
		!c.PredGhrSpec || !c.PredRasSpec || c.L1IHitLatency != 2 {
		t.Fatalf("candidate preset shape wrong: %+v", c)
	}
}

// TestDetPermilleRange keeps the deterministic injection hash in range.
func TestDetPermilleRange(t *testing.T) {
	for i := uint64(0); i < 10000; i++ {
		if v := detPermille(i); v < 0 || v >= 1000 {
			t.Fatalf("detPermille(%d) = %d out of range", i, v)
		}
	}
	// determinism
	if detPermille(12345) != detPermille(12345) {
		t.Fatalf("detPermille not deterministic")
	}
}

// TestParallelWayPredictionReplay pins the structural wrong-way cost: with a
// parallel tag word a failed prediction replays one data access (not a fixed
// penalty knob), and a trained table costs nothing on a hit.
func TestParallelWayPredictionReplay(t *testing.T) {
	c := cfg.Default()
	c.L1ITagParallel = true
	c.WayPredEnabled = true
	if c.WayPredWrongPenalty != 1 {
		t.Fatalf("WayPredWrongPenalty=%d, want 1 (wrong-way data replay)", c.WayPredWrongPenalty)
	}
	core := New(c)
	const line = uint64(0x80000000)
	if _, _, _, ok := core.l1i.lookup(line, 0, 1); !ok {
		t.Fatal("cold lookup rejected")
	}
	core.l1i.tick(4)
	way := core.l1i.peekWay(line)
	if way < 0 {
		t.Fatal("line not resident after fill")
	}

	// Cold table: no prediction, no replay.
	if got := core.l1iScanCost(line, way); got != 0 {
		t.Fatalf("cold parallel scan cost = %d, want 0", got)
	}
	// Wrong prediction: exactly one data-access replay.
	ways := l1iWays(c)
	core.wpLast[core.wpSet(line, ways)] = (way + 1) % ways
	if got := core.l1iScanCost(line, way); got != 1 {
		t.Fatalf("wrong-way replay cost = %d, want 1", got)
	}
	if core.stats.WayPredReplays != 1 || core.stats.WayPredWrong != 0 {
		t.Fatalf("replays=%d wrong=%d, want 1/0", core.stats.WayPredReplays, core.stats.WayPredWrong)
	}
	// Correct prediction: no cost.
	core.wpLast[core.wpSet(line, ways)] = way
	if got := core.l1iScanCost(line, way); got != 0 {
		t.Fatalf("correct prediction cost = %d, want 0", got)
	}
	if core.stats.WayPredReplays != 1 {
		t.Fatalf("correct prediction added a replay: %d", core.stats.WayPredReplays)
	}
}
