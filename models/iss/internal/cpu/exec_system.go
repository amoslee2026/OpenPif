// 本文件实现 system 类指令：ecall/ebreak/xret/wfi/fence/fence.i/sfence.vma。
//
// I1 阶段的范围：
//   - ecall/ebreak 投递同步异常（经 Core.Trap，含 medeleg 委托）；
//   - wfi 在无中断控制器的当前模型下等价于 nop（规范允许），但受 mstatus.TW 约束；
//   - mret/sret 已迁入 trap.go（与 trap 入口同文件维护 xret 的状态搬移）；
//   - fence/fence.i/sfence.vma 在功能级 ISS 中是 nop（无缓存/无 TLB 需要刷新）；
//   - CSR 类 system 指令（csrrw/csrrs/...）归属 CSR 轨的 exec_csr.go，本文件不实现。
//
// 异常入口、委托与 xret 见 trap.go；CSR 指令见 exec_csr.go。
//
// @spec-ref RISC-V Privileged Spec 1.12 §3.3（xret）、§3.2（trap 入口）；
//
//	R3S1 §4（CSR）与 §5（异常）
//
// @agent-caution xret 必须先读取 mepc/sepc 再恢复特权级，且 PC 低位必须清零
// （IALIGN=16 时至少 bit0 为 0）。
package cpu

import "openpif/iss/internal/isa"

// init 注册 system 类执行器。
func init() {
	Register("ecall", execECALL)
	Register("ebreak", execEBREAK)
	Register("wfi", execWFI)
	Register("sfence.vma", execSFenceVMA)
	Register("fence", execFence)
	Register("fence.i", execFenceI)
}

// execECALL 实现 ecall：按当前特权级选择 cause（U=8/S=9/M=11），
// mtval 按规范置 0。
func execECALL(c *Core, _ *isa.Insn) error {
	var cause uint64
	switch c.Priv {
	case PrivU:
		cause = isa.CauseEcallU
	case PrivS:
		cause = isa.CauseEcallS
	default:
		cause = isa.CauseEcallM
	}
	return c.Trap(cause, 0)
}

// execEBREAK 实现 ebreak：breakpoint 异常（cause 3），mtval 按 R3S1 表 5.2 置 0。
func execEBREAK(c *Core, _ *isa.Insn) error {
	return c.Trap(isa.CauseBreakpoint, 0)
}

// execWFI 实现 wfi：无中断控制器时按 nop 处理（规范允许实现把 wfi 当 nop）。
// S/U 模式下 mstatus.TW=1 时 wfi 为非法指令（R3S1 §19.1.2.1，csr.md §3.2）。
// 待 CLINT 轨接入后改为「等待直到 mip&mie 非零」。
func execWFI(c *Core, in *isa.Insn) error {
	if c.Priv != PrivM && c.csrPeek(isa.CSRMstatus)&isa.MstatusTW != 0 {
		return c.illegalInsn(in)
	}
	return nil
}

// execSFenceVMA 实现 sfence.vma：功能级 ISS 无 TLB，等价 nop；
// 但权限检查必须保留（R3S1 §19.1.2.1、csr.md §3.2）：
//   - U 模式执行 sfence.vma 为非法指令；
//   - S 模式下 mstatus.TVM=1 时为非法指令（TVM 让 S 态无法刷新/探测地址翻译）。
func execSFenceVMA(c *Core, in *isa.Insn) error {
	if c.Priv == PrivU {
		return c.illegalInsn(in)
	}
	if c.Priv == PrivS && c.csrPeek(isa.CSRMstatus)&isa.MstatusTVM != 0 {
		return c.illegalInsn(in)
	}
	return nil
}

// execFence 实现 fence：功能级 ISS 无乱序访存，等价 nop。
func execFence(_ *Core, _ *isa.Insn) error { return nil }

// execFenceI 实现 fence.i：功能级 ISS 无指令缓存，等价 nop。
func execFenceI(_ *Core, _ *isa.Insn) error { return nil }
