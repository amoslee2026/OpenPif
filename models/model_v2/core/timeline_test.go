package core

import (
	"testing"

	"openpif/modelv2/cfg"
)

// TestTimelineRecordsEveryRetire pins the Core.TimelineEnabled contract used
// by cmd/traceexport: every trace entry retires exactly once and gets its
// four cycle stamps, and the committed E1 redirects are a subset of the
// model's Mispredicts counter (squashed speculative instances are counted by
// the counter but have no committed trace entry, so their redirect cycles
// cannot be attributed to one).
func TestTimelineRecordsEveryRetire(t *testing.T) {
	tr := loadCoreMark(t)
	c, err := cfg.ByName("openpif_cand_b")
	if err != nil {
		t.Fatal(err)
	}
	core := New(c)
	core.TimelineEnabled = true
	st, err := core.Run(tr)
	if err != nil {
		t.Fatal(err)
	}
	if st.Retired != uint64(len(tr)) {
		t.Fatalf("retired %d of %d", st.Retired, len(tr))
	}
	if len(core.Timeline) != len(tr) {
		t.Fatalf("timeline has %d entries, trace %d", len(core.Timeline), len(tr))
	}
	var mispred, restart int
	for i := range core.Timeline {
		tl := &core.Timeline[i]
		if tl.Fetch < 0 || tl.Issue < 0 || tl.Done < 0 || tl.Retire < 0 {
			t.Fatalf("trace idx %d has an unset stage: %+v", i, *tl)
		}
		if tl.Fetch > tl.Issue || tl.Issue > tl.Done || tl.Done > tl.Retire {
			t.Fatalf("trace idx %d stages out of order: %+v", i, *tl)
		}
		if tl.Retire > int64(st.Cycles) {
			t.Fatalf("trace idx %d retires at %d after the last cycle %d", i, tl.Retire, st.Cycles)
		}
		if tl.Mispred {
			mispred++
			restart += int(tl.Restart)
		}
	}
	if uint64(mispred) > st.Mispredicts {
		t.Fatalf("committed redirects %d exceed the model's %d", mispred, st.Mispredicts)
	}
	if restart == 0 && mispred > 0 {
		t.Fatal("redirects recorded with no restart cycles")
	}
	t.Logf("trace=%d mispredict_events=%d committed=%d restart_cycles=%d",
		len(tr), st.Mispredicts, mispred, restart)
}
