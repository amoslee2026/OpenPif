package main

import (
	"encoding/json"
	"io"
	"os"
	"strings"
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/core"
)

const testELF = "../coremark/testdata/coremark-i1.elf"

func TestParseCycleSpec(t *testing.T) {
	cases := []struct {
		s          string
		start, end int64
		ok         bool
	}{
		{"1000", 1000, 1001, true},
		{"1000:1100", 1000, 1100, true},
		{" 5 : 9 ", 5, 9, true},
		{"10:10", 0, 0, false},
		{"9:3", 0, 0, false},
		{"x", 0, 0, false},
		{"-1", 0, 0, false},
		{"1:2:3", 0, 0, false},
	}
	for _, c := range cases {
		s, e, err := parseCycleSpec(c.s)
		if c.ok {
			if err != nil || s != c.start || e != c.end {
				t.Fatalf("%q: (%d,%d,%v), want (%d,%d,nil)", c.s, s, e, err, c.start, c.end)
			}
		} else if err == nil {
			t.Fatalf("%q: expected an error", c.s)
		}
	}
}

// captureStderr runs f with os.Stderr redirected and returns what it wrote.
func captureStderr(t *testing.T, f func()) string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stderr
	os.Stderr = w
	f()
	w.Close()
	os.Stderr = old
	b, err := io.ReadAll(r)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestTraceLineFields(t *testing.T) {
	s := &core.FullSnapshot{
		Cycle:    42,
		FetchPC:  0x8000_2000,
		ROBHead:  3,
		ROBTail:  7,
		ROBCount: 4,
		Events: core.DebugEvents{Grants: 4, Completed: 3, Committed: 2, Resolved: 1,
			Mispredicts: 1, Flush: "branch-mispredict", Stall: ""},
		Stages: core.DebugStages{
			IF:  []uint64{0x8000_2000},
			ID:  []uint64{0x8000_2004},
			EX:  []uint64{0x8000_2008},
			MEM: []uint64{0x8000_200c},
			WB:  []uint64{0x8000_2010},
		},
	}
	out := captureStderr(t, func() { printTraceLine(s) })
	for _, want := range []string{"cyc=42", "pc=0x80002000", "grants=4", "done=3", "commit=2",
		"resolve=1", "mis=1", "flush=branch-mispredict", "rob=4", "head=3", "tail=7",
		"IF=0x80002000", "ID=0x80002004", "EX=0x80002008", "MEM=0x8000200c", "WB=0x80002010"} {
		if !strings.Contains(out, want) {
			t.Fatalf("trace line missing %q: %s", want, out)
		}
	}
	if strings.Count(out, "\n") != 1 {
		t.Fatalf("trace line is not a single line: %q", out)
	}
}

func TestDumpFormats(t *testing.T) {
	s := &core.FullSnapshot{Cycle: 7, FetchPC: 0x8000_2000, ArchPC: 0x8000_2004,
		ROBCount: 1, RAT: [32]int{0: 0, 1: 33}, X: []core.DebugReg{{Reg: 1, Val: 5}}}
	s.ROB = append(s.ROB, core.DebugROB{Idx: 0, PC: 0x8000_2000, Rd: 1})
	s.SQ = append(s.SQ, core.DebugSQ{Seq: 9, Addr: 0x8000_3000, Size: 8, Data: 1, Committed: true})

	text := captureStderr(t, func() { printDump(s, "text") })
	for _, want := range []string{"=== cycle 7 ===", "arch_pc=0x80002004", "rob[0]", "sq: 1", "rat:", "x[1]=0x5", "last_flush:"} {
		if !strings.Contains(text, want) {
			t.Fatalf("text dump missing %q", want)
		}
	}

	js := captureStderr(t, func() { printDump(s, "json") })
	var back core.FullSnapshot
	if err := json.Unmarshal([]byte(js), &back); err != nil {
		t.Fatalf("json dump does not parse: %v\n%s", err, js)
	}
	if back.Cycle != 7 || back.ArchPC != 0x8000_2004 || len(back.ROB) != 1 || len(back.SQ) != 1 {
		t.Fatalf("json dump lost fields: %+v", back)
	}
}

// The full pipeline must reproduce the trace oracle's functional result.
func TestFullMatchesTraceOnELF(t *testing.T) {
	conf := cfg.OPENPIF()
	res, err := run(testELF, conf, "both", 5_000_000, debugFlags{breakCycle: -1})
	if err != nil {
		t.Fatal(err)
	}
	f, tr := res.Full, res.Trace
	if f == nil || tr == nil {
		t.Fatal("missing mode result")
	}
	if f.ToHost != 2 || !f.ToHostOK || !f.CRCOK {
		t.Fatalf("full tohost=%d ok=%v crc=%v, want 2/true/true", f.ToHost, f.ToHostOK, f.CRCOK)
	}
	if f.Retired != tr.Retired {
		t.Fatalf("full retired %d, trace %d", f.Retired, tr.Retired)
	}
	if f.Retired != 359294 {
		t.Fatalf("full retired %d, golden 359294", f.Retired)
	}
	if f.MatchesTrace == nil || !*f.MatchesTrace {
		t.Fatalf("full does not match trace: %+v", f)
	}
	if f.TimedCycles == 0 {
		t.Fatalf("full timed window not measured")
	}
	if f.IPC <= 0 || f.Cycles == 0 {
		t.Fatalf("full counters missing: cycles=%d ipc=%f", f.Cycles, f.IPC)
	}
	if f.RedirectKills == 0 || f.MultiGroup == 0 {
		t.Fatalf("front-end attribution missing: kills=%d multigroup=%d", f.RedirectKills, f.MultiGroup)
	}
}

// Candidate B (structural F3 predictor, parallel tag word, MDP) must also
// stay within 5% of the trace oracle with the same functional result.
func TestFullCandidateBAlignment(t *testing.T) {
	res, err := run(testELF, cfg.OPENPIF(), "both", 5_000_000, debugFlags{breakCycle: -1})
	if err != nil {
		t.Fatal(err)
	}
	f, tr := res.Full, res.Trace
	if f == nil || tr == nil {
		t.Fatal("missing mode result")
	}
	if f.ToHost != 2 || !f.CRCOK || f.Retired != tr.Retired {
		t.Fatalf("cand_b functional mismatch: tohost=%d crc=%v retired=%d/%d", f.ToHost, f.CRCOK, f.Retired, tr.Retired)
	}
	gap := 100 * (float64(f.Cycles) - float64(tr.Cycles)) / float64(tr.Cycles)
	if gap > 5 || gap < -5 {
		t.Fatalf("cand_b cycle gap %.2f%% (full %d, trace %d)", gap, f.Cycles, tr.Cycles)
	}
	md := float64(f.Mispredicts) - float64(tr.Mispredicts)
	if md < 0 {
		md = -md
	}
	if tr.Mispredicts > 0 && md/float64(tr.Mispredicts) > 0.10 {
		t.Fatalf("cand_b predictor drift: full %d, trace %d", f.Mispredicts, tr.Mispredicts)
	}
}

// The fixed-window methodology stops at N cycles from reset and reports the
// cumulative counters of that window.
func TestFullFixedWindow(t *testing.T) {
	res, err := run("../coremark/testdata/coremark-hp10.elf", cfg.OPENPIF(), "full",
		20_000_000, debugFlags{window: 200_000, breakCycle: -1})
	if err != nil {
		t.Fatal(err)
	}
	f := res.Full
	if f == nil || !f.Windowed {
		t.Fatalf("window snapshot missing: %+v", f)
	}
	if f.Cycles != 200_000 {
		t.Fatalf("window cycles %d, want 200000", f.Cycles)
	}
	if f.Retired == 0 || f.FetchGroups == 0 {
		t.Fatalf("window counters empty: retired=%d launches=%d", f.Retired, f.FetchGroups)
	}
}

// A dump cycle the run never reaches is an error, and trace mode refuses the
// dynamic-pipeline observation flags.
func TestDebugFlagErrors(t *testing.T) {
	conf := cfg.OPENPIF()
	_, err := run(testELF, conf, "full", 5_000_000,
		debugFlags{dump: true, dumpStart: 9_000_000, dumpEnd: 9_000_001, format: "text", breakCycle: -1})
	if err == nil || !strings.Contains(err.Error(), "not simulated") {
		t.Fatalf("missing-cycle error = %v", err)
	}
	if _, err := run(testELF, conf, "trace", 0,
		debugFlags{dump: true, dumpStart: 1, dumpEnd: 2, format: "text", breakCycle: -1}); err == nil {
		t.Fatalf("trace mode accepted a pipeline dump")
	}
}

// A short observer window on a real image delivers the requested samples.
func TestDebugWindowOnELF(t *testing.T) {
	conf := cfg.OPENPIF()
	c := core.New(conf)
	c.SetDebugObserver(1, 40, 10, func(int64, *core.FullSnapshot) {})
	m, entry, _, err := loadELF(testELF)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.RunFull(m, entry, func(a uint64) bool { return a == m.HaltAddr }, 5_000_000); err != nil {
		t.Fatal(err)
	}
	if got := c.DebugSamples(); got != 10 {
		t.Fatalf("samples=%d, want 10", got)
	}
	if !c.DebugTruncated() {
		t.Fatalf("truncation not reported")
	}
}
