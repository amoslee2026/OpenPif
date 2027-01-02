package main

// Golden regression for model_v2's reference preset.  The ELF images live in
// models/model_v2/testdata so `cd models/model_v2 && go test ./...` works without any
// external path; the SHA-256 pins the exact images the historical numbers were
// produced from.  `openpif` is the v1 regression anchor (ideal front end and
// the v1 predictor), not a claim about the RTL: the realistic presets
// (openpif_real / waypred / candidates) carry L1IHitLatency=2 and the
// structural predictor.

import (
	"crypto/sha256"
	"debug/elf"
	"encoding/hex"
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/core"
)

func runGolden(t *testing.T, path string) (score float64, cycles uint64, iters uint64, tohostOK bool) {
	t.Helper()
	m, entry, raw, err := loadELF(path)
	if err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	sum := sha256.Sum256(raw)
	want := ""
	switch {
	case path == "testdata/coremark-hp10.elf":
		want = "50f3828b150d303de60facdbbcc59a3538c3c40d8d21a8e3ec3d2bed43ef7732"
	case path == "testdata/coremark-i1.elf":
		want = "3627911d5043267064b57dca83a7501a7b27505e01293bd5245074b1ff05199b"
	}
	if got := hex.EncodeToString(sum[:]); want != "" && got != want {
		t.Fatalf("%s: sha256 %s, want %s", path, got, want)
	}
	trace, _, err := core.BuildTrace(m, entry, func() bool { return m.ToHostSet }, traceLimit)
	if err != nil {
		t.Fatalf("%s: functional run: %v", path, err)
	}
	if !m.ToHostSet || m.ToHost == 0 {
		t.Fatalf("%s: program did not report success (tohost=%d)", path, m.ToHost)
	}
	iters = m.ToHost - 1
	elfFile, err := elf.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer elfFile.Close()
	start, stop, timed := timedWindow(elfFile, trace)
	if !timed {
		t.Fatalf("%s: timed window not found", path)
	}
	c := core.New(cfg.LegacyGoldenAnchor())
	c.MarkTrace(start, stop)
	st, err := c.Run(trace)
	if err != nil {
		t.Fatalf("%s: timing run: %v", path, err)
	}
	cs, ok1 := c.MarkCycle[start]
	ce, ok2 := c.MarkCycle[stop]
	if !ok1 || !ok2 || ce <= cs {
		t.Fatalf("%s: timed window did not retire", path)
	}
	cycles = uint64(ce - cs)
	score = float64(iters) * 1e6 / float64(cycles)
	if st.Retired != uint64(len(trace)) {
		t.Fatalf("%s: retired %d of %d", path, st.Retired, len(trace))
	}
	return score, cycles, iters, m.ToHost == iters+1
}

func TestGoldenCoreMarkHP10(t *testing.T) {
	score, cycles, iters, ok := runGolden(t, "testdata/coremark-hp10.elf")
	if iters != 10 || !ok {
		t.Fatalf("ITERS=%d tohost_ok=%v, want 10/true", iters, ok)
	}
	if cycles != 1_007_276 {
		t.Fatalf("timed cycles %d, want 1007276 (v1 golden anchor)", cycles)
	}
	if diff := score - 9.927765577656968; diff > 1e-6 || diff < -1e-6 {
		t.Fatalf("score %.12f, want 9.927765577657", score)
	}
}

func TestGoldenCoreMarkI1(t *testing.T) {
	score, cycles, iters, ok := runGolden(t, "testdata/coremark-i1.elf")
	if iters != 1 || !ok {
		t.Fatalf("ITERS=%d tohost_ok=%v, want 1/true", iters, ok)
	}
	// The i1 image only pins the functional result here; the timing anchor is
	// the hp10 run above (the i1 layout differs and is used as a hold-out).
	if cycles == 0 || score <= 0 {
		t.Fatalf("no timed window: cycles=%d score=%f", cycles, score)
	}
}
