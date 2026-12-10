// 本文件测试 Zbc 执行器：无进位积的低/高 64 位与 product[126:63]。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbc v1.0
package cpu

import "testing"

// TestZbcExec 覆盖 clmul/clmulh/clmulr 的位选择。
func TestZbcExec(t *testing.T) {
	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		// 0b1011 × 0b1101 无进位 = 0b1111111（普通乘法为 0x8F）。
		{"clmul 小值", zWordR(0x33, 1, 0x05), 0b1011, 0b1101, 0x7f},
		{"clmul 乘 1", zWordR(0x33, 1, 0x05), ^uint64(0), 1, ^uint64(0)},
		{"clmul 最高位", zWordR(0x33, 1, 0x05), 1 << 63, 1 << 63, 0},
		{"clmulh 最高位", zWordR(0x33, 3, 0x05), 1 << 63, 1 << 63, 1 << 62},
		{"clmulh 小值", zWordR(0x33, 3, 0x05), 0b1011, 0b1101, 0},
		{"clmulr 最高位", zWordR(0x33, 2, 0x05), 1 << 63, 1 << 63, 1 << 63},
		{"clmulr 小值", zWordR(0x33, 2, 0x05), 0b1011, 0b1101, 0},
	}
	for _, tc := range cases {
		if got := runZ(t, tc.word, tc.a, tc.b); got != tc.want {
			t.Errorf("%s：a=0x%x b=0x%x 得 0x%x，期望 0x%x", tc.name, tc.a, tc.b, got, tc.want)
		}
	}
}
