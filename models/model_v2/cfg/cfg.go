// Package cfg holds the OPENPIF microarchitectural configuration.  Field names
// mirror rtl/common/openpif_params_pkg.sv (see architecture.md §4 and
// microarch/interface.md §2) so a knob can be traced from RTL to model.
package cfg

import (
	"fmt"
	"os"
	"strconv"
)

// Predictor selects the branch-direction / target prediction structure.
type Predictor uint8

// MaxIssuePorts is the largest non-memory issue-port index the layout can
// address.  The two AGU lanes are counted by IssuePorts but do not occupy an
// entry in this array; MulPort and FpPort must stay below it.  The shipped
// point uses 8 (3 ALU + 1 ALU/BR + MUL/DIV + FPU + 2 AGU); the size is larger
// so wider exploration points (10 int ports + 2 AGU = IssuePorts 12) can be
// expressed and still validated.
const MaxIssuePorts = 10

const (
	// PredictorTageSCL is the OPENPIF default: TAGE folded-history direction
	// prediction (tagged history tables plus a T0 base table), uBTB+BTB
	// targets, ITTAGE indirect targets and a 32-entry RAS.  The TAGE-SC-L
	// statistical corrector and loop predictor are not part of the model's
	// predictor: both were measured on the S-ELF CoreMark trace and removed no
	// mispredictions (microarch/bpu.md §5).
	PredictorTageSCL Predictor = iota
	// PredictorBimode is the OpenPif-class calibration predictor: a 64 Kb
	// bi-mode direction predictor, a 1K-entry 2-way BTB and a 12-entry RAS,
	// with no TAGE/ITTAGE.
	PredictorBimode
)

func (p Predictor) String() string {
	switch p {
	case PredictorTageSCL:
		return "tage-sc-l"
	case PredictorBimode:
		return "bimode"
	}
	return "predictor?"
}

// PredPath selects how much of the BPU is in the prediction path.
type PredPath uint8

const (
	// PredIdeal is the golden regression predictor: the idealized TAGE ladder
	// of tage.go read unconditionally at decode.  It is a reference point, not
	// a microarchitecture claim.
	PredIdeal PredPath = iota
	// PredStructF1 is the shipped RTL: F1 predicts from uBTB + fast-jump only;
	// TAGE/BTB/ITTAGE/RAS are trained but their F3 result is not consumed.
	PredStructF1
	// PredStructF3 is the same structures with the F3 override plumbed.
	PredStructF3
)

func (p PredPath) String() string {
	switch p {
	case PredIdeal:
		return "ideal"
	case PredStructF1:
		return "struct-f1"
	case PredStructF3:
		return "struct-f3"
	}
	return "predpath?"
}

// PredMeta selects the training-metadata fidelity of the structural predictor.
type PredMeta uint8

const (
	// PredMetaFull carries provider/alt/ctr/u/fold/ITTAGE-table/BTB-way from
	// the prediction to the program-order training stream (RTL I-25).
	PredMetaFull PredMeta = iota
	// PredMetaZero is a wired-but-zero channel: tagged tables are formatted
	// from fold 0 and the BTB always trains way 0.
	PredMetaZero
	// PredMetaStale is no channel at all: only T0/uBTB/BTB/ITTAGE/RAS train.
	PredMetaStale
)

func (m PredMeta) String() string {
	switch m {
	case PredMetaFull:
		return "full"
	case PredMetaZero:
		return "zero"
	case PredMetaStale:
		return "stale"
	}
	return "predmeta?"
}

// Config is the full microarchitectural parameter set of one core instance.
// Widths and capacities are in the units named by the field (entries, KiB,
// bytes, uops, cycles).
type Config struct {
	Name string

	// Pipeline widths.
	CoreWidth   int // decode/rename/dispatch per cycle
	RetireWidth int // W1 retire per cycle
	IssuePorts  int // I1 grants per cycle (integer ports + AGU lanes)

	// Issue-port layout.  ALU uops take the first free port in [0,AluPorts);
	// a branch/CSR uop takes BranchPort, MUL/DIV MulPort, FP FpPort.  When
	// AluPorts > BranchPort the ALU may also use the shared branch port.
	AluPorts   int
	BranchPort int
	MulPort    int
	FpPort     int

	// Branch resolution slots per cycle in E1 (0 = unlimited, the legacy
	// single-branch-per-cycle engine).
	BranchResolve int

	// Store commits per cycle.  The L1D has one write port, so 1 is the
	// implemented spec; 2 exists only as a measurement probe.
	StoreCommit int

	// Backend capacities.
	RobEntries int
	PrfInt     int
	PrfFp      int

	// PRF port geometry (rtl/exec/pkg/openpif_exec_pkg.sv, which matches
	// rtl/mem/sram_inventory.json): the int array has 7 dual-source read
	// groups = 14 64-bit read ports and 8 write ports; the fp array is 2R2W.
	// A read port serves one source operand per cycle, so seven 2-source
	// grants (or any 14 single-source grants) can read per cycle.  A write
	// port commits one result per cycle; excess completions queue in
	// writeback order and are counted as port stalls (never dropped).
	PrfIntReadPorts  int
	PrfIntWritePorts int
	PrfFpReadPorts   int
	PrfFpWritePorts  int

	IqInt     int
	IqAluCap  int // per-class int-IQ partitions (0 = not partitioned)
	IqMulCap  int
	IqBrCap   int
	IqFp      int
	IqMem     int
	LqEntries int
	SqEntries int

	// Caches and MSHRs.
	MshrD     int
	MshrI     int
	L1IKB     int
	L1DKB     int
	L1Ways    int
	L1LineB   int
	L2KB      int
	L2Ways    int
	L2Latency int // L1 miss -> refill, cycles

	// Frontend.
	FetchBytes        int
	IbufEntries       int
	IbufUops          int
	IbufWriteBytes    int // bytes the F3->ibuf port writes per cycle (0 = unlimited)
	IbufWriteInsts    int // instructions the F3->ibuf port writes per cycle (0 = unlimited)
	FetchExtraLat     int // extra front-end stage latency on a fetched block (F4)
	FetchGroupPenalty int // A/B penalty per 64 B fetch group (coarse way-scan cost)
	RATCheckpoints    int

	// ---- L1I tag-access structure (frontend.md §3, architecture.md §4) -----
	// The shipped RTL reads one way per cycle (single tag port) and scans ways
	// sequentially from a predicted way; the ideal model charged a flat hit
	// latency instead.  These knobs make the structure explicit so candidate
	// microarchitectures can be compared:
	//   L1IAssoc           L1I ways (0 = L1Ways)
	//   L1ITagParallel     one 8-tag-wide compare per access (parallel
	//                      tag-word style): cost 1 cycle, no scan
	//   WayPredEnabled     per-set last-hit-way prediction (手册 §7.2.2
	//                      "sequential = last hit way, jump = branch-target way")
	//   WayScanSim         exact scan cost: probes = distance from the start
	//                      way to the true way; trains a 128-entry last-hit
	//                      table on every hit (models the RTL predictor and
	//                      its per-set aliasing)
	//   WayScanProbesX100  coarse scan cost in probes x100 (613 = 6.13) when
	//                      WayScanSim is off
	L1IAssoc          int
	L1ITagParallel    bool
	WayPredEnabled    bool
	WayScanSim        bool
	WayScanProbesX100 int
	// WayPredWrongPenalty is the extra replay charged when the predicted way
	// is wrong and the tag array is parallel (the prediction gates the data
	// read, so a wrong way costs a second data access).
	WayPredWrongPenalty int

	// FetchInflightGroups caps how many 64 B fetch groups the front end may
	// hold at once (0 = the model's original unbounded queue).  The RTL holds
	// one group in F2 (tag scan, single tag port), one in F3 (data/align) and
	// one write bundle in F4, so 2 is the shipped depth; the serial tag port
	// means the next group cannot even start its read while a scan runs.
	FetchInflightGroups int
	// FetchTagPortShared serialises L1I tag scans on the single tag port:
	// the next group's read waits until the previous scan finished, so the
	// scan cost is throughput-limiting (the RTL's F1/F2 share one read port).
	FetchTagPortShared bool
	// L1IFillRoundRobin uses the RTL's rotating fill way instead of LRU.
	L1IFillRoundRobin bool
	// L1IPrefetch enables the next-line L1I prefetcher: a group fetch that
	// misses line L also allocates an MSHR for L+64 (same 4 KB page).
	L1IPrefetch bool

	// ---- Loop accelerator -------------------------------------------------
	// LoopBufEnabled=false models the shipped RTL default (mhint.LPE=0): the
	// buffer never arms.  LoopBufCoveragePermille additionally drops a
	// deterministic fraction of otherwise-eligible bodies (fill-rule fidelity).
	LoopBufEnabled          bool
	LoopBufCoveragePermille int

	// LoopBufFull enables the loop accelerator in dynamic (full) mode.  It is
	// a separate bit because the trace oracle is pinned to LoopBufEnabled for
	// the full-vs-trace differential, and because full mode needs an explicit
	// opt-in: the shipped RTL resets mhint.LPE to 0, and a hit makes the
	// closing backedge resolve inside the buffer, so each loop exit becomes a
	// redirect the trace path's perfect-exit model does not charge.  Enable
	// with QY_LOOPBUF_FULL=1 for A/B measurement.
	LoopBufFull bool

	// ---- Memory ordering --------------------------------------------------
	// MDPEnabled=true: a load may bypass older stores with unresolved
	// addresses; a later address conflict replays the load (speculative MDP).
	// MDPEnabled=false reproduces the conservative store-order gate; with
	// StoreOrderGate it also blocks on stores whose address is still unknown
	// (the shipped RTL's STORE_ORDER behaviour).
	MDPEnabled     bool
	StoreOrderGate bool

	// ---- Predictor training fidelity -------------------------------------
	// PredictorPenaltyPermille injects an extra mispredict on that fraction of
	// otherwise-correct conditional branches (deterministic hash of the trace
	// index).  It is a *diagnostic* knob for sensitivity plots only; reported
	// scores must leave it at 0 and use PredPath/PredMeta instead.
	PredictorPenaltyPermille int

	// Prediction path and training-metadata fidelity.  PredIdeal keeps the
	// golden regression predictor; the structural paths model rtl/bpu.
	PredPath PredPath
	PredMeta PredMeta
	// PredHistFix: 0 (RTL) gives the redirect checkpoint restore priority over
	// the same-cycle history update, so a mispredicting conditional branch
	// never enters the GHR and every following context is shifted by one bit.
	// 1 pushes the actual outcome after the restore (the bug fix).
	PredHistFix bool
	// PredTagePC gives every instruction its own TAGE/T0 entry (the shipped
	// RTL indexes by 16 B block, so RVC-dense blocks alias); PredT0Always
	// trains the T0 base table on every conditional branch (the RTL trains it
	// only while T0 is the provider).
	PredTagePC   bool
	PredT0Always bool
	// PredTageFull enables the complete TAGE training FSM: alternative-table
	// training while the provider is on the boundary, first-free-entry
	// allocation across longer tables, and T0 on every branch.  It needs one
	// extra read port on the tagged arrays.
	PredTageFull bool
	// PredBtbTwoSlot keeps both FTB slots on a training write; the RTL rebuilds
	// slot0 and clears slot1, so a block with two taken branches thrashes.
	PredBtbTwoSlot bool
	// PredGhrSpec uses a speculative GHR (predicted direction inserted at
	// fetch, repaired at resolve) instead of the RTL's resolved-only history,
	// which lags the fetch stream by the pipeline depth.
	PredGhrSpec bool
	// PredRasSpec pushes/pops the RAS at fetch (predicted call/ret) and repairs
	// it at resolve; the RTL updates it only at E1+1, so a deep fetch stream
	// sees a stale return stack.
	PredRasSpec bool

	// L1IHitLatency is the request-to-data-hit latency of the L1I in cycles
	// (spec/design/microarch/l1i_parallel_tag.md §10: 1 cycle tag-word read +
	// 1 cycle data read = 2).  It is explicit so no candidate can score a
	// 1-cycle cache hit by accident.
	L1IHitLatency int

	// ---- Data-side latency ------------------------------------------------
	// L1DHitLat overrides the L1D hit latency in cycles (0 = the model's
	// built-in 2).  Requested for RTL-vs-model sanity checks.
	L1DHitLat int

	// Branch prediction.
	Predictor   Predictor
	BTBEntries  int
	UBTBEntries int
	// TageTables is the number of tagged history tables in the TAGE direction
	// predictor; the untagged T0 base table is not counted.  The model caps it
	// at the shipped ladder (4 tables: H = 8, 16, 32, 64).
	TageTables    int
	IttageEntries int
	RasEntries    int
	BimodeHist    int // BI-MODE global-history length (OpenPif: 10)

	// Loop accelerator (manual §7.2.3).  A loop body qualifies when it is no
	// longer than LoopBufBytes and holds no more than LoopBufUops
	// instructions.  LoopBufBytes == 0 disables the structure.  The OpenPif
	// buffer is specified in bytes (32 B); the OPENPIF buffer is specified in
	// uops (64), so its byte bound is the 4 B/uop worst case, 256 B.
	LoopBufBytes int
	LoopBufUops  int
	LoopBufRead  int // uops the loop buffer supplies per cycle (0 = CoreWidth)

	// FastJump target predictor (manual §7.2.8): the F1 table records the
	// second jump of a back-to-back taken pair, so the pair costs one fetch
	// slot instead of two.  FastJumpDir additionally resolves that second
	// jump's direction and target from the pair entry (the entry exists only
	// for a taken-taken pair) instead of leaving them to the direction
	// predictor.  The frozen openpiflike calibration frame keeps the legacy
	// behaviour so its reference number stays comparable.
	FastJump    bool
	FastJumpDir bool

	// Derived penalties (architecture.md §3).
	MispredictPenalty int
	LoadUseLat        int

	// PenaltyOverride, when > 0, replaces the pipeline-emergent redirect
	// restart delay with a fixed number of cycles (1 == the emergent
	// single-cycle F1 restart).  It exists to measure score sensitivity to
	// the penalty; the default 0 keeps the emergent timing.
	PenaltyOverride int

	// Latencies that are not exposed as architecture parameters but are part
	// of the fixed pipeline shape.
	MulLatency int
	FpLatency  int
	AluLatency int

	// PrfWakeupLat is the distance between a functional unit's write bus and
	// the cycle a consumer without a direct bypass can be selected.
	// backend.md §5.1 lists the wakeup source per class: ALU/BR/AGU results
	// go through the E1->I2 direct path (`e1_res` 直通, issue-to-issue
	// distance 1), while load/MUL/CSR results are only visible on the PRF
	// write bus (w5/w4/w3) and are read in the next cycle's I2, one cycle
	// later.  With 0 the model wakes every class in the writeback cycle (the
	// v1 regression anchor's behaviour); with 1 it reproduces the RTL
	// distances: load L1D hit 4, MUL 4, CSR 4, ALU 1 (backend.md §5.1).
	PrfWakeupLat int

	// RobInflightMax caps the number of uops in flight (rename allocates a ROB
	// slot, so this is the dispatch window).  The RTL carries the same limit
	// as ROB_INFLIGHT_MAX: the ROB array is deeper than the window that the
	// 8-bit age comparisons can order, so dispatch must stop at the window.
	// 0 disables the cap (the analytical model's earlier behaviour).
	RobInflightMax int

	// L1DDataPorts is the number of L1D data read ports (rtl/lsu/openpif_l1d.sv
	// `dat_rd_en[0..1]`), and L1DEccRMW models the store path's full-word ECC
	// re-encode: a store hit reads the 16 B word back on data port 1 before it
	// writes, so a store that cannot get that port is retried in a later
	// cycle.  0 ports with L1DEccRMW=false is the unarbitrated v1 behaviour.
	L1DDataPorts int
	L1DEccRMW    bool

	// L2ReqPorts/L2RetPorts are the per-cycle request and refill-return ports
	// of the unified L2.  One of each is the shared-port structure; 0 disables
	// arbitration (the v1 behaviour, where every L1 miss arrives after exactly
	// the same latency).
	L2ReqPorts int
	L2RetPorts int

	// DecodeStages is the depth of the ibuf -> rename decode path:
	//	1  D1 only (the v1 model collapsed D1+D2 into one stage)
	//	2  D1 + D2, as backend.md §6 specifies (F1..F4, D1/D2, R1/R2)
	// It is a pipeline depth, not a penalty: it changes how many cycles a
	// redirect needs before a freshly fetched instruction can be renamed.
	DecodeStages int
}

// base is the microarchitectural skeleton every preset starts from: the
// OPENPIF widths, capacities and issue layout (architecture.md §4) with the
// idealised v1 front end (parallel tag word, unbounded fetch in flight) and
// the plain TAGE predictor.  It is not selectable; Default() turns it into the
// shipped model point and LegacyGoldenAnchor() into the frozen regression
// anchor.
func base() Config {
	c := Config{
		Name:        "openpif",
		CoreWidth:   6,
		RetireWidth: 6,
		IssuePorts:  8,

		// 3 ALU + 1 ALU/BR + 1 MUL/DIV + 1 FPU + 2 AGU lanes.
		AluPorts:      4,
		BranchPort:    3,
		MulPort:       4,
		FpPort:        5,
		BranchResolve: 2, // E1 branch slots per cycle
		StoreCommit:   1,

		RobEntries: 256,
		PrfInt:     288,
		PrfFp:      160,
		// RTL contract (openpif_exec_pkg): 7 dual-source int read groups,
		// 8 int writebacks, fp 2R2W.
		PrfIntReadPorts:  14,
		PrfIntWritePorts: 8,
		PrfFpReadPorts:   2,
		PrfFpWritePorts:  2,
		IqInt:            128,
		IqAluCap:         48,
		IqMulCap:         16,
		IqBrCap:          64,
		IqFp:             40,
		IqMem:            96,
		LqEntries:        128,
		SqEntries:        96,

		MshrD:     16,
		MshrI:     8,
		L1IKB:     64,
		L1DKB:     64,
		L1Ways:    8,
		L1LineB:   64,
		L2KB:      1024,
		L2Ways:    16,
		L2Latency: 10,

		// 64 B/cycle = 4 x 16 B banks; the ibuf write port takes at most 12
		// instructions per cycle, and F4 adds one stage before the ibuf.
		FetchBytes:        64,
		IbufEntries:       48,
		IbufUops:          72,
		IbufWriteBytes:    64,
		IbufWriteInsts:    12,
		FetchExtraLat:     1,
		FetchGroupPenalty: 0, // A/B: extra cycles per 64 B fetch group (coarse scan cost)
		RATCheckpoints:    4,

		// Ideal tag access: one parallel compare, no prediction needed.  The
		// golden openpif preset must keep producing its 9.9278 reference, so
		// every structural knob below is inert by default.
		L1IAssoc:          0,
		L1ITagParallel:    true,
		WayPredEnabled:    false,
		WayScanSim:        false,
		WayScanProbesX100: 100,
		// Diagnostic override only: 0 keeps the structural cost (a parallel
		// tag word replays one data access; a serial array re-scans from the
		// predicted way).  Any other value replaces that with a fixed number
		// of cycles and must never appear in a reported score.
		WayPredWrongPenalty:      0,
		FetchInflightGroups:      0,
		FetchTagPortShared:       false,
		L1IFillRoundRobin:        false,
		L1IPrefetch:              false,
		LoopBufEnabled:           true,
		LoopBufCoveragePermille:  1000,
		MDPEnabled:               false,
		StoreOrderGate:           false,
		PredictorPenaltyPermille: 0,
		PredPath:                 PredIdeal,
		PredMeta:                 PredMetaFull,
		// The golden preset is the v1 regression anchor (9.9278) and keeps the
		// v1 one-cycle hit timing so its number stays comparable.  It is not an
		// RTL claim: the L1I contract latency is 2 cycles
		// (spec/design/microarch/l1i_parallel_tag.md §10) and every realistic
		// preset -- openpif_real, openpif_waypred, candidates -- sets it to 2.
		L1IHitLatency: 1,
		L1DHitLat:     0,

		Predictor:     PredictorTageSCL,
		BTBEntries:    4096,
		UBTBEntries:   256,
		TageTables:    4,
		IttageEntries: 256,
		RasEntries:    32,
		BimodeHist:    10,

		// 64 uops, expressed as the 4 B/uop worst case = 256 B.  The uop
		// bound (64) is the binding one for 32-bit code; short RVC bodies are
		// capped by the byte bound only if they are longer than 256 B, which
		// is not reachable with 64 uops (64 x 2 B = 128 B).
		LoopBufBytes: 512,
		LoopBufUops:  128,
		LoopBufRead:  8,
		FastJump:     true,
		FastJumpDir:  true,

		MispredictPenalty: 9,
		LoadUseLat:        4,

		MulLatency: 3,
		FpLatency:  4,
		AluLatency: 1,
		// The v1 regression anchor wakes every class in its writeback cycle
		// (PrfWakeupLat=0) and collapses D1+D2 into one decode stage.
		PrfWakeupLat:   0,
		DecodeStages:   1,
		RobInflightMax: 0,
		L1DDataPorts:   0,
		L2ReqPorts:     0,
		L2RetPorts:     0,
	}
	return c
}

// applyEnv lets A/B experiments override a few knobs without touching the
// checked-in preset (defaults unchanged when the env vars are unset).  Used to
// attribute model-vs-RTL gaps; never set these for golden CoreMark runs.
func applyEnv(c *Config) {
	if v, ok := envInt("QY_LOOPBUF_BYTES"); ok {
		c.LoopBufBytes = v
	}
	if v, ok := envInt("QY_LOOPBUF_READ"); ok {
		c.LoopBufRead = v
	}
	if v, ok := envInt("QY_MISPREDICT_PENALTY"); ok {
		c.MispredictPenalty = v
	}
	if v, ok := envInt("QY_LOADUSE_LAT"); ok {
		c.LoadUseLat = v
	}
	if v, ok := envInt("QY_PRF_WAKEUP"); ok {
		c.PrfWakeupLat = v
	}
	if v, ok := envInt("QY_DECODE_STAGES"); ok {
		c.DecodeStages = v
	}
	if v, ok := envInt("QY_L1D_PORTS"); ok {
		c.L1DDataPorts = v
	}
	if v, ok := envBool("QY_L1D_RMW"); ok {
		c.L1DEccRMW = v
	}
	if v, ok := envInt("QY_L2_REQ_PORTS"); ok {
		c.L2ReqPorts = v
	}
	if v, ok := envInt("QY_L2_RET_PORTS"); ok {
		c.L2RetPorts = v
	}
	if v, ok := envInt("QY_PENALTY_OVERRIDE"); ok {
		c.PenaltyOverride = v
	}
	if v, ok := envInt("QY_L2_LATENCY"); ok {
		c.L2Latency = v
	}
	if v, ok := envInt("QY_MSHR_D"); ok {
		c.MshrD = v
	}
	if v, ok := envInt("QY_ALULAT"); ok {
		c.AluLatency = v
	}
	if v, ok := envInt("QY_FETCH_PENALTY"); ok {
		c.FetchGroupPenalty = v
	}
	if v, ok := envInt("QY_FETCH_EXTRALAT"); ok {
		c.FetchExtraLat = v
	}
	if v, ok := envInt("QY_IQMEM"); ok {
		c.IqMem = v
	}
	if v, ok := envBool("QY_NO_FASTJUMP"); ok && v {
		c.FastJump = false
		c.FastJumpDir = false
	}
	// Structural L1I / loop / ordering / predictor knobs (all default-off for
	// the golden preset; used for candidate exploration).
	if v, ok := envInt("QY_L1I_ASSOC"); ok {
		c.L1IAssoc = v
	}
	if v, ok := envBool("QY_TAG_PARALLEL"); ok {
		c.L1ITagParallel = v
	}
	if v, ok := envBool("QY_WAYPRED"); ok {
		c.WayPredEnabled = v
	}
	if v, ok := envBool("QY_WAYSCAN_SIM"); ok {
		c.WayScanSim = v
	}
	if v, ok := envInt("QY_WAYSCAN_PROBES"); ok {
		c.WayScanProbesX100 = v
	}
	if v, ok := envInt("QY_WAYPRED_WRONG"); ok {
		c.WayPredWrongPenalty = v
	}
	if v, ok := envInt("QY_FE_INFLIGHT"); ok {
		c.FetchInflightGroups = v
	}
	if v, ok := envBool("QY_TAGPORT_SHARED"); ok {
		c.FetchTagPortShared = v
	}
	if v, ok := envBool("QY_L1I_RRFILL"); ok {
		c.L1IFillRoundRobin = v
	}
	if v, ok := envBool("QY_L1I_PREFETCH"); ok {
		c.L1IPrefetch = v
	}
	if v, ok := envInt("QY_MSHRI"); ok {
		c.MshrI = v
	}
	if v, ok := envInt("QY_IBUF_WINSTS"); ok {
		c.IbufWriteInsts = v
	}
	if v, ok := envInt("QY_IBUF_WBYTES"); ok {
		c.IbufWriteBytes = v
	}
	if v, ok := envBool("QY_LOOPBUF"); ok {
		c.LoopBufEnabled = v
	}
	if v, ok := envBool("QY_LOOPBUF_FULL"); ok {
		c.LoopBufFull = v
	}
	if v, ok := envInt("QY_LOOPBUF_COV"); ok {
		c.LoopBufCoveragePermille = v
	}
	if v, ok := envBool("QY_MDP"); ok {
		c.MDPEnabled = v
	}
	if v, ok := envBool("QY_STORE_ORDER_GATE"); ok {
		c.StoreOrderGate = v
	}
	if v, ok := envInt("QY_PRED_PENALTY"); ok {
		c.PredictorPenaltyPermille = v
	}
	if v, ok := envInt("QY_L1D_HITLAT"); ok {
		c.L1DHitLat = v
	}
	if v, ok := envInt("QY_L1I_HITLAT"); ok {
		c.L1IHitLatency = v
	}
	if v, ok := envInt("QY_WIDTH"); ok {
		c.CoreWidth, c.RetireWidth = v, v
	}
	if v, ok := envInt("QY_RETIRE_WIDTH"); ok {
		c.RetireWidth = v
	}
	if v, ok := envInt("QY_ISSUE_PORTS"); ok {
		c.IssuePorts = v
	}
	if v, ok := envInt("QY_ALU_PORTS"); ok {
		c.AluPorts = v
	}
	if v, ok := envInt("QY_ROB"); ok {
		c.RobEntries = v
	}
	if v, ok := envInt("QY_ROB_INFLIGHT"); ok {
		c.RobInflightMax = v
	}
	if v, ok := envInt("QY_PRFINT"); ok {
		c.PrfInt = v
	}
	if v, ok := envInt("QY_PRF_RD"); ok {
		c.PrfIntReadPorts = v
	}
	if v, ok := envInt("QY_PRF_WR"); ok {
		c.PrfIntWritePorts = v
	}
	if v, ok := envInt("QY_PRF_FPRD"); ok {
		c.PrfFpReadPorts = v
	}
	if v, ok := envInt("QY_PRF_FPWR"); ok {
		c.PrfFpWritePorts = v
	}
	if v, ok := envInt("QY_LQ"); ok {
		c.LqEntries = v
	}
	if v, ok := envInt("QY_SQ"); ok {
		c.SqEntries = v
	}
	if v, ok := envInt("QY_BRRES"); ok {
		c.BranchResolve = v
	}
	if v, ok := envInt("QY_FETCHBYTES"); ok {
		c.FetchBytes = v
	}
	if v, ok := envInt("QY_IBUF"); ok {
		c.IbufEntries = v
	}
	if v, ok := envInt("QY_IQINT"); ok {
		c.IqInt = v
	}
	if v, ok := envInt("QY_IQALU"); ok {
		c.IqAluCap = v
	}
	if v, ok := envInt("QY_IQMUL"); ok {
		c.IqMulCap = v
	}
	if v, ok := envInt("QY_L1D_KB"); ok {
		c.L1DKB = v
	}
	if v, ok := envInt("QY_L1I_KB"); ok {
		c.L1IKB = v
	}
	if v, ok := envInt("QY_L2_KB"); ok {
		c.L2KB = v
	}
	if v, ok := envInt("QY_MSHRD"); ok {
		c.MshrD = v
	}
	if v, ok := envInt("QY_MSHRI"); ok {
		c.MshrI = v
	}
	if v, ok := envInt("QY_PFL1I"); ok {
		c.L1IPrefetch = v != 0
	}
	if v, ok := envInt("QY_PRED_HISTFIX"); ok {
		c.PredHistFix = v != 0
	}
	if v, ok := envInt("QY_PRED_TAGEPC"); ok {
		c.PredTagePC = v != 0
	}
	if v, ok := envInt("QY_PRED_T0ALWAYS"); ok {
		c.PredT0Always = v != 0
	}
	if v, ok := envInt("QY_PRED_TAGEFULL"); ok {
		c.PredTageFull = v != 0
	}
	if v, ok := envInt("QY_PRED_BTB2"); ok {
		c.PredBtbTwoSlot = v != 0
	}
	if v, ok := envInt("QY_PRED_GHRSPEC"); ok {
		c.PredGhrSpec = v != 0
	}
	if v, ok := envStr("QY_PRED_PATH"); ok {
		switch v {
		case "ideal":
			c.PredPath = PredIdeal
		case "f1", "struct-f1":
			c.PredPath = PredStructF1
		case "f3", "struct-f3":
			c.PredPath = PredStructF3
		}
	}
	if v, ok := envStr("QY_PRED_META"); ok {
		switch v {
		case "full":
			c.PredMeta = PredMetaFull
		case "zero":
			c.PredMeta = PredMetaZero
		case "stale":
			c.PredMeta = PredMetaStale
		}
	}
}

func envStr(k string) (string, bool) {
	v := os.Getenv(k)
	return v, v != ""
}

func envInt(k string) (int, bool) {
	v := os.Getenv(k)
	if v == "" {
		return 0, false
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return 0, false
	}
	return n, true
}

func envBool(k string) (bool, bool) {
	v := os.Getenv(k)
	if v == "" {
		return false, false
	}
	b, err := strconv.ParseBool(v)
	if err != nil {
		return false, false
	}
	return b, true
}

// Default returns the one model point the repository ships:
// openpif_cand_b.  It is the OPENPIF microarchitecture with the structural
// choices of reports/arch-perf-model-2026-11-19.md §4 and the v2 RTL's
// front-end merges:
//
//	parallel 8-way L1I tag word (no serial scan) plus way prediction
//	two fetch groups in flight on one shared tag port, rotating fill
//	F3 direction/target override plumbed (PredStructF3) with the full I-25
//	  metadata channel (TAGE + ITTAGE + two BTB slots + speculative GHR/RAS)
//	loop accelerator enabled, MDP instead of the conservative store gate
//	L1I hit latency 2, L2 latency 10
//	PRF wakeup turnaround 1 (load/MUL/CSR results are read one cycle after
//	  their write bus, backend.md §5.1)
//
// There are exactly two selectable points: openpif_cand_b (this function) is the
// exploration point; openpif_rtl_mirror (RTCMirror) is a mirror of the recorded
// RTL configuration, usable only in the mirror role (exploration guideline §5.2)
// and never as a deliverable or explore point.  The v1 presets (openpif_real,
// openpif_waypred, openpif_legacy, openpif_cand_a/c, openpiflike) are gone; their
// old numbers belong to LegacyGoldenAnchor() (tests only).
func Default() Config {
	c := base()
	c.Name = "openpif_cand_b"
	c.PredPath = PredStructF3
	c.PredHistFix = true
	c.PredTagePC = true
	c.PredT0Always = true
	c.PredTageFull = true
	c.PredBtbTwoSlot = true
	c.PredGhrSpec = true
	c.PredRasSpec = true
	c.PredMeta = PredMetaFull
	c.PredictorPenaltyPermille = 0
	c.FastJumpDir = false
	c.L1ITagParallel = true
	c.WayPredEnabled = true
	// Parallel tag + way hint: F1 reads the predicted data way; a wrong way
	// costs one extra data access (structural replay), not a global penalty.
	c.WayPredWrongPenalty = 1
	c.WayScanSim = true
	c.LoopBufEnabled = true
	c.LoopBufCoveragePermille = 1000
	c.MDPEnabled = true
	c.StoreOrderGate = false
	c.L1IPrefetch = false
	c.FetchInflightGroups = 2
	c.FetchTagPortShared = true
	c.L1IFillRoundRobin = true
	c.L1IHitLatency = 2
	// Issue-to-issue distance of a fully forwarded load.  spec backend.md:44
	// pins load-to-use at 4 (and :286 load->ALU at 4); the RTL probe on
	// feat/rtl-latency reports 5, which is not adopted until its endpoint
	// convention is clarified (does it count the issue cycle, and does it start
	// from data return or writeback?).  Keep the spec value.
	c.LoadUseLat = 4
	c.L2Latency = 10
	// ROB_INFLIGHT_MAX: the dispatch window is half the ROB array depth.
	c.RobInflightMax = 128
	c.PrfWakeupLat = 1
	// backend.md §6: the decode path is two stages (ibuf -> D1 -> D2 -> R1).
	c.DecodeStages = 2
	// rtl/lsu/openpif_l1d.sv: two data read ports, the store's ECC re-encode
	// reading the old word back on port 1.
	c.L1DDataPorts, c.L1DEccRMW = 2, true
	// One L2 request and one refill return per cycle.
	c.L2ReqPorts, c.L2RetPorts = 1, 1
	applyEnv(&c)
	return c
}

// OPENPIF is the constructor name of the model point above.
func OPENPIF() Config { return Default() }

// RTCMirror is the model point that mirrors the RTL configuration recorded in
// calibration/rtl_refs.json (rows rtl-main-2026-11-19-{hp10,i1}); it is the only
// preset whose cycles may be compared with those rows.
//
// Mirror contract — do not add knobs or "improve" values here:
//
//	recorded (the rtl_cfg string fixes these): parallel 8-way L1I tag word
//	  (L1ITagParallel; L1IAssoc=0 -> L1Ways), WAY_PRED_EN=1 (WayPredEnabled,
//	  WayScanSim, WayPredWrongPenalty=1), BPU_V2=1 with BTB_2SLOT=0 (PredStructF3 +
//	  full meta + PredBtbTwoSlot=false), ROB_INFLIGHT_MAX=128, MDP off,
//	  STORE_ORDER gate on, loop buffer not armed (mhint.LPE=0).
//	inferred (not in the record; inherited from Default() and read off the RTL
//	  parameter package): 6-wide decode/rename/dispatch, 8 issue ports, ROB 256,
//	  PRF 288/160, 4 RAT checkpoints, L1I 64K/8-way, L1D 64K/8-way, L2 1M/16-way,
//	  BTB 4096, uBTB 256, TAGE 4 tables, ITTAGE 256, RAS 32, LQ 128 / SQ 96, L1I
//	  hit latency 2 (parallel tag: 1 cyc tag + 1 cyc data), load-use 4, L2
//	  latency 10.
//	known deviations, no model knob exists: external memory latency (the RTL run
//	  used +mem_latency=1) and BPU_V2_RAS_KEEP.
//
// Comparability is only claimed for the recorded group; the inferred group can
// drift without any test catching it.
func RTCMirror() Config {
	c := Default()
	c.Name = "openpif_rtl_mirror"
	// BPU_V2=1 with BTB_2SLOT=0: the RTL keeps one FTB slot (bpu_pkg).
	c.PredBtbTwoSlot = false
	// mhint.LPE=0: the loop buffer never arms.
	c.LoopBufEnabled = false
	// MDP disabled + the conservative store-order gate.
	c.MDPEnabled = false
	c.StoreOrderGate = true
	applyEnv(&c)
	return c
}

// LegacyGoldenAnchor is the frozen v1 regression anchor: the idealised front
// end and the v1 predictor that the historical CoreMark pin (1,007,276 timed
// cycles, score 9.9278) was measured with.  It exists only so the golden
// regression keeps testing a fixed timing point; it is NOT a model version,
// and ByName does not accept it.
func LegacyGoldenAnchor() Config {
	c := base()
	c.Name = "openpif_legacy_anchor"
	c.PrfWakeupLat = 0
	applyEnv(&c)
	return c
}

// ByName resolves a --cfg argument.  Two model points exist: openpif_cand_b
// (for which openpif, cand and cand_b are accepted spellings) and the RTL
// mirror openpif_rtl_mirror.
func ByName(name string) (Config, error) {
	switch name {
	case "", "openpif", "openpif_cand_b", "openpif-cand-b", "cand", "cand_b", "cand-b":
		return OPENPIF(), nil
	case "openpif_rtl_mirror", "rtl_mirror":
		return RTCMirror(), nil
	}
	c := Config{}
	_ = c
	return Config{}, fmt.Errorf("cfg: unknown config %q (openpif_cand_b, openpif_rtl_mirror)", name)
}

// Sets returns the number of sets of a cache with the given geometry.
func Sets(kb, ways, lineB int) int { return kb * 1024 / (ways * lineB) }

// Validate reports parameters that cannot describe a working core.
func (c Config) Validate() error {
	if c.CoreWidth < 1 || c.RetireWidth < 1 || c.IssuePorts < 1 {
		return fmt.Errorf("cfg: non-positive pipeline width")
	}
	if c.PrfInt < 32+c.RobEntries {
		return fmt.Errorf("cfg: PrfInt %d does not cover ROB %d + 32", c.PrfInt, c.RobEntries)
	}
	// A read port serves one operand, so a cycle can consume at most
	// 2 x (MaxIssuePorts+2) operands (the widest layout the model can grant).
	// Port counts below 1 cannot form a working file; counts above the
	// reachable operand demand are unbuildable claims, not a wider machine.
	if c.PrfIntReadPorts < 1 || c.PrfFpReadPorts < 1 ||
		c.PrfIntWritePorts < 1 || c.PrfFpWritePorts < 1 {
		return fmt.Errorf("cfg: PRF ports must be positive (int %dR/%dW fp %dR/%dW)",
			c.PrfIntReadPorts, c.PrfIntWritePorts, c.PrfFpReadPorts, c.PrfFpWritePorts)
	}
	if c.PrfIntReadPorts > 2*(MaxIssuePorts+2) || c.PrfFpReadPorts > 2*(MaxIssuePorts+2) {
		return fmt.Errorf("cfg: PRF read ports int=%d fp=%d exceed the %d-operand/cycle reachable demand",
			c.PrfIntReadPorts, c.PrfFpReadPorts, 2*(MaxIssuePorts+2))
	}
	if c.PrfFp < 32 {
		return fmt.Errorf("cfg: PrfFp %d cannot hold the 32 architectural f registers", c.PrfFp)
	}
	if c.LqEntries < 1 || c.SqEntries < 1 || c.MshrD < 1 || c.MshrI < 1 {
		return fmt.Errorf("cfg: empty queue capacities")
	}
	if c.L1Ways < 1 || c.L1LineB < 16 || c.L1IKB*1024 < c.L1Ways*c.L1LineB || c.L1DKB*1024 < c.L1Ways*c.L1LineB {
		return fmt.Errorf("cfg: bad L1 geometry")
	}
	if c.L2Ways < 1 || c.L2Latency < 1 {
		return fmt.Errorf("cfg: bad L2 geometry")
	}
	if c.FetchBytes < 1 || c.IbufEntries < c.CoreWidth {
		return fmt.Errorf("cfg: bad frontend geometry")
	}
	if c.Predictor == PredictorTageSCL && c.TageTables < 1 {
		return fmt.Errorf("cfg: tage predictor needs tables")
	}
	if c.AluPorts < 1 || c.AluPorts > MaxIssuePorts ||
		c.BranchPort < 0 || c.BranchPort >= MaxIssuePorts ||
		c.MulPort < 0 || c.MulPort >= MaxIssuePorts ||
		c.FpPort < 0 || c.FpPort >= MaxIssuePorts {
		return fmt.Errorf("cfg: bad issue-port layout")
	}
	// The ALU scans [0, AluPorts); MUL/FP must sit above that window or the
	// scan would hand an ALU uop their port.  BranchPort is the shared
	// ALU/branch port and may be inside the window.
	if c.MulPort < c.AluPorts || c.FpPort <= c.MulPort || c.BranchPort == c.FpPort {
		return fmt.Errorf("cfg: incoherent issue-port layout")
	}
	if c.IssuePorts > MaxIssuePorts+2 {
		return fmt.Errorf("cfg: IssuePorts %d exceeds %d ports + 2 AGU lanes", c.IssuePorts, MaxIssuePorts)
	}
	if c.StoreCommit < 1 || c.StoreCommit > 2 {
		return fmt.Errorf("cfg: StoreCommit must be 1 or 2")
	}
	if c.BranchResolve < 0 || c.FetchExtraLat < 0 {
		return fmt.Errorf("cfg: negative width")
	}
	if c.IqAluCap < 0 || c.IqMulCap < 0 || c.IqBrCap < 0 {
		return fmt.Errorf("cfg: negative IQ partition")
	}
	if c.LoopBufBytes < 0 || c.LoopBufUops < 0 || c.LoopBufRead < 0 {
		return fmt.Errorf("cfg: negative loop accelerator geometry")
	}
	if c.FetchInflightGroups < 0 {
		return fmt.Errorf("cfg: negative fetch in-flight depth")
	}
	if c.L1IAssoc < 0 || c.L1IAssoc > 16 {
		return fmt.Errorf("cfg: L1IAssoc out of range")
	}
	if c.LoopBufCoveragePermille < 0 || c.LoopBufCoveragePermille > 1000 {
		return fmt.Errorf("cfg: LoopBufCoveragePermille out of range")
	}
	if c.PredictorPenaltyPermille < 0 || c.PredictorPenaltyPermille > 1000 {
		return fmt.Errorf("cfg: PredictorPenaltyPermille out of range")
	}
	if c.WayPredWrongPenalty < 0 {
		return fmt.Errorf("cfg: negative way-prediction penalty")
	}
	if c.L1IHitLatency < 1 || c.L1IHitLatency > 4 {
		return fmt.Errorf("cfg: L1IHitLatency %d outside 1..4", c.L1IHitLatency)
	}
	if c.PredPath > PredStructF3 {
		return fmt.Errorf("cfg: bad prediction path")
	}
	if c.PredMeta > PredMetaStale {
		return fmt.Errorf("cfg: bad prediction metadata mode")
	}
	if c.PenaltyOverride < 0 {
		return fmt.Errorf("cfg: negative penalty override")
	}
	if c.L2ReqPorts < 0 || c.L2RetPorts < 0 || c.L2ReqPorts > 8 || c.L2RetPorts > 8 {
		return fmt.Errorf("cfg: bad L2 port counts %d/%d", c.L2ReqPorts, c.L2RetPorts)
	}
	if c.L1DDataPorts < 0 || c.L1DDataPorts > 8 {
		return fmt.Errorf("cfg: L1DDataPorts %d outside 0..8", c.L1DDataPorts)
	}
	if c.RobInflightMax < 0 || (c.RobInflightMax > 0 && c.RobInflightMax > c.RobEntries) {
		return fmt.Errorf("cfg: RobInflightMax %d outside 1..RobEntries(%d)", c.RobInflightMax, c.RobEntries)
	}
	if c.DecodeStages < 1 || c.DecodeStages > 2 {
		return fmt.Errorf("cfg: DecodeStages %d outside 1..2", c.DecodeStages)
	}
	if c.PrfWakeupLat < 0 || c.PrfWakeupLat > 2 {
		return fmt.Errorf("cfg: PrfWakeupLat %d outside 0..2", c.PrfWakeupLat)
	}
	return nil
}

// String renders the parameters that affect measured performance.
func (c Config) String() string {
	return fmt.Sprintf("%s width=%d retire=%d issue=%d ports=%d/%d/%d/%d rob=%d iq=%d/%d/%d/%d l1=%dK/%dW l2=%dK/%dW/%dc fetch=%dB/%din bpu=%v btb=%d ubtb=%d tage=%d ittage=%d ras=%d loop=%dB/%duop fj=%v fjd=%v brres=%d",
		c.Name, c.CoreWidth, c.RetireWidth, c.IssuePorts, c.AluPorts, c.BranchPort,
		c.MulPort, c.FpPort, c.RobEntries, c.IqAluCap, c.IqMulCap, c.IqBrCap,
		c.IqMem, c.L1DKB, c.L1Ways, c.L2KB, c.L2Ways, c.L2Latency, c.FetchBytes,
		c.IbufWriteInsts, c.Predictor, c.BTBEntries, c.UBTBEntries, c.TageTables,
		c.IttageEntries, c.RasEntries, c.LoopBufBytes, c.LoopBufUops, c.FastJump,
		c.FastJumpDir, c.BranchResolve) +
		fmt.Sprintf(" l1iassoc=%d tagpar=%v waypred=%v scansim=%v probes=%d loopon=%v loopfull=%v loopcov=%d mdp=%v stgate=%v predpen=%d l1dhl=%d predpath=%v predmeta=%v l1ihl=%d prfports=%dR%dW/%dR%dW prfwake=%d decst=%d",
			c.L1IAssoc, c.L1ITagParallel, c.WayPredEnabled, c.WayScanSim,
			c.WayScanProbesX100, c.LoopBufEnabled, c.LoopBufFull, c.LoopBufCoveragePermille,
			c.MDPEnabled, c.StoreOrderGate, c.PredictorPenaltyPermille, c.L1DHitLat,
			c.PredPath, c.PredMeta, c.L1IHitLatency,
			c.PrfIntReadPorts, c.PrfIntWritePorts, c.PrfFpReadPorts, c.PrfFpWritePorts,
			c.PrfWakeupLat, c.DecodeStages)
}
