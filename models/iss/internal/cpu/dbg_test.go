package cpu

import "testing"

func TestDbgNapot2(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000
	basePPN := mmuData2PA >> 12
	pte := (basePPN|1<<(svNapot64KBits-1))<<ptePPNShift | pteV | pteR | pteN
	b.napot(3, root, va, pte)
	tbl := root
	for i := 2; i > 0; i-- {
		vpn := uint64((va >> (12 + 9*uint(i))) & 0x1ff)
		t.Logf("level %d idx %d pte=%#x", i, vpn, readPTE(t, c, tbl+vpn*8))
		tbl = ptePPN(readPTE(t, c, tbl+vpn*8)) << 12
	}
	for i := range 4 {
		t.Logf("L0[%d]=%#x", i, readPTE(t, c, tbl+uint64(i)*8))
	}
	tr, fa := m.Translate(va+0x2abc, AccessLoad, 8)
	t.Logf("tr=%+v fa=%v", tr, fa)
}
