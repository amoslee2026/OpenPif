// 本文件测试 Zbs 执行器：单比特清/取/反/置，含 bit 号 0/63 边界与 rs2 高位
// 被掩掉（移位量取低 6 位）的口径。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbs v1.0
package cpu

import "testing"

// zWordI 编码一条 Zbs 立即数型指令（funct6 | shamt | rs1 | funct3 | rd | opcode）。
func zWordI(opcode uint32, f3 uint32, funct6 uint32, shamt uint32) uint32 {
	return funct6<<26 | (shamt&0x3f)<<20 | uint32(zRs1)<<15 | f3<<12 | uint32(zRd)<<7 | opcode
}

// TestZbsExec 覆盖 Zbs 8 条指令的语义与边界。
func TestZbsExec(t *testing.T) {
	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		{"bclr bit63", zWordR(0x33, 1, 0x24), ^uint64(0), 63, 0x7FFF_FFFF_FFFF_FFFF},
		{"bclr bit0", zWordR(0x33, 1, 0x24), ^uint64(0), 0, ^uint64(0) - 1},
		{"bclr 高位掩掉", zWordR(0x33, 1, 0x24), ^uint64(0), 64, ^uint64(0) - 1},
		{"bext bit63", zWordR(0x33, 5, 0x24), 1 << 63, 63, 1},
		{"bext 未置位", zWordR(0x33, 5, 0x24), 1 << 63, 0, 0},
		{"bext 高位掩掉", zWordR(0x33, 5, 0x24), 2, 65, 1},
		{"binv bit63", zWordR(0x33, 1, 0x34), 0, 63, 1 << 63},
		{"binv 已置位清除", zWordR(0x33, 1, 0x34), 1, 0, 0},
		{"bset bit63", zWordR(0x33, 1, 0x14), 0, 63, 1 << 63},
		{"bset bit0", zWordR(0x33, 1, 0x14), 0, 0, 1},

		{"bclri bit63", zWordI(0x13, 1, 0x12, 63), ^uint64(0), 0, 0x7FFF_FFFF_FFFF_FFFF},
		{"bclri bit0", zWordI(0x13, 1, 0x12, 0), ^uint64(0), 0, ^uint64(0) - 1},
		{"bexti bit63", zWordI(0x13, 5, 0x12, 63), 1 << 63, 0, 1},
		{"bexti 未置位", zWordI(0x13, 5, 0x12, 0), 1 << 63, 0, 0},
		{"binvi bit63", zWordI(0x13, 1, 0x1a, 63), 0, 0, 1 << 63},
		{"binvi 已置位清除", zWordI(0x13, 1, 0x1a, 0), 1, 0, 0},
		{"bseti bit63", zWordI(0x13, 1, 0x0a, 63), 0, 0, 1 << 63},
		{"bseti bit0", zWordI(0x13, 1, 0x0a, 0), 0, 0, 1},
	}
	for _, tc := range cases {
		if got := runZ(t, tc.word, tc.a, tc.b); got != tc.want {
			t.Errorf("%s：a=0x%x b=0x%x 得 0x%x，期望 0x%x", tc.name, tc.a, tc.b, got, tc.want)
		}
	}
}
