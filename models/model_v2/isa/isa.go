// Package isa implements the functional RV64IMAFDC instruction set, the
// Zba/Zbb/Zbc/Zbs/Zicond bit-manipulation extensions and the Zfh (binary16)
// floating-point extension used by the OPENPIF performance model: decode,
// execute, a minimal CSR file and trap reporting.  Floating-point arithmetic
// is implemented for binary16/32/64 with NaN boxing, fflags and the full
// rounding-mode set.  No cycle concept lives in this package.
package isa

// Class is the instruction's functional class.
type Class uint8

const (
	ClassIllegal Class = iota
	ClassLui
	ClassAuipc
	ClassJal
	ClassJalr
	ClassBranch
	ClassLoad
	ClassStore
	ClassOpImm
	ClassOp
	ClassOpImm32
	ClassOp32
	ClassMul
	ClassDiv
	ClassAmo
	ClassLrSc
	ClassFence
	ClassSystem
	ClassCsr
	ClassNop
)

var className = [...]string{
	"illegal", "lui", "auipc", "jal", "jalr", "branch", "load", "store",
	"op-imm", "op", "op-imm-32", "op-32", "mul", "div", "amo", "lrsc",
	"fence", "system", "csr", "nop",
}

func (c Class) String() string {
	if int(c) < len(className) {
		return className[c]
	}
	return "class?"
}

// Inst is the frozen decoded-instruction record of model_spec.md §2.
//
// For compressed instructions Raw holds the *expanded* 32-bit equivalent and
// Len is 2; this keeps a single execution path (the expansion is the standard
// RVC->RV64 mapping and is exact for every implemented encoding).
type Inst struct {
	Raw          uint32
	PC           uint64
	Len          uint8
	Class        Class
	Rd, Rs1, Rs2 uint8
	Imm          int64
	MemSize      uint8
	Signed       bool
	AmoOp        uint8
	CsrAddr      uint16
	CsrOp        uint8
	IsCompressed bool

	// Floating-point decoding.  FpOp != FpNone marks an FP instruction;
	// Rd/Rs1/Rs2 are f-register numbers where the instruction names them (the
	// exec path knows which), Rs3 is the fused-multiply-add addend and Rm is
	// the raw rounding-mode field (7 = dynamic, taken from frm).
	//
	// FpWidth is the operand format of the instruction (16 = Zfh, 32 = F,
	// 64 = D); FpDstWidth is the destination format for the float-to-float
	// conversions (0 means "same as FpWidth").  The FpOp selector names keep
	// their historical H suffix but denote the operation class, not the
	// precision: fadd.s, fadd.d and fadd.h all use FpAddH with different
	// FpWidth values.
	FpOp       uint8
	Rs3        uint8
	Rm         uint8
	FpWidth    uint8
	FpDstWidth uint8
}

// Floating-point instruction selectors (Inst.FpOp).  The Class field of an FP
// instruction deliberately reuses the integer classes (load/store/op/mul) so
// that the cycle model's class histogram stays valid; FpOp carries the
// distinction.
const (
	FpNone uint8 = iota
	FpLoadH
	FpStoreH
	FpAddH
	FpSubH
	FpMulH
	FpDivH
	FpSqrtH
	FpSgnjH
	FpSgnjnH
	FpSgnjxH
	FpMinH
	FpMaxH
	FpEqH
	FpLtH
	FpLeH
	FpClassH
	FpMvXH
	FpMvHX
	FpCvtWH
	FpCvtWuH
	FpCvtLH
	FpCvtLuH
	FpCvtHW
	FpCvtHWu
	FpCvtHL
	FpCvtHLu
	FpCvtSH
	FpCvtHS
	FpCvtDH
	FpCvtHD
	FpMaddH
	FpMsubH
	FpNmsubH
	FpNmaddH
)

const (
	AmoNone uint8 = 0
	AmoLr   uint8 = 1
	AmoSc   uint8 = 2
	AmoSwap uint8 = 3
	AmoAdd  uint8 = 4
	AmoXor  uint8 = 5
	AmoAnd  uint8 = 6
	AmoOr   uint8 = 7
	AmoMin  uint8 = 8
	AmoMax  uint8 = 9
	AmoMinu uint8 = 10
	AmoMaxu uint8 = 11
)

// Branch function codes (funct3 of the BRANCH opcode).
const (
	BrEq  = 0
	BrNe  = 1
	BrLt  = 4
	BrGe  = 5
	BrLtu = 6
	BrGeu = 7
)

// Bus is the functional memory interface (frozen contract).
type Bus interface {
	Read(addr uint64, size uint8) (uint64, error)
	Write(addr uint64, size uint8, val uint64) error
}

// State is the architectural state.  The three unexported reservation fields
// hold the LR/SC reservation as the byte set [resvAddr, resvAddr+resvSize);
// they are part of the ISA state but not of the frozen API.
type State struct {
	X       [32]uint64
	F       [32]uint64 // FLEN=64 floating-point registers (NaN-boxed halves)
	PC      uint64
	Priv    uint8 // current privilege: PrivU, PrivS or PrivM
	CSR     map[uint16]uint64
	Retired uint64

	resvAddr  uint64
	resvSize  uint8
	resvValid bool

	// skipInstret suppresses the minstret increment for the instruction that
	// wrote minstret (privileged spec: the write takes precedence).
	skipInstret bool
}

// Privilege levels (the encoding matches mstatus.MPP).
const (
	PrivU uint8 = 0
	PrivS uint8 = 1
	PrivM uint8 = 3
)

// Trap describes a synchronous exception.
type Trap struct {
	Cause uint64
	Tval  uint64
}

// Exception causes implemented by the model.
const (
	CauseInstMisalign  = 0
	CauseInstAccess    = 1
	CauseIllegal       = 2
	CauseBreakpoint    = 3
	CauseLoadMisalign  = 4
	CauseLoadAccess    = 5
	CauseStoreMisalign = 6
	CauseStoreAccess   = 7
	CauseEcallU        = 8
	CauseEcallS        = 9
	CauseEcallM        = 11
)

// EnterTrap performs trap entry for the synchronous exception `cause` raised
// by the instruction at st.PC.  Exceptions from U/S mode are delegated to
// S mode when enabled in medeleg; everything else goes to M mode.
//
// Interrupts are not modelled: the model has no interrupt sources.
func EnterTrap(st *State, cause, tval uint64) {
	// Trap entry breaks any LR/SC sequence in flight: an SC after the trap
	// must fail (RISC-V unprivileged spec, "the reservation is lost on a
	// context switch/trap path" is permitted and required by the A-extension
	// test L7 in verification/testcases/legacy/directed/m2_amo).
	st.resvValid = false
	deleg := st.Priv <= PrivS && cause < 64 &&
		st.CSR[CsrMedeleg]&(uint64(1)<<cause) != 0
	if deleg {
		st.CSR[CsrScause] = cause
		st.CSR[CsrStval] = tval
		st.CSR[CsrSepc] = st.PC &^ 1
		ms := st.CSR[CsrMstatus]
		ms = ms&^MstatusSPIE | (ms&MstatusSIE)<<4
		ms &^= MstatusSIE
		if st.Priv == PrivS {
			ms |= MstatusSPP
		} else {
			ms &^= MstatusSPP
		}
		st.CSR[CsrMstatus] = ms
		st.PC = st.CSR[CsrStvec] &^ 3
		st.Priv = PrivS
		return
	}
	st.CSR[CsrMcause] = cause
	st.CSR[CsrMtval] = tval
	st.CSR[CsrMepc] = st.PC &^ 1
	ms := st.CSR[CsrMstatus]
	ms = ms&^MstatusMPIE | (ms&MstatusMIE)<<4
	ms &^= MstatusMIE
	ms = ms&^MstatusMPP | uint64(st.Priv)<<11
	st.CSR[CsrMstatus] = ms
	st.PC = st.CSR[CsrMtvec] &^ 3
	st.Priv = PrivM
}

// NewState returns a state with the implemented CSRs at their reset values.
// The hart starts in M mode.
func NewState(pc uint64) *State {
	st := &State{PC: pc, Priv: PrivM, CSR: make(map[uint16]uint64)}
	for _, c := range []uint16{
		CsrFflags, CsrFrm, CsrFcsr,
		CsrSstatus, CsrSie, CsrStvec, CsrScounteren, CsrSscratch,
		CsrSepc, CsrScause, CsrStval, CsrSip, CsrSatp, CsrSenvcfg,
		CsrMstatus, CsrMedeleg, CsrMideleg, CsrMie, CsrMtvec,
		CsrMcounteren, CsrMenvcfg, CsrMscratch, CsrMepc, CsrMcause,
		CsrMtval, CsrMip, CsrMnstatus, CsrMseccfg,
		CsrMstatush, CsrMcountinhibit,
		CsrMcycle, CsrMinstret, CsrMhartid, CsrMvendorid, CsrMarchid,
		CsrMimpid, CsrMconfigptr,
	} {
		st.CSR[c] = 0
	}
	st.CSR[CsrMisa] = MisaValue
	st.CSR[CsrMxstatus] = MxstatusMM // MM resets to 1
	for i := range PmpEntries {
		st.CSR[CsrPmpcfg0+uint16(i)] = 0
		st.CSR[CsrPmpaddr0+uint16(i)] = 0
	}
	// mhpmcounter3..31 / mhpmevent3..31 all reset to 0; the counters and event
	// selectors beyond HpmCounters stay read-only zero for the whole run.
	for i := range 29 {
		st.CSR[CsrMhpmcounter3+uint16(i)] = 0
		st.CSR[CsrMhpmevent3+uint16(i)] = 0
	}
	return st
}
