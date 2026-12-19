package main

import (
	"encoding/json"
	"os"
	"testing"

	"openpif/modelv2/cfg"
)

// TestLatencyRefsMatchCalibrationFile keeps the code table and the recorded
// JSON in sync on the static fields, and checks the recorded model values
// match the default configuration.
func TestLatencyRefsMatchCalibrationFile(t *testing.T) {
	raw, err := os.ReadFile("../../calibration/latency_refs.json")
	if err != nil {
		t.Fatalf("read latency table: %v", err)
	}
	var doc struct {
		Items []latencyRef `json:"items"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse: %v", err)
	}
	if len(doc.Items) != len(latencyTable) {
		t.Fatalf("%d items in the file, %d in code", len(doc.Items), len(latencyTable))
	}
	c := cfg.OPENPIF()
	live := latencyRows(modelTiming{
		l1iHit: int64(c.L1IHitLatency), l1dHit: l1dProbe(c), loadUse: int64(c.LoadUseLat),
		l2Lat: int64(c.L2Latency), fetchExtra: int64(c.FetchExtraLat),
		redirectRefill: int64(c.MispredictPenalty), aluLat: int64(c.AluLatency),
		mulLat: int64(c.MulLatency + 1), fpLat: int64(c.FpLatency - 1),
	})
	for i := range doc.Items {
		f, g := doc.Items[i], latencyTable[i]
		if f.Name != g.Name || f.Key != g.Key || f.Unit != g.Unit || f.Status != g.Status || f.Source != g.Source {
			t.Fatalf("item %d differs:\n file %+v\n code %+v", i, f, g)
		}
		if f.Value != live.Items[i].Value {
			t.Fatalf("%s: recorded model_value %d, live %d", f.Name, f.Value, live.Items[i].Value)
		}
	}
}

// TestLatencyProvenanceRules enforces the labelling discipline: every row has
// the four fields, rtl_value is null unless the status says rtl_measured, and
// no row may claim an RTL measurement while the tree has no latency probe.
func TestLatencyProvenanceRules(t *testing.T) {
	c := cfg.OPENPIF()
	p := latencyRows(modelTiming{l1iHit: 2, l1dHit: 2, loadUse: 4, l2Lat: 10, fetchExtra: 1, redirectRefill: 9, aluLat: 1, mulLat: 4, fpLat: 3})
	if len(p.Items) < 7 {
		t.Fatalf("only %d latency rows, want at least 7", len(p.Items))
	}
	want := map[string]bool{"L1I hit latency": true, "L1D hit latency": true, "load to use": true,
		"L2 refill latency": true, "F4 fetch stage": true, "branch redirect to first grant": true,
		"ALU latency": true, "MUL latency": true, "FP latency": true}
	for _, it := range p.Items {
		if it.Name == "" || it.Key == "" || it.Unit == "" || it.Status == "" || it.Source == "" {
			t.Fatalf("incomplete row: %+v", it)
		}
		if it.Status != latencyRTLMeasured && it.RTL != nil {
			t.Fatalf("%s: rtl_value %v with status %s", it.Name, *it.RTL, it.Status)
		}
		if it.Status == latencyRTLMeasured && it.RTL == nil {
			t.Fatalf("%s: claims rtl_measured without a value", it.Name)
		}
		// A row may only be rtl_measured when the probe actually produced a
		// value for it, and the two rows whose probe value conflicts with the
		// spec must stay unadopted.
		if it.Status == latencyRTLMeasured {
			if _, ok := rtlLatencyValues[it.Key]; !ok {
				t.Fatalf("%s: rtl_measured without a probe value", it.Name)
			}
			if it.Name == "load to use" || it.Name == "branch redirect to first grant" {
				t.Fatalf("%s: measured value %d conflicts with spec backend.md and must not be adopted", it.Name, *it.RTL)
			}
		}
		if it.Status != latencySpec && it.Status != latencyNotMeasured && it.Status != latencyRTLMeasured {
			t.Fatalf("%s: bad status %q", it.Name, it.Status)
		}
		delete(want, it.Name)
	}
	for name := range want {
		t.Fatalf("missing required latency row %q", name)
	}
	_ = c
}
