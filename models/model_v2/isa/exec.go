package isa

import "math/bits"

// Exec executes one decoded instruction against the architectural state.
// It returns the next PC (pc+Len for sequential instructions, the branch/jump
// target for control transfers) and a trap for synchronous exceptions.
//
// Memory accesses go through bus; bus errors are reported as access faults.
func Exec(st *State, in Inst, bus Bus) (uint64, *Trap) {
	next := in.PC + uint64(in.Len)
	trap := func(cause, tval uint64) (uint64, *Trap) {
		return next, &Trap{Cause: cause, Tval: tval}
	}
	rdv := func() uint64 { return 0 }
	_ = rdv
	setRd := func(v uint64) {
		if in.Rd != 0 {
			st.X[in.Rd] = v
		}
	}
	rs1v := st.X[in.Rs1]
	rs2v := st.X[in.Rs2]

	retire := func() (uint64, *Trap) {
		st.PC = next
		st.Retired++
		// instret follows retirement; mcycle is driven by the runner.  A write
		// to minstret in this instruction suppresses its own increment.
		if st.skipInstret {
			st.skipInstret = false
		} else {
			st.CSR[CsrMinstret]++
		}
		return next, nil
	}

	if in.FpOp != FpNone {
		if t := execFP(st, in, bus); t != nil {
			return next, t
		}
		return retire()
	}

	switch in.Class {
	case ClassNop, ClassFence:
		// fence / fence.i / nop: no architectural effect in this model

	case ClassLui:
		setRd(uint64(in.Imm))
	case ClassAuipc:
		setRd(in.PC + uint64(in.Imm))
	case ClassJal:
		setRd(in.PC + uint64(in.Len))
		next = in.PC + uint64(in.Imm)
	case ClassJalr:
		t := (rs1v + uint64(in.Imm)) &^ 1
		setRd(in.PC + uint64(in.Len))
		next = t
	case ClassBranch:
		var take bool
		switch in.Raw >> 12 & 7 {
		case BrEq:
			take = rs1v == rs2v
		case BrNe:
			take = rs1v != rs2v
		case BrLt:
			take = int64(rs1v) < int64(rs2v)
		case BrGe:
			take = int64(rs1v) >= int64(rs2v)
		case BrLtu:
			take = rs1v < rs2v
		case BrGeu:
			take = rs1v >= rs2v
		}
		if take {
			next = in.PC + uint64(in.Imm)
		}
	case ClassLoad:
		addr := rs1v + uint64(in.Imm)
		if !aligned(addr, in.MemSize) {
			if st.CSR[CsrMxstatus]&MxstatusMM == 0 {
				return trap(CauseLoadMisalign, addr)
			}
			v, t := splitRead(bus, addr, in.MemSize)
			if t != nil {
				return next, t
			}
			setRd(extend(v, in.MemSize, in.Signed))
			break
		}
		v, err := bus.Read(addr, in.MemSize)
		if err != nil {
			return trap(CauseLoadAccess, addr)
		}
		setRd(extend(v, in.MemSize, in.Signed))
	case ClassStore:
		addr := rs1v + uint64(in.Imm)
		if !aligned(addr, in.MemSize) {
			if st.CSR[CsrMxstatus]&MxstatusMM == 0 {
				return trap(CauseStoreMisalign, addr)
			}
			if t := splitWrite(bus, addr, in.MemSize, rs2v); t != nil {
				return next, t
			}
			st.noteStore(addr, in.MemSize)
			break
		}
		if err := bus.Write(addr, in.MemSize, rs2v); err != nil {
			return trap(CauseStoreAccess, addr)
		}
		st.noteStore(addr, in.MemSize)
	case ClassOpImm, ClassOp, ClassOpImm32, ClassOp32, ClassMul, ClassDiv:
		setRd(intValue(in, rs1v, rs2v))
	case ClassAmo, ClassLrSc:
		if t := execAtomic(st, in, bus, rs1v, rs2v, setRd); t != nil {
			return next, t
		}
	case ClassSystem:
		switch in.Imm {
		case 0: // ecall
			switch st.Priv {
			case PrivU:
				return trap(CauseEcallU, 0)
			case PrivS:
				return trap(CauseEcallS, 0)
			default:
				return trap(CauseEcallM, 0)
			}
		case 1: // ebreak
			return trap(CauseBreakpoint, in.PC)
		case 2: // mret
			if st.Priv != PrivM {
				return trap(CauseIllegal, uint64(in.Raw))
			}
			ms := st.CSR[CsrMstatus]
			if ms&MstatusMPIE != 0 {
				ms |= MstatusMIE
			} else {
				ms &^= MstatusMIE
			}
			ms |= MstatusMPIE
			next = st.CSR[CsrMepc]
			st.Priv = uint8(ms>>11) & 3
			if st.Priv == 2 {
				st.Priv = PrivU
			}
			ms &^= MstatusMPP
			st.CSR[CsrMstatus] = ms
		case 3: // wfi: treated as a nop (no interrupt sources exist)
			ms := st.CSR[CsrMstatus]
			if st.Priv == PrivU || st.Priv == PrivS && ms&MstatusTW != 0 {
				return trap(CauseIllegal, uint64(in.Raw))
			}
		case 4: // sfence.vma: nop (no TLB modelling)
			ms := st.CSR[CsrMstatus]
			if st.Priv == PrivU || st.Priv == PrivS && ms&MstatusTVM != 0 {
				return trap(CauseIllegal, uint64(in.Raw))
			}
		case 5: // sret
			ms := st.CSR[CsrMstatus]
			if st.Priv < PrivS || st.Priv == PrivS && ms&MstatusTSR != 0 {
				return trap(CauseIllegal, uint64(in.Raw))
			}
			if ms&MstatusSPIE != 0 {
				ms |= MstatusSIE
			} else {
				ms &^= MstatusSIE
			}
			ms |= MstatusSPIE
			if ms&MstatusSPP != 0 {
				st.Priv = PrivS
			} else {
				st.Priv = PrivU
			}
			ms &^= MstatusSPP
			st.CSR[CsrMstatus] = ms
			next = st.CSR[CsrSepc]
		}
	case ClassCsr:
		csr := in.CsrAddr
		old, ok := CSRRead(st, csr)
		if !ok {
			return trap(CauseIllegal, uint64(in.Raw))
		}
		src := rs1v
		if in.Raw>>12&7 >= 5 {
			src = uint64(in.Rs1) // zimm
		}
		write := in.CsrOp == 1 || src != 0
		var nv uint64
		switch in.CsrOp {
		case 1:
			nv = src
		case 2:
			nv = old | src
		case 3:
			nv = old &^ src
		default:
			nv = old
		}
		if write && !CSRWrite(st, csr, nv) {
			return trap(CauseIllegal, uint64(in.Raw))
		}
		setRd(old)
	default:
		return trap(CauseIllegal, uint64(in.Raw))
	}

	return retire()
}

// splitRead performs a misaligned load as byte-granular accesses
// (mxstatus.MM=1): every byte is checked individually, and a failing byte
// raises a load access fault with the original virtual address in mtval
// (spec/ip/exceptions.md §2.7).
func splitRead(bus Bus, addr uint64, size uint8) (uint64, *Trap) {
	var v uint64
	for i := uint8(0); i < size; i++ {
		b, err := bus.Read(addr+uint64(i), 1)
		if err != nil {
			return 0, &Trap{Cause: CauseLoadAccess, Tval: addr}
		}
		v |= b << (8 * i)
	}
	return v, nil
}

// splitWrite is the store counterpart of splitRead.
func splitWrite(bus Bus, addr uint64, size uint8, val uint64) *Trap {
	for i := uint8(0); i < size; i++ {
		if err := bus.Write(addr+uint64(i), 1, val>>(8*i)); err != nil {
			return &Trap{Cause: CauseStoreAccess, Tval: addr}
		}
	}
	return nil
}

// resvSet arms the LR/SC reservation over the byte set [addr, addr+size).
func (st *State) resvSet(addr uint64, size uint8) {
	st.resvAddr, st.resvSize, st.resvValid = addr, size, true
}

// resvCovers reports whether the byte set [addr, addr+size) lies entirely
// inside the live reservation.  This is the byte-set pairing rule: lr.d
// followed by sc.w at the same address succeeds (the SC set is a subset of the
// reserved set), lr.w followed by sc.d fails (the reservation only covers four
// bytes).
func (st *State) resvCovers(addr uint64, size uint8) bool {
	if !st.resvValid || size == 0 {
		return false
	}
	last := addr + uint64(size) - 1
	return addr >= st.resvAddr && last < st.resvAddr+uint64(st.resvSize)
}

// noteStore invalidates the reservation when a store from this hart writes any
// byte of the reserved set, whatever the store width (RISC-V unprivileged
// spec: an SC only succeeds if no store to the reservation set intervened).
func (st *State) noteStore(addr uint64, size uint8) {
	if !st.resvValid || size == 0 {
		return
	}
	if addr < st.resvAddr+uint64(st.resvSize) && st.resvAddr < addr+uint64(size) {
		st.resvValid = false
	}
}

// execAtomic implements LR/SC and the AMOs for AmoOp.
func execAtomic(st *State, in Inst, bus Bus, rs1v, rs2v uint64, setRd func(uint64)) *Trap {
	addr := rs1v
	if !aligned(addr, in.MemSize) {
		// LR is a load, so a misaligned LR raises the load address-misaligned
		// exception; SC and the AMOs are stores (a read-modify-write is a
		// store for the exception model), so they raise the store/AMO
		// address-misaligned cause (RISC-V unprivileged spec §8.2; isa.md:121
		// and the m2_amo M1–M5 expectations).  Atomics are never split, so
		// mxstatus.MM does not relax this check.
		cause := uint64(CauseStoreMisalign)
		if in.AmoOp == AmoLr {
			cause = CauseLoadMisalign
		}
		return &Trap{Cause: cause, Tval: addr}
	}
	old, err := bus.Read(addr, in.MemSize)
	if err != nil {
		return &Trap{Cause: CauseLoadAccess, Tval: addr}
	}
	oldExt := extend(old, in.MemSize, true)

	switch in.AmoOp {
	case AmoLr:
		st.resvSet(addr, in.MemSize)
		setRd(oldExt)
		return nil
	case AmoSc:
		if st.resvCovers(addr, in.MemSize) {
			// The SC store is the last access of the sequence: the write is
			// checked before the reservation is dropped.
			if err := bus.Write(addr, in.MemSize, rs2v); err != nil {
				return &Trap{Cause: CauseStoreAccess, Tval: addr}
			}
			setRd(0)
		} else {
			// No live reservation covering this address/width: fail without
			// touching memory (rd=1 is the only failure code we produce).
			setRd(1)
		}
		st.resvValid = false
		return nil
	}

	a := oldExt
	// The AMO source operand is the low bits of rs2 for the access width; the
	// *w forms therefore use the sign-extended 32-bit value (amomax.w of
	// a0=1 with a1=0x8000_0000 keeps 1, it does not store 2^31).
	b := extend(rs2v, in.MemSize, true)
	var nv uint64
	switch in.AmoOp {
	case AmoSwap:
		nv = b
	case AmoAdd:
		nv = a + b
	case AmoXor:
		nv = a ^ b
	case AmoAnd:
		nv = a & b
	case AmoOr:
		nv = a | b
	case AmoMin:
		if int64(a) < int64(b) {
			nv = a
		} else {
			nv = b
		}
	case AmoMax:
		if int64(a) > int64(b) {
			nv = a
		} else {
			nv = b
		}
	case AmoMinu:
		if a < b {
			nv = a
		} else {
			nv = b
		}
	case AmoMaxu:
		if a > b {
			nv = a
		} else {
			nv = b
		}
	}
	if err := bus.Write(addr, in.MemSize, nv); err != nil {
		return &Trap{Cause: CauseStoreAccess, Tval: addr}
	}
	st.noteStore(addr, in.MemSize)
	setRd(extend(a, in.MemSize, true))
	return nil
}

func aligned(addr uint64, size uint8) bool {
	if size == 0 {
		return true
	}
	return addr&(uint64(size)-1) == 0
}

func extend(v uint64, size uint8, signed bool) uint64 {
	if size == 8 {
		return v
	}
	bits := uint(size) * 8
	v &= (uint64(1) << bits) - 1
	if signed && v&(uint64(1)<<(bits-1)) != 0 {
		v |= ^((uint64(1) << bits) - 1)
	}
	return v
}

func orcB(x uint64) uint64 {
	var r uint64
	for i := uint(0); i < 8; i++ {
		if x>>(8*i)&0xff != 0 {
			r |= 0xff << (8 * i)
		}
	}
	return r
}

func minInt(a, b uint64) uint64 {
	if int64(a) < int64(b) {
		return a
	}
	return b
}

func maxInt(a, b uint64) uint64 {
	if int64(a) > int64(b) {
		return a
	}
	return b
}

func minUint(a, b uint64) uint64 {
	if a < b {
		return a
	}
	return b
}

func maxUint(a, b uint64) uint64 {
	if a > b {
		return a
	}
	return b
}

// clmul128 returns the high and low 64 bits of the carry-less product.
func clmul128(a, b uint64) (hi, lo uint64) {
	for i := 0; i < 64; i++ {
		if b>>uint(i)&1 != 0 {
			lo ^= a << uint(i)
			if i > 0 {
				hi ^= a >> uint(64-i)
			}
		}
	}
	return hi, lo
}

func mulh(a, b int64) int64 {
	hi, _ := bits.Mul64(uint64(a), uint64(b))
	if a < 0 {
		hi -= uint64(b)
	}
	if b < 0 {
		hi -= uint64(a)
	}
	return int64(hi)
}

func mulhsu(a int64, b uint64) int64 {
	hi, _ := bits.Mul64(uint64(a), b)
	if a < 0 {
		hi -= b
	}
	return int64(hi)
}

func mulhu(a, b uint64) uint64 {
	hi, _ := bits.Mul64(a, b)
	return hi
}
