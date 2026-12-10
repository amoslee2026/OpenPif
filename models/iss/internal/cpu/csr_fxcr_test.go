package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// TestFxcrRmAlias 校验 FXCR[26:24] 与 fcsr.frm 的写穿映射（厂商 FPURMCH 用 slli 24 写）。
func TestFxcrRmAlias(t *testing.T) {
	c := newTestCore(t)
	enableFS(c)
	if !c.CSRWrite(isa.CSRFxcr, 0x0100_0000) { // 舍入字段 = 001（RTZ）
		t.Fatalf("写 FXCR 失败")
	}
	if v, _ := c.CSRRead(isa.CSRFxcr); v&(0x7<<24) != 0x0100_0000 {
		t.Fatalf("FXCR 读回 %#x，期望 [26:24]=001", v)
	}
	if v, _ := c.CSRRead(isa.CSRFrm); v != 1 {
		t.Fatalf("frm 读回 %#x，期望 1（写穿）", v)
	}
}

// TestFxcrRmDrivesDynamic 校验「FXCR 舍入字段写穿到 frm」真的影响 rm=DYN 的指令：
// 1.0h + 1.5*2^-10 是 half 的中点，RTZ 给 0x3C01、RNE 给 0x3C02。
func TestFxcrRmDrivesDynamic(t *testing.T) {
	c := newTestCore(t, word(t, "fadd.h", 0x0476_7653)) // fadd.h f12, f12, f7, dyn
	enableFS(c)
	if !c.CSRWrite(isa.CSRFxcr, 0x0100_0000) {
		t.Fatalf("写 FXCR 失败")
	}
	if v, _ := c.CSRRead(isa.CSRFrm); v != 1 {
		t.Fatalf("frm = %d，期望 1", v)
	}
	c.F[12] = fmtH.box(0x3C00)
	c.F[7] = fmtH.box(0x1600)
	stepN(t, c, 1)
	if want := fmtH.box(0x3C01); c.F[12] != want {
		t.Fatalf("结果 %#x，期望 RTZ 的 0x3C01", c.F[12])
	}
}
