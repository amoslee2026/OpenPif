// 本文件实现 Zba（地址生成位操作）的 RV64 执行器。
//
// 语义要点（RISC-V Bit-Manipulation ISA Zba v1.0）：
//   - *.uw 形式只取 rs1 的低 32 位并零扩展（zext.w 口径），高 32 位不参与运算；
//   - 结果不做 *W 的符号扩展：add.uw / shNadd.uw 都是完整 64 位加法结果；
//   - slli.uw 的移位量是 6 位 shamt（0..63），源操作数先零扩展到 64 位再左移，
//     因此 shamt>=32 会把低位推到高 32 位，而不是 32 位内回绕。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zba v1.0；spec/design/mas_backend.md §Zba
// @agent-caution *.uw 必须是 zext32 而非 sext32；slli.uw 的 shamt 是 6 位。
package cpu

import (
	"openpif/iss/internal/isa"
)

// init 注册 Zba 全部 8 条执行器（名字与 isa.Entry.Name 逐字一致）。
func init() {
	Register("add.uw", execADDuw)
	Register("sh1add", execSH1ADD)
	Register("sh1add.uw", execSH1ADDuw)
	Register("sh2add", execSH2ADD)
	Register("sh2add.uw", execSH2ADDuw)
	Register("sh3add", execSH3ADD)
	Register("sh3add.uw", execSH3ADDuw)
	Register("slli.uw", execSLLIuw)
}

// zext32 把 32 位值零扩展到 64 位（Zba 的 *.uw 口径，也是 add.uw 的 zext.w 形式）。
func zext32(v uint64) uint64 { return uint64(uint32(v)) }

// execADDuw 实现 add.uw rd, rs1, rs2：rd ← rs2 + zext.w(rs1)。
func execADDuw(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs2]+zext32(c.X[in.Rs1]))
	return nil
}

// execSH1ADD 实现 sh1add rd, rs1, rs2：rd ← (rs1 << 1) + rs2。
func execSH1ADD(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (c.X[in.Rs1]<<1)+c.X[in.Rs2])
	return nil
}

// execSH1ADDuw 实现 sh1add.uw rd, rs1, rs2：rd ← (zext.w(rs1) << 1) + rs2。
func execSH1ADDuw(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (zext32(c.X[in.Rs1])<<1)+c.X[in.Rs2])
	return nil
}

// execSH2ADD 实现 sh2add rd, rs1, rs2：rd ← (rs1 << 2) + rs2。
func execSH2ADD(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (c.X[in.Rs1]<<2)+c.X[in.Rs2])
	return nil
}

// execSH2ADDuw 实现 sh2add.uw rd, rs1, rs2：rd ← (zext.w(rs1) << 2) + rs2。
func execSH2ADDuw(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (zext32(c.X[in.Rs1])<<2)+c.X[in.Rs2])
	return nil
}

// execSH3ADD 实现 sh3add rd, rs1, rs2：rd ← (rs1 << 3) + rs2。
func execSH3ADD(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (c.X[in.Rs1]<<3)+c.X[in.Rs2])
	return nil
}

// execSH3ADDuw 实现 sh3add.uw rd, rs1, rs2：rd ← (zext.w(rs1) << 3) + rs2。
func execSH3ADDuw(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (zext32(c.X[in.Rs1])<<3)+c.X[in.Rs2])
	return nil
}

// execSLLIuw 实现 slli.uw rd, rs1, shamt：rd ← zext.w(rs1) << shamt（shamt 6 位）。
func execSLLIuw(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, zext32(c.X[in.Rs1])<<uint(in.Imm&0x3f))
	return nil
}
