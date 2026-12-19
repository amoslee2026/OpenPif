// 本文件实现 Zbb（基础位操作）的 RV64 执行器。
//
// 语义要点（RISC-V Bit-Manipulation ISA Zbb v1.0）：
//   - clz/ctz/cpop 的计数范围是 64 位，结果 0..64（零输入时 clz=ctz=64）；
//   - clzw/ctzw/cpopw 只看低 32 位，结果 0..32，不做符号扩展；
//   - rol/ror 移位量取 rs2 低 6 位；rolw/rorw 取低 5 位且结果是 sext.w；
//   - 一元运算（clz/ctz/cpop/rev8/orc.b/sext.b/sext.h）的编码在 imm 字段带固定
//     模式（已由译码表掩码锁定），执行器一律忽略 in.Imm。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbb v1.0；spec/design/mas_backend.md §Zbb
package cpu

import (
	"math/bits"

	"openpif/iss/internal/isa"
)

// init 注册 Zbb 全部 23 条执行器（名字与 isa.Entry.Name 逐字一致）。
func init() {
	Register("andn", execANDN)
	Register("orn", execORN)
	Register("xnor", execXNOR)
	Register("clz", execCLZ)
	Register("clzw", execCLZW)
	Register("ctz", execCTZ)
	Register("ctzw", execCTZW)
	Register("cpop", execCPOP)
	Register("cpopw", execCPOPW)
	Register("max", execMAX)
	Register("maxu", execMAXU)
	Register("min", execMIN)
	Register("minu", execMINU)
	Register("rol", execROL)
	Register("ror", execROR)
	Register("rolw", execROLW)
	Register("rorw", execRORW)
	Register("rori", execRORI)
	Register("roriw", execRORIW)
	Register("rev8", execREV8)
	Register("orc.b", execORCB)
	Register("sext.b", execSEXTB)
	Register("sext.h", execSEXTH)
}

// execANDN 实现 andn rd, rs1, rs2：rd ← rs1 & ~rs2。
func execANDN(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]&^c.X[in.Rs2])
	return nil
}

// execORN 实现 orn rd, rs1, rs2：rd ← rs1 | ~rs2。
func execORN(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]|^c.X[in.Rs2])
	return nil
}

// execXNOR 实现 xnor rd, rs1, rs2：rd ← ~(rs1 ^ rs2)。
func execXNOR(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, ^(c.X[in.Rs1] ^ c.X[in.Rs2]))
	return nil
}

// execCLZ 实现 clz：64 位前导零计数（0 → 64）。
func execCLZ(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(bits.LeadingZeros64(c.X[in.Rs1])))
	return nil
}

// execCLZW 实现 clzw：低 32 位前导零计数（0..32）。
func execCLZW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(bits.LeadingZeros32(uint32(c.X[in.Rs1]))))
	return nil
}

// execCTZ 实现 ctz：64 位尾随零计数（0 → 64）。
func execCTZ(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(bits.TrailingZeros64(c.X[in.Rs1])))
	return nil
}

// execCTZW 实现 ctzw：低 32 位尾随零计数（0..32）。
func execCTZW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(bits.TrailingZeros32(uint32(c.X[in.Rs1]))))
	return nil
}

// execCPOP 实现 cpop：64 位 1 的个数。
func execCPOP(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(bits.OnesCount64(c.X[in.Rs1])))
	return nil
}

// execCPOPW 实现 cpopw：低 32 位 1 的个数。
func execCPOPW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(bits.OnesCount32(uint32(c.X[in.Rs1]))))
	return nil
}

// execMAX 实现 max：有符号最大值。
func execMAX(c *Core, in *isa.Insn) error {
	a, b := int64(c.X[in.Rs1]), int64(c.X[in.Rs2])
	if a < b {
		c.SetReg(in.Rd, c.X[in.Rs2])
	} else {
		c.SetReg(in.Rd, c.X[in.Rs1])
	}
	return nil
}

// execMAXU 实现 maxu：无符号最大值。
func execMAXU(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] < c.X[in.Rs2] {
		c.SetReg(in.Rd, c.X[in.Rs2])
	} else {
		c.SetReg(in.Rd, c.X[in.Rs1])
	}
	return nil
}

// execMIN 实现 min：有符号最小值。
func execMIN(c *Core, in *isa.Insn) error {
	a, b := int64(c.X[in.Rs1]), int64(c.X[in.Rs2])
	if a < b {
		c.SetReg(in.Rd, c.X[in.Rs1])
	} else {
		c.SetReg(in.Rd, c.X[in.Rs2])
	}
	return nil
}

// execMINU 实现 minu：无符号最小值。
func execMINU(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] < c.X[in.Rs2] {
		c.SetReg(in.Rd, c.X[in.Rs1])
	} else {
		c.SetReg(in.Rd, c.X[in.Rs2])
	}
	return nil
}

// execROL 实现 rol：64 位循环左移（移位量 rs2&63）。
func execROL(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, bits.RotateLeft64(c.X[in.Rs1], int(c.X[in.Rs2]&0x3f)))
	return nil
}

// execROR 实现 ror：64 位循环右移（移位量 rs2&63）。
func execROR(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, bits.RotateLeft64(c.X[in.Rs1], -int(c.X[in.Rs2]&0x3f)))
	return nil
}

// execROLW 实现 rolw：低 32 位循环左移（rs2&31），结果 sext.w。
func execROLW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(bits.RotateLeft32(uint32(c.X[in.Rs1]), int(c.X[in.Rs2]&0x1f))))
	return nil
}

// execRORW 实现 rorw：低 32 位循环右移（rs2&31），结果 sext.w。
func execRORW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(bits.RotateLeft32(uint32(c.X[in.Rs1]), -int(c.X[in.Rs2]&0x1f))))
	return nil
}

// execRORI 实现 rori：64 位循环右移，移位量 imm6。
func execRORI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, bits.RotateLeft64(c.X[in.Rs1], -int(in.Imm&0x3f)))
	return nil
}

// execRORIW 实现 roriw：低 32 位循环右移（imm5），结果 sext.w。
func execRORIW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(bits.RotateLeft32(uint32(c.X[in.Rs1]), -int(in.Imm&0x1f))))
	return nil
}

// execREV8 实现 rev8：字节序反转。
func execREV8(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, bits.ReverseBytes64(c.X[in.Rs1]))
	return nil
}

// execORCB 实现 orc.b：逐字节「非零 → 0xFF，零 → 0x00」。
func execORCB(c *Core, in *isa.Insn) error {
	v := c.X[in.Rs1]
	var r uint64
	for i := range 8 {
		if byte(v>>(8*i)) != 0 {
			r |= 0xff << (8 * i)
		}
	}
	c.SetReg(in.Rd, r)
	return nil
}

// execSEXTB 实现 sext.b：低字节符号扩展。
func execSEXTB(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(int64(int8(c.X[in.Rs1]))))
	return nil
}

// execSEXTH 实现 sext.h：低半字符号扩展。
func execSEXTH(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(int64(int16(c.X[in.Rs1]))))
	return nil
}
