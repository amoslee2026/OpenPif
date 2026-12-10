package mem

import "testing"

func TestReadWriteByteOrder(t *testing.T) {
	m := New()
	const base = 0x8000_2000
	if err := m.Write(base, 8, 0x1122334455667788); err != nil {
		t.Fatal(err)
	}
	for i, want := range []byte{0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11} {
		got, err := m.Read(base+uint64(i), 1)
		if err != nil {
			t.Fatal(err)
		}
		if byte(got) != want {
			t.Errorf("byte %d = %#x, want %#x", i, got, want)
		}
	}
	if v, _ := m.Read(base, 4); v != 0x55667788 {
		t.Errorf("lw = %#x", v)
	}
	if v, _ := m.Read(base+4, 4); v != 0x11223344 {
		t.Errorf("lw+4 = %#x", v)
	}
}

func TestPageCrossing(t *testing.T) {
	m := New()
	// Byte-granular image load and read-back spanning two 4 KiB pages.
	addr := uint64(0x8000_0ff8)
	want := []byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10}
	if err := m.LoadBytes(addr, want); err != nil {
		t.Fatal(err)
	}
	got, err := m.ReadBytes(addr, len(want))
	if err != nil {
		t.Fatal(err)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("byte %d = %d, want %d", i, got[i], want[i])
		}
	}
}

func TestMisalignedAccessRejected(t *testing.T) {
	m := New()
	if err := m.Write(0x8000_0001, 4, 0); err == nil {
		t.Error("misaligned write accepted")
	}
	if _, err := m.Read(0x8000_0002, 8); err == nil {
		t.Error("misaligned read accepted")
	}
}

func TestUnmappedReadFails(t *testing.T) {
	m := New()
	if _, err := m.Read(0x1000, 4); err == nil {
		t.Error("read of unmapped low address succeeded")
	}
	if _, err := m.Read(0x8000_0000, 4); err == nil {
		t.Error("read of never-written page succeeded")
	}
	if err := m.Write(0x1000, 4, 1); err == nil {
		t.Error("write of unmapped low address succeeded")
	}
}

func TestToHostMMIO(t *testing.T) {
	m := New()
	if err := m.Write(ToHostAddr, 4, 2); err != nil {
		t.Fatal(err)
	}
	if !m.ToHostSet || m.ToHost != 2 {
		t.Fatalf("tohost=%d set=%v", m.ToHost, m.ToHostSet)
	}
	if len(m.ToHostWrites) != 1 || m.ToHostWrites[0] != 2 {
		t.Fatalf("tohost history %v", m.ToHostWrites)
	}
	// A second write is recorded in order (e.g. fail after pass).
	if err := m.Write(ToHostAddr, 4, 0); err != nil {
		t.Fatal(err)
	}
	if m.ToHost != 0 || len(m.ToHostWrites) != 2 {
		t.Fatalf("tohost=%d history=%v", m.ToHost, m.ToHostWrites)
	}
}

func TestUART(t *testing.T) {
	m := New()
	for _, c := range []byte("hi\n") {
		if err := m.Write(UARTBase, 1, uint64(c)); err != nil {
			t.Fatal(err)
		}
	}
	if string(m.Out) != "hi\n" {
		t.Fatalf("uart = %q", m.Out)
	}
}

func TestReadInst(t *testing.T) {
	m := New()
	// 2-byte compressed instruction at a 4-byte-aligned address, with the
	// following halfword left unmapped at the end of the page.
	addr := uint64(0x8000_0ffe)
	if err := m.LoadBytes(addr, []byte{0x01, 0x00}); err != nil {
		t.Fatal(err)
	}
	w, err := m.ReadInst(addr)
	if err != nil || w != 1 {
		t.Fatalf("ReadInst = %#x err=%v", w, err)
	}
	// A compressed instruction only needs its halfword; the following
	// halfword belongs to an unmapped page.
	if _, err := m.Read(addr+2, 2); err == nil {
		t.Fatal("expected the next page to be unmapped")
	}
	if w, err := m.ReadInst(addr); err != nil || w != 1 {
		t.Fatalf("ReadInst at page end = %#x err=%v", w, err)
	}
}

func TestLoadAndZeroBytes(t *testing.T) {
	m := New()
	base := uint64(0x8000_3000)
	if err := m.LoadBytes(base, []byte{1, 2, 3, 4}); err != nil {
		t.Fatal(err)
	}
	if v, _ := m.Read(base, 4); v != 0x04030201 {
		t.Fatalf("v=%#x", v)
	}
	if err := m.ZeroBytes(base+2, 4); err != nil {
		t.Fatal(err)
	}
	if v, _ := m.Read(base, 4); v != 0x00000201 {
		t.Fatalf("after zero v=%#x", v)
	}
	if v, _ := m.Read(base+4, 2); v != 0 {
		t.Fatalf("zeroed tail v=%#x", v)
	}
}
