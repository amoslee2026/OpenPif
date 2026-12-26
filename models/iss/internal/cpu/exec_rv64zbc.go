// 本文件实现 Zbc（无进位乘法）的 RV64 执行器。
//
// 语义要点（RISC-V Bit-Manipulation ISA Zbc v1.0）：
//   - 128 位无进位积按位移异或求和（不进位加法即异或）；
//   - clmul 取低 64 位，clmulh 取高 64 位，clmulr 取 product[126:63]。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbc v1.0；spec/design/mas_backend.md §Zbc
package cpu

import (
	"openpif/iss/internal/isa"
)

// init 注册 Zbc 全部 3 条执行器（名字与 isa.Entry.Name 逐字一致）。
func init() {
	Register("clmul", execCLMUL)
	Register("clmulh", execCLMULH)
	Register("clmulr", execCLMULR)
}

// clmul128 返回 a × b 的 128 位无进位积（低/高 64 位）。
// 无进位加法就是逐位异或，因此直接按 rs2 的置位把 a<<i 异或进 128 位积。
func clmul128(a, b uint64) (lo, hi uint64) {
	for i := range 64 {
		if (b>>i)&1 == 0 {
			continue
		}
		lo ^= a << i
		if i > 0 {
			hi ^= a >> (64 - i)
		}
	}
	return lo, hi
}

// execCLMUL 实现 clmul：无进位积的低 64 位。
func execCLMUL(c *Core, in *isa.Insn) error {
	lo, _ := clmul128(c.X[in.Rs1], c.X[in.Rs2])
	c.SetReg(in.Rd, lo)
	return nil
}

// execCLMULH 实现 clmulh：无进位积的高 64 位。
func execCLMULH(c *Core, in *isa.Insn) error {
	_, hi := clmul128(c.X[in.Rs1], c.X[in.Rs2])
	c.SetReg(in.Rd, hi)
	return nil
}

// execCLMULR 实现 clmulr：无进位积的 product[126:63]。
func execCLMULR(c *Core, in *isa.Insn) error {
	lo, hi := clmul128(c.X[in.Rs1], c.X[in.Rs2])
	c.SetReg(in.Rd, (lo>>63)|(hi<<1))
	return nil
}
