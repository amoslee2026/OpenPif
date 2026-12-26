package isa

// CSRs implemented by the model (model_spec.md §2, privileged spec 1.12).
const (
	CsrFflags uint16 = 0x001
	CsrFrm    uint16 = 0x002
	CsrFcsr   uint16 = 0x003

	CsrSstatus    uint16 = 0x100
	CsrSie        uint16 = 0x104
	CsrStvec      uint16 = 0x105
	CsrScounteren uint16 = 0x106
	CsrSscratch   uint16 = 0x140
	CsrSepc       uint16 = 0x141
	CsrScause     uint16 = 0x142
	CsrStval      uint16 = 0x143
	CsrSip        uint16 = 0x144
	CsrSatp       uint16 = 0x180
	CsrSenvcfg    uint16 = 0x10a // S-mode environment configuration (priv 1.12)

	CsrMstatus       uint16 = 0x300
	CsrMisa          uint16 = 0x301
	CsrMedeleg       uint16 = 0x302
	CsrMideleg       uint16 = 0x303
	CsrMie           uint16 = 0x304
	CsrMtvec         uint16 = 0x305
	CsrMcounteren    uint16 = 0x306
	CsrMenvcfg       uint16 = 0x30a
	CsrMstatush      uint16 = 0x310
	CsrMcountinhibit uint16 = 0x320
	CsrMscratch      uint16 = 0x340
	CsrMepc          uint16 = 0x341
	CsrMcause        uint16 = 0x342
	CsrMtval         uint16 = 0x343
	CsrMip           uint16 = 0x344
	CsrPmpcfg0       uint16 = 0x3a0 // pmpcfg0..pmpcfg14 (even addresses)
	CsrPmpaddr0      uint16 = 0x3b0 // pmpaddr0..pmpaddr63

	CsrMhpmevent3   uint16 = 0x323 // mhpmevent3..mhpmevent31
	CsrMhpmcounter3 uint16 = 0xb03 // mhpmcounter3..mhpmcounter31
	CsrShpmcounter3 uint16 = 0x5e3 // shpmcounter3..shpmcounter10 (S read-only view)
	CsrHpmcounter3  uint16 = 0xc03 // hpmcounter3..hpmcounter10 (U read-only view)

	CsrMnstatus uint16 = 0x744
	CsrMseccfg  uint16 = 0x747
	CsrMxstatus uint16 = 0x7c0 // 厂商 A processor-control CSR (mxstatus.MM)

	CsrMcycle    uint16 = 0xb00
	CsrMinstret  uint16 = 0xb02
	CsrMcycleh   uint16 = 0xb80
	CsrMinstreth uint16 = 0xb82
	CsrCycle     uint16 = 0xc00
	CsrTime      uint16 = 0xc01
	CsrInstret   uint16 = 0xc02
	CsrCycleh    uint16 = 0xc80
	CsrTimeh     uint16 = 0xc81
	CsrInstreth  uint16 = 0xc82

	CsrMvendorid  uint16 = 0xf11
	CsrMarchid    uint16 = 0xf12
	CsrMimpid     uint16 = 0xf13
	CsrMhartid    uint16 = 0xf14
	CsrMconfigptr uint16 = 0xf15
)

// PmpEntries is the number of PMP entries the model exposes.  The DUT has 16
// (8 usable), the as-built PMP configuration; only the CSR storage is modelled,
// address matching/enforcement is not (reported as an ISS gap).
const PmpEntries = 16

// HpmCounters is the number of programmable performance-monitoring counters the
// DUT implements (RTL `PMU_COUNTERS=8`, rtl/common/openpif_params_pkg.sv): the
// real counters and event selectors are mhpmcounter3..10 / mhpmevent3..10.
//
// mhpmcounter11..31 and mhpmevent11..31 are still architecturally present but
// read-only zero.  Priv 1.12 "Machine Counters" (norm:mhpmcounter_mhpmevent_rdonly0)
// states that "a legal implementation is to make both the counter and its
// corresponding event selector be read-only 0", and the RVCP ACT4 boot helper
// (rvtest_setup.h, rvtest_boot_to_mmode_csr_init) writes mhpmevent3..31
// unconditionally before every test, so accessing them must not raise an
// illegal-instruction exception.
const HpmCounters = 8

// MenvcfgMask is the WARL mask shared by menvcfg (0x30A) and senvcfg (0x10A),
// matching the RTL (rtl/csr/openpif_csr.sv MENVCFG_WMASK): LPE(63), SSE(62),
// CBZE(7), CBCFE(6), CBIE(5:4), FIOM(0).  Reserved bits read back zero.
const MenvcfgMask = uint64(1)<<63 | uint64(1)<<62 | uint64(1)<<7 |
	uint64(1)<<6 | uint64(3)<<4 | uint64(1)

// mhpmeventMask is the writable part of mhpmevent_n.  The RTL stores
// {OF, INH[2:0], 52'b0, evt[7:0]} and clears OF on a write, so the writable
// bits are INH[2:0] and evt[7:0]; OF (bit 63) is read-only zero because this
// functional model has no event sources and therefore no counter overflow.
const mhpmeventMask = uint64(7)<<60 | uint64(0xff)

// mcountinhibitMask is the writable part of mcountinhibit: MCY(0), MIR(2) and
// MHPM_n for the HpmCounters implemented counters (bits 3..10).  Bit 1 (TM,
// read-only zero per priv spec) and bits 31:11 (no such counters) are reserved.
const mcountinhibitMask = uint64(1)<<0 | uint64(1)<<2 | uint64(0xff)<<3

// counterenMask is the writable part of mcounteren/scounteren: CY, TM, IR and
// the HPM bits of the implemented counters (3..10), matching the RTL
// COUNTEREN_WMASK.
const counterenMask = uint64(0x7ff)

// MisaValue advertises RV64 I, M, A, F, D, C, S and U (MXL=2).  F and D are
// implemented by isa/fp_fd.go; Zfh rides on F.  H (hypervisor) remains absent
// and is not to be confused with the half-precision extension.
const MisaValue = uint64(2)<<62 | 1<<0 | 1<<2 | 1<<3 | 1<<5 | 1<<8 |
	1<<12 | 1<<18 | 1<<20

// mstatus bits
const (
	MstatusSIE  = uint64(1) << 1
	MstatusMIE  = uint64(1) << 3
	MstatusSPIE = uint64(1) << 5
	MstatusMPIE = uint64(1) << 7
	MstatusSPP  = uint64(1) << 8
	MstatusMPP  = uint64(3) << 11
	MstatusFS   = uint64(3) << 13 // FS = Dirty: floating-point state is live
	MstatusMPRV = uint64(1) << 17
	MstatusSUM  = uint64(1) << 18
	MstatusMXR  = uint64(1) << 19
	MstatusTVM  = uint64(1) << 20
	MstatusTW   = uint64(1) << 21
	MstatusTSR  = uint64(1) << 22
	MstatusUXL  = uint64(2) << 32 // read-only RV64
	MstatusSXL  = uint64(2) << 34 // read-only RV64
	MstatusSD   = uint64(1) << 63 // read-only, FS dirty
)

// mstatusWritable includes FS (bits 14:13): the F/D state exists, a write may
// change Off/Initial/Clean/Dirty, and SD is derived from FS==Dirty.
const mstatusWritable = MstatusSIE | MstatusMIE | MstatusSPIE | MstatusMPIE |
	MstatusSPP | MstatusMPP | MstatusMPRV | MstatusSUM |
	MstatusMXR | MstatusTVM | MstatusTW | MstatusTSR | MstatusFS

// sstatus is the supervisor view of mstatus.
const sstatusMask = MstatusSIE | MstatusSPIE | MstatusSPP | MstatusFS |
	MstatusSUM | MstatusMXR | MstatusUXL | MstatusSD

// Interrupt-enable bits (mie/mip/sie/sip).
const (
	IrqSSI = uint64(1) << 1
	IrqMSI = uint64(1) << 3
	IrqSTI = uint64(1) << 5
	IrqMTI = uint64(1) << 7
	IrqSEI = uint64(1) << 9
	IrqMEI = uint64(1) << 11
)

const (
	mipWritable = IrqSSI | IrqSTI | IrqSEI
	midelegMask = IrqSSI | IrqSTI | IrqSEI
	// Causes 10 and 14 are reserved and bit 11 (ECALL from M) can never be
	// delegated: a trap taken in M-mode stays in M-mode.
	medelegMask = uint64(0xffff) &^ (1<<10 | 1<<11 | 1<<14)
	sieMask     = IrqSSI | IrqSTI | IrqSEI
	sipMask     = IrqSSI | IrqSTI | IrqSEI
)

// mxstatus.MM enables hardware splitting of misaligned scalar loads and
// stores.  It resets to 1 (R3S1 §19.4.1.1); AMOs and LR/SC are never split.
const (
	MxstatusMM   = uint64(1) << 15
	MxstatusMask = MxstatusMM
)

// fcsr field masks
const (
	FflagsMask = uint64(0x1f)
	FrmMask    = uint64(0x7)
)

// csrPriv returns the privilege level required to access a CSR (CSR[9:8]).
func csrPriv(addr uint16) uint8 { return uint8(addr>>8) & 3 }

// csrReadOnly reports whether a CSR is read-only (CSR[11:10] == 3).
func csrReadOnly(addr uint16) bool { return (addr>>10)&3 == 3 }

// counterOK enforces mcounteren/scounteren on the unprivileged counters.
func counterOK(st *State, bit uint) bool {
	switch st.Priv {
	case PrivM:
		return true
	case PrivS:
		return st.CSR[CsrMcounteren]&(1<<bit) != 0
	default:
		return st.CSR[CsrMcounteren]&(1<<bit) != 0 &&
			st.CSR[CsrScounteren]&(1<<bit) != 0
	}
}

// hpmIndex maps a programmable-counter CSR address to its counter number
// (3..31).  ok is false for any other address.
func hpmIndex(addr uint16) (idx uint, ok bool) {
	switch {
	case addr >= CsrMhpmcounter3 && addr <= CsrMhpmcounter3+28:
		return uint(addr-CsrMhpmcounter3) + 3, true
	case addr >= CsrMhpmevent3 && addr <= CsrMhpmevent3+28:
		return uint(addr-CsrMhpmevent3) + 3, true
	case addr >= CsrHpmcounter3 && addr <= CsrHpmcounter3+28:
		return uint(addr-CsrHpmcounter3) + 3, true
	case addr >= CsrShpmcounter3 && addr <= CsrShpmcounter3+28:
		return uint(addr-CsrShpmcounter3) + 3, true
	}
	return 0, false
}

func mstatusSD(ms uint64) uint64 {
	if ms&MstatusFS == MstatusFS {
		return MstatusSD
	}
	return 0
}

// CSRRead returns the value of an implemented CSR.  The second result is
// false when the CSR does not exist for the current privilege (the
// instruction is then illegal).
func CSRRead(st *State, addr uint16) (uint64, bool) {
	if st.Priv < csrPriv(addr) {
		return 0, false
	}
	if addr == CsrSatp && st.Priv == PrivS && st.CSR[CsrMstatus]&MstatusTVM != 0 {
		return 0, false
	}
	switch {
	case addr == CsrMstatus:
		return st.CSR[addr] | mstatusSD(st.CSR[addr]), true
	case addr == CsrSstatus:
		ms := st.CSR[CsrMstatus]
		return ms&sstatusMask | mstatusSD(ms), true
	case addr == CsrSie:
		return st.CSR[CsrMie] & sieMask, true
	case addr == CsrMip:
		return st.CSR[CsrMip], true
	case addr == CsrSip:
		return st.CSR[CsrMip] & sipMask, true
	case addr == CsrMisa:
		return st.CSR[CsrMisa], true
	case addr == CsrMhartid, addr == CsrMvendorid, addr == CsrMarchid,
		addr == CsrMimpid, addr == CsrMconfigptr, addr == CsrMstatush:
		return 0, true
	case addr == CsrCycle:
		if !counterOK(st, 0) {
			return 0, false
		}
		return st.CSR[CsrMcycle], true
	case addr == CsrCycleh:
		if !counterOK(st, 0) {
			return 0, false
		}
		return 0, true
	case addr == CsrTime:
		if !counterOK(st, 1) {
			return 0, false
		}
		return st.CSR[CsrMcycle], true
	case addr == CsrTimeh:
		if !counterOK(st, 1) {
			return 0, false
		}
		return 0, true
	case addr == CsrInstret:
		if !counterOK(st, 2) {
			return 0, false
		}
		return st.CSR[CsrMinstret], true
	case addr == CsrInstreth:
		if !counterOK(st, 2) {
			return 0, false
		}
		return 0, true
	case addr == CsrMcycleh, addr == CsrMinstreth:
		return 0, true
	case addr == CsrFflags:
		return st.CSR[addr] & FflagsMask, true
	case addr == CsrFrm:
		return st.CSR[addr] & FrmMask, true
	case addr == CsrFcsr:
		return st.CSR[CsrFrm]&FrmMask<<5 | st.CSR[CsrFflags]&FflagsMask, true
	case addr >= CsrPmpcfg0 && addr <= CsrPmpcfg0+15:
		if (addr-CsrPmpcfg0)%2 != 0 { // RV64: only even-numbered pmpcfg registers
			return 0, false
		}
		return st.CSR[addr], true
	case addr >= CsrPmpaddr0 && addr < CsrPmpaddr0+PmpEntries:
		return st.CSR[addr], true
	case addr == CsrSatp:
		return st.CSR[CsrSatp], true
	case addr == CsrMenvcfg, addr == CsrSenvcfg:
		return st.CSR[addr] & MenvcfgMask, true
	case addr >= CsrMhpmcounter3 && addr <= CsrMhpmcounter3+28,
		addr >= CsrMhpmevent3 && addr <= CsrMhpmevent3+28:
		// mhpmcounter11..31 / mhpmevent11..31 are read-only zero (storage is
		// initialised to 0 and their writes are dropped).
		return st.CSR[addr], true
	case addr >= CsrHpmcounter3 && addr <= CsrHpmcounter3+HpmCounters-1,
		addr >= CsrShpmcounter3 && addr <= CsrShpmcounter3+HpmCounters-1:
		// hpmcounter_n / shpmcounter_n are the read-only U/S views of
		// mhpmcounter_n, gated by mcounteren/scounteren bit n.
		idx, _ := hpmIndex(addr)
		if !counterOK(st, idx) {
			return 0, false
		}
		return st.CSR[CsrMhpmcounter3+uint16(idx-3)], true
	case addr == CsrMxstatus:
		return st.CSR[addr], true
	default:
		if _, ok := st.CSR[addr]; ok {
			return st.CSR[addr], true
		}
		return 0, false
	}
}

// pmpCfgWARL applies the WARL behaviour of one pmpcfg byte.
func pmpCfgWARL(cfg uint8) uint8 {
	cfg &= 0x9f        // L, A[1:0], X, W, R; reserved bits read 0
	if cfg&0x18 == 0 { // A == OFF: no permissions
		cfg &^= 0x07
	}
	return cfg
}

// CSRWrite applies a CSR write and reports whether the write succeeded.  A
// false result means the CSR does not exist at the current privilege or is
// read-only, so the instruction raises an illegal-instruction exception.
func CSRWrite(st *State, addr uint16, val uint64) bool {
	if st.Priv < csrPriv(addr) || csrReadOnly(addr) {
		return false
	}
	if addr == CsrSatp && st.Priv == PrivS && st.CSR[CsrMstatus]&MstatusTVM != 0 {
		return false
	}
	switch {
	case addr == CsrMstatus:
		ms := val&mstatusWritable | MstatusUXL | MstatusSXL
		st.CSR[CsrMstatus] = ms | mstatusSD(ms)
	case addr == CsrSstatus:
		ms := st.CSR[CsrMstatus]
		ms = ms&^sstatusMask | val&(sstatusMask&^(MstatusUXL|MstatusSD))
		ms |= MstatusUXL | MstatusSXL
		st.CSR[CsrMstatus] = ms | mstatusSD(ms)
	case addr == CsrSie:
		st.CSR[CsrMie] = st.CSR[CsrMie]&^sieMask | val&sieMask
	case addr == CsrSip:
		st.CSR[CsrMip] = st.CSR[CsrMip]&^sipMask | val&sipMask
	case addr == CsrMie:
		st.CSR[CsrMie] = val & (mipWritable | IrqMTI | IrqMEI | IrqMSI)
	case addr == CsrMip:
		st.CSR[CsrMip] = val&mipWritable | st.CSR[CsrMip]&^mipWritable
	case addr == CsrMideleg:
		st.CSR[CsrMideleg] = val & midelegMask
	case addr == CsrMedeleg:
		st.CSR[CsrMedeleg] = val & medelegMask
	case addr == CsrMtvec, addr == CsrStvec:
		// Direct mode only: the model delivers no interrupts, so it does not
		// advertise vectored mode (WARL).
		st.CSR[addr] = val &^ 3
	case addr == CsrMepc, addr == CsrSepc:
		st.CSR[addr] = val &^ 1
	case addr == CsrMisa:
		// MXL and extension bits are read-only; writes are ignored (legal WARL).
	case addr == CsrSatp:
		mode := val >> 60 & 0xf
		if mode != 0 && mode != 8 { // Bare or Sv39
			mode = 0
		}
		st.CSR[addr] = val&(uint64(1)<<44-1) | mode<<60
	case addr == CsrMcounteren, addr == CsrScounteren:
		// CY/TM/IR plus the HPM bits of the implemented counters (3..10).
		st.CSR[addr] = val & counterenMask
	case addr == CsrMenvcfg, addr == CsrSenvcfg:
		// Common WARL storage.  Smstateen is not implemented, so senvcfg is
		// accessible from S-mode unconditionally; neither register has an
		// enforcement effect in the model (no CMO/pointer-masking/Zicfiss
		// instructions are executed).
		st.CSR[addr] = val & MenvcfgMask
	case addr == CsrMseccfg:
		st.CSR[addr] = val & 0x1 // storage only; no enforcement
	case addr >= CsrMhpmcounter3 && addr <= CsrMhpmcounter3+28:
		// Counters 11..31 are read-only zero; the write is silently dropped
		// but must not raise illegal instruction (priv 1.12).
		if idx, _ := hpmIndex(addr); idx-3 < HpmCounters {
			st.CSR[addr] = val
		}
	case addr >= CsrMhpmevent3 && addr <= CsrMhpmevent3+28:
		if idx, _ := hpmIndex(addr); idx-3 < HpmCounters {
			st.CSR[addr] = val & mhpmeventMask
		}
	case addr >= CsrHpmcounter3 && addr <= CsrHpmcounter3+HpmCounters-1,
		addr >= CsrShpmcounter3 && addr <= CsrShpmcounter3+HpmCounters-1:
		return false // read-only U/S views
	case addr == CsrMnstatus:
		st.CSR[addr] = val & 0x18 // NMIE, MNP
	case addr == CsrMxstatus:
		st.CSR[addr] = val & MxstatusMask
	case addr >= CsrPmpcfg0 && addr <= CsrPmpcfg0+15:
		if (addr-CsrPmpcfg0)%2 != 0 {
			return false
		}
		var v uint64
		for i := range 8 {
			v |= uint64(pmpCfgWARL(uint8(val>>(8*i)))) << (8 * i)
		}
		st.CSR[addr] = v
	case addr >= CsrPmpaddr0 && addr < CsrPmpaddr0+PmpEntries:
		st.CSR[addr] = val & (uint64(1)<<54 - 1)
	case addr == CsrMcountinhibit:
		// MCY, MIR and the eight implemented HPM counters are inhibit-able.
		// TM (bit 1, hardwired zero) and bits 31:11 read back zero.
		st.CSR[addr] = val & mcountinhibitMask
	case addr == CsrMcycle, addr == CsrMinstret:
		st.CSR[addr] = val
		if addr == CsrMinstret {
			// A write to minstret suppresses that instruction's increment.
			st.skipInstret = true
		}
	case addr == CsrFflags:
		st.CSR[addr] = val & FflagsMask
	case addr == CsrFrm:
		st.CSR[addr] = val & FrmMask
	case addr == CsrFcsr:
		st.CSR[CsrFflags] = val & FflagsMask
		st.CSR[CsrFrm] = val >> 5 & FrmMask
	case addr == CsrMscratch, addr == CsrSscratch,
		addr == CsrMtval, addr == CsrStval,
		addr == CsrMcause, addr == CsrScause:
		st.CSR[addr] = val
	default:
		return false
	}
	return true
}
