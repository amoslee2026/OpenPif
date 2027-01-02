// 本文件测试寄存器写回出口的硬连线规则：f0 是普通浮点寄存器，x0 硬连 0。
//
// @spec-ref R3S1 §4.3 表 4.1（GPR，PDF p60–p61，x0 恒 0）；§4.4（FPR，PDF p61，
// f0 不绑 0）；spec/design/iss_contract.md §3（SetReg/SetFReg 写回语义）
package cpu

import "testing"

// TestSetFRegF0 校验 SetFReg 对 f0 的写回有效并进入 trace，而 x0 仍硬连 0。
func TestSetFRegF0(t *testing.T) {
	c := newTestCore(t)

	const bits = 0x3f80_0000 // 1.0f 的位型
	c.SetFReg(0, bits)
	if got := c.F[0]; got != bits {
		t.Errorf("F[0]=%#x，期望 %#x（f0 不是硬连线零）", got, bits)
	}
	if !c.lastRdValid || c.lastRd != 0 || c.lastWdata != bits {
		t.Errorf("trace 写回=(valid=%v rd=%d data=%#x)，期望 (true, 0, %#x)",
			c.lastRdValid, c.lastRd, c.lastWdata, bits)
	}

	// 整型 x0 的硬连线不受影响：写 x0 不改变架构状态。
	c.SetReg(0, 0xdead_beef)
	if c.X[0] != 0 {
		t.Errorf("X[0]=%#x，期望恒 0", c.X[0])
	}
}
