package core

// Per-cycle stall attribution.  Every cycle is classified exactly once as
// either "issued at least one uop" or "stalled", and a stalled cycle is charged
// to one primary cause by a fixed priority.  Independently, every cause that
// also applied in the cycle is counted in the overlap histogram, so a cycle can
// contribute to several overlap buckets but to at most one primary bucket.
//
// Invariant: IssueCycles + sum(StallPrimary[i] for i != StallNone) == Cycles, so
// the primary table always accounts for the whole run.  Overlap[i] >=
// Primary[i] for every cause.
//
// The classification reads the same events the pipeline already records (the
// issue grant count, the IQ contents, the redirect bubble, the port counters
// that were incremented this cycle), so it is an observation and cannot change
// timing.

// StallCause identifies one attribution bucket.  The order is the primary
// priority: the first applicable cause in this order wins a stalled cycle.
type StallCause uint8

const (
	// StallNone is the zero value; it is never charged a primary cycle.
	StallNone StallCause = iota
	StallBranchFlush
	StallMshrFull
	StallL1DPort
	StallL1DRMW
	StallL2Port
	StallLoadUse
	StallPrfRead
	StallPrfWrite
	StallCommitLimit
	StallIQEmpty
	StallFetchEmpty
	StallOther
	StallCauseCount
)

var stallCauseNames = [StallCauseCount]string{
	StallNone:        "none",
	StallBranchFlush: "branch_flush",
	StallMshrFull:    "mshr_full",
	StallL1DPort:     "l1d_port",
	StallL1DRMW:      "l1d_rmw",
	StallL2Port:      "l2_port",
	StallLoadUse:     "load_use",
	StallPrfRead:     "prf_read",
	StallPrfWrite:    "prf_write",
	StallCommitLimit: "commit_limit",
	StallIQEmpty:     "iq_empty",
	StallFetchEmpty:  "fetch_empty",
	StallOther:       "other",
}

// String is the name used in the JSON and snapshot output.
func (s StallCause) String() string { return stallCauseNames[s] }

// StallStats is one run's attribution table.
type StallStats struct {
	// Primary charges each stalled cycle (no issue grant) to one cause.
	Primary [StallCauseCount]uint64 `json:"primary"`
	// Overlap counts every cause that applied, primary or not.
	Overlap [StallCauseCount]uint64 `json:"overlap"`
	// IssueCycles is the number of cycles with at least one issue grant; it
	// plus the primary table equals Cycles.
	IssueCycles uint64 `json:"issue_cycles"`
	// StalledCycles is the number of cycles with no grant (the primary total).
	StalledCycles uint64 `json:"stalled_cycles"`
}

// ByName exports the table with readable keys.
func (s StallStats) ByName() map[string]uint64 {
	m := make(map[string]uint64, 2*len(stallCauseNames)+2)
	for i := range stallCauseNames {
		if i == int(StallNone) {
			continue
		}
		m[stallCauseNames[i]] = s.Primary[i]
		m[stallCauseNames[i]+".overlap"] = s.Overlap[i]
	}
	m["issue_cycles"] = s.IssueCycles
	m["stalled_cycles"] = s.StalledCycles
	return m
}

// stallSnap holds the counters sampled at the start of a cycle, so the
// classifier can tell which port/MSHR events happened inside it.
type stallSnap struct {
	l1dPort, l1dRMW, prfRead, prfWrite, l2Req, l2Ret, mshrI uint64
}

// stallSample records the counters a cycle may bump.
func (c *Core) stallSample() {
	c.snap = stallSnap{
		l1dPort:  c.stats.L1DPortStalls,
		l1dRMW:   c.stats.L1DStoreRMWStalls,
		prfRead:  c.stats.PrfReadStalls,
		prfWrite: c.stats.PrfWriteStalls,
		l2Req:    c.l2.reqWait,
		l2Ret:    c.l2.retWait,
		mshrI:    c.stats.StallMshrI,
	}
}

// classifyStalls charges this cycle.  grants is the issue-grant count of the
// cycle; the rest of the state is read from the pipeline after the issue stage.
func (c *Core) classifyStalls(grants int) {
	var hit [StallCauseCount]bool
	mark := func(s StallCause) { hit[s] = true }

	if c.now < c.bubbleUntil {
		mark(StallBranchFlush)
	}
	if c.stats.StallMshrI > c.snap.mshrI || c.mshrReplayThisCycle {
		mark(StallMshrFull)
	}
	if c.stats.L1DPortStalls > c.snap.l1dPort {
		mark(StallL1DPort)
	}
	if c.stats.L1DStoreRMWStalls > c.snap.l1dRMW {
		mark(StallL1DRMW)
	}
	// The L2 queueing counters live in the cache, not in the exported Stats
	// (which is a snapshot taken at the end of the run), so compare against
	// the copy sampled at the start of the cycle.
	if c.l2.reqWait > c.snap.l2Req || c.l2.retWait > c.snap.l2Ret {
		mark(StallL2Port)
	}
	if c.loadUseThisCycle {
		mark(StallLoadUse)
	}
	if c.stats.PrfReadStalls > c.snap.prfRead {
		mark(StallPrfRead)
	}
	if c.stats.PrfWriteStalls > c.snap.prfWrite {
		mark(StallPrfWrite)
	}

	iqEmpty := len(c.intIQ) == 0 && len(c.memIQ) == 0 && len(c.fpIQ) == 0
	robsHeadDone := true
	if c.robCount > 0 {
		robsHeadDone = c.rob[c.robHead].done
	}
	if iqEmpty && c.robCount > 0 && !robsHeadDone {
		mark(StallCommitLimit)
	}
	if iqEmpty {
		// The instruction queue is empty: the difference between "the front
		// end has work that has not reached dispatch" and "the front end has
		// nothing ready" is where the fetch pipe is or is not supplying.
		if len(c.renQ) > 0 || len(c.decQ) > 0 {
			mark(StallIQEmpty)
		} else {
			mark(StallFetchEmpty)
		}
	}

	c.hitThisCycle = hit
	for i := range hit {
		if i == int(StallNone) || !hit[i] {
			continue
		}
		c.stall.Overlap[i]++
	}
	if grants > 0 {
		c.stall.IssueCycles++
		return
	}
	c.stall.StalledCycles++
	for i := int(StallBranchFlush); i < int(StallCauseCount); i++ {
		if hit[i] {
			c.stall.Primary[i]++
			c.primaryThisCycle = StallCause(i)
			return
		}
	}
	c.stall.Primary[StallOther]++
	c.primaryThisCycle = StallOther
}

// resetStallStats zeroes the attribution table (window mode).
func (c *Core) resetStallStats() { c.stall = StallStats{} }
