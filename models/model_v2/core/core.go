// Package core implements the cycle-level timing model of the OPENPIF core.
// openpif is 6-wide with four front-end stages (F1..F4, D1/D2, R1/R2,
// I1/I2, E1/E2/M1, W1); openpiflike keeps the frozen 4-wide, 3-retire,
// F1..F3 12-stage calibration frame.  Both share the out-of-order backend,
// non-blocking L1I/L1D, L2 and the BPU structures of microarch/bpu.
//
// Functional semantics live in package isa: core.BuildTrace executes the
// program in program order through isa.Decode/Exec and records the resolved
// control flow and effective addresses.  The timing engine consumes that
// trace, so it never re-implements instruction semantics.
package core

import (
	"fmt"
	"math"
	"sort"

	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
)

const never = int64(math.MaxInt64)

type fuKind uint8

const (
	fuALU fuKind = iota
	fuBranch
	fuMul
	fuDiv
	fuLoad
	fuStore
	fuFP
	fuCSR
)

func (f fuKind) String() string {
	switch f {
	case fuALU:
		return "alu"
	case fuBranch:
		return "branch"
	case fuMul:
		return "mul"
	case fuDiv:
		return "div"
	case fuLoad:
		return "load"
	case fuStore:
		return "store"
	case fuFP:
		return "fp"
	case fuCSR:
		return "csr"
	}
	return "fu?"
}

type uop struct {
	op    *Op
	trIdx int
	seq   uint64
	fu    fuKind

	rd      uint8
	dst     int // physical destination, -1 when no write
	oldPreg int

	src      [2]uint8
	srcPreg  [2]int
	srcReady [2]int64
	srcLoad  [2]bool
	nsrc     int

	// decAt is the cycle the uop entered the decode latch (D1); with
	// cfg.DecodeStages == 2 rename requires one more cycle (D2).
	decAt int64

	// PRF file split (see prfOperands): operands read from the int/fp array
	// this issue, whether the destination is an f register, and whether the
	// result is waiting in wrQueue for a write port.
	intSrc   int
	fpSrc    int
	fpDst    bool
	wrQueued bool

	issued   bool
	done     bool
	resolved bool
	issue    int64
	doneAt   int64
	retryAt  int64

	pred     prediction
	isCall   bool
	isRet    bool
	cp       int // checkpoint index, -1 = none
	bpuSnap  bpuSnapshot
	fromLoop bool // served by the loop buffer: no BPU/BTB/TAGE access

	rob  int
	inIQ bool
	lq   *lqEntry
	sq   *sqEntry

	// E1 redirect facts, kept on the uop so a squashed speculative instance
	// cannot overwrite the committed instance's timeline record.
	mispred bool
	restart int64

	// Full (dynamic-fetch) mode.  These carry the values the trace path used
	// to precompute: the renamed sources read from the physical register file
	// at issue, the datapath result, a store's data and byte strobe, and the
	// precise exception an instruction raised.
	full      bool
	srcVal    [2]uint64
	dstVal    uint64
	storeData uint64
	strb      uint8
	archOnly  bool // value is produced at commit (CSR/system/FP-ALU/AMO)
	fault     bool
	faultC    uint64
	faultT    uint64
}

type robSlot struct {
	u    *uop
	done bool
}

type checkpoint struct {
	valid bool
	seq   uint64
	rat   [32]int
}

type lqEntry struct {
	seq   uint64
	addr  uint64
	size  uint8
	valid bool
	u     *uop
}

type sqEntry struct {
	seq       uint64
	addr      uint64
	size      uint8
	data      uint64 // store data, written at commit
	strb      uint8  // byte strobe for the low size bytes
	addrValid bool
	committed bool
	valid     bool
	u         *uop
}

// Stats is the counter set of model_spec.md §3.3.
type Stats struct {
	Cycles           uint64
	Retired          uint64
	Branches         uint64
	TakenBranches    uint64
	Loads            uint64
	Stores           uint64
	Jal              uint64
	Jalr             uint64
	Mispredicts      uint64
	FetchStallCycles uint64
	LoadUseStalls    uint64
	L1DMiss          uint64
	L2Miss           uint64
	IQEmptyCycles    uint64
	Replays          uint64
	Forwarded        uint64
	PartialForwards  uint64 // loads whose value merged bytes from SQ entries
	MDPReplays       uint64 // full-mode memory-order replays (squash + refetch)
	FlushCycles      uint64 // redirects that squashed younger instructions
	StallCycles      uint64 // cycles with no issue grant while work is in flight

	// Full-mode front-end attribution (dynamic fetch only).  These separate
	// the fetch-buffer pipeline from the group-latency, redirect and
	// backpressure costs so a full-vs-trace gap can be attributed exactly.
	FetchDeliverCycles    uint64 // cycles F3 moved instructions into the ibuf
	FetchLaunchCycles     uint64 // cycles at least one group was launched
	FetchLaunchCount      uint64 // groups launched
	FetchIbufGateCycles   uint64 // launch blocked: ibuf+dpend at IbufEntries
	FetchGroupLimitCycles uint64 // launch blocked: MSHR/in-flight group limit
	RedirectStallCycles   uint64 // fetch held by the post-redirect bubble
	IbufFullCycles        uint64 // F3 blocked because the ibuf was full
	FeEmptyCycles         uint64 // no ibuf, no group, no decQ: front end empty
	IbufOccSum            uint64 // sum of ibuf occupancy, per cycle
	FetchMultiGroupCycles uint64 // cycles F3 drained more than one fetch group
	RedirectKills         uint64 // fetched instructions discarded by a redirect
	// PRF port arbitration (structural).  PrfReadStalls counts uop-cycles in
	// which an otherwise-issuable uop lacked a source read port; PrfWriteStalls
	// counts writebacks deferred because the array's write ports were busy.
	PrfReadStalls  uint64
	PrfWriteStalls uint64
	// InflightStall counts rename stalls caused by cfg.RobInflightMax (the
	// dispatch window), not by the ROB array depth.
	InflightStall uint64
	// IQEmptyPart counts, per issue partition, the cycles in which the
	// partition holds no *ready* entry while the ROB still has dispatch room.
	// This is the PMU's iq_empty definition (per partition, ROB-runout aware),
	// not "no grant at all": the global view under-counts, because one ready
	// uop in any partition hides an empty one.  Index: ALU, MUL, BR, MEM, FP.
	IQEmptyPart [5]uint64
	// IQEmptyAll counts the cycles in which no partition has a ready entry
	// while the ROB has dispatch room: the PMU 0x33 "IQ empty" event.
	IQEmptyAll uint64
	// LoadUseEntries accumulates, every cycle, the number of IQ entries whose
	// source producer is an in-flight load that is not ready yet.  The PMU
	// counts entries, not cycles, so a cycle with three blocked entries adds
	// three.  LoadUseStalls keeps the per-cycle view for continuity.
	LoadUseEntries uint64
	// IBufWriteConflictCycles counts cycles where a partially delivered fetch
	// group was stopped by the F3->ibuf write budget (12 instructions/64 B),
	// as opposed to the ibuf being full or the group queue being full.
	IBufWriteConflictCycles uint64
	// WayBankConflictCycles counts fetch groups whose tag access had to wait
	// for a tag/data bank already busy with another group in the same cycle.
	WayBankConflictCycles uint64
	// Stall is the per-cycle attribution table (see stall.go): every cycle is
	// either an issue cycle or charged to one primary cause.
	Stall StallStats
	// L1DPortStalls counts load issues deferred because no L1D data read port
	// was free this cycle; L1DStoreRMWStalls counts store issues deferred
	// because the ECC re-encode could not get data port 1; L1DStoreRMW counts
	// the re-encode reads performed.
	L2ReqWait         uint64 // cycles L1 misses waited for an L2 request port
	L2RetWait         uint64 // cycles refills waited for an L2 return port
	L1DPortStalls     uint64
	L1DStoreRMWStalls uint64
	L1DStoreRMW       uint64
	// RedirectRefillSum/Count is the refill depth: cycles from the E1 redirect
	// to the first grant of an instruction fetched after it.  backend.md §6
	// specifies 9 (F1..R2 are 8 stages, I1 is the 9th boundary); the value is
	// an observation of the pipeline depth, never a penalty.
	RedirectRefillSum   uint64
	RedirectRefillCount uint64
	// PrfWakeupDelays counts results whose consumer could not be selected in
	// the writeback cycle because the class reaches the PRF write bus instead
	// of the E1->I2 direct bypass (cfg.PrfWakeupLat, backend.md §5.1).
	PrfWakeupDelays uint64

	L1IMiss         uint64
	Issued          uint64
	NoReadyCycles   uint64
	MisDir          uint64
	MisTarget       uint64
	MisRet          uint64
	BubbleCycles    uint64
	IbufStallCycles uint64
	FetchMissCycles uint64
	DispatchStalls  uint64
	RenameStalls    uint64
	CPStalls        uint64
	InstFetched     uint64
	NoReadyIQSum    uint64
	NoReadyRobMax   int
	NoReadyRobMin   int
	FetchPushCycles uint64
	LoopHits        uint64 // cycles the loop accelerator supplied fetch
	LoopFills       uint64 // loop-buffer arming events
	LoopServed      uint64 // instructions served from the loop buffer
	FastJumps       uint64 // back-to-back taken pairs folded into one fetch
	DivStalls       uint64 // divider busy when a DIV reached issue

	// Front-end structure costs (structural model, not defects).
	WayProbes      uint64 // L1I tag probes spent on group fetches (sum)
	WayScanCycles  uint64 // extra fetch cycles from serial way scanning
	WayPredWrong   uint64 // scans that did not start on the true way
	WayPredReplays uint64 // extra data-access replays after a wrong prediction
	WayWaitCycles  uint64 // cycles the oldest group waited on its own tag scan
	SplitGroups    uint64 // 64 B groups that needed >1 ibuf write bundle (12+4)
	FetchGroups    uint64 // 64 B fetch groups issued into the front end
	L1IPrefetch    uint64 // next-line prefetch requests issued
	MDPBypass      uint64 // loads issued past an older store with unknown addr
	MDPConflict    uint64 // such loads replayed on a later address conflict
	PredInjected   uint64 // mispredicts injected by PredictorPenaltyPermille
	PredCond       uint64 // conditional-branch predictions
	PredUbtbHit    uint64
	PredBtbHit     uint64
	PredItHit      uint64
	PredTageProv   uint64 // TAGE provider was a tagged table
	PredTageT0     uint64 // TAGE answered from T0
	PredAlloc      uint64 // tagged-table allocations

	// Width-scalability audit.  All counters are sampled once per simulated
	// cycle and never feed timing decisions.
	IssueHist          [9]uint64  // cycles by issue grants (0..8)
	RetireHist         [7]uint64  // cycles by retired uops (0..6)
	FetchByteHist      [65]uint64 // cycles by bytes delivered into ibuf
	ResolveHist        [3]uint64  // cycles by branches resolved (0..2)
	RobHeadBlockCycles uint64
	IntIQOccSum        uint64
	FpIQOccSum         uint64
	MemIQOccSum        uint64
	IntIQReady         uint64 // cycles with >= CoreWidth ready int-IQ entries
	FpIQReady          uint64
	MemIQReady         uint64
	IQSampleCycles     uint64
	DispStallRob       uint64
	DispStallIqInt     uint64
	DispStallIqAlu     uint64
	DispStallIqMul     uint64
	DispStallIqBr      uint64
	DispStallIqFp      uint64
	DispStallIqMem     uint64
	DispStallLq        uint64
	DispStallSq        uint64
	StallRedirect      uint64 // fetch held by the post-redirect bubble
	StallICache        uint64 // oldest block not ready (L1I/refill)
	StallIbufFull      uint64 // ibuf or pending-block backpressure
	StallMshrI         uint64 // L1I MSHR file exhausted
	StallBlockQueue    uint64 // fetch-block queue at the MSHR-I depth
	BranchesResolved   uint64
	StoreBypass2       uint64 // probes that committed a second store in a cycle
	MisHist            []MisPredEntry

	// Fetch-supply attribution.  supply* indexes SupplyHist and classifies
	// every cycle exclusively by why the F3->ibuf port delivered the bytes it
	// did; FetchByteLoopHist isolates the loop-buffer share of
	// FetchByteHist and the StallIbuf* counters split the ibuf-full total.
	FetchByteLoopHist [65]uint64
	SupplyHist        [5]uint64
	StallIbufGate     uint64 // fetch gate: ibuf + pending blocks at IbufEntries
	StallIbufWrite    uint64 // F3 write stopped because the ibuf is full
	StallIbufLoop     uint64 // loop-buffer hit with no ibuf room

	// Fast-jump coverage, cumulative over the run (not windowed): in-group
	// pairs share one aligned fetch group, cross pairs span groups, skipped
	// counts eligible pairs the fetch saw while FastJump was disabled.
	FastJumpIn      uint64
	FastJumpCross   uint64
	FastJumpSkipped uint64

	// Loop-buffer coverage diagnostics (windowed): control-flow instructions
	// served from the buffer, taken backward branches among them, and the
	// mispredicts whose PC lies inside a body the accelerator armed.
	LoopCtrlServed     uint64
	LoopBackedgeServed uint64
	MispredInLoop      uint64
	LoopMisHist        []MisPredEntry
	MispredPairSecond  uint64 // mispredicts at the second jump of a folded pair
}

// Fetch-supply outcome of one cycle (exclusive).
const (
	SupplyDelivered    = iota // F3 wrote at least one byte into the ibuf
	SupplyRedirect            // fetch held by the post-redirect bubble
	SupplyBackpressure        // ibuf/pending-block or MSHR-I queue full
	SupplyBlockWait           // oldest block has not reached its ready cycle
	SupplyIdle                // no block in flight (front-end latency/trace end)
)

// MisPredEntry is one (static PC, count) bucket of the mispredict histogram.
type MisPredEntry struct {
	PC    uint64
	Count uint64
}

// IPC returns retired/cycles.
func (s Stats) IPC() float64 {
	if s.Cycles == 0 {
		return 0
	}
	return float64(s.Retired) / float64(s.Cycles)
}

// Core is one timing-model instance.  It is deterministic: no goroutines, no
// maps in the simulated path, no time- or address-dependent choices.
type Core struct {
	cfg   cfg.Config
	trace []Op
	bpu   *bpu
	l1i   *cache
	l1d   *cache
	l2    *l2

	// Rename.
	rat       [32]int
	pregReady []int64
	pregProd  []fuKind
	free      []int
	cps       []checkpoint
	seq       uint64

	// ROB.
	rob      []robSlot
	robHead  int
	robCount int

	// wrQueue holds results whose execution finished but whose PRF write port
	// was busy.  FIFO in completion (ROB) order; drained one per port per
	// cycle before newly completing results are considered.
	wrQueue []*uop

	// Issue queues, program order.  FP has its own queue so the audit can
	// report each partition separately.
	intIQ []*uop
	fpIQ  []*uop
	memIQ []*uop

	// Load/store queues.
	lq      []*lqEntry
	sq      []*sqEntry
	commitQ []*sqEntry

	// Pipeline latches.  decQ is the D1 latch; with cfg.DecodeStages == 2 the
	// uop also passes a D2 register (backend.md §6: the RTL decode is two
	// stages, D1/D2), modelled as one cycle of AGE in decQ rather than a
	// second buffer: an entry renamed in the cycle it was decoded would be a
	// one-stage decode path.
	ibuf []int
	decQ []*uop
	renQ []*uop

	// Frontend.
	fetchIdx int
	fetchPC  uint64
	blocks   []*fetchBlock
	lb       loopBuf
	lbServed map[int]bool // trace indices served by the loop buffer
	lbRanges []pcRange    // static bodies the accelerator has armed
	lbBacks  []uint64     // backedge PCs of those bodies
	fjSecond map[int]bool // trace indices delivered as the second of a folded pair

	// Full (dynamic-fetch) mode loop buffer.  The trace accelerator above is
	// driven by trace indices, which do not exist on the dynamic PC stream;
	// this one is armed, served and disarmed purely from PCs (see full.go).
	flb      fullLoopBuf
	flbEpoch uint64 // current generation; a buffer from an older one is dead
	fpath    []fetchPathEntry

	// Single in-flight divider (backend.md: one DIV unit, not pipelined).
	divUop *uop

	now         int64
	bubbleUntil int64
	l1dPorts    [8]bool // L1D data read ports used this cycle

	// Stall attribution (observation only; see stall.go).
	stall               StallStats
	snap                stallSnap
	hitThisCycle        [StallCauseCount]bool
	primaryThisCycle    StallCause
	loadUseThisCycle    bool
	mshrReplayThisCycle bool
	redirAt             int64 // cycle of the last redirect (E1 resolve)
	redirSeq            uint64
	redirWait           bool
	done                bool
	stats               Stats
	retired             uint64

	// Full mode: instructions are fetched and decoded from bus at the
	// predicted PC, and architectural state is updated at commit.  The trace
	// path (Run) leaves full=false and is unaffected.
	full       bool
	bus        isa.Bus
	arch       *isa.State
	pregVal    []uint64
	fgs        []*fullBlock // fetch groups in flight, program order
	fibuf      []*uop       // fetch buffer between F3 and decode (48 entries)
	stopStore  func(addr uint64) bool
	halted     bool
	haltFetch  bool
	pendSquash *uop
	pendTarget uint64

	// TraceRetire records every committed instruction's architectural effect
	// in RetireLog for the full-vs-trace differential checker.  It is a pure
	// diagnostic: no timing decision reads it, and it is off by default.
	TraceRetire bool
	RetireLog   []RetireRecord

	// Debug observation (full mode).  ev is the per-cycle event record; the
	// observer fields gate Snapshot delivery to a cycle window.
	ev           DebugEvents
	lastFlush    flushInfo
	dbgObs       func(int64, *FullSnapshot)
	dbgStart     int64
	dbgEnd       int64
	dbgLimit     int
	dbgSamples   int
	dbgLast      int64
	dbgTruncated bool

	// BreakCycle arms runtime.Breakpoint() at one simulated cycle (-1 off).
	BreakCycle int64

	// PerfectPred is a modeling diagnostic: it reports the cycles an ideal
	// direction/target predictor would take.  It is not a configuration knob.
	PerfectPred bool

	// FastJumpCover records, per trace index, that the fetch folded the
	// back-to-back taken pair starting there.  It is a diagnostic switch for
	// FastJumpMisses and allocates one byte per trace entry while enabled.
	FastJumpCover bool
	fjCover       []bool

	// markTrace holds trace indices whose retirement cycle the caller wants
	// (the CoreMark timing window boundaries).  MarkCycle maps them to cycles.
	markTrace []int
	markPos   int
	MarkCycle map[int]int64

	winAudit   Stats
	winAuditOK bool
	winStart   int64
	winBase    auditBase

	// tagBusyUntil is the cycle the single L1I tag port becomes free again
	// (FetchTagPortShared).
	tagBusyUntil int64

	// wpLast is the per-set L1I last-hit-way table (frontend.md §3, 手册
	// §7.2.2). -1 = invalid.  It is only consulted when the tag array is
	// serial (L1ITagParallel=false) and trained on every group fetch.
	wpLast []int

	// windowCycles > 0 makes Run stop at that cycle and snapshot the counters
	// (the fixed-window methodology used for RTL A/B: first N cycles from
	// reset).  windowOK reports that the snapshot is valid.
	windowCycles int64
	windowStats  Stats
	windowOK     bool

	// TimelineEnabled makes Run allocate Timeline, one record per trace entry,
	// and fill in the per-instruction fetch/issue/done/retire cycles plus the
	// E1 redirect facts.  It is a pure observation hook: no timing decision
	// reads it, so enabling it cannot change the simulated cycles.  Off by
	// default (one record is ~100 MB for the hp10 CoreMark trace).
	TimelineEnabled bool
	Timeline        []UopTimeline
}

// UopTimeline is the per-trace-entry timing record of TimelineEnabled.  Cycle
// fields are absolute model cycles and are -1 until the event happens.
// Fetch is the cycle the instruction was written into the ibuf (F3 deliver or
// loop-buffer supply); Issue/Done/Retire are the pipeline stages of the same
// uop.  Mispred/Restart are set at E1 resolution: Restart is the number of
// cycles fetch is held off after the redirect (bubbleUntil = E1 cycle +
// Restart), exactly the value resolveBranches charges.
type UopTimeline struct {
	Fetch   int64
	Issue   int64
	Done    int64
	Retire  int64
	Mispred bool
	Restart int64
}

// auditBase snapshots the cumulative counters at the opening timing mark so
// captureAudit can report them over the window.  The histograms are already
// reset, but these scalars keep running for the full-run JSON contract.
type auditBase struct {
	issued, instFetched, fetchPush    uint64
	fetchStall, fetchMiss, ibufStall  uint64
	loadUse, loopHits, loopFills      uint64
	loopServed, divStalls, storeByp2  uint64
	mispredicts                       uint64
	loopCtrl, loopBack, mispredInLoop uint64
	prfRead, prfWrite, prfWake        uint64
	stall                             StallStats
}

// pcRange is the [lo,hi) static span of an armed loop body, backedge
// included, plus how many times the accelerator filled that body.
type pcRange struct {
	lo, hi uint64
	fills  uint32
}

// LoopBody is one armed loop body, reported for diagnostics.
type LoopBody struct {
	Lo, Hi uint64
	Fills  uint32
}

// LoopBodies returns a copy of the armed loop bodies, hottest fill count first.
func (c *Core) LoopBodies() []LoopBody {
	out := make([]LoopBody, len(c.lbRanges))
	for i, r := range c.lbRanges {
		out[i] = LoopBody{Lo: r.lo, Hi: r.hi, Fills: r.fills}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Fills != out[j].Fills {
			return out[i].Fills > out[j].Fills
		}
		return out[i].Lo < out[j].Lo
	})
	return out
}

type fetchBlock struct {
	idx   int
	count int
	pos   int
	bytes int
	start uint64
	end   uint64
	ready int64
	loop  bool // filled by the loop accelerator
	split bool // already counted as a 12+4 / byte-limited split
	miss  bool // wait is an L1I miss/refill (else it is a tag-scan wait)
}

// loopBuf is the short-loop accelerator of manual §7.2.3.  It is armed from
// the dynamic trace when a taken backward branch closes a body that satisfies
// the size and content rules of microarch/frontend.md §6; after that the body
// is served from the buffer without L1I, BTB or TAGE access.
type loopBuf struct {
	valid   bool
	startPC uint64 // body entry PC (also the backedge target)
	baseIdx int    // trace index of the current iteration's first instruction
	pos     int    // instructions of the current iteration already served
	count   int
}

// New returns a timing model for c with empty state.
func New(c cfg.Config) *Core {
	core := &Core{
		cfg:        c,
		bpu:        newBPU(c),
		l1i:        newCache("l1i", c.L1IKB, l1iWays(c), c.L1LineB, int64(c.L1IHitLatency), c.MshrI, c.L1IFillRoundRobin),
		l1d:        newCache("l1d", c.L1DKB, c.L1Ways, c.L1LineB, l1dHitLat(c), c.MshrD),
		l2:         newL2(c.L2KB, c.L2Ways, c.L1LineB, int64(c.L2Latency), 90, c.L2ReqPorts, c.L2RetPorts),
		pregReady:  make([]int64, c.PrfInt),
		pregProd:   make([]fuKind, c.PrfInt),
		pregVal:    make([]uint64, c.PrfInt),
		rob:        make([]robSlot, c.RobEntries),
		cps:        make([]checkpoint, c.RATCheckpoints),
		BreakCycle: -1,
		MarkCycle:  make(map[int]int64),
		lbServed:   make(map[int]bool),
	}
	ways := l1iWays(c)
	core.wpLast = make([]int, cfg.Sets(c.L1IKB, ways, c.L1LineB))
	for i := range core.wpLast {
		core.wpLast[i] = -1
	}
	for i := 0; i < 32; i++ {
		core.rat[i] = i
	}
	for i := c.PrfInt - 1; i >= 32; i-- {
		core.free = append(core.free, i)
	}
	return core
}

// l1iWays is the L1I associativity (L1IAssoc overrides L1Ways).
func l1iWays(c cfg.Config) int {
	if c.L1IAssoc > 0 {
		return c.L1IAssoc
	}
	return c.L1Ways
}

// l1dHitLat is the L1D hit latency (built-in 2 cycles, overridable for
// model-vs-RTL sanity checks).
func l1dHitLat(c cfg.Config) int64 {
	if c.L1DHitLat > 0 {
		return int64(c.L1DHitLat)
	}
	return 2
}

// MarkTrace asks the core to record the retire cycle of the given trace
// indices in MarkCycle.  The CoreMark harness marks the two mcycle reads that
// bracket the timed loop, so the score uses the timed window, not init.
// SetWindow makes Run stop after n cycles and snapshot the counters, which
// reproduces the fixed-window RTL methodology (first n cycles from reset).
func (c *Core) SetWindow(n int64) { c.windowCycles = n }

// WindowStats returns the snapshot taken by SetWindow.
func (c *Core) WindowStats() (Stats, bool) { return c.windowStats, c.windowOK }

func (c *Core) MarkTrace(idx ...int) {
	c.markTrace = append(c.markTrace[:0], idx...)
	sort.Ints(c.markTrace)
	c.markPos = 0
}

func (c *Core) srcCount(in isa.Inst) int {
	switch in.Class {
	case isa.ClassOp, isa.ClassOp32, isa.ClassMul, isa.ClassDiv,
		isa.ClassBranch, isa.ClassStore, isa.ClassAmo, isa.ClassLrSc:
		return 2
	case isa.ClassLoad, isa.ClassJalr, isa.ClassOpImm, isa.ClassOpImm32, isa.ClassCsr:
		return 1
	}
	return 0
}

// prfOperands splits a uop's source operands between the int and fp PRF
// arrays and reports whether the destination lives in the fp array.  FP
// instructions reuse the integer Class values (Isa.Inst.FpOp marks them), so
// the file is decided by the FpOp encoding rather than by fuKind.  The split
// matters for port arbitration: the RTL has separate int (14R/8W) and fp
// (2R/2W) arrays, so an fp operand never consumes an integer read port.
func (c *Core) prfOperands(in isa.Inst) (intSrc, fpSrc int, fpDst bool) {
	n := c.srcCount(in)
	if in.FpOp == isa.FpNone {
		return n, 0, false
	}
	switch in.FpOp {
	case isa.FpLoadH: // flh: int base -> f dest
		return 1, 0, true
	case isa.FpStoreH: // fsh: int base + f data
		return 1, 1, false
	case isa.FpMvXH: // fmv.x.h: f source -> int dest
		return 0, 1, false
	case isa.FpMvHX: // fmv.h.x: int source -> f dest
		return 1, 0, true
	case isa.FpClassH, isa.FpCvtWH, isa.FpCvtWuH, isa.FpCvtLH, isa.FpCvtLuH:
		return 0, 1, false // f source -> int dest
	case isa.FpCvtHW, isa.FpCvtHWu, isa.FpCvtHL, isa.FpCvtHLu:
		return 1, 0, true // int source -> f dest
	case isa.FpCvtSH, isa.FpCvtDH, isa.FpCvtHS, isa.FpCvtHD:
		return 0, 1, true // f -> f
	case isa.FpEqH, isa.FpLtH, isa.FpLeH:
		return 0, n, false // two f sources -> int dest
	default:
		// Arith/sign/min/max: two f sources -> f dest.  An fma's addend
		// (Rs3) is not a separately tracked dependency in this model, so it
		// is not charged to a read port (recorded as an approximation).
		return 0, n, true
	}
}

func (c *Core) classify(in isa.Inst) fuKind {
	switch in.Class {
	case isa.ClassLoad:
		return fuLoad
	case isa.ClassStore, isa.ClassAmo, isa.ClassLrSc:
		return fuStore
	case isa.ClassBranch, isa.ClassJal, isa.ClassJalr:
		return fuBranch
	case isa.ClassMul:
		return fuMul
	case isa.ClassDiv:
		return fuDiv
	case isa.ClassCsr, isa.ClassSystem, isa.ClassFence:
		return fuCSR
	case isa.ClassOp, isa.ClassOp32, isa.ClassOpImm, isa.ClassOpImm32,
		isa.ClassLui, isa.ClassAuipc, isa.ClassNop:
		return fuALU
	}
	return fuALU
}

// newUopBase builds the trace-independent half of a uop: function unit,
// operand counts and the call/return flags.  newUop adds the BPU prediction;
// newLoopUop substitutes the loop buffer's stored prediction instead.
func (c *Core) newUopBase(tr *Op, idx int) *uop {
	in := tr.Inst
	u := &uop{
		op: tr, trIdx: idx, dst: -1, cp: -1, nsrc: c.srcCount(in),
		rd: in.Rd, full: c.full,
	}
	u.fu = c.classify(in)
	// FP ALU/convert/compare ops execute on the single FP pipe (fpIQ, one
	// FpPort grant per cycle, FpLatency); FP loads/stores keep their memory
	// pipe and only their PRF ports are fp.  isa reuses the integer Class for
	// FP instructions, so FpOp is the marker.
	if in.FpOp != isa.FpNone && u.fu != fuLoad && u.fu != fuStore {
		u.fu = fuFP
	}
	u.intSrc, u.fpSrc, u.fpDst = c.prfOperands(in)
	if u.nsrc > 0 {
		u.src[0] = in.Rs1
	}
	if u.nsrc > 1 {
		u.src[1] = in.Rs2
	}
	switch in.Class {
	case isa.ClassJal:
		u.isCall = in.Rd == 1
	case isa.ClassJalr:
		u.isCall = in.Rd == 1
		u.isRet = in.Rd == 0 && (in.Rs1 == 1 || in.Rs1 == 5) && in.Imm == 0
	}
	return u
}

// newUop decodes a trace entry into a timing uop and takes the BPU prediction
// (the decode stage is where the fetch-time prediction is attached).
func (c *Core) newUop(tr *Op, idx int) *uop {
	u := c.newUopBase(tr, idx)
	if c.full {
		// Dynamic fetch has no trace to consult: predict every control-flow
		// instruction from its PC and instruction word.  The fetch stage uses
		// the prediction to choose the next PC.
		if tr.IsCtrl() {
			u.bpuSnap = c.bpu.snapshot()
			u.pred = c.bpu.predict(tr.PC, tr.Inst)
		}
		return u
	}
	if tr.IsCtrl() {
		// A loop-buffer hit bypasses the I-cache and the whole BPU (manual
		// §7.2.3): the buffer supplies the body and its target, so the
		// prediction is exact and no table is read.
		if c.lbServed[idx] {
			u.fromLoop = true
			u.pred.taken = tr.Taken
			u.pred.target = tr.NextPC
			delete(c.lbServed, idx)
			c.stats.LoopCtrlServed++
			if tr.Taken && tr.NextPC < tr.PC {
				c.stats.LoopBackedgeServed++
			}
		} else {
			u.bpuSnap = c.bpu.snapshot()
			u.pred = c.bpu.predict(tr.PC, tr.Inst)
			if c.fjSecond[idx] && c.cfg.FastJumpDir && !u.pred.structPred {
				// The F1 table stores the second jump of a taken-taken pair,
				// so its direction and target are already known; the predictor
				// read above only keeps the training metadata valid.
				u.pred.taken = true
				u.pred.target = tr.NextPC
			}
		}
		if c.PerfectPred {
			u.pred.taken = tr.Taken
			u.pred.target = tr.NextPC
		}
	}
	return u
}

// Run simulates trace to completion and returns the counters.
func (c *Core) Run(trace []Op) (Stats, error) {
	c.trace = trace
	c.fetchPC = 0
	if c.TimelineEnabled {
		c.Timeline = make([]UopTimeline, len(trace))
		for i := range c.Timeline {
			c.Timeline[i] = UopTimeline{Fetch: -1, Issue: -1, Done: -1, Retire: -1}
		}
	}
	if c.FastJumpCover {
		c.fjCover = make([]bool, len(trace))
	}
	if len(trace) == 0 {
		c.done = true
		return c.stats, nil
	}
	c.fetchPC = trace[0].PC
	const maxCycles = int64(400_000_000)
	for !c.done {
		if c.now >= maxCycles {
			return c.stats, fmt.Errorf("core: no retirement after %d cycles (retired %d/%d, rob %d, intIQ %d, memIQ %d, fetch %d, ibuf %d, decQ %d, renQ %d)",
				c.now, c.retired, len(trace), c.robCount, len(c.intIQ), len(c.memIQ),
				c.fetchIdx, len(c.ibuf), len(c.decQ), len(c.renQ))
		}
		c.now++
		c.l1i.tick(c.now)
		c.l1d.tick(c.now)
		c.stallSample()
		c.complete(c.now)
		c.resolveBranches(c.now)
		c.retire(c.now)
		if c.done {
			// Attribute the closing cycle too, so issue+stalled == Cycles.
			c.classifyStalls(0)
			break
		}
		c.drainStores(c.now)
		c.issue(c.now)
		c.dispatch(c.now)
		c.rename(c.now)
		c.decode(c.now)
		c.fetch(c.now)
		if c.windowCycles > 0 && c.now >= c.windowCycles {
			c.syncPredStats()
			c.windowStats = c.stats
			c.windowStats.Cycles = uint64(c.now)
			c.windowStats.Retired = c.retired
			c.windowStats.L1IMiss = c.l1i.misses
			c.windowOK = true
			return c.windowStats, nil
		}
	}
	c.stats.Cycles = uint64(c.now)
	c.stats.Retired = c.retired
	c.stats.L1IMiss = c.l1i.misses
	c.syncPredStats()
	c.stats.L2ReqWait = c.l2.reqWait
	c.stats.L2RetWait = c.l2.retWait
	c.stats.Stall = c.stall
	return c.stats, nil
}

// syncPredStats copies the structural predictor's observation counters into
// Stats (they live in the BPU so a config change cannot perturb them).
func (c *Core) syncPredStats() {
	if c.bpu == nil || c.bpu.sp == nil {
		return
	}
	s := c.bpu.sp
	c.stats.PredCond = s.nCond
	c.stats.PredUbtbHit = s.nUbtbHit
	c.stats.PredBtbHit = s.nBtbHit
	c.stats.PredItHit = s.nItHit
	c.stats.PredTageProv = s.nTageProv
	c.stats.PredTageT0 = s.nTageT0
	c.stats.PredAlloc = s.nAlloc
}

func (c *Core) complete(now int64) {
	capn := c.cfg.RobEntries
	intW, fpW := 0, 0

	// Writeback arbitration, part 1: results deferred in earlier cycles are
	// served first (oldest completion first).  A write port belongs to one
	// array, so a deferred fp result cannot consume an int port.
	if len(c.wrQueue) > 0 {
		kept := c.wrQueue[:0]
		for _, u := range c.wrQueue {
			if u.fpDst {
				if fpW < c.cfg.PrfFpWritePorts {
					fpW++
					c.commitWrite(u, now)
					continue
				}
			} else if intW < c.cfg.PrfIntWritePorts {
				intW++
				c.commitWrite(u, now)
				continue
			}
			kept = append(kept, u)
		}
		c.wrQueue = kept
	}

	for i := 0; i < c.robCount; i++ {
		slot := &c.rob[(c.robHead+i)%capn]
		u := slot.u
		if slot.done || u.wrQueued || !u.issued || u.doneAt <= 0 || u.doneAt > now {
			continue
		}
		u.done = true // execution finished; the PRF write may still be queued
		if u.dst >= 0 {
			// A result occupies a write port before it can wake consumers
			// (pregReady) or retire.  When the array is full the write is
			// queued, counted, and committed in a later cycle: never dropped.
			if u.fpDst && fpW < c.cfg.PrfFpWritePorts {
				fpW++
				c.commitWrite(u, now)
			} else if !u.fpDst && intW < c.cfg.PrfIntWritePorts {
				intW++
				c.commitWrite(u, now)
			} else {
				u.wrQueued = true
				c.wrQueue = append(c.wrQueue, u)
				c.stats.PrfWriteStalls++
			}
		} else {
			c.commitWrite(u, now)
		}
		if u.fu == fuStore && u.sq != nil {
			u.sq.addrValid = true
		}
	}
}

// forwardedLoadLat is the write-bus offset of a fully forwarded load.
// LoadUseLat is the spec's issue-to-issue distance (backend.md §5.1: the
// store-forward mux feeds the same M1 data as an L1D hit, distance 4); the
// PRF turnaround is added back by wakeupLat, so a preset with
// PrfWakeupLat=1 writes the value one cycle earlier to keep the distance.
func (c *Core) forwardedLoadLat() int64 {
	n := int64(c.cfg.LoadUseLat) - int64(c.cfg.PrfWakeupLat)
	if n < 1 {
		n = 1
	}
	return n
}

// wakeupLat is the number of cycles between a functional unit's write bus and
// the first cycle its consumer may be selected.  backend.md §5.1 lists the
// wakeup source per class: ALU/BR/AGU results take the E1->I2 direct path
// (`e1_res` 直通) and wake in the writeback cycle (issue-to-issue distance 1),
// while a load's M1 data (w5), a MUL result (w4) and a CSR read (w3) reach the
// PRF write bus and are read by the next cycle's I2, one cycle later.  That
// extra cycle is what makes the RTL load-use distance 4 instead of 3.
func (c *Core) wakeupLat(u *uop) int64 {
	if c.cfg.PrfWakeupLat <= 0 {
		return 0
	}
	switch u.fu {
	case fuLoad, fuMul, fuDiv, fuCSR:
		return int64(c.cfg.PrfWakeupLat)
	}
	return 0
}

// commitWrite performs the PRF write of u in cycle now and marks its ROB
// entry complete: the value becomes visible to the wakeup path, the slot can
// retire, and a single in-flight divider is released.
func (c *Core) commitWrite(u *uop, now int64) {
	u.wrQueued = false
	if c.full {
		c.ev.Completed++
	}
	// Commit-time operations (CSR/system/FP ALU/AMO) publish their value when
	// they retire, in program order, not when their (possibly speculative)
	// execution slot completes.
	if u.dst >= 0 && !u.archOnly {
		c.pregVal[u.dst] = u.dstVal
		wl := c.wakeupLat(u)
		c.pregReady[u.dst] = now + wl
		if wl > 0 {
			c.stats.PrfWakeupDelays++
		}
	}
	c.rob[u.rob].done = true
	if u.fu == fuDiv && c.divUop == u {
		c.divUop = nil
	}
}

// fitReads reports whether the issue group can read u's source operands with
// the read ports still free this cycle.
func (c *Core) fitReads(u *uop, intUsed, fpUsed int) bool {
	return intUsed+u.intSrc <= c.cfg.PrfIntReadPorts &&
		fpUsed+u.fpSrc <= c.cfg.PrfFpReadPorts
}

func (c *Core) resolveBranches(now int64) {
	capn := c.cfg.RobEntries
	resolved := 0
	for i := 0; i < c.robCount; i++ {
		u := c.rob[(c.robHead+i)%capn].u
		if u.fu != fuBranch || u.resolved || !u.issued || u.doneAt > now {
			continue
		}
		// E1 resolves at most BranchResolve branches per cycle; younger ones
		// wait for the next cycle (0 keeps the legacy unlimited engine).
		if c.cfg.BranchResolve > 0 && resolved >= c.cfg.BranchResolve {
			c.recordResolve(resolved)
			return
		}
		resolved++
		u.resolved = true
		actualTaken := u.op.Taken
		ok := u.pred.taken == actualTaken &&
			(!actualTaken || u.pred.target == u.op.NextPC)
		// Training-fidelity knob: a predictor that fails to learn reports a
		// misprediction on a deterministic fraction of otherwise-correct
		// conditional branches.  Direction-only (the target is unchanged), so
		// it also exercises the redirect path a real training miss would.
		injected := false
		if ok && c.cfg.PredictorPenaltyPermille > 0 &&
			u.op.Inst.Class == isa.ClassBranch &&
			detPermille(uint64(u.trIdx)*3+0x51ED) < c.cfg.PredictorPenaltyPermille {
			ok = false
			injected = true
			c.stats.PredInjected++
		}
		// Train at resolution (E1+1), as the SUQ dequeue does in bpu.md §4,
		// instead of at retire: with a 256-entry ROB, retire-time training
		// feeds the tables hundreds of instructions late.  Loop-buffer hits
		// never touch the BPU, so they are not trained either.  On a redirect
		// the structural predictor is trained *after* the flush restored the
		// checkpoint state, so the branch's actual outcome is the last thing
		// applied to GHR/RAS (a younger wrong-path action must not survive).
		if !ok {
			c.stats.Mispredicts++
			if c.full {
				c.ev.Mispredicts++
			}
			c.recordMispred(u.op.PC)
			if c.inLoopRange(u.op.PC) {
				c.stats.MispredInLoop++
				c.recordLoopMispred(u.op.PC)
			}
			if c.fjSecond[u.trIdx] {
				c.stats.MispredPairSecond++
			}
			if injected || u.pred.taken != actualTaken {
				c.stats.MisDir++
			} else {
				c.stats.MisTarget++
				if u.isRet {
					c.stats.MisRet++
				}
			}
			var walk bool
			if c.full {
				c.noteFlush("branch-mispredict", u.op.PC, u.op.NextPC)
				walk = c.flushFull(u, u.op.NextPC, true)
				if u.fromLoop {
					// A loop-buffer hit never trains the BPU, so a wrong
					// fill-time prediction would repeat forever.  Drop the
					// fill and let the refetch go through the tables once.
					c.disarmFullLoop(false)
				}
			} else {
				walk = c.flushAt(u, now)
			}
			if !u.fromLoop {
				target := uint64(0)
				if actualTaken {
					target = u.op.NextPC
				}
				c.bpu.update(u.op.PC, u.op.Inst, u.pred, actualTaken, target, true)
			}
			// Flush at the end of E1; F1 restarts the very next cycle.  The
			// MispredictPenalty of the architecture emerges from the F1..E1
			// refill depth (measured by the model), it is not an extra bubble.
			// A checkpoint-less branch pays the 2-cycle RAT walk-back.
			extra := int64(0)
			if walk {
				extra = 2
			}
			// Fetch restarts 1 cycle after the E1 redirect (F1 of the next
			// cycle).  PenaltyOverride only exists to measure sensitivity;
			// 0 keeps the emergent value.
			base := int64(1)
			if c.cfg.PenaltyOverride > 0 {
				base = int64(c.cfg.PenaltyOverride)
			}
			c.bubbleUntil = now + base + extra
			c.redirAt, c.redirSeq, c.redirWait = now, u.seq, true
			u.mispred, u.restart = true, base+extra
			c.recordResolve(resolved)
			return
		}
		if !u.fromLoop {
			target := uint64(0)
			if actualTaken {
				target = u.op.NextPC
			}
			c.bpu.update(u.op.PC, u.op.Inst, u.pred, actualTaken, target, false)
		}
		if u.cp >= 0 {
			c.cps[u.cp].valid = false
			u.cp = -1
		}
	}
	c.recordResolve(resolved)
}

func (c *Core) retire(now int64) {
	capn := c.cfg.RobEntries
	start := c.retired
	if c.robCount > 0 && !c.rob[c.robHead].done {
		c.stats.RobHeadBlockCycles++
	}
	for n := 0; n < c.cfg.RetireWidth && c.robCount > 0; n++ {
		slot := &c.rob[c.robHead]
		u := slot.u
		if !slot.done {
			break
		}
		if c.full && c.commitFull(u, now) {
			return // precise trap: uop dropped, younger squashed, fetch redirected
		}
		switch u.op.Inst.Class {
		case isa.ClassLoad:
			c.stats.Loads++
		case isa.ClassStore, isa.ClassAmo, isa.ClassLrSc:
			c.stats.Stores++
		}
		if u.fu == fuBranch {
			switch u.op.Inst.Class {
			case isa.ClassBranch:
				c.stats.Branches++
				if u.op.Taken {
					c.stats.TakenBranches++
				}
			case isa.ClassJal:
				c.stats.Jal++
			case isa.ClassJalr:
				c.stats.Jalr++
			}
		}
		if u.dst >= 0 && u.rd != 0 {
			c.free = append(c.free, u.oldPreg)
		}
		if u.cp >= 0 {
			c.cps[u.cp].valid = false
			u.cp = -1
		}
		switch u.fu {
		case fuLoad:
			c.removeLQ(u.lq)
		case fuStore:
			if u.sq != nil {
				u.sq.committed = true
				c.commitQ = append(c.commitQ, u.sq)
			}
		}
		c.robCount--
		c.robHead = (c.robHead + 1) % capn
		slot.u = nil
		slot.done = false
		c.retired++
		if c.full {
			c.ev.Committed++
			c.arch.Retired = c.retired
			// minstret follows retirement.  A CSR write to minstret keeps its
			// own value (privileged spec: the write takes precedence).
			if !(u.op.Inst.Class == isa.ClassCsr && u.op.Inst.CsrAddr == isa.CsrMinstret) {
				c.arch.CSR[isa.CsrMinstret] = c.retired
			}
		}
		if c.Timeline != nil {
			tl := &c.Timeline[u.trIdx]
			tl.Done = u.doneAt
			tl.Retire = now
			tl.Mispred, tl.Restart = u.mispred, u.restart
		}
		if c.markPos < len(c.markTrace) && u.trIdx == c.markTrace[c.markPos] {
			c.MarkCycle[u.trIdx] = now
			if c.markPos == 0 {
				c.resetAudit(now)
			}
			if c.markPos == len(c.markTrace)-1 {
				c.captureAudit(now)
			}
			c.markPos++
		}
		if c.retired == uint64(len(c.trace)) && c.robCount == 0 {
			c.done = true
			c.sampleRetire(start)
			return
		}
	}
	if c.full && c.halted && c.robCount == 0 {
		c.done = true // the halting store was the last committed instruction
	}
	c.sampleRetire(start)
	_ = now
}

// active reports that the program still has work to do (trace mode: not every
// trace entry retired; full mode: not done/halted).  Counter-only helper.
func (c *Core) active() bool {
	if c.full {
		return !c.done && !c.halted
	}
	return c.retired < uint64(len(c.trace))
}

// sampleRetire buckets the 0..RetireWidth retirements of this cycle.
func (c *Core) sampleRetire(start uint64) {
	n := int(c.retired - start)
	if n > 6 {
		n = 6
	}
	c.stats.RetireHist[n]++
}

// drainStores commits up to StoreCommit stores per cycle to L1D.  The
// implemented spec is one store per cycle (single write port); 2 is only a
// measurement probe and is counted in StoreBypass2.
func (c *Core) drainStores(now int64) {
	for n := 0; n < c.cfg.StoreCommit && len(c.commitQ) > 0; n++ {
		e := c.commitQ[0]
		if !c.writeL1D(e, now) {
			return // no MSHR: retry next cycle, entry stays queued
		}
		c.commitQ = c.commitQ[1:]
		if e.u != nil {
			c.removeSQ(e)
			e.u.sq = nil
		}
		if n > 0 {
			c.stats.StoreBypass2++
		}
	}
}

func (c *Core) writeL1D(e *sqEntry, now int64) bool {
	line := e.addr &^ uint64(c.cfg.L1LineB-1)
	if c.l1d.resident(e.addr) {
		_, _, _, _ = c.l1d.lookup(e.addr, now, 0)
		return true
	}
	lat, l2miss := c.l2.access(line, now)
	_, miss, newMiss, ok := c.l1d.lookup(e.addr, now, lat+2)
	if !ok {
		return false
	}
	if miss {
		c.stats.L1DMiss++
		if newMiss && l2miss {
			c.stats.L2Miss++
		}
	}
	return true
}

// readyAt consults the physical-register ready table, which is updated when
// the producer writes back (the wakeup broadcast).
func (c *Core) readyAt(u *uop, now int64) bool {
	if u.nsrc == 0 {
		return true
	}
	if c.pregReady[u.srcPreg[0]] > now {
		return false
	}
	if u.nsrc > 1 && c.pregReady[u.srcPreg[1]] > now {
		return false
	}
	return true
}

func (c *Core) issue(now int64) {
	clear(c.l1dPorts[:])
	c.loadUseThisCycle, c.mshrReplayThisCycle = false, false
	c.primaryThisCycle, c.hitThisCycle = StallNone, [StallCauseCount]bool{}
	grants := 0
	memIssued := 0
	ports := [cfg.MaxIssuePorts]bool{}
	intReads, fpReads := 0, 0

	// Mem uops first: two AGU lanes, rp3 has priority over MUL/DIV.
	keptMem := c.memIQ[:0]
	for _, u := range c.memIQ {
		if grants < c.cfg.IssuePorts && memIssued < 2 && u.retryAt <= now && c.readyAt(u, now) {
			if !c.fitReads(u, intReads, fpReads) {
				c.stats.PrfReadStalls++
			} else if c.tryIssue(u, now) {
				intReads += u.intSrc
				fpReads += u.fpSrc
				memIssued++
				grants++
				continue
			}
		}
		keptMem = append(keptMem, u)
	}
	c.memIQ = keptMem

	keptFp := c.fpIQ[:0]
	for _, u := range c.fpIQ {
		if grants < c.cfg.IssuePorts && u.retryAt <= now && c.readyAt(u, now) && !ports[c.cfg.FpPort] {
			if !c.fitReads(u, intReads, fpReads) {
				c.stats.PrfReadStalls++
			} else if c.tryIssue(u, now) {
				intReads += u.intSrc
				fpReads += u.fpSrc
				ports[c.cfg.FpPort] = true
				grants++
				continue
			}
		}
		keptFp = append(keptFp, u)
	}
	c.fpIQ = keptFp

	keptInt := c.intIQ[:0]
	for _, u := range c.intIQ {
		port := -1
		if grants < c.cfg.IssuePorts && u.retryAt <= now && c.readyAt(u, now) {
			switch u.fu {
			case fuBranch, fuCSR:
				port = c.cfg.BranchPort
			case fuALU:
				for p := 0; p < c.cfg.AluPorts; p++ {
					if !ports[p] {
						port = p
						break
					}
				}
			case fuMul:
				// The MUL/DIV port is independent of the two memory lanes
				// (manual §2.2.5: one dedicated MUL/DIV pipe).  The old
				// `memIssued < 2` gate blocked a ready MUL/DIV whenever both
				// memory lanes issued, which is not a real structural hazard.
				port = c.cfg.MulPort
			case fuDiv:
				if c.divUop == nil {
					port = c.cfg.MulPort // one divider, not pipelined
				} else {
					c.stats.DivStalls++
				}
			case fuFP:
				port = c.cfg.FpPort
			default:
				port = 0
			}
			if port >= 0 && ports[port] {
				port = -1
			}
			// A 2-source uop needs two read ports in the same cycle; with a
			// 14-port array seven 2-source grants fit, so the wide issue group
			// is bounded by the PRF, not only by the issue-port count.
			if port >= 0 && !c.fitReads(u, intReads, fpReads) {
				c.stats.PrfReadStalls++
			} else if port >= 0 && c.tryIssue(u, now) {
				intReads += u.intSrc
				fpReads += u.fpSrc
				ports[port] = true
				grants++
				continue
			}
		}
		keptInt = append(keptInt, u)
	}
	c.intIQ = keptInt
	if c.pendSquash != nil {
		c.applyFullSquash(now)
	}
	if c.full {
		c.ev.Grants = grants
		if grants == 0 && !c.done {
			c.ev.Stall = c.stallReason()
		}
	}
	c.stats.IssueHist[min(grants, 8)]++
	c.sampleIQ(now)

	if grants == 0 && !c.done && (len(c.intIQ) > 0 || len(c.memIQ) > 0 || len(c.fpIQ) > 0) {
		c.stats.StallCycles++
	}
	if grants == 0 {
		if len(c.intIQ) == 0 && len(c.memIQ) == 0 && c.active() {
			c.stats.IQEmptyCycles++
		} else if c.active() {
			c.stats.NoReadyCycles++
			c.stats.NoReadyIQSum += uint64(len(c.intIQ) + len(c.memIQ))
			if c.robCount > c.stats.NoReadyRobMax {
				c.stats.NoReadyRobMax = c.robCount
			}
			if c.robCount < c.stats.NoReadyRobMin || c.stats.NoReadyRobMin == 0 {
				c.stats.NoReadyRobMin = c.robCount
			}
		}
	}
	c.stats.Issued += uint64(grants)
	for _, u := range c.intIQ {
		if (u.srcLoad[0] && c.pregReady[u.srcPreg[0]] > now) || (u.nsrc > 1 && u.srcLoad[1] && c.pregReady[u.srcPreg[1]] > now) {
			c.stats.LoadUseStalls++
			c.loadUseThisCycle = true
			break
		}
	}
	if !c.loadUseThisCycle {
		for _, q := range [][]*uop{c.memIQ, c.fpIQ} {
			for _, u := range q {
				if (u.srcLoad[0] && c.pregReady[u.srcPreg[0]] > now) ||
					(u.nsrc > 1 && u.srcLoad[1] && c.pregReady[u.srcPreg[1]] > now) {
					c.loadUseThisCycle = true
					break
				}
			}
		}
	}
	c.classifyStalls(grants)
}

// sampleIQ records post-issue queue occupancy and the cycles in which each
// queue holds at least CoreWidth ready uops.  It is a pure observer.
// iqPartition maps a functional unit to its issue partition: 0 ALU, 1 MUL/DIV,
// 2 branch/CSR, 3 memory, 4 FP.
func iqPartition(f fuKind) int {
	switch f {
	case fuMul, fuDiv:
		return 1
	case fuBranch, fuCSR:
		return 2
	case fuLoad, fuStore:
		return 3
	case fuFP:
		return 4
	}
	return 0
}

func (c *Core) sampleIQ(now int64) {
	readyInt, readyMem, readyFp := 0, 0, 0
	var readyPart [5]int // ALU, MUL, BR, MEM, FP
	blocked := 0
	scan := func(q []*uop, mem, fp bool) {
		for _, u := range q {
			rdy := c.readyAt(u, now)
			if rdy {
				if fp {
					readyPart[4]++
				} else if mem {
					readyPart[3]++
				} else {
					readyPart[iqPartition(u.fu)]++
				}
			}
			// PMU load-use: an entry whose producer is an in-flight load that
			// has not written back yet.
			for k := 0; k < u.nsrc; k++ {
				if u.srcLoad[k] && c.pregReady[u.srcPreg[k]] > now {
					blocked++
					break
				}
			}
		}
	}
	scan(c.intIQ, false, false)
	scan(c.memIQ, true, false)
	scan(c.fpIQ, false, true)
	readyInt = readyPart[0] + readyPart[1] + readyPart[2]
	readyMem, readyFp = readyPart[3], readyPart[4]
	c.stats.LoadUseEntries += uint64(blocked)
	// Per-partition iq_empty: the ROB can dispatch (room under both the array
	// depth and the in-flight window) but this partition has nothing ready.
	room := c.robCount < c.cfg.RobEntries
	if c.cfg.RobInflightMax > 0 && c.robCount >= c.cfg.RobInflightMax {
		room = false
	}
	if room {
		anyReady := false
		for i := range readyPart {
			if readyPart[i] > 0 {
				anyReady = true
			} else {
				c.stats.IQEmptyPart[i]++
			}
		}
		// PMU 0x33 semantics: every partition holds nothing ready while the
		// ROB can still dispatch.
		if !anyReady {
			c.stats.IQEmptyAll++
		}
	}
	c.stats.IntIQOccSum += uint64(len(c.intIQ))
	c.stats.MemIQOccSum += uint64(len(c.memIQ))
	c.stats.FpIQOccSum += uint64(len(c.fpIQ))
	if readyInt >= c.cfg.CoreWidth {
		c.stats.IntIQReady++
	}
	if readyMem >= c.cfg.CoreWidth {
		c.stats.MemIQReady++
	}
	if readyFp >= c.cfg.CoreWidth {
		c.stats.FpIQReady++
	}
	c.stats.IQSampleCycles++
}

// tryIssue starts execution of u.  It returns false (without consuming a port)
// when the LSU must retry: no MSHR, or an unresolved older store alias.
// claimL1DLDPort reserves one L1D data read port for this cycle.  It reports
// false when every port is taken, which makes the caller retry the access in a
// later cycle (rtl/lsu/openpif_l1d.sv assigns the ports in lane order).
func (c *Core) claimL1DPort() bool {
	if c.cfg.L1DDataPorts <= 0 {
		return true
	}
	for p := 0; p < c.cfg.L1DDataPorts && p < len(c.l1dPorts); p++ {
		if !c.l1dPorts[p] {
			c.l1dPorts[p] = true
			return true
		}
	}
	return false
}

// claimL1DStorePort reserves the data port a store's ECC re-encode reads the
// old 16 B word through (port 1 in the RTL).  It reports false when that port
// is busy, in which case the store's L1D write is retried.
func (c *Core) claimL1DStorePort() bool {
	if c.cfg.L1DDataPorts <= 0 || !c.cfg.L1DEccRMW {
		return true
	}
	p := 1
	if p >= c.cfg.L1DDataPorts {
		// A single-port L1D has no dedicated re-encode port: the store shares
		// port 0, so it waits for the same port the loads use.
		p = c.cfg.L1DDataPorts - 1
	}
	if p >= len(c.l1dPorts) {
		p = len(c.l1dPorts) - 1
	}
	if c.l1dPorts[p] {
		return false
	}
	c.l1dPorts[p] = true
	c.stats.L1DStoreRMW++
	return true
}

func (c *Core) tryIssue(u *uop, now int64) bool {
	u.issued = true
	u.issue = now
	if c.Timeline != nil {
		c.Timeline[u.trIdx].Issue = now
	}
	if c.full {
		if !c.fullIssue(u, now) {
			return false
		}
		c.noteRefill(u, now)
		return true
	}
	switch u.fu {
	case fuALU:
		u.doneAt = now + int64(c.cfg.AluLatency)
	case fuCSR:
		u.doneAt = now + 1
	case fuBranch:
		u.doneAt = now + 1 // E1 resolve (ALU/Branch = 1 cycle, model_spec §3.2)
	case fuMul:
		u.doneAt = now + int64(c.cfg.MulLatency)
	case fuDiv:
		lat := int64(16)
		if u.op.Inst.Raw&0x7f == 0x3b {
			lat = 8
		}
		u.doneAt = now + lat
		c.divUop = u
	case fuFP:
		u.doneAt = now + int64(c.cfg.FpLatency)
	case fuStore:
		if !c.claimL1DStorePort() {
			u.issued = false
			u.retryAt = now + 1
			c.stats.L1DStoreRMWStalls++
			return false
		}
		u.doneAt = now + 2 // E1 address, E2 tag, M1 data
		if c.cfg.L1DEccRMW {
			u.doneAt++ // the re-encode read costs the write stage
		}
		if u.sq != nil {
			u.sq.addrValid = true
			// MDP: a load that bypassed this store while its address was
			// unknown must now be checked against the resolved address; the
			// conflict replays that load.  Detection happens when the store
			// resolves its address (issue), not at its writeback.
			if c.cfg.MDPEnabled {
				c.mdpConflicts(u, now)
			}
		}
	case fuLoad:
		if c.storeHazard(u) {
			u.issued = false
			u.retryAt = now + 2
			c.stats.Replays++
			return false
		}
		if !c.forwarding(u) && !c.claimL1DPort() {
			u.issued = false
			u.retryAt = now + 1
			c.stats.L1DPortStalls++
			return false
		}
		line := u.op.Addr &^ uint64(c.cfg.L1LineB-1)
		if c.forwarding(u) {
			c.stats.Forwarded++
			u.doneAt = now + c.forwardedLoadLat()
		} else if c.l1d.resident(u.op.Addr) {
			ready, _, _, _ := c.l1d.lookup(u.op.Addr, now+1, 0)
			u.doneAt = ready
		} else {
			lat, l2miss := c.l2.access(line, now)
			ready, miss, newMiss, ok := c.l1d.lookup(u.op.Addr, now+1, lat+1)
			if !ok {
				u.issued = false
				u.retryAt = now + 2
				c.stats.Replays++
				c.mshrReplayThisCycle = true
				return false
			}
			if miss {
				c.stats.L1DMiss++
				if newMiss && l2miss {
					c.stats.L2Miss++
				}
			}
			u.doneAt = ready
		}
	}
	c.noteRefill(u, now)
	return true
}

// noteRefill records the redirect refill depth: the first grant of an
// instruction fetched after the last redirect.  Grants of older uops leave the
// marker armed.  It is an observation of the pipeline depth, not a penalty.
func (c *Core) noteRefill(u *uop, now int64) {
	if c.redirWait && u.seq > c.redirSeq {
		c.stats.RedirectRefillSum += uint64(now - c.redirAt)
		c.stats.RedirectRefillCount++
		c.redirWait = false
	}
}

// storeHazard decides whether a load must wait/replay because of an older
// store.  Three modes:
//
//	MDPEnabled   (speculative memory dependence prediction, memory_model.md
//	             MDP): an older store whose address is still unknown does NOT
//	             block the load; a later address conflict replays it
//	             (mdpConflicts).  Resolved overlapping stores forward.
//	StoreOrderGate (shipped RTL, STORE_ORDER): any older store with an
//	             unresolved address blocks the load.
//	legacy       (golden preset): compare the placeholder address of an
//	             unresolved store, which is what the model always did.
func (c *Core) storeHazard(ld *uop) bool {
	lo, hi := ld.op.Addr, ld.op.Addr+uint64(ld.op.Inst.MemSize)
	for _, e := range c.sq {
		if !e.valid || e.seq >= ld.seq {
			continue
		}
		if !e.addrValid {
			if c.full && e.u != nil {
				// A base register that is already available resolves the
				// store's address early, so the dependency check (and MDP)
				// only has to handle the truly unknown cases.
				if a, ok := c.fullStoreAddr(e.u); ok {
					elo, ehi := a, a+uint64(e.size)
					if ehi <= lo || hi <= elo {
						continue
					}
					return true
				}
			}
			if c.cfg.MDPEnabled {
				c.stats.MDPBypass++
				continue
			}

			if c.cfg.StoreOrderGate || c.full {
				return true
			}
			// legacy: fall through and compare the placeholder address
		}
		elo, ehi := e.addr, e.addr+uint64(e.size)
		if ehi <= lo || hi <= elo {
			continue
		}
		if e.addrValid {
			continue
		}
		return true
	}
	return false
}

// mdpConflicts replays loads that already issued past the store st whose
// address has just resolved and turned out to overlap them.  Called from
// complete() when a store's address becomes valid with MDP enabled.
func (c *Core) mdpConflicts(st *uop, now int64) {
	lo, hi := st.op.Addr, st.op.Addr+uint64(st.op.Inst.MemSize)
	capn := c.cfg.RobEntries
	for i := 0; i < c.robCount; i++ {
		u := c.rob[(c.robHead+i)%capn].u
		if u == nil || u.fu != fuLoad || u.seq <= st.seq || !u.issued || u.done {
			continue
		}
		ulo, uhi := u.op.Addr, u.op.Addr+uint64(u.op.Inst.MemSize)
		if uhi <= lo || hi <= ulo {
			continue
		}
		u.doneAt += 2
		c.stats.MDPConflict++
	}
}

// forwarding reports an older store that fully covers the load, so no L1D
// access is needed.
func (c *Core) forwarding(ld *uop) bool {
	lo, hi := ld.op.Addr, ld.op.Addr+uint64(ld.op.Inst.MemSize)
	for _, e := range c.sq {
		if !e.valid || e.seq >= ld.seq || !e.addrValid {
			continue
		}
		elo, ehi := e.addr, e.addr+uint64(e.size)
		if lo < elo || hi > ehi {
			continue
		}
		return true
	}
	return false
}

// intClass maps an integer uop to its issue-queue partition.
func intClass(f fuKind) int {
	switch f {
	case fuMul, fuDiv:
		return 1
	case fuBranch, fuCSR:
		return 2
	}
	return 0
}

// intIQCap is the configured capacity of u's int-IQ partition (0 = the queue
// is not partitioned).
func (c *Core) intIQCap(f fuKind) int {
	switch intClass(f) {
	case 1:
		return c.cfg.IqMulCap
	case 2:
		return c.cfg.IqBrCap
	}
	return c.cfg.IqAluCap
}

func (c *Core) intIQCount(f fuKind) int {
	class := intClass(f)
	n := 0
	for _, u := range c.intIQ {
		if intClass(u.fu) == class {
			n++
		}
	}
	return n
}

func (c *Core) dispatch(now int64) {
	for len(c.renQ) > 0 {
		u := c.renQ[0]
		if c.robCount >= c.cfg.RobEntries {
			c.stats.DispStallRob++
			return
		}
		if u.fu == fuLoad || u.fu == fuStore {
			if len(c.memIQ) >= c.cfg.IqMem {
				c.stats.DispStallIqMem++
				return
			}
			if u.fu == fuLoad && len(c.lq) >= c.cfg.LqEntries {
				c.stats.DispStallLq++
				return
			}
			if u.fu == fuStore && len(c.sq) >= c.cfg.SqEntries {
				c.stats.DispStallSq++
				return
			}
		} else if u.fu == fuFP {
			if len(c.fpIQ) >= c.cfg.IqFp {
				c.stats.DispStallIqFp++
				return
			}
		} else if len(c.intIQ) >= c.cfg.IqInt {
			c.stats.DispStallIqInt++
			return
		} else if cap := c.intIQCap(u.fu); cap > 0 && c.intIQCount(u.fu) >= cap {
			c.stats.DispStallIqInt++
			switch intClass(u.fu) {
			case 1:
				c.stats.DispStallIqMul++
			case 2:
				c.stats.DispStallIqBr++
			default:
				c.stats.DispStallIqAlu++
			}
			return
		}

		slot := (c.robHead + c.robCount) % c.cfg.RobEntries
		c.rob[slot] = robSlot{u: u}
		u.rob = slot
		c.robCount++

		switch u.fu {
		case fuLoad:
			e := &lqEntry{seq: u.seq, addr: u.op.Addr, size: u.op.Inst.MemSize, valid: true, u: u}
			c.lq = append(c.lq, e)
			u.lq = e
			c.memIQ = append(c.memIQ, u)
		case fuStore:
			e := &sqEntry{seq: u.seq, addr: u.op.Addr, size: u.op.Inst.MemSize, valid: true, u: u}
			c.sq = append(c.sq, e)
			u.sq = e
			c.memIQ = append(c.memIQ, u)
		case fuFP:
			c.fpIQ = append(c.fpIQ, u)
		default:
			c.intIQ = append(c.intIQ, u)
		}
		c.renQ = c.renQ[1:]
	}
}

func (c *Core) rename(now int64) {
	if len(c.renQ) >= c.cfg.CoreWidth {
		return
	}
	if c.cfg.RobInflightMax > 0 && c.robCount >= c.cfg.RobInflightMax {
		c.stats.InflightStall++
		return
	}
	renamed := 0
	for len(c.decQ) > 0 && renamed < c.cfg.CoreWidth {
		u := c.decQ[0]
		// Decode depth: with D1 only, a uop decoded in cycle N is renamed in
		// N+1; with the RTL's D1+D2 it needs two cycles (it sits in the D2
		// register for one full cycle before rename reads it).
		if minAge := int64(1); u.decAt > now-minAge || (c.cfg.DecodeStages >= 2 && u.decAt > now-2) {
			break
		}
		needCP := u.fu == fuBranch && u.op.Inst.Class != isa.ClassJal
		if u.rd != 0 && len(c.free) == 0 {
			c.stats.RenameStalls++
			break
		}
		var cp int = -1
		if needCP {
			// A free checkpoint is the fast recovery path.  With none free the
			// branch still renames; a mispredict then rebuilds the RAT by
			// walking the ROB (slower by walkPenalty cycles).
			cp = c.allocCP()
		}
		c.decQ = c.decQ[1:]

		for k := 0; k < u.nsrc; k++ {
			p := c.rat[u.src[k]]
			u.srcPreg[k] = p
			u.srcReady[k] = c.pregReady[p]
			u.srcLoad[k] = c.pregProd[p] == fuLoad
		}
		if u.rd != 0 {
			u.oldPreg = c.rat[u.rd]
			p := c.free[len(c.free)-1]
			c.free = c.free[:len(c.free)-1]
			u.dst = p
			c.pregReady[p] = never
			c.pregProd[p] = u.fu
			c.rat[u.rd] = p
		}
		u.seq = c.seq
		c.seq++
		u.cp = cp
		if cp >= 0 {
			c.cps[cp].valid = true
			c.cps[cp].seq = u.seq
			c.cps[cp].rat = c.rat
		}
		c.renQ = append(c.renQ, u)
		renamed++
	}
}

func (c *Core) allocCP() int {
	for i := range c.cps {
		if !c.cps[i].valid {
			return i
		}
	}
	return -1
}

// decLatchCap is the depth of the decode latch: one decode group per pipeline
// stage, so a two-stage decode can hold the group being decoded and the group
// waiting in D2.
func (c *Core) decLatchCap() int {
	n := c.cfg.CoreWidth
	if c.cfg.DecodeStages >= 2 {
		n *= 2
	}
	return n
}

func (c *Core) decode(now int64) {
	if c.full {
		// ID: move up to CoreWidth instructions from the fetch buffer into
		// the decode latch.  Fetch runs ahead in fibuf independently.  The
		// latch holds one group per decode stage, so a two-stage decode needs
		// room for two groups or its second stage halves the rate.
		for len(c.fibuf) > 0 && len(c.decQ) < c.decLatchCap() {
			u := c.fibuf[0]
			u.decAt = now
			c.decQ = append(c.decQ, u)
			c.fibuf = c.fibuf[1:]
		}
		return
	}
	if len(c.decQ) >= c.decLatchCap() {
		return
	}
	for len(c.ibuf) > 0 && len(c.decQ) < c.decLatchCap() {
		ti := c.ibuf[0]
		c.ibuf = c.ibuf[1:]
		u := c.newUop(&c.trace[ti], ti)
		u.decAt = now
		c.decQ = append(c.decQ, u)
	}
}

func pendingInstrs(bs []*fetchBlock) int {
	n := 0
	for _, b := range bs {
		n += b.count - b.pos
	}
	return n
}

func (c *Core) fetch(now int64) {
	delivered, loopBytes, reason := c.fetchCycle(now)
	if delivered > 64 {
		delivered = 64
	}
	if loopBytes > delivered {
		loopBytes = delivered
	}
	c.stats.FetchByteHist[delivered]++
	c.stats.FetchByteLoopHist[loopBytes]++
	c.stats.SupplyHist[reason]++
}

// fetchCycle runs one F1..F3 fetch cycle.  It returns the bytes the F3 port
// wrote into the ibuf, the loop-buffer share of those bytes, and the exclusive
// supply outcome used by the width audit.
func (c *Core) fetchCycle(now int64) (delivered, loopBytes int, reason int) {
	reason = SupplyIdle
	// Block-wait wins over the later redirect/backpressure sites: when the
	// oldest block is not ready, that is why this cycle delivered nothing.
	note := func(r int) {
		if delivered == 0 && reason == SupplyIdle {
			reason = r
		}
	}
	// F3: drain the oldest fetched block into the instruction buffer.
	if len(c.blocks) > 0 {
		b := c.blocks[0]
		if b.ready > now {
			c.stats.FetchStallCycles++
			if b.miss {
				c.stats.FetchMissCycles++
				c.stats.StallICache++
			} else {
				c.stats.WayWaitCycles++
			}
			note(SupplyBlockWait)
		} else {
			moved, insts := 0, 0
			for b.pos < b.count && len(c.ibuf) < c.cfg.IbufEntries &&
				(c.cfg.IbufWriteBytes <= 0 || moved < c.cfg.IbufWriteBytes) &&
				(c.cfg.IbufWriteInsts <= 0 || insts < c.cfg.IbufWriteInsts) {
				c.ibuf = append(c.ibuf, b.idx+b.pos)
				if c.Timeline != nil {
					c.Timeline[b.idx+b.pos].Fetch = now
				}
				moved += int(c.trace[b.idx+b.pos].Inst.Len)
				insts++
				b.pos++
				c.stats.InstFetched++
			}
			if moved > 0 {
				c.stats.FetchPushCycles++
			}
			if b.pos < b.count && len(c.ibuf) >= c.cfg.IbufEntries {
				c.stats.FetchStallCycles++
				c.stats.StallIbufFull++
				c.stats.StallIbufWrite++
			}
			// 12+4 split: the bundle limits (12 instructions / 64 B) cut a
			// group that still had instructions left.  Counted once per group;
			// the extra cycle is the group staying in the queue.
			if b.pos < b.count && len(c.ibuf) < c.cfg.IbufEntries && !b.split {
				b.split = true
				c.stats.SplitGroups++
			}
			if b.pos >= b.count {
				c.blocks = c.blocks[1:]
			}
			delivered = moved
			if delivered > 0 {
				reason = SupplyDelivered
				if b.loop {
					loopBytes = delivered
				}
			}
		}
	}

	if now < c.bubbleUntil {
		c.stats.FetchStallCycles++
		c.stats.StallRedirect++
		note(SupplyRedirect)
		return delivered, loopBytes, reason
	}
	occ := len(c.ibuf) + pendingInstrs(c.blocks)
	// Fetch may run ahead by the whole MSHR-I file: cold L1I misses overlap
	// instead of serialising behind the oldest block.
	if occ >= c.cfg.IbufEntries {
		c.stats.StallIbufFull++
		c.stats.StallIbufGate++
		note(SupplyBackpressure)
		return delivered, loopBytes, reason
	}
	if len(c.blocks) >= c.cfg.MshrI {
		c.stats.StallBlockQueue++
		note(SupplyBackpressure)
		return delivered, loopBytes, reason
	}
	// Front-end group depth: the RTL's F2 (tag scan, single tag port) and F3
	// (one 64 B group) hold at most two groups; with a serial tag array the
	// next group's read cannot start until the current scan finishes, so the
	// scan cost is exposed rather than overlapped.
	if c.cfg.FetchInflightGroups > 0 && len(c.blocks) >= c.cfg.FetchInflightGroups {
		c.stats.StallBlockQueue++
		note(SupplyBackpressure)
		return delivered, loopBytes, reason
	}
	if c.fetchIdx >= len(c.trace) {
		return delivered, loopBytes, reason
	}

	// Loop accelerator (manual §7.2.3): a hit supplies the body and its
	// backedge target from the buffer, without an L1I lookup or a redirect.
	if c.loopFetch(now) {
		return delivered, loopBytes, reason
	}

	start := c.fetchPC &^ uint64(c.cfg.FetchBytes-1)
	line := start &^ uint64(c.cfg.L1LineB-1)
	var ready int64
	if c.l1i.resident(start) {
		ready, _, _, _ = c.l1i.lookup(start, now, 0)
	} else {
		lat, l2miss := c.l2.access(line, now)
		var miss, newMiss, ok bool
		ready, miss, newMiss, ok = c.l1i.lookup(start, now, lat+2)
		if !ok {
			c.stats.FetchStallCycles++
			c.stats.StallMshrI++
			note(SupplyBackpressure)
			return delivered, loopBytes, reason
		}
		if miss {
			c.stats.L1IMiss++
			_ = l2miss
			_ = newMiss
		}
		// Next-line prefetch (frontend.md §3): fetch the successor line into
		// the same MSHR file so the following group often hits.
		nxt := start + uint64(c.cfg.L1LineB)
		if c.cfg.L1IPrefetch && (start&0xFC0) == (nxt&0xFC0) {
			lat2, _ := c.l2.access(nxt&^uint64(c.cfg.L1LineB), now)
			if c.l1i.prefetch(nxt, now, lat2+2) {
				c.stats.L1IPrefetch++
			}
		}
	}

	// L1I tag structure: a parallel tag word costs nothing extra; a single
	// tag port pays the serial way scan from the predicted (or way-0) way.
	hitLine := c.l1i.resident(start)
	way := c.l1i.peekWay(start)
	if way < 0 {
		way = c.l1i.victimWay(start)
	}
	scan := c.l1iScanCost(start, way)
	if c.cfg.L1ITagParallel && c.cfg.WayPredEnabled && hitLine {
		// The last-hit-way table trains on every hit, exactly as the serial
		// simulator does inside l1iScanCost.  Training a parallel array from
		// the true way keeps a hybrid (parallel tag + prediction) point
		// self-consistent; a failed prediction then pays the replay above.
		c.wpLast[c.wpSet(start, l1iWays(c.cfg))] = way
	}
	extra := int64(c.cfg.FetchExtraLat) + int64(c.cfg.FetchGroupPenalty) + int64(scan)
	if c.cfg.FetchTagPortShared {
		// One tag read port shared by F1 and F2: the next group's scan waits
		// for the previous one, so scans add up instead of overlapping.
		base := now
		if c.tagBusyUntil > base {
			c.stats.WayBankConflictCycles++
			base = c.tagBusyUntil
		}
		c.tagBusyUntil = base + int64(scan) + 1
		extra += base - now
	}
	ready += extra
	c.stats.FetchGroups++
	b := &fetchBlock{idx: c.fetchIdx, start: start, end: start + uint64(c.cfg.FetchBytes),
		ready: ready, miss: !hitLine}
	idx := c.fetchIdx
	for idx < len(c.trace) && c.trace[idx].PC < b.end {
		b.count++
		b.bytes += int(c.trace[idx].Inst.Len)
		if c.trace[idx].Taken {
			// Fast-jump target predictor (manual §7.2.8): when the target
			// of a taken branch is itself a taken jump, the F1 table gives
			// the second target directly.  Model it by folding the pair into
			// one fetch block, so back-to-back jumps cost one fetch slot
			// instead of two.  The fold does not consult b.end, so it covers
			// pairs inside one 64 B group and pairs that span groups.
			nx := idx + 1
			pair := nx < len(c.trace) && c.trace[nx].PC == c.trace[idx].NextPC && c.trace[nx].Taken
			if pair {
				if !c.cfg.FastJump {
					c.stats.FastJumpSkipped++
				} else {
					c.stats.FastJumps++
					if c.group(c.trace[idx].PC) == c.group(c.trace[nx].PC) {
						c.stats.FastJumpIn++
					} else {
						c.stats.FastJumpCross++
					}
					if c.fjCover != nil {
						c.fjCover[idx] = true
					}
					c.markPairSecond(nx)
					idx = nx
					b.count++
					b.bytes += int(c.trace[idx].Inst.Len)
					c.fetchPC = c.trace[idx].NextPC
					idx++
					c.blocks = append(c.blocks, b)
					c.fetchIdx = idx
					c.armLoop(idx - 1)
					return delivered, loopBytes, reason
				}
			}
			c.fetchPC = c.trace[idx].NextPC
			idx++
			c.blocks = append(c.blocks, b)
			c.fetchIdx = idx
			c.armLoop(idx - 1)
			return delivered, loopBytes, reason
		}
		idx++
	}
	c.fetchPC = b.end
	c.fetchIdx = idx
	c.blocks = append(c.blocks, b)
	return delivered, loopBytes, reason
}

// group returns the aligned fetch group a PC belongs to.
func (c *Core) group(pc uint64) uint64 { return pc - pc%uint64(c.cfg.FetchBytes) }

// detPermille maps a 64-bit key onto [0,1000) deterministically (splitmix
// finaliser).  Every injected cost in this file uses it so runs stay
// reproducible bit-for-bit.
func detPermille(key uint64) int {
	x := key*0x9E3779B97F4A7C15 + 0x2545F4914F6CDD1D
	x ^= x >> 30
	x *= 0xBF58476D1CE4E5B9
	x ^= x >> 27
	x *= 0x94D049BB133111EB
	x ^= x >> 31
	return int(x % 1000)
}

// l1iScanCost returns the extra fetch cycles a 64 B group pays for the L1I tag
// structure and trains the per-set last-hit-way table.
//
//	parallel tag word (L1ITagParallel)      -> 0 (one compare covers all ways)
//	serial scan + WayScanSim                -> probes-1, probes = distance
//	                                           from the predicted way to the
//	                                           true way (手册 §7.2.2: the
//	                                           predicted way comes from the
//	                                           last hit of the same set, jump
//	                                           targets included, because the
//	                                           table is indexed by the fetch PC)
//	serial scan, coarse                     -> fixed expected probes
func (c *Core) l1iScanCost(addr uint64, way int) int {
	if c.cfg.L1ITagParallel {
		// With a parallel tag word a wrong way prediction is detected in the
		// tag cycle; the data read issued for the predicted way is wasted and
		// the line pays one extra data-access cycle.  That is the structural
		// cost (WayPredWrongPenalty > 0 is a diagnostic override only).
		ways := c.cfg.L1Ways
		if c.cfg.L1IAssoc > 0 {
			ways = c.cfg.L1IAssoc
		}
		if c.cfg.WayPredEnabled {
			p := c.wpPred(addr)
			if p >= 0 && p != way {
				c.stats.WayPredReplays++
				c.wpLast[c.wpSet(addr, ways)] = way
				if c.cfg.WayPredWrongPenalty > 0 {
					return c.cfg.WayPredWrongPenalty
				}
				return 1
			}
			c.wpLast[c.wpSet(addr, ways)] = way
		}
		return 0
	}
	ways := c.cfg.L1Ways
	if c.cfg.L1IAssoc > 0 {
		ways = c.cfg.L1IAssoc
	}
	if c.cfg.WayScanSim {
		start := 0
		if c.cfg.WayPredEnabled {
			if p := c.wpPred(addr); p >= 0 {
				start = p
			}
		}
		probes := (way-start+ways)%ways + 1
		c.stats.WayProbes += uint64(probes)
		if probes > 1 {
			c.stats.WayPredWrong++
		}
		c.stats.WayScanCycles += uint64(probes - 1)
		c.wpLast[c.wpSet(addr, ways)] = way
		return probes - 1
	}
	if c.cfg.WayPredEnabled {
		if detPermille(addr>>6) < 1000*19/20 { // 95% prediction accuracy
			return 0
		}
		return ways / 2
	}
	n := c.cfg.WayScanProbesX100/100 - 1
	if n < 0 {
		n = 0
	}
	return n
}

// wpSet is the per-set index of the last-hit-way table.
func (c *Core) wpSet(addr uint64, ways int) int {
	sets := cfg.Sets(c.cfg.L1IKB, ways, c.cfg.L1LineB)
	if sets < 1 {
		sets = 1
	}
	return int((addr / uint64(c.cfg.L1LineB)) % uint64(sets))
}

// wpPred returns the predicted way for addr (-1 when the table is cold).
func (c *Core) wpPred(addr uint64) int {
	ways := c.cfg.L1Ways
	if c.cfg.L1IAssoc > 0 {
		ways = c.cfg.L1IAssoc
	}
	i := c.wpSet(addr, ways)
	if i < 0 || i >= len(c.wpLast) {
		return -1
	}
	return c.wpLast[i]
}

// armLoop arms the loop accelerator when a taken backward branch just closed
// a body that satisfies frontend.md §6: the body starts at the branch target,
// is contiguous in the dynamic trace, holds no other taken branch, no JALR
// and no serialising instruction, and fits the byte/uop bounds.  The next
// dynamic iteration starts at the trace entry after the branch.
func (c *Core) armLoop(branchIdx int) {
	c.lb.valid = false
	if !c.cfg.LoopBufEnabled {
		return // shipped RTL: mhint.LPE resets to 0, the buffer never arms
	}
	if c.cfg.LoopBufBytes <= 0 || c.cfg.LoopBufUops <= 0 {
		return
	}
	if branchIdx < 0 || branchIdx >= len(c.trace) {
		return
	}
	tr := &c.trace[branchIdx]
	if !tr.Taken {
		return
	}
	target := tr.NextPC
	endPC := tr.PC + uint64(tr.Inst.Len)
	if target >= endPC {
		return // not a backward branch
	}
	bytes := int(endPC - target)
	if bytes > c.cfg.LoopBufBytes {
		return
	}
	j := branchIdx
	for c.trace[j].PC > target {
		if j == 0 || c.trace[j-1].PC+uint64(c.trace[j-1].Inst.Len) != c.trace[j].PC {
			return // not a straight-line body in this iteration
		}
		j--
	}
	if c.trace[j].PC != target {
		return
	}
	count := branchIdx - j + 1
	if count > c.cfg.LoopBufUops {
		return
	}
	for k := j; k < branchIdx; k++ {
		in := c.trace[k]
		if in.Taken {
			return // unique backedge
		}
		switch in.Inst.Class {
		case isa.ClassJalr, isa.ClassCsr, isa.ClassSystem, isa.ClassFence:
			return
		}
	}
	if branchIdx+1 >= len(c.trace) || c.trace[branchIdx+1].PC != target {
		return
	}
	// Fill-rule fidelity: the RTL fill window needs the whole body to appear
	// as one continuous D1 lane stream with a single closing backedge; a
	// deterministic fraction of otherwise-eligible bodies is dropped by the
	// anchor/continuity checks (LoopBufCoveragePermille models that loss).
	if c.cfg.LoopBufCoveragePermille < 1000 &&
		detPermille(target*7+0x1000) >= c.cfg.LoopBufCoveragePermille {
		return
	}
	c.lb = loopBuf{
		valid: true, startPC: target,
		baseIdx: branchIdx + 1, count: count,
	}
	c.stats.LoopFills++
	c.lbRanges = addRange(c.lbRanges, pcRange{lo: target, hi: endPC})
	c.lbBacks = appendPC(c.lbBacks, tr.PC)
}

// appendPC adds pc unless it is already recorded.
func appendPC(ps []uint64, pc uint64) []uint64 {
	for _, x := range ps {
		if x == pc {
			return ps
		}
	}
	return append(ps, pc)
}

// markPairSecond records that idx is delivered as the second jump of a
// fast-jump pair in this dynamic trace.
func (c *Core) markPairSecond(idx int) {
	if c.fjSecond == nil {
		c.fjSecond = make(map[int]bool, 64)
	}
	c.fjSecond[idx] = true
}

// LoopBackedgeArmed reports whether pc is the backedge of a body the loop
// accelerator armed at least once.
func (c *Core) LoopBackedgeArmed(pc uint64) bool {
	for _, x := range c.lbBacks {
		if x == pc {
			return true
		}
	}
	return false
}

// addRange records r, or bumps the fill count of an identical span.
func addRange(rs []pcRange, r pcRange) []pcRange {
	for i := range rs {
		if rs[i].lo == r.lo && rs[i].hi == r.hi {
			rs[i].fills++
			return rs
		}
	}
	r.fills = 1
	return append(rs, r)
}

// LoopBodyOf returns the armed body containing pc, if any.
func (c *Core) LoopBodyOf(pc uint64) (LoopBody, bool) {
	for _, r := range c.lbRanges {
		if pc >= r.lo && pc < r.hi {
			return LoopBody{Lo: r.lo, Hi: r.hi, Fills: r.fills}, true
		}
	}
	return LoopBody{}, false
}

// inLoopRange reports whether pc lies inside any body the loop accelerator
// armed at least once during the run.
func (c *Core) inLoopRange(pc uint64) bool {
	for _, r := range c.lbRanges {
		if pc >= r.lo && pc < r.hi {
			return true
		}
	}
	return false
}

// loopFetch serves up to CoreWidth instructions per cycle from the loop
// buffer.  It returns true when the loop accelerator owns this fetch cycle
// (including a buffer-full stall), false when normal fetch must run.
func (c *Core) loopFetch(now int64) bool {
	lb := &c.lb
	if !lb.valid || lb.pos >= lb.count || c.fetchIdx != lb.baseIdx+lb.pos {
		return false
	}
	next := lb.baseIdx + lb.pos
	if next >= len(c.trace) {
		lb.valid = false
		return false
	}
	if c.fetchPC != c.trace[next].PC {
		lb.valid = false
		return false
	}
	room := c.cfg.IbufEntries - (len(c.ibuf) + pendingInstrs(c.blocks))
	if room <= 0 {
		c.stats.FetchStallCycles++
		c.stats.IbufStallCycles++
		c.stats.StallIbufFull++
		c.stats.StallIbufLoop++
		return true
	}
	n := c.cfg.LoopBufRead
	if n <= 0 {
		n = c.cfg.CoreWidth
	}
	if left := lb.count - lb.pos; n > left {
		n = left
	}
	if n > room {
		n = room
	}
	bidx := lb.baseIdx + lb.pos
	for k := range n {
		idx := bidx + k
		if idx >= len(c.trace) {
			lb.valid = false
			return false
		}
		if k > 0 && c.trace[idx-1].PC+uint64(c.trace[idx-1].Inst.Len) != c.trace[idx].PC {
			lb.valid = false // the dynamic body diverged from the buffered one
			return false
		}
		if lb.pos+k < lb.count-1 && c.trace[idx].Taken {
			lb.valid = false
			return false
		}
	}
	b := &fetchBlock{idx: bidx, count: n, start: c.trace[bidx].PC, end: c.trace[bidx].PC, ready: now + int64(c.cfg.FetchExtraLat) + int64(c.cfg.FetchGroupPenalty), loop: true}
	for k := range n {
		c.lbServed[bidx+k] = true
	}
	c.blocks = append(c.blocks, b)
	c.stats.LoopHits++
	c.stats.LoopServed += uint64(n)

	lb.pos += n
	if lb.pos == lb.count {
		last := &c.trace[lb.baseIdx+lb.count-1]
		lb.baseIdx += lb.count
		lb.pos = 0
		if last.Taken {
			// The loop buffer hands off at the backedge, but the F1 fast-jump
			// table also folds the pair when the backedge target is itself
			// taken (manual §7.2.8).  Serving the pair without this check
			// would cost one extra fetch slot on the iteration that leaves
			// the buffered body into a taken branch.
			nx := lb.baseIdx
			if c.cfg.FastJump && nx < len(c.trace) && c.trace[nx].Taken &&
				c.trace[nx].PC == lb.startPC {
				c.stats.FastJumps++
				if c.group(last.PC) == c.group(c.trace[nx].PC) {
					c.stats.FastJumpIn++
				} else {
					c.stats.FastJumpCross++
				}
				if c.fjCover != nil {
					c.fjCover[nx-1] = true
				}
				c.markPairSecond(nx)
				b.count++
				b.bytes += int(c.trace[nx].Inst.Len)
				c.fetchPC = c.trace[nx].NextPC
				c.fetchIdx = nx + 1
				lb.valid = false
				c.armLoop(nx)
				return true
			}
			c.fetchPC = lb.startPC
		} else {
			// Final iteration: the backedge was not taken, so the body is
			// buffered but the loop is over.
			lb.valid = false
			c.fetchPC = last.NextPC
		}
	} else {
		c.fetchPC = c.trace[lb.baseIdx+lb.pos].PC
	}
	c.fetchIdx = lb.baseIdx + lb.pos
	return true
}

// recordResolve buckets the branches resolved in this cycle.
func (c *Core) recordResolve(n int) {
	if n > 2 {
		n = 2
	}
	if c.full {
		c.ev.Resolved = n
	}
	c.stats.ResolveHist[n]++
	c.stats.BranchesResolved += uint64(n)
}

// recordMispred appends one static-PC mispredict bucket.
func (c *Core) recordMispred(pc uint64) {
	for i := range c.stats.MisHist {
		if c.stats.MisHist[i].PC == pc {
			c.stats.MisHist[i].Count++
			return
		}
	}
	c.stats.MisHist = append(c.stats.MisHist, MisPredEntry{PC: pc, Count: 1})
}

// recordLoopMispred appends one PC to the loop-resident mispredict histogram.
func (c *Core) recordLoopMispred(pc uint64) {
	for i := range c.stats.LoopMisHist {
		if c.stats.LoopMisHist[i].PC == pc {
			c.stats.LoopMisHist[i].Count++
			return
		}
	}
	c.stats.LoopMisHist = append(c.stats.LoopMisHist, MisPredEntry{PC: pc, Count: 1})
}

// resetAudit restarts the width-scalability counters at the opening timing
// mark, so the audit covers exactly the mcycle window.
func (c *Core) resetAudit(now int64) {
	a := &c.stats
	a.IssueHist = [9]uint64{}
	a.RetireHist = [7]uint64{}
	a.FetchByteHist = [65]uint64{}
	a.FetchByteLoopHist = [65]uint64{}
	a.SupplyHist = [5]uint64{}
	a.StallIbufGate, a.StallIbufWrite, a.StallIbufLoop = 0, 0, 0
	a.ResolveHist = [3]uint64{}
	a.RobHeadBlockCycles = 0
	a.IntIQOccSum, a.FpIQOccSum, a.MemIQOccSum = 0, 0, 0
	a.IntIQReady, a.FpIQReady, a.MemIQReady = 0, 0, 0
	a.IQSampleCycles = 0
	a.DispStallRob, a.DispStallIqInt, a.DispStallIqAlu = 0, 0, 0
	a.DispStallIqMul, a.DispStallIqBr, a.DispStallIqFp = 0, 0, 0
	a.DispStallIqMem, a.DispStallLq, a.DispStallSq = 0, 0, 0
	a.StallRedirect, a.StallICache, a.StallIbufFull = 0, 0, 0
	a.StallMshrI, a.StallBlockQueue = 0, 0
	a.BranchesResolved = 0
	a.StoreBypass2 = 0
	a.MisHist = nil
	a.LoopMisHist = nil
	c.winBase = auditBase{
		issued: a.Issued, instFetched: a.InstFetched, fetchPush: a.FetchPushCycles,
		fetchStall: a.FetchStallCycles, fetchMiss: a.FetchMissCycles,
		ibufStall: a.IbufStallCycles, loadUse: a.LoadUseStalls,
		loopHits: a.LoopHits, loopFills: a.LoopFills, loopServed: a.LoopServed,
		divStalls: a.DivStalls, storeByp2: a.StoreBypass2,
		mispredicts: a.Mispredicts,
		loopCtrl:    a.LoopCtrlServed, loopBack: a.LoopBackedgeServed,
		mispredInLoop: a.MispredInLoop,
		prfRead:       a.PrfReadStalls, prfWrite: a.PrfWriteStalls,
		prfWake: a.PrfWakeupDelays,
		stall:   c.stall,
	}
	c.winStart = now
}

// captureAudit freezes the counters accumulated between the two timing marks.
func (c *Core) captureAudit(now int64) {
	w := c.stats
	w.Stall = c.stall
	w.Cycles = uint64(now - c.winStart)
	b := c.winBase
	w.Issued -= b.issued
	w.InstFetched -= b.instFetched
	w.FetchPushCycles -= b.fetchPush
	w.FetchStallCycles -= b.fetchStall
	w.FetchMissCycles -= b.fetchMiss
	w.IbufStallCycles -= b.ibufStall
	w.LoadUseStalls -= b.loadUse
	w.LoopHits -= b.loopHits
	w.LoopFills -= b.loopFills
	w.LoopServed -= b.loopServed
	w.DivStalls -= b.divStalls
	w.StoreBypass2 -= b.storeByp2
	w.Mispredicts -= b.mispredicts
	w.LoopCtrlServed -= b.loopCtrl
	w.LoopBackedgeServed -= b.loopBack
	w.MispredInLoop -= b.mispredInLoop
	w.PrfReadStalls -= b.prfRead
	w.PrfWriteStalls -= b.prfWrite
	w.PrfWakeupDelays -= b.prfWake
	for i := range w.Stall.Primary {
		w.Stall.Primary[i] -= b.stall.Primary[i]
		w.Stall.Overlap[i] -= b.stall.Overlap[i]
	}
	w.Stall.IssueCycles -= b.stall.IssueCycles
	w.Stall.StalledCycles -= b.stall.StalledCycles
	c.winAudit = w
	c.winAuditOK = true
}

// AuditWindow returns the width-scalability counters of the timing window.
func (c *Core) AuditWindow() (Stats, bool) { return c.winAudit, c.winAuditOK }

// FastJumpMisses reports the eligible back-to-back taken pairs of trace, the
// pairs the fetch never folded even though it scanned their first branch
// (missed), and the pairs whose first branch arrived as the second element of
// an already-folded pair (chained).  Coverage is exact only when
// FastJumpCover was set before Run.  Speculative refetch after a redirect can
// fold the same pair several times, so Stats.FastJumps is an event count, not
// a pair count.
func (c *Core) FastJumpMisses(trace []Op) (eligible, missed, chained int) {
	if c.fjCover == nil {
		return 0, 0, 0
	}
	for i := 0; i+1 < len(trace); i++ {
		if !trace[i].Taken || !trace[i+1].Taken || trace[i+1].PC != trace[i].NextPC {
			continue
		}
		eligible++
		if c.fjCover[i] {
			continue
		}
		if i > 0 && c.fjCover[i-1] && trace[i-1].Taken && trace[i].PC == trace[i-1].NextPC {
			// The fold that started at i-1 already delivered this branch and
			// its target in one fetch slot, so it is not a fetch start.
			chained++
			continue
		}
		missed++
	}
	return eligible, missed, chained
}

// FastJumpMissedFirst lists the trace indices of eligible pairs the fetch
// never folded (excluding chained second elements), for hotspot diagnosis.
// It returns nil unless FastJumpCover was set before Run.
func (c *Core) FastJumpMissedFirst(trace []Op) []int {
	if c.fjCover == nil {
		return nil
	}
	var out []int
	for i := 0; i+1 < len(trace); i++ {
		if !trace[i].Taken || !trace[i+1].Taken || trace[i+1].PC != trace[i].NextPC {
			continue
		}
		if c.fjCover[i] {
			continue
		}
		if i > 0 && c.fjCover[i-1] && trace[i-1].Taken && trace[i].PC == trace[i-1].NextPC {
			continue
		}
		out = append(out, i)
	}
	return out
}

// flushAt squashes every uop younger than b, repairs the rename map and
// restarts trace fetch after b.
func (c *Core) flushAt(b *uop, now int64) (walkback bool) {
	walk := c.squashYounger(b)
	c.fetchIdx = b.trIdx + 1
	if b.trIdx < len(c.trace) {
		c.fetchPC = c.trace[b.trIdx].NextPC
	}
	c.repairBPU(b)
	return walk
}

// flushFull is the dynamic-fetch counterpart: after squashing younger uops it
// refetches at target.  repair is false when the redirect is not a branch
// (a halt or a memory-order replay has no predictor state to restore).
func (c *Core) flushFull(b *uop, target uint64, repair bool) (walkback bool) {
	walk := c.squashYounger(b)
	c.fetchPC = target
	c.fgs = nil
	c.fibuf = nil
	// The fetch-order record describes the path that was just abandoned.
	c.fpath = c.fpath[:0]
	// A redirect that leaves the buffered body is a real exit: disarm at
	// once and retire the generation so the discarded fill is never served.
	if c.flb.valid && (target < c.flb.start || target >= c.flb.end) {
		c.disarmFullLoop(true)
	}
	// A wrong-path fetch fault stops the front end until the redirect; the
	// redirect itself restarts it.  (The architectural halt does not use
	// flushFull, so its haltFetch stays set.)
	c.haltFetch = false
	if repair && !b.fromLoop {
		// A loop-buffer uop carries no BPU checkpoint (openpif_loopbuf stores
		// only {pc,inst,len,next_pc,is_branch}) and a hit neither reads nor
		// advances the predictor, so there is no speculative state to roll
		// back: restoring an empty snapshot here would wipe the GHR/RAS.
		c.repairBPU(b)
	}
	return walk
}

// repairBPU restores the speculative predictor state captured by b and then
// applies b's own control-flow effect (call/return stack and direction
// history) on top, so a younger wrong-path action cannot survive.
func (c *Core) repairBPU(b *uop) {
	c.bpu.restore(b.bpuSnap)
	if b.isCall {
		c.bpu.rasPush(b.op.PC + uint64(b.op.Inst.Len))
	}
	if b.isRet {
		if n := len(c.bpu.ras); n > 0 {
			c.bpu.ras = c.bpu.ras[:n-1]
		}
	}
	c.bpu.hist.push(b.op.Taken)
}

// squashYounger squashes every uop younger than b and repairs the rename map.
// A free checkpoint restores the RAT in one cycle; without one the map is
// rebuilt by walking the renamed uops backwards (the entry stored in every
// uop is exactly what is needed for that walk).  b itself stays in the ROB.
func (c *Core) squashYounger(b *uop) (walkback bool) {
	capn := c.cfg.RobEntries
	k := (b.rob - c.robHead + capn) % capn

	if b.cp >= 0 && c.cps[b.cp].valid {
		c.rat = c.cps[b.cp].rat
		c.cps[b.cp].valid = false
	} else {
		walkback = true
		for i := len(c.renQ) - 1; i >= 0; i-- {
			u := c.renQ[i]
			if u.rd != 0 && u.dst >= 0 {
				c.rat[u.rd] = u.oldPreg
			}
		}
		for i := c.robCount - 1; i > k; i-- {
			u := c.rob[(c.robHead+i)%capn].u
			if u.rd != 0 && u.dst >= 0 {
				c.rat[u.rd] = u.oldPreg
			}
		}
	}
	b.cp = -1

	for i := k + 1; i < c.robCount; i++ {
		c.reclaim(c.rob[(c.robHead+i)%capn].u)
	}
	if c.full && c.robCount > k+1 {
		c.stats.RedirectKills += uint64(c.robCount - (k + 1))
	}
	c.robCount = k + 1

	// Deferred PRF writes of flushed uops must not commit after the redirect
	// (their physical registers are returned to the freelist below).
	if len(c.wrQueue) > 0 {
		kept := c.wrQueue[:0]
		for _, u := range c.wrQueue {
			if u.seq <= b.seq {
				kept = append(kept, u)
			} else {
				u.wrQueued = false
			}
		}
		c.wrQueue = kept
	}

	c.intIQ = filterIQ(c.intIQ, b.seq)
	c.fpIQ = filterIQ(c.fpIQ, b.seq)
	c.memIQ = filterIQ(c.memIQ, b.seq)

	for _, u := range c.decQ {
		if u.dst >= 0 {
			c.free = append(c.free, u.dst)
		}
	}

	for _, u := range c.renQ {
		if u.dst >= 0 {
			c.free = append(c.free, u.dst)
		}
	}
	c.decQ = c.decQ[:0]
	c.renQ = c.renQ[:0]
	c.ibuf = c.ibuf[:0]
	c.blocks = c.blocks[:0]
	if c.full {
		// Kill every in-flight fetch group and the fetch buffer: all of them
		// are younger than the redirect (they only carry unrenamed uops, so
		// no free-list bookkeeping is needed).
		c.stats.RedirectKills += uint64(c.pendingFullInsts() + len(c.fibuf) +
			len(c.decQ) + len(c.renQ))
		c.fgs = nil
		c.fibuf = nil
	}

	// The redirect leaves the buffered loop body: frontend.md §6 invalidates
	// the loop accelerator.  Serving entries still queued behind the flush
	// are also discarded (a later normal fetch must consult the BPU again).
	c.lb.valid = false
	clear(c.lbServed)
	if c.divUop != nil && c.divUop.seq > b.seq {
		c.divUop = nil
	}

	for i := range c.cps {
		if c.cps[i].valid && c.cps[i].seq > b.seq {
			c.cps[i].valid = false
		}
	}

	lq := c.lq[:0]
	for _, e := range c.lq {
		if e.seq <= b.seq {
			lq = append(lq, e)
		}
	}
	c.lq = lq
	sq := c.sq[:0]
	for _, e := range c.sq {
		if e.seq <= b.seq {
			sq = append(sq, e)
		}
	}
	c.sq = sq
	return walkback
}

func (c *Core) reclaim(u *uop) {
	if u == nil {
		return
	}
	if u.dst >= 0 {
		c.free = append(c.free, u.dst)
	}
	u.issued = false
}

func filterIQ(q []*uop, seq uint64) []*uop {
	out := q[:0]
	for _, u := range q {
		if u.seq <= seq {
			out = append(out, u)
		}
	}
	return out
}

func (c *Core) removeLQ(e *lqEntry) {
	if e == nil {
		return
	}
	for i, x := range c.lq {
		if x == e {
			c.lq = append(c.lq[:i], c.lq[i+1:]...)
			return
		}
	}
}

func (c *Core) removeSQ(e *sqEntry) {
	if e == nil {
		return
	}
	e.valid = false
	for i, x := range c.sq {
		if x == e {
			c.sq = append(c.sq[:i], c.sq[i+1:]...)
			return
		}
	}
}
