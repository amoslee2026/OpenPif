// 本文件实现 Zbkb（位操作用于加密）的 RV64 执行器。
//
// 语义要点（RISC-V Bit-Manipulation ISA Zbkb v1.0 / Scalar Crypto）：
//   - pack 把两个低 32 位拼成 64 位；packw 拼的是低 16 位且结果 sext.w；
//   - packh 拼的是低 8 位；brev8 对每个字节内做比特反转。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbkb v1.0
package cpu

import (
	"math/bits"

	"openpif/iss/internal/isa"
)

// init 注册 Zbkb 全部 4 条执行器（名字与 isa.Entry.Name 逐字一致）。
func init() {
	Register("pack", execPACK)
	Register("packh", execPACKH)
	Register("packw", execPACKW)
	Register("brev8", execBREV8)
}

// execPACK 实现 pack：rd ← zext.w(rs1) | (zext.w(rs2) << 32)。
func execPACK(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, zext32(c.X[in.Rs1])|(zext32(c.X[in.Rs2])<<32))
	return nil
}

// execPACKH 实现 packh：rd ← rs1[7:0] | (rs2[7:0] << 8)。
func execPACKH(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, (c.X[in.Rs1]&0xff)|((c.X[in.Rs2]&0xff)<<8))
	return nil
}

// execPACKW 实现 packw：rd ← sext.w(rs1[15:0] | (rs2[15:0] << 16))。
func execPACKW(c *Core, in *isa.Insn) error {
	v := uint32(c.X[in.Rs1]&0xffff) | (uint32(c.X[in.Rs2]&0xffff) << 16)
	c.SetReg(in.Rd, sext32(v))
	return nil
}

// execBREV8 实现 brev8：逐字节比特反转。
func execBREV8(c *Core, in *isa.Insn) error {
	v := c.X[in.Rs1]
	var r uint64
	for i := range 8 {
		r |= uint64(bits.Reverse8(uint8(v>>(8*i)))) << (8 * i)
	}
	c.SetReg(in.Rd, r)
	return nil
}
