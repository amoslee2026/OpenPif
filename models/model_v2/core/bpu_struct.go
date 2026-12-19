package core

import "openpif/modelv2/isa"

// Structural branch-prediction path: the RTL BPU of rtl/bpu, modelled at the
// same granularity (16 B fetch block / 64 B group) and with the same
// metadata constraints.  It exists next to the idealized TAGE ladder in
// tage.go so the two can be compared directly:
//
//   PredIdeal    tage.go: one unconditional read of the full TAGE ladder at
//                decode, speculative GHR pushed from the prediction.  This is
//                the golden regression predictor and is *not* a claim about
//                the RTL.
//   PredStructF1 the shipped RTL: F1 predicts only from the uBTB and the
//                fast-jump pair cache; TAGE/ITTAGE/BTB/RAS are read and
//                trained but their F3 result is not consumed by the front end
//                (core_top ties o_f3_* to unused_bits).  Direction therefore
//                degenerates to "taken iff this block's uBTB entry is for this
//                branch", which is a structural defect, not a global penalty.
//   PredStructF3 the same structures with the F3 override plumbed (I-52).
//
// Geometry is taken from rtl/bpu/openpif_bpu_pkg.sv:
//
//	uBTB        4 banks x 64 entries, direct mapped, tag pc[38:12],
//	            idx pc[11:6], bank pc[5:4], one taken branch per 16 B block
//	FastJump    4 fully-associative block entries, non-conditional jumps only
//	BTB/FTB     4 banks x 512 sets x 2 ways x 2 slots, tag pc[38:15],
//	            set pc[14:6], per-set 1-bit pseudo-LRU
//	TAGE        T0 4x1024x2b + T1..T4 4x512x(tag10+ctr3+u1), histories
//	            {8,16,32,64} folded from the 256-bit GHR
//	ITTAGE      4 tables x 4 banks x 16 entries, tag8, histories {4,10,24,56}
//	            from the 56-bit indirect history ih
//	RAS         32 entries
//
// Training runs in program order at resolution (the model resolves at the ROB
// head) and uses the prediction-time metadata snapshot exactly like the RTL
// SUQ: provider/alt/provider-ctr/provider-u/alt-ctr/T0-ctr/fold/ITTAGE-table/
// BTB-way.  History is updated at resolution (RTL openpif_hist), not at
// prediction, and a mispredicting branch restores the pre-branch history
// because the RTL gives restore priority over the same-cycle update.

const (
	sUbtbBanks = 4
	sUbtbDepth = 64
	sFjEntries = 4
	sBtbBanks  = 4
	sBtbSets   = 512
	sBtbWays   = 2
	sTageTabs  = 4
	sTageIdxN  = 512
	sTageTagN  = 1 << 10
	sT0IdxN    = 1024
	sItTabs    = 4
	sItIdxN    = 16
	sRasMax    = 32
	sGhrBits   = 256
	sIhBits    = 56
)

var sTageHist = [sTageTabs]int{8, 16, 32, 64}
var sItHist = [sItTabs]int{4, 10, 24, 56}

type sUbtbEntry struct {
	valid  bool
	tag    uint64 // pc[38:12]
	target uint64
	btype  uint8 // 0 cond, 1 jal, 2 jalr, 3 ret
	off    uint8 // pc[3:1]
}

type sFjEntry struct {
	valid  bool
	blk    uint64 // pc[38:4]
	off    uint8
	target uint64
}

type sBtbSlot struct {
	valid  bool
	off    uint8
	target uint64
	cond   bool
	btype  uint8
}

type sBtbEntry struct {
	valid bool
	tag   uint64 // pc[38:15]
	slot  [2]sBtbSlot
}

type sTagEntry struct {
	tag uint16
	ctr uint8 // 0..7, >=4 taken
	use bool
}

type sItEntry struct {
	tag    uint8
	target uint64
}

// sMeta is the per-branch training snapshot (RTL bpu_meta_t / bpu_blk_meta_t).
type sMeta struct {
	valid    bool
	provider uint8 // 0 = T0, 1..4 = T1..T4
	alt      uint8
	provCtr  uint8
	altCtr   uint8
	provU    bool
	t0Ctr    uint8
	itbl     uint8 // 0 = ITTAGE miss
	btbWay   uint8
	btbWayOK bool
	fold     [sTageTabs]uint16
}

type structPredictor struct {
	ubtb [sUbtbBanks][sUbtbDepth]sUbtbEntry
	fj   [sFjEntries]sFjEntry
	fjRR int

	btb [sBtbBanks][sBtbSets][sBtbWays]sBtbEntry
	lru [sBtbBanks][sBtbSets]bool // true => way 1 is the next victim

	tage [sTageTabs][sUbtbBanks * sTageIdxN]sTagEntry
	t0   [sUbtbBanks][sT0IdxN]uint8
	itt  [sItTabs][sUbtbBanks][sItIdxN]sItEntry

	ras []uint64

	ghr ghr
	ih  uint64

	// observation counters (predictions where the structure supplied the answer)
	nCond, nUbtbHit, nTageProv, nTageT0, nBtbHit, nItHit, nAlloc, nGhrRestore uint64

	cfg *cfgView
}

// cfgView is the slice of cfg.Config the predictor needs; keeping it a value
// copy makes the predictor independent of later config mutation.
type cfgView struct {
	path     int // 0 = F1 only, 1 = F3 consumed
	metaMode int // 0 = full, 1 = zeroed fields, 2 = no training
	histFix  bool
	fj       bool
	t0Only   bool // diagnostic: tagged tables disabled (T0 quality floor)
	pcIndex  bool // per-instruction TAGE (index/tag include pc[3:0])
	t0Always bool // train T0 on every conditional branch (not only provider==0)
	fullTage bool // full TAGE update: alt training + free-entry allocation search
	flatTage bool // 2K-entry tables shared across the four block banks
	btb2     bool // keep both FTB slots on a training write
	ghrSpec  bool // push predicted direction at fetch, repair at resolve
	rasSpec  bool // push/pop the RAS at fetch, repair at resolve
	wideTag  bool // 12-bit TAGE tags instead of 10
}

const (
	sPathF1 = 0
	sPathF3 = 1

	sMetaFull  = 0
	sMetaZero  = 1
	sMetaStale = 2
)

func newStructPredictor(f1Only bool, metaZero bool, metaStale bool, fj bool, histFix bool) *structPredictor {
	s := &structPredictor{ras: make([]uint64, 0, sRasMax)}
	s.cfg = &cfgView{path: sPathF3, metaMode: sMetaFull, fj: fj, histFix: histFix}
	if f1Only {
		s.cfg.path = sPathF1
	}
	if metaStale {
		s.cfg.metaMode = sMetaStale
	} else if metaZero {
		s.cfg.metaMode = sMetaZero
	}
	return s
}

// ---- hashing (rtl/bpu/openpif_bpu_pkg.sv) ---------------------------------

// foldBits XOR-folds the low n bits of v into width bits (bpu_fold10/fold8).
func foldBits(v uint64, n int, width uint) uint64 {
	if n > 64 {
		n = 64
	}
	var acc uint64
	for i := range n {
		acc ^= ((v >> uint(i)) & 1) << (uint(i) % width)
	}
	return acc
}

func sTageIdx(pc uint64, bank int, fold uint64) int {
	bankIdx := int((pc >> 6) & (sTageIdxN - 1))
	idx := bankIdx ^ int(fold&(sTageIdxN-1)) ^ int((fold>>9)&1)*int(sTageIdxN-1)
	return idx
}

func sTageTag(pc uint64, fold uint64) uint16 {
	f := foldBits((pc>>12)&((1<<27)-1), 27, 10)
	t := f ^ ((fold >> 5) & 0x1f) ^ ((fold & 0x1f) << 5)
	return uint16(t & (sTageTagN - 1))
}

func sItIdx(pc uint64, fold uint64) int {
	return int((pc>>4)&0xf) ^ int(fold&0xf) ^ int((fold>>4)&0xf)
}

func sItTag(pc uint64, fold uint64) uint8 {
	f := foldBits((pc>>12)&((1<<27)-1), 27, 8)
	return uint8(f ^ ((fold >> 3) & 0x1f) ^ ((fold & 0x7) << 5))
}

func sHash6(t uint64) uint64 {
	// h = t[5:0]^t[11:6]^...^t[35:30]^{4'b0,t[37:36]}, t = PC[38:1].
	return (t & 0x3f) ^ ((t >> 6) & 0x3f) ^ ((t >> 12) & 0x3f) ^
		((t >> 18) & 0x3f) ^ ((t >> 24) & 0x3f) ^ ((t >> 30) & 0x3f) ^
		((t >> 36) & 0x3f)
}

func satUp(c uint8, max uint8) uint8 {
	if c < max {
		return c + 1
	}
	return c
}

func satDown(c uint8) uint8 {
	if c > 0 {
		return c - 1
	}
	return 0
}

func sCtrUpdate(c uint8, taken bool, max uint8) uint8 {
	if taken {
		return satUp(c, max)
	}
	return satDown(c)
}

// ---- structure lookups ----------------------------------------------------

func (s *structPredictor) ubtbLookup(pc uint64) (hit bool, e sUbtbEntry) {
	bank := int((pc >> 4) & 3)
	idx := int((pc >> 6) & (sUbtbDepth - 1))
	e = s.ubtb[bank][idx]
	if !e.valid || e.tag != (pc>>12)&((1<<27)-1) || e.off != uint8((pc>>1)&7) {
		return false, e
	}
	return true, e
}

func (s *structPredictor) fjLookup(pc uint64) (bool, uint64) {
	if !s.cfg.fj {
		return false, 0
	}
	blk := pc >> 4
	off := uint8((pc >> 1) & 7)
	for i := range s.fj {
		e := &s.fj[i]
		if e.valid && e.blk == blk && e.off == off {
			return true, e.target
		}
	}
	return false, 0
}

func (s *structPredictor) btbLookup(pc uint64) (wayOK bool, way int, slotTarget uint64, slotOK bool) {
	bank := int((pc >> 4) & 3)
	set := int((pc >> 6) & (sBtbSets - 1))
	tag := (pc >> 15) & ((1 << 24) - 1)
	off := uint8((pc >> 1) & 7)
	way = -1
	for w := range sBtbWays {
		e := &s.btb[bank][set][w]
		if e.valid && e.tag == tag {
			way = w
			break
		}
	}
	if way < 0 {
		return false, 0, 0, false
	}
	for k := range 2 {
		sl := &s.btb[bank][set][way].slot[k]
		if sl.valid && sl.off == off {
			return true, way, sl.target, true
		}
	}
	return true, way, 0, false
}

func (s *structPredictor) itLookup(pc uint64) (tbl int, target uint64) {
	bank := int((pc >> 4) & 3)
	for t := sItTabs - 1; t >= 0; t-- {
		fold := foldBits(s.ih, sItHist[t], 8)
		idx := sItIdx(pc, fold)
		tag := sItTag(pc, fold)
		if s.itt[t][bank][idx].tag == tag {
			return t + 1, s.itt[t][bank][idx].target
		}
	}
	return 0, 0
}

func (s *structPredictor) tagMask() uint64 {
	if s.cfg.wideTag {
		return (1 << 12) - 1
	}
	return (1 << 10) - 1
}

func (s *structPredictor) tageIdxTag(pc uint64, fold uint64) (int, uint16) {
	if s.cfg.flatTage {
		// One 2048-entry array per table shared by every block.  The RTL banks
		// the array by pc[5:4], which pins each 16 B block to 512 entries.
		h := mix(pc) ^ fold*0x9e3779b97f4a7c15
		b := int(h>>9) & 3
		idx := int(h) & (sTageIdxN - 1)
		t := uint16((mix(pc^(fold*0x517cc1b727220a95)) >> 20) & s.tagMask())
		return b*sTageIdxN + idx, t
	}
	if s.cfg.pcIndex {
		// Per-instruction variant: fold the low block bits into the set and
		// the tag so branches in one 16 B block do not share an entry.
		idx := int((pc>>6)^(pc>>2)) & (sTageIdxN - 1)
		idx ^= int(fold&(sTageIdxN-1)) ^ int((fold>>9)&1)*int(sTageIdxN-1)
		f := foldBits((pc>>4)&((1<<35)-1), 35, 10)
		t := f ^ ((fold >> 5) & 0x1f) ^ ((fold & 0x1f) << 5)
		return bank(pc)*sTageIdxN + idx, uint16(t) & uint16(s.tagMask())
	}
	return bank(pc)*sTageIdxN + sTageIdx(pc, bank(pc), fold), sTageTag(pc, fold) & uint16(s.tagMask())
}

func (s *structPredictor) t0Index(pc uint64) int {
	if s.cfg.pcIndex {
		return int((pc>>4)^(pc>>1)) & (sT0IdxN - 1)
	}
	return int((pc >> 4) & (sT0IdxN - 1))
}

// tagePredict reads the ladder and returns the direction plus the metadata the
// update needs (the entry states the read actually observed).
func (s *structPredictor) tagePredict(pc uint64) (taken bool, m sMeta) {
	m.valid = true
	bank := int((pc >> 4) & 3)
	provIdx := [sTageTabs]int{}
	for t := sTageTabs - 1; t >= 0; t-- {
		m.fold[t] = uint16(foldBits(s.ghr.w[0], sTageHist[t], 10))
		if s.cfg.t0Only {
			continue
		}
		if sTageHist[t] > 64 {
			// Histories are <= 64 in the shipped ladder; the second word is
			// only reachable if the ladder grows.
			m.fold[t] = uint16(s.ghr.fold(sTageHist[t], 10))
		}
		f := uint64(m.fold[t])
		pIdx, tag := s.tageIdxTag(pc, f)
		provIdx[t] = pIdx
		e := &s.tage[t][pIdx]
		if e.tag != tag {
			continue
		}
		if m.provider == 0 {
			m.provider = uint8(t + 1)
			m.provCtr = e.ctr
			m.provU = e.use
		} else if m.alt == 0 {
			m.alt = uint8(t + 1)
			m.altCtr = e.ctr
		}
	}
	m.t0Ctr = s.t0[bank][s.t0Index(pc)]
	if m.provider == 0 {
		taken = m.t0Ctr >= 2
	} else {
		taken = m.provCtr >= 4
	}
	return taken, m
}

// ---- prediction -----------------------------------------------------------

// sPredict answers one control-flow instruction and captures the metadata for
// training.  F1 tables (uBTB/FastJump) are read for every branch; the F3
// structures are read as well even in F1-only mode because the RTL reads them
// and trains them -- they are simply not consumed.
func (s *structPredictor) sPredict(pc uint64, in isa.Inst) prediction {
	p := prediction{smeta: sMeta{}, structPred: true}
	// F1 fast path.
	uhit, ue := s.ubtbLookup(pc)
	fhit, ftgt := s.fjLookup(pc)
	f1Taken := uhit || fhit
	f1Target := uint64(0)
	if uhit {
		f1Target = ue.target
	} else if fhit {
		f1Target = ftgt
	}
	// F3 structures (read regardless of whether they are consumed).
	wayOK, way, slotTarget, slotOK := s.btbLookup(pc)
	itbl, itTarget := s.itLookup(pc)
	isCond := in.Class == isa.ClassBranch
	var tTaken bool
	var tm sMeta
	if isCond {
		tTaken, tm = s.tagePredict(pc)
		s.nCond++
		if tm.provider == 0 {
			s.nTageT0++
		} else {
			s.nTageProv++
		}
	}
	if uhit {
		s.nUbtbHit++
	}
	if wayOK {
		s.nBtbHit++
	}
	if itbl != 0 {
		s.nItHit++
	}
	tm.itbl = uint8(itbl)
	tm.btbWay = uint8(way)
	tm.btbWayOK = wayOK
	if s.cfg.metaMode == sMetaZero {
		// Pre-I-25 wiring: the metadata channel exists but carries zeros.
		tm = sMeta{valid: true, btbWayOK: false}
	} else if s.cfg.metaMode == sMetaStale {
		// Channel not wired at all: no prediction-time field reaches E1, so
		// neither TAGE nor the BTB-way hint can be trained.
		tm = sMeta{}
	}

	if s.cfg.path == sPathF1 {
		p.taken = f1Taken
		if p.taken {
			p.target = f1Target
		}
	} else {
		switch in.Class {
		case isa.ClassBranch:
			p.taken = tTaken
			if p.taken {
				if slotOK {
					p.target = slotTarget
				} else {
					p.target = f1Target
				}
			}
		case isa.ClassJal:
			p.taken = true
			if slotOK {
				p.target = slotTarget
			} else {
				p.target = f1Target
			}
		case isa.ClassJalr:
			p.taken = true
			ret := in.Rd == 0 && (in.Rs1 == 1 || in.Rs1 == 5) && in.Imm == 0
			switch {
			case ret:
				if n := len(s.ras); n > 0 {
					p.target = s.ras[n-1]
				}
			case itbl != 0:
				p.target = itTarget
			case slotOK:
				p.target = slotTarget
			default:
				p.target = f1Target
			}
		}
	}
	// BTB LRU: a read hit makes the other way the victim (openpif_btb).
	if wayOK {
		s.lru[bank(pc)][set(pc)] = way == 0
	}
	p.smeta = tm
	if s.cfg.ghrSpec && isCond {
		p.sghr = s.ghr
		s.ghr.push(p.taken)
	}
	if s.cfg.rasSpec {
		switch in.Class {
		case isa.ClassJal, isa.ClassJalr:
			// Snapshot before the speculative action (the redirect restores it
			// and then applies the actual action once).
			copy(p.sras[:], s.ras)
			p.srasN = len(s.ras)
			isRet := in.Class == isa.ClassJalr && in.Rd == 0 && (in.Rs1 == 1 || in.Rs1 == 5) && in.Imm == 0
			if isRet {
				if n := len(s.ras); n > 0 {
					s.ras = s.ras[:n-1]
				}
			} else if in.Rd == 1 {
				s.rasPush(pc + uint64(in.Len))
			}
		}
	}
	return p
}

func bank(pc uint64) int { return int((pc >> 4) & 3) }
func set(pc uint64) int  { return int((pc >> 6) & (sBtbSets - 1)) }

// ---- training -------------------------------------------------------------

var _ = isa.Inst{}

// sUpdate trains the structures with the resolved outcome.  mispred restores
// the pre-branch history (RTL restore priority over the same-cycle update).
func (s *structPredictor) sUpdate(pc uint64, in isa.Inst, p prediction, actualTaken bool, actualTarget uint64, mispred bool) {
	oldGhr := s.ghr
	oldIh := s.ih

	takenBranch := in.Class == isa.ClassBranch
	isRet := in.Class == isa.ClassJalr && in.Rd == 0 && (in.Rs1 == 1 || in.Rs1 == 5) && in.Imm == 0
	isCall := (in.Class == isa.ClassJal || in.Class == isa.ClassJalr) && in.Rd == 1

	// TAGE direction training (conditional branches only).
	if takenBranch {
		s.tageUpdate(pc, p.smeta, actualTaken)
		// GHR: conditional branches only, newest at bit 0; restore wins.
		if s.cfg.ghrSpec {
			// The prediction already shifted in its guess.  On a redirect
			// restore to the pre-branch state and then insert the actual
			// outcome, so the history is both non-speculative and complete.
			if mispred {
				s.ghr = p.sghr
				s.ghr.push(actualTaken)
			}
		} else if !mispred || s.cfg.histFix {
			s.ghr.push(actualTaken)
		} else {
			s.ghr = oldGhr
		}
	}

	// Indirect history: JALR (including RET), pushed from the actual target's
	// low-bit hash, restored on redirect.
	if in.Class == isa.ClassJalr {
		if !mispred || s.cfg.histFix {
			s.ih = ((s.ih << 6) | sHash6(actualTarget>>1)) & ((1 << sIhBits) - 1)
		} else {
			s.ih = oldIh
		}
	}

	if actualTaken {
		s.ubtbUpdate(pc, in, actualTarget, isRet)
		if in.Class != isa.ClassBranch {
			s.fjUpdate(pc, actualTarget)
		}
		s.btbUpdate(pc, in, actualTarget, isRet, p.smeta)
	}
	// ITTAGE writes only when the JALR target prediction differed.
	if in.Class == isa.ClassJalr && !isRet {
		if p.target != actualTarget {
			s.itUpdate(pc, p.smeta.itbl, actualTarget)
		}
	}
	// RAS: speculative mode applies the action at prediction and repairs it
	// here; the RTL mode follows actual call/ret at resolution (E1+1) and is
	// suppressed when the branch itself mispredicts.
	if s.cfg.rasSpec {
		if mispred && (in.Class == isa.ClassJal || in.Class == isa.ClassJalr) {
			n := p.srasN
			if n > cap(s.ras) {
				n = cap(s.ras)
			}
			s.ras = s.ras[:n]
			copy(s.ras, p.sras[:n])
			if isCall {
				s.rasPush(pc + uint64(in.Len))
			} else if isRet && n > 0 {
				s.ras = s.ras[:n-1]
			}
		}
	} else if !mispred && (isCall || isRet) {
		if isCall {
			s.rasPush(pc + uint64(in.Len))
		} else if n := len(s.ras); n > 0 {
			s.ras = s.ras[:n-1]
		}
	}
}

func (s *structPredictor) tageUpdate(pc uint64, m sMeta, actual bool) {
	if s.cfg.metaMode == sMetaStale || !m.valid {
		return
	}
	if s.cfg.fullTage {
		s.tageUpdateFull(pc, m, actual)
		return
	}
	bk := bank(pc)
	t0idx := s.t0Index(pc)
	t0Pred := m.t0Ctr >= 2

	if s.cfg.t0Always {
		s.t0[bk][t0idx] = sCtrUpdate(m.t0Ctr, actual, 3)
	}
	if m.provider == 0 {
		s.t0[bk][t0idx] = sCtrUpdate(m.t0Ctr, actual, 3)
		if t0Pred != actual {
			s.tageAlloc(pc, bk, 1, m, actual)
		}
		return
	}
	f := uint64(m.fold[m.provider-1])
	idx, tag := s.tageIdxTag(pc, f)
	provPred := m.provCtr >= 4
	var u bool
	if provPred == actual {
		u = m.provU
	} else {
		altPred := t0Pred
		if m.alt != 0 {
			altPred = m.altCtr >= 4
		}
		u = altPred == actual
	}
	// Blind write: the RTL has no read port for read-modify-write, so the
	// entry is rewritten with the prediction-time tag even if it changed.
	s.tage[m.provider-1][idx] = sTagEntry{
		tag: tag, ctr: sCtrUpdate(m.provCtr, actual, 7), use: u,
	}
	if provPred != actual && !m.provU && int(m.provider) < sTageTabs {
		s.tageAlloc(pc, bk, int(m.provider)+1, m, actual)
	}
}

// tageAlloc blind-writes one entry in table `tbl` (1..4), exactly one table
// longer than the provider; the RTL does not search for a free entry.
// tageUpdateFull is the fuller TAGE training FSM: T0 is trained on every
// conditional branch, the alternative is trained while the provider sits on
// the decision boundary, and a misprediction allocates into the first
// non-useful entry of a longer table (clearing usefulness on the way).  It is
// the feature set the score needs; it costs a read port and the alt-training
// write, which the shipped RTL does not have.
func (s *structPredictor) tageUpdateFull(pc uint64, m sMeta, actual bool) {
	bk := bank(pc)
	t0idx := s.t0Index(pc)
	s.t0[bk][t0idx] = sCtrUpdate(m.t0Ctr, actual, 3)
	provPred := m.t0Ctr >= 2
	if m.provider == 0 {
		if provPred != actual {
			s.tageFullAlloc(pc, 1, m, actual)
		}
		return
	}
	f := uint64(m.fold[m.provider-1])
	idx, tag := s.tageIdxTag(pc, f)
	provPred = m.provCtr >= 4
	e := &s.tage[m.provider-1][idx]
	e.tag = tag
	e.ctr = sCtrUpdate(m.provCtr, actual, 7)
	e.use = provPred == actual
	if m.alt != 0 && m.provCtr >= 3 && m.provCtr <= 5 {
		af := uint64(m.fold[m.alt-1])
		ai, at := s.tageIdxTag(pc, af)
		ae := &s.tage[m.alt-1][ai]
		ae.tag = at
		ae.ctr = sCtrUpdate(m.altCtr, actual, 7)
	}
	if provPred != actual {
		s.tageFullAlloc(pc, int(m.provider)+1, m, actual)
	}
}

func (s *structPredictor) tageFullAlloc(pc uint64, start int, m sMeta, actual bool) {
	for tbl := start; tbl <= sTageTabs; tbl++ {
		f := uint64(m.fold[tbl-1])
		idx, tag := s.tageIdxTag(pc, f)
		e := &s.tage[tbl-1][idx]
		if e.tag == tag {
			e.ctr = sCtrUpdate(e.ctr, actual, 7)
			return
		}
		if !e.use {
			ctr := uint8(3)
			if actual {
				ctr = 4
			}
			*e = sTagEntry{tag: tag, ctr: ctr}
			s.nAlloc++
			return
		}
		e.use = false
	}
}

func (s *structPredictor) tageAlloc(pc uint64, bk, tbl int, m sMeta, actual bool) {
	if s.cfg.t0Only {
		return
	}
	if tbl < 1 || tbl > sTageTabs {
		return
	}
	f := uint64(m.fold[tbl-1])
	idx, tag := s.tageIdxTag(pc, f)
	ctr := uint8(3)
	if actual {
		ctr = 4
	}
	s.tage[tbl-1][idx] = sTagEntry{tag: tag, ctr: ctr}
	s.nAlloc++
}

func (s *structPredictor) ubtbUpdate(pc uint64, in isa.Inst, target uint64, isRet bool) {
	b := bank(pc)
	idx := int((pc >> 6) & (sUbtbDepth - 1))
	var bt uint8
	switch {
	case in.Class == isa.ClassBranch:
		bt = 0
	case in.Class == isa.ClassJal:
		bt = 1
	case isRet:
		bt = 3
	default:
		bt = 2
	}
	s.ubtb[b][idx] = sUbtbEntry{
		valid: true, tag: (pc >> 12) & ((1 << 27) - 1),
		target: target, btype: bt, off: uint8((pc >> 1) & 7),
	}
}

func (s *structPredictor) fjUpdate(pc uint64, target uint64) {
	if !s.cfg.fj {
		return
	}
	blk := pc >> 4
	off := uint8((pc >> 1) & 7)
	for i := range s.fj {
		if s.fj[i].valid && s.fj[i].blk == blk {
			s.fj[i].off, s.fj[i].target = off, target
			return
		}
	}
	for i := range s.fj {
		if !s.fj[i].valid {
			s.fj[i] = sFjEntry{valid: true, blk: blk, off: off, target: target}
			return
		}
	}
	i := s.fjRR % sFjEntries
	s.fjRR++
	s.fj[i] = sFjEntry{valid: true, blk: blk, off: off, target: target}
}

func (s *structPredictor) btbUpdate(pc uint64, in isa.Inst, target uint64, isRet bool, m sMeta) {
	b, st := bank(pc), set(pc)
	w := 0
	if m.btbWayOK {
		w = int(m.btbWay) & 1
	}
	var bt uint8
	switch {
	case in.Class == isa.ClassBranch:
		bt = 0
	case in.Class == isa.ClassJal:
		bt = 1
	case isRet:
		bt = 3
	default:
		bt = 2
	}
	e := &s.btb[b][st][w]
	if !e.valid || e.tag != (pc>>15)&((1<<24)-1) {
		e.valid = true
		e.tag = (pc >> 15) & ((1 << 24) - 1)
		e.slot[0], e.slot[1] = sBtbSlot{}, sBtbSlot{}
	}
	off := uint8((pc >> 1) & 7)
	ns := sBtbSlot{
		valid: true, off: off, target: target,
		cond: in.Class == isa.ClassBranch, btype: bt,
	}
	if s.cfg.btb2 {
		// Keep the other taken branch of the block: update the matching slot
		// or install into the free one (the RTL rebuilds slot0 and drops
		// slot1 on every write, so a block with two taken branches thrashes).
		if e.slot[0].valid && e.slot[0].off == off {
			e.slot[0] = ns
		} else if e.slot[1].valid && e.slot[1].off == off {
			e.slot[1] = ns
		} else if !e.slot[0].valid {
			e.slot[0] = ns
		} else if !e.slot[1].valid {
			e.slot[1] = ns
		} else if off < e.slot[1].off {
			e.slot[1] = ns
		} else {
			e.slot[0] = ns
		}
		if e.slot[1].valid && e.slot[0].off > e.slot[1].off {
			e.slot[0], e.slot[1] = e.slot[1], e.slot[0]
		}
	} else {
		e.slot[0] = ns
		e.slot[1] = sBtbSlot{}
	}
	s.lru[b][st] = w == 0
}

func (s *structPredictor) itUpdate(pc uint64, itbl uint8, target uint64) {
	t := int(itbl) - 1
	if itbl == 0 {
		t = 0
	}
	if t < 0 || t >= sItTabs {
		return
	}
	fold := foldBits(s.ih, sItHist[t], 8)
	idx := sItIdx(pc, fold)
	s.itt[t][bank(pc)][idx] = sItEntry{tag: sItTag(pc, fold), target: target}
}

func (s *structPredictor) rasPush(v uint64) {
	if len(s.ras) == sRasMax {
		copy(s.ras, s.ras[1:])
		s.ras = s.ras[:len(s.ras)-1]
	}
	s.ras = append(s.ras, v)
}
