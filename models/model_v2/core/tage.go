package core

// TAGE direction predictor for the OPENPIF BPU.
//
// The prediction of a conditional branch is taken from the tagged table with
// the longest matching history ("provider"); the next-longest match is the
// "alternative", used only for training.  T0 is the untagged base table of
// per-PC 2-bit counters that answers before any history entry has been
// allocated.
//
// Each tagged table covers a folded global-history length H_i.  Index and tag
// are built from *different* functions of the same history window: the index
// uses the window folded to the table's index width XORed with the mixed PC,
// the tag uses the window folded to 64 bits XORed with the table constant.
// A long history therefore fits a 10-12 bit index without losing the context
// that distinguishes the entries.
//
// Geometry (3-bit counters, 1-bit usefulness; the spec's bank split is a
// fetch-bandwidth detail and does not change the entry count):
//
//	T1  H=8    2048 x (10 tag + 3 ctr + 1 u) = 28,672 b
//	T2  H=16   2048 x 14                     = 28,672 b
//	T3  H=32   2048 x 14                     = 28,672 b
//	T4  H=64   2048 x 14                     = 28,672 b
//	T0  PC      4096 x 2                     =  8,192 b
//	                                          122,880 b
//
// The ladder is the part of the bpu.md §2.2 TAGE-SC-L budget that matters on
// the CoreMark trace.  Measured offline (TestBPUIdealHistory), the ideal
// multi-level predictor gains 0.08 pp from histories longer than 64 bits
// (5.43 % at H<=64 versus 5.35 % at H<=128), while the 12-table/1024-entry
// draft geometry lost 0.4 pp to tag aliasing alone: the shipped four-table
// ladder with 10-bit tags and no entries below H=8 measures 5.81 % against
// 6.20 % for the draft.  The statistical corrector and the loop predictor of
// the TAGE-SC-L paper were implemented and measured on this trace as well
// (three signed 8-bit feature tables of 1-4 K entries including a per-PC bias,
// and a 64/256-entry loop predictor with speculative iteration counters): both
// land within +-0.1 pp of the plain TAGE ladder, i.e. they remove no
// mispredictions it leaves, so they are not part of the shipped predictor.
// TestBPUIdealHistory and microarch/bpu.md §5 carry the numbers.

const (
	// tageMaxTables bounds the compile-time table array; the geometry in use
	// is tageDefaultGeom.
	tageMaxTables = 6
	tageGHRBits   = 256
)

// tageGeom is the tunable geometry; tageDefaultGeom carries the shipped
// numbers and is what TestBPUIdealHistory measures.
type tageGeom struct {
	hist    []int  // folded-history length per tagged table
	entries []int  // entries per tagged table (power of two)
	tagBits []uint // tag width per tagged table

	t0Entries int   // T0 entries (power of two)
	t0CtrMax  uint8 // T0 counter maximum: 3 = 2-bit
}

var tageDefaultGeom = tageGeom{
	hist:    []int{8, 16, 32, 64},
	entries: []int{2048, 2048, 2048, 2048},
	tagBits: []uint{10, 10, 10, 10},

	t0Entries: 4096,
	t0CtrMax:  3,
}

// ghr is the speculative global history register: 256 bits, most recent bit in
// w[0] bit 0.  The longest tagged-table history is 64 bits, which leaves room
// for a longer table without widening the register.
type ghr struct {
	w [(tageGHRBits + 63) / 64]uint64
}

func (g *ghr) push(taken bool) {
	c := uint64(0)
	if taken {
		c = 1
	}
	for i := range g.w {
		n := g.w[i] >> 63
		g.w[i] = g.w[i]<<1 | c
		c = n
	}
}

// fold XOR-folds the most recent n bits of history into width bits.
func (g *ghr) fold(n int, width uint) uint64 { return g.foldAt(0, n, width) }

// foldAt XOR-folds the n history bits starting at bit `start` into width bits.
func (g *ghr) foldAt(start, n int, width uint) uint64 {
	if n <= 0 || width == 0 || width > 64 {
		return 0
	}
	mask := ^uint64(0)
	if width < 64 {
		mask = 1<<width - 1
	}
	var v uint64
	end := start + n
	if max := len(g.w) * 64; end > max {
		end = max
	}
	if start >= end {
		return 0
	}
	for off := start; off < end; off += int(width) {
		w := off >> 6
		s := uint(off & 63)
		c := g.w[w] >> s
		if s > 0 && w+1 < len(g.w) {
			c |= g.w[w+1] << (64 - s)
		}
		if left := end - off; left < int(width) {
			c &= 1<<uint(left) - 1
		}
		v ^= c
	}
	return v & mask
}

type tageEntry struct {
	tag uint16
	ctr uint8 // 0..7, >= 4 predicts taken
	use bool  // set when the entry last supplied a correct prediction
}

type tageTable struct {
	hist    int
	mask    int
	idxBits uint
	ent     []tageEntry
}

type tage struct {
	geom tageGeom
	t0   []uint8
	tabs [tageMaxTables]tageTable
	// alloc rotates the table an allocation starts from, so repeated
	// allocations for the same PC do not always target the same table.
	alloc int
}

// tagePred records the direction decision and the structures that produced it.
// It travels with the uop so the retire-time update trains exactly the entries
// the prediction read.
type tagePred struct {
	taken    bool
	provider int // longest matching tagged table, -1 = T0
	alt      int // next-longest matching tagged table, -1 = none
	ctr      uint8
}

// newTage builds the direction predictor with at most n tagged tables; n
// cannot exceed the shipped ladder.
func newTage(n int) *tage {
	g := tageDefaultGeom
	if n > 0 && n < len(g.hist) {
		g.hist = g.hist[:n]
		g.entries = g.entries[:n]
		g.tagBits = g.tagBits[:n]
	}
	return newTageGeom(g)
}

func newTageGeom(g tageGeom) *tage {
	n := len(g.hist)
	if n > tageMaxTables {
		n = tageMaxTables
	}
	t := &tage{geom: g}
	t.t0 = make([]uint8, g.t0Entries)
	for i := 0; i < n; i++ {
		tb := tageTable{hist: g.hist[i], mask: g.entries[i] - 1}
		for m := tb.mask; m > 0; m >>= 1 {
			tb.idxBits++
		}
		tb.ent = make([]tageEntry, g.entries[i])
		t.tabs[i] = tb
	}
	return t
}

// t0Index folds the PC into the base table.
func (t *tage) t0Index(pc uint64) int {
	return int((mix(pc) >> 3) & uint64(len(t.t0)-1))
}

// idx returns the entry index and tag of tagged table i for this PC/history.
func (t *tage) idx(i int, pc uint64, h *ghr) (int, uint16) {
	tb := &t.tabs[i]
	idx := int((mix(pc) ^ h.foldAt(0, tb.hist, tb.idxBits)*0x9e3779b97f4a7c15) >> 6 & uint64(tb.mask))
	tag := (mix(pc^(h.foldAt(0, tb.hist, 64)^uint64(i)*0x517cc1b727220a95)) >> 20) & (1<<t.geom.tagBits[i] - 1)
	return idx, uint16(tag)
}

// dirPredict answers one conditional branch: the longest matching tagged entry
// wins, T0 answers when nothing matches.
func (t *tage) dirPredict(pc uint64, h *ghr) tagePred {
	p := tagePred{provider: -1, alt: -1}
	pidx := 0
	for i := len(t.geom.hist) - 1; i >= 0; i-- {
		idx, tag := t.idx(i, pc, h)
		if t.tabs[i].ent[idx].tag != tag {
			continue
		}
		if p.provider < 0 {
			p.provider, pidx = i, idx
		} else {
			p.alt = i
			break
		}
	}
	p.taken = t.t0[t.t0Index(pc)] > t.geom.t0CtrMax/2
	if p.provider >= 0 {
		p.ctr = t.tabs[p.provider].ent[pidx].ctr
		p.taken = p.ctr >= 4
	}
	return p
}

// update trains every structure that took part in the prediction.
func (t *tage) update(pc uint64, h *ghr, p *tagePred, actual bool) {
	mispredict := p.taken != actual
	i0 := t.t0Index(pc)
	t.t0[i0] = ctrUpdate(t.t0[i0], actual, t.geom.t0CtrMax)

	if p.provider >= 0 {
		idx, tag := t.idx(p.provider, pc, h)
		if e := &t.tabs[p.provider].ent[idx]; e.tag == tag {
			e.ctr = ctrUpdate(e.ctr, actual, 7)
			if !mispredict {
				e.use = true
			}
		}
	}
	// The alternative is trained only while the provider's counter sits on the
	// decision boundary, so a confident provider is not diluted.
	if p.alt >= 0 && p.ctr >= 3 && p.ctr <= 5 {
		idx, tag := t.idx(p.alt, pc, h)
		if e := &t.tabs[p.alt].ent[idx]; e.tag == tag {
			e.ctr = ctrUpdate(e.ctr, actual, 7)
		}
	}
	if mispredict {
		t.allocate(pc, h, p.provider, actual)
	}
}

// allocate installs an entry for this PC in a table longer than the provider,
// skipping entries that are currently useful (their usefulness is cleared and
// the search moves on).
func (t *tage) allocate(pc uint64, h *ghr, provider int, actual bool) {
	n := len(t.geom.hist)
	start := provider + 1
	if start < 0 {
		start = 0
	}
	if start >= n {
		return
	}
	span := n - start
	t.alloc++
	for k := 0; k < span; k++ {
		i := start + (t.alloc+k)%span
		idx, tag := t.idx(i, pc, h)
		e := &t.tabs[i].ent[idx]
		if e.tag == tag {
			e.ctr = ctrUpdate(e.ctr, actual, 7)
			return
		}
		if !e.use {
			e.tag, e.ctr, e.use = tag, 3+uint8(b2u(actual)), false
			return
		}
		e.use = false
	}
}
