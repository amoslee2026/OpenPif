package elf

import (
	"os"
	"testing"

	"openpif/modelv2/mem"
)

// The integration test uses the CoreMark image if it has been built; the
// loader itself is also validated on the instruction/image level by the ISS
// end-to-end test.
const coremarkELF = "/tmp/newtest/coremark/coremark.elf"

func TestLoadCoreMark(t *testing.T) {
	if _, err := os.Stat(coremarkELF); err != nil {
		t.Skipf("coremark ELF not built: %v", err)
	}
	m := mem.New()
	info, err := Load(coremarkELF, m)
	if err != nil {
		t.Fatal(err)
	}
	if info.Entry != 0x8000_0000 {
		t.Fatalf("entry = %#x, want 0x80000000", info.Entry)
	}
	if info.Segments == 0 || info.Bytes == 0 {
		t.Fatalf("segments=%d bytes=%d", info.Segments, info.Bytes)
	}
	// First instruction must be the crt0 auipc (a valid 32-bit instruction).
	w, err := m.ReadInst(info.Entry)
	if err != nil {
		t.Fatal(err)
	}
	if w&0x3 != 0x3 {
		t.Fatalf("entry word %#x is not a 32-bit instruction", w)
	}
	for _, s := range []string{"main", "core_list_init", "g_start_instret",
		"g_stop_instret", "g_iterations"} {
		if info.Symbols[s] == 0 {
			t.Errorf("missing symbol %s", s)
		}
	}
}

func TestLoadRejectsNonRISCV(t *testing.T) {
	if _, err := Load("/bin/true", mem.New()); err == nil {
		t.Error("loading a non-RISC-V ELF succeeded")
	}
	if _, err := Load("/nonexistent-elf", mem.New()); err == nil {
		t.Error("loading a missing file succeeded")
	}
}
