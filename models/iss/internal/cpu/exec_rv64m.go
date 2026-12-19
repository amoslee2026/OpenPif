// 本文件实现 RV64M 乘除法扩展的全部执行器。
//
// 语义要点（均来自规范，不产生异常——除零与溢出都有固定返回值）：
//   - mul 只取积的低 XLEN 位，有符号与无符号的低位积相同，故共用一个实现；
//   - mulh/mulhsu/mulhu 取高位积，必须按操作数的符号性做修正；
//   - div 除以 0 → -1；divu 除以 0 → 2^64-1；rem/remu 除以 0 → 被除数；
//   - 最小负数 ÷ -1（唯一溢出）时 div 返回最小负数、rem 返回 0；
//   - RV64 的 *W 变体只对低 32 位运算，结果符号扩展到 64 位后写入 rd。
//
// 写回一律经 c.SetReg，保证 trace 的 rd/wdata 字段完整。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 7 章（M 扩展）；R3S1 §1.2.2 表 1.3
// @agent-caution *W 变体的结果必须经 sext32 符号扩展（mulw/divw/remw 同为
// int32 语义）；divu/remu 的被除数与除数按零扩展的 32 位值参与运算，
// 不要误用 int32(a) 之类的有符号转换。
package cpu

import (
	"math/bits"

	"openpif/iss/internal/isa"
)

const (
	minI64 = int64(-1 << 63) // 最小有符号 64 位整数
	minI32 = int32(-1 << 31) // 最小有符号 32 位整数
)

// init 注册 RV64M 全部执行器（含 RV64 特有的 *W 字变体）。
func init() {
	Register("mul", execMUL)
	Register("mulh", execMULH)
	Register("mulhsu", execMULHSU)
	Register("mulhu", execMULHU)
	Register("mulw", execMULW)
	Register("div", execDIV)
	Register("divu", execDIVU)
	Register("divw", execDIVW)
	Register("divuw", execDIVUW)
	Register("rem", execREM)
	Register("remu", execREMU)
	Register("remw", execREMW)
	Register("remuw", execREMUW)
}

// ── 乘法 ────────────────────────────────────────────────────────────

// execMUL 实现 mul：rd ← (rs1 × rs2)[63:0]。
func execMUL(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]*c.X[in.Rs2])
	return nil
}

// execMULH 实现 mulh：rd ← (signed(rs1) × signed(rs2))[127:64]。
func execMULH(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, mulhSigned(c.X[in.Rs1], c.X[in.Rs2]))
	return nil
}

// execMULHSU 实现 mulhsu：rd ← (signed(rs1) × unsigned(rs2))[127:64]。
func execMULHSU(c *Core, in *isa.Insn) error {
	a, b := c.X[in.Rs1], c.X[in.Rs2]
	hi, _ := bits.Mul64(a, b)
	// 若 signed(a) 为负，其无符号表示比真值大 2^64，高位积需减去 b。
	if int64(a) < 0 {
		hi -= b
	}
	c.SetReg(in.Rd, hi)
	return nil
}

// execMULHU 实现 mulhu：rd ← (unsigned(rs1) × unsigned(rs2))[127:64]。
func execMULHU(c *Core, in *isa.Insn) error {
	hi, _ := bits.Mul64(c.X[in.Rs1], c.X[in.Rs2])
	c.SetReg(in.Rd, hi)
	return nil
}

// execMULW 实现 mulw：rd ← sext32((rs1 × rs2)[31:0])。
func execMULW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1]*c.X[in.Rs2])))
	return nil
}

// mulhSigned 返回两个 64 位补码整数之积的高 64 位。
//
// 推导：把补码操作数当作无符号数送给 bits.Mul64，若操作数为负，
// 无符号值比真值大 2^64，乘积相应多出 2^64 × 另一操作数，
// 因此从无符号高位积中减去另一操作数即可还原有符号高位积。
func mulhSigned(a, b uint64) uint64 {
	hi, _ := bits.Mul64(a, b)
	if int64(a) < 0 {
		hi -= b
	}
	if int64(b) < 0 {
		hi -= a
	}
	return hi
}

// ── 除法 ────────────────────────────────────────────────────────────

// execDIV 实现 div：有符号除法，向零取整；÷0 → -1，溢出 → 最小负数。
func execDIV(c *Core, in *isa.Insn) error {
	a, b := int64(c.X[in.Rs1]), int64(c.X[in.Rs2])
	var q int64
	switch {
	case b == 0:
		q = -1
	case a == minI64 && b == -1:
		q = minI64
	default:
		q = a / b
	}
	c.SetReg(in.Rd, uint64(q))
	return nil
}

// execDIVU 实现 divu：无符号除法；÷0 → 2^64-1。
func execDIVU(c *Core, in *isa.Insn) error {
	a, b := c.X[in.Rs1], c.X[in.Rs2]
	if b == 0 {
		c.SetReg(in.Rd, ^uint64(0))
		return nil
	}
	c.SetReg(in.Rd, a/b)
	return nil
}

// execDIVW 实现 divw：32 位有符号除法，结果符号扩展；÷0 → -1，溢出 → 最小 32 位负数。
func execDIVW(c *Core, in *isa.Insn) error {
	a, b := int32(c.X[in.Rs1]), int32(c.X[in.Rs2])
	var q int32
	switch {
	case b == 0:
		q = -1
	case a == minI32 && b == -1:
		q = minI32
	default:
		q = a / b
	}
	c.SetReg(in.Rd, sext32(uint32(q)))
	return nil
}

// execDIVUW 实现 divuw：32 位无符号除法，结果符号扩展；÷0 → 0xFFFFFFFF。
func execDIVUW(c *Core, in *isa.Insn) error {
	a, b := uint32(c.X[in.Rs1]), uint32(c.X[in.Rs2])
	if b == 0 {
		c.SetReg(in.Rd, sext32(^uint32(0)))
		return nil
	}
	c.SetReg(in.Rd, sext32(a/b))
	return nil
}

// ── 取余 ────────────────────────────────────────────────────────────

// execREM 实现 rem：有符号余数，符号随被除数；÷0 → 被除数，溢出 → 0。
func execREM(c *Core, in *isa.Insn) error {
	a, b := int64(c.X[in.Rs1]), int64(c.X[in.Rs2])
	var r int64
	switch {
	case b == 0:
		r = a
	case a == minI64 && b == -1:
		r = 0
	default:
		r = a % b
	}
	c.SetReg(in.Rd, uint64(r))
	return nil
}

// execREMU 实现 remu：无符号余数；÷0 → 被除数。
func execREMU(c *Core, in *isa.Insn) error {
	a, b := c.X[in.Rs1], c.X[in.Rs2]
	if b == 0 {
		c.SetReg(in.Rd, a)
		return nil
	}
	c.SetReg(in.Rd, a%b)
	return nil
}

// execREMW 实现 remw：32 位有符号余数，结果符号扩展；÷0 → 被除数（符号扩展），溢出 → 0。
func execREMW(c *Core, in *isa.Insn) error {
	a, b := int32(c.X[in.Rs1]), int32(c.X[in.Rs2])
	var r int32
	switch {
	case b == 0:
		r = a
	case a == minI32 && b == -1:
		r = 0
	default:
		r = a % b
	}
	c.SetReg(in.Rd, sext32(uint32(r)))
	return nil
}

// execREMUW 实现 remuw：32 位无符号余数，结果符号扩展；÷0 → 被除数（符号扩展）。
func execREMUW(c *Core, in *isa.Insn) error {
	a, b := uint32(c.X[in.Rs1]), uint32(c.X[in.Rs2])
	if b == 0 {
		c.SetReg(in.Rd, sext32(a))
		return nil
	}
	c.SetReg(in.Rd, sext32(a%b))
	return nil
}
