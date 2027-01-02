// Command pipe runs a bare-metal ELF through the model_v2 core in dynamic
// ("full") mode, which fetches and decodes instructions from memory instead
// of consuming a precomputed trace, and optionally through the trace mode as
// a differential oracle.
//
//	go run ./cmd/pipe --elf ./cmd/coremark/testdata/coremark-i1.elf
//	go run ./cmd/pipe --elf ./cmd/coremark/testdata/coremark-hp10.elf --json out.json
//
// The program stops on the harness tohost write.  Both modes are checked
// against each other: tohost, CRC verdict and the retired instruction count
// must agree, because they are functional properties of the instruction
// stream and cannot depend on the timing path.
package main

import (
	"crypto/sha256"
	"debug/elf"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"

	"openpif/modelv2/cfg"
	"openpif/modelv2/core"
	"openpif/modelv2/mem"
)

const traceLimit = 120_000_000

// runResult is one mode's counter set plus its functional verdict.
type runResult struct {
	Mode          string  `json:"mode"`
	Cycles        uint64  `json:"cycles"`
	Retired       uint64  `json:"retired"`
	IPC           float64 `json:"ipc"`
	Loads         uint64  `json:"loads"`
	Stores        uint64  `json:"stores"`
	Branches      uint64  `json:"branches"`
	Jal           uint64  `json:"jal"`
	Jalr          uint64  `json:"jalr"`
	Mispredicts   uint64  `json:"mispredicts"`
	FlushCycles   uint64  `json:"flush_cycles"`
	StallCycles   uint64  `json:"stall_cycles"`
	LoadUseStalls uint64  `json:"load_use_stalls"`
	Forwarded     uint64  `json:"forwarded"`
	PartialFwd    uint64  `json:"partial_forwards"`
	MDPBypass     uint64  `json:"mdp_bypass"`
	MDPConflict   uint64  `json:"mdp_conflict"`
	MDPReplays    uint64  `json:"mdp_replays"`
	L1IMiss       uint64  `json:"l1i_miss"`
	L1DMiss       uint64  `json:"l1d_miss"`
	Issued        uint64  `json:"issued"`
	BranchesRes   uint64  `json:"branches_resolved"`
	FetchStalls   uint64  `json:"fetch_stall_cycles"`
	FetchMissCyc  uint64  `json:"fetch_miss_cycles"`
	RedirectStall uint64  `json:"redirect_stall_cycles"`
	FetchDeliver  uint64  `json:"fetch_deliver_cycles"`
	FetchLaunch   uint64  `json:"fetch_launch_cycles"`
	FetchGroups   uint64  `json:"fetch_launch_count"`
	IbufGate      uint64  `json:"fetch_ibuf_gate_cycles"`
	GroupLimit    uint64  `json:"fetch_group_limit_cycles"`
	IbufFull      uint64  `json:"ibuf_full_cycles"`
	FeEmpty       uint64  `json:"fe_empty_cycles"`
	IbufOccAvg    float64 `json:"ibuf_occ_avg"`
	IQEmpty       uint64  `json:"iq_empty_cycles"`
	NoReady       uint64  `json:"no_ready_cycles"`
	NoReadyIQSum  uint64  `json:"no_ready_iq_sum"`
	RobHeadBlock  uint64  `json:"rob_head_block_cycles"`
	DispRob       uint64  `json:"disp_stall_rob"`
	DispIqInt     uint64  `json:"disp_stall_iq_int"`
	DispIqMem     uint64  `json:"disp_stall_iq_mem"`
	DispIqFp      uint64  `json:"disp_stall_iq_fp"`
	DispLq        uint64  `json:"disp_stall_lq"`
	DispSq        uint64  `json:"disp_stall_sq"`
	MultiGroup    uint64  `json:"fetch_multi_group_cycles"`
	RedirectKills uint64  `json:"redirect_kills"`
	// Structural counters used by the RTL-vs-model calibration table.  They
	// are pure observations of the timing structures, never inputs.
	L2Miss         uint64            `json:"l2_miss"`
	StallICache    uint64            `json:"stall_icache_cycles"`
	StallIbufFull  uint64            `json:"stall_ibuf_full_cycles"`
	StallRedirect  uint64            `json:"stall_redirect_cycles"`
	StallMshrI     uint64            `json:"stall_mshr_i_cycles"`
	WayProbes      uint64            `json:"way_probes"`
	WayScanCycles  uint64            `json:"way_scan_cycles"`
	WayWaitCycles  uint64            `json:"way_wait_cycles"`
	WayPredWrong   uint64            `json:"way_pred_wrong"`
	SplitGroups    uint64            `json:"split_groups"`
	PrfReadStalls  uint64            `json:"prf_read_stalls"`
	PrfWriteStalls uint64            `json:"prf_write_stalls"`
	InflightStall  uint64            `json:"inflight_stall_cycles"`
	IQEmptyPart    [5]uint64         `json:"iq_empty_part"`
	IQEmptyTotal   uint64            `json:"iq_empty_part_total"`
	IQEmptyAll     uint64            `json:"iq_empty_all_cycles"`
	LoadUseEntries uint64            `json:"load_use_entries"`
	IbufWriteConf  uint64            `json:"ibuf_write_conflict_cycles"`
	WayBankConf    uint64            `json:"way_bank_conflict_cycles"`
	PrfWakeupDelay uint64            `json:"prf_wakeup_delays"`
	L1DPortStalls  uint64            `json:"l1d_port_stalls"`
	L1DStoreRMWStl uint64            `json:"l1d_store_rmw_stalls"`
	L1DStoreRMW    uint64            `json:"l1d_store_rmw"`
	L2ReqWait      uint64            `json:"l2_req_wait_cycles"`
	L2RetWait      uint64            `json:"l2_ret_wait_cycles"`
	RefillSum      uint64            `json:"redirect_refill_sum"`
	RefillCount    uint64            `json:"redirect_refill_count"`
	Replays        uint64            `json:"replays"`
	Stall          map[string]uint64 `json:"stall_breakdown"`
	WindowCycles   int64             `json:"window_cycles,omitempty"`
	Windowed       bool              `json:"windowed,omitempty"`
	ToHost         uint64            `json:"tohost"`
	ToHostOK       bool              `json:"tohost_ok"`
	Iters          uint64            `json:"iters"`
	CRCOK          bool              `json:"crc_ok"`
	TimedCycles    uint64            `json:"timed_cycles,omitempty"`
	TimedStart     uint64            `json:"timed_start,omitempty"`
	TimedStop      uint64            `json:"timed_stop,omitempty"`
	UART           string            `json:"uart,omitempty"`
	Error          string            `json:"error,omitempty"`
	IPCPerMHz      float64           `json:"cm_per_mhz,omitempty"`
	RetiredDelta   int64             `json:"retired_delta_vs_trace,omitempty"`
	MatchesTrace   *bool             `json:"matches_trace,omitempty"`
	GoldenRetired  uint64            `json:"golden_retired,omitempty"`
	GoldenMatch    *bool             `json:"golden_match,omitempty"`
}

// goldenRetired pins the known functional instruction counts of the checked-in
// images (see cmd/coremark/golden.go and the ISS).
var goldenRetired = map[string]uint64{
	"3627911d5043267064b57dca83a7501a7b27505e01293bd5245074b1ff05199b": 359294,
	"50f3828b150d303de60facdbbcc59a3538c3c40d8d21a8e3ec3d2bed43ef7732": 2992047,
}

type result struct {
	ELF       string     `json:"elf"`
	ELFSHA256 string     `json:"elf_sha256"`
	Cfg       string     `json:"cfg"`
	Full      *runResult `json:"full,omitempty"`
	Trace     *runResult `json:"trace,omitempty"`
	// Provenance separates the model's cycle count from any RTL measurement
	// of the same structure; see rtlrefs.go.
	Provenance provenance `json:"provenance"`
	// RTLReferences lists every recorded RTL point so a reader always sees
	// what exists, even when none of it is comparable.
	RTLReferences []rtlRef `json:"rtl_references,omitempty"`
	// LatencyProvenance separates spec/design-constant latencies from RTL
	// measurements (see latencyrefs.go).
	LatencyProvenance latencyProvenance `json:"latency_provenance"`
}

func main() {
	elfPath := flag.String("elf", "", "bare-metal ELF to run")
	maxCycles := flag.Int64("max-cycles", 0, "cycle cap for the full run (0 = model default)")
	jsonOut := flag.String("json", "", "write the result JSON to this file")
	mode := flag.String("mode", "full", "run mode: full (the official dynamic pipeline), trace (internal differential oracle only)")
	cfgName := flag.String("cfg", "openpif_cand_b", "configuration preset (only openpif_cand_b exists)")
	mdp := flag.Bool("mdp", false, "full mode: enable speculative memory dependence prediction (bypass + replay)")
	traceWindow := flag.String("trace-window", "", "full mode: per-cycle pipeline trace for cycles START:END (END exclusive), e.g. 1000:1100")
	traceLimit := flag.Int("trace-limit", 200, "maximum trace-window lines before truncation")
	dumpState := flag.String("dump-state", "", "full mode: full pipeline snapshot at CYCLE or every cycle in START:END")
	dumpFormat := flag.String("dump-format", "text", "snapshot format: text or json")
	breakCycle := flag.Int64("break-cycle", -1, "full mode: runtime.Breakpoint() exactly at this cycle (dlv), negative disables")
	windowCycles := flag.Int64("window-cycles", 0, "fixed-window methodology: stop after N cycles and report that window's counters")
	tune := flag.Bool("tune", false, "run the structural tuning table in full mode and print cycles/score/IPC per point")
	flag.Parse()

	if *elfPath == "" {
		fmt.Fprintln(os.Stderr, "pipe: --elf is required")
		os.Exit(2)
	}
	if *mode != "full" && *mode != "trace" && *mode != "both" {
		fmt.Fprintln(os.Stderr, "pipe: --mode must be full, trace or both")
		os.Exit(2)
	}
	if *mode != "full" {
		fmt.Fprintln(os.Stderr, "pipe: note: trace mode is an internal differential oracle; only --mode=full is a model result")
	}
	conf, err := cfg.ByName(*cfgName)
	if err != nil {
		fmt.Fprintln(os.Stderr, "pipe:", err)
		os.Exit(2)
	}
	if *mdp {
		conf.MDPEnabled, conf.StoreOrderGate = true, false
	}
	if (*traceWindow != "" || *dumpState != "" || *breakCycle >= 0) && *mode == "trace" {
		fmt.Fprintln(os.Stderr, "pipe: --trace-window/--dump-state/--break-cycle observe the dynamic pipeline and are only available in full mode (use --mode=full or --mode=both)")
		os.Exit(2)
	}
	if *dumpFormat != "text" && *dumpFormat != "json" {
		fmt.Fprintln(os.Stderr, "pipe: --dump-format must be text or json")
		os.Exit(2)
	}
	dbg := debugFlags{format: *dumpFormat, limit: *traceLimit, breakCycle: *breakCycle, window: *windowCycles}
	if *traceWindow != "" {
		if dbg.twStart, dbg.twEnd, err = parseCycleSpec(*traceWindow); err != nil {
			fmt.Fprintln(os.Stderr, "pipe: --trace-window:", err)
			os.Exit(2)
		}
		dbg.traceWindow = true
	}
	if *dumpState != "" {
		if dbg.dumpStart, dbg.dumpEnd, err = parseCycleSpec(*dumpState); err != nil {
			fmt.Fprintln(os.Stderr, "pipe: --dump-state:", err)
			os.Exit(2)
		}
		dbg.dump = true
	}

	if *tune {
		runTune(*elfPath, conf, *maxCycles)
		return
	}

	res, err := run(*elfPath, conf, *mode, *maxCycles, dbg)
	if err != nil {
		fmt.Fprintln(os.Stderr, "pipe:", err)
		os.Exit(1)
	}
	out, err := json.Marshal(res)
	if err != nil {
		fmt.Fprintln(os.Stderr, "pipe:", err)
		os.Exit(1)
	}
	fmt.Println(string(out))
	if *jsonOut != "" {
		if err := os.WriteFile(*jsonOut, append(out, '\n'), 0o644); err != nil {
			fmt.Fprintln(os.Stderr, "pipe:", err)
			os.Exit(1)
		}
	}
}

// debugFlags carries the observation request parsed from the command line.
type debugFlags struct {
	traceWindow        bool
	twStart, twEnd     int64
	dump               bool
	dumpStart, dumpEnd int64
	format             string
	limit              int
	breakCycle         int64
	window             int64
}

// parseCycleSpec parses "CYCLE" (one cycle) or "START:END" (END exclusive).
func parseCycleSpec(s string) (int64, int64, error) {
	parts := strings.Split(s, ":")
	parse := func(x string) (int64, error) {
		v, err := strconv.ParseInt(strings.TrimSpace(x), 10, 64)
		if err != nil || v < 0 {
			return 0, fmt.Errorf("bad cycle %q", x)
		}
		return v, nil
	}
	if len(parts) == 1 {
		v, err := parse(parts[0])
		if err != nil {
			return 0, 0, err
		}
		return v, v + 1, nil
	}
	if len(parts) != 2 {
		return 0, 0, fmt.Errorf("want CYCLE or START:END, got %q", s)
	}
	a, err := parse(parts[0])
	if err != nil {
		return 0, 0, err
	}
	b, err := parse(parts[1])
	if err != nil {
		return 0, 0, err
	}
	if b <= a {
		return 0, 0, fmt.Errorf("empty range %q (END must be greater than START)", s)
	}
	return a, b, nil
}

func run(path string, conf cfg.Config, mode string, maxCycles int64, dbg debugFlags) (*result, error) {
	if (dbg.dump || dbg.traceWindow) && mode == "trace" {
		return nil, fmt.Errorf("pipeline observation is only available in full mode")
	}
	if dbg.dump && dbg.traceWindow {
		return nil, fmt.Errorf("use either --trace-window or --dump-state, not both")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(raw)
	sha := hex.EncodeToString(sum[:])
	res := &result{ELF: path, ELFSHA256: sha, Cfg: conf.Name}

	var traceRetired uint64
	if mode == "trace" || mode == "both" {
		m, entry, syms, err := loadELF(path)
		if err != nil {
			return nil, err
		}
		trace, _, err := core.BuildTrace(m, entry, func() bool { return m.ToHostSet }, traceLimit)
		if err != nil {
			return nil, fmt.Errorf("trace build: %w", err)
		}
		c := core.New(conf)
		if dbg.window > 0 {
			c.SetWindow(dbg.window)
		}
		st, err := c.Run(trace)
		if err != nil {
			return nil, fmt.Errorf("trace timing: %w", err)
		}
		traceRetired = uint64(len(trace))
		res.Trace = makeResult("trace", st, m, syms, traceRetired, false)
		res.Trace.WindowCycles = dbg.window
		if _, ok := c.WindowStats(); ok {
			res.Trace.Windowed = true
		}
	}

	if mode == "full" || mode == "both" {
		m, entry, syms, err := loadELF(path)
		if err != nil {
			return nil, err
		}
		c := core.New(conf)
		c.SetBreakCycle(dbg.breakCycle)
		if dbg.window > 0 {
			c.SetWindow(dbg.window)
		}
		if dbg.traceWindow {
			c.SetDebugObserver(dbg.twStart, dbg.twEnd, dbg.limit, func(_ int64, s *core.FullSnapshot) {
				printTraceLine(s)
			})
		} else if dbg.dump {
			c.SetDebugObserver(dbg.dumpStart, dbg.dumpEnd, 0, func(_ int64, s *core.FullSnapshot) {
				printDump(s, dbg.format)
			})
		}
		st, runErr := c.RunFull(m, entry, func(addr uint64) bool { return addr == m.HaltAddr }, maxCycles)
		if (dbg.dump || dbg.traceWindow) && c.DebugSamples() == 0 {
			return nil, fmt.Errorf("requested cycle window was not simulated (run ended at cycle %d)", c.Now())
		}
		if c.DebugTruncated() {
			fmt.Fprintf(os.Stderr, "pipe: debug output truncated after %d samples (--trace-limit)\n", c.DebugSamples())
		}
		fr := makeResult("full", st, m, syms, st.Retired, true)
		fr.WindowCycles = dbg.window
		if _, ok := c.WindowStats(); ok {
			fr.Windowed = true
		}
		if runErr != nil {
			fr.Error = runErr.Error()
		}
		if g, ok := goldenRetired[sha]; ok {
			fr.GoldenRetired = g
			match := st.Retired == g
			fr.GoldenMatch = &match
		}
		res.Full = fr
	}

	if res.Full != nil && res.Trace != nil {
		delta := int64(res.Full.Retired) - int64(res.Trace.Retired)
		res.Full.RetiredDelta = delta
		match := delta == 0 && res.Full.ToHost == res.Trace.ToHost && res.Full.CRCOK == res.Trace.CRCOK
		res.Full.MatchesTrace = &match
	}
	res.RTLReferences = rtlRefs
	cycles := uint64(0)
	if res.Full != nil {
		cycles = res.Full.Cycles
	} else if res.Trace != nil {
		cycles = res.Trace.Cycles
	}
	res.Provenance = provenanceFor(sha, conf.Name, cycles)
	mt := modelTiming{
		l1iHit: int64(conf.L1IHitLatency), l1dHit: l1dProbe(conf), loadUse: int64(conf.LoadUseLat),
		l2Lat: int64(conf.L2Latency), fetchExtra: int64(conf.FetchExtraLat),
		redirectRefill: int64(conf.MispredictPenalty), aluLat: int64(conf.AluLatency),
		mulLat: int64(conf.MulLatency + 1), fpLat: int64(conf.FpLatency),
	}
	res.LatencyProvenance = latencyRows(mt)
	return res, nil
}

// makeResult converts the model counters and the architectural outcome into
// the JSON record of one mode.  timed reads the CoreMark g_start_cycle /
// g_stop_cycle globals; the full mode's mcycle is a real cycle counter, so
// their difference is the timed loop's cycle count.
// tunePoint is one structural experiment for --tune: a name, the mutations it
// applies to the model point, and whether the change is a pipeline design
// change rather than a plain configuration.  No diagnostic knob
// (PredictorPenaltyPermille, PenaltyOverride) is ever touched.
type tunePoint struct {
	name   string
	design bool
	apply  func(*cfg.Config)
}

// tunePoints is the CoreMark exploration table run in FULL mode, because the
// dynamic front end is what decides whether a wider machine or a deeper fetch
// window can actually be fed.
var tunePoints = []tunePoint{
	{"cand_b", false, func(*cfg.Config) {}},
	{"w8", false, func(c *cfg.Config) {
		c.CoreWidth, c.RetireWidth = 8, 8
		c.IssuePorts, c.AluPorts = 10, 5
		c.MulPort, c.FpPort = 5, 6
	}},
	{"rob384", false, func(c *cfg.Config) { c.RobEntries, c.PrfInt = 384, 416 }},
	{"iq192", false, func(c *cfg.Config) { c.IqInt, c.IqMem, c.IqAluCap, c.IqMulCap, c.IqBrCap = 192, 128, 96, 32, 128 }},
	{"w8+rob+iq+prf", false, func(c *cfg.Config) {
		wideBase(c)
		c.PrfIntReadPorts, c.PrfIntWritePorts = 20, 12
	}},
	{"+fe4", false, func(c *cfg.Config) { wideBase(c); c.FetchInflightGroups = 4 }},
	{"+fe6+ibuf128", false, func(c *cfg.Config) { wideBase(c); c.FetchInflightGroups, c.IbufEntries = 6, 128 }},
	{"+mem/br/loop", false, func(c *cfg.Config) {
		wideBase(c)
		c.FetchInflightGroups, c.IbufEntries = 6, 128
		c.MshrD, c.MshrI, c.L2KB = 32, 16, 2048
		c.BranchResolve, c.LoopBufRead = 4, 8
	}},
	{"design:F4 removed", true, func(c *cfg.Config) { c.FetchExtraLat = 0 }},
	{"design:F4off+wide", true, func(c *cfg.Config) { wideBase(c); c.FetchExtraLat = 0; c.FetchInflightGroups = 4 }},
	{"design:D1 decode", true, func(c *cfg.Config) { wideBase(c); c.FetchInflightGroups, c.IbufEntries = 6, 128; c.DecodeStages = 1 }},
	{"design:F4off+fe6", true, func(c *cfg.Config) { wideBase(c); c.FetchExtraLat = 0; c.FetchInflightGroups, c.IbufEntries = 6, 128 }},
	// ---- fetch-supply experiments (the measured bottleneck) ----------------
	{"bestcfg (w8+fe4)", false, func(c *cfg.Config) { wideBase(c); c.FetchInflightGroups = 4 }},
	{"bestcfg+tagports", false, func(c *cfg.Config) {
		wideBase(c)
		c.FetchInflightGroups = 4
		c.FetchTagPortShared = false // two tag/data accesses per cycle
	}},
	{"bestcfg+fetch128", false, func(c *cfg.Config) {
		wideBase(c)
		c.FetchInflightGroups = 4
		c.FetchTagPortShared = false
		c.FetchBytes, c.IbufWriteBytes, c.IbufWriteInsts = 128, 128, 16
	}},
	{"bestcfg+tag+ibuf2", false, func(c *cfg.Config) {
		wideBase(c)
		c.FetchInflightGroups = 4
		c.FetchTagPortShared = false
		c.IbufEntries, c.IbufUops = 96, 144
	}},
	{"design:F4+fe4+tag", true, func(c *cfg.Config) {
		wideBase(c)
		c.FetchExtraLat = 0
		c.FetchInflightGroups = 4
		c.FetchTagPortShared = false
	}},
	{"design:F4+fe4+tag+128", true, func(c *cfg.Config) {
		wideBase(c)
		c.FetchExtraLat = 0
		c.FetchInflightGroups = 4
		c.FetchTagPortShared = false
		c.FetchBytes, c.IbufWriteBytes, c.IbufWriteInsts = 128, 128, 16
	}},
	{"marginal:w10+12p", false, func(c *cfg.Config) {
		wideBase(c)
		c.CoreWidth, c.RetireWidth = 10, 10
		c.IssuePorts, c.AluPorts, c.MulPort, c.FpPort = 12, 7, 7, 8
		c.FetchInflightGroups, c.FetchTagPortShared = 4, false
	}},
	{"w10+12p+all", false, func(c *cfg.Config) {
		wideBase(c)
		c.CoreWidth, c.RetireWidth = 10, 10
		c.IssuePorts, c.AluPorts, c.MulPort, c.FpPort = 12, 7, 7, 8
		c.RobEntries, c.PrfInt = 512, 544
		c.FetchInflightGroups, c.FetchTagPortShared = 4, false
		c.FetchBytes, c.IbufWriteBytes, c.IbufWriteInsts = 128, 128, 16
		c.IbufEntries, c.IbufUops = 96, 144
	}},
	{"w12+12p+all", false, func(c *cfg.Config) {
		wideBase(c)
		c.CoreWidth, c.RetireWidth = 12, 12
		c.IssuePorts, c.AluPorts, c.MulPort, c.FpPort = 12, 7, 7, 8
		c.RobEntries, c.PrfInt = 512, 544
		c.FetchInflightGroups, c.FetchTagPortShared = 4, false
		c.FetchBytes, c.IbufWriteBytes, c.IbufWriteInsts = 128, 128, 16
		c.IbufEntries, c.IbufUops = 96, 144
	}},
	{"marginal:w10+12p+rob512", false, func(c *cfg.Config) {
		wideBase(c)
		c.CoreWidth, c.RetireWidth = 10, 10
		c.IssuePorts, c.AluPorts, c.MulPort, c.FpPort = 12, 7, 7, 8
		c.RobEntries, c.PrfInt = 512, 544
		c.FetchInflightGroups, c.FetchTagPortShared = 4, false
	}},
}

// wideBase applies the 8-wide structure shared by the combined points.
func wideBase(c *cfg.Config) {
	c.CoreWidth, c.RetireWidth = 8, 8
	c.IssuePorts, c.AluPorts = 10, 5
	// Keep MUL/DIV and FP above the ALU window the port scan covers.
	c.MulPort, c.FpPort = 5, 6
	c.RobEntries, c.PrfInt = 384, 416
	c.IqInt, c.IqMem, c.IqAluCap, c.IqMulCap, c.IqBrCap = 192, 128, 96, 32, 128
}

// runTune runs every tune point in full mode on one ELF and prints the table.
func runTune(path string, base cfg.Config, maxCycles int64) {
	fmt.Printf("%-20s %10s %10s %7s %7s %9s\n", "point", "cycles", "timed", "score", "ipc", "delta%")
	var baseTimed uint64
	for _, pt := range tunePoints {
		c := base
		pt.apply(&c)
		if err := c.Validate(); err != nil {
			fmt.Printf("%-20s INVALID: %v\n", pt.name, err)
			continue
		}
		res, err := run(path, c, "full", maxCycles, debugFlags{breakCycle: -1})
		if err != nil {
			fmt.Printf("%-20s ERROR: %v\n", pt.name, err)
			continue
		}
		f := res.Full
		if f == nil {
			continue
		}
		timed := f.TimedCycles
		if baseTimed == 0 {
			baseTimed = timed
		}
		score := f.IPCPerMHz
		delta := 0.0
		if baseTimed > 0 && timed > 0 {
			delta = 100 * (float64(baseTimed)/float64(timed) - 1)
		}
		mark := ""
		if pt.design {
			mark = " *"
		}
		fmt.Printf("%-20s %10d %10d %7.3f %7.3f %+9.2f%s\n", pt.name, f.Cycles, timed, score, f.IPC, delta, mark)
	}
}

func makeResult(mode string, st core.Stats, m *mem.Memory, syms map[string]uint64, retired uint64, timed bool) *runResult {
	r := &runResult{
		Mode:           mode,
		Cycles:         st.Cycles,
		Retired:        retired,
		IPC:            st.IPC(),
		Loads:          st.Loads,
		Stores:         st.Stores,
		Branches:       st.Branches,
		Jal:            st.Jal,
		Jalr:           st.Jalr,
		Mispredicts:    st.Mispredicts,
		FlushCycles:    st.FlushCycles,
		StallCycles:    st.StallCycles,
		LoadUseStalls:  st.LoadUseStalls,
		Forwarded:      st.Forwarded,
		PartialFwd:     st.PartialForwards,
		MDPBypass:      st.MDPBypass,
		MDPConflict:    st.MDPConflict,
		MDPReplays:     st.MDPReplays,
		L1IMiss:        st.L1IMiss,
		L1DMiss:        st.L1DMiss,
		Issued:         st.Issued,
		BranchesRes:    st.BranchesResolved,
		FetchStalls:    st.FetchStallCycles,
		FetchMissCyc:   st.FetchMissCycles,
		RedirectStall:  st.RedirectStallCycles,
		FetchDeliver:   st.FetchDeliverCycles,
		FetchLaunch:    st.FetchLaunchCycles,
		FetchGroups:    st.FetchLaunchCount,
		IbufGate:       st.FetchIbufGateCycles,
		GroupLimit:     st.FetchGroupLimitCycles,
		IbufFull:       st.IbufFullCycles,
		FeEmpty:        st.FeEmptyCycles,
		IQEmpty:        st.IQEmptyCycles,
		NoReady:        st.NoReadyCycles,
		NoReadyIQSum:   st.NoReadyIQSum,
		RobHeadBlock:   st.RobHeadBlockCycles,
		DispRob:        st.DispStallRob,
		DispIqInt:      st.DispStallIqInt,
		DispIqMem:      st.DispStallIqMem,
		DispIqFp:       st.DispStallIqFp,
		DispLq:         st.DispStallLq,
		DispSq:         st.DispStallSq,
		MultiGroup:     st.FetchMultiGroupCycles,
		RedirectKills:  st.RedirectKills,
		L2Miss:         st.L2Miss,
		StallICache:    st.StallICache,
		StallIbufFull:  st.StallIbufFull,
		StallRedirect:  st.StallRedirect,
		StallMshrI:     st.StallMshrI,
		WayProbes:      st.WayProbes,
		WayScanCycles:  st.WayScanCycles,
		WayWaitCycles:  st.WayWaitCycles,
		WayPredWrong:   st.WayPredWrong,
		SplitGroups:    st.SplitGroups,
		PrfReadStalls:  st.PrfReadStalls,
		PrfWriteStalls: st.PrfWriteStalls,
		InflightStall:  st.InflightStall,
		IQEmptyPart:    st.IQEmptyPart,
		IQEmptyTotal:   st.IQEmptyPart[0] + st.IQEmptyPart[1] + st.IQEmptyPart[2] + st.IQEmptyPart[3] + st.IQEmptyPart[4],
		IQEmptyAll:     st.IQEmptyAll,
		LoadUseEntries: st.LoadUseEntries,
		IbufWriteConf:  st.IBufWriteConflictCycles,
		WayBankConf:    st.WayBankConflictCycles,
		PrfWakeupDelay: st.PrfWakeupDelays,
		L1DPortStalls:  st.L1DPortStalls,
		L1DStoreRMWStl: st.L1DStoreRMWStalls,
		L1DStoreRMW:    st.L1DStoreRMW,
		L2ReqWait:      st.L2ReqWait,
		L2RetWait:      st.L2RetWait,
		RefillSum:      st.RedirectRefillSum,
		RefillCount:    st.RedirectRefillCount,
		Replays:        st.Replays,
		Stall:          st.Stall.ByName(),
		ToHost:         m.ToHost,
		ToHostOK:       m.ToHostSet && m.ToHost != 0,
		UART:           string(m.Out),
	}
	if r.ToHostOK {
		r.Iters = m.ToHost - 1
	}
	if r.Cycles > 0 {
		r.IbufOccAvg = float64(st.IbufOccSum) / float64(r.Cycles)
	}
	r.CRCOK = strings.Contains(string(m.Out), "Correct operation validated") && r.ToHostOK
	if timed {
		if s, ok := symbolU64(m, syms, "g_start_cycle"); ok {
			if e, ok := symbolU64(m, syms, "g_stop_cycle"); ok && e > s {
				r.TimedStart, r.TimedStop = s, e
				r.TimedCycles = e - s
				if r.Iters > 0 {
					r.IPCPerMHz = float64(r.Iters) * 1e6 / float64(e-s)
				}
			}
		}
	}
	return r
}

// symbolU64 reads a global symbol's value from memory.
func symbolU64(m *mem.Memory, syms map[string]uint64, name string) (uint64, bool) {
	a, ok := syms[name]
	if !ok || a == 0 {
		return 0, false
	}
	v, err := m.ReadU64(a)
	return v, err == nil
}

func loadELF(path string) (*mem.Memory, uint64, map[string]uint64, error) {
	f, err := elf.Open(path)
	if err != nil {
		return nil, 0, nil, err
	}
	defer f.Close()
	if f.Machine != elf.EM_RISCV || f.Class != elf.ELFCLASS64 {
		return nil, 0, nil, fmt.Errorf("%s: not an RV64 ELF", path)
	}
	m := mem.New()
	for _, p := range f.Progs {
		if p.Type != elf.PT_LOAD {
			continue
		}
		if p.Filesz > 0 {
			buf := make([]byte, p.Filesz)
			if _, err := p.ReadAt(buf, 0); err != nil {
				return nil, 0, nil, fmt.Errorf("segment %#x: %w", p.Vaddr, err)
			}
			if err := m.LoadBytes(p.Vaddr, buf); err != nil {
				return nil, 0, nil, err
			}
		}
		if p.Memsz > p.Filesz {
			if err := m.ZeroBytes(p.Vaddr+p.Filesz, p.Memsz-p.Filesz); err != nil {
				return nil, 0, nil, err
			}
		}
	}
	syms, err := f.Symbols()
	if err != nil {
		return nil, 0, nil, err
	}
	table := make(map[string]uint64, len(syms))
	for _, s := range syms {
		table[s.Name] = s.Value
	}
	return m, f.Entry, table, nil
}

// printTraceLine writes one compact per-cycle pipeline record.
func printTraceLine(s *core.FullSnapshot) {
	fmt.Fprintf(os.Stderr,
		"cyc=%d pc=%#x grants=%d done=%d commit=%d resolve=%d mis=%d flush=%s stall=%s rob=%d head=%d tail=%d iq=%d/%d/%d lq=%d sq=%d IF=%s ID=%s EX=%s MEM=%s WB=%s\n",
		s.Cycle, s.FetchPC, s.Events.Grants, s.Events.Completed, s.Events.Committed,
		s.Events.Resolved, s.Events.Mispredicts, dash(s.Events.Flush), dash(s.Events.Stall),
		s.ROBCount, s.ROBHead, s.ROBTail,
		len(s.IntIQ), len(s.MemIQ), len(s.FpIQ), len(s.LQ), len(s.SQ),
		pcList(s.Stages.IF), pcList(s.Stages.ID), pcList(s.Stages.EX), pcList(s.Stages.MEM), pcList(s.Stages.WB))
}

func dash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

func pcList(pcs []uint64) string {
	if len(pcs) == 0 {
		return "-"
	}
	var sb strings.Builder
	for i, pc := range pcs {
		if i > 0 {
			sb.WriteByte(',')
		}
		fmt.Fprintf(&sb, "%#x", pc)
	}
	return sb.String()
}

// printDump writes the complete pipeline snapshot, text or one JSON line.
func printDump(s *core.FullSnapshot, format string) {
	if format == "json" {
		b, err := json.Marshal(s)
		if err != nil {
			fmt.Fprintln(os.Stderr, "pipe: dump:", err)
			return
		}
		fmt.Fprintln(os.Stderr, string(b))
		return
	}
	fmt.Fprintf(os.Stderr, "=== cycle %d ===\n", s.Cycle)
	fmt.Fprintf(os.Stderr, "pc=%#x arch_pc=%#x halted=%v\n", s.FetchPC, s.ArchPC, s.Halted)
	fmt.Fprintf(os.Stderr, "events: grants=%d completed=%d committed=%d resolved=%d mispredicts=%d flush=%s stall=%s\n",
		s.Events.Grants, s.Events.Completed, s.Events.Committed, s.Events.Resolved,
		s.Events.Mispredicts, dash(s.Events.Flush), dash(s.Events.Stall))
	fmt.Fprintf(os.Stderr, "stages: IF=%s ID=%s EX=%s MEM=%s WB=%s\n",
		pcList(s.Stages.IF), pcList(s.Stages.ID), pcList(s.Stages.EX), pcList(s.Stages.MEM), pcList(s.Stages.WB))
	if s.FetchGrp != nil {
		fmt.Fprintf(os.Stderr, "fetch_group: start=%#x end=%#x pc=%#x ready=%d miss=%v\n",
			s.FetchGrp.Start, s.FetchGrp.End, s.FetchGrp.PC, s.FetchGrp.Ready, s.FetchGrp.Miss)
	} else {
		fmt.Fprintln(os.Stderr, "fetch_group: -")
	}
	fmt.Fprintf(os.Stderr, "rob: head=%d tail=%d count=%d\n", s.ROBHead, s.ROBTail, s.ROBCount)
	for _, r := range s.ROB {
		fmt.Fprintf(os.Stderr, "  rob[%d] pc=%#x rd=%d issued=%v done=%v store=%v exc=%v\n",
			r.Idx, r.PC, r.Rd, r.Issued, r.Done, r.Store, r.Exc)
	}
	printIQ := func(name string, q []core.DebugUop) {
		fmt.Fprintf(os.Stderr, "%s: %d\n", name, len(q))
		for _, u := range q {
			fmt.Fprintf(os.Stderr, "  pc=%#x rd=%d rob=%d seq=%d ready=%v age=%d fu=%s\n",
				u.PC, u.Rd, u.Rob, u.Seq, u.Ready, u.Age, u.FU)
		}
	}
	printIQ("iq_int", s.IntIQ)
	printIQ("iq_mem", s.MemIQ)
	printIQ("iq_fp", s.FpIQ)
	fmt.Fprintf(os.Stderr, "lq: %d\n", len(s.LQ))
	for _, e := range s.LQ {
		fmt.Fprintf(os.Stderr, "  seq=%d addr=%#x size=%d valid=%v\n", e.Seq, e.Addr, e.Size, e.Valid)
	}
	fmt.Fprintf(os.Stderr, "sq: %d\n", len(s.SQ))
	for _, e := range s.SQ {
		fmt.Fprintf(os.Stderr, "  seq=%d addr=%#x size=%d data=%#x strb=%#x addr_valid=%v committed=%v valid=%v\n",
			e.Seq, e.Addr, e.Size, e.Data, e.Strb, e.AddrValid, e.Committed, e.Valid)
	}
	fmt.Fprintf(os.Stderr, "rat:")
	for _, p := range s.RAT {
		fmt.Fprintf(os.Stderr, " %d", p)
	}
	fmt.Fprintln(os.Stderr)
	for _, r := range s.X {
		fmt.Fprintf(os.Stderr, "x[%d]=%#x\n", r.Reg, r.Val)
	}
	for _, r := range s.F {
		fmt.Fprintf(os.Stderr, "f[%d]=%#x\n", r.Reg, r.Val)
	}
	fmt.Fprintf(os.Stderr, "bpu: mode=%s ghr=%#x ras=%v\n", s.BPU.Mode, s.BPU.GHR, s.BPU.RAS)
	fmt.Fprintf(os.Stderr, "last_flush: cycle=%d pc=%#x target=%#x reason=%s\n",
		s.FlushAge, s.FlushPC, s.FlushTo, dash(s.FlushWhy))
}
