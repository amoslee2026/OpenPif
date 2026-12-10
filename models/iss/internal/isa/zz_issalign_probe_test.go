package isa

import "testing"

func encProbe(opcode, f3, f7 uint32) uint32 {
	return f7<<25 | f3<<12 | opcode
}

func TestIssAlignProbe(t *testing.T) {
	for _, raw := range []uint32{
		encProbe(0x33, 0, 0x08), // OP funct7=0001000 funct3=000
		encProbe(0x33, 1, 0x08), // OP funct7=0001000 funct3=001
		encProbe(0x33, 2, 0x08),
		encProbe(0x33, 6, 0x08), // funct7=0001000 funct3=110
		encProbe(0x3b, 2, 0x01), // OP-32 funct7=0000001 funct3=010
		encProbe(0x3b, 1, 0x01), // OP-32 funct7=0000001 funct3=001
		encProbe(0x3b, 3, 0x01),
		encProbe(0x3b, 2, 0x00), // OP-32 funct7=0000000 funct3=010（保留）
	} {
		e, _, ok := Decode(raw)
		name := "<nil>"
		if e != nil {
			name = e.Name + "/" + e.Ext
		}
		t.Logf("%08x ok=%v %s", raw, ok, name)
	}
}
