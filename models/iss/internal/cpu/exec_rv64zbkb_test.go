// 本文件测试 Zbkb 执行器：pack/packh/packw 的位拼接与 sext.w、brev8 的逐字节反转。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbkb v1.0
package cpu

import "testing"

// TestZbkbExec 覆盖 Zbkb 4 条指令的语义。
func TestZbkbExec(t *testing.T) {
	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		{"pack 高低拼接", zWordR(0x33, 4, 0x04), 0x1111_2222_3333_4444, 0xAAAA_BBBB_CCCC_DDDD, 0xCCCC_DDDD_3333_4444},
		{"packh 低字节", zWordR(0x33, 7, 0x04), 0x1234, 0xABCD, 0xCD34},
		{"packw 正", zWordR(0x3b, 4, 0x04), 0x8000_8001, 0x0000_7FFF, 0x7FFF_8001},
		{"packw sext", zWordR(0x3b, 4, 0x04), 0xFFFF, 0x8000, 0xFFFF_FFFF_8000_FFFF},
		{"brev8 单字节", zWordI(0x13, 5, 0x1a, 7), 0x01, 0, 0x80},
		{"brev8 全 1", zWordI(0x13, 5, 0x1a, 7), ^uint64(0), 0, ^uint64(0)},
		{"brev8 多字节", zWordI(0x13, 5, 0x1a, 7), 0x0102_0304_0506_0708, 0, 0x8040_C020_A060_E010},
	}
	for _, tc := range cases {
		if got := runZ(t, tc.word, tc.a, tc.b); got != tc.want {
			t.Errorf("%s：a=0x%x b=0x%x 得 0x%x，期望 0x%x", tc.name, tc.a, tc.b, got, tc.want)
		}
	}
}
