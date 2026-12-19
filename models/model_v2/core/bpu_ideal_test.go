package core

// Predictor-quality harness: replays the reference CoreMark trace through the
// BPU with golden branch history and compares it against information-theoretic
// reference points for the same trace.
//
//	(a) per-PC majority vote — no history, the static-bias bound;
//	(c) exact multi-level (PC, global-history) oracle with unbounded capacity —
//	    the ideal-history floor this trace admits, both as an exact majority
//	    and as saturating 2-/3-bit counters (the realizable perfect-index
//	    variant).
//
// The gap between (c) and the implemented predictor is the part of the
// mispredict rate that predictor work can still remove; the gap between (a)
// and (c) is what history buys.

import (
	"fmt"
	"sort"
	"testing"

	"openpif/modelv2/isa"
)

// orHist is a 256-bit branch history used by the oracle; bit 0 is most recent.
type orHist [10]uint64

func (h *orHist) push(t bool) {
	c := uint64(0)
	if t {
		c = 1
	}
	for i := range h {
		n := h[i] >> 63
		h[i] = h[i]<<1 | c
		c = n
	}
}

func (h orHist) trunc(n int) orHist {
	var o orHist
	full := n / 64
	rem := n % 64
	for i := 0; i < full && i < len(h); i++ {
		o[i] = h[i]
	}
	if full < len(h) && rem > 0 {
		o[full] = h[full] & (1<<uint(rem) - 1)
	}
	return o
}

// fold XOR-folds the most recent n bits into width bits.
func (h orHist) fold(n, width int) uint64 {
	var v uint64
	for off := 0; off < n; off += width {
		w := off >> 6
		s := uint(off & 63)
		c := h[w] >> s
		if s > 0 && w+1 < len(h) {
			c |= h[w+1] << (64 - s)
		}
		if left := n - off; left < width {
			c &= 1<<uint(left) - 1
		}
		v ^= c
	}
	return v & (1<<uint(width) - 1)
}

type orKey struct {
	pc uint64
	h  orHist
}

type orCnt struct{ t, n int }

type branchRun struct {
	pc     uint64
	target uint64
	taken  bool
	hist   orHist
}

func condBranches(tr []Op) []branchRun {
	out := make([]branchRun, 0, len(tr)/6)
	var h orHist
	for i := range tr {
		if tr[i].Inst.Class != isa.ClassBranch {
			continue
		}
		out = append(out, branchRun{pc: tr[i].PC, target: tr[i].NextPC, taken: tr[i].Taken, hist: h})
		h.push(tr[i].Taken)
	}
	return out
}

// oracleLevels is the geometric history ladder the exact oracle searches.
var oracleLevels = []int{4, 8, 12, 16, 24, 32, 48, 64, 96, 128, 192, 256}

// exactOracle replays brs with unbounded per-(PC,hist) counters and predicts
// with the longest matching level that has at least one prior observation,
// falling back to the per-PC majority.  It returns the total mispredicts and
// the per-branch-run miss flags.
func exactOracle(brs []branchRun) (int, []bool) {
	type cnt = orCnt
	tabs := make([]map[orKey]*cnt, len(oracleLevels))
	for i := range tabs {
		tabs[i] = map[orKey]*cnt{}
	}
	pc := map[uint64]*cnt{}
	miss := make([]bool, len(brs))
	total := 0
	for k := range brs {
		b := &brs[k]
		dec := false
		for li := len(oracleLevels) - 1; li >= 0; li-- {
			kk := orKey{pc: b.pc, h: b.hist.trunc(oracleLevels[li])}
			if c := tabs[li][kk]; c != nil && c.n > 0 {
				dec = c.t*2 >= c.n
				break
			}
		}
		if c := pc[b.pc]; c != nil && c.n > 0 {
			// Historical key always wins; the PC bias only covers cold keys.
			if _, ok := longestSeen(tabs, b); !ok {
				dec = c.t*2 >= c.n
			}
		}
		if dec != b.taken {
			miss[k] = true
			total++
		}
		for li := range oracleLevels {
			kk := orKey{pc: b.pc, h: b.hist.trunc(oracleLevels[li])}
			c := tabs[li][kk]
			if c == nil {
				c = &cnt{}
				tabs[li][kk] = c
			}
			c.n++
			if b.taken {
				c.t++
			}
		}
		c := pc[b.pc]
		if c == nil {
			c = &cnt{}
			pc[b.pc] = c
		}
		c.n++
		if b.taken {
			c.t++
		}
	}
	return total, miss
}

func longestSeen(tabs []map[orKey]*orCnt, b *branchRun) (int, bool) {
	for li := len(oracleLevels) - 1; li >= 0; li-- {
		if c := tabs[li][orKey{pc: b.pc, h: b.hist.trunc(oracleLevels[li])}]; c != nil && c.n > 0 {
			return li, true
		}
	}
	return 0, false
}

// replayPredictor runs the configured BPU over brs with golden history and
// returns the mispredict flags (direction only).
func replayPredictor(brs []branchRun) []bool {
	b := newBPU(idealTAGEConfig())
	in := isa.Inst{Class: isa.ClassBranch, Len: 4}
	miss := make([]bool, len(brs))
	for k := range brs {
		b.hist = ghr{}
		b.hist = toGHR(brs[k].hist)
		p := b.predict(brs[k].pc, in)
		if p.taken != brs[k].taken {
			miss[k] = true
		}
		b.update(brs[k].pc, in, p, brs[k].taken, brs[k].target, p.taken != brs[k].taken)
	}
	return miss
}

func toGHR(h orHist) ghr {
	var g ghr
	for i := 0; i < len(g.w) && i < len(h); i++ {
		g.w[i] = h[i]
	}
	return g
}

type pcStat struct {
	pc        uint64
	n, taken  int
	predMiss  int
	idealMiss int
	majorMiss int
}

func TestBPUIdealHistory(t *testing.T) {
	tr := loadCoreMark(t)
	brs := condBranches(tr)
	n := len(brs)
	if n == 0 {
		t.Skip("empty trace")
	}
	pcStatMap := map[uint64]*pcStat{}
	for k := range brs {
		s := pcStatMap[brs[k].pc]
		if s == nil {
			s = &pcStat{pc: brs[k].pc}
			pcStatMap[brs[k].pc] = s
		}
		s.n++
		if brs[k].taken {
			s.taken++
		}
	}
	major := 0
	for _, s := range pcStatMap {
		m := s.taken
		if s.n-s.taken < m {
			m = s.n - s.taken
		}
		s.majorMiss = m
		major += m
	}
	ideal, idealMiss := exactOracle(brs)
	pred := replayPredictor(brs)
	predTotal := 0
	for k := range brs {
		if pred[k] {
			predTotal++
			pcStatMap[brs[k].pc].predMiss++
		}
		if idealMiss[k] {
			pcStatMap[brs[k].pc].idealMiss++
		}
	}
	fmt.Printf("branches=%d  (a) per-PC majority=%d (%.2f%%)  (c) exact multi-level=%d (%.2f%%)  predictor=%d (%.2f%%)\n",
		n, major, 100*float64(major)/float64(n), ideal, 100*float64(ideal)/float64(n),
		predTotal, 100*float64(predTotal)/float64(n))
	var rows []*pcStat
	for _, s := range pcStatMap {
		rows = append(rows, s)
	}
	sort.Slice(rows, func(i, j int) bool { return rows[i].predMiss > rows[j].predMiss })
	fmt.Printf("per-PC: pc n taken pred_miss ideal_miss pc_majority_miss\n")
	for i := range rows {
		if i >= 20 {
			break
		}
		s := rows[i]
		fmt.Printf("  0x%x n=%d taken=%d pred=%d ideal=%d maj=%d\n", s.pc, s.n, s.taken, s.predMiss, s.idealMiss, s.majorMiss)
	}
	// class accounting: crc16 window and near-coin-flip branches
	var crcPred, crcIdeal, crcN, flipPred, flipIdeal, flipN int
	for _, s := range rows {
		inCRC := s.pc >= 0x80002f00 && s.pc < 0x80003100
		r := float64(s.taken) / float64(s.n)
		if r > 0.5 {
			r = 1 - r
		}
		if inCRC {
			crcPred += s.predMiss
			crcIdeal += s.idealMiss
			crcN += s.n
		} else if r >= 0.4 {
			flipPred += s.predMiss
			flipIdeal += s.idealMiss
			flipN += s.n
		}
	}
	fmt.Printf("class crc16: branches=%d predictor=%d ideal=%d\n", crcN, crcPred, crcIdeal)
	fmt.Printf("class near-flip (per-PC 40-60%%): branches=%d predictor=%d ideal=%d\n", flipN, flipPred, flipIdeal)

	// Same multi-level hierarchy, but every (PC, history) key carries a
	// saturating counter instead of an exact majority count: the bound a
	// perfect-index TAGE can reach with 2-bit / 3-bit cells.
	for _, cm := range []uint8{3, 7} {
		cmiss, _ := exactCounterOracle(brs, cm)
		bits := 2
		if cm == 7 {
			bits = 3
		}
		fmt.Printf("(c) exact-key %d-bit counters: %d (%.2f%%)\n", bits, cmiss, 100*float64(cmiss)/float64(n))
	}

	// Tier (b): one hashed counter array, no tags, no table hierarchy.
	best := n
	for _, hl := range []int{32, 64, 128} {
		for _, bits := range []int{16, 18, 20, 22} {
			m := bigCounterMiss(brs, hl, bits)
			fmt.Printf("(b) hashed 2-bit counters hist=%3d entries=2^%d: %d (%.2f%%)\n", hl, bits, m, 100*float64(m)/float64(n))
			if m < best {
				best = m
			}
		}
	}
	// Regression gates: the trace admits no direction-predictor answer below
	// the multi-level oracle, the shipped predictor must sit between the
	// counter-array bound and the oracle, and the static bias is far worse.
	if ideal > predTotal {
		t.Errorf("predictor (%d) beats the unbounded ideal-history oracle (%d); the oracle is broken", predTotal, ideal)
	}
	if predTotal > n*6/100 {
		t.Errorf("predictor mispredict rate %.2f%% exceeds the 6%% gate", 100*float64(predTotal)/float64(n))
	}
	if best < ideal {
		t.Errorf("single counter array (%d) beats the multi-level oracle (%d)", best, ideal)
	}
	if major < ideal {
		t.Errorf("per-PC majority (%d) below the ideal oracle (%d)", major, ideal)
	}
}

// exactCounterOracle replays the multi-level hierarchy with unbounded,
// exactly-indexed keys whose cell is a saturating counter (ctrMax = 3 is
// 2-bit, 7 is 3-bit).  It is the realizable counterpart of exactOracle: same
// information, a counter instead of a majority of the whole history.
func exactCounterOracle(brs []branchRun, ctrMax uint8) (int, []bool) {
	tabs := make([]map[orKey]uint8, len(oracleLevels))
	for i := range tabs {
		tabs[i] = map[orKey]uint8{}
	}
	pcTab := map[uint64]uint8{}
	miss := make([]bool, len(brs))
	total := 0
	half := ctrMax / 2
	for k := range brs {
		b := &brs[k]
		dec := false
		found := false
		for li := len(oracleLevels) - 1; li >= 0; li-- {
			kk := orKey{pc: b.pc, h: b.hist.trunc(oracleLevels[li])}
			if v, seen := tabs[li][kk]; seen {
				dec = v > half
				found = true
				break
			}
		}
		if !found {
			dec = pcTab[b.pc] > half
		}
		if dec != b.taken {
			miss[k] = true
			total++
		}
		up := uint8(0)
		if b.taken {
			up = 1
		}
		for li := range oracleLevels {
			kk := orKey{pc: b.pc, h: b.hist.trunc(oracleLevels[li])}
			v, seen := tabs[li][kk]
			if !seen {
				v = half
			}
			tabs[li][kk] = satCtr(v, up, ctrMax)
		}
		pcTab[b.pc] = satCtr(pcTab[b.pc], up, ctrMax)
	}
	return total, miss
}

func satCtr(c, up, max uint8) uint8 {
	if up != 0 {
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

// bigCounterMiss replays brs through one direct-mapped 2-bit counter table of
// 2^bits entries indexed by hash(PC, folded history).
func bigCounterMiss(brs []branchRun, hl, bits int) int {
	size := 1 << uint(bits)
	tab := make([]uint8, size)
	miss := 0
	for k := range brs {
		b := &brs[k]
		idx := (mix(b.pc) ^ (b.hist.fold(hl, 16) * 0x9e3779b97f4a7c15)) >> 7 & uint64(size-1)
		c := tab[idx]
		if (c >= 2) != b.taken {
			miss++
			if c < 3 {
				tab[idx] = c + 1
			}
		} else if c == 1 {
			tab[idx] = 0
		}
	}
	return miss
}
