// Command iss is the functional (instruction-accurate) runner: it executes a
// bare-metal RV64 ELF to completion and reports the dynamic instruction count,
// the tohost value and the CoreMark validation result.
//
//	go run ./cmd/iss --elf /tmp/newtest/coremark/coremark.elf
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"

	"openpif/modelv2/elf"
	"openpif/modelv2/isa"
	"openpif/modelv2/mem"
)

type result struct {
	ELF        string            `json:"elf"`
	Retired    uint64            `json:"retired"`
	Iterations uint64            `json:"iterations"`
	PerIter    uint64            `json:"inst_per_iter"`
	TimedInsts uint64            `json:"timed_insts,omitempty"`
	ToHost     uint64            `json:"tohost"`
	ToHostOK   bool              `json:"tohost_ok"`
	ToHostPass bool              `json:"tohost_pass"`
	Branches   uint64            `json:"branches,omitempty"`
	Jal        uint64            `json:"jal,omitempty"`
	Jalr       uint64            `json:"jalr,omitempty"`
	Loads      uint64            `json:"loads,omitempty"`
	Stores     uint64            `json:"stores,omitempty"`
	CRC        string            `json:"crc,omitempty"`
	CRCOK      bool              `json:"crc_ok"`
	Errors     string            `json:"errors,omitempty"`
	Traps      int               `json:"traps"`
	Histogram  map[string]uint64 `json:"histogram,omitempty"`
	Compressed uint64            `json:"compressed,omitempty"`
	WallSec    float64           `json:"wall_sec"`
	Stopped    string            `json:"stopped"`
	PC         uint64            `json:"pc,omitempty"`
	UART       string            `json:"uart,omitempty"`
}

func main() {
	var (
		elfPath   = flag.String("elf", "", "bare-metal RV64 ELF to execute")
		maxInst   = flag.Uint64("max-inst", 500_000_000, "abort after this many instructions")
		showUART  = flag.Bool("uart", false, "include the UART output in the JSON")
		trace     = flag.Int("trace", 0, "print the first N executed instructions to stderr")
		traceLast = flag.Int("trace-last", 0, "print the last N executed instructions to stderr")
		dumpSyms  = flag.String("dump", "", "comma-separated sym[:count] 8-byte dumps after the run, printed to stderr")
		tracePC   = flag.String("trace-pc", "", "print instructions in PC range lo-hi (hex) to stderr, with operands")
		traceStrm = flag.Bool("trace-stream", false, "emit per-retired-instruction stream (R/L/S records with rd+wdata, load/store addr+size+data) to stderr")
		hist      = flag.Bool("hist", false, "include the dynamic instruction-class histogram")
		dumpSig   = flag.String("dump-signature", "", "dump signature memory range begin:end (symbols or hex) as lowercase hex bytes")
		sigOut    = flag.String("signature-out", "", "write the --dump-signature dump to this file instead of stderr")
	)
	flag.Parse()
	if *elfPath == "" {
		fmt.Fprintln(os.Stderr, "iss: --elf is required")
		os.Exit(2)
	}

	start := time.Now()
	m := mem.New()
	info, err := elf.Load(*elfPath, m)
	if err != nil {
		fmt.Fprintf(os.Stderr, "iss: %v\n", err)
		os.Exit(1)
	}

	st := isa.NewState(info.Entry)
	if addr, ok := info.Symbols["tohost"]; ok {
		m.HaltAddr = addr
	}
	res := result{ELF: *elfPath, Stopped: "limit"}
	var ring []string
	var lastWriter [32]string
	var classCount [20]uint64
	var compressed uint64
	ringAdd := func(s string) {
		if *traceLast <= 0 {
			return
		}
		ring = append(ring, s)
		if len(ring) > *traceLast {
			ring = ring[1:]
		}
	}
	var nBranch, nLoad, nStore, nJal, nJalr uint64
	const maxTraps = 64
	var trapLog []string

	for st.Retired < *maxInst {
		// Run at instruction granularity: mcycle follows instruction count.
		st.CSR[isa.CsrMcycle] = st.Retired
		word, err := m.ReadInst(st.PC)
		if err != nil {
			res.Stopped = "fetch-error"
			res.PC = st.PC
			trapLog = append(trapLog, fmt.Sprintf("fetch error at %#x: %v", st.PC, err))
			break
		}
		inst, derr := isa.Decode(st.PC, word)
		if *trace > 0 && int(st.Retired) < *trace {
			fmt.Fprintf(os.Stderr, "%#x: %08x %-10s rd=%d rs1=%d rs2=%d imm=%d\n",
				st.PC, word, inst.Class, inst.Rd, inst.Rs1, inst.Rs2, inst.Imm)
		}
		pc := st.PC
		var traceHere bool
		// Effective address for the memory records below; harmless for non-mem ops.
		memAddr := st.X[inst.Rs1] + uint64(int64(inst.Imm))
		if *hist {
			classCount[inst.Class]++
			if inst.IsCompressed {
				compressed++
			}
		}
		if *tracePC != "" {
			if lo, hi, ok := parseRange(*tracePC); ok && pc >= lo && pc < hi {
				traceHere = true
				fmt.Fprintf(os.Stderr, "pc=%#x w=%08x %-9s rd=%d rs1=%d rs2=%d imm=%d | a0=%#x a1=%#x a2=%#x a3=%#x a4=%#x a5=%#x a6=%#x a7=%#x\n",
					pc, word, inst.Class, inst.Rd, inst.Rs1, inst.Rs2, inst.Imm,
					st.X[10], st.X[11], st.X[12], st.X[13], st.X[14], st.X[15], st.X[16], st.X[17])
			}
		}
		if *traceLast > 0 {
			ringAdd(fmt.Sprintf("pc=%#x w=%08x %-9s rd=%d rs1=%d rs2=%d imm=%d | x1=%#x x2=%#x x10=%#x x11=%#x",
				pc, word, inst.Class, inst.Rd, inst.Rs1, inst.Rs2, inst.Imm,
				st.X[1], st.X[2], st.X[10], st.X[11]))
		}
		switch inst.Class {
		case isa.ClassBranch:
			nBranch++
		case isa.ClassJal:
			nJal++
		case isa.ClassJalr:
			nJalr++
		case isa.ClassLoad:
			nLoad++
		case isa.ClassStore:
			nStore++
		}
		next, trap := isa.Exec(st, inst, m)
		if traceHere {
			switch inst.Class {
			case isa.ClassLoad:
				if v, err := m.Read(memAddr, inst.MemSize); err == nil {
					fmt.Fprintf(os.Stderr, "    ld[%#x]=%#x size=%d -> rd=%#x\n", memAddr, v, inst.MemSize, st.X[inst.Rd])
				}
			case isa.ClassStore:
				if inst.Imm != 0 || inst.Rs1 != 0 {
					fmt.Fprintf(os.Stderr, "    st[%#x]=%#x size=%d\n", memAddr, st.X[inst.Rs2], inst.MemSize)
				}
			}
		}
		if *traceLast > 0 && inst.Rd != 0 {
			lastWriter[inst.Rd] = fmt.Sprintf("pc=%#x w=%08x %s -> %#x",
				pc, word, inst.Class, st.X[inst.Rd])
		}
		if derr != nil && trap == nil {
			trap = &isa.Trap{Cause: isa.CauseIllegal, Tval: uint64(word)}
		}
		if trap != nil {
			res.Traps++
			res.PC = pc
			trapLog = append(trapLog, fmt.Sprintf("pc=%#x inst=%#08x cause=%d tval=%#x class=%s",
				pc, word, trap.Cause, trap.Tval, inst.Class))
			if len(trapLog) > maxTraps {
				res.Stopped = "trap-limit"
				break
			}
			// Trap entry honours medeleg; a zero trap vector stops the run.
			isa.EnterTrap(st, trap.Cause, trap.Tval)
			if st.PC == 0 {
				res.Stopped = "trap"
				break
			}
			continue
		}
		if *traceStrm {
			n := st.Retired
			fmt.Fprintf(os.Stderr, "R %d pc=%016x inst=%08x rd=%02d wdata=%016x\n",
				n, pc, word, inst.Rd, st.X[inst.Rd])
			switch inst.Class {
			case isa.ClassLoad:
				fmt.Fprintf(os.Stderr, "L %d pc=%016x addr=%016x size=%d data=%016x\n",
					n, pc, memAddr, inst.MemSize, st.X[inst.Rd])
			case isa.ClassStore:
				fmt.Fprintf(os.Stderr, "S %d pc=%016x addr=%016x size=%d data=%016x\n",
					n, pc, memAddr, inst.MemSize, st.X[inst.Rs2])
			}
		}
		_ = next
		if m.ToHostSet {
			res.Stopped = "tohost"
			break
		}
	}

	for _, ln := range ring {
		fmt.Fprintln(os.Stderr, ln)
	}
	if *traceLast > 0 {
		for r := 0; r < 32; r++ {
			if lastWriter[r] != "" {
				fmt.Fprintf(os.Stderr, "x%-2d = %#018x   %s\n", r, st.X[r], lastWriter[r])
			}
		}
	}
	if *hist {
		res.Histogram = make(map[string]uint64, len(classCount))
		for c, n := range classCount {
			if n != 0 {
				res.Histogram[isa.Class(c).String()] = n
			}
		}
		res.Compressed = compressed
	}
	res.Retired = st.Retired
	res.Branches = nBranch
	res.Jal = nJal
	res.Jalr = nJalr
	res.Loads = nLoad
	res.Stores = nStore
	res.ToHost = m.ToHost
	res.ToHostOK = m.ToHostSet && m.ToHost != 0
	res.ToHostPass = m.ToHostSet && m.ToHost == 1
	res.WallSec = time.Since(start).Seconds()
	res.Traps = len(trapLog)
	if len(trapLog) > 0 {
		res.Errors = strings.Join(trapLog, "; ")
	}
	if iters, ok := symbolU64(m, info, "g_iterations"); ok && iters > 0 {
		res.Iterations = iters
		if a, ok := symbolU64(m, info, "g_start_instret"); ok {
			if b, ok := symbolU64(m, info, "g_stop_instret"); ok && b > a {
				res.TimedInsts = b - a
				res.PerIter = res.TimedInsts / iters
			}
		}
	}
	if res.PerIter == 0 && res.Retired > 0 {
		res.Iterations = 1
		res.PerIter = res.Retired
	}
	res.CRC, res.CRCOK, res.Errors = parseUART(string(m.Out), res.Errors)
	if *showUART {
		res.UART = string(m.Out)
	}

	if *dumpSyms != "" {
		for _, spec := range strings.Split(*dumpSyms, ",") {
			name, cnt := spec, 1
			if i := strings.LastIndexByte(spec, ':'); i > 0 {
				name = spec[:i]
				cnt, _ = strconv.Atoi(spec[i+1:])
			}
			addr, ok := info.Symbols[name]
			if !ok {
				fmt.Fprintf(os.Stderr, "%s: no such symbol\n", name)
				continue
			}
			for i := range cnt {
				v, err := m.ReadU64(addr + uint64(i*8))
				if err != nil {
					fmt.Fprintf(os.Stderr, "%s[%d] @%#x: %v\n", name, i, addr+uint64(i*8), err)
					break
				}
				fmt.Fprintf(os.Stderr, "%s[%d] @%#x = %#x (%d)\n", name, i, addr+uint64(i*8), v, int64(v))
			}
		}
	}
	if *dumpSig != "" {
		lo, hi, ok := signatureRange(info, *dumpSig)
		if !ok {
			fmt.Fprintf(os.Stderr, "iss: bad --dump-signature %q\n", *dumpSig)
			os.Exit(2)
		}
		var sb strings.Builder
		for a := lo; a < hi; a++ {
			b, err := m.Read(a, 1)
			if err != nil {
				fmt.Fprintf(os.Stderr, "iss: signature read %#x: %v\n", a, err)
				os.Exit(1)
			}
			fmt.Fprintf(&sb, "%02x", b)
		}
		sb.WriteByte('\n')
		if *sigOut != "" {
			if err := os.WriteFile(*sigOut, []byte(sb.String()), 0o644); err != nil {
				fmt.Fprintf(os.Stderr, "iss: %v\n", err)
				os.Exit(1)
			}
		} else {
			fmt.Fprint(os.Stderr, sb.String())
		}
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(&res); err != nil {
		fmt.Fprintf(os.Stderr, "iss: %v\n", err)
		os.Exit(1)
	}
	if !res.CRCOK && !res.ToHostPass {
		os.Exit(1)
	}
}

// signatureRange resolves "begin:end" where each side is an ELF symbol name or
// a hexadecimal address.
func signatureRange(info *elf.Info, spec string) (uint64, uint64, bool) {
	i := strings.IndexByte(spec, ':')
	if i < 0 {
		return 0, 0, false
	}
	resolve := func(s string) (uint64, bool) {
		if v, ok := info.Symbols[s]; ok {
			return v, true
		}
		v, err := strconv.ParseUint(strings.TrimPrefix(s, "0x"), 16, 64)
		return v, err == nil
	}
	lo, ok1 := resolve(strings.TrimSpace(spec[:i]))
	hi, ok2 := resolve(strings.TrimSpace(spec[i+1:]))
	if !ok1 || !ok2 || hi < lo {
		return 0, 0, false
	}
	return lo, hi, true
}

func parseRange(s string) (uint64, uint64, bool) {
	i := strings.IndexByte(s, '-')
	if i < 0 {
		return 0, 0, false
	}
	lo, err1 := strconv.ParseUint(strings.TrimPrefix(s[:i], "0x"), 16, 64)
	hi, err2 := strconv.ParseUint(strings.TrimPrefix(s[i+1:], "0x"), 16, 64)
	return lo, hi, err1 == nil && err2 == nil
}

func symbolU64(m *mem.Memory, info *elf.Info, name string) (uint64, bool) {
	addr, ok := info.Symbols[name]
	if !ok || addr == 0 {
		return 0, false
	}
	v, err := m.ReadU64(addr)
	return v, err == nil
}

var crcRe = regexp.MustCompile(`crcfinal\s*:\s*(0x[0-9a-fA-F]+)`)

// parseUART extracts the CoreMark validation verdict.  The official harness
// prints "Correct operation validated" iff total_errors == 0.
func parseUART(out, prev string) (crc string, ok bool, errs string) {
	errs = prev
	if m := crcRe.FindStringSubmatch(out); m != nil {
		crc = strings.ToLower(m[1])
	}
	ok = strings.Contains(out, "Correct operation validated")
	if !ok && strings.Contains(out, "Errors detected") {
		errs = strings.TrimSpace(errs + "; coremark reported errors")
	}
	if !ok && strings.Contains(out, "ERROR!") {
		if line := firstLineWith(out, "ERROR!"); line != "" {
			errs = strings.TrimSpace(errs + "; " + line)
		}
	}
	return crc, ok, errs
}

func firstLineWith(s, sub string) string {
	for _, ln := range strings.Split(s, "\n") {
		if strings.Contains(ln, sub) {
			return strings.TrimSpace(ln)
		}
	}
	return ""
}

var _ = strconv.Itoa
