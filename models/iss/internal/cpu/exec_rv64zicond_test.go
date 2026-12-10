// 本文件测试 Zicond 执行器：条件零化的两种极性。
//
// @spec-ref RISC-V Zicond v1.0
package cpu

import "testing"

// TestZicondExec 覆盖 czero.eqz / czero.nez 的真假两路。
func TestZicondExec(t *testing.T) {
	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		{"czero.eqz 条件真", zWordR(0x33, 5, 0x07), 0x1234, 0, 0},
		{"czero.eqz 条件假", zWordR(0x33, 5, 0x07), 0x1234, 5, 0x1234},
		{"czero.nez 条件真", zWordR(0x33, 7, 0x07), 0x1234, 5, 0},
		{"czero.nez 条件假", zWordR(0x33, 7, 0x07), 0x1234, 0, 0x1234},
	}
	for _, tc := range cases {
		if got := runZ(t, tc.word, tc.a, tc.b); got != tc.want {
			t.Errorf("%s：a=0x%x b=0x%x 得 0x%x，期望 0x%x", tc.name, tc.a, tc.b, got, tc.want)
		}
	}
}
