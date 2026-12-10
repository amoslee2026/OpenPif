// 本文件实现特权态控制流：异常/中断入口、委托（medeleg/mideleg）、
// mtvec/stvec 的 direct/vectored 入口选择，以及 mret/sret 的返回语义。
//
// 入口五步（R3S1 §5.1，PDF p71）：
//  1. 保存 PC 到 xepc；
//  2. 写 xcause（中断置最高位）与 xtval；
//  3. xstatus.xPIE ← xstatus.xIE，xIE ← 0；
//  4. 记录响应前特权级到 MPP/SPP，切到目标特权级；
//  5. 按 mtvec/stvec 计算入口 PC。
//
// 委托规则（R3S1 §5.1、A-39）：
//   - 机器模式下发生的异常/中断**不受委托控制**，一律在 M 模式响应；
//   - 非 M 模式的同步异常按 medeleg 对应位降级到 S，异步中断按 mideleg；
//   - 被降级的中断在 M 模式不响应（由 PendingInterrupt 的第二遍过滤保证）。
//
// @spec-ref R3S1 §5.1–§5.3（PDF p71–p75）、§19.1.2（mtvec/medeleg/mideleg）、
// §17.1.34（mret）、§17.1.53（sret）；spec/design/assumptions.md#A-37、#A-38、#A-39、#A-40
// @agent-caution xret 必须先读 xepc 再恢复特权级；PC 低位按 IALIGN=16 清零（bit0）。
package cpu

import (
	"openpif/iss/internal/isa"
	"openpif/iss/internal/trace"
)

// 中断仲裁顺序（R3S1 §5.3.1 表 5.1，PDF p74）：未降级条目在前，
// 被降级条目排在所有未降级条目之后（降级会降低该中断的就绪优先级）。
var (
	// intrPriorityNative 是未降级的中断源优先级（从高到低）。
	intrPriorityNative = []uint64{
		intrBitMCI,   // 1 L1 ECC 中断
		intrBitMEI,   // 2 M 态外部
		intrBitMSI,   // 3 M 态软件
		intrBitMTI,   // 4 M 态计时器
		intrBitSEI,   // 5 S 态外部
		intrBitSSI,   // 6 S 态软件
		intrBitSTI,   // 7 S 态计时器
		intrBitLCOFI, // 8 PMU 溢出
	}
	// intrPriorityDelegated 是可降级中断源的优先级（降级后按此顺序仲裁）。
	intrPriorityDelegated = []uint64{
		intrBitMCI,   // 9  L1 ECC（被降级）
		intrBitSEI,   // 10 S 态外部（被降级）
		intrBitSSI,   // 11 S 态软件（被降级）
		intrBitSTI,   // 12 S 态计时器（被降级）
		intrBitLCOFI, // 13 PMU 溢出（被降级）
	}
)

// init 注册 xret 类执行器（从 exec_system.go 迁入，便于与 trap 入口同文件维护）。
func init() {
	Register("mret", execMRET)
	Register("sret", execSRET)
}

// Trap 投递一次同步异常（cause 最高位为 0）并返回 ErrTrap。
//
// 目标特权级由 delegated 决定：委托命中则写 S 模式 trap 寄存器并进入 S，
// 否则写 M 模式 trap 寄存器并进入 M。tval 按 R3S1 表 5.2 由调用方给出。
func (c *Core) Trap(cause, tval uint64) error {
	// 取异常即清空 LR/SC 保留（as-built RTL 的 i_rsv_clr，见 spec/ip/isa.md §2.3）。
	c.clearReservation()
	epc := c.PC
	mode := c.Priv
	toS := c.delegated(cause, mode)

	if toS {
		// 委托响应：更新 sepc/scause/stval 与 sstatus 的 SIE/SPIE/SPP。
		c.writeTrapCSRs(isa.CSRSepc, isa.CSRScause, isa.CSRStval, epc, cause, tval)
		ms := c.csrPeek(isa.CSRMstatus)
		ns := ms &^ (isa.MstatusSIE | isa.MstatusSPIE | isa.MstatusSPP)
		if ms&isa.MstatusSIE != 0 {
			ns |= isa.MstatusSPIE
		}
		if mode == PrivS {
			ns |= isa.MstatusSPP
		}
		c.CSRWrite(isa.CSRMstatus, ns)
		c.Priv = PrivS
		c.SetNextPC(c.trapVector(isa.CSRStvec, cause))
	} else {
		// 机器模式响应（未委托，或异常本身就发生在 M 模式）。
		c.writeTrapCSRs(isa.CSRMepc, isa.CSRMcause, isa.CSRMtval, epc, cause, tval)
		ms := c.csrPeek(isa.CSRMstatus)
		ns := ms &^ (isa.MstatusMIE | isa.MstatusMPIE | isa.MstatusMPP)
		if ms&isa.MstatusMIE != 0 {
			ns |= isa.MstatusMPIE
		}
		ns |= uint64(mode) << isa.MstatusMPPShift
		c.CSRWrite(isa.CSRMstatus, ns)
		c.Priv = PrivM
		c.SetNextPC(c.trapVector(isa.CSRMtvec, cause))
	}

	c.lastTrap = &trace.Trap{Cause: cause, Tval: tval, Epc: epc, Mode: uint8(mode)}
	return ErrTrap
}

// writeTrapCSRs 写 xepc/xcause/xtval 三个 trap 寄存器。
// xepc 的 bit0 由 CSR 的 WARL 掩码清零（IALIGN=16）。
func (c *Core) writeTrapCSRs(epcCSR, causeCSR, tvalCSR uint16, epc, cause, tval uint64) {
	c.CSRWrite(epcCSR, epc)
	c.CSRWrite(causeCSR, cause)
	c.CSRWrite(tvalCSR, tval)
}

// delegated 判断 cause 是否降级到 S 模式响应。
//
//   - 机器模式发生的异常/中断不受委托控制（R3S1 §5.1）；
//   - 异步中断查 mideleg 对应位，同步异常查 medeleg 低 16 位（A-29）。
func (c *Core) delegated(cause uint64, mode Priv) bool {
	if mode == PrivM {
		return false
	}
	if isa.IsInterrupt(cause) {
		code := cause &^ isa.InterruptBit
		if code > 63 {
			return false
		}
		return c.csrPeek(isa.CSRMideleg)&(1<<code) != 0
	}
	if cause > 15 {
		return false
	}
	return c.csrPeek(isa.CSRMedeleg)&(1<<cause) != 0
}

// trapVector 按 mtvec/stvec 的 MODE 计算入口地址。
// MODE=1 时只有中断走 BASE+4×cause；异常始终走 BASE（R3S1 §5.2.1、§5.3.2）。
func (c *Core) trapVector(csr uint16, cause uint64) uint64 {
	v, ok := c.CSRRead(csr)
	if !ok {
		return 0
	}
	base := v &^ 0x3
	if isa.IsInterrupt(cause) && v&0x3 == 1 {
		return base + 4*(cause&^isa.InterruptBit)
	}
	return base
}

// PendingInterrupt 返回当前应响应中断的编号（不含 InterruptBit），按 §5.3.1 仲裁。
//
// 判定条件：mip & mie 非零，且目标特权级的中断使能允许响应；
// 未降级中断优先于被降级中断，被降级中断在 M 模式不可响应。
func (c *Core) PendingInterrupt() (uint64, bool) {
	pending := c.csrPeek(isa.CSRMip) & c.csrPeek(isa.CSRMie)
	if pending == 0 {
		return 0, false
	}
	ms := c.csrPeek(isa.CSRMstatus)
	deleg := c.csrPeek(isa.CSRMideleg)
	priv := c.Priv

	// 第一遍：未降级中断 → M 模式。M 态下需 MIE=1；S/U 态下无全局开关。
	for _, code := range intrPriorityNative {
		if pending&(1<<code) == 0 || deleg&(1<<code) != 0 {
			continue
		}
		if priv == PrivM && ms&isa.MstatusMIE == 0 {
			continue
		}
		return code, true
	}
	// 第二遍：被降级中断 → S 模式，M 态不响应。
	if priv == PrivM {
		return 0, false
	}
	for _, code := range intrPriorityDelegated {
		if pending&(1<<code) == 0 || deleg&(1<<code) == 0 {
			continue
		}
		if priv == PrivS && ms&isa.MstatusSIE == 0 {
			continue
		}
		return code, true
	}
	return 0, false
}

// TakeInterrupt 响应一次异步中断并返回 ErrTrap。
//
// 调用点必须在指令边界，且 c.PC 已指向即将执行的下一条指令——中断的 xepc
// 保存的是这条指令的地址（R3S1 §5.3.2 第 1 步）。xtval 按规范置 0。
func (c *Core) TakeInterrupt(code uint64) error {
	return c.Trap(isa.InterruptCause(code), 0)
}

// PrivilegeFromBits 把 mstatus.MPP/SPP 的位值转成 Priv。
// 保留编码 2'b10 不在 WARL 允许集内，按 U 处理（防御性分支）。
func PrivilegeFromBits(v uint64) Priv {
	switch Priv(v & 0x3) {
	case PrivU:
		return PrivU
	case PrivS:
		return PrivS
	case PrivM:
		return PrivM
	}
	return PrivU
}

// illegalInsn 以非法指令异常终止当前指令：cause 2，mtval=指令编码（表 5.2）。
func (c *Core) illegalInsn(in *isa.Insn) error {
	return c.Trap(isa.CauseIllegalInsn, uint64(in.Raw))
}

// execMRET 实现 mret（A-37：按 RISC-V 规范语义，含手册 §17.1.34 未列的两步）：
//
//	PC ← mepc；特权级 ← MPP；MIE ← MPIE；MPIE ← 1；MPP ← U；
//	MPRV ← 0（仅当返回特权级低于 M，Priv 1.12 §3.3.2）。
//
// 非 M 模式执行 mret 为非法指令（R3S1 §17.1.34）。
func execMRET(c *Core, in *isa.Insn) error {
	if c.Priv != PrivM {
		return c.illegalInsn(in)
	}
	epc, _ := c.CSRRead(isa.CSRMepc)
	c.clearReservation() // xret 同样使 LR/SC 保留失效（as-built RTL 的 i_rsv_clr）
	ms := c.csrPeek(isa.CSRMstatus)
	newPriv := PrivilegeFromBits((ms & isa.MstatusMPP) >> isa.MstatusMPPShift)

	ns := ms &^ (isa.MstatusMIE | isa.MstatusMPIE | isa.MstatusMPP)
	if ms&isa.MstatusMPIE != 0 {
		ns |= isa.MstatusMIE
	}
	ns |= isa.MstatusMPIE // MPIE ← 1
	// MPRV 只在「新特权级低于 M」时清零：规范原文是 "An MRET or SRET
	// instruction that changes the privilege mode to a mode less privileged
	// than M also sets MPRV=0"。返回 M 模式时保留 MPRV，MPRV=1 的 M 态 trap
	// 处理完 mret 回来仍以 MPP 指定的有效特权做翻译（rv64si-p-dirty 的
	// MPRV/SUM 用例依赖这一点；Spike 同语义）。
	if newPriv != PrivM {
		ns &^= isa.MstatusMPRV
	}
	c.CSRWrite(isa.CSRMstatus, ns)

	c.Priv = newPriv
	c.SetNextPC(epc &^ 1) // IALIGN=16：bit0 恒 0
	return nil
}

// execSRET 实现 sret（A-38）：
//
//	PC ← sepc；特权级 ← SPP；SPP ← 0；SIE ← SPIE；SPIE ← 1。
//
// U 模式执行 sret 为非法指令；S 模式下 mstatus.TSR=1 时同样为非法指令。
func execSRET(c *Core, in *isa.Insn) error {
	if c.Priv == PrivU {
		return c.illegalInsn(in)
	}
	ms := c.csrPeek(isa.CSRMstatus)
	if c.Priv == PrivS && ms&isa.MstatusTSR != 0 {
		return c.illegalInsn(in)
	}
	epc, _ := c.CSRRead(isa.CSRSepc)
	c.clearReservation() // xret 同样使 LR/SC 保留失效

	ns := ms &^ (isa.MstatusSIE | isa.MstatusSPIE | isa.MstatusSPP)
	if ms&isa.MstatusSPIE != 0 {
		ns |= isa.MstatusSIE
	}
	ns |= isa.MstatusSPIE // SPIE ← 1
	c.CSRWrite(isa.CSRMstatus, ns)

	if ms&isa.MstatusSPP != 0 {
		c.Priv = PrivS
	} else {
		c.Priv = PrivU
	}
	c.SetNextPC(epc &^ 1) // IALIGN=16：bit0 恒 0
	return nil
}
