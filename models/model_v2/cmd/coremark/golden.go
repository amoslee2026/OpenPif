package main

import (
	"debug/elf"
	"fmt"
	"strings"

	"openpif/modelv2/core"
	"openpif/modelv2/isa"
)

// goldenEntry pins the functional counts of one exact ELF image.  The counts
// come from the instruction-set simulator (logs/iss) or, once cross-checked,
// from a previously validated model run.  They are *functional*: they do not
// depend on the timing configuration, only on the instruction stream.
type goldenEntry struct {
	ISA      string
	CFlags   string
	Iters    uint64
	Retired  uint64
	Loads    uint64
	Stores   uint64
	Branches uint64
	Jal      uint64
	Jalr     uint64
}

func (g goldenEntry) check(r *result) error {
	var bad []string
	add := func(name string, got, want uint64) {
		if got != want {
			bad = append(bad, fmt.Sprintf("%s=%d want %d", name, got, want))
		}
	}
	add("iters", r.Iters, g.Iters)
	add("retired_total", r.RetiredTotal, g.Retired)
	add("loads", r.Loads, g.Loads)
	add("stores", r.Stores, g.Stores)
	add("branches", r.Branches, g.Branches)
	add("jal", r.Jal, g.Jal)
	add("jalr", r.Jalr, g.Jalr)
	if len(bad) > 0 {
		return fmt.Errorf("%s", strings.Join(bad, ", "))
	}
	return nil
}

// golden is keyed by the SHA-256 of the ELF file.
var golden = map[string]goldenEntry{
	// CoreMark, RV64IMAC, 厂商 A GCC 10.4.0, -O2 -funroll-all-loops -finline-functions.
	// Same optimisation flags as the S-ELF so the ISA string is the only difference.
	// Validated against logs/iss/latest_coremark_iss.json.
	"3627911d5043267064b57dca83a7501a7b27505e01293bd5245074b1ff05199b": {
		ISA:    "rv64imac_zicsr_zifencei",
		CFlags: "-march=rv64imac_zicsr_zifencei -mabi=lp64 -O2 -funroll-all-loops -finline-functions",
		Iters:  1, Retired: 359294, Loads: 57759, Stores: 18033,
		Branches: 58913, Jal: 5959, Jalr: 2418,
	},
	// CoreMark, RV64GC+Zba/Zbb/Zbc/Zbs/Zicond, 厂商 A GCC 10.4.0, lp64d (S-ELF).
	// Validated against logs/iss/latest_coremark_hp_iss.json.
	"7a2ef842920a416df8c4cc6b2822f894aecc36828720a9862e7305d41da0a643": {
		ISA:    "rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei",
		CFlags: "-march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d -O2 -funroll-all-loops -finline-functions",
		Iters:  1, Retired: 317119, Loads: 57748, Stores: 18022,
		Branches: 58894, Jal: 5982, Jalr: 2418,
	},
	// CoreMark 10 iterations, same RV64GC build and flags (S-10-ELF).
	// Validated with cmd/iss: tohost=11, crc_ok, retired=2992047.
	"50f3828b150d303de60facdbbcc59a3538c3c40d8d21a8e3ec3d2bed43ef7732": {
		ISA:    "rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei",
		CFlags: "-march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d -O2 -funroll-all-loops -finline-functions",
		Iters:  10, Retired: 2992047, Loads: 551825, Stores: 154011,
		Branches: 550759, Jal: 52967, Jalr: 21657,
	},
}

// timedWindow locates the CoreMark timing window: the mcycle read whose value
// is stored into g_start_cycle and the one stored into g_stop_cycle.  The
// window boundaries are those reads, exactly as the ISS timestamps the
// core_portme cycle variables.
func timedWindow(f *elf.File, trace []core.Op) (start, stop int, ok bool) {
	syms, err := f.Symbols()
	if err != nil {
		return 0, 0, false
	}
	var startAddr, stopAddr uint64
	for _, s := range syms {
		switch s.Name {
		case "g_start_cycle":
			startAddr = s.Value
		case "g_stop_cycle":
			stopAddr = s.Value
		}
	}
	if startAddr == 0 || stopAddr == 0 {
		return 0, 0, false
	}
	// The globals are also zeroed at startup, so keep the last store to each.
	lastStart, lastStop := -1, -1
	for i := range trace {
		op := &trace[i]
		if !op.IsStore() {
			continue
		}
		switch op.Addr {
		case startAddr:
			lastStart = i
		case stopAddr:
			lastStop = i
		}
	}
	csrAt := func(i int) int {
		for k := i - 1; k >= 0 && k >= i-4; k-- {
			in := trace[k].Inst
			if in.Class == isa.ClassCsr && (in.CsrAddr == isa.CsrCycle || in.CsrAddr == isa.CsrMcycle) && in.Rd != 0 {
				return k
			}
		}
		return -1
	}
	if lastStart < 0 || lastStop < 0 {
		return 0, 0, false
	}
	start, stop = csrAt(lastStart), csrAt(lastStop)
	if start < 0 || stop < 0 || stop <= start {
		return 0, 0, false
	}
	return start, stop, true
}
