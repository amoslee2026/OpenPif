package core

import "fmt"

// This file is the single state reader for full-mode debugging.  The
// --trace-window per-cycle line and the --dump-state snapshot both call
// Snapshot(), so what a debugger breakpoint sees and what the CLI prints come
// from the same accessors.

// DebugUop is one in-flight uop (front end or issue queue).
type DebugUop struct {
	PC    uint64 `json:"pc"`
	Rd    int    `json:"rd"`
	Rob   int    `json:"rob"`
	Seq   uint64 `json:"seq"`
	Ready bool   `json:"ready"`
	Age   int64  `json:"age"`
	FU    string `json:"fu,omitempty"`
}

// DebugROB is one valid ROB entry.
type DebugROB struct {
	Idx    int    `json:"idx"`
	PC     uint64 `json:"pc"`
	Rd     int    `json:"rd"`
	Issued bool   `json:"issued"`
	Done   bool   `json:"done"`
	Store  bool   `json:"store"`
	Exc    bool   `json:"exc"`
}

// DebugLQ / DebugSQ are one load/store queue entry.
type DebugLQ struct {
	Seq   uint64 `json:"seq"`
	Addr  uint64 `json:"addr"`
	Size  uint8  `json:"size"`
	Valid bool   `json:"valid"`
}

type DebugSQ struct {
	Seq       uint64 `json:"seq"`
	Addr      uint64 `json:"addr"`
	Size      uint8  `json:"size"`
	Data      uint64 `json:"data"`
	Strb      uint8  `json:"strb"`
	AddrValid bool   `json:"addr_valid"`
	Committed bool   `json:"committed"`
	Valid     bool   `json:"valid"`
}

// DebugReg is one non-zero architectural register.
type DebugReg struct {
	Reg int    `json:"reg"`
	Val uint64 `json:"val"`
}

// DebugBPU is the predictor state that explains a redirect.
type DebugBPU struct {
	Mode       string   `json:"mode"`
	GHR        uint64   `json:"ghr"`
	RAS        []uint64 `json:"ras,omitempty"`
	LastPC     uint64   `json:"last_pc,omitempty"`
	LastTaken  bool     `json:"last_taken"`
	LastTarget uint64   `json:"last_target,omitempty"`
}

// DebugStages lists the PCs held in each pipeline stage at the end of the
// sampled cycle.  The model's stages map to IF/ID = decode/rename latches,
// EX = issued uops not yet complete, MEM = issued memory uops not yet
// complete, WB = results completing this cycle or waiting for a write port.
type DebugStages struct {
	IF  []uint64 `json:"if,omitempty"`
	ID  []uint64 `json:"id,omitempty"`
	EX  []uint64 `json:"ex,omitempty"`
	MEM []uint64 `json:"mem,omitempty"`
	WB  []uint64 `json:"wb,omitempty"`
}

// DebugEvents is what happened in the sampled cycle.
type DebugEvents struct {
	Grants      int    `json:"grants"`
	Completed   int    `json:"completed"`
	Committed   int    `json:"committed"`
	Resolved    int    `json:"resolved"`
	Mispredicts int    `json:"mispredicts"`
	Flush       string `json:"flush,omitempty"`
	Stall       string `json:"stall,omitempty"`
}

// FullSnapshot is the complete full-mode pipeline state at one cycle.
type FullSnapshot struct {
	Cycle        int64       `json:"cycle"`
	FetchPC      uint64      `json:"fetch_pc"`
	FetchGrp     *DebugFG    `json:"fetch_group,omitempty"`
	FetchGroups  int         `json:"fetch_groups"`
	FibufLen     int         `json:"fibuf_len"`
	Halted       bool        `json:"halted"`
	Events       DebugEvents `json:"events"`
	Stages       DebugStages `json:"stages"`
	ROBHead      int         `json:"rob_head"`
	ROBTail      int         `json:"rob_tail"`
	ROBCount     int         `json:"rob_count"`
	ROB          []DebugROB  `json:"rob"`
	IntIQ        []DebugUop  `json:"int_iq"`
	MemIQ        []DebugUop  `json:"mem_iq"`
	FpIQ         []DebugUop  `json:"fp_iq"`
	LQ           []DebugLQ   `json:"lq"`
	SQ           []DebugSQ   `json:"sq"`
	RAT          [32]int     `json:"rat"`
	ArchPC       uint64      `json:"arch_pc"`
	X            []DebugReg  `json:"x,omitempty"`
	F            []DebugReg  `json:"f,omitempty"`
	BPU          DebugBPU    `json:"bpu"`
	StallPrimary string      `json:"stall_primary,omitempty"`
	StallOverlap []string    `json:"stall_overlap,omitempty"`
	FlushAge     int64       `json:"last_flush_cycle,omitempty"`
	FlushPC      uint64      `json:"last_flush_pc,omitempty"`
	FlushTo      uint64      `json:"last_flush_target,omitempty"`
	FlushWhy     string      `json:"last_flush_reason,omitempty"`
}

// DebugFG is the in-flight fetch group.
type DebugFG struct {
	Start uint64 `json:"start"`
	End   uint64 `json:"end"`
	PC    uint64 `json:"pc"`
	Ready int64  `json:"ready"`
	Miss  bool   `json:"miss"`
}

// Snapshot returns the full-mode pipeline state at the current cycle.  It is a
// pure reader; it is safe to call from a debugger at any point between
// RunFull's cycle stages.
func (c *Core) Snapshot() FullSnapshot {
	s := FullSnapshot{
		Cycle:    c.now,
		FetchPC:  c.fetchPC,
		Halted:   c.halted,
		Events:   c.ev,
		ROBHead:  c.robHead,
		ROBCount: c.robCount,
		ROBTail:  (c.robHead + c.robCount) % c.cfg.RobEntries,
		RAT:      c.rat,
	}
	if c.arch != nil {
		s.ArchPC = c.arch.PC
		for i := 0; i < 32; i++ {
			if c.arch.X[i] != 0 {
				s.X = append(s.X, DebugReg{Reg: i, Val: c.arch.X[i]})
			}
			if c.arch.F[i] != 0 {
				s.F = append(s.F, DebugReg{Reg: i, Val: c.arch.F[i]})
			}
		}
	}
	if c.primaryThisCycle != StallNone {
		s.StallPrimary = c.primaryThisCycle.String()
	}
	for i := range c.hitThisCycle {
		if i != int(StallNone) && c.hitThisCycle[i] {
			s.StallOverlap = append(s.StallOverlap, StallCause(i).String())
		}
	}
	if len(c.fgs) > 0 {
		b := c.fgs[0]
		s.FetchGrp = &DebugFG{Start: b.start, End: b.end, PC: b.pc, Ready: b.ready, Miss: b.miss}
	}
	s.FetchGroups = len(c.fgs)
	s.FibufLen = len(c.fibuf)
	for _, u := range c.decQ {
		s.Stages.IF = append(s.Stages.IF, u.op.PC)
	}
	s.Stages.IF = append(s.Stages.IF, c.fetchPC)
	for _, u := range c.renQ {
		s.Stages.ID = append(s.Stages.ID, u.op.PC)
	}
	for i := 0; i < c.robCount; i++ {
		u := c.rob[(c.robHead+i)%c.cfg.RobEntries].u
		if u == nil {
			continue
		}
		slot := &c.rob[(c.robHead+i)%c.cfg.RobEntries]
		s.ROB = append(s.ROB, DebugROB{Idx: (c.robHead + i) % c.cfg.RobEntries,
			PC: u.op.PC, Rd: int(u.rd), Issued: u.issued, Done: slot.done,
			Store: u.fu == fuStore, Exc: u.fault})
		if !u.issued {
			continue
		}
		if slot.done || u.done {
			if u.doneAt == c.now || !u.wrQueued {
				s.Stages.WB = append(s.Stages.WB, u.op.PC)
			}
			continue
		}
		if u.fu == fuLoad || u.fu == fuStore {
			s.Stages.MEM = append(s.Stages.MEM, u.op.PC)
		} else {
			s.Stages.EX = append(s.Stages.EX, u.op.PC)
		}
	}
	for _, u := range c.wrQueue {
		s.Stages.WB = append(s.Stages.WB, u.op.PC)
	}

	s.IntIQ = c.snapIQ(c.intIQ)
	s.MemIQ = c.snapIQ(c.memIQ)
	s.FpIQ = c.snapIQ(c.fpIQ)
	for _, e := range c.lq {
		s.LQ = append(s.LQ, DebugLQ{Seq: e.seq, Addr: e.addr, Size: e.size, Valid: e.valid})
	}
	for _, e := range c.sq {
		s.SQ = append(s.SQ, DebugSQ{Seq: e.seq, Addr: e.addr, Size: e.size, Data: e.data,
			Strb: e.strb, AddrValid: e.addrValid, Committed: e.committed, Valid: e.valid})
	}
	s.BPU = DebugBPU{Mode: fmt.Sprintf("%v", c.cfg.Predictor)}
	if c.bpu != nil {
		s.BPU.GHR = c.bpu.hist.w[0]
		n := len(c.bpu.ras)
		if n > 8 {
			n = 8
		}
		s.BPU.RAS = append(s.BPU.RAS, c.bpu.ras[len(c.bpu.ras)-n:]...)
	}
	if c.lastFlush.cycle != 0 {
		s.FlushAge = c.lastFlush.cycle
		s.FlushPC = c.lastFlush.pc
		s.FlushTo = c.lastFlush.target
		s.FlushWhy = c.lastFlush.why
	}
	return s
}

func (c *Core) snapIQ(q []*uop) []DebugUop {
	out := make([]DebugUop, 0, len(q))
	for _, u := range q {
		age := c.now - u.issue
		if !u.issued {
			age = 0 // not started: age counts issue cycles
		}
		out = append(out, DebugUop{PC: u.op.PC, Rd: int(u.rd), Rob: u.rob,
			Seq: u.seq, Ready: c.readyAt(u, c.now), Age: age, FU: u.fu.String()})
	}
	return out
}

// flushInfo records the most recent redirect for the dump and the per-cycle
// event line.
type flushInfo struct {
	cycle  int64
	pc     uint64
	target uint64
	why    string
}

// noteFlush records a redirect and its reason for the debug interface.
func (c *Core) noteFlush(why string, pc, target uint64) {
	c.lastFlush = flushInfo{cycle: c.now, pc: pc, target: target, why: why}
	c.ev.Flush = why
}

// SetDebugObserver installs a non-intrusive per-cycle observer for cycles in
// [start, end); end <= 0 means start+1.  limit > 0 caps the number of
// callbacks, after which the core sets the truncated flag and stops calling.
func (c *Core) SetDebugObserver(start, end int64, limit int, fn func(int64, *FullSnapshot)) {
	if end <= 0 {
		end = start + 1
	}
	c.dbgStart, c.dbgEnd, c.dbgLimit, c.dbgObs = start, end, limit, fn
}

// DebugTruncated reports that a debug window exceeded its output limit.
func (c *Core) DebugTruncated() bool { return c.dbgTruncated }

// DebugSamples reports how many snapshots were delivered.
func (c *Core) DebugSamples() int { return c.dbgSamples }

// Now is the last simulated cycle (the debug/error-message clock).
func (c *Core) Now() int64 { return c.now }

// SetBreakCycle arms a precise debugger breakpoint at one cycle.  RunFull
// executes a single integer compare per cycle; when the cycle matches it calls
// runtime.Breakpoint() so a debugger (dlv) stops exactly there.  A negative
// value disables the hook.
func (c *Core) SetBreakCycle(n int64) { c.BreakCycle = n }

// observeCycle delivers the cycle snapshot when the debug window covers this
// cycle.  Called once per simulated cycle (guarded against double delivery).
func (c *Core) observeCycle() {
	if c.dbgObs == nil || c.dbgLast == c.now || c.now < c.dbgStart || c.now >= c.dbgEnd {
		return
	}
	if c.dbgLimit > 0 && c.dbgSamples >= c.dbgLimit {
		c.dbgTruncated = true
		return
	}
	c.dbgLast = c.now
	c.dbgSamples++
	s := c.Snapshot()
	c.dbgObs(c.now, &s)
}

// eventReset clears the per-cycle event record.  Called at the top of every
// full-mode cycle.
func (c *Core) eventReset() {
	c.ev = DebugEvents{}
}

// stallReason names why no uop issued this cycle.
func (c *Core) stallReason() string {
	switch {
	case c.haltFetch:
		return "halted"
	case c.bubbleUntil > c.now:
		return "redirect"
	case c.robCount >= c.cfg.RobEntries:
		return "rob-full"
	case len(c.decQ) == 0 && len(c.renQ) == 0 && len(c.fibuf) == 0 &&
		len(c.fgs) == 0 && len(c.intIQ) == 0 && len(c.memIQ) == 0 && len(c.fpIQ) == 0:
		return "frontend-empty"
	case len(c.intIQ)+len(c.memIQ)+len(c.fpIQ) == 0:
		return "stage-latency"
	}
	return "no-ready"
}
