// 本文件实现 Zbs（单比特操作）的 RV64 执行器。
//
// 语义要点（RISC-V Bit-Manipulation ISA Zbs v1.0）：
//   - 移位量一律取低 6 位（rs2&63 或 imm6），因此 bit 号覆盖 0..63；
//   - 结果是完整 64 位位操作，不做符号扩展。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbs v1.0；spec/design/mas_backend.md §Zbs
package cpu

import (
	"openpif/iss/internal/isa"
)

// init 注册 Zbs 全部 8 条执行器（名字与 isa.Entry.Name 逐字一致）。
func init() {
	Register("bclr", execBCLR)
	Register("bclri", execBCLRi)
	Register("bext", execBEXT)
	Register("bexti", execBEXTi)
	Register("binv", execBINV)
	Register("binvi", execBINVi)
	Register("bset", execBSET)
	Register("bseti", execBSETi)
}

// execBCLR 实现 bclr rd, rs1, rs2：rd ← rs1 &^ (1 << (rs2&63))。
func execBCLR(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]&^(uint64(1)<<(c.X[in.Rs2]&0x3f)))
	return nil
}

// execBCLRi 实现 bclri rd, rs1, shamt。
func execBCLRi(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]&^(uint64(1)<<uint(in.Imm&0x3f)))
	return nil
}

// execBEXT 实现 bext rd, rs1, rs2：rd ← (rs1 >> (rs2&63)) & 1。
func execBEXT(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (c.X[in.Rs1]>>(c.X[in.Rs2]&0x3f))&1)
	return nil
}

// execBEXTi 实现 bexti rd, rs1, shamt。
func execBEXTi(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (c.X[in.Rs1]>>uint(in.Imm&0x3f))&1)
	return nil
}

// execBINV 实现 binv rd, rs1, rs2：rd ← rs1 ^ (1 << (rs2&63))。
func execBINV(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]^(uint64(1)<<(c.X[in.Rs2]&0x3f)))
	return nil
}

// execBINVi 实现 binvi rd, rs1, shamt。
func execBINVi(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]^(uint64(1)<<uint(in.Imm&0x3f)))
	return nil
}

// execBSET 实现 bset rd, rs1, rs2：rd ← rs1 | (1 << (rs2&63))。
func execBSET(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]|(uint64(1)<<(c.X[in.Rs2]&0x3f)))
	return nil
}

// execBSETi 实现 bseti rd, rs1, shamt。
func execBSETi(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]|(uint64(1)<<uint(in.Imm&0x3f)))
	return nil
}
