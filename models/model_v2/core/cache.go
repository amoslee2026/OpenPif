package core

import "openpif/modelv2/cfg"

// cache is a non-blocking set-associative cache with an MSHR file.  It models
// residency and fill timing only: a hit completes after hitLat cycles, a miss
// allocates an MSHR and completes missLat cycles after the request.  A second
// request for an in-flight line merges into the existing MSHR and returns its
// completion cycle.  MSHR exhaustion is reported (ok=false) so the caller can
// stall fetch or replay a load instead of silently serialising.
type cache struct {
	name      string
	sets      int
	ways      int
	lineBytes int
	hitLat    int64

	tags  [][]uint64
	valid [][]bool
	lru   [][]uint64
	clock uint64

	mshrs []*mshr
	free  []*mshr

	hits, misses, secMiss, mshrStall uint64

	// RoundRobinFill models the shipped L1I's replacement: core_top rotates
	// `l1i_fill_way_q` on every fill and never consults LRU, so a hot line can
	// land in any of the 8 ways.  That policy is what spreads the RTL's hit
	// ways over 6/7 and makes a from-way-0 scan cost ~6 probes.
	roundRobinFill bool
	rrWay          int

	// lastFillWay is the way the most recent fill installed (per set
	// semantics: reported through fillWayOf).
	fillWays []int
}

// mshr is one in-flight line fill.
type mshr struct {
	line      uint64
	ready     int64
	inUse     bool
	installed bool
}

func newCache(name string, kb, ways, lineBytes int, hitLat int64, mshrMax int, opts ...bool) *cache {
	sets := cfg.Sets(kb, ways, lineBytes)
	if sets < 1 {
		sets = 1
	}
	tags := make([][]uint64, sets)
	valid := make([][]bool, sets)
	lru := make([][]uint64, sets)
	for i := range tags {
		tags[i] = make([]uint64, ways)
		valid[i] = make([]bool, ways)
		lru[i] = make([]uint64, ways)
	}
	ms := make([]*mshr, mshrMax)
	mshrs := make([]*mshr, 0, mshrMax)
	free := make([]*mshr, 0, mshrMax)
	for i := range ms {
		ms[i] = &mshr{}
		mshrs = append(mshrs, ms[i])
		free = append(free, ms[i])
	}
	c := &cache{
		name: name, sets: sets, ways: ways, lineBytes: lineBytes,
		hitLat: hitLat, tags: tags, valid: valid, lru: lru,
		mshrs: mshrs, free: free,
		fillWays: make([]int, sets),
	}
	for i := range c.fillWays {
		c.fillWays[i] = -1
	}
	if len(opts) > 0 {
		c.roundRobinFill = opts[0]
	}
	return c
}

func (c *cache) setOf(line uint64) int {
	return int((line / uint64(c.lineBytes)) % uint64(c.sets))
}

func (c *cache) tagOf(line uint64) uint64 {
	return line/uint64(c.lineBytes) + 1
}

// resident reports whether addr's line is present (no stats, no LRU update).
func (c *cache) resident(addr uint64) bool {
	line := addr &^ uint64(c.lineBytes-1)
	set := c.setOf(line)
	tag := c.tagOf(line)
	for w := range c.ways {
		if c.valid[set][w] && c.tags[set][w] == tag {
			return true
		}
	}
	return false
}

// peekWay returns the way holding addr's line without touching stats or LRU
// (-1 when the line is not resident).
func (c *cache) peekWay(addr uint64) int {
	line := addr &^ uint64(c.lineBytes-1)
	set := c.setOf(line)
	tag := c.tagOf(line)
	for w := range c.ways {
		if c.valid[set][w] && c.tags[set][w] == tag {
			return w
		}
	}
	return -1
}

// victimWay is the way a new fill of addr will occupy (LRU).
func (c *cache) victimWay(addr uint64) int {
	line := addr &^ uint64(c.lineBytes-1)
	set := c.setOf(line)
	if c.roundRobinFill {
		return c.rrWay % c.ways
	}
	best, bestLRU := 0, c.lru[set][0]
	for w := 1; w < c.ways; w++ {
		if !c.valid[set][w] {
			return w
		}
		if c.lru[set][w] < bestLRU {
			best, bestLRU = w, c.lru[set][w]
		}
	}
	return best
}

func (c *cache) touch(set, way int) {
	c.clock++
	c.lru[set][way] = c.clock
}

// lookup returns (readyCycle, miss, newMiss, ok).
func (c *cache) lookup(addr uint64, now, missLat int64) (int64, bool, bool, bool) {
	line := addr &^ uint64(c.lineBytes-1)
	set := c.setOf(line)
	tag := c.tagOf(line)
	for w := range c.ways {
		if c.valid[set][w] && c.tags[set][w] == tag {
			c.touch(set, w)
			c.hits++
			return now + c.hitLat, false, false, true
		}
	}
	for _, m := range c.mshrs {
		if m.inUse && m.line == line {
			c.misses++
			c.secMiss++
			return m.ready, true, false, true
		}
	}
	if len(c.free) == 0 {
		c.mshrStall++
		return 0, true, false, false
	}
	m := c.free[len(c.free)-1]
	c.free = c.free[:len(c.free)-1]
	m.inUse, m.installed, m.line, m.ready = true, false, line, now+missLat
	c.misses++
	return m.ready, true, true, true
}

// prefetch allocates an MSHR for addr's line without touching the hit/miss
// statistics (the L1I next-line prefetcher).  A second request for the same
// line merges into the existing MSHR, and a resident line is a no-op.
func (c *cache) prefetch(addr uint64, now, missLat int64) bool {
	line := addr &^ uint64(c.lineBytes-1)
	if c.resident(addr) || len(c.free) == 0 {
		return false
	}
	for _, m := range c.mshrs {
		if m.inUse && m.line == line {
			return false
		}
	}
	m := c.free[len(c.free)-1]
	c.free = c.free[:len(c.free)-1]
	m.inUse, m.installed, m.line, m.ready = true, false, line, now+missLat
	return true
}

// tick installs lines whose fill completed.
func (c *cache) tick(now int64) {
	for _, m := range c.mshrs {
		if !m.inUse || m.installed || m.ready > now {
			continue
		}
		set := c.setOf(m.line)
		tag := c.tagOf(m.line)
		victim, hit := 0, false
		if c.roundRobinFill {
			// Reuse the line's own way when it is already present, else take
			// the rotating way (RTL: `l1i_fill_way_q + 1` with no LRU input).
			victim = c.rrWay % c.ways
			c.rrWay++
			for w := range c.ways {
				if c.valid[set][w] && c.tags[set][w] == tag {
					hit = true
					victim = w
					break
				}
			}
		} else {
			for w := range c.ways {
				if c.valid[set][w] && c.tags[set][w] == tag {
					hit = true
					break
				}
				if !c.valid[set][w] {
					victim = w
					break
				}
				if c.lru[set][w] < c.lru[set][victim] {
					victim = w
				}
			}
		}
		if !hit {
			c.valid[set][victim] = true
			c.tags[set][victim] = tag
			c.touch(set, victim)
		}
		c.fillWays[set] = victim
		m.installed = true
		m.inUse = false
		c.free = append(c.free, m)
	}
}

// l2 is the unified L2: a private set-associative cache whose miss latency is
// the DRAM access.  It is consulted only on L1 misses.
type l2 struct {
	sets         int
	ways         int
	lineBytes    int
	hitLat       int64
	memLat       int64
	// Request/return port arbitration (cfg.L2ReqPorts/L2RetPorts): one L1
	// miss request enters and one refill leaves per port per cycle, so
	// concurrent L1 misses queue instead of all arriving at hitLat.
	reqPorts, retPorts int
	reqFree, retFree   int64
	reqWait, retWait   uint64
	valid        [][]bool
	tags         [][]uint64
	lru          [][]uint64
	clock        uint64
	hits, misses uint64
}

func newL2(kb, ways, lineBytes int, hitLat, memLat int64, opts ...int) *l2 {
	sets := cfg.Sets(kb, ways, lineBytes)
	if sets < 1 {
		sets = 1
	}
	l := &l2{sets: sets, ways: ways, lineBytes: lineBytes, hitLat: hitLat, memLat: memLat,
		reqPorts: 1, retPorts: 1,
		valid: make([][]bool, sets), tags: make([][]uint64, sets), lru: make([][]uint64, sets)}
	if len(opts) > 0 {
		l.reqPorts = opts[0]
	}
	if len(opts) > 1 {
		l.retPorts = opts[1]
	}
	for i := range sets {
		l.valid[i] = make([]bool, ways)
		l.tags[i] = make([]uint64, ways)
		l.lru[i] = make([]uint64, ways)
	}
	return l
}

// access returns the L2-side latency and whether the access missed L2.  The
// request waits for a free request port and the refill for a free return port
// (both are one-per-cycle when configured), so two L1 misses in the same cycle
// no longer arrive together.
func (l *l2) access(line uint64, now int64) (int64, bool) {
	start := now
	if l.reqPorts > 0 {
		if l.reqFree > start {
			l.reqWait += uint64(l.reqFree - start)
			start = l.reqFree
		}
		l.reqFree = start + 1
	}
	lat, miss := l.probe(line, start)
	if l.retPorts > 0 {
		done := start + lat
		if l.retFree > done {
			l.retWait += uint64(l.retFree - done)
			done = l.retFree
		}
		l.retFree = done + 1
		lat = done - now
	}
	return lat, miss
}

// probe is the array access proper: residency, LRU and the miss latency.
func (l *l2) probe(line uint64, now int64) (int64, bool) {
	set := int((line / uint64(l.lineBytes)) % uint64(l.sets))
	tag := line/uint64(l.lineBytes) + 1
	for w := range l.ways {
		if l.valid[set][w] && l.tags[set][w] == tag {
			l.clock++
			l.lru[set][w] = l.clock
			l.hits++
			return l.hitLat, false
		}
	}
	victim := 0
	for w := range l.ways {
		if !l.valid[set][w] {
			victim = w
			break
		}
		if l.lru[set][w] < l.lru[set][victim] {
			victim = w
		}
	}
	l.clock++
	l.valid[set][victim] = true
	l.tags[set][victim] = tag
	l.lru[set][victim] = l.clock
	l.misses++
	return l.hitLat + l.memLat, true
}
