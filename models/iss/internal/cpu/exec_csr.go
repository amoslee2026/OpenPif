// 本文件实现 6 条 CSR 指令：csrrw/csrrs/csrrc 与立即数形式 csrrwi/csrrsi/csrrci。
//
// 语义要点（RISC-V Privileged Spec 1.12 §9.1，契约 §3）：
//   - 先做特权级检查（CheckCSRPriv），再区分「读」与「写」两半；
//   - csrrw 且 rd==x0 时不读 CSR（规范禁止读副作用）；csrrs/csrrc 且 rs1==x0
//     （立即数形式的 uimm==0）时不写 CSR（规范禁止写副作用）；
//   - 写只读 CSR、或访问不存在的 CSR 地址 → 非法指令异常，mtval 填指令编码
//     （R3S1 表 5.2：cause 2 的 mtval 为指令码）；
//   - 访问在指令退休边界生效：本文件只通过 CSRRead/CSRWrite 改变 CSR 状态，
//     trap 入口（trap.go）负责保存 mepc 与切换特权级。
//
// @spec-ref R3S1 §4.6（CSR 访问）、§5.2.1（异常响应）、表 5.2（mtval）；
// spec/design/iss_matrix_csr.md §1–§2
// @agent-caution 六条指令共用一个实现，避免读/写两半的规则在六个地方各写一遍。
package cpu

import "openpif/iss/internal/isa"

// csrOp 区分三条 CSR 读改写指令的写语义。
type csrOp uint8

const (
	// csrOpWrite 对应 csrrw/csrrwi：总是写，rd==x0 时不读。
	csrOpWrite csrOp = iota
	// csrOpSet 对应 csrrs/csrrsi：写 old|src，src==0 时不写。
	csrOpSet
	// csrOpClear 对应 csrrc/csrrci：写 old&^src，src==0 时不写。
	csrOpClear
)

// init 注册 6 条 CSR 指令。
func init() {
	Register("csrrw", func(c *Core, in *isa.Insn) error { return csrAccess(c, in, csrOpWrite, false) })
	Register("csrrs", func(c *Core, in *isa.Insn) error { return csrAccess(c, in, csrOpSet, false) })
	Register("csrrc", func(c *Core, in *isa.Insn) error { return csrAccess(c, in, csrOpClear, false) })
	Register("csrrwi", func(c *Core, in *isa.Insn) error { return csrAccess(c, in, csrOpWrite, true) })
	Register("csrrsi", func(c *Core, in *isa.Insn) error { return csrAccess(c, in, csrOpSet, true) })
	Register("csrrci", func(c *Core, in *isa.Insn) error { return csrAccess(c, in, csrOpClear, true) })
}

// csrAccess 是 6 条 CSR 指令的共同实现。imm=true 表示源操作数取 rs1 字段的
// 5 位零扩展立即数（csrr*i）。
func csrAccess(c *Core, in *isa.Insn, op csrOp, imm bool) error {
	addr := uint16(in.Imm) & 0xfff
	if !c.CheckCSRPriv(addr) {
		return c.illegalInsn(in)
	}

	var src uint64
	if imm {
		src = uint64(in.Rs1)
	} else {
		src = c.X[in.Rs1]
	}
	// csrrs/csrrc 的源为 0 时按规范不产生写副作用。
	write := op == csrOpWrite || src != 0

	// csrrw rd==x0：不允许读 CSR。trace 的 old 取落库原始值（诊断字段）。
	if op == csrOpWrite && in.Rd == 0 {
		old := c.csrPeek(addr)
		if !c.CSRWrite(addr, src) {
			return c.illegalInsn(in)
		}
		after, ok := c.CSRRead(addr)
		if !ok {
			after = src
		}
		c.NoteCSR(addr, old, after, true)
		return nil
	}

	old, ok := c.CSRRead(addr)
	if !ok {
		return c.illegalInsn(in)
	}

	// 先完成 CSR 写，再写回 rd：写失败（只读/未登记）时指令整体不生效，
	// rd 必须保持原值（异常指令不得改变架构状态）。
	newVal := old
	if write {
		nv := src
		switch op {
		case csrOpSet:
			nv = old | src
		case csrOpClear:
			nv = old &^ src
		}
		if !c.CSRWrite(addr, nv) {
			return c.illegalInsn(in)
		}
		// trace 的 new 记录 CSR 的架构读值（WARL 归一后的结果）。
		if after, ok := c.CSRRead(addr); ok {
			newVal = after
		} else {
			newVal = nv
		}
	}
	c.SetReg(in.Rd, old)
	c.NoteCSR(addr, old, newVal, write)
	return nil
}
