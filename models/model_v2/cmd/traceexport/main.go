// Command traceexport dumps the program-order instruction trace of a
// bare-metal ELF, together with aggregate statistics and the effective
// microarchitecture configuration of the timing model.
//
//	go run ./cmd/traceexport \
//	    --elf /tmp/newtest/coremark-hp10/coremark-10.elf \
//	    --cfg openpif_cand_b \
//	    --dir ../wt/xls-coremark/workload --name coremark-hp10
//
// The functional stream comes from core.BuildTrace (isa.Decode/Exec), so it is
// identical to the stream cmd/coremark feeds the cycle model.  The trace is
// written in program order, one record per retired instruction:
//
//	idx  pc  nextpc  class  rd  rs1  rs2  taken  mem_addr  mem_size  mispred  restart  len
//
// idx        0-based program-order retirement index
// pc,nextpc  hex, architectural PC and architectural next PC
// class      numeric class enum (see class_enum in the stats JSON)
// rd,rs1,rs2 architectural register numbers, -1 when the instruction has no
//
//	such operand (see stats.json "registers" for the namespace rules)
//
// taken      1 when nextpc != pc + instruction length
// mem_addr   hex effective address of a load/store/AMO/LR/SC, else 0
// mem_size   access size in bytes for a memory operation, else 0
// mispred    1 when the openpif structural predictor mispredicted this
//
//	control transfer in the timed model run, else 0
//
// restart    refetch bubble cycles the redirect charged, else 0
// len        instruction length in bytes (2 for RVC, 4 otherwise)
//
// The timing model is always run (with Core.TimelineEnabled) because the last
// two columns are observations of that run, not of the functional stream: they
// are the model's own redirect decisions (core.resolveBranches), including
// loop-buffer-served control flow, so they cannot be re-derived from the TSV
// alone.  They are an oracle for a trace consumer, not an input to it.
//
// The command also writes:
//   - the first --window instructions of the same file (default 200k) as a
//     byte-identical prefix, for the DSLX side's fixed-window experiments;
//   - a stats JSON (class mix, branch/load/store counts, unique PCs, per-1000
//     class mix, destination->next-use dependency distance histogram, and the
//     model counters used for the cross-check);
//   - the effective cfg.Config of the preset, every knob with its value;
//   - optionally (--timeline) the per-uop uop_timeline.tsv of the model run.
package main

import (
	"compress/gzip"
	"crypto/sha256"
	"debug/elf"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strconv"

	"openpif/modelv2/cfg"
	"openpif/modelv2/core"
	"openpif/modelv2/isa"
	"openpif/modelv2/mem"
)

// Instruction classes of the trace.  The numeric values are the TSV class
// column and are published in the stats JSON header.
const (
	clsALU = iota
	clsMUL
	clsDIV
	clsBR
	clsJAL
	clsJALR
	clsLOAD
	clsSTORE
	clsFP
	clsCSR
	clsOTHER
)

var classNames = [...]string{"ALU", "MUL", "DIV", "BR", "JAL", "JALR", "LOAD", "STORE", "FP", "CSR", "OTHER"}

// classOf maps a decoded instruction to the trace class.  FP instructions get
// FP regardless of the integer Class they reuse; AMO/LR-SC/fence/system and
// anything unexpected fold into OTHER.
func classOf(in isa.Inst) int {
	if in.FpOp != isa.FpNone {
		return clsFP
	}
	switch in.Class {
	case isa.ClassLui, isa.ClassAuipc, isa.ClassOpImm, isa.ClassOp,
		isa.ClassOpImm32, isa.ClassOp32, isa.ClassNop:
		return clsALU
	case isa.ClassMul:
		return clsMUL
	case isa.ClassDiv:
		return clsDIV
	case isa.ClassBranch:
		return clsBR
	case isa.ClassJal:
		return clsJAL
	case isa.ClassJalr:
		return clsJALR
	case isa.ClassLoad:
		return clsLOAD
	case isa.ClassStore:
		return clsSTORE
	case isa.ClassCsr, isa.ClassSystem:
		return clsCSR
	}
	return clsOTHER
}

// operands is the resolved operand set of one instruction: which register
// numbers the instruction really names, and in which register file they live.
type operands struct {
	rd, rs1, rs2 int  // -1 when the instruction does not name that operand
	rdF          bool // rd lives in the fp file
	rs1F, rs2F   bool // rs1/rs2 live in the fp file
}

// decodeOperands resolves the actual architectural operands.  isa.Inst already
// normalises the encoding residue that carries no meaning for the class (a
// store's bits 7:11 are not a destination register, a lui has no rs1), so this
// table only has to know which of the normalised fields a class reads or
// writes.  The only field that still holds non-register bits is the CSR
// immediate form: there rs1 is zimm, so the register form is recovered from
// funct3.
func decodeOperands(in isa.Inst) operands {
	o := operands{rd: -1, rs1: -1, rs2: -1}
	if in.FpOp != isa.FpNone {
		return fpOperands(in, o)
	}
	switch in.Class {
	case isa.ClassLui, isa.ClassAuipc:
		o.rd = int(in.Rd)
	case isa.ClassJal:
		o.rd = int(in.Rd)
	case isa.ClassJalr:
		o.rd, o.rs1 = int(in.Rd), int(in.Rs1)
	case isa.ClassBranch:
		o.rs1, o.rs2 = int(in.Rs1), int(in.Rs2)
	case isa.ClassLoad:
		o.rd, o.rs1 = int(in.Rd), int(in.Rs1)
	case isa.ClassStore:
		o.rs1, o.rs2 = int(in.Rs1), int(in.Rs2)
	case isa.ClassOpImm, isa.ClassOpImm32:
		o.rd, o.rs1 = int(in.Rd), int(in.Rs1)
	case isa.ClassOp, isa.ClassOp32, isa.ClassMul, isa.ClassDiv:
		o.rd, o.rs1, o.rs2 = int(in.Rd), int(in.Rs1), int(in.Rs2)
	case isa.ClassAmo:
		o.rd, o.rs1, o.rs2 = int(in.Rd), int(in.Rs1), int(in.Rs2)
	case isa.ClassLrSc:
		o.rd, o.rs1 = int(in.Rd), int(in.Rs1)
		if in.AmoOp == isa.AmoSc {
			o.rs2 = int(in.Rs2)
		}
	case isa.ClassCsr:
		o.rd = int(in.Rd)
		if f3 := in.Raw >> 12 & 7; f3 >= 1 && f3 <= 3 { // csrrw/src, not zimm forms
			o.rs1 = int(in.Rs1)
		}
	}
	return o
}

// fpOperands resolves the register files of an FP instruction.  The isa reuses
// the integer Class for FP loads/stores/arith, so FpOp decides which operands
// are f-registers; a base-address operand and a value moved to/from the
// integer file are x-registers.
func fpOperands(in isa.Inst, o operands) operands {
	switch in.FpOp {
	case isa.FpLoadH: // flh: x base -> f dest
		o.rd, o.rdF, o.rs1 = int(in.Rd), true, int(in.Rs1)
	case isa.FpStoreH: // fsh: x base + f data
		o.rs1, o.rs2, o.rs2F = int(in.Rs1), int(in.Rs2), true
	case isa.FpMvXH: // fmv.x.h: f source -> x dest
		o.rd, o.rs1, o.rs1F = int(in.Rd), int(in.Rs1), true
	case isa.FpMvHX: // fmv.h.x: x source -> f dest
		o.rd, o.rdF, o.rs1 = int(in.Rd), true, int(in.Rs1)
	case isa.FpClassH, isa.FpCvtWH, isa.FpCvtWuH, isa.FpCvtLH, isa.FpCvtLuH:
		o.rd, o.rs1, o.rs1F = int(in.Rd), int(in.Rs1), true
	case isa.FpCvtHW, isa.FpCvtHWu, isa.FpCvtHL, isa.FpCvtHLu:
		o.rd, o.rdF, o.rs1 = int(in.Rd), true, int(in.Rs1)
	case isa.FpCvtSH, isa.FpCvtDH, isa.FpCvtHS, isa.FpCvtHD:
		o.rd, o.rdF, o.rs1, o.rs1F = int(in.Rd), true, int(in.Rs1), true
	case isa.FpEqH, isa.FpLtH, isa.FpLeH:
		o.rd, o.rs1, o.rs1F, o.rs2, o.rs2F = int(in.Rd), int(in.Rs1), true, int(in.Rs2), true
	case isa.FpSqrtH:
		o.rd, o.rdF, o.rs1, o.rs1F = int(in.Rd), true, int(in.Rs1), true
	default:
		// add/sub/mul/div/sign-injection/min/max and the fused multiply-adds:
		// two f sources, f destination.  The fma addend (Rs3) is not a column
		// of this trace and the model does not track it as a dependency
		// (core.prfOperands), so it is not resolved here either.
		o.rd, o.rdF = int(in.Rd), true
		o.rs1, o.rs1F = int(in.Rs1), true
		o.rs2, o.rs2F = int(in.Rs2), true
	}
	return o
}

// depHist is the destination->next-use distance histogram.  Exact distances
// 1..depExact are counted individually; longer ones are bucketed by doubling
// range so the JSON stays bounded.
const depExact = 64

var depBuckets = []struct {
	lo, hi int64 // inclusive; hi = 0 means "no upper bound"
	key    string
}{
	{65, 128, "65-128"},
	{129, 256, "129-256"},
	{257, 512, "257-512"},
	{513, 1024, "513-1024"},
	{1025, 4096, "1025-4096"},
	{4097, 0, ">4096"},
}

type depHist struct {
	exact    [depExact + 1]uint64
	buckets  [6]uint64
	deps     uint64 // sources that found a producer
	noProd   uint64 // source reads of a register that was never written
	max      int64
	overflow int64 // largest distance seen
}

func (h *depHist) add(d int64) {
	h.deps++
	if d > h.max {
		h.max = d
	}
	if d <= depExact {
		h.exact[d]++
		return
	}
	for i := range depBuckets {
		b := depBuckets[i]
		if b.hi == 0 || d <= b.hi {
			h.buckets[i]++
			if b.hi == 0 {
				h.overflow++
			}
			return
		}
	}
}

func (h *depHist) json() map[string]uint64 {
	m := make(map[string]uint64, depExact+len(depBuckets))
	for d := 1; d <= depExact; d++ {
		if h.exact[d] != 0 {
			m[strconv.Itoa(d)] = h.exact[d]
		}
	}
	for i, b := range depBuckets {
		if h.buckets[i] != 0 {
			m[b.key] = h.buckets[i]
		}
	}
	return m
}

// TraceStats is the aggregate view of the functional stream.
type TraceStats struct {
	Total         uint64             `json:"total_instructions"`
	Classes       map[string]uint64  `json:"class_mix"`
	Per1000       map[string]float64 `json:"class_mix_per_1000"`
	UniquePC      uint64             `json:"unique_pcs"`
	UniqueByClass map[string]uint64  `json:"unique_pcs_by_class"`

	Branches        uint64  `json:"branches"`
	TakenBranches   uint64  `json:"taken_branches"`
	BranchTakenRate float64 `json:"branch_taken_rate"`
	Jal             uint64  `json:"jal"`
	TakenJal        uint64  `json:"taken_jal"`
	Jalr            uint64  `json:"jalr"`
	Loads           uint64  `json:"loads"`
	Stores          uint64  `json:"stores"`
	FPLoads         uint64  `json:"fp_loads"`
	FPStores        uint64  `json:"fp_stores"`
	OtherMem        uint64  `json:"amo_lrsc"`

	Dep           depHist           `json:"-"`
	DepHistogram  map[string]uint64 `json:"dep_distance_histogram"`
	DepTotal      uint64            `json:"dep_distance_total"`
	DepNoProducer uint64            `json:"dep_no_producer"`
	DepMax        int64             `json:"dep_distance_max"`

	Mispred            uint64            `json:"mispred_instructions"`
	MispredEvents      uint64            `json:"mispredict_events"`
	Restart            uint64            `json:"restart_cycles_committed"`
	MispredWithRestart map[string]uint64 `json:"mispred_by_restart"`
}

func analyze(trace []core.Op) TraceStats {
	var s TraceStats
	s.Total = uint64(len(trace))
	s.Classes = make(map[string]uint64, len(classNames))
	s.UniqueByClass = make(map[string]uint64, len(classNames))
	pcs := make(map[uint64]struct{}, len(trace))
	pcSeen := make(map[uint64]struct{}, len(trace))
	var intLast, fpLast [32]int64
	for i := range intLast {
		intLast[i], fpLast[i] = -1, -1
	}
	for i := range trace {
		op := &trace[i]
		in := op.Inst
		cls := classOf(in)
		s.Classes[classNames[cls]]++
		pcs[op.PC] = struct{}{}
		key := op.PC<<4 | uint64(cls)
		if _, ok := pcSeen[key]; !ok {
			pcSeen[key] = struct{}{}
			s.UniqueByClass[classNames[cls]]++
		}
		switch in.Class {
		case isa.ClassBranch:
			s.Branches++
			if op.Taken {
				s.TakenBranches++
			}
		case isa.ClassJal:
			s.Jal++
			if op.Taken {
				s.TakenJal++
			}
		case isa.ClassJalr:
			s.Jalr++
		}
		if op.IsLoad() {
			s.Loads++
			if in.FpOp == isa.FpLoadH {
				s.FPLoads++
			}
		}
		if op.IsStore() {
			s.Stores++
			if in.FpOp == isa.FpStoreH {
				s.FPStores++
			}
		}
		if in.Class == isa.ClassAmo || in.Class == isa.ClassLrSc {
			s.OtherMem++
		}

		o := decodeOperands(in)
		idx := int64(i)
		s.use(o.rs1, o.rs1F, idx, &intLast, &fpLast)
		s.use(o.rs2, o.rs2F, idx, &intLast, &fpLast)
		// x0 has no producer, so a write to x0 never satisfies a later read.
		if o.rd >= 0 && !(o.rd == 0 && !o.rdF) {
			if o.rdF {
				fpLast[o.rd] = idx
			} else {
				intLast[o.rd] = idx
			}
		}
	}
	s.UniquePC = uint64(len(pcs))
	if s.Branches > 0 {
		s.BranchTakenRate = float64(s.TakenBranches) / float64(s.Branches)
	}
	s.Per1000 = make(map[string]float64, len(classNames))
	for _, n := range classNames {
		if s.Total > 0 {
			s.Per1000[n] = float64(s.Classes[n]) * 1000 / float64(s.Total)
		}
	}
	s.DepHistogram = s.Dep.json()
	s.DepTotal = s.Dep.deps
	s.DepNoProducer = s.Dep.noProd
	s.DepMax = s.Dep.max
	return s
}

// use records the dependency distance of one source read.  Register 0 of the
// integer file is the constant zero, which has no producer; f0 is a real
// register.
func (s *TraceStats) use(reg int, isF bool, idx int64, intLast, fpLast *[32]int64) {
	if reg < 0 || (reg == 0 && !isF) {
		return
	}
	last := &intLast[reg]
	if isF {
		last = &fpLast[reg]
	}
	if *last >= 0 {
		s.Dep.add(idx - *last)
		return
	}
	s.Dep.noProd++
}

// modelResult mirrors the counters of cmd/coremark that the cross-check needs.
type modelResult struct {
	Cycles        uint64  `json:"cycles_timed"`
	CyclesTotal   uint64  `json:"cycles_total"`
	Retired       uint64  `json:"retired_timed"`
	RetiredTotal  uint64  `json:"retired_total"`
	IPC           float64 `json:"ipc_timed"`
	CMPerMHz      float64 `json:"cm_per_mhz_timed"`
	Mispredicts   uint64  `json:"mispredicts"`
	MisDir        uint64  `json:"mis_dir"`
	MisTarget     uint64  `json:"mis_target"`
	Branches      uint64  `json:"branches"`
	BranchesTaken uint64  `json:"taken_branches"`
	Loads         uint64  `json:"loads"`
	Stores        uint64  `json:"stores"`
	Jal           uint64  `json:"jal"`
	Jalr          uint64  `json:"jalr"`
	TimedWindow   bool    `json:"timed_window_found"`
	MarkStart     int     `json:"mark_start_idx"`
	MarkStop      int     `json:"mark_stop_idx"`
}

// outStats is the stats.json schema.
type outStats struct {
	Format       string            `json:"format"`
	Columns      []string          `json:"columns"`
	Units        map[string]string `json:"units"`
	ClassEnum    map[string]string `json:"class_enum"`
	Registers    map[string]string `json:"registers"`
	ELF          string            `json:"elf"`
	ELFSHA256    string            `json:"elf_sha256"`
	ELFBytes     int64             `json:"elf_bytes"`
	CFG          string            `json:"cfg"`
	CFGFile      string            `json:"cfg_file"`
	Iters        uint64            `json:"iters"`
	ToHost       uint64            `json:"tohost"`
	Trace        string            `json:"trace_file"`
	TraceBytes   int64             `json:"trace_bytes"`
	WindowFile   string            `json:"window_file"`
	WindowBytes  int64             `json:"window_bytes"`
	WindowLimit  int               `json:"window_instructions"`
	TimelineFile string            `json:"timeline_file,omitempty"`
	TraceStats
	Model modelResult `json:"model"`

	// Score window of cmd/coremark: the two `csr mcycle` reads that bracket
	// core_main's timed loop (golden.go:81-127).  The indices are values of the
	// idx column; the retire cycles are what MarkTrace recorded for them.
	MarkStartIdx     int     `json:"mark_start_idx"`
	MarkStopIdx      int     `json:"mark_stop_idx"`
	RetireCycleStart int64   `json:"retire_cycle_start"`
	RetireCycleStop  int64   `json:"retire_cycle_stop"`
	CyclesWindow     int64   `json:"cycles_window"`
	RetiredWindow    int64   `json:"retired_window"`
	CMperMHzWindow   float64 `json:"cm_per_mhz_window"`
	WindowDerivation string  `json:"window_derivation"`

	Notes []string `json:"notes"`
}

func main() {
	elfPath := flag.String("elf", "/tmp/newtest/coremark-hp10/coremark-10.elf", "bare-metal ELF to trace")
	cfgName := flag.String("cfg", "openpif_cand_b", "timing configuration preset")
	dir := flag.String("dir", "../wt/xls-coremark/workload", "output directory")
	name := flag.String("name", "coremark-hp10", "output basename")
	windowN := flag.Int("window", 200000, "instructions in the head window (0 = skip)")
	timeline := flag.String("timeline", "", "also write the per-uop timing timeline TSV here (empty = off)")
	maxInst := flag.Uint64("limit", 120_000_000, "functional trace instruction limit")
	cfgOut := flag.String("cfg-out", "", "config dump path (default <dir>/cfg_cand_b.json)")
	flag.Parse()

	if err := run(*elfPath, *cfgName, *dir, *name, *windowN, *timeline, *maxInst, *cfgOut); err != nil {
		fmt.Fprintln(os.Stderr, "traceexport:", err)
		os.Exit(1)
	}
}

func run(elfPath, cfgName, dir, name string, windowN int, timelinePath string, maxInst uint64, cfgOut string) error {
	conf, err := cfg.ByName(cfgName)
	if err != nil {
		return err
	}
	if err := conf.Validate(); err != nil {
		return err
	}
	if cfgOut == "" {
		cfgOut = filepath.Join(dir, "cfg_cand_b.json")
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}

	m, entry, raw, err := loadELF(elfPath)
	if err != nil {
		return err
	}
	sum := sha256.Sum256(raw)
	sha := hex.EncodeToString(sum[:])

	trace, _, err := core.BuildTrace(m, entry, func() bool { return m.ToHostSet }, maxInst)
	if err != nil {
		return fmt.Errorf("functional run: %w", err)
	}
	if !m.ToHostSet || m.ToHost == 0 {
		return fmt.Errorf("program did not report success (tohost=%d, retired=%d)", m.ToHost, len(trace))
	}
	iters := m.ToHost - 1

	// Timing run: the redirect columns are observations of it, so it always
	// runs.  The timed-window marks reproduce cmd/coremark's score.
	f, err := elf.Open(elfPath)
	if err != nil {
		return err
	}
	defer f.Close()
	startIdx, stopIdx, timed := timedWindow(f, trace)
	c := core.New(conf)
	c.TimelineEnabled = true
	if timelinePath != "" {
		c.FastJumpCover = false
	}
	if timed {
		c.MarkTrace(startIdx, stopIdx)
	}
	ms, err := c.Run(trace)
	if err != nil {
		return fmt.Errorf("timing run: %w", err)
	}
	if ms.Retired != uint64(len(trace)) {
		return fmt.Errorf("timing run retired %d of %d trace entries", ms.Retired, len(trace))
	}
	mr := modelResult{
		Cycles:        ms.Cycles,
		CyclesTotal:   ms.Cycles,
		Retired:       ms.Retired,
		RetiredTotal:  ms.Retired,
		IPC:           ms.IPC(),
		CMPerMHz:      float64(iters) * 1e6 / float64(ms.Cycles),
		Mispredicts:   ms.Mispredicts,
		MisDir:        ms.MisDir,
		MisTarget:     ms.MisTarget,
		Branches:      ms.Branches,
		BranchesTaken: ms.TakenBranches,
		Loads:         ms.Loads,
		Stores:        ms.Stores,
		Jal:           ms.Jal,
		Jalr:          ms.Jalr,
		TimedWindow:   timed,
		MarkStart:     startIdx,
		MarkStop:      stopIdx,
	}
	retireStart, retireStop, cyclesWindow := int64(-1), int64(-1), int64(-1)
	if timed {
		cs, ok1 := c.MarkCycle[startIdx]
		ce, ok2 := c.MarkCycle[stopIdx]
		if !ok1 || !ok2 || ce <= cs {
			return fmt.Errorf("timed window [%d,%d) did not retire", startIdx, stopIdx)
		}
		retireStart, retireStop, cyclesWindow = cs, ce, ce-cs
		mr.Cycles = uint64(ce - cs)
		mr.Retired = uint64(stopIdx - startIdx)
		mr.IPC = float64(mr.Retired) / float64(mr.Cycles)
		mr.CMPerMHz = float64(iters) * 1e6 / float64(mr.Cycles)
	}

	st := analyze(trace)

	tracePath := filepath.Join(dir, name+".tsv.gz")
	tb, err := writeTrace(tracePath, trace, &c.Timeline, 0)
	if err != nil {
		return err
	}
	windowPath, windowBytes := "", int64(0)
	if windowN > 0 {
		n := windowN
		if n > len(trace) {
			n = len(trace)
		}
		windowPath = filepath.Join(dir, fmt.Sprintf("%s-w%dk.tsv.gz", name, windowN/1000))
		windowBytes, err = writeTrace(windowPath, trace[:n], &c.Timeline, n)
		if err != nil {
			return err
		}
	}
	if timelinePath != "" {
		if err := writeTimeline(timelinePath, &c.Timeline); err != nil {
			return err
		}
	}

	cfgJSON, err := dumpConfig(conf, cfgName)
	if err != nil {
		return err
	}
	if err := writeJSON(cfgOut, cfgJSON); err != nil {
		return err
	}

	// Mispredict detail for the stats.
	var restartHist = make(map[string]uint64, 2)
	for i := range c.Timeline {
		if !c.Timeline[i].Mispred {
			continue
		}
		st.Mispred++
		st.Restart += uint64(c.Timeline[i].Restart)
		restartHist[strconv.FormatInt(c.Timeline[i].Restart, 10)]++
	}
	st.MispredWithRestart = restartHist
	st.MispredEvents = mr.Mispredicts
	if st.Mispred > st.MispredEvents {
		return fmt.Errorf("committed redirects %d exceed the model's Mispredicts %d", st.Mispred, st.MispredEvents)
	}

	classEnum := make(map[string]string, len(classNames))
	for i, n := range classNames {
		classEnum[strconv.Itoa(i)] = n
	}
	out := outStats{
		Format: "openpif-order-trace/1",
		Columns: []string{"idx", "pc", "nextpc", "class", "rd", "rs1", "rs2",
			"taken", "mem_addr", "mem_size", "mispred", "restart", "len"},
		Units: map[string]string{
			"idx": "0-based program-order retirement index",
			"pc":  "hex architectural PC", "nextpc": "hex architectural next PC",
			"class":    "numeric class enum (class_enum)",
			"rd":       "architectural register number, -1 = no destination",
			"rs1":      "architectural register number, -1 = no source",
			"rs2":      "architectural register number, -1 = no source",
			"taken":    "1 when nextpc != pc + instruction length",
			"mem_addr": "hex effective address for loads/stores/AMO, else 0",
			"mem_size": "access size in bytes for a memory operation, else 0",
			"mispred":  "1 when the timed model mispredicted this control transfer",
			"restart":  "refetch bubble cycles charged by that redirect",
		},
		ClassEnum: classEnum,
		Registers: map[string]string{
			"rule":            "integer classes name x-registers; an FP-class instruction names f-registers for its FP operands and x-registers for its integer operands",
			"fp_int_operands": "flh/fsh base address is x-rs1; fmv.x.h source is f-rs1 and dest is x-rd; fmv.h.x source is x-rs1 and dest is f-rd; fcvt.h.{w,wu,l,lu} source is x-rs1 and dest is f-rd; fcvt.{w,wu,l,lu}.h source is f-rs1 and dest is x-rd; fcvt.h.{s,d} and fcvt.{s,d}.h are f-to-f; fclass.h and feq/flt/fle.h write x-rd",
			"x0":              "register 0 is exported as 0 (a real architectural operand); it is never a producer, so it does not enter the dependency histogram",
			"fma_addend":      "an fma's f-rs3 addend is not a column of this format and the model does not track it as a dependency (core.prfOperands), so it is not exported",
		},
		ELF:          elfPath,
		ELFSHA256:    sha,
		ELFBytes:     int64(len(raw)),
		CFG:          conf.Name,
		CFGFile:      cfgOut,
		Iters:        iters,
		ToHost:       m.ToHost,
		Trace:        tracePath,
		TraceBytes:   tb,
		WindowFile:   windowPath,
		WindowBytes:  windowBytes,
		WindowLimit:  windowN,
		TimelineFile: timelinePath,
		TraceStats:   st,
		Model:        mr,

		MarkStartIdx:     startIdx,
		MarkStopIdx:      stopIdx,
		RetireCycleStart: retireStart,
		RetireCycleStop:  retireStop,
		CyclesWindow:     cyclesWindow,
		RetiredWindow:    int64(stopIdx - startIdx),
		CMperMHzWindow:   mr.CMPerMHz,
		WindowDerivation: "cmd/coremark score window: mark_start_idx/mark_stop_idx are idx-column values of the two csr mcycle reads bracketing core_main's timed loop; cycles_window = MarkCycle[stop] - MarkCycle[start] (the retire cycles of those two instructions); retired_window = stop_idx - start_idx.  If the marks cannot be found the indices are -1 and the counters must be read from model.cycles_total / model.retired_total instead.",
		Notes: []string{
			"program order, one line per retired instruction; the timed model retires exactly this stream",
			"mispred/restart are the model's own E1 redirects (core.resolveBranches) charged to the committed instance of this instruction under the named cfg; they include loop-buffer-served control flow and cannot be re-derived from the trace alone",
			"mispredict_events counts every redirect the model charged, including redirects of speculative instances that were squashed and have no committed trace entry; therefore mispred_instructions <= mispredict_events",
			"mispred/restart cover every control transfer the model resolves (isa.ClassBranch, ClassJal, ClassJalr); all other rows carry 0/0.  Observed restart values are 1 (BR/JAL/JALR with a checkpoint) and 3 (checkpoint-less branch, +2-cycle RAT walk-back)",
			"restart is the base+extra value resolveBranches adds to bubbleUntil (E1 cycle + restart is the first cycle fetch may run again); a checkpoint-less branch adds the 2-cycle RAT walk-back, so restart is 1 or 3 with the shipped knobs",
			"class mix counts dynamic instructions; the model's cycle class histogram uses isa.Inst.Class, which folds FP into its integer class, so FP == 0 in CoreMark",
			"dep_distance_histogram: for every source operand read that has a producer, distance = current index - producer index; distances 1..64 exact, larger ones bucketed",
			"the score window is the harness's, not the whole trace: cycles_window / cm_per_mhz_window are the two mcycle reads' retire-cycle delta, which is exactly what cmd/coremark reports as cycles / cm_per_mhz",
		},
	}
	statsPath := filepath.Join(dir, name+".stats.json")
	if err := writeJSON(statsPath, out); err != nil {
		return err
	}

	summary := map[string]any{
		"trace": tracePath, "stats": statsPath, "cfg": cfgOut,
		"instructions": len(trace), "iters": iters, "tohost": m.ToHost,
		"cycles_total": mr.CyclesTotal, "cycles_timed": mr.Cycles,
		"retired_timed": mr.Retired, "cm_per_mhz": mr.CMPerMHz,
		"mispredicts": mr.Mispredicts, "trace_bytes": tb,
		"window": windowPath, "window_bytes": windowBytes,
	}
	if timelinePath != "" {
		summary["timeline"] = timelinePath
	}
	return json.NewEncoder(os.Stdout).Encode(summary)
}

// writeTrace writes n records of trace (all of them when n == 0) to path,
// gzip-compressed.  The mispred/restart columns come from the timing run; a
// prefix window therefore gets the same values as the head of the full file.
func writeTrace(path string, trace []core.Op, tl *[]core.UopTimeline, n int) (int64, error) {
	if n == 0 || n > len(trace) {
		n = len(trace)
	}
	f, err := os.Create(path)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	zw, err := gzip.NewWriterLevel(f, gzip.BestSpeed)
	if err != nil {
		return 0, err
	}
	bw := newBufWriter(zw, 1<<20)
	var line []byte
	timeline := *tl
	for i := range n {
		op := &trace[i]
		cls := classOf(op.Inst)
		o := decodeOperands(op.Inst)
		var addr, size uint64
		if op.HasMem {
			addr, size = op.Addr, uint64(op.Inst.MemSize)
		}
		mispred, restart := 0, int64(0)
		if timeline != nil {
			if timeline[i].Mispred {
				mispred = 1
			}
			restart = timeline[i].Restart
		}
		taken := 0
		if op.Taken {
			taken = 1
		}
		line = append(line[:0], strconv.AppendInt(nil, int64(i), 10)...)
		line = append(line, '\t')
		line = appendHex(line, op.PC)
		line = append(line, '\t')
		line = appendHex(line, op.NextPC)
		line = append(line, '\t')
		line = strconv.AppendInt(line, int64(cls), 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, int64(o.rd), 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, int64(o.rs1), 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, int64(o.rs2), 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, int64(taken), 10)
		line = append(line, '\t')
		line = appendHex(line, addr)
		line = append(line, '\t')
		line = strconv.AppendUint(line, size, 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, int64(mispred), 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, restart, 10)
		line = append(line, '\t')
		line = strconv.AppendUint(line, uint64(op.Inst.Len), 10)
		line = append(line, '\n')
		if _, err := bw.Write(line); err != nil {
			return 0, err
		}
	}
	if err := bw.Flush(); err != nil {
		return 0, err
	}
	if err := zw.Close(); err != nil {
		return 0, err
	}
	if err := f.Close(); err != nil {
		return 0, err
	}
	st, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	return st.Size(), nil
}

// writeTimeline writes the per-uop timing record of the model run:
// idx  fetch_cycle  issue_cycle  done_cycle  retire_cycle.
func writeTimeline(path string, tl *[]core.UopTimeline) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	bw := newBufWriter(f, 1<<20)
	line := make([]byte, 0, 96)
	for i := range *tl {
		t := &(*tl)[i]
		line = append(line[:0], strconv.AppendInt(nil, int64(i), 10)...)
		line = append(line, '\t')
		line = strconv.AppendInt(line, t.Fetch, 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, t.Issue, 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, t.Done, 10)
		line = append(line, '\t')
		line = strconv.AppendInt(line, t.Retire, 10)
		line = append(line, '\n')
		if _, err := bw.Write(line); err != nil {
			return err
		}
	}
	return bw.Flush()
}

func appendHex(b []byte, v uint64) []byte {
	b = append(b, '0', 'x')
	if v == 0 {
		return append(b, '0')
	}
	var tmp [16]byte
	i := len(tmp)
	for v > 0 {
		d := v & 0xf
		if d < 10 {
			tmp[i-1] = byte('0' + d)
		} else {
			tmp[i-1] = byte('a' + d - 10)
		}
		v >>= 4
		i--
	}
	return append(b, tmp[i:]...)
}

// bufWriter is a minimal buffered writer: the volume is large enough that the
// per-call interface of bufio would show up, and every call here is a full
// line.
type bufWriter struct {
	w   io.Writer
	buf []byte
}

func newBufWriter(w io.Writer, size int) *bufWriter {
	return &bufWriter{w: w, buf: make([]byte, 0, size)}
}

func (b *bufWriter) Write(p []byte) (int, error) {
	if len(b.buf)+len(p) > cap(b.buf) {
		if err := b.Flush(); err != nil {
			return 0, err
		}
	}
	if len(p) > cap(b.buf) {
		return b.w.Write(p)
	}
	b.buf = append(b.buf, p...)
	return len(p), nil
}

func (b *bufWriter) Flush() error {
	if len(b.buf) == 0 {
		return nil
	}
	_, err := b.w.Write(b.buf)
	b.buf = b.buf[:0]
	return err
}

func loadELF(path string) (*mem.Memory, uint64, []byte, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, 0, nil, err
	}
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
		buf := make([]byte, p.Filesz)
		if p.Filesz > 0 {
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
	return m, f.Entry, raw, nil
}

// timedWindow locates the CoreMark timing window: the mcycle read whose value
// is stored into g_start_cycle and the one stored into g_stop_cycle (same rule
// as cmd/coremark, kept here so the tool's numbers are comparable).
func timedWindow(f *elf.File, trace []core.Op) (start, stop int, ok bool) {
	syms, err := f.Symbols()
	if err != nil {
		return 0, 0, false
	}
	var startAddr, stopAddr uint64
	for _, s := range syms {
		switch s.Name {
		case "g_start_cycle":
			startAddr = s.Value
		case "g_stop_cycle":
			stopAddr = s.Value
		}
	}
	if startAddr == 0 || stopAddr == 0 {
		return 0, 0, false
	}
	lastStart, lastStop := -1, -1
	for i := range trace {
		op := &trace[i]
		if !op.IsStore() {
			continue
		}
		switch op.Addr {
		case startAddr:
			lastStart = i
		case stopAddr:
			lastStop = i
		}
	}
	if lastStart < 0 || lastStop < 0 {
		return 0, 0, false
	}
	csrAt := func(i int) int {
		for k := i - 1; k >= 0 && k >= i-4; k-- {
			in := trace[k].Inst
			if in.Class == isa.ClassCsr && (in.CsrAddr == isa.CsrCycle || in.CsrAddr == isa.CsrMcycle) && in.Rd != 0 {
				return k
			}
		}
		return -1
	}
	start, stop = csrAt(lastStart), csrAt(lastStop)
	if start < 0 || stop < 0 || stop <= start {
		return 0, 0, false
	}
	return start, stop, true
}

// cfgDump is the effective-config schema: every knob of cfg.Config with its
// value, plus the enum spellings and the derived cache geometry.
type cfgDump struct {
	Config  string         `json:"cfg"`
	Source  string         `json:"source"`
	Knobs   map[string]any `json:"knobs"`
	Enums   map[string]any `json:"enums"`
	Derived map[string]any `json:"derived"`
	EnvNote string         `json:"env_note"`
}

func dumpConfig(conf cfg.Config, cfgName string) (cfgDump, error) {
	d := cfgDump{
		Config: conf.Name,
		Source: "models/model_v2/cfg/cfg.go: cfg.ByName(" + strconv.Quote(cfgName) + ")",
		Knobs:  make(map[string]any),
		Enums:  make(map[string]any),
		Derived: map[string]any{
			"l1i_ways":   l1iWays(conf),
			"l1i_sets":   cfg.Sets(conf.L1IKB, l1iWays(conf), conf.L1LineB),
			"l1d_sets":   cfg.Sets(conf.L1DKB, conf.L1Ways, conf.L1LineB),
			"l2_sets":    cfg.Sets(conf.L2KB, conf.L2Ways, conf.L1LineB),
			"l1i_bytes":  conf.L1IKB * 1024,
			"l1d_bytes":  conf.L1DKB * 1024,
			"l2_bytes":   conf.L2KB * 1024,
			"line_bytes": conf.L1LineB,
		},
		EnvNote: "QY_* environment overrides are applied by cfg.ByName after the preset; the values above are post-override",
	}
	v := reflect.ValueOf(conf)
	t := v.Type()
	for i := range t.NumField() {
		f := t.Field(i)
		fv := v.Field(i)
		if f.Name == "Name" {
			continue
		}
		if s, ok := fv.Interface().(fmt.Stringer); ok {
			var n int64
			if fv.CanInt() {
				n = fv.Int()
			} else {
				n = int64(fv.Uint())
			}
			d.Enums[f.Name] = map[string]any{"value": n, "name": s.String()}
			continue
		}
		switch fv.Kind() {
		case reflect.Int, reflect.Int64:
			d.Knobs[f.Name] = fv.Int()
		case reflect.Bool:
			d.Knobs[f.Name] = fv.Bool()
		case reflect.String:
			d.Knobs[f.Name] = fv.String()
		default:
			d.Knobs[f.Name] = fmt.Sprint(fv.Interface())
		}
	}
	return d, nil
}

func l1iWays(c cfg.Config) int {
	if c.L1IAssoc > 0 {
		return c.L1IAssoc
	}
	return c.L1Ways
}

func writeJSON(path string, v any) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}
