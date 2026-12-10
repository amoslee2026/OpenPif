// 本文件实现自研指令 th.crcu8（custom-3 0x7B）的译码条目与执行器。
//
// 编码/语义的唯一出处：spec/ip/isa.md §2.18、spec/design/assumptions.md#A-237。
//
//	rd = (rs1 >> 8) ^ zext16(T[(rs1 ^ rs2) & 0xff])
//	T[x] = 8 步反射 CRC-16（poly 0xA001），即 CoreMark crcu8(d,c) 的表。
//
// 与 XThead 家族的区别：**没有 MXSTATUS 门控**（自研基础运算指令，复位即合法），
// 因此用 Register 而不是 RegisterGated。rs1[63:16] 经 (rs1>>8) 原样透传。
//
// @spec-ref spec/ip/isa.md §2.18
// @spec-ref spec/design/assumptions.md#A-237
package cpu

import "openpif/iss/internal/isa"

func init() {
	isa.AddEntries(&isa.Entry{
		Name:  "th.crcu8",
		Match: 0x0000007b, // custom-3, funct3=000, funct7=0000000
		Mask:  0xfe00707f, // funct7 | rs2 | rs1 | funct3 | rd | opcode 的自由位
		Fmt:   isa.FmtCustom,
		Ext:   "XQY", // 本仓自研扩展（非 厂商 A / 非 R3S1）
		Len:   4,
	})
	Register("th.crcu8", execThCrcu8)
}

// crc8Table 返回 T[x]：从 uint16(x) 起做 8 步反射 CRC-16 条件移位。
func crc8Table(x uint8) uint16 {
	l := uint16(x)
	for range 8 {
		if l&1 != 0 {
			l = (l >> 1) ^ 0xA001
		} else {
			l >>= 1
		}
	}
	return l
}

func execThCrcu8(c *Core, in *isa.Insn) error {
	rs1 := uint8(in.Raw >> 15 & 0x1f)
	rs2 := uint8(in.Raw >> 20 & 0x1f)
	rd := uint8(in.Raw >> 7 & 0x1f)
	crc := c.X[rs1]
	l := crc8Table(uint8(crc) ^ uint8(c.X[rs2]))
	c.SetReg(rd, (crc>>8)^uint64(l))
	return nil
}
