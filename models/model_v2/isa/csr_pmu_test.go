package isa

import "testing"

// The ACT4/RVCP boot helper (rvtest_setup.h, rvtest_boot_to_mmode_csr_init)
// writes menvcfg, senvcfg and mhpmevent3..31 before every test.  A functional
// model that rejects any of those with cause 2 fails every ACT4 test, so the
// registers below are part of the ISA contract, not optional extras.

func TestCsrEnvcfg(t *testing.T) {
	st := NewState(0)

	// mhpmevent/menvcfg reset to 0 and are readable/writable in M mode.
	CSRWrite(st, CsrMenvcfg, ^uint64(0))
	if got := st.CSR[CsrMenvcfg]; got != MenvcfgMask {
		t.Fatalf("menvcfg = %#x, want %#x", got, uint64(MenvcfgMask))
	}
	// The value the ACT4 boot writes: CBIE=11, CBCFE=1, CBZE=1.
	if !CSRWrite(st, CsrMenvcfg, 0xf0) {
		t.Fatal("menvcfg write rejected")
	}
	if v, ok := CSRRead(st, CsrMenvcfg); !ok || v != 0xf0 {
		t.Fatalf("menvcfg read = %#x ok=%v", v, ok)
	}

	// senvcfg exists, is S-mode accessible (Smstateen is not implemented) and
	// has the same WARL mask.
	st.Priv = PrivS
	if _, ok := CSRRead(st, CsrSenvcfg); !ok {
		t.Fatal("senvcfg not readable in S mode")
	}
	if !CSRWrite(st, CsrSenvcfg, ^uint64(0)) {
		t.Fatal("senvcfg write rejected in S mode")
	}
	if v, _ := CSRRead(st, CsrSenvcfg); v != MenvcfgMask {
		t.Fatalf("senvcfg reserved bits not zero: %#x", v)
	}
	if !CSRWrite(st, CsrSenvcfg, 0xf0) {
		t.Fatal("senvcfg write rejected")
	}
	if v, ok := CSRRead(st, CsrSenvcfg); !ok || v != 0xf0 {
		t.Fatalf("senvcfg read = %#x ok=%v", v, ok)
	}
	// senvcfg is not a view of menvcfg: a S-mode write must not touch it.
	if v := st.CSR[CsrMenvcfg]; v != 0xf0 {
		t.Fatalf("menvcfg changed by senvcfg write: %#x", v)
	}
	CSRWrite(st, CsrSenvcfg, 0)
	if v := st.CSR[CsrMenvcfg]; v != 0xf0 {
		t.Fatalf("menvcfg changed by senvcfg write: %#x", v)
	}

	// U mode may not touch either register (CSR[9:8] = 1).
	st.Priv = PrivU
	if _, ok := CSRRead(st, CsrSenvcfg); ok {
		t.Fatal("senvcfg readable in U mode")
	}
	if CSRWrite(st, CsrSenvcfg, 0) {
		t.Fatal("senvcfg writable in U mode")
	}
	if _, ok := CSRRead(st, CsrMenvcfg); ok {
		t.Fatal("menvcfg readable in U mode")
	}
}

func TestCsrHpmCounters(t *testing.T) {
	st := NewState(0)

	// mhpmcounter3..10 / mhpmevent3..10 are real storage (RTL PMU_COUNTERS=8).
	for n := uint16(0); n < HpmCounters; n++ {
		cnt := CsrMhpmcounter3 + n
		val := 0x1234_0000_0000_0000 + uint64(n)
		if !CSRWrite(st, cnt, val) {
			t.Fatalf("mhpmcounter%d write rejected", n+3)
		}
		if v, ok := CSRRead(st, cnt); !ok || v != val {
			t.Fatalf("mhpmcounter%d = %#x ok=%v, want %#x", n+3, v, ok, val)
		}
		ev := CsrMhpmevent3 + n
		if !CSRWrite(st, ev, ^uint64(0)) {
			t.Fatalf("mhpmevent%d write rejected", n+3)
		}
		v, ok := CSRRead(st, ev)
		if !ok || v != mhpmeventMask {
			t.Fatalf("mhpmevent%d = %#x ok=%v, want %#x", n+3, v, ok, uint64(mhpmeventMask))
		}
		// OF (bit 63) is read-only zero: no event source, no overflow.
		if v&(1<<63) != 0 {
			t.Fatalf("mhpmevent%d.OF set on write", n+3)
		}
	}

	// mhpmcounter11..31 / mhpmevent11..31 read as zero and ignore writes; the
	// access is still legal (priv 1.12 norm:mhpmcounter_mhpmevent_rdonly0).
	for n := uint16(11); n <= 31; n++ {
		cnt := CsrMhpmcounter3 + n - 3
		if !CSRWrite(st, cnt, 0xdead_beef) {
			t.Fatalf("mhpmcounter%d write raised illegal", n)
		}
		if v, ok := CSRRead(st, cnt); !ok || v != 0 {
			t.Fatalf("mhpmcounter%d = %#x ok=%v, want read-only zero", n, v, ok)
		}
		ev := CsrMhpmevent3 + n - 3
		if !CSRWrite(st, ev, ^uint64(0)) {
			t.Fatalf("mhpmevent%d write raised illegal", n)
		}
		if v, ok := CSRRead(st, ev); !ok || v != 0 {
			t.Fatalf("mhpmevent%d = %#x ok=%v, want read-only zero", n, v, ok)
		}
	}

	// mcountinhibit only exposes MCY, MIR and the eight HPM counters.
	if !CSRWrite(st, CsrMcountinhibit, ^uint64(0)) {
		t.Fatal("mcountinhibit write rejected")
	}
	if got := st.CSR[CsrMcountinhibit]; got != mcountinhibitMask {
		t.Fatalf("mcountinhibit = %#x, want %#x", got, uint64(mcountinhibitMask))
	}
	if st.CSR[CsrMcountinhibit]&(1<<1) != 0 {
		t.Fatal("mcountinhibit.TM must be read-only zero")
	}
}

func TestCsrHpmCounterViews(t *testing.T) {
	st := NewState(0)

	CSRWrite(st, CsrMhpmcounter3, 42)

	// S-mode: shpmcounter3 is readable iff mcounteren[3] is set.
	st.Priv = PrivS
	if _, ok := CSRRead(st, CsrShpmcounter3); ok {
		t.Fatal("shpmcounter3 readable without mcounteren[3]")
	}
	st.CSR[CsrMcounteren] = 1 << 3
	if v, ok := CSRRead(st, CsrShpmcounter3); !ok || v != 42 {
		t.Fatalf("shpmcounter3 = %#x ok=%v", v, ok)
	}
	if CSRWrite(st, CsrShpmcounter3, 1) {
		t.Fatal("shpmcounter3 is read-only")
	}

	// U-mode: hpmcounter3 additionally needs scounteren[3].
	st.Priv = PrivU
	if _, ok := CSRRead(st, CsrHpmcounter3); ok {
		t.Fatal("hpmcounter3 readable without scounteren[3]")
	}
	st.CSR[CsrScounteren] = 1 << 3
	if v, ok := CSRRead(st, CsrHpmcounter3); !ok || v != 42 {
		t.Fatalf("hpmcounter3 = %#x ok=%v", v, ok)
	}
	if CSRWrite(st, CsrHpmcounter3, 1) {
		t.Fatal("hpmcounter3 is read-only")
	}

	// mcounteren/scounteren carry the HPM enable bits of the DUT (3..10).
	st.Priv = PrivM
	CSRWrite(st, CsrMcounteren, ^uint64(0))
	CSRWrite(st, CsrScounteren, ^uint64(0))
	if got := st.CSR[CsrMcounteren]; got != counterenMask {
		t.Fatalf("mcounteren = %#x, want %#x", got, uint64(counterenMask))
	}
	if got := st.CSR[CsrScounteren]; got != counterenMask {
		t.Fatalf("scounteren = %#x, want %#x", got, uint64(counterenMask))
	}
}

// TestExecAct4BootCsrs runs the two instructions that made every ACT4 ELF fail
// before the CSRs existed: csrw mhpmevent3 (0x32301073) in M mode and
// csrw senvcfg (0x10a29073) in S mode.
func TestExecAct4BootCsrs(t *testing.T) {
	bus := &testBus{}
	st := NewState(0)
	for _, word := range []uint32{0x32301073, 0x32f01073, 0x33f01073} {
		in, err := Decode(0, word)
		if err != nil {
			t.Fatalf("%#x: %v", word, err)
		}
		if _, tr := Exec(st, in, bus); tr != nil {
			t.Fatalf("%#x trapped: cause %d", word, tr.Cause)
		}
	}
	st.Priv = PrivS
	in, err := Decode(0, 0x10a29073)
	if err != nil {
		t.Fatal(err)
	}
	if _, tr := Exec(st, in, bus); tr != nil {
		t.Fatalf("csrw senvcfg trapped in S mode: cause %d", tr.Cause)
	}
}
