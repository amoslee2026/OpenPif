// 本文件锁定两条与 rv64mi-p-illegal 直接相关的控制流语义：
//  1. 非法指令（取指/译码期发现，或执行器判定）只投递一次 trap，
//     trap 后 PC 必须前进到 mtvec 入口，不得停在原地反复 trap；
//  2. Step 在指令边界轮询并投递挂起中断（否则 `j .` 这类自循环永远
//     等不到中断，rv64mi-p-illegal 的矢量中断用例即卡在此处）。
//
// @spec-ref R3S1 §5.2.1（异常响应五步，PDF p73）、§5.3.2（中断响应，PDF p74–p75）、
// spec/ip/exceptions.md §2.2、§2.3、§3.1
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// TestIllegalInsnTrapsOnce 校验取指/译码期发现的非法指令只 trap 一次。
func TestIllegalInsnTrapsOnce(t *testing.T) {
	const handler = testBase + 0x100
	c := newTestCore(t, 0x0000_0000) // 全零字：非法编码
	c.CSRWrite(isa.CSRMtvec, handler)
	c.Bus.Store(handler, 4, 0x0000_0013) // handler 处放一条 nop

	if err := c.Step(); err != nil {
		t.Fatalf("非法指令 Step 失败: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("mcause=%d，期望 %d", got, isa.CauseIllegalInsn)
	}
	if got := c.csrPeek(isa.CSRMepc); got != testBase {
		t.Errorf("mepc=%#x，期望 %#x", got, testBase)
	}
	if got := c.csrPeek(isa.CSRMtval); got != 0 {
		t.Errorf("mtval=%#x，期望 0（全零指令码）", got)
	}
	if c.PC != handler {
		t.Fatalf("trap 后 PC=%#x，期望 mtvec 入口 %#x（不得原地反复 trap）", c.PC, handler)
	}
	if c.Instret != 0 {
		t.Errorf("异常指令不得计入退休：instret=%d", c.Instret)
	}

	// 第二条：执行 handler 的 nop，禁止再次投递非法指令 trap。
	if err := c.Step(); err != nil {
		t.Fatalf("handler 指令 Step 失败: %v", err)
	}
	if c.PC != handler+4 {
		t.Errorf("handler 后 PC=%#x，期望 %#x", c.PC, handler+4)
	}
	if c.Instret != 1 {
		t.Errorf("handler 应正常退休：instret=%d，期望 1", c.Instret)
	}
}

// allowAllPMP 按 riscv-tests env 的 INIT_PMP 装一条覆盖全地址空间的 NAPOT
// 表项：New 现在默认挂接 MMU+PMP，S/U 模式没有表项时按规范拒绝访问。
func allowAllPMP(c *Core) {
	c.CSRWrite(isa.CSRPmpaddr0, (1<<53)-1)
	c.CSRWrite(isa.CSRPmpcfg0, uint64(PMPAddrNapot|PMPR|PMPW|PMPX))
}

// TestIllegalInsnFromExecHandlerTrapsOnce 校验执行器判定的非法指令
// （S 态 + mstatus.TW=1 的 wfi）同样只 trap 一次。
func TestIllegalInsnFromExecHandlerTrapsOnce(t *testing.T) {
	const (
		handler = testBase + 0x100
		wfi     = 0x1050_0073
	)
	c := newTestCore(t, wfi)
	c.CSRWrite(isa.CSRMtvec, handler)
	c.Bus.Store(handler, 4, 0x0000_0013) // nop
	c.Priv = PrivS
	allowAllPMP(c)
	c.CSRWrite(isa.CSRMstatus, isa.MstatusTW)

	if err := c.Step(); err != nil {
		t.Fatalf("wfi Step 失败: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("mcause=%d，期望 %d", got, isa.CauseIllegalInsn)
	}
	if got := c.csrPeek(isa.CSRMepc); got != testBase {
		t.Errorf("mepc=%#x，期望 %#x", got, testBase)
	}
	if got := c.csrPeek(isa.CSRMtval); got != uint64(wfi) {
		t.Errorf("mtval=%#x，期望指令码 %#x", got, uint64(wfi))
	}
	if c.PC != handler {
		t.Fatalf("trap 后 PC=%#x，期望 mtvec 入口 %#x", c.PC, handler)
	}

	if err := c.Step(); err != nil {
		t.Fatalf("handler 指令 Step 失败: %v", err)
	}
	if c.PC != handler+4 || c.Instret != 1 {
		t.Errorf("handler 未正常退休：PC=%#x instret=%d", c.PC, c.Instret)
	}
}

// TestInterruptPolledAtInstructionBoundary 校验 Step 在执行下一条指令前
// 投递挂起中断：mepc 指向未执行的指令，中断入口按 mtvec 计算，指令不退休。
func TestInterruptPolledAtInstructionBoundary(t *testing.T) {
	const (
		handler = testBase + 0x200
		addiA0  = 0x0050_0513 // addi a0, x0, 5
	)
	c := newTestCore(t, addiA0)
	c.CSRWrite(isa.CSRMtvec, handler)
	c.csrPoke(isa.CSRMip, 1<<intrBitMTI)       // MTIP 由计时器单元驱动，测试直接注入
	c.CSRWrite(isa.CSRMie, 1<<intrBitMTI)      // MTIE=1
	c.CSRWrite(isa.CSRMstatus, isa.MstatusMIE) // MIE=1

	if err := c.Step(); err != nil {
		t.Fatalf("Step 失败: %v", err)
	}
	if got, want := c.csrPeek(isa.CSRMcause), isa.InterruptCause(intrBitMTI); got != want {
		t.Errorf("mcause=%#x，期望 %#x（中断位 + MTI）", got, want)
	}
	if got := c.csrPeek(isa.CSRMepc); got != testBase {
		t.Errorf("mepc=%#x，期望被中断指令的 PC %#x", got, testBase)
	}
	if got := c.csrPeek(isa.CSRMtval); got != 0 {
		t.Errorf("中断的 mtval=%#x，期望 0", got)
	}
	if c.PC != handler {
		t.Errorf("中断入口 PC=%#x，期望 mtvec BASE %#x", c.PC, handler)
	}
	if c.X[10] != 0 {
		t.Errorf("被中断的指令不得执行：a0=%d，期望 0", c.X[10])
	}
	if c.Instret != 0 {
		t.Errorf("中断不退休指令：instret=%d", c.Instret)
	}
}

// TestReservedOPEncodingsIllegal 锁定 RTL（`rtl/core/openpif_core.sv` 的 OP /
// OP-32 译码 default）判非法、但历史上 ISS 可能按合法执行的**两类保留编码**：
//
//   - OP（opcode 0x33）的保留 funct7=0001000：RTL 只认 0000000/0100000/0000001，
//     其余一律 `d_illegal`；
//   - OP-32（opcode 0x3b）RV64M 的保留 funct3=010（MULH/MULHSU/MULHU 没有 W 形式）。
//
// ISS 必须同样判非法指令：cause=2、`mtval` = 原始编码。否则 lockstep 无法构造
// 覆盖 RTL 这两条分支的用例（两侧行为必然分叉）。
//
// @spec-ref RISC-V Unpriv 2.1 §2.4/§7（保留编码 → 非法指令）；R3S1 表 3.2
// @spec-ref spec/ip/csr.md（mtval = 原始编码）
func TestReservedOPEncodingsIllegal(t *testing.T) {
	const handler = testBase + 0x100
	cases := []struct {
		what string
		raw  uint32
	}{
		{"OP funct7=0001000（保留）", 0x1000_0033},
		{"OP-32 RV64M funct3=010（保留）", 0x0200_203b},
	}
	for _, tc := range cases {
		t.Run(tc.what, func(t *testing.T) {
			// ① 译码表层面：必须查不到条目（否则执行器会把它当合法指令跑完）。
			if e, _, ok := isa.Decode(tc.raw); ok {
				t.Fatalf("0x%08x 译码为 %q，应判非法", tc.raw, e.Name)
			}

			// ② 执行层面：投递一次非法指令异常，cause/tval/PC 与 RTL 口径一致。
			c := newTestCore(t, tc.raw)
			c.CSRWrite(isa.CSRMtvec, handler)
			c.Bus.Store(handler, 4, 0x0000_0013) // handler 处放一条 nop
			if err := c.Step(); err != nil {
				t.Fatalf("Step 失败: %v", err)
			}
			if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
				t.Errorf("mcause=%d，期望 %d（非法指令）", got, isa.CauseIllegalInsn)
			}
			if got := c.csrPeek(isa.CSRMtval); got != uint64(tc.raw) {
				t.Errorf("mtval=%#x，期望原始编码 %#x", got, tc.raw)
			}
			if got := c.csrPeek(isa.CSRMepc); got != testBase {
				t.Errorf("mepc=%#x，期望 %#x", got, testBase)
			}
			if c.PC != handler {
				t.Errorf("trap 后 PC=%#x，期望 mtvec 入口 %#x", c.PC, handler)
			}
			if c.Instret != 0 {
				t.Errorf("非法指令不得退休：instret=%d", c.Instret)
			}
		})
	}
}
