// 本文件测试 trap 子系统：medeleg/mideleg 逐位委托、mtvec/stvec 的 direct 与
// vectored 入口、mstatus 状态搬移、中断仲裁优先级，以及 mret/sret 的返回语义。
//
// @spec-ref R3S1 §5.1–§5.3（PDF p71–p75）、§19.1.2（mtvec/medeleg/mideleg）；
// spec/design/assumptions.md#A-37、#A-38、#A-39、#A-40
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

const (
	trapMtvecBase uint64 = 0x8000_1000
	trapStvecBase uint64 = 0x8000_2000
)

// newTrapCore 构造一个已设好 mtvec/stvec 的 hart（direct 模式）。
func newTrapCore(t *testing.T) *Core {
	t.Helper()
	c := newTestCore(t)
	c.CSRWrite(isa.CSRMtvec, trapMtvecBase)
	c.CSRWrite(isa.CSRStvec, trapStvecBase)
	return c
}

// TestMedelegBitByBit 逐位校验异常委托：置位后 S 模式异常进 S，
// medeleg[11]（M 态 ecall）恒 0（A-39）。
func TestMedelegBitByBit(t *testing.T) {
	for code := uint64(0); code < 16; code++ {
		c := newTrapCore(t)
		if !c.CSRWrite(isa.CSRMedeleg, 1<<code) {
			t.Fatalf("cause %d：写 medeleg 失败", code)
		}
		c.Priv = PrivS
		c.PC = testBase + 0x100
		tval := uint64(0xdead)

		if err := c.Trap(code, tval); err != ErrTrap {
			t.Fatalf("cause %d：Trap 返回 %v，期望 ErrTrap", code, err)
		}

		if code == isa.CauseEcallM {
			// medeleg[11] 只读 0：M 态 ecall 即使在 S 模式也不降级。
			if c.csrPeek(isa.CSRMedeleg)&(1<<code) != 0 {
				t.Fatalf("medeleg[11] 应为只读 0")
			}
			assertMTrap(t, c, code, tval, PrivS)
			continue
		}
		assertSTrap(t, c, code, tval, PrivS)
	}
}

// TestMidelegBitByBit 逐位校验中断委托与 M 态三源位的只读 0（A-39）。
func TestMidelegBitByBit(t *testing.T) {
	delegable := []uint64{intrBitSSI, intrBitSTI, intrBitSEI, intrBitLCOFI, intrBitMCI}
	for _, code := range delegable {
		c := newTrapCore(t)
		if !c.CSRWrite(isa.CSRMideleg, 1<<code) {
			t.Fatalf("中断 %d：写 mideleg 失败", code)
		}
		c.CSRWrite(isa.CSRStvec, trapStvecBase|1) // 矢量模式
		c.Priv = PrivS
		c.csrPoke(isa.CSRMstatus, isa.MstatusSIE)
		c.PC = testBase + 0x200

		if err := c.TakeInterrupt(code); err != ErrTrap {
			t.Fatalf("中断 %d：TakeInterrupt 返回 %v", code, err)
		}
		cause := isa.InterruptCause(code)
		assertSTrap(t, c, cause, 0, PrivS)
		if want := trapStvecBase + 4*code; c.NextPC != want {
			t.Errorf("中断 %d：入口=%#x，期望矢量入口 %#x", code, c.NextPC, want)
		}
	}

	// M 态三源（MSI/MTI/MEI）的 mideleg 位只读 0。
	for _, code := range []uint64{intrBitMSI, intrBitMTI, intrBitMEI} {
		c := newTrapCore(t)
		c.CSRWrite(isa.CSRMideleg, 1<<code)
		if got := c.csrPeek(isa.CSRMideleg) & (1 << code); got != 0 {
			t.Errorf("mideleg[%d] 应为只读 0，实际 %#x", code, got)
		}
		// 未委托 → S 模式中断进 M 模式。
		c.Priv = PrivS
		c.PC = testBase + 0x300
		if err := c.TakeInterrupt(code); err != ErrTrap {
			t.Fatalf("中断 %d：TakeInterrupt 返回 %v", code, err)
		}
		assertMTrap(t, c, isa.InterruptCause(code), 0, PrivS)
	}
}

// TestMDelegationSuppressedInM 校验「机器模式下不响应被降级的中断」。
func TestMDelegationSuppressedInM(t *testing.T) {
	c := newTrapCore(t)
	c.CSRWrite(isa.CSRMideleg, 1<<intrBitSEI)
	c.CSRWrite(isa.CSRMie, 1<<intrBitSEI)
	c.CSRWrite(isa.CSRMip, 1<<intrBitSEI)
	c.csrPoke(isa.CSRMstatus, isa.MstatusMIE)
	c.Priv = PrivM
	if code, ok := c.PendingInterrupt(); ok {
		t.Errorf("M 模式不应响应被降级的 SEI，却返回中断 %d", code)
	}

	// 同一配置下 S 模式可以响应（SIE=1）。
	c.Priv = PrivS
	c.csrPoke(isa.CSRMstatus, isa.MstatusSIE)
	if code, ok := c.PendingInterrupt(); !ok || code != intrBitSEI {
		t.Errorf("S 模式应响应 SEI，实际 code=%d ok=%v", code, ok)
	}

	// 异常同理：M 模式发生的中断/异常不受委托控制。
	c.CSRWrite(isa.CSRMedeleg, 1<<isa.CauseIllegalInsn)
	c.Priv = PrivM
	c.PC = testBase
	if err := c.Trap(isa.CauseIllegalInsn, 0); err != ErrTrap {
		t.Fatal("Trap 未返回 ErrTrap")
	}
	if c.Priv != PrivM {
		t.Errorf("M 模式异常应留在 M 模式，实际 %v", c.Priv)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("mcause=%d，期望 2", got)
	}
}

// TestMtvecModes 校验 mtvec/stvec 的 direct/vectored 选择：只有中断矢量，
// 异常始终取 BASE；MODE=2/3 为保留编码，落回 direct（A-40）。
func TestMtvecModes(t *testing.T) {
	c := newTrapCore(t)

	// 写 MODE=2'b10 → 归一到 direct（0）。
	c.CSRWrite(isa.CSRMtvec, trapMtvecBase|2)
	if v, _ := c.CSRRead(isa.CSRMtvec); v != trapMtvecBase {
		t.Errorf("mtvec=%#x，期望 MODE 归一为 0", v)
	}

	// MODE=1：中断取 BASE+4×cause，异常取 BASE。
	c.CSRWrite(isa.CSRMtvec, trapMtvecBase|1)
	c.CSRWrite(isa.CSRMie, 1<<intrBitMTI)
	c.CSRWrite(isa.CSRMip, 1<<intrBitMTI)
	c.Priv = PrivM
	c.csrPoke(isa.CSRMstatus, isa.MstatusMIE)
	c.PC = testBase
	if err := c.TakeInterrupt(intrBitMTI); err != ErrTrap {
		t.Fatal("TakeInterrupt 未返回 ErrTrap")
	}
	if want := trapMtvecBase + 4*intrBitMTI; c.NextPC != want {
		t.Errorf("中断入口=%#x，期望 %#x", c.NextPC, want)
	}

	c2 := newTrapCore(t)
	c2.CSRWrite(isa.CSRMtvec, trapMtvecBase|1)
	c2.PC = testBase
	c2.Trap(isa.CauseBreakpoint, 0)
	if c2.NextPC != trapMtvecBase {
		t.Errorf("异常入口=%#x，期望 BASE（不矢量）%#x", c2.NextPC, trapMtvecBase)
	}
}

// TestTrapStatusBits 校验 trap 入口的 mstatus 搬移（MPIE/MPP 与 SPIE/SPP）。
func TestTrapStatusBits(t *testing.T) {
	// M 模式响应：MIE→MPIE，MIE←0，MPP←当前模式。
	c := newTrapCore(t)
	c.csrPoke(isa.CSRMstatus, isa.MstatusMIE|uint64(PrivS)<<isa.MstatusMPPShift)
	c.Priv = PrivS
	c.PC = testBase
	c.Trap(isa.CauseEcallS, 0)
	ms := c.csrPeek(isa.CSRMstatus)
	if ms&isa.MstatusMPIE == 0 {
		t.Error("MPIE 应被置为原 MIE=1")
	}
	if ms&isa.MstatusMIE != 0 {
		t.Error("MIE 应被清零")
	}
	if mpp := (ms & isa.MstatusMPP) >> isa.MstatusMPPShift; mpp != uint64(PrivS) {
		t.Errorf("MPP=%d，期望 1（S）", mpp)
	}

	// S 模式响应：SIE→SPIE，SIE←0，SPP←当前模式（U）。
	c = newTrapCore(t)
	c.CSRWrite(isa.CSRMedeleg, 1<<isa.CauseBreakpoint)
	c.csrPoke(isa.CSRMstatus, isa.MstatusSIE)
	c.Priv = PrivU
	c.PC = testBase
	c.Trap(isa.CauseBreakpoint, 0)
	ms = c.csrPeek(isa.CSRMstatus)
	if ms&isa.MstatusSPIE == 0 {
		t.Error("SPIE 应被置为原 SIE=1")
	}
	if ms&isa.MstatusSIE != 0 {
		t.Error("SIE 应被清零")
	}
	if ms&isa.MstatusSPP != 0 {
		t.Errorf("SPP 应为 0（来自 U 模式）")
	}
}

// TestPendingInterruptPriority 校验 §5.3.1 的仲裁顺序与全局使能条件。
func TestPendingInterruptPriority(t *testing.T) {
	c := newTrapCore(t)
	c.CSRWrite(isa.CSRMie, 1<<intrBitMEI|1<<intrBitSEI|1<<intrBitSSI)
	// MEIP/MTIP 由外部单元驱动，软件不可写；测试直接用 csrPoke 模拟中断源。
	c.csrPoke(isa.CSRMip, 1<<intrBitMEI|1<<intrBitSEI|1<<intrBitSSI)

	// S 模式：M 级中断不受 MIE 影响，MEI 优先级最高。
	c.Priv = PrivS
	if code, ok := c.PendingInterrupt(); !ok || code != intrBitMEI {
		t.Errorf("期望 MEI(%d)，实际 code=%d ok=%v", intrBitMEI, code, ok)
	}

	// 去掉 MEI 后，未降级的 SEI 先于 SSI。
	c.csrPoke(isa.CSRMip, 1<<intrBitSEI|1<<intrBitSSI)
	if code, _ := c.PendingInterrupt(); code != intrBitSEI {
		t.Errorf("期望 SEI(%d)，实际 %d", intrBitSEI, code)
	}

	// 降级 SEI 后，未降级的 SSI 优先于被降级的 SEI。
	c.CSRWrite(isa.CSRMideleg, 1<<intrBitSEI)
	if code, _ := c.PendingInterrupt(); code != intrBitSSI {
		t.Errorf("未降级优先：期望 SSI(%d)，实际 %d", intrBitSSI, code)
	}

	// 只剩被降级的 SEI：S 模式 SIE=1 → 响应；SIE=0 → 不响应。
	c.csrPoke(isa.CSRMip, 1<<intrBitSEI)
	c.csrPoke(isa.CSRMstatus, isa.MstatusSIE)
	if code, ok := c.PendingInterrupt(); !ok || code != intrBitSEI {
		t.Errorf("SIE=1 时应响应 SEI，实际 code=%d ok=%v", code, ok)
	}
	c.csrPoke(isa.CSRMstatus, 0)
	if _, ok := c.PendingInterrupt(); ok {
		t.Error("SIE=0 时 S 模式不应响应中断")
	}

	// M 模式：MIE=0 → 不响应；MIE=1 → 响应未降级的 MEI。
	c.csrPoke(isa.CSRMip, 1<<intrBitMEI)
	c.Priv = PrivM
	c.csrPoke(isa.CSRMstatus, 0)
	if _, ok := c.PendingInterrupt(); ok {
		t.Error("MIE=0 时 M 模式不应响应中断")
	}
	c.csrPoke(isa.CSRMstatus, isa.MstatusMIE)
	if code, ok := c.PendingInterrupt(); !ok || code != intrBitMEI {
		t.Errorf("MIE=1 时应响应 MEI，实际 code=%d ok=%v", code, ok)
	}
}

// TestMRETSemantics 校验 A-37：mret 恢复 MPP/MPIE 并置 MPP=U、清 MPRV、
// PC 取 mepc 且 bit0 恒 0。
func TestMRETSemantics(t *testing.T) {
	c := newTestCore(t, 0x30200073) // mret
	c.csrPoke(isa.CSRMstatus, uint64(PrivS)<<isa.MstatusMPPShift|isa.MstatusMPIE|isa.MstatusMPRV)
	c.csrPoke(isa.CSRMepc, testBase+0x41) // 故意造奇数，验证 bit0 清零
	if err := c.Step(); err != nil {
		t.Fatalf("mret: %v", err)
	}
	if c.Priv != PrivS {
		t.Errorf("特权级=%v，期望 S", c.Priv)
	}
	if c.PC != testBase+0x40 {
		t.Errorf("PC=%#x，期望 %#x", c.PC, testBase+0x40)
	}
	ms := c.csrPeek(isa.CSRMstatus)
	if ms&isa.MstatusMIE == 0 {
		t.Error("MIE 应恢复为 MPIE=1")
	}
	if ms&isa.MstatusMPIE == 0 {
		t.Error("MPIE 应置 1")
	}
	if mpp := (ms & isa.MstatusMPP) >> isa.MstatusMPPShift; mpp != uint64(PrivU) {
		t.Errorf("MPP=%d，期望 U(0)", mpp)
	}
	if ms&isa.MstatusMPRV != 0 {
		t.Error("MPRV 应被 mret 清零（A-37）")
	}

	// MPP=M 时 mret 必须**保留** MPRV（Priv 1.12 §3.3.2："changes the privilege
	// mode to a mode less privileged than M"才清）。MPRV=1 的 M 态 trap 处理完
	// 回到 M 态后仍以 MPP 指定的有效特权做翻译（rv64si-p-dirty 依赖此语义）。
	c = newTestCore(t, 0x30200073)
	c.csrPoke(isa.CSRMstatus, uint64(PrivM)<<isa.MstatusMPPShift|isa.MstatusMPIE|isa.MstatusMPRV)
	c.csrPoke(isa.CSRMepc, testBase)
	if err := c.Step(); err != nil {
		t.Fatalf("mret: %v", err)
	}
	if c.Priv != PrivM {
		t.Errorf("特权级=%v，期望 M", c.Priv)
	}
	if c.csrPeek(isa.CSRMstatus)&isa.MstatusMPRV == 0 {
		t.Error("MPP=M 时 mret 不应清 MPRV（Priv 1.12 §3.3.2）")
	}

	// 非 M 模式执行 mret → 非法指令。
	c = newTestCore(t, 0x30200073)
	c.Priv = PrivS
	if err := c.Step(); err != nil {
		t.Fatalf("mret: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("S 模式 mret 的 mcause=%d，期望 2", got)
	}
}

// TestSRETSemantics 校验 A-38：sret 恢复 SPP/SPIE，并受 TSR 与特权级约束。
func TestSRETSemantics(t *testing.T) {
	c := newTestCore(t, 0x10200073) // sret
	c.Priv = PrivS
	c.csrPoke(isa.CSRMstatus, isa.MstatusSPP|isa.MstatusSPIE)
	c.csrPoke(isa.CSRSepc, testBase+0x81)
	if err := c.Step(); err != nil {
		t.Fatalf("sret: %v", err)
	}
	if c.Priv != PrivS {
		t.Errorf("特权级=%v，期望 S（SPP=1）", c.Priv)
	}
	if c.PC != testBase+0x80 {
		t.Errorf("PC=%#x，期望 %#x", c.PC, testBase+0x80)
	}
	ms := c.csrPeek(isa.CSRMstatus)
	if ms&isa.MstatusSIE == 0 {
		t.Error("SIE 应恢复为 SPIE=1")
	}
	if ms&isa.MstatusSPIE == 0 {
		t.Error("SPIE 应置 1")
	}
	if ms&isa.MstatusSPP != 0 {
		t.Error("SPP 应清零")
	}

	// TSR=1 时 S 模式 sret 非法。
	c = newTestCore(t, 0x10200073)
	c.Priv = PrivS
	c.CSRWrite(isa.CSRMstatus, isa.MstatusTSR)
	if err := c.Step(); err != nil {
		t.Fatalf("sret: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("TSR=1 的 sret mcause=%d，期望 2", got)
	}

	// U 模式 sret 非法。
	c = newTestCore(t, 0x10200073)
	c.Priv = PrivU
	if err := c.Step(); err != nil {
		t.Fatalf("sret: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("U 模式 sret mcause=%d，期望 2", got)
	}
}

// TestIllegalCSRDelegatedToS 校验「S 模式非法 CSR 访问 + medeleg[2]」降级到 S。
func TestIllegalCSRDelegatedToS(t *testing.T) {
	w := encCSR(2, 10, 0, isa.CSRMscratch) // csrrs a0, mscratch, x0（S 模式非法）
	c := newTestCore(t, w)
	c.CSRWrite(isa.CSRMtvec, trapMtvecBase)
	c.CSRWrite(isa.CSRStvec, trapStvecBase)
	c.CSRWrite(isa.CSRMedeleg, 1<<isa.CauseIllegalInsn)
	c.Priv = PrivS
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRScause); got != isa.CauseIllegalInsn {
		t.Errorf("scause=%d，期望 2", got)
	}
	if got := c.csrPeek(isa.CSRStval); got != uint64(w) {
		t.Errorf("stval=%#x，期望指令编码 %#x", got, w)
	}
	if got := c.csrPeek(isa.CSRSepc); got != testBase {
		t.Errorf("sepc=%#x，期望 %#x", got, testBase)
	}
	if c.Priv != PrivS {
		t.Errorf("特权级=%v，期望 S", c.Priv)
	}
	if c.PC != trapStvecBase {
		t.Errorf("PC=%#x，期望 stvec BASE %#x", c.PC, trapStvecBase)
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Errorf("mcause 不应被写，实际 %d", got)
	}
}

// TestTrapCSRTVM 校验 mstatus.TVM 拦截 S 态 satp 访问（csr.md §3.2）。
func TestTrapCSRTVM(t *testing.T) {
	c := newTestCore(t)
	c.Priv = PrivS
	c.CSRWrite(isa.CSRMtvec, trapMtvecBase)

	// TVM=0：S 态可读写 satp。
	if !c.CheckCSRPriv(isa.CSRSatp) {
		t.Error("TVM=0 时 S 态应可访问 satp")
	}
	// TVM=1：S 态访问 satp 为非法指令。
	c.CSRWrite(isa.CSRMstatus, isa.MstatusTVM)
	if c.CheckCSRPriv(isa.CSRSatp) {
		t.Error("TVM=1 时 S 态访问 satp 应非法")
	}
	// M 态不受 TVM 约束。
	c.Priv = PrivM
	if !c.CheckCSRPriv(isa.CSRSatp) {
		t.Error("TVM=1 时 M 态仍应可访问 satp")
	}
}

// assertSTrap 断言一次已降级到 S 的 trap 结果。
func assertSTrap(t *testing.T, c *Core, cause, tval uint64, from Priv) {
	t.Helper()
	if c.Priv != PrivS {
		t.Fatalf("特权级=%v，期望 S", c.Priv)
	}
	if got := c.csrPeek(isa.CSRScause); got != cause {
		t.Errorf("scause=%#x，期望 %#x", got, cause)
	}
	if got := c.csrPeek(isa.CSRStval); got != tval {
		t.Errorf("stval=%#x，期望 %#x", got, tval)
	}
	if got := c.csrPeek(isa.CSRSepc); got&1 != 0 {
		t.Errorf("sepc=%#x 的 bit0 应为 0", got)
	}
	ms := c.csrPeek(isa.CSRMstatus)
	if from == PrivS && ms&isa.MstatusSPP == 0 {
		t.Error("SPP 应记录来源特权级 S")
	}
	if ms&isa.MstatusSIE != 0 {
		t.Error("SIE 应在 trap 入口清零")
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Errorf("委托后不应写 mcause，实际 %d", got)
	}
}

// assertMTrap 断言一次在 M 模式响应的 trap 结果。
func assertMTrap(t *testing.T, c *Core, cause, tval uint64, from Priv) {
	t.Helper()
	if c.Priv != PrivM {
		t.Fatalf("特权级=%v，期望 M", c.Priv)
	}
	if got := c.csrPeek(isa.CSRMcause); got != cause {
		t.Errorf("mcause=%#x，期望 %#x", got, cause)
	}
	if got := c.csrPeek(isa.CSRMtval); got != tval {
		t.Errorf("mtval=%#x，期望 %#x", got, tval)
	}
	if got := c.csrPeek(isa.CSRMepc); got&1 != 0 {
		t.Errorf("mepc=%#x 的 bit0 应为 0", got)
	}
	if mpp := (c.csrPeek(isa.CSRMstatus) & isa.MstatusMPP) >> isa.MstatusMPPShift; mpp != uint64(from) {
		t.Errorf("MPP=%d，期望 %d", mpp, from)
	}
	if c.csrPeek(isa.CSRMstatus)&isa.MstatusMIE != 0 {
		t.Error("MIE 应在 trap 入口清零")
	}
	if got := c.csrPeek(isa.CSRScause); got != 0 {
		t.Errorf("未委托时不应写 scause，实际 %d", got)
	}
}
