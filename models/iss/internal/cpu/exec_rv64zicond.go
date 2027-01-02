// 本文件实现 Zicond（条件零化）的 RV64 执行器。
//
// 语义要点（Zicond v1.0）：czero.eqz 在 rs2 == 0 时把 rd 置 0，否则拷贝 rs1；
// czero.nez 条件取反。两个操作数都是 64 位，无符号/有符号解释无关。
//
// @spec-ref RISC-V Zicond v1.0
package cpu

import (
	"openpif/iss/internal/isa"
)

// init 注册 Zicond 全部 2 条执行器（名字与 isa.Entry.Name 逐字一致）。
func init() {
	Register("czero.eqz", execCZEROEQZ)
	Register("czero.nez", execCZERONEZ)
}

// execCZEROEQZ 实现 czero.eqz rd, rs1, rs2：rd ← rs2==0 ? 0 : rs1。
func execCZEROEQZ(c *Core, in *isa.Insn) error {
	if c.X[in.Rs2] == 0 {
		c.SetReg(in.Rd, 0)
	} else {
		c.SetReg(in.Rd, c.X[in.Rs1])
	}
	return nil
}

// execCZERONEZ 实现 czero.nez rd, rs1, rs2：rd ← rs2!=0 ? 0 : rs1。
func execCZERONEZ(c *Core, in *isa.Insn) error {
	if c.X[in.Rs2] != 0 {
		c.SetReg(in.Rd, 0)
	} else {
		c.SetReg(in.Rd, c.X[in.Rs1])
	}
	return nil
}
