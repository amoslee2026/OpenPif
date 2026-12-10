package main

// RTL reference points for the model's cycle counts.
//
// The Go model is an exploration tool: its cycle count is a *model* number and
// must always be reported next to whatever RTL measurement exists, or labelled
// as having no RTL equivalent.  This table is a record of RTL runs; it is never
// applied as a multiplier to a model score.
//
// A row is comparable to a model run only when
//   - the ELF sha256 matches, and
//   - `comparableModelCfg` names the model preset whose structure the RTL row
//     was built to match.
// When no row matches, the model output must say label="no_rtl_equivalent".
// The canonical copy of this table is models/model_v2/calibration/rtl_refs.json; a
// test keeps the two in sync.

// rtlRef is one measured RTL point.
type rtlRef struct {
	ID        string `json:"id"`
	Tree      string `json:"tree"`
	RTLCommit string `json:"rtl_commit"`
	RTLCfg    string `json:"rtl_cfg"`
	ModelCfg  string `json:"model_cfg"`
	// ComparableModelCfg is the model preset name this row may be compared
	// against (empty when no model point has the same structure).
	ComparableModelCfg string `json:"comparable_model_cfg"`
	ELF                string `json:"elf"`
	ELFSHA256          string `json:"elf_sha256"`
	Cycles             uint64 `json:"cycles"`
	Retired            uint64 `json:"retired"`
	CRCOK              bool   `json:"crc_ok"`
	Source             string `json:"source"`
}

var rtlRefs = []rtlRef{
	{
		ID: "rtl-main-2026-11-19-hp10", Tree: "v2 RTL main", RTLCommit: "7f3eeadc",
		RTLCfg:   "parallel 8-way L1I tag word + WAY_PRED_EN=1; BPU_V2=1 (BTB_2SLOT=0); ROB_INFLIGHT_MAX=128; MDP disabled, STORE_ORDER gate; loop buffer not armed (mhint.LPE=0)",
		ModelCfg: "openpif_cand_b",
		// The RTL row's own structure is the mirror preset, not the cand_b
		// exploration point the cycles were originally reported against.
		ComparableModelCfg: "openpif_rtl_mirror",
		ELF:                "coremark-hp10", ELFSHA256: "50f3828b150d303de60facdbbcc59a3538c3c40d8d21a8e3ec3d2bed43ef7732",
		Cycles: 2982021, Retired: 2992051, CRCOK: true,
		Source: "RTL PMU full run, Verilator, +mem_latency=1; run after tag+pred merge (main tree at 7f3eeadc)",
	},
	{
		ID: "rtl-main-2026-11-19-i1", Tree: "v2 RTL main", RTLCommit: "7f3eeadc",
		RTLCfg:   "parallel 8-way L1I tag word + WAY_PRED_EN=1; BPU_V2=1 (BTB_2SLOT=0); ROB_INFLIGHT_MAX=128; MDP disabled, STORE_ORDER gate; loop buffer not armed (mhint.LPE=0)",
		ModelCfg: "openpif_cand_b",
		// See the hp10 row: the comparable point is the RTL mirror preset.
		ComparableModelCfg: "openpif_rtl_mirror",
		ELF:                "coremark-i1", ELFSHA256: "3627911d5043267064b57dca83a7501a7b27505e01293bd5245074b1ff05199b",
		Cycles: 342195, Retired: 359294, CRCOK: true,
		Source: "RTL PMU full run, Verilator, +mem_latency=1; run after tag+pred merge (main tree at 7f3eeadc)",
	},
}

// provenance is the "where do these cycles come from" block of one run.
type provenance struct {
	CyclesModel       uint64   `json:"cycles_model"`
	CyclesRTLRef      *uint64  `json:"cycles_rtl_ref,omitempty"`
	RatioModelOverRTL *float64 `json:"ratio_model_over_rtl,omitempty"`
	// Label is rtl_matched (same ELF and same structure), model_only (an RTL
	// row exists for the ELF but not for this structure) or
	// no_rtl_equivalent (no RTL row at all).
	Label string `json:"label"`
	RefID string `json:"rtl_ref_id,omitempty"`
	Note  string `json:"note,omitempty"`
}

// provLabel values.
const (
	labelRTLMatched      = "rtl_matched"
	labelModelOnly       = "model_only"
	labelNoRTLEquivalent = "no_rtl_equivalent"
)

// provenanceFor builds the provenance block of one run: the model's own cycle
// count plus, only when the structure and ELF match, the RTL measurement.
func provenanceFor(elfSHA, cfgName string, cycles uint64) provenance {
	p := provenance{CyclesModel: cycles, Label: labelNoRTLEquivalent}
	var sameELF *rtlRef
	for i := range rtlRefs {
		r := &rtlRefs[i]
		if r.ELFSHA256 != elfSHA {
			continue
		}
		sameELF = r
		if r.ComparableModelCfg != "" && r.ComparableModelCfg == cfgName {
			c := r.Cycles
			ratio := float64(cycles) / float64(c)
			p.CyclesRTLRef = &c
			p.RatioModelOverRTL = &ratio
			p.Label = labelRTLMatched
			p.RefID = r.ID
			p.Note = "model and RTL rows describe the same structure; the difference is reported, never corrected"
			return p
		}
	}
	if sameELF != nil {
		p.Label = labelModelOnly
		p.RefID = sameELF.ID
		p.Note = "an RTL row exists for this ELF but for a different microarchitecture (" + sameELF.RTLCfg + "); the model cycles are NOT comparable to it"
		return p
	}
	p.Note = "no RTL measurement exists for this ELF"
	return p
}
