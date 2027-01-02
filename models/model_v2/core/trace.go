package core

import (
	"fmt"

	"openpif/modelv2/isa"
)

// Op is one instruction of the program-order execution trace.  The functional
// half of the model builds it with isa.Decode/Exec; the timing half only needs
// the resolved control-flow and memory facts.
type Op struct {
	PC     uint64
	Inst   isa.Inst
	NextPC uint64 // architectural next PC
	Taken  bool   // NextPC != PC+Len (control transfer taken/jump)
	HasMem bool
	Addr   uint64 // load/store effective address
	SData  uint64 // store data
}

// IsCtrl reports whether the instruction changes control flow.
func (o *Op) IsCtrl() bool {
	switch o.Inst.Class {
	case isa.ClassBranch, isa.ClassJal, isa.ClassJalr:
		return true
	}
	return false
}

// IsLoad / IsStore classify memory operations (AMOs are treated as stores).
func (o *Op) IsLoad() bool { return o.Inst.Class == isa.ClassLoad }
func (o *Op) IsStore() bool {
	switch o.Inst.Class {
	case isa.ClassStore, isa.ClassAmo, isa.ClassLrSc:
		return true
	}
	return false
}

// fetchWord reads the 32-bit little-endian instruction word at pc.  pc is
// always 2-byte aligned; the bus contract only guarantees natural alignment,
// so an aligned 2-byte-pair path is used for 2-mod-4 addresses.
func fetchWord(bus isa.Bus, pc uint64) (uint32, error) {
	if pc&3 == 0 {
		v, err := bus.Read(pc, 4)
		if err != nil {
			return 0, err
		}
		return uint32(v), nil
	}
	lo, err := bus.Read(pc, 2)
	if err != nil {
		return 0, err
	}
	hi, err := bus.Read(pc+2, 2)
	if err != nil {
		return 0, err
	}
	return uint32(lo) | uint32(hi)<<16, nil
}

// BuildTrace executes the program from entry in program order until stop
// reports true (normally a write to tohost) and returns the trace.
//
// The trace is the timing model's only source of control-flow truth; it also
// carries the effective addresses that AES/LSU timing would otherwise have to
// recompute, so the timing path never needs architectural register values.
func BuildTrace(bus isa.Bus, entry uint64, stop func() bool, limit uint64) ([]Op, *isa.State, error) {
	st := isa.NewState(entry)
	ops := make([]Op, 0, 1<<18)
	for {
		if uint64(len(ops)) >= limit {
			return ops, st, fmt.Errorf("core: trace limit %d reached at pc %#x", limit, st.PC)
		}
		pc := st.PC
		word, err := fetchWord(bus, pc)
		if err != nil {
			return ops, st, fmt.Errorf("core: fetch pc %#x: %w", pc, err)
		}
		in, err := isa.Decode(pc, word)
		if err != nil {
			return ops, st, fmt.Errorf("core: decode pc %#x word %#08x: %w", pc, word, err)
		}
		op := Op{PC: pc, Inst: in}
		// The runner drives mcycle; the ISS uses mcycle=retired and CoreMark's
		// time_in_secs()/printf path depends on it, so the instruction stream
		// matches only with the same rule.
		st.CSR[isa.CsrMcycle] = st.Retired
		switch in.Class {
		case isa.ClassLoad:
			op.HasMem = true
			op.Addr = st.X[in.Rs1] + uint64(in.Imm)
		case isa.ClassStore:
			op.HasMem = true
			op.Addr = st.X[in.Rs1] + uint64(in.Imm)
			op.SData = st.X[in.Rs2]
		case isa.ClassAmo, isa.ClassLrSc:
			op.HasMem = true
			op.Addr = st.X[in.Rs1]
			op.SData = st.X[in.Rs2]
		}
		next, trap := isa.Exec(st, in, bus)
		if trap != nil {
			return ops, st, fmt.Errorf("core: trap %#x tval %#x at pc %#x",
				trap.Cause, trap.Tval, pc)
		}
		op.NextPC = next
		op.Taken = next != pc+uint64(in.Len)
		ops = append(ops, op)
		if stop != nil && stop() {
			return ops, st, nil
		}
	}
}
