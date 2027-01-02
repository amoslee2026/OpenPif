// Command coremark runs a bare-metal CoreMark ELF through the OPENPIF
// cycle-accurate timing model and prints one JSON line of counters.
//
//	go run ./cmd/coremark --elf /tmp/newtest/coremark-hp/coremark.elf --cfg openpiflike
//
// The functional run goes through isa.Decode/Exec (core.BuildTrace); all cycle
// accounting comes from models/model_v2/core.  The harness convention is the RTL one:
// the program writes iterations+1 to tohost (0x8000_1000) to signal success.
//
// Every run is checked against the golden functional counts of the ELF it was
// given (see golden.go).  A mismatch is fatal: it means the functional
// semantics changed, and any timing number from that run is meaningless.
package main

import (
	"crypto/sha256"
	"debug/elf"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"sort"
	"strings"

	"openpif/modelv2/cfg"
	"openpif/modelv2/core"
	"openpif/modelv2/isa"
	"openpif/modelv2/mem"
)

const traceLimit = 120_000_000

// defaultCFlags documents how the reference ELF was built.  They cannot be
// recovered from the image, so the harness records them verbatim.
const defaultCFlags = "-mabi=lp64d -O2 -funroll-all-loops -finline-functions"

type result struct {
	Config           string            `json:"cfg"`
	ELF              string            `json:"elf"`
	ELFSHA256        string            `json:"elf_sha256"`
	ISA              string            `json:"isa"`
	CFlags           string            `json:"cflags"`
	Iters            uint64            `json:"iters"`
	Cycles           uint64            `json:"cycles"`
	CyclesTotal      uint64            `json:"cycles_total"`
	Retired          uint64            `json:"retired"`
	RetiredTotal     uint64            `json:"retired_total"`
	IPC              float64           `json:"ipc"`
	CMPerMHz         float64           `json:"cm_per_mhz"`
	CRCOK            bool              `json:"crc_ok"`
	Mispredicts      uint64            `json:"mispredicts"`
	MisDir           uint64            `json:"mis_dir"`
	MisTarget        uint64            `json:"mis_target"`
	MisRet           uint64            `json:"mis_ret"`
	Branches         uint64            `json:"branches"`
	TakenBranches    uint64            `json:"taken_branches"`
	Jal              uint64            `json:"jal"`
	Jalr             uint64            `json:"jalr"`
	Loads            uint64            `json:"loads"`
	Stores           uint64            `json:"stores"`
	FetchStallCycles uint64            `json:"fetch_stall_cycles"`
	LoadUseStalls    uint64            `json:"load_use_stalls"`
	L1DMiss          uint64            `json:"l1d_miss"`
	L2Miss           uint64            `json:"l2_miss"`
	L1IMiss          uint64            `json:"l1i_miss"`
	IQEmptyCycles    uint64            `json:"iq_empty_cycles"`
	Replays          uint64            `json:"replays"`
	Forwarded        uint64            `json:"forwarded"`
	PrfReadStalls    uint64            `json:"prf_read_stalls"`
	PrfWriteStalls   uint64            `json:"prf_write_stalls"`
	WayPredWrong     uint64            `json:"way_pred_wrong"`
	WayPredReplays   uint64            `json:"way_pred_replays"`
	MDPBypass        uint64            `json:"mdp_bypass"`
	MDPConflict      uint64            `json:"mdp_conflict"`
	PredCond         uint64            `json:"pred_cond"`
	PredUbtbHit      uint64            `json:"pred_ubtb_hit"`
	PredBtbHit       uint64            `json:"pred_btb_hit"`
	PredItHit        uint64            `json:"pred_ittage_hit"`
	PredTageProv     uint64            `json:"pred_tage_provider"`
	PredTageT0       uint64            `json:"pred_tage_t0"`
	PredAlloc        uint64            `json:"pred_tage_alloc"`
	GoldenChecked    bool              `json:"golden_checked"`
	WindowCycles     int64             `json:"window_cycles"`
	Window           *windowResult     `json:"window,omitempty"`
	Structural       map[string]uint64 `json:"structural,omitempty"`
}

// windowResult is the fixed-window counter set (RTL A/B methodology: the first
// N cycles from reset, cumulative counters at that point).
type windowResult struct {
	Cycles        uint64  `json:"cycles"`
	Retired       uint64  `json:"retired"`
	IPC           float64 `json:"ipc"`
	Branches      uint64  `json:"branches"`
	Mispredicts   uint64  `json:"mispredicts"`
	FetchStalls   uint64  `json:"fetch_stall_cycles"`
	WayScanCycles uint64  `json:"way_scan_cycles"`
	WayWaitCycles uint64  `json:"way_wait_cycles"`
	FetchGroups   uint64  `json:"fetch_groups"`
	WayProbes     uint64  `json:"way_probes"`
	WayPredWrong  uint64  `json:"way_pred_wrong"`
	StallICache   uint64  `json:"stall_icache"`
	StallIbufFull uint64  `json:"stall_ibuf_full"`
	StallRedirect uint64  `json:"stall_redirect"`
	StallMshrI    uint64  `json:"stall_mshr_i"`
	LoadUseStalls uint64  `json:"load_use_stalls"`
	IQEmptyCycles uint64  `json:"iq_empty_cycles"`
	L1IMiss       uint64  `json:"l1i_miss"`
	L1DMiss       uint64  `json:"l1d_miss"`
	L2Miss        uint64  `json:"l2_miss"`
	SplitGroups   uint64  `json:"split_groups"`
	LoopHits      uint64  `json:"loop_hits"`
	LoopServed    uint64  `json:"loop_served"`
	MDPBypass     uint64  `json:"mdp_bypass"`
	MDPConflict   uint64  `json:"mdp_conflict"`
	PrfReadStalls uint64  `json:"prf_read_stalls"`
	PrfWriteStall uint64  `json:"prf_write_stalls"`
	PredInjected  uint64  `json:"pred_injected"`
	PredCond      uint64  `json:"pred_cond"`
	PredUbtbHit   uint64  `json:"pred_ubtb_hit"`
	PredBtbHit    uint64  `json:"pred_btb_hit"`
	PredItHit     uint64  `json:"pred_ittage_hit"`
	PredTageProv  uint64  `json:"pred_tage_provider"`
	PredTageT0    uint64  `json:"pred_tage_t0"`
	PredAlloc     uint64  `json:"pred_tage_alloc"`
}

// printAudit dumps the width-scalability counters: issue/retire/fetch
// histograms, dispatch-stall reasons and queue occupancy.  stderr only; the
// JSON contract is untouched.
func printAudit(c *core.Core, st core.Stats, trace []core.Op) {
	cyc := st.Cycles
	p := func(n uint64) float64 {
		if cyc == 0 {
			return 0
		}
		return 100 * float64(n) / float64(cyc)
	}
	fmt.Fprintf(os.Stderr, "audit cycles=%d issued=%d issued/cycle=%.3f samples=%d\n",
		cyc, st.Issued, float64(st.Issued)/float64(cyc), st.IQSampleCycles)
	fmt.Fprint(os.Stderr, "issue_grants:")
	for i, n := range st.IssueHist {
		if n > 0 {
			fmt.Fprintf(os.Stderr, " %d=%d(%.1f%%)", i, n, p(n))
		}
	}
	fmt.Fprintln(os.Stderr)
	fmt.Fprint(os.Stderr, "retire_count:")
	for i, n := range st.RetireHist {
		if n > 0 {
			fmt.Fprintf(os.Stderr, " %d=%d(%.1f%%)", i, n, p(n))
		}
	}
	fmt.Fprintf(os.Stderr, " rob_head_block=%d(%.1f%%) branches_resolved=%d\n", st.RobHeadBlockCycles, p(st.RobHeadBlockCycles), st.BranchesResolved)
	fmt.Fprint(os.Stderr, "resolve_per_cycle:")
	for i, n := range st.ResolveHist {
		if n > 0 {
			fmt.Fprintf(os.Stderr, " %d=%d(%.1f%%)", i, n, p(n))
		}
	}
	fmt.Fprintln(os.Stderr)
	fmt.Fprintf(os.Stderr, "dispatch_stalls: rob=%d iq_int=%d (alu_part=%d mul_part=%d br_part=%d) iq_fp=%d iq_mem=%d lq=%d sq=%d rename_free=%d\n",
		st.DispStallRob, st.DispStallIqInt, st.DispStallIqAlu, st.DispStallIqMul,
		st.DispStallIqBr, st.DispStallIqFp, st.DispStallIqMem,
		st.DispStallLq, st.DispStallSq, st.RenameStalls)
	s := float64(st.IQSampleCycles)
	fmt.Fprintf(os.Stderr, "iq: int avg=%.1f ready>=6=%.1f%% | fp avg=%.1f ready>=6=%.1f%% | mem avg=%.1f ready>=6=%.1f%%\n",
		float64(st.IntIQOccSum)/s, 100*float64(st.IntIQReady)/s,
		float64(st.FpIQOccSum)/s, 100*float64(st.FpIQReady)/s,
		float64(st.MemIQOccSum)/s, 100*float64(st.MemIQReady)/s)
	var grantSum, retSum, byteSum uint64
	for i, n := range st.IssueHist {
		grantSum += uint64(i) * n
	}
	for i, n := range st.RetireHist {
		retSum += uint64(i) * n
	}
	for i, n := range st.FetchByteHist {
		byteSum += uint64(i) * n
	}
	if cyc > 0 {
		fmt.Fprintf(os.Stderr, "averages: grants=%.2f retire=%.2f fetch_bytes=%.1f prf_read_stalls=%d(%.1f%%) prf_write_stalls=%d(%.1f%%)\n",
			float64(grantSum)/float64(cyc), float64(retSum)/float64(cyc), float64(byteSum)/float64(cyc),
			st.PrfReadStalls, p(st.PrfReadStalls), st.PrfWriteStalls, p(st.PrfWriteStalls))
	}
	fmt.Fprint(os.Stderr, "fetch_bytes/cycle:")
	for i, n := range st.FetchByteHist {
		if n > 0 {
			fmt.Fprintf(os.Stderr, " %d=%d(%.1f%%)", i, n, p(n))
		}
	}
	fmt.Fprintln(os.Stderr)
	var loopBytes uint64
	for i, n := range st.FetchByteLoopHist {
		loopBytes += uint64(i) * n
	}
	var totalBytes uint64
	for i, n := range st.FetchByteHist {
		totalBytes += uint64(i) * n
	}
	share := 0.0
	if totalBytes > 0 {
		share = 100 * float64(loopBytes) / float64(totalBytes)
	}
	fmt.Fprintf(os.Stderr, "supply: delivered=%d(%.1f%%) blockwait=%d(%.1f%%) redirect=%d(%.1f%%) backpressure=%d(%.1f%%) idle=%d(%.1f%%)\n",
		st.SupplyHist[core.SupplyDelivered], p(st.SupplyHist[core.SupplyDelivered]),
		st.SupplyHist[core.SupplyBlockWait], p(st.SupplyHist[core.SupplyBlockWait]),
		st.SupplyHist[core.SupplyRedirect], p(st.SupplyHist[core.SupplyRedirect]),
		st.SupplyHist[core.SupplyBackpressure], p(st.SupplyHist[core.SupplyBackpressure]),
		st.SupplyHist[core.SupplyIdle], p(st.SupplyHist[core.SupplyIdle]))
	fmt.Fprintf(os.Stderr, "loop_path: bytes=%d bytes/cycle=%.1f share=%.1f%% loop_hit_cycles=%d\n",
		loopBytes, float64(loopBytes)/float64(cyc), share, st.LoopHits)
	fmt.Fprintf(os.Stderr, "fetch_stalls(site counts): redirect=%d icache=%d ibuf_full=%d (gate=%d write=%d loop=%d) mshr_i=%d block_queue=%d total=%d; ibuf_stall_cycles=%d loads_use=%d\n",
		st.StallRedirect, st.StallICache, st.StallIbufFull, st.StallIbufGate,
		st.StallIbufWrite, st.StallIbufLoop, st.StallMshrI,
		st.StallBlockQueue, st.FetchStallCycles, st.IbufStallCycles, st.LoadUseStalls)

	var dynBack, dynBackArmed uint64
	for i := range trace {
		if trace[i].Taken && trace[i].NextPC < trace[i].PC {
			dynBack++
			if c.LoopBackedgeArmed(trace[i].PC) {
				dynBackArmed++
			}
		}
	}
	backFrac := 0.0
	if dynBack > 0 {
		backFrac = 100 * float64(st.LoopBackedgeServed) / float64(dynBack)
	}
	armedFrac := 0.0
	if dynBackArmed > 0 {
		armedFrac = 100 * float64(st.LoopBackedgeServed) / float64(dynBackArmed)
	}
	misFrac := 0.0
	if st.Mispredicts > 0 {
		misFrac = 100 * float64(st.MispredInLoop) / float64(st.Mispredicts)
	}
	fmt.Fprintf(os.Stderr, "loop_cov: backedge_served=%d/%d(%.1f%% of all, %.1f%% of armed %d) ctrl_served=%d mispredicts_in_loop=%d/%d(%.1f%%)\n",
		st.LoopBackedgeServed, dynBack, backFrac, armedFrac, dynBackArmed,
		st.LoopCtrlServed, st.MispredInLoop, st.Mispredicts, misFrac)
	if len(st.LoopMisHist) > 0 {
		h := append([]core.MisPredEntry(nil), st.LoopMisHist...)
		sort.Slice(h, func(i, j int) bool {
			if h[i].Count != h[j].Count {
				return h[i].Count > h[j].Count
			}
			return h[i].PC < h[j].PC
		})
		if len(h) > 6 {
			h = h[:6]
		}
		for _, e := range h {
			if b, ok := c.LoopBodyOf(e.PC); ok {
				fmt.Fprintf(os.Stderr, "loop_mispred_top: pc=%#x count=%d body=[%#x,%#x) fills=%d\n",
					e.PC, e.Count, b.Lo, b.Hi, b.Fills)
			} else {
				fmt.Fprintf(os.Stderr, "loop_mispred_top: pc=%#x count=%d\n", e.PC, e.Count)
			}
		}
	}
}

// printLoopEligibility buckets the dynamic backward-taken branches by why the
// loop accelerator accepts or rejects their body (same rules as armLoop).
func printLoopEligibility(trace []core.Op, c cfg.Config) {
	if len(trace) < 2 {
		return
	}
	var eligible, tooBig, tooMany, internal, serializing, nonContig, noNext uint64
	for i := range trace {
		tr := trace[i]
		if !tr.Taken || tr.NextPC >= tr.PC {
			continue
		}
		target, endPC := tr.NextPC, tr.PC+uint64(tr.Inst.Len)
		if endPC-target > uint64(c.LoopBufBytes) {
			tooBig++
			continue
		}
		j := i
		broken := false
		for trace[j].PC > target {
			if j == 0 || trace[j-1].PC+uint64(trace[j-1].Inst.Len) != trace[j].PC {
				broken = true
				break
			}
			j--
		}
		if broken || trace[j].PC != target {
			nonContig++
			continue
		}
		if i-j+1 > c.LoopBufUops {
			tooMany++
			continue
		}
		bad := false
		for k := j; k < i; k++ {
			if trace[k].Taken {
				internal++
				bad = true
				break
			}
			switch trace[k].Inst.Class {
			case isa.ClassJalr, isa.ClassCsr, isa.ClassSystem, isa.ClassFence:
				serializing++
				bad = true
			}
			if bad {
				break
			}
		}
		if bad {
			continue
		}
		if i+1 >= len(trace) || trace[i+1].PC != target {
			noNext++
			continue
		}
		eligible++
	}
	fmt.Fprintf(os.Stderr, "loop_elig: eligible=%d too_big=%d too_many_uops=%d internal_taken=%d serializing=%d non_contiguous=%d no_next_iter=%d\n",
		eligible, tooBig, tooMany, internal, serializing, nonContig, noNext)
}

// printFastJumpCoverage reports exact pair coverage (eligible static pairs vs
// pairs the fetch folded) and the event split: folds inside one aligned fetch
// group vs folds that span two groups.  Folds exceed pairs after a redirect
// because the speculative fetch of the same pair is repeated.
func printFastJumpCoverage(trace []core.Op, fetchBytes int, st core.Stats, eligible, missed, chained int) {
	if len(trace) < 2 || fetchBytes <= 0 {
		return
	}
	group := func(pc uint64) uint64 { return pc - pc%uint64(fetchBytes) }
	var in, cross uint64
	for i := 0; i+1 < len(trace); i++ {
		if !trace[i].Taken || !trace[i+1].Taken || trace[i+1].PC != trace[i].NextPC {
			continue
		}
		if group(trace[i].PC) == group(trace[i+1].PC) {
			in++
		} else {
			cross++
		}
	}
	fmt.Fprintf(os.Stderr, "fastjump_coverage: pairs=%d missed=%d chained=%d (in=%d cross=%d) folds=%d (in=%d cross=%d) skipped=%d groups=%dB\n",
		eligible, missed, chained, in, cross, st.FastJumps, st.FastJumpIn, st.FastJumpCross,
		st.FastJumpSkipped, fetchBytes)
}

// printMispredTop lists the hottest mispredict static PCs and how many
// statically taken branches share their aligned fetch block.
func printMispredTop(hist []core.MisPredEntry, trace []core.Op, fetchBytes, n int) {
	if len(hist) == 0 {
		fmt.Fprintln(os.Stderr, "mispred_top: none")
		return
	}
	h := append([]core.MisPredEntry(nil), hist...)
	sort.Slice(h, func(i, j int) bool {
		if h[i].Count != h[j].Count {
			return h[i].Count > h[j].Count
		}
		return h[i].PC < h[j].PC
	})
	if n > len(h) {
		n = len(h)
	}
	mask := ^uint64(fetchBytes - 1)
	// Distinct static PCs that are ever taken, bucketed by aligned group.
	// A hot loop must count once.
	takenPC := make(map[uint64]bool)
	for i := range trace {
		if trace[i].Taken {
			takenPC[trace[i].PC] = true
		}
	}
	blockTaken := make(map[uint64]int, len(takenPC))
	for pc := range takenPC {
		blockTaken[pc&mask]++
	}
	for _, e := range h[:n] {
		block := e.PC & mask
		fmt.Fprintf(os.Stderr, "mispred_top: pc=%#x group=%#x count=%d block_static_taken=%d\n",
			e.PC, block, e.Count, blockTaken[block])
	}
	// Bucket the whole histogram (not only the top N) by how many statically
	// taken branches share the 64 B fetch group: an FTB with one target slot
	// per group cannot separate the >=2 buckets at fetch time.
	var b1, b2, b3 uint64
	for _, e := range h {
		switch taken := blockTaken[e.PC&mask]; {
		case taken >= 3:
			b3 += e.Count
		case taken == 2:
			b2 += e.Count
		default:
			b1 += e.Count
		}
	}
	fmt.Fprintf(os.Stderr, "mispred_buckets: block_taken=1:%d =2:%d >=3:%d\n", b1, b2, b3)
}

// printBlockStats reports how many taken branches sit inside one FetchBytes
// aligned block.  It is a diagnostic for the BPU two-taken/cycle budget and
// the dual-slot FTB claim; it cannot affect timing.
func printBlockStats(trace []core.Op, fetchBytes int) {
	if fetchBytes <= 0 || len(trace) == 0 {
		return
	}
	static := make(map[uint64]int)
	var dyn [3]int // 0, 1, 2 taken branches
	var dynOver int
	taken := 0
	var cur uint64
	curValid := false
	flush := func() {
		if taken > 2 {
			dynOver++
		} else {
			dyn[taken]++
		}
		taken = 0
	}
	for i := range trace {
		blk := trace[i].PC &^ uint64(fetchBytes-1)
		if !curValid || blk != cur {
			if curValid {
				flush()
			}
			cur, curValid = blk, true
		}
		if trace[i].Taken {
			taken++
			static[blk]++
		} else if _, ok := static[blk]; !ok {
			static[blk] = 0
		}
	}
	if curValid {
		flush()
	}
	var s0, s1, s2, sOver int
	for _, n := range static {
		switch {
		case n > 2:
			sOver++
		case n == 2:
			s2++
		case n == 1:
			s1++
		default:
			s0++
		}
	}
	fmt.Fprintf(os.Stderr,
		"fetch blocks (%dB, dynamic): total=%d taken0=%d taken1=%d taken2=%d taken>2=%d; static(executed)=%d taken0=%d taken1=%d taken2=%d taken>2=%d\n",
		fetchBytes, dyn[0]+dyn[1]+dyn[2]+dynOver, dyn[0], dyn[1], dyn[2], dynOver,
		len(static), s0, s1, s2, sOver)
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

// elfISA reads Tag_RISCV_arch from .riscv.attributes and rewrites it in the
// canonical -march spelling: rv64i2p0_m2p0_a2p0_f2p0_d2p0_c2p0_zicsr0p0...
// becomes rv64gc_zicsr_zifencei_...
func elfISA(f *elf.File) string {
	sec := f.Section(".riscv.attributes")
	if sec == nil {
		return ""
	}
	data, err := sec.Data()
	if err != nil {
		return ""
	}
	start := -1
	for i := 0; i+4 <= len(data); i++ {
		if string(data[i:i+4]) == "rv64" {
			start = i
			break
		}
	}
	if start < 0 {
		return ""
	}
	end := start
	for end < len(data) && data[end] != 0 {
		end++
	}
	fields := strings.Split(string(data[start:end]), "_")
	base := strings.TrimSuffix(fields[0], "2p0")
	letters := strings.TrimPrefix(base, "rv64")
	var ext []string
	for _, fld := range fields[1:] {
		name := fld
		if i := strings.Index(name, "p"); i > 0 {
			// strip the trailing NpM version, keeping single-letter names
			j := i - 1
			for j > 0 && name[j-1] >= '0' && name[j-1] <= '9' {
				j--
			}
			name = name[:j]
		}
		if len(name) == 1 {
			letters += name
			continue
		}
		ext = append(ext, name)
	}
	if strings.Contains(letters, "i") && strings.Contains(letters, "m") &&
		strings.Contains(letters, "a") && strings.Contains(letters, "f") &&
		strings.Contains(letters, "d") {
		letters = strings.ReplaceAll(letters, "imafd", "g")
	}
	sort.Strings(ext)
	out := "rv64" + letters
	if len(ext) > 0 {
		out += "_" + strings.Join(ext, "_")
	}
	return out
}

func main() {
	elfPath := flag.String("elf", "", "bare-metal CoreMark ELF")
	cfgName := flag.String("cfg", "openpif_cand_b", "timing configuration preset (only openpif_cand_b exists)")
	itersFlag := flag.Uint64("iters", 0, "expected iteration count (0 = take it from tohost)")
	maxRetire := flag.Uint64("max-retired", traceLimit, "instruction limit for the functional trace")
	cflags := flag.String("cflags", defaultCFlags, "build flags recorded in the JSON")
	noCheck := flag.Bool("no-check", false, "do not verify the golden functional counts")
	penalty := flag.Int("penalty", 0, "override the mispredict restart delay in cycles (0 = pipeline-emergent default)")
	loopBytes := flag.Int("loopbuf-bytes", -1, "override the loop accelerator byte capacity (-1 = config value, 0 = disable)")
	fastJump := flag.Bool("fastjump", true, "enable the F1 fast-jump target predictor")
	fjDir := flag.Int("fastjump-dir", -1, "probe: resolve the pair's second jump direction/target from the F1 entry (-1 = config, 0 = off, 1 = on)")
	feStats := flag.Bool("fe-stats", false, "print frontend structure counters (loop buffer, fast jump, divider) to stderr")
	blockStats := flag.Bool("blockstats", false, "print the taken-branch distribution of 32 B fetch blocks to stderr")
	perfect := flag.Bool("perfect-pred", false, "diagnostic: predict all control flow exactly (structural ceiling)")
	audit := flag.Bool("audit", false, "print width-scalability histograms to stderr")
	storesPerCycle := flag.Int("stores-per-cycle", 1, "measurement probe: store commits per cycle (1 = single-port spec)")
	mispredTop := flag.Int("mispred-top", 0, "print the top-N mispredict static PCs with block taken counts")
	aluPorts := flag.Int("alu-ports", -1, "measurement probe: override the number of ALU issue ports (-1 = config)")
	issuePorts := flag.Int("issue-ports", -1, "measurement probe: override the total issue-grant cap (-1 = config)")
	brCap := flag.Int("iq-br-cap", -1, "measurement probe: override the branch IQ partition capacity (-1 = config)")
	iqInt := flag.Int("iq-int", -1, "measurement probe: override total integer IQ entries (-1 = config)")
	iqAlu := flag.Int("iq-alu-cap", -1, "measurement probe: override the ALU IQ partition capacity (-1 = config)")
	iqMul := flag.Int("iq-mul-cap", -1, "measurement probe: override the MUL IQ partition capacity (-1 = config)")
	lbRead := flag.Int("loopbuf-read", -1, "measurement probe: override the loop-buffer read port in uops/cycle (-1 = config)")
	windowCycles := flag.Int64("window-cycles", 0, "fixed-window methodology: stop after N cycles and report that window's counters (0 = full run)")
	flag.Parse()

	if *elfPath == "" {
		fmt.Fprintln(os.Stderr, "coremark: --elf is required")
		os.Exit(2)
	}
	conf, err := cfg.ByName(*cfgName)
	if err != nil {
		fmt.Fprintln(os.Stderr, "coremark:", err)
		os.Exit(2)
	}
	if *penalty < 0 {
		fmt.Fprintln(os.Stderr, "coremark: --penalty must be >= 0")
		os.Exit(2)
	}
	conf.PenaltyOverride = *penalty
	if *loopBytes >= 0 {
		conf.LoopBufBytes = *loopBytes
	}
	conf.FastJump = *fastJump
	if *fjDir >= 0 {
		conf.FastJumpDir = *fjDir != 0
	}
	if *storesPerCycle != 1 {
		conf.StoreCommit = *storesPerCycle
	}
	if *aluPorts >= 0 {
		conf.AluPorts = *aluPorts
		// Keep MUL/DIV and FP above the ALU window the scan covers.
		if conf.MulPort < conf.AluPorts {
			conf.MulPort = conf.AluPorts
			conf.FpPort = conf.AluPorts + 1
		}
	}
	if *issuePorts >= 0 {
		conf.IssuePorts = *issuePorts
	}
	if *brCap >= 0 {
		conf.IqBrCap = *brCap
	}
	if *iqInt >= 0 {
		conf.IqInt = *iqInt
	}
	if *iqAlu >= 0 {
		conf.IqAluCap = *iqAlu
	}
	if *iqMul >= 0 {
		conf.IqMulCap = *iqMul
	}
	if *lbRead >= 0 {
		conf.LoopBufRead = *lbRead
	}
	if err := conf.Validate(); err != nil {
		fmt.Fprintln(os.Stderr, "coremark:", err)
		os.Exit(2)
	}

	m, entry, raw, err := loadELF(*elfPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "coremark:", err)
		os.Exit(1)
	}
	sum := sha256.Sum256(raw)
	sha := hex.EncodeToString(sum[:])

	f, err := elf.Open(*elfPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "coremark:", err)
		os.Exit(1)
	}
	isaStr := elfISA(f)

	trace, st, err := core.BuildTrace(m, entry, func() bool { return m.ToHostSet }, *maxRetire)
	if err != nil {
		fmt.Fprintln(os.Stderr, "coremark: functional run:", err)
		os.Exit(1)
	}
	if !m.ToHostSet || m.ToHost == 0 {
		fmt.Fprintf(os.Stderr, "coremark: program did not report success (tohost=%d writes=%v, retired=%d)\n",
			m.ToHost, m.ToHostWrites, st.Retired)
		os.Exit(1)
	}
	iters := m.ToHost - 1
	if *itersFlag != 0 && *itersFlag != iters {
		fmt.Fprintf(os.Stderr, "coremark: ELF ran %d iteration(s) but --iters=%d\n", iters, *itersFlag)
		os.Exit(1)
	}

	startIdx, stopIdx, timed := timedWindow(f, trace)
	if *blockStats {
		lo, hi := 0, len(trace)
		if timed {
			lo, hi = startIdx, stopIdx
		}
		printBlockStats(trace[lo:hi], conf.FetchBytes)
	}
	c := core.New(conf)
	c.PerfectPred = *perfect
	c.FastJumpCover = *audit || *feStats
	if *windowCycles > 0 {
		c.SetWindow(*windowCycles)
	}
	if timed {
		c.MarkTrace(startIdx, stopIdx)
	}
	st2, err := c.Run(trace)
	if err != nil {
		fmt.Fprintln(os.Stderr, "coremark:", err)
		os.Exit(1)
	}
	if *feStats {
		fmt.Fprintf(os.Stderr, "fe: loop_fills=%d loop_hit_cycles=%d loop_served=%d fast_jumps=%d (in=%d cross=%d skipped=%d) div_stalls=%d store_bypass2=%d loop_backedge_served=%d mispreds_in_loop=%d/%d mispreds_pair_second=%d\n",
			st2.LoopFills, st2.LoopHits, st2.LoopServed, st2.FastJumps,
			st2.FastJumpIn, st2.FastJumpCross, st2.FastJumpSkipped, st2.DivStalls, st2.StoreBypass2,
			st2.LoopBackedgeServed, st2.MispredInLoop, st2.Mispredicts, st2.MispredPairSecond)
		bodies := c.LoopBodies()
		if len(bodies) > 8 {
			bodies = bodies[:8]
		}
		for _, b := range bodies {
			fmt.Fprintf(os.Stderr, "loop_body: [%#x,%#x) fills=%d\n", b.Lo, b.Hi, b.Fills)
		}
	}
	if *audit || *feStats {
		elig, miss, chained := c.FastJumpMisses(trace)
		printFastJumpCoverage(trace, conf.FetchBytes, st2, elig, miss, chained)
		if ids := c.FastJumpMissedFirst(trace); len(ids) > 0 {
			lim := len(ids)
			if lim > 8 {
				lim = 8
			}
			for _, i := range ids[:lim] {
				fmt.Fprintf(os.Stderr, "fastjump_missed: idx=%d pc=%#x next_pc=%#x target=%#x taken=%v prev_taken=%v prev_next=%#x\n",
					i, trace[i].PC, trace[i+1].PC, trace[i].NextPC, trace[i].Taken,
					trace[i-1].Taken, trace[i-1].NextPC)
			}
		}
	}
	if *audit {
		fmt.Fprintf(os.Stderr, "cfg: %s\n", conf.String())
		if win, ok := c.AuditWindow(); ok {
			printLoopEligibility(trace[startIdx:stopIdx], conf)
			printAudit(c, win, trace[startIdx:stopIdx])
		} else {
			printLoopEligibility(trace, conf)
			printAudit(c, st2, trace)
		}
	}
	if *mispredTop > 0 {
		if win, ok := c.AuditWindow(); ok {
			printMispredTop(win.MisHist, trace, conf.FetchBytes, *mispredTop)
		} else {
			printMispredTop(st2.MisHist, trace, conf.FetchBytes, *mispredTop)
		}
	}

	res := result{
		Config:           conf.Name,
		ELF:              *elfPath,
		ELFSHA256:        sha,
		ISA:              isaStr,
		CFlags:           *cflags,
		Iters:            iters,
		Cycles:           st2.Cycles,
		CyclesTotal:      st2.Cycles,
		Retired:          st2.Retired,
		RetiredTotal:     st2.Retired,
		IPC:              st2.IPC(),
		CMPerMHz:         float64(iters) * 1e6 / float64(st2.Cycles),
		CRCOK:            m.ToHost == iters+1,
		Mispredicts:      st2.Mispredicts,
		MisDir:           st2.MisDir,
		MisTarget:        st2.MisTarget,
		MisRet:           st2.MisRet,
		Branches:         st2.Branches,
		TakenBranches:    st2.TakenBranches,
		Jal:              st2.Jal,
		Jalr:             st2.Jalr,
		Loads:            st2.Loads,
		Stores:           st2.Stores,
		FetchStallCycles: st2.FetchStallCycles,
		LoadUseStalls:    st2.LoadUseStalls,
		L1DMiss:          st2.L1DMiss,
		L2Miss:           st2.L2Miss,
		L1IMiss:          st2.L1IMiss,
		IQEmptyCycles:    st2.IQEmptyCycles,
		Replays:          st2.Replays,
		Forwarded:        st2.Forwarded,
		PrfReadStalls:    st2.PrfReadStalls,
		PrfWriteStalls:   st2.PrfWriteStalls,
		WayPredWrong:     st2.WayPredWrong,
		WayPredReplays:   st2.WayPredReplays,
		MDPBypass:        st2.MDPBypass,
		MDPConflict:      st2.MDPConflict,
		PredCond:         st2.PredCond,
		PredUbtbHit:      st2.PredUbtbHit,
		PredBtbHit:       st2.PredBtbHit,
		PredItHit:        st2.PredItHit,
		PredTageProv:     st2.PredTageProv,
		PredTageT0:       st2.PredTageT0,
		PredAlloc:        st2.PredAlloc,
	}

	// A fixed-window run stops before the timed loop closes, so the timed
	// window check only applies to full runs.
	if timed && *windowCycles <= 0 {
		cs, ok1 := c.MarkCycle[startIdx]
		ce, ok2 := c.MarkCycle[stopIdx]
		if !ok1 || !ok2 || ce <= cs {
			fmt.Fprintf(os.Stderr, "coremark: timed window [%d,%d) did not retire (marks %v %v)\n", startIdx, stopIdx, ok1, ok2)
			os.Exit(1)
		}
		res.Cycles = uint64(ce - cs)
		res.Retired = uint64(stopIdx - startIdx)
		res.IPC = float64(res.Retired) / float64(res.Cycles)
		res.CMPerMHz = float64(iters) * 1e6 / float64(res.Cycles)
	}

	if !*noCheck {
		g, ok := golden[sha]
		if !ok {
			fmt.Fprintf(os.Stderr, "coremark: WARNING no golden entry for sha256 %s; functional counts unverified\n", sha)
		} else {
			if err := g.check(&res); err != nil {
				fmt.Fprintln(os.Stderr, "coremark: golden check FAILED:", err)
				os.Exit(1)
			}
			res.GoldenChecked = true
			res.ISA = g.ISA
			res.CFlags = g.CFlags
		}
	}

	res.WindowCycles = *windowCycles
	if *windowCycles > 0 {
		if win, ok := c.WindowStats(); ok {
			res.Window = &windowResult{
				Cycles: win.Cycles, Retired: win.Retired, IPC: win.IPC(),
				Branches: win.Branches, Mispredicts: win.Mispredicts,
				FetchStalls:   win.FetchStallCycles,
				WayScanCycles: win.WayScanCycles, WayWaitCycles: win.WayWaitCycles,
				FetchGroups: win.FetchGroups, WayProbes: win.WayProbes,
				WayPredWrong: win.WayPredWrong,
				StallICache:  win.StallICache, StallIbufFull: win.StallIbufFull,
				StallRedirect: win.StallRedirect, StallMshrI: win.StallMshrI,
				PredInjected: win.PredInjected,
				PredCond:     win.PredCond, PredUbtbHit: win.PredUbtbHit,
				PredBtbHit: win.PredBtbHit, PredItHit: win.PredItHit,
				PredTageProv: win.PredTageProv, PredTageT0: win.PredTageT0,
				PredAlloc:     win.PredAlloc,
				LoadUseStalls: win.LoadUseStalls, IQEmptyCycles: win.IQEmptyCycles,
				L1IMiss: win.L1IMiss, L1DMiss: win.L1DMiss, L2Miss: win.L2Miss,
				SplitGroups: win.SplitGroups, LoopHits: win.LoopHits,
				LoopServed: win.LoopServed, MDPBypass: win.MDPBypass,
				MDPConflict:   win.MDPConflict,
				PrfReadStalls: win.PrfReadStalls, PrfWriteStall: win.PrfWriteStalls,
			}
			res.Structural = map[string]uint64{
				"way_probes": win.WayProbes, "way_scan_cycles": win.WayScanCycles,
				"way_pred_wrong": win.WayPredWrong, "way_pred_replays": win.WayPredReplays,
				"split_groups": win.SplitGroups, "mdp_bypass": win.MDPBypass,
				"mdp_conflict": win.MDPConflict, "pred_injected": win.PredInjected,
				"loop_fills": win.LoopFills, "loop_served": win.LoopServed,
				"prf_read_stalls": win.PrfReadStalls, "prf_write_stalls": win.PrfWriteStalls,
			}
		}
	}
	enc := json.NewEncoder(os.Stdout)
	if err := enc.Encode(res); err != nil {
		fmt.Fprintln(os.Stderr, "coremark:", err)
		os.Exit(1)
	}
}
