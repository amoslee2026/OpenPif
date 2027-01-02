package core

import (
	"openpif/modelv2/cfg"
	"openpif/modelv2/isa"
)

type btbEntry struct {
	valid  bool
	tag    uint64
	target uint64
}

type ittageEntry struct {
	valid  bool
	tag    uint64
	target uint64
}

// prediction is the BPU's answer for one control-flow instruction.  predHist
// is the global history the direction decision was made with, kept so retire
// updates hit the same entries.
type prediction struct {
	taken    bool
	target   uint64
	predHist ghr
	th       tagePred // TAGE-SC-L direction decision and its SC state
	// Structural path (cfg.PredPath != PredIdeal): metadata snapshot for the
	// program-order training stream.
	structPred bool
	smeta      sMeta
	// sghr is the pre-prediction GHR for the speculative-history mode, so a
	// redirect can restore to it before re-inserting the actual outcome.
	sghr ghr
	// sras is the pre-prediction RAS (speculative-RAS mode) for repair.
	sras  [sRasMax]uint64
	srasN int
}

// bpu implements the branch prediction structures: a 12-table TAGE-SC-L
// approximation (OPENPIF) or a 64 Kb bi-mode predictor (OpenPif calibration),
// a 2-way BTB plus optional uBTB, a 256-entry ITTAGE for indirect targets and
// a RAS.  Direction history and the RAS are updated speculatively at
// prediction time; a branch checkpoint snapshots both for redirect repair.
type bpu struct {
	mode       cfg.Predictor
	btbEntries int
	ubtb       []btbEntry
	btb        [][2]btbEntry
	ittage     []ittageEntry

	// bi-mode: 16384x2 (bias predictor) + 8192x2 (history predictor) +
	// 8192x2 (selector) = 64 Kb total, as in the OpenPif manual (§7.2.4).
	bmT     []uint8
	bmN     []uint8
	chooser []uint8
	bhist   int

	// TAGE
	tg *tage
	// sp is the RTL-faithful structural predictor; nil selects the idealized
	// tage ladder above (golden regression preset).
	sp *structPredictor

	hist ghr
	ras  []uint64

	// statistics
	preds, predTaken, predMiss uint64
}

func newBPU(c cfg.Config) *bpu {
	b := &bpu{mode: c.Predictor, btbEntries: c.BTBEntries}
	if c.UBTBEntries > 0 {
		b.ubtb = make([]btbEntry, c.UBTBEntries)
	}
	sets := c.BTBEntries / 2
	if sets < 1 {
		sets = 1
	}
	b.btb = make([][2]btbEntry, sets)
	if c.IttageEntries > 0 {
		b.ittage = make([]ittageEntry, c.IttageEntries)
	}
	if c.Predictor == cfg.PredictorBimode {
		b.bmT = make([]uint8, 16384)
		b.bmN = make([]uint8, 8192)
		b.chooser = make([]uint8, 8192)
		b.bhist = c.BimodeHist
	} else if c.PredPath == cfg.PredIdeal {
		b.tg = newTage(c.TageTables)
	} else {
		b.sp = newStructPredictor(c.PredPath == cfg.PredStructF1,
			c.PredMeta == cfg.PredMetaZero, c.PredMeta == cfg.PredMetaStale,
			c.FastJump, c.PredHistFix)
		b.sp.cfg.pcIndex = c.PredTagePC
		b.sp.cfg.t0Always = c.PredT0Always
		b.sp.cfg.fullTage = c.PredTageFull
		b.sp.cfg.btb2 = c.PredBtbTwoSlot
		b.sp.cfg.ghrSpec = c.PredGhrSpec
		b.sp.cfg.rasSpec = c.PredRasSpec
	}
	if c.RasEntries > 0 {
		b.ras = make([]uint64, 0, c.RasEntries)
	}
	return b
}

func mix(h uint64) uint64 {
	h ^= h >> 33
	h *= 0xff51afd7ed558ccd
	h ^= h >> 33
	return h
}

func ctrUpdate(c uint8, taken bool, max uint8) uint8 {
	if taken {
		if c < max {
			return c + 1
		}
		return c
	}
	if c > 0 {
		return c - 1
	}
	return c
}

// predict is called once per control-flow instruction at decode time and applies
// the speculative history/RAS effects.
func (b *bpu) predict(pc uint64, in isa.Inst) prediction {
	b.preds++
	if b.sp != nil {
		return b.sp.sPredict(pc, in)
	}
	p := prediction{predHist: b.hist, th: tagePred{provider: -1, alt: -1}}
	switch in.Class {
	case isa.ClassBranch:
		p.th = b.dirPredict(pc)
		if p.th.taken {
			if t, ok := b.lookupTarget(pc); ok {
				p.taken, p.target = true, t
			}
		}
	case isa.ClassJal:
		p.taken, p.target = true, pc+uint64(in.Imm)
		if in.Rd == 1 {
			b.rasPush(pc + uint64(in.Len))
		}
	case isa.ClassJalr:
		if in.Rd == 0 && (in.Rs1 == 1 || in.Rs1 == 5) && in.Imm == 0 {
			if n := len(b.ras); n > 0 {
				p.taken, p.target = true, b.ras[n-1]
				b.ras = b.ras[:n-1]
			} else {
				p.taken, p.target = true, 0
			}
		} else if t, ok := b.lookupIndirect(pc); ok {
			p.taken, p.target = true, t
		} else {
			p.taken, p.target = true, 0
		}
		if in.Rd == 1 {
			b.rasPush(pc + uint64(in.Len))
		}
	}
	if p.taken {
		b.predTaken++
	}
	// The GHR records what the frontend actually did: a taken direction with
	// no BTB target still fetched the fall-through path.
	b.hist.push(p.taken)
	return p
}

// dirPredict answers a conditional branch.
func (b *bpu) dirPredict(pc uint64) tagePred {
	if b.mode == cfg.PredictorBimode {
		i0 := int(mix(pc)>>4) & 16383
		i1 := int(mix(pc^b.hist.fold(b.bhist, 10))) & 8191
		if b.chooser[i0&8191] >= 2 {
			return tagePred{taken: b.bmT[i0] >= 2, provider: 1, alt: 0, ctr: b.bmT[i0]}
		}
		return tagePred{taken: b.bmN[i1] >= 2, provider: 0, alt: 1, ctr: b.bmN[i1]}
	}
	return b.tg.dirPredict(pc, &b.hist)
}

func (b *bpu) rasPush(v uint64) {
	if cap(b.ras) == 0 {
		return
	}
	if len(b.ras) == cap(b.ras) {
		copy(b.ras, b.ras[1:])
		b.ras = b.ras[:len(b.ras)-1]
	}
	b.ras = append(b.ras, v)
}

func (b *bpu) lookupTarget(pc uint64) (uint64, bool) {
	if len(b.ubtb) > 0 {
		e := b.ubtb[int(mix(pc)>>8)&(len(b.ubtb)-1)]
		if e.valid && e.tag == pc {
			return e.target, true
		}
	}
	set := int((mix(pc) >> 8) % uint64(len(b.btb)))
	for w := range b.btb[set] {
		e := &b.btb[set][w]
		if e.valid && e.tag == pc {
			return e.target, true
		}
	}
	return 0, false
}

func (b *bpu) lookupIndirect(pc uint64) (uint64, bool) {
	if len(b.ittage) == 0 {
		return 0, false
	}
	e := &b.ittage[int(mix(pc)>>6)%len(b.ittage)]
	if e.valid && e.tag == pc {
		return e.target, true
	}
	return 0, false
}

// update trains direction/target structures at retire, in program order.
// mispred is the E1 resolve result and lets the structural path apply the
// RTL's restore-over-update priority to the history registers.
func (b *bpu) update(pc uint64, in isa.Inst, pred prediction, actualTaken bool, actualTarget uint64, mispred bool) {
	if b.sp != nil {
		b.sp.sUpdate(pc, in, pred, actualTaken, actualTarget, mispred)
		return
	}
	hist := pred.predHist
	if b.mode == cfg.PredictorBimode {
		i0 := int(mix(pc)>>4) & 16383
		i1 := int(mix(pc^hist.fold(b.bhist, 10))) & 8191
		c0 := b.bmT[i0] >= 2
		c1 := b.bmN[i1] >= 2
		b.bmT[i0] = ctrUpdate(b.bmT[i0], actualTaken, 3)
		b.bmN[i1] = ctrUpdate(b.bmN[i1], actualTaken, 3)
		si := i0 & 8191
		if c0 != c1 {
			if c0 == actualTaken {
				b.chooser[si] = ctrUpdate(b.chooser[si], true, 3)
			} else {
				b.chooser[si] = ctrUpdate(b.chooser[si], false, 3)
			}
		}
	} else if in.Class == isa.ClassBranch {
		b.tg.update(pc, &hist, &pred.th, actualTaken)
	}
	if actualTaken && (in.Class == isa.ClassBranch || in.Class == isa.ClassJal) {
		b.updateTarget(pc, actualTarget)
	}
	if in.Class == isa.ClassJalr && len(b.ittage) > 0 {
		if !(in.Rd == 0 && (in.Rs1 == 1 || in.Rs1 == 5) && in.Imm == 0) {
			e := &b.ittage[int(mix(pc)>>6)%len(b.ittage)]
			e.valid, e.tag, e.target = true, pc, actualTarget
		}
	}
}

func (b *bpu) updateTarget(pc, target uint64) {
	if len(b.ubtb) > 0 {
		i := int(mix(pc)>>8) & (len(b.ubtb) - 1)
		b.ubtb[i] = btbEntry{valid: true, tag: pc, target: target}
	}
	set := int((mix(pc) >> 8) % uint64(len(b.btb)))
	victim := 0
	for w := range b.btb[set] {
		e := &b.btb[set][w]
		if e.valid && e.tag == pc {
			e.target = target
			return
		}
		if !e.valid {
			victim = w
			break
		}
	}
	b.btb[set][victim] = btbEntry{valid: true, tag: pc, target: target}
}

func b2u(v bool) uint64 {
	if v {
		return 1
	}
	return 0
}

// bpuSnapshot captures the speculative BPU state needed to repair a redirect.
type bpuSnapshot struct {
	hist ghr
	ras  []uint64
	// structural predictor state (speculative GHR/RAS).
	sghr  ghr
	sras  [sRasMax]uint64
	srasN int
	useS  bool
}

func (b *bpu) snapshot() bpuSnapshot {
	s := bpuSnapshot{hist: b.hist}
	if len(b.ras) > 0 {
		s.ras = append([]uint64(nil), b.ras...)
	}
	if b.sp != nil {
		s.useS = true
		s.sghr = b.sp.ghr
		s.srasN = len(b.sp.ras)
		copy(s.sras[:], b.sp.ras)
	}
	return s
}

func (b *bpu) restore(s bpuSnapshot) {
	b.hist = s.hist
	b.ras = b.ras[:0]
	b.ras = append(b.ras, s.ras...)
	if s.useS && b.sp != nil {
		b.sp.ghr = s.sghr
		b.sp.ras = b.sp.ras[:s.srasN]
		copy(b.sp.ras, s.sras[:s.srasN])
	}
}
