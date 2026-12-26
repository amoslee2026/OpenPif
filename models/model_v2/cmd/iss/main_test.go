package main

import (
	"os"
	"strings"
	"testing"

	"openpif/modelv2/elf"
	"openpif/modelv2/isa"
	"openpif/modelv2/mem"
)

const coremarkELF = "/tmp/newtest/coremark/coremark.elf"

// runToHost executes the ELF functionally until a non-zero tohost write and
// returns the memory image, the image info and the retired instruction count.
func runToHost(t *testing.T) (*mem.Memory, *elf.Info, uint64) {
	t.Helper()
	m := mem.New()
	info, err := elf.Load(coremarkELF, m)
	if err != nil {
		t.Fatal(err)
	}
	st := isa.NewState(info.Entry)
	for st.Retired < 100_000_000 {
		st.CSR[isa.CsrMcycle] = st.Retired
		word, err := m.ReadInst(st.PC)
		if err != nil {
			t.Fatalf("fetch error at %#x after %d instructions: %v", st.PC, st.Retired, err)
		}
		in, derr := isa.Decode(st.PC, word)
		if derr != nil {
			t.Fatalf("decode error at %#x: %v", st.PC, derr)
		}
		_, trap := isa.Exec(st, in, m)
		if trap != nil {
			t.Fatalf("trap %+v at %#x (inst %#08x)", *trap, st.PC, word)
		}
		if m.ToHost != 0 {
			break
		}
	}
	return m, info, st.Retired
}

func TestCoreMarkEndToEnd(t *testing.T) {
	if _, err := os.Stat(coremarkELF); err != nil {
		t.Skipf("coremark ELF not built: %v", err)
	}
	m, info, retired := runToHost(t)

	if m.ToHost != 2 {
		t.Errorf("tohost = %d, want 2 (iterations+1)", m.ToHost)
	}
	out := string(m.Out)
	for _, want := range []string{
		"2K performance run parameters for coremark.",
		"seedcrc          : 0xe9f5",
		"[0]crclist       : 0xe714",
		"[0]crcmatrix     : 0x1fd7",
		"[0]crcstate      : 0x8e3a",
		"Correct operation validated.",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("UART output missing %q", want)
		}
	}
	if strings.Contains(out, "Errors detected") {
		t.Error("CoreMark reported errors")
	}

	// Timed instruction count recorded by the harness must match the
	// architectural instruction count for one iteration.
	rd := func(name string) uint64 {
		v, err := m.ReadU64(info.Symbols[name])
		if err != nil {
			t.Fatalf("read %s: %v", name, err)
		}
		return v
	}
	iters := rd("g_iterations")
	insts := rd("g_stop_instret") - rd("g_start_instret")
	if iters != 1 {
		t.Fatalf("g_iterations = %d", iters)
	}
	if insts == 0 || insts > retired {
		t.Fatalf("timed instructions %d, retired %d", insts, retired)
	}
	t.Logf("retired=%d timed=%d N=%d iters=%d", retired, insts, insts/iters, iters)

	// Determinism: a second run must be bit-identical.
	m2, _, retired2 := runToHost(t)
	if retired2 != retired {
		t.Errorf("non-deterministic instruction count: %d vs %d", retired, retired2)
	}
	if string(m2.Out) != out {
		t.Error("non-deterministic UART output")
	}
}
