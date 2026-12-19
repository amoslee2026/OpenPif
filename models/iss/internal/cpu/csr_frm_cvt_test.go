package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// TestFrmDrivesFcvtOverflow 校验 frm（fcsr[7:5]）驱动 FCVT 的**溢出**舍入方向：
// fcvt.h.s(1e30) 在 half 下溢出，RTZ/RDN 给 0x7BFF（最大有限数），RNE/RUP 给 0x7C00（inf）。
// 序列与定向用例一致：先写 frm，再清 fflags，然后执行 rm=DYN 的转换。
func TestFrmDrivesFcvtOverflow(t *testing.T) {
	cases := []struct {
		frm  uint64
		want uint64
	}{{0, 0x7C00}, {1, 0x7BFF}, {2, 0x7BFF}, {3, 0x7C00}}
	for _, tc := range cases {
		c := newTestCore(t, word(t, "fcvt.h.s", 0x440E_F553)) // fcvt.h.s f10, f29, dyn
		enableFS(c)
		if !c.CSRWrite(isa.CSRFrm, tc.frm) {
			t.Fatalf("写 frm 失败")
		}
		if !c.CSRWrite(isa.CSRFflags, 0) {
			t.Fatalf("写 fflags 失败")
		}
		if v, _ := c.CSRRead(isa.CSRFrm); v != tc.frm {
			t.Fatalf("frm 读回 %d，期望 %d", v, tc.frm)
		}
		c.F[29] = fmtS.box(0x7149F2CA) // 1e30
		stepN(t, c, 1)
		if got := c.F[10] & 0xFFFF; got != tc.want {
			t.Fatalf("frm=%d 得到 %#x，期望 %#x", tc.frm, got, tc.want)
		}
	}
}
