package main

import (
	"encoding/json"
	"os"
	"reflect"
	"testing"
)

// TestRTLRefsMatchCalibrationFile keeps the code table and the recorded JSON in
// sync, so a report can cite either and they cannot drift.
func TestRTLRefsMatchCalibrationFile(t *testing.T) {
	raw, err := os.ReadFile("../../calibration/rtl_refs.json")
	if err != nil {
		t.Fatalf("read calibration table: %v", err)
	}
	var doc struct {
		Refs []rtlRef `json:"refs"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse: %v", err)
	}
	if len(doc.Refs) != len(rtlRefs) {
		t.Fatalf("%d refs in the file, %d in code", len(doc.Refs), len(rtlRefs))
	}
	for i := range doc.Refs {
		if !reflect.DeepEqual(doc.Refs[i], rtlRefs[i]) {
			t.Fatalf("ref %d differs:\n file %+v\n code %+v", i, doc.Refs[i], rtlRefs[i])
		}
	}
}

// TestProvenanceLabels pins the three labels: a comparable row, an ELF row for
// a different structure, and no row at all.
func TestProvenanceLabels(t *testing.T) {
	hp := rtlRefs[0].ELFSHA256
	if p := provenanceFor(hp, "openpif_cand_b", 1000); p.Label != labelModelOnly || p.CyclesRTLRef != nil {
		t.Fatalf("different structure: label=%s ref=%v, want model_only and no ref", p.Label, p.CyclesRTLRef)
	}
	if p := provenanceFor("deadbeef", "openpif_cand_b", 1000); p.Label != labelNoRTLEquivalent {
		t.Fatalf("unknown ELF: label=%s, want no_rtl_equivalent", p.Label)
	}
	// A comparable row is only used when the structure matches.
	saved := rtlRefs[0].ComparableModelCfg
	rtlRefs[0].ComparableModelCfg = "openpif_cand_b"
	defer func() { rtlRefs[0].ComparableModelCfg = saved }()
	p := provenanceFor(hp, "openpif_cand_b", 2*rtlRefs[0].Cycles)
	if p.Label != labelRTLMatched || p.CyclesRTLRef == nil || p.RatioModelOverRTL == nil {
		t.Fatalf("matched row: %+v", p)
	}
	if got := *p.RatioModelOverRTL; got < 1.99 || got > 2.01 {
		t.Fatalf("ratio %f, want 2", got)
	}
}
