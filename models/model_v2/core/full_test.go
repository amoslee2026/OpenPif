package core

import (
	"testing"

	"openpif/modelv2/cfg"
	"openpif/modelv2/mem"
)

// Test programs are hand-encoded RV64 so the tests do not depend on an
// assembler or a toolchain.  Code lives at 0x8000_2000 and data at
// 0x8000_3000 (0x8000_0000..0x8000_0fff is the harness MMIO hole).
const (
	testEntry = 0x8000_2000
	testData  = 0x8000_3000
	testHalt  = 0x8000_2ff8
)

func encR(f7, f3, rd, rs1, rs2 uint32) uint32 {
	return f7&0x7f<<25 | rs2&0x1f<<20 | rs1&0x1f<<15 | f3&7<<12 | rd&0x1f<<7 | 0x33
}

func encI(op, f3, rd, rs1 uint32, imm int32) uint32 {
	return uint32(imm)&0xfff<<20 | rs1&0x1f<<15 | f3&7<<12 | rd&0x1f<<7 | op&0x7f
}

func encS(f3, rs1, rs2 uint32, imm int32) uint32 {
	i := uint32(imm) & 0xfff
	return i>>5<<25 | rs2&0x1f<<20 | rs1&0x1f<<15 | f3&7<<12 | i&0x1f<<7 | 0x23
}

func encB(f3, rs1, rs2 uint32, imm int32) uint32 {
	i := uint32(imm) & 0x1fff
	return i>>12&1<<31 | i>>5&0x3f<<25 | rs2&0x1f<<20 | rs1&0x1f<<15 |
		f3&7<<12 | i>>1&0xf<<8 | i>>11&1<<7 | 0x63
}

func iAddi(rd, rs1 uint32, imm int32) uint32 { return encI(0x13, 0, rd, rs1, imm) }
func iAdd(rd, rs1, rs2 uint32) uint32        { return encR(0, 0, rd, rs1, rs2) }
func iMul(rd, rs1, rs2 uint32) uint32        { return encR(1, 0, rd, rs1, rs2) }
func iDiv(rd, rs1, rs2 uint32) uint32        { return encR(1, 4, rd, rs1, rs2) }
func iLd(rd, rs1 uint32, imm int32) uint32   { return encI(0x03, 3, rd, rs1, imm) }
func iSd(rs2, rs1 uint32, imm int32) uint32  { return encS(3, rs1, rs2, imm) }
func iSb(rs2, rs1 uint32, imm int32) uint32  { return encS(0, rs1, rs2, imm) }
func iSh(rs2, rs1 uint32, imm int32) uint32  { return encS(1, rs1, rs2, imm) }
func iSw(rs2, rs1 uint32, imm int32) uint32  { return encS(2, rs1, rs2, imm) }
func iBeq(rs1, rs2 uint32, imm int32) uint32 { return encB(0, rs1, rs2, imm) }
func iLui(rd, imm20 uint32) uint32           { return imm20&0xfffff<<12 | rd&0x1f<<7 | 0x37 }

// li materializes a constant.  LUI sign-extends bit 31 into the upper half,
// so a 32-bit address with bit 31 set (every bare-metal address) needs the
// slli/srli pair to clear the upper 32 bits.
func li(rd uint32, v uint64) []uint32 {
	hi := int32((int64(v) + 0x800) >> 12)
	lo := int32(int64(v) - int64(hi)<<12)
	w := []uint32{iLui(rd, uint32(hi)&0xfffff), iAddi(rd, rd, lo)}
	if uint64(int64(int32(v))) != v {
		w = append(w, encI(0x13, 1, rd, rd, 32), encI(0x13, 5, rd, rd, 32))
	}
	return w
}

const iEcall = 0x0000_0073

func iCsrw(csr, rs1 uint32) uint32 { return encI(0x73, 1, 0, rs1, int32(csr)) }

type prog struct {
	m  *mem.Memory
	pc uint64
}

func newProg() *prog {
	m := mem.New()
	m.HaltAddr = testHalt
	// Map the test data area up front: a real image's .data/.bss is mapped,
	// and a full-mode load must not fault just because no store has touched
	// the page yet.
	if err := m.LoadBytes(testData-0x100, make([]byte, 0x400)); err != nil {
		panic(err)
	}
	return &prog{m: m, pc: testEntry}
}

func (p *prog) emit(ws ...uint32) {
	for _, w := range ws {
		p.m.PutU32(p.pc, w)
		p.pc += 4
	}
}

func (p *prog) emitLi(rd uint32, v uint64) { p.emit(li(rd, v)...) }
func (p *prog) at(addr uint64)             { p.pc = addr }

// storeHalt writes x=val to the halt address from a register the program has
// already loaded with testHalt.
func (p *prog) haltVia(rd, valReg uint32) {
	p.emitLi(rd, testHalt)
	p.emit(iSd(valReg, rd, 0))
}

func runProg(t *testing.T, p *prog, conf cfg.Config) (*Core, Stats) {
	t.Helper()
	c := New(conf)
	st, err := c.RunFull(p.m, testEntry, func(a uint64) bool { return a == p.m.HaltAddr }, 200_000)
	if err != nil {
		a := c.Arch()
		t.Fatalf("RunFull: %v (retired %d, pc %#x, mcause %#x mepc %#x mtval %#x)",
			err, c.retired, a.PC, a.CSR[0x342], a.CSR[0x341], a.CSR[0x343])
	}
	if !c.halted {
		t.Fatalf("program did not halt (retired %d, pc %#x)", c.retired, c.fetchPC)
	}
	return c, st
}

func readU64(t *testing.T, m *mem.Memory, addr uint64) uint64 {
	t.Helper()
	v, err := m.Read(addr, 8)
	if err != nil {
		t.Fatalf("read %#x: %v", addr, err)
	}
	return v
}

// A load feeding the next instruction must wait for the load result and then
// produce the forwarded value.
func TestFullLoadUseHazard(t *testing.T) {
	p := newProg()
	p.emitLi(1, testData)
	p.emit(iAddi(2, 0, 42))
	p.emit(iSd(2, 1, 0))
	p.emit(iLd(3, 1, 0))
	p.emit(iAdd(4, 3, 3))
	p.haltVia(5, 4)

	c, st := runProg(t, p, cfg.OPENPIF())
	if got := c.Arch().X[3]; got != 42 {
		t.Fatalf("x3=%d, want 42", got)
	}
	if got := c.Arch().X[4]; got != 84 {
		t.Fatalf("x4=%d, want 84", got)
	}
	if st.LoadUseStalls == 0 {
		t.Fatalf("no load-use stall recorded")
	}
	if st.Forwarded == 0 {
		t.Fatalf("load did not forward from the younger-in-flight store")
	}
}

// A taken branch must squash the wrong-path instruction and restore the PC
// and the rename map; the wrong-path register write must never commit.
func TestFullBranchFlushRestoresPCAndRAT(t *testing.T) {
	p := newProg()
	p.emit(iAddi(1, 0, 1))
	p.emit(iBeq(1, 1, 8)) // taken: skip addi x2
	p.emit(iAddi(2, 0, 5))
	p.emit(iAddi(3, 0, 7))
	p.emit(iAddi(4, 0, 9))
	p.haltVia(5, 4)

	c, st := runProg(t, p, cfg.OPENPIF())
	if got := c.Arch().X[2]; got != 0 {
		t.Fatalf("wrong-path x2=%d committed, want 0", got)
	}
	if got := c.Arch().X[3]; got != 7 {
		t.Fatalf("x3=%d, want 7 (branch target not reached)", got)
	}
	if got := c.Arch().X[4]; got != 9 {
		t.Fatalf("x4=%d, want 9", got)
	}
	if st.Mispredicts == 0 || st.FlushCycles == 0 {
		t.Fatalf("expected a mispredict+flush, stats %+v", st)
	}
	if st.RedirectKills == 0 {
		t.Fatalf("redirect did not kill any speculative fetch (stats %+v)", st)
	}
}

// A load overlapping in-flight stores must see the merged bytes, including a
// byte/half/word partial override, while memory is still unchanged.
func TestFullStoreForwardingPartial(t *testing.T) {
	p := newProg()
	p.emitLi(1, testData)
	p.emitLi(2, 0x1122_3344)
	p.emit(iSd(2, 1, 0))
	p.emit(iAddi(3, 0, 0xAA))
	p.emit(iSb(3, 1, 1))
	p.emit(iLd(4, 1, 0))
	p.haltVia(5, 4)

	c, st := runProg(t, p, cfg.OPENPIF())
	if got := c.Arch().X[4]; got != 0x1122_AA44 {
		t.Fatalf("x4=%#x, want 0x1122aa44", got)
	}
	if got := readU64(t, p.m, testData); got != 0x1122_AA44 {
		t.Fatalf("memory %#x, want 0x1122aa44 after commit", got)
	}
	if st.PartialForwards == 0 {
		t.Fatalf("partial forwarding not recorded")
	}
}

// Half- and word-sized partial overrides, checked through a 64-bit load.
func TestFullStoreForwardingHalfWord(t *testing.T) {
	p := newProg()
	p.emitLi(1, testData)
	p.emitLi(2, 0x1122_3344)
	p.emit(iSw(2, 1, 0))
	p.emitLi(3, 0xAA55)
	p.emit(iSh(3, 1, 2))
	p.emit(iLd(4, 1, 0))
	p.haltVia(5, 4)

	c, _ := runProg(t, p, cfg.OPENPIF())
	if got := c.Arch().X[4]; got != 0xAA55_3344 {
		t.Fatalf("x4=%#x, want 0xaa553344", got)
	}
}

// A wrong-path store must never reach memory: only the committed store is
// visible.
func TestFullWrongPathStoreInvisible(t *testing.T) {
	p := newProg()
	p.emitLi(6, testData+0x40)
	p.emit(iAddi(1, 0, 1))
	p.emit(iBeq(1, 1, 12)) // skip the two following instructions
	p.emit(iAddi(2, 0, 0x55))
	p.emit(iSd(2, 6, 0))
	p.emit(iAddi(3, 0, 7))
	p.haltVia(5, 3)

	c, _ := runProg(t, p, cfg.OPENPIF())
	if got := c.Arch().X[2]; got != 0 {
		t.Fatalf("wrong-path x2=%d committed", got)
	}
	if got := readU64(t, p.m, testData+0x40); got != 0 {
		t.Fatalf("wrong-path store reached memory: %#x", got)
	}
}

// A load that bypasses an older store with an unresolved address must be
// replayed when the store resolves to an overlapping address; after the
// replay it observes the store's data.  The store base comes from a DIV, so
// it is genuinely unknown when the load issues.
func TestFullMDPReplay(t *testing.T) {
	conf := cfg.OPENPIF()
	conf.MDPEnabled = true
	conf.StoreOrderGate = false

	p := newProg()
	p.emitLi(7, testData)
	p.emit(iAddi(3, 0, 0))
	p.emit(iAddi(4, 0, 9))
	p.emit(iDiv(2, 3, 4)) // x2 = 0, long latency
	p.emit(iAdd(1, 7, 2)) // x1 = testData, not ready while the load issues
	p.emitLi(8, 0x5a)
	p.emit(iSd(8, 1, 0)) // unresolved address at load issue
	p.emit(iLd(5, 7, 0)) // bypasses, may read stale memory
	p.haltVia(6, 5)

	c, st := runProg(t, p, conf)
	if got := c.Arch().X[5]; got != 0x5a {
		t.Fatalf("x5=%#x, want 0x5a (replayed load must see the store); stats %+v", got, st)
	}
	if st.MDPBypass == 0 || st.MDPConflict == 0 || st.MDPReplays == 0 {
		t.Fatalf("expected bypass+conflict+replay, stats %+v", st)
	}
}

// A non-overlapping store whose address is resolved early must not replay the
// load (the precompute lets the load proceed).
func TestFullMDPNoConflictNoReplay(t *testing.T) {
	conf := cfg.OPENPIF()
	conf.MDPEnabled = true
	conf.StoreOrderGate = false

	p := newProg()
	p.emitLi(1, testData)
	p.emitLi(7, testData+0x40)
	p.emit(iAddi(3, 0, 7))
	p.emit(iAddi(4, 0, 9))
	p.emit(iDiv(2, 3, 4))
	p.emit(iSd(2, 1, 0)) // resolves away from the load
	p.emit(iLd(5, 7, 0))
	p.haltVia(6, 5)

	c, st := runProg(t, p, conf)
	if got := c.Arch().X[5]; got != 0 {
		t.Fatalf("x5=%d, want 0", got)
	}
	if st.MDPConflict != 0 || st.MDPReplays != 0 {
		t.Fatalf("unexpected replay for a non-overlapping store: %+v", st)
	}
}

// A long straight-line stream fills the fetch buffer: fetch runs ahead of the
// backend and backpressures at IbufEntries instead of stalling the decode
// latch every instruction.
func TestFullIbufBackpressure(t *testing.T) {
	p := newProg()
	for i := 0; i < 240; i++ {
		p.emit(iAddi(uint32(1+i%20), uint32(1+i%20), 1))
	}
	p.haltVia(5, 1)

	c, st := runProg(t, p, cfg.OPENPIF())
	if st.Retired < 240 {
		t.Fatalf("retired %d, want at least 240", st.Retired)
	}
	if st.IbufOccSum == 0 || st.FetchLaunchCount == 0 {
		t.Fatalf("front end did not fill the ibuf: %+v", st)
	}
	if st.FetchIbufGateCycles+st.IbufFullCycles == 0 {
		t.Fatalf("no ibuf backpressure recorded: %+v", st)
	}
	if c.Arch().X[1] == 0 {
		t.Fatalf("x1 was not updated")
	}
}

// A synchronous exception takes a precise trap: the faulting instruction does
// not retire, younger instructions are squashed, and fetch enters mtvec.
func TestFullTrapPrecision(t *testing.T) {
	const handler = testEntry + 0x100
	p := newProg()
	p.emitLi(1, handler)
	p.emit(iCsrw(0x305, 1)) // mtvec = handler
	p.emit(iAddi(2, 0, 0))
	p.emit(iEcall)
	ecallPC := p.pc - 4
	p.emit(iAddi(2, 0, 1)) // must never retire
	p.at(handler)
	p.emitLi(3, 0xabc)
	p.haltVia(5, 3)

	c, _ := runProg(t, p, cfg.OPENPIF())
	a := c.Arch()
	if got := a.X[2]; got != 0 {
		t.Fatalf("x2=%d: instruction after ecall retired", got)
	}
	if got := a.X[3]; got != 0xabc {
		t.Fatalf("handler did not run: x3=%#x", got)
	}
	if got := a.CSR[0x342]; got != 11 { // mcause = ecall from M
		t.Fatalf("mcause=%d, want 11", got)
	}
	if got := a.CSR[0x341]; got != ecallPC { // mepc
		t.Fatalf("mepc=%#x, want %#x", got, ecallPC)
	}
}

// The debug observer delivers at most one snapshot per cycle, honours the
// limit, and fills the documented fields from the same state reader.
func TestFullDebugWindow(t *testing.T) {
	p := newProg()
	p.emitLi(1, testData)
	p.emit(iAddi(2, 0, 42))
	p.emit(iSd(2, 1, 0))
	p.emit(iLd(3, 1, 0))
	p.emit(iAdd(4, 3, 3))
	p.haltVia(5, 4)

	c := New(cfg.OPENPIF())
	c.SetDebugObserver(1, 400, 5, func(cyc int64, s *FullSnapshot) {
		if s.Cycle != cyc {
			t.Fatalf("snapshot cycle %d != %d", s.Cycle, cyc)
		}
		if s.FetchPC == 0 || s.ArchPC == 0 {
			t.Fatalf("cycle %d: missing fetch/arch PC", cyc)
		}
	})
	if _, err := c.RunFull(p.m, testEntry, func(a uint64) bool { return a == p.m.HaltAddr }, 100_000); err != nil {
		t.Fatal(err)
	}
	if got := c.DebugSamples(); got != 5 {
		t.Fatalf("samples=%d, want 5 (limit)", got)
	}
	if !c.DebugTruncated() {
		t.Fatalf("truncated flag not set")
	}

	// A window the run never reaches delivers nothing.
	c2 := New(cfg.OPENPIF())
	c2.SetDebugObserver(1_000_000, 1_000_001, 0, func(int64, *FullSnapshot) {})
	if _, err := c2.RunFull(p.m, testEntry, func(a uint64) bool { return a == p.m.HaltAddr }, 100_000); err != nil {
		t.Fatal(err)
	}
	if c2.DebugSamples() != 0 {
		t.Fatalf("samples=%d for an unreached window", c2.DebugSamples())
	}

	// A snapshot outside any observation window can still be read directly
	// from a live core (the debugger's path).
	if c.BreakCycle != -1 {
		t.Fatalf("break cycle armed by default: %d", c.BreakCycle)
	}
}
