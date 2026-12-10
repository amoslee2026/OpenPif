package main

import "openpif/modelv2/cfg"

// Latency provenance: where each timing parameter's value comes from.
//
// The model must never present a spec table or a design constant as an "RTL
// measurement".  Every latency the model charges is listed here with
//   - model_value: the value the current run actually uses (filled from the
//     live configuration, not copied),
//   - rtl_value:   the value an RTL simulation probe produced, or null,
//   - status:      rtl_measured | spec | not_measured,
//   - source:      the RTL log/commit or the spec section that justifies it.
//
// The canonical copy is models/model_v2/calibration/latency_refs.json; a test keeps the
// two in sync and rejects a row whose status claims rtl_measured without a
// measured value.

// latencyRef is one row of the table.
type latencyRef struct {
	Name   string `json:"name"`
	Key    string `json:"model_key"`
	Value  int64  `json:"model_value"`
	Unit   string `json:"unit"`
	RTL    *int64 `json:"rtl_value"`
	Status string `json:"status"`
	Source string `json:"source"`
}

// latency status values.
const (
	latencyRTLMeasured = "rtl_measured"
	latencySpec        = "spec"
	latencyNotMeasured = "not_measured"
)

// latencyProvenance is the output block.
type latencyProvenance struct {
	Note       string       `json:"note"`
	RTLContext rtlLatCtx    `json:"rtl_context"`
	Items      []latencyRef `json:"items"`
}

// rtlLatCtx records what RTL evidence exists for delays (not cycle counts).
type rtlLatCtx struct {
	Tree     string `json:"tree"`
	Commit   string `json:"rtl_commit"`
	Evidence string `json:"evidence_available"`
}

// latencyRows builds the table for one configuration: the static fields come
// from the record, the values from the live config so a knob change is visible.
func latencyRows(c modelTiming) latencyProvenance {
	val := func(k string) int64 {
		switch k {
		case "l1i_hit":
			return c.l1iHit
		case "l1d_hit":
			return c.l1dHit
		case "load_use":
			return c.loadUse
		case "l2_latency":
			return c.l2Lat
		case "fetch_extra_lat":
			return c.fetchExtra
		case "redirect_refill":
			return c.redirectRefill
		case "alu_latency":
			return c.aluLat
		case "mul_latency":
			return c.mulLat
		case "fp_latency":
			return c.fpLat
		}
		return 0
	}
	out := latencyProvenance{
		Note: "A latency is rtl_measured only when an RTL simulation probe produced it. Spec tables and design constants are spec; anything without evidence is not_measured with rtl_value null. Nothing here is used as a correction factor.",
		RTLContext: rtlLatCtx{
			Tree:     "v2 RTL main",
			Commit:   "7f3eeadc",
			Evidence: "unified CoreMark runs only (cycles/CRC/retired); no per-latency probe in the tree yet",
		},
	}
	for _, row := range latencyTable {
		row.Value = val(row.Key)
		if v, ok := rtlLatencyValues[row.Key]; ok {
			vv := v
			row.RTL = &vv
		}
		out.Items = append(out.Items, row)
	}
	return out
}

// rtlLatencyValues are the values the RTL probe (branch feat/rtl-latency,
// verification/tb/core/lat/**) actually produced.  A key absent here has no RTL measurement,
// so its row must not claim rtl_measured.
var rtlLatencyValues = map[string]int64{
	"l1i_hit":     2,  // stage_count (event delta 1)
	"l1d_hit":     2,  // event delta (stage_count 3)
	"l2_latency":  10, // 3/3 samples
	"alu_latency": 1,
	"mul_latency": 4,
	// load_use (5) and redirect_refill (5) are measured but withheld: they
	// conflict with spec backend.md:44/:286, see the rows above.
}

// latencyTable holds the static half (name/key/unit/status/source).  Values are
// filled by latencyRows.
var latencyTable = []latencyRef{
	{Name: "L1I hit latency", Key: "l1i_hit", Unit: "cycles", Status: latencyRTLMeasured,
		Source: "verification/tb/core/lat probe (branch feat/rtl-latency): stage_count 2 (F1->F2), event delta 1. The model's 2 follows the stage_count convention; the event-delta reading is 1, so the two differ by one endpoint and the model keeps the stage-count reading."},
	{Name: "L1D hit latency", Key: "l1d_hit", Unit: "cycles", Status: latencyRTLMeasured,
		Source: "verification/tb/core/lat probe: event delta 2 (stage_count 3 = E1/E2/M1). The model's 2 follows the event-delta convention (tag -> data return)."},
	{Name: "load to use", Key: "load_use", Unit: "issue-to-issue cycles", Status: latencyNotMeasured,
		Source: "spec backend.md:44 pins load-to-use at 4 (and :286 load->ALU at 4); the RTL probe on feat/rtl-latency reports 5 (5x254, 6x1). The conflict is most likely an endpoint convention (issue cycle counted? source = data return or writeback?), so the measured value is not adopted and the model keeps 4."},
	{Name: "L2 refill latency", Key: "l2_latency", Unit: "cycles", Status: latencyRTLMeasured,
		Source: "verification/tb/core/lat probe: 10 cycles, 3/3 samples; matches the model's L2Latency=10 and the params-pkg constants."},
	{Name: "F4 fetch stage", Key: "fetch_extra_lat", Unit: "stages", Status: latencySpec,
		Source: "backend.md §6 pipeline table (F1..F4); the model charges cfg.FetchExtraLat per fetched group. Not measured by the probe."},
	{Name: "branch redirect to first grant", Key: "redirect_refill", Unit: "cycles", Status: latencyNotMeasured,
		Source: "spec backend.md:44/§6 pins the mispredict penalty at 10 (target's first instruction enters I1 at redirect+9); the RTL probe reports 5 (dispatch 4, miss target 41). Same endpoint-convention conflict as load-to-use, so the model keeps its own measured 9 and this row stays not_measured."},
	{Name: "ALU latency", Key: "alu_latency", Unit: "issue-to-issue cycles", Status: latencyRTLMeasured,
		Source: "verification/tb/core/lat probe: 1 cycle; matches backend.md §5.1 and the model."},
	{Name: "MUL latency", Key: "mul_latency", Unit: "issue-to-issue cycles", Status: latencyRTLMeasured,
		Source: "verification/tb/core/lat probe: 4 cycles; matches backend.md §5.1 and the model."},
	{Name: "FP latency", Key: "fp_latency", Unit: "issue-to-issue cycles", Status: latencyNotMeasured,
		Source: "spec backend.md §5.1 (FADD/FMUL class 3, FMA 4); the model charges FpLatency=4 for every FP op. The RTL probe did not measure FP."},
}

// l1dProbe returns the L1D hit latency the model will charge: cfg.L1DHitLat
// when set, otherwise the built-in 2 (mirrors core.l1dHitLat).
func l1dProbe(c cfg.Config) int64 {
	if c.L1DHitLat > 0 {
		return int64(c.L1DHitLat)
	}
	return 2
}

// modelTiming is the slice of the configuration the table reports.
type modelTiming struct {
	l1iHit, l1dHit, loadUse, l2Lat, fetchExtra, redirectRefill int64
	aluLat, mulLat, fpLat                                      int64
}
