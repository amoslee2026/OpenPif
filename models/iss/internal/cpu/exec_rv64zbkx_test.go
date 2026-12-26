// 本文件测试 Zbkx 执行器：xperm8 的字节索引（越界取 0）与 xperm4 的 nibble 索引。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbkx v1.0
package cpu

import "testing"

// TestZbkxExec 覆盖 Zbkx 2 条指令的索引语义。
func TestZbkxExec(t *testing.T) {
	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		// src 字节：0x11 0x22 0x33 0x44 0x55 0x66 0x77 0x88。
		{"xperm8 取 byte7", zWordR(0x33, 4, 0x14), 0x8877_6655_4433_2211, 7, 0x1111_1111_1111_1188},
		{"xperm8 越界取 0", zWordR(0x33, 4, 0x14), 0x8877_6655_4433_2211, 0x0F, 0x1111_1111_1111_1100},
		{"xperm4 nibble 选择", zWordR(0x33, 2, 0x14), 0x3210, 0x0123, 0x123},
		{"xperm4 全取 nibble1", zWordR(0x33, 2, 0x14), 0xFEDC_BA98_7654_3210, 0x1111_1111_1111_1111, 0x1111_1111_1111_1111},
	}
	for _, tc := range cases {
		if got := runZ(t, tc.word, tc.a, tc.b); got != tc.want {
			t.Errorf("%s：a=0x%x b=0x%x 得 0x%x，期望 0x%x", tc.name, tc.a, tc.b, got, tc.want)
		}
	}
}
