// 本文件实现 Zbkx（交叉置换）的 RV64 执行器。
//
// 语义要点（RISC-V Bit-Manipulation ISA Zbkx v1.0）：
//   - xperm8 按 rs2 的每个字节选 rs1 的字节，索引 >= 8 的字节结果取 0；
//   - xperm4 按 rs2 的每个 nibble 选 rs1 的 nibble（索引 0..15 恒有效）。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbkx v1.0
package cpu

import (
	"openpif/iss/internal/isa"
)

// init 注册 Zbkx 全部 2 条执行器（名字与 isa.Entry.Name 逐字一致）。
func init() {
	Register("xperm4", execXPERM4)
	Register("xperm8", execXPERM8)
}

// execXPERM8 实现 xperm8：逐字节按 rs2 的字节索引重新排列 rs1。
func execXPERM8(c *Core, in *isa.Insn) error {
	src, idx := c.X[in.Rs1], c.X[in.Rs2]
	var r uint64
	for i := range 8 {
		n := byte(idx >> (8 * i))
		if n < 8 {
			r |= uint64(byte(src>>(8*uint(n)))) << (8 * i)
		}
	}
	c.SetReg(in.Rd, r)
	return nil
}

// execXPERM4 实现 xperm4：逐 nibble 按 rs2 的 nibble 索引重新排列 rs1。
func execXPERM4(c *Core, in *isa.Insn) error {
	src, idx := c.X[in.Rs1], c.X[in.Rs2]
	var r uint64
	for i := range 16 {
		n := uint((idx >> (4 * i)) & 0xf)
		r |= ((src >> (4 * n)) & 0xf) << (4 * i)
	}
	c.SetReg(in.Rd, r)
	return nil
}
