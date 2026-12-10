package core

import (
	"fmt"
	"runtime"

	"openpif/modelv2/isa"
)

// This file implements the dynamic-fetch ("full") mode of the core: the
// front end fetches and decodes instructions from the functional bus at the
// predicted PC, the backend reuses the same rename/RAT/checkpoint/free list/
// ROB/issue-queue/LQ/SQ structures as the trace-driven model, and values flow
// through a physical register value file (pregVal) instead of being read from
// a precomputed trace.
//
// The trace path (Run) is unchanged; it remains the differential oracle for
// this mode.  Every architectural write happens at commit: stores sit in the
// SQ with their data and byte strobe, CSR/system/FP-ALU/AMO uops execute at
// retirement in program order, and a trap/squash discards the SQ entries it
// removes.

// fullBlock is one 64 B fetch group in flight.  The group's instructions are
// decoded at launch (F1/F2), so the next PC and the predicted-taken boundary
// are known before its data arrives.  pos is the F3 delivery cursor; ready is
// the cycle the L1I/L2 path hands the data to the front end.
type fullBlock struct {
	start, end uint64
	pc         uint64 // next PC after the group
	uops       []*uop
	pos        int
	ready      int64
	miss       bool
}

// fetchPathEntry is one instruction in fetch order.  The dynamic loop buffer
// is validated against this record: a backward taken branch arms only when
// the entries since its target are statically contiguous, which by
// construction means no interior predicted-taken transfer diverted fetch.
type fetchPathEntry struct {
	pc     uint64
	len    uint8
	inst   isa.Inst
	taken  bool   // predicted taken at fetch
	target uint64 // predicted target when taken
}

// loopEntry is one buffered instruction of an armed loop body.  pred is the
// direction/target the buffer supplies (manual §7.2.3: a hit bypasses the
// BPU, so the fill-time prediction travels with the entry).
type loopEntry struct {
	pc   uint64
	inst isa.Inst
	pred prediction
}

// fullLoopBuf is the short-loop accelerator over the dynamic PC stream.  It
// holds no trace indices: start/end bound the static body, epoch identifies
// the fill generation, and a serve is legal only while fetchPC names a body
// entry and epoch is still current.  left implements the re-arm rule: after a
// real exit the buffer may be filled again only once fetch has been observed
// outside the old body, so the exit path itself can never re-arm it.
type fullLoopBuf struct {
	valid    bool
	epoch    uint64
	start    uint64 // body entry PC (also the backedge target)
	end      uint64 // one past the closing branch
	body     []loopEntry
	index    map[uint64]int
	mustLeft bool   // last disarm was a real exit: re-arm needs a leave first
	left     bool   // fetchPC has been seen outside [start,end) since disarm
	disarmed uint64 // diagnostic: disarm events
}

// RetireRecord is one committed instruction's architectural effect, recorded
// only when TraceRetire is enabled.  It is a diagnostics hook: the differential
// checker replays the trace with isa.Exec and compares this log instruction by
// instruction, so a full-mode functional divergence is localized exactly.
type RetireRecord struct {
	PC    uint64
	Rd    uint8
	Val   uint64
	Store bool
	Addr  uint64
	Size  uint8
	Data  uint64
}

func (c *Core) logRetire(rec RetireRecord) {
	if c.TraceRetire {
		c.RetireLog = append(c.RetireLog, rec)
	}
}

// RunFull executes the program from entry with dynamic fetch/decode until
// stop(store address) fires on a committed store.  maxCycles caps the run
// (0 = the model's built-in safety limit).  The returned Stats are the same
// counter set as the trace mode.
func (c *Core) RunFull(bus isa.Bus, entry uint64, stop func(addr uint64) bool, maxCycles int64) (Stats, error) {
	c.full = true
	c.bus = bus
	c.stopStore = stop
	c.arch = isa.NewState(entry)
	c.arch.CSR[isa.CsrMcycle] = 0
	c.fetchPC = entry
	c.fgs = nil
	c.fibuf = nil
	// Loop-buffer state is per run; the generation counter is monotonic so a
	// fill from a previous run can never satisfy a serve.
	c.flb = fullLoopBuf{}
	c.flbEpoch++
	c.fpath = c.fpath[:0]

	// The fast-jump target predictor is defined over a precomputed trace (it
	// folds two consecutive trace entries into one fetch slot), so it is not
	// driven from a dynamic stream.  The loop buffer above is PC-based and
	// does run in full mode; the rest of the pipeline is identical.
	c.cfg.FastJump = false
	// A configured StoreOrderGate (the shipped RTL preset) keeps its strict
	// behaviour; otherwise an unresolved older store is checked with the
	// base-register address precompute in storeHazard.

	if maxCycles <= 0 {
		maxCycles = 400_000_000
	}
	for !c.done {
		if c.now >= maxCycles {
			return c.stats, fmt.Errorf("core: full run reached %d cycles (retired %d, rob %d, intIQ %d, memIQ %d, decQ %d, renQ %d, pc %#x, halted %v)",
				c.now, c.retired, c.robCount, len(c.intIQ), len(c.memIQ), len(c.decQ), len(c.renQ), c.fetchPC, c.halted)
		}
		c.now++
		if c.now == c.BreakCycle {
			runtime.Breakpoint() // dlv stops here; one compare when unarmed
		}
		c.eventReset()
		c.stallSample()
		// mcycle is a cycle counter: it follows the simulated clock, while
		// minstret follows retirement (updated in retire).
		c.arch.CSR[isa.CsrMcycle] = uint64(c.now)
		c.l1i.tick(c.now)
		c.l1d.tick(c.now)
		c.complete(c.now)
		c.resolveBranches(c.now)
		c.retire(c.now)
		if c.done {
			// The closing cycle still gets its attribution so the table
			// accounts for every simulated cycle (no grant happened yet).
			c.classifyStalls(0)
			c.observeCycle()
			break
		}
		c.drainStores(c.now)
		c.issue(c.now)
		c.dispatch(c.now)
		c.rename(c.now)
		c.decode(c.now)
		c.fetchFull(c.now)
		if c.halted && c.robCount == 0 {
			c.done = true
		}
		c.observeCycle()
		if c.windowCycles > 0 && c.now >= c.windowCycles {
			c.syncPredStats()
			c.stats.Stall = c.stall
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

// Arch returns the architectural state after a full run.
func (c *Core) Arch() *isa.State { return c.arch }

// fetchFull runs the dynamic front end.  F3 first drains the oldest fetched
// group into the fetch buffer (independent of the decode/rename stage), then
// F1/F2 start new groups until the ibuf, the MSHR file or the configured
// in-flight-group limit backpressures.  Two groups may be launched in one
// cycle so a sequence of 64 B groups overlaps its L1I/L2 latency instead of
// paying one group latency per group.
func (c *Core) fetchFull(now int64) {
	c.noteFetchPC(c.fetchPC)
	// F3 delivery runs even while halting: a fetch fault must still reach
	// retirement (and the trap) through the normal pipeline.
	// F3 drains ready groups in order.  A real ibuf write port is 12
	// instructions / 64 B wide, so several small groups (a taken branch
	// splits a group after ~3 instructions) can be written in one cycle.
	// Stopping at one group per cycle capped fetch at ~3 instructions/cycle.
	delivered, dinsts, groups := 0, 0, 0
	budgetBytes, budgetInsts := c.cfg.IbufWriteBytes, c.cfg.IbufWriteInsts
	for len(c.fgs) > 0 {
		b := c.fgs[0]
		before := b.pos
		if b.ready > now {
			c.stats.FetchStallCycles++
			if b.miss {
				c.stats.FetchMissCycles++
				c.stats.StallICache++
			}
			if delivered == 0 {
				return
			}
			break
		}
		for b.pos < len(b.uops) && len(c.fibuf) < c.cfg.IbufEntries &&
			(budgetBytes <= 0 || delivered < budgetBytes) &&
			(budgetInsts <= 0 || dinsts < budgetInsts) {
			u := b.uops[b.pos]
			c.fibuf = append(c.fibuf, u)
			delivered += int(u.op.Inst.Len)
			dinsts++
			b.pos++
		}
		if b.pos > before {
			groups++
		}
		if b.pos >= len(b.uops) {
			c.fgs = c.fgs[1:]
			continue
		}
		// The ibuf or the write budget is exhausted: the partially delivered
		// block stays at the head for the next cycle.
		c.stats.FetchStallCycles++
		c.stats.StallIbufFull++
		c.stats.StallIbufWrite++
		c.stats.IbufFullCycles++
		break
	}
	if delivered > 0 {
		c.stats.FetchPushCycles++
		c.stats.FetchDeliverCycles++
	}
	if groups >= 2 {
		c.stats.FetchMultiGroupCycles++
	}
	if c.haltFetch {
		return
	}
	if now < c.bubbleUntil {
		c.stats.FetchStallCycles++
		c.stats.StallRedirect++
		c.stats.RedirectStallCycles++
		return
	}
	occ := len(c.fibuf) + c.pendingFullInsts()
	c.stats.IbufOccSum += uint64(len(c.fibuf))
	if len(c.fibuf) == 0 && len(c.fgs) == 0 && len(c.decQ) == 0 {
		c.stats.FeEmptyCycles++
	}
	if occ >= c.cfg.IbufEntries {
		c.stats.FetchStallCycles++
		c.stats.StallIbufFull++
		c.stats.StallIbufGate++
		c.stats.FetchIbufGateCycles++
		return
	}
	if len(c.fgs) >= c.cfg.MshrI {
		c.stats.StallBlockQueue++
		c.stats.FetchGroupLimitCycles++
		return
	}
	if c.cfg.FetchInflightGroups > 0 && len(c.fgs) >= c.cfg.FetchInflightGroups {
		c.stats.StallBlockQueue++
		c.stats.FetchGroupLimitCycles++
		return
	}

	// A loop-buffer hit owns the fetch cycle (manual §7.2.3): the body is
	// streamed from the buffer, so neither the L1I/MSHR path nor the BPU is
	// touched.  One read port is modelled, so at most one served block per
	// cycle; LoopBufRead caps the instructions it hands over.
	if b, ok := c.serveFullLoop(occ); ok {
		c.fgs = append(c.fgs, b)
		c.stats.FetchLaunchCycles++
		c.stats.FetchLaunchCount++
		return
	}

	maxLaunch := 2
	if c.cfg.FetchInflightGroups > 0 && c.cfg.FetchInflightGroups < maxLaunch {
		maxLaunch = c.cfg.FetchInflightGroups
	}
	for n := 0; n < maxLaunch; n++ {
		if occ >= c.cfg.IbufEntries || len(c.fgs) >= c.cfg.MshrI ||
			(c.cfg.FetchInflightGroups > 0 && len(c.fgs) >= c.cfg.FetchInflightGroups) {
			break
		}
		b, ok := c.makeFullBlock(occ)
		if !ok {
			c.stats.FetchStallCycles++
			c.stats.StallMshrI++
			break
		}
		c.fgs = append(c.fgs, b)
		occ += len(b.uops)
		c.stats.FetchLaunchCycles++
		c.stats.FetchLaunchCount++
	}
	_ = now
}

// pendingFullInsts counts the instructions decoded into in-flight groups that
// have not reached the ibuf yet.
func (c *Core) pendingFullInsts() int {
	n := 0
	for _, b := range c.fgs {
		n += len(b.uops) - b.pos
	}
	return n
}

// fetchPathCap bounds the fetch-order record: a loop body is at most
// LoopBufUops (128) instructions, so 256 entries always cover a fill window.
const fetchPathCap = 256

// noteFetchPC enforces the re-arm rule: after a real exit the body may only be
// filled again once fetch has been observed outside the span it just lost.
func (c *Core) noteFetchPC(pc uint64) {
	lb := &c.flb
	if !lb.valid && lb.mustLeft && !lb.left && (pc < lb.start || pc >= lb.end) {
		lb.left = true
	}
}

// disarmFullLoop drops the buffer immediately and retires its generation, so
// nothing can ever be served from the discarded fill.  exit marks a real loop
// exit; the caller must then observe fetch outside the old body before a new
// fill is allowed (never re-arm on the exit path itself).
func (c *Core) disarmFullLoop(exit bool) {
	lb := &c.flb
	if !lb.valid {
		return
	}
	lb.valid = false
	c.flbEpoch++
	lb.body = nil
	lb.index = nil
	lb.mustLeft = exit
	lb.left = false
	lb.disarmed++
}

// recordFetchPath appends one decoded instruction to the fetch-order record.
func (c *Core) recordFetchPath(pc uint64, in isa.Inst, taken bool, target uint64) {
	c.fpath = append(c.fpath, fetchPathEntry{pc: pc, len: in.Len, inst: in, taken: taken, target: target})
	if len(c.fpath) > fetchPathCap {
		c.fpath = append(c.fpath[:0], c.fpath[len(c.fpath)-fetchPathCap:]...)
	}
}

// isCtrlInst reports whether an instruction changes the fetch stream.
func isCtrlInst(in isa.Inst) bool {
	switch in.Class {
	case isa.ClassBranch, isa.ClassJal, isa.ClassJalr:
		return true
	}
	return false
}

// maybeArmFullLoop fills the loop buffer from the fetch-order record.  It is
// called the moment a predicted-taken branch is decoded; the branch is the
// last record entry.  Arm rules (manual §7.2.3, frontend.md §6): one backward
// taken branch closes a body that is statically contiguous from its target,
// holds no interior predicted-taken transfer and no JALR/CSR/system/fence,
// and fits the byte and uop bounds.
func (c *Core) maybeArmFullLoop() {
	lb := &c.flb
	if lb.valid {
		return
	}
	if !c.cfg.LoopBufFull || c.cfg.LoopBufBytes <= 0 || c.cfg.LoopBufUops <= 0 {
		return
	}
	if lb.mustLeft && !lb.left {
		return // still on the exit path: no re-arm yet
	}
	n := len(c.fpath)
	if n == 0 {
		return
	}
	br := c.fpath[n-1]
	if !br.taken || !isCtrlInst(br.inst) {
		return
	}
	target := br.target
	end := br.pc + uint64(br.len)
	if target >= end {
		return // not a backward branch
	}
	if int(end-target) > c.cfg.LoopBufBytes {
		return
	}
	// Walk back along the recorded fetch stream until the branch target is
	// reached.  Contiguity here is exactly "no interior taken transfer": a
	// predicted-taken instruction would have broken the PC chain (or ended
	// the record walk).
	startIdx := n - 1
	cur := br.pc
	for cur != target {
		if startIdx == 0 {
			return // target not in the record window
		}
		e := c.fpath[startIdx-1]
		if e.pc+uint64(e.len) != cur {
			return // stream not straight-line
		}
		cur = e.pc
		startIdx--
		if n-startIdx > c.cfg.LoopBufUops {
			return
		}
	}
	count := n - startIdx
	if count < 1 || count > c.cfg.LoopBufUops {
		return
	}
	for i := startIdx; i < n-1; i++ {
		e := c.fpath[i]
		if e.taken {
			return // interior predicted-taken transfer
		}
		switch e.inst.Class {
		case isa.ClassCsr, isa.ClassSystem, isa.ClassFence:
			return
		}
	}
	// Fill-rule fidelity: the RTL fill window needs the whole body as one
	// continuous D1 stream with a single closing backedge (the same
	// deterministic coverage model the trace path uses).
	if c.cfg.LoopBufCoveragePermille < 1000 &&
		detPermille(target*7+0x1000) >= c.cfg.LoopBufCoveragePermille {
		return
	}
	body := make([]loopEntry, count)
	index := make(map[uint64]int, count)
	for i := range count {
		e := c.fpath[startIdx+i]
		le := loopEntry{pc: e.pc, inst: e.inst}
		if isCtrlInst(e.inst) {
			if i == count-1 {
				// The closing backedge is taken to the body entry; that is
				// what makes the buffer loop without a BPU access.
				le.pred = prediction{taken: true, target: target, structPred: true}
			} else {
				le.pred = prediction{taken: false, structPred: true}
			}
		}
		body[i] = le
		index[e.pc] = i
	}
	lb.valid = true
	lb.epoch = c.flbEpoch
	lb.start, lb.end = target, end
	lb.body, lb.index = body, index
	lb.mustLeft, lb.left = false, false
	c.stats.LoopFills++
	c.lbRanges = addRange(c.lbRanges, pcRange{lo: target, hi: end})
	c.lbBacks = appendPC(c.lbBacks, br.pc)
}

// serveFullLoop builds at most one fetch block from the loop buffer.  It is
// legal only while fetchPC names an entry of the current-generation body;
// everything else is left to the normal L1I/BPU path.  A hit costs no cache
// or tag access, which is the whole point of the structure.
func (c *Core) serveFullLoop(occ int) (*fullBlock, bool) {
	lb := &c.flb
	if !lb.valid {
		return nil, false
	}
	if lb.epoch != c.flbEpoch {
		// Assertion: a fill from an older generation must never be served.
		panic("core: full loop buffer served from a stale generation")
	}
	pc := c.fetchPC
	if pc < lb.start || pc >= lb.end {
		// The stream left the body without a redirect (defensive): drop the
		// fill and let the normal path refetch.
		c.disarmFullLoop(true)
		return nil, false
	}
	i, ok := lb.index[pc]
	if !ok {
		// A redirect into the middle of a buffered instruction: not a body
		// entry.  The normal fetch path handles the PC safely.
		c.disarmFullLoop(true)
		return nil, false
	}
	room := c.cfg.IbufEntries - occ
	if room <= 0 {
		return nil, false
	}
	n := c.cfg.LoopBufRead
	if n <= 0 {
		n = c.cfg.CoreWidth
	}
	if n > room {
		n = room
	}
	b := &fullBlock{start: pc, end: lb.end, pc: pc, ready: c.now}
	for i < len(lb.body) && len(b.uops) < n {
		e := &lb.body[i]
		b.uops = append(b.uops, c.newLoopUop(&Op{PC: e.pc, Inst: e.inst}, e))
		i++
		npc := e.pc + uint64(e.inst.Len)
		if e.pred.taken {
			npc = e.pred.target
			b.pc = npc
			break
		}
		b.pc = npc
	}
	if len(b.uops) == 0 {
		return nil, false
	}
	c.fetchPC = b.pc
	c.stats.LoopHits++
	c.stats.LoopServed += uint64(len(b.uops))
	c.stats.FetchGroups++
	return b, true
}

// newLoopUop builds a uop served from the loop buffer.  A hit bypasses the
// BPU (manual §7.2.3), so the fill-time prediction is attached directly and
// no table is read; fromLoop also keeps the redirect path from training the
// BPU with a loop-buffer outcome.
func (c *Core) newLoopUop(tr *Op, e *loopEntry) *uop {
	u := c.newUopBase(tr, 0)
	if tr.IsCtrl() {
		u.fromLoop = true
		u.pred = e.pred
		c.stats.LoopCtrlServed++
		if e.pred.taken && e.pred.target < tr.PC {
			c.stats.LoopBackedgeServed++
		}
	}
	return u
}

// makeFullBlock decodes one fetch group starting at the current predicted PC.
// It returns false when the L1I MSHR file has no free entry.
func (c *Core) makeFullBlock(occ int) (*fullBlock, bool) {
	start := c.fetchPC &^ uint64(c.cfg.FetchBytes-1)
	ready, miss, ok := c.fullGroupReady(start)
	if !ok {
		return nil, false
	}
	end := start + uint64(c.cfg.FetchBytes)
	room := c.cfg.IbufEntries - occ
	if room <= 0 {
		return nil, false
	}
	b := &fullBlock{start: start, end: end, pc: c.fetchPC, ready: ready, miss: miss}
	pc := c.fetchPC
	for pc < end && len(b.uops) < room {
		word, err := fetchWord(c.bus, pc)
		if err != nil {
			c.appendFault(b, pc, isa.CauseInstAccess, pc)
			break
		}
		in, derr := isa.Decode(pc, word)
		if derr != nil {
			c.appendFault(b, pc, isa.CauseIllegal, uint64(in.Raw))
			break
		}
		op := &Op{PC: pc, Inst: in}
		u := c.newUop(op, 0)
		b.uops = append(b.uops, u)
		c.recordFetchPath(pc, in, u.pred.taken, u.pred.target)
		if op.IsCtrl() && u.pred.taken {
			// A taken branch closes the straight-line stream; if it is
			// backward it may close an eligible loop body, which the fetch
			// path record can validate statically.
			c.maybeArmFullLoop()
		}
		npc := pc + uint64(in.Len)
		if op.IsCtrl() && u.pred.taken && u.pred.target != 0 {
			pc = u.pred.target
			b.pc = pc
			c.fetchPC = pc
			c.stats.FetchGroups++
			return b, true
		}
		pc = npc
	}
	b.pc = pc
	c.fetchPC = pc
	c.stats.FetchGroups++
	return b, true
}

// appendFault terminates a fetch group with a faulting uop; the front end
// stops launching groups until the trap redirects it.
func (c *Core) appendFault(b *fullBlock, pc, cause, tval uint64) {
	in := isa.Inst{PC: pc, Len: 4, Class: isa.ClassIllegal}
	u := c.newUop(&Op{PC: pc, Inst: in}, 0)
	u.fault, u.archOnly = true, true
	u.faultC, u.faultT = cause, tval
	b.uops = append(b.uops, u)
	b.pc = pc + 4
	c.fetchPC = b.pc
	c.haltFetch = true
}

// fullGroupReady performs the L1I/L2 access for the fetch group at start and
// returns its ready cycle, whether it waited on a miss, and false when the
// MSHR file has no free entry (the access must be retried).
func (c *Core) fullGroupReady(start uint64) (ready int64, miss, ok bool) {
	now := c.now
	line := start &^ uint64(c.cfg.L1LineB-1)
	if c.l1i.resident(start) {
		ready, _, _, _ = c.l1i.lookup(start, now, 0)
	} else {
		lat, _ := c.l2.access(line, now)
		var newMiss bool
		ready, miss, newMiss, ok = c.l1i.lookup(start, now, lat+2)
		if !ok {
			return 0, false, false
		}
		if miss {
			c.stats.L1IMiss++
		}
		_ = newMiss
	}
	way := c.l1i.peekWay(start)
	if way < 0 {
		way = c.l1i.victimWay(start)
	}
	scan := int64(c.l1iScanCost(start, way))
	ready += int64(c.cfg.FetchExtraLat) + int64(c.cfg.FetchGroupPenalty) + scan
	if c.cfg.FetchTagPortShared {
		// One L1I tag read port shared by F1/F2: the next group's scan waits
		// for the previous one (frontend.md §3, the shipped RTL's serial scan).
		base := c.now
		if c.tagBusyUntil > base {
			// Another group's tag access owns the port/bank this cycle.
			c.stats.WayBankConflictCycles++
			base = c.tagBusyUntil
		}
		c.tagBusyUntil = base + scan + 1
		ready += base - c.now
	}
	return ready, miss, true
}

// fullIssue executes one uop's datapath at issue.  It reads the renamed
// sources from pregVal, computes branch/address/ALU facts with isa.Compute and
// returns false when the LSU must retry (no MSHR, or an ordered-store stall).
func (c *Core) fullIssue(u *uop, now int64) bool {
	in := u.op.Inst
	for k := 0; k < u.nsrc; k++ {
		u.srcVal[k] = c.pregVal[u.srcPreg[k]]
	}
	rs1, rs2 := u.srcVal[0], u.srcVal[1]
	dst, next, taken, ok := isa.Compute(in, rs1, rs2)
	if in.FpOp != isa.FpNone && in.Class != isa.ClassLoad && in.Class != isa.ClassStore {
		ok = false // FP ALU/convert/compare executes at commit
	}
	if ok {
		u.op.NextPC = next
		u.op.Taken = next != in.PC+uint64(in.Len)
		if in.Class == isa.ClassBranch {
			u.op.Taken = taken
		}
		u.dstVal = dst
	}

	switch u.fu {
	case fuALU:
		u.doneAt = now + int64(c.cfg.AluLatency)
	case fuCSR:
		// CSR/system/fence: executed in program order at commit.
		u.archOnly = true
		u.doneAt = now + 1
	case fuBranch:
		u.doneAt = now + 1
	case fuMul:
		u.doneAt = now + int64(c.cfg.MulLatency)
	case fuDiv:
		lat := int64(16)
		if in.Raw&0x7f == 0x3b {
			lat = 8
		}
		u.doneAt = now + lat
		c.divUop = u
	case fuFP:
		u.archOnly = true
		u.doneAt = now + int64(c.cfg.FpLatency)
	case fuStore:
		return c.fullStoreIssue(u, now, dst)
	case fuLoad:
		return c.fullLoadIssue(u, now, dst)
	}
	return true
}

// fullLoadIssue computes the effective address, obtains the value (with
// store-to-load forwarding from the SQ) and applies the same L1D timing rules
// as the trace path.
func (c *Core) fullLoadIssue(u *uop, now int64, addr uint64) bool {
	in := u.op.Inst
	u.op.Addr = addr
	u.op.HasMem = true
	size := in.MemSize
	if size == 0 || size > 8 {
		u.fault, u.archOnly, u.faultC, u.faultT = true, true, isa.CauseLoadAccess, addr
		u.doneAt = now + 1
		return true
	}
	misaligned := addr%uint64(size) != 0
	if misaligned && c.arch.CSR[isa.CsrMxstatus]&isa.MxstatusMM == 0 {
		u.fault, u.archOnly, u.faultC, u.faultT = true, true, isa.CauseLoadMisalign, addr
		u.doneAt = now + 1
		return true
	}
	if c.storeHazard(u) {
		u.issued = false
		u.retryAt = now + 2
		c.stats.Replays++
		return false
	}
	if !c.claimL1DPort() {
		u.issued = false
		u.retryAt = now + 1
		c.stats.L1DPortStalls++
		return false
	}
	v, overlap, full, err := c.fullLoadValue(u, misaligned)
	if err != nil {
		u.fault, u.archOnly, u.faultC, u.faultT = true, true, isa.CauseLoadAccess, addr
		u.doneAt = now + 1
		return true
	}
	if in.FpOp == isa.FpLoadH {
		u.dstVal = ^uint64(0xffff) | v&0xffff
	} else {
		u.dstVal = extendLoad(v, size, in.Signed)
	}
	if overlap && !full {
		c.stats.PartialForwards++
	}
	if full {
		c.stats.Forwarded++
		u.doneAt = now + c.forwardedLoadLat()
		return true
	}
	line := addr &^ uint64(c.cfg.L1LineB-1)
	if c.l1d.resident(addr) {
		ready, _, _, _ := c.l1d.lookup(addr, now+1, 0)
		u.doneAt = ready
		return true
	}
	lat, l2miss := c.l2.access(line, now)
	ready, miss, newMiss, ok := c.l1d.lookup(addr, now+1, lat+1)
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
	return true
}

// fullLoadValue reads a load's value from memory and overlays every older
// in-flight store that covers part of it.  It reports whether any store
// supplied bytes and whether one store covered the load completely (the
// full-forwarding timing case, equivalent to forwarding()).  A misaligned
// access is serviced byte-wise when mxstatus.MM allows it.
func (c *Core) fullLoadValue(ld *uop, misaligned bool) (v uint64, overlap, full bool, err error) {
	addr, size := ld.op.Addr, ld.op.Inst.MemSize
	lo, hi := addr, addr+uint64(size)

	// If the youngest older store that overlaps the load covers it completely,
	// its bytes are the final value and the memory read can be skipped.  A
	// younger partial store must invalidate that shortcut (it is found by the
	// same scan because the SQ is in program order).
	var newest *sqEntry
	for _, e := range c.sq {
		if !e.valid || e.seq >= ld.seq || !e.addrValid {
			continue
		}
		if e.addr < hi && lo < e.addr+uint64(e.size) {
			newest = e
		}
	}
	if newest != nil && lo >= newest.addr && hi <= newest.addr+uint64(newest.size) {
		return newest.data >> (8 * (lo - newest.addr)), true, true, nil
	}

	if misaligned {
		for i := uint8(0); i < size; i++ {
			b, e := c.bus.Read(addr+uint64(i), 1)
			if e != nil {
				return 0, false, false, e
			}
			v |= b << (8 * i)
		}
	} else {
		var e error
		v, e = c.bus.Read(addr, size)
		if e != nil {
			return 0, false, false, e
		}
	}

	// Overlay older stores in program order: the youngest overlapping store
	// supplies the bytes it covers.
	for _, e := range c.sq {
		if !e.valid || e.seq >= ld.seq || !e.addrValid {
			continue
		}
		elo, ehi := e.addr, e.addr+uint64(e.size)
		if ehi <= lo || hi <= elo {
			continue
		}
		overlap = true
		for off := uint64(0); off < uint64(size); off++ {
			a := addr + off
			if a < elo || a >= ehi {
				continue
			}
			b := (e.data >> (8 * (a - elo))) & 0xff
			v = v&^(uint64(0xff)<<(8*off)) | b<<(8*off)
		}
	}
	return v, overlap, false, nil
}

// fullStoreIssue computes a store's address/data and parks the bytes in its SQ
// entry.  The SQ entry is not written to memory until the store retires.
func (c *Core) fullStoreIssue(u *uop, now int64, addr uint64) bool {
	in := u.op.Inst
	if !c.claimL1DStorePort() {
		u.issued = false
		u.retryAt = now + 1
		c.stats.L1DStoreRMWStalls++
		return false
	}
	u.op.Addr = addr
	u.op.HasMem = true
	u.doneAt = now + 2 // E1 address, E2 tag, M1 data
	if c.cfg.L1DEccRMW {
		u.doneAt++ // the re-encode read costs the write stage
	}
	if u.sq != nil {
		u.sq.addr = addr
		u.sq.addrValid = true
		u.sq.size = in.MemSize
	}
	if in.Class != isa.ClassStore {
		// AMO/LR/SC are read-modify-write operations: execute at commit with
		// the architectural state, like CSR/system.
		u.archOnly = true
		if c.cfg.MDPEnabled {
			c.fullMDPCheck(u)
		}
		return true
	}
	d := u.srcVal[1]
	if in.FpOp == isa.FpStoreH {
		d &= 0xffff
	}
	u.storeData = d
	u.strb = strobe(in.MemSize)
	u.op.SData = d
	if u.sq != nil {
		u.sq.data, u.sq.strb = d, u.strb
	}
	if addr%uint64(in.MemSize) != 0 && c.arch.CSR[isa.CsrMxstatus]&isa.MxstatusMM == 0 {
		u.fault, u.archOnly, u.faultC, u.faultT = true, true, isa.CauseStoreMisalign, addr
	}
	if c.cfg.MDPEnabled {
		c.fullMDPCheck(u)
	}
	return true
}

// fullStoreAddr computes a not-yet-issued store's effective address from its
// renamed base register when that base is already available.  It is the
// dynamic-mode counterpart of the trace model's dispatch-time address, and
// lets a load decide whether an unresolved older store can alias it.
func (c *Core) fullStoreAddr(st *uop) (uint64, bool) {
	if st.sq != nil && st.sq.addrValid {
		return st.sq.addr, true
	}
	if st.nsrc < 1 || st.srcPreg[0] < 0 || st.srcPreg[0] >= len(c.pregReady) {
		return 0, false
	}
	if c.pregReady[st.srcPreg[0]] > c.now {
		return 0, false
	}
	base := c.pregVal[st.srcPreg[0]]
	if st.op.Inst.Class == isa.ClassAmo || st.op.Inst.Class == isa.ClassLrSc {
		return base, true
	}
	return base + uint64(st.op.Inst.Imm), true
}

// fullMDPCheck looks for an already-issued younger load that overlapped st.
// Its value may have been consumed by dependents, so the only exact repair is
// a memory-order replay: squash everything younger than the store and refetch
// from its successor, where the resolved address is visible.
func (c *Core) fullMDPCheck(st *uop) {
	if st.op.Inst.MemSize == 0 {
		return
	}
	lo, hi := st.op.Addr, st.op.Addr+uint64(st.op.Inst.MemSize)
	capn := c.cfg.RobEntries
	for i := 0; i < c.robCount; i++ {
		u := c.rob[(c.robHead+i)%capn].u
		// A younger load cannot have retired before this store (in-order
		// commit), so it is repairable even if its value already completed or
		// was consumed by dependents.
		if u == nil || u.fu != fuLoad || u.seq <= st.seq || !u.issued {
			continue
		}
		ulo, uhi := u.op.Addr, u.op.Addr+uint64(u.op.Inst.MemSize)
		if uhi <= lo || hi <= ulo {
			continue
		}
		c.stats.MDPConflict++
		c.stats.MDPReplays++
		c.stats.Replays++
		// Apply after the issue loop has rebuilt all queues: squashing from
		// inside it would invalidate the slices the loop is walking.
		c.pendSquash = st
		c.pendTarget = st.op.NextPC
		return
	}
}

// applyFullSquash performs a redirect queued by fullMDPCheck.
func (c *Core) applyFullSquash(now int64) {
	b := c.pendSquash
	if b == nil {
		return
	}
	c.pendSquash = nil
	c.stats.FlushCycles++
	c.noteFlush("mdp-conflict", b.op.PC, c.pendTarget)
	c.flushFull(b, c.pendTarget, false)
}

// commitFull applies one uop's architectural effects at retirement.  It
// returns true when the uop raised a precise trap and was removed from the
// pipeline (with everything younger); the caller must stop retiring this
// cycle.
func (c *Core) commitFull(u *uop, now int64) bool {
	in := u.op.Inst
	if u.fault {
		c.fullTrap(u, u.faultC, u.faultT)
		return true
	}
	if u.archOnly {
		// Execute in program order against the architectural state.  Sources
		// are the committed registers, which is exactly the state this uop
		// must observe at this point in the stream.
		c.arch.PC = in.PC
		next, t := isa.Exec(c.arch, in, c.bus)
		if t != nil {
			c.fullTrap(u, t.Cause, t.Tval)
			return true
		}
		if u.dst >= 0 && u.rd != 0 {
			if u.fpDst {
				c.pregVal[u.dst] = c.arch.F[u.rd]
			} else {
				c.pregVal[u.dst] = c.arch.X[u.rd]
			}
			c.pregReady[u.dst] = now
		}
		rec := RetireRecord{PC: in.PC, Rd: in.Rd}
		if u.fpDst {
			rec.Val = c.arch.F[in.Rd]
		} else {
			rec.Val = c.arch.X[in.Rd]
		}
		c.logRetire(rec)
		if next != in.PC+uint64(in.Len) {
			// mret/sret changes the architectural PC at commit.
			c.stats.FlushCycles++
			c.noteFlush("commit-redirect", in.PC, next)
			c.squashYounger(u)
			c.fetchPC = next
			c.fgs = nil
			c.fibuf = nil
			c.haltFetch = false
		}
		c.arch.PC = next
		return false
	}
	if u.rd != 0 {
		if u.fpDst {
			c.arch.F[u.rd] = u.dstVal
		} else {
			c.arch.X[u.rd] = u.dstVal
		}
	}
	rec := RetireRecord{PC: in.PC, Rd: in.Rd, Val: u.dstVal}
	switch in.Class {
	case isa.ClassStore:
		rec.Store, rec.Addr, rec.Size, rec.Data = true, u.op.Addr, in.MemSize, u.storeData
	case isa.ClassLoad:
		rec.Addr, rec.Size = u.op.Addr, in.MemSize
	}
	c.logRetire(rec)
	if in.Class == isa.ClassStore {
		if err := c.fullWrite(u.op.Addr, in.MemSize, u.storeData); err != nil {
			c.fullTrap(u, isa.CauseStoreAccess, u.op.Addr)
			return true
		}
		if c.stopStore != nil && c.stopStore(u.op.Addr) {
			c.halted = true
			c.haltFetch = true
			c.stats.FlushCycles++
			c.noteFlush("halt", in.PC, u.op.Addr)
			c.squashYounger(u)
		}
	}
	return false
}

// fullWrite performs the architectural store (byte-wise when misaligned and
// mxstatus.MM allows it).
func (c *Core) fullWrite(addr uint64, size uint8, data uint64) error {
	if addr%uint64(size) == 0 {
		return c.bus.Write(addr, size, data)
	}
	for i := uint8(0); i < size; i++ {
		if err := c.bus.Write(addr+uint64(i), 1, data>>(8*i)); err != nil {
			return err
		}
	}
	return nil
}

// fullTrap takes a precise synchronous trap for the instruction in u: the
// architectural PC is redirected through isa.EnterTrap, every younger uop is
// squashed, and u itself is dropped without retiring.
func (c *Core) fullTrap(u *uop, cause, tval uint64) {
	c.arch.PC = u.op.PC
	isa.EnterTrap(c.arch, cause, tval)

	c.squashYounger(u)
	// Undo u's own rename: it must not leave its physical destination in the
	// map, and it never writes its architectural register.
	if u.rd != 0 && u.dst >= 0 {
		c.rat[u.rd] = u.oldPreg
	}
	c.reclaim(u)
	c.removeLQ(u.lq)
	if u.sq != nil {
		c.removeSQ(u.sq)
	}
	slot := &c.rob[c.robHead]
	slot.u = nil
	slot.done = false
	c.robCount--
	c.robHead = (c.robHead + 1) % c.cfg.RobEntries

	c.fetchPC = c.arch.PC
	c.fgs = nil
	c.fibuf = nil
	c.haltFetch = false
	c.pendSquash = nil
	c.stats.FlushCycles++
	c.noteFlush("trap", u.op.PC, c.arch.PC)
}

// extendLoad sign-extends a size-byte memory value.
func extendLoad(v uint64, size uint8, signed bool) uint64 {
	if !signed {
		return v
	}
	switch size {
	case 1:
		return uint64(int64(int8(v)))
	case 2:
		return uint64(int64(int16(v)))
	case 4:
		return uint64(int64(int32(v)))
	}
	return v
}

// strobe returns the byte enables of a store of the given size.
func strobe(size uint8) uint8 {
	if size >= 8 {
		return 0xff
	}
	return uint8(1<<size) - 1
}
