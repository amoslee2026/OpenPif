// 本文件实现 RV64I 基础整数指令的全部执行器（含 RV64 的 *W 字运算）。
//
// 编码约定：
//   - 译码与立即数提取由 isa 包完成（in.Imm 已符号扩展或多路展开）；
//   - 写回一律经 c.SetReg（保证 trace 的 rd/wdata 字段完整）；
//   - 访存一律经 c.loadMem/c.storeMem（对齐检查、访问错误、trace 记账集中一处）；
//   - 分支跳转一律经 c.SetNextPC。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 2 章（RV64I）；R3S1 §1.2.2 表 1.3
// @agent-caution 32 位字运算（*W）必须把结果符号扩展到 64 位，否则 RV64 语义错。
package cpu

import (
	"openpif/iss/internal/isa"
)

// init 注册 RV64I 全部执行器。压缩指令展开后也落到这些名字上。
func init() {
	// ── U 型 ──
	Register("lui", execLUI)
	Register("auipc", execAUIPC)
	// ── 跳转 ──
	Register("jal", execJAL)
	Register("jalr", execJALR)
	// ── 条件分支 ──
	Register("beq", execBEQ)
	Register("bne", execBNE)
	Register("blt", execBLT)
	Register("bge", execBGE)
	Register("bltu", execBLTU)
	Register("bgeu", execBGEU)
	// ── load ──
	Register("lb", execLB)
	Register("lh", execLH)
	Register("lw", execLW)
	Register("ld", execLD)
	Register("lbu", execLBU)
	Register("lhu", execLHU)
	Register("lwu", execLWU)
	// ── store ──
	Register("sb", execSB)
	Register("sh", execSH)
	Register("sw", execSW)
	Register("sd", execSD)
	// ── OP-IMM ──
	Register("addi", execADDI)
	Register("slti", execSLTI)
	Register("sltiu", execSLTIU)
	Register("xori", execXORI)
	Register("ori", execORI)
	Register("andi", execANDI)
	Register("slli", execSLLI)
	Register("srli", execSRLI)
	Register("srai", execSRAI)
	// ── OP ──
	Register("add", execADD)
	Register("sub", execSUB)
	Register("sll", execSLL)
	Register("slt", execSLT)
	Register("sltu", execSLTU)
	Register("xor", execXOR)
	Register("srl", execSRL)
	Register("sra", execSRA)
	Register("or", execOR)
	Register("and", execAND)
	// ── OP-IMM-32 / OP-32 ──
	Register("addiw", execADDIW)
	Register("slliw", execSLLIW)
	Register("srliw", execSRLIW)
	Register("sraiw", execSRAIW)
	Register("addw", execADDW)
	Register("subw", execSUBW)
	Register("sllw", execSLLW)
	Register("srlw", execSRLW)
	Register("sraw", execSRAW)
}

// sext32 把 32 位值符号扩展到 64 位（RV64 的 *W 指令语义）。
func sext32(v uint32) uint64 { return uint64(int64(int32(v))) }

// ── U 型 ────────────────────────────────────────────────────────────

// execLUI 实现 lui rd, imm[31:12]：把符号扩展后的立即数直接写 rd。
func execLUI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(in.Imm))
	return nil
}

// execAUIPC 实现 auipc rd, imm：rd ← PC + (imm<<12)。
func execAUIPC(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.PC+uint64(in.Imm))
	return nil
}

// ── 跳转 ────────────────────────────────────────────────────────────

// execJAL 实现 jal rd, offset：写返回地址（PC+指令长度）并跳转。
// 指令长度取 in.Len，因此 c.jal（16 位）的返回地址自动正确。
func execJAL(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.PC+uint64(in.Len))
	c.SetNextPC(c.PC + uint64(in.Imm))
	return nil
}

// execJALR 实现 jalr rd, rs1, imm：目标地址最低位清零（规范要求）。
// 注意先读 rs1 再写 rd，兼容 rd==rs1 的情形（c.SetReg 在取址之后调用）。
func execJALR(c *Core, in *isa.Insn) error {
	target := (c.X[in.Rs1] + uint64(in.Imm)) &^ 1
	c.SetReg(in.Rd, c.PC+uint64(in.Len))
	c.SetNextPC(target)
	return nil
}

// ── 条件分支 ────────────────────────────────────────────────────────

// execBEQ 实现 beq：rs1 == rs2 时跳转。
func execBEQ(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] == c.X[in.Rs2] {
		c.SetNextPC(c.PC + uint64(in.Imm))
	}
	return nil
}

// execBNE 实现 bne：rs1 != rs2 时跳转。
func execBNE(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] != c.X[in.Rs2] {
		c.SetNextPC(c.PC + uint64(in.Imm))
	}
	return nil
}

// execBLT 实现 blt：有符号比较 rs1 < rs2 时跳转。
func execBLT(c *Core, in *isa.Insn) error {
	if int64(c.X[in.Rs1]) < int64(c.X[in.Rs2]) {
		c.SetNextPC(c.PC + uint64(in.Imm))
	}
	return nil
}

// execBGE 实现 bge：有符号比较 rs1 >= rs2 时跳转。
func execBGE(c *Core, in *isa.Insn) error {
	if int64(c.X[in.Rs1]) >= int64(c.X[in.Rs2]) {
		c.SetNextPC(c.PC + uint64(in.Imm))
	}
	return nil
}

// execBLTU 实现 bltu：无符号比较 rs1 < rs2 时跳转。
func execBLTU(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] < c.X[in.Rs2] {
		c.SetNextPC(c.PC + uint64(in.Imm))
	}
	return nil
}

// execBGEU 实现 bgeu：无符号比较 rs1 >= rs2 时跳转。
func execBGEU(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] >= c.X[in.Rs2] {
		c.SetNextPC(c.PC + uint64(in.Imm))
	}
	return nil
}

// ── load ────────────────────────────────────────────────────────────

// execLB 实现 lb：读 1 字节并符号扩展到 64 位。
func execLB(c *Core, in *isa.Insn) error {
	v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), 1)
	if err != nil {
		return err
	}
	c.SetReg(in.Rd, uint64(int64(int8(v))))
	return nil
}

// execLH 实现 lh：读 2 字节并符号扩展到 64 位。
func execLH(c *Core, in *isa.Insn) error {
	v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), 2)
	if err != nil {
		return err
	}
	c.SetReg(in.Rd, uint64(int64(int16(v))))
	return nil
}

// execLW 实现 lw：读 4 字节并符号扩展到 64 位。
func execLW(c *Core, in *isa.Insn) error {
	v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), 4)
	if err != nil {
		return err
	}
	c.SetReg(in.Rd, sext32(uint32(v)))
	return nil
}

// execLD 实现 ld：读 8 字节。
func execLD(c *Core, in *isa.Insn) error {
	v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), 8)
	if err != nil {
		return err
	}
	c.SetReg(in.Rd, v)
	return nil
}

// execLBU 实现 lbu：读 1 字节、零扩展。
func execLBU(c *Core, in *isa.Insn) error {
	v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), 1)
	if err != nil {
		return err
	}
	c.SetReg(in.Rd, v&0xff)
	return nil
}

// execLHU 实现 lhu：读 2 字节、零扩展。
func execLHU(c *Core, in *isa.Insn) error {
	v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), 2)
	if err != nil {
		return err
	}
	c.SetReg(in.Rd, v&0xffff)
	return nil
}

// execLWU 实现 lwu：读 4 字节、零扩展（RV64 专有）。
func execLWU(c *Core, in *isa.Insn) error {
	v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), 4)
	if err != nil {
		return err
	}
	c.SetReg(in.Rd, v&0xffffffff)
	return nil
}

// ── store ───────────────────────────────────────────────────────────

// execSB 实现 sb：写 1 字节。
func execSB(c *Core, in *isa.Insn) error {
	return c.storeMem(c.X[in.Rs1]+uint64(in.Imm), 1, c.X[in.Rs2])
}

// execSH 实现 sh：写 2 字节。
func execSH(c *Core, in *isa.Insn) error {
	return c.storeMem(c.X[in.Rs1]+uint64(in.Imm), 2, c.X[in.Rs2])
}

// execSW 实现 sw：写 4 字节。
func execSW(c *Core, in *isa.Insn) error {
	return c.storeMem(c.X[in.Rs1]+uint64(in.Imm), 4, c.X[in.Rs2])
}

// execSD 实现 sd：写 8 字节。
func execSD(c *Core, in *isa.Insn) error {
	return c.storeMem(c.X[in.Rs1]+uint64(in.Imm), 8, c.X[in.Rs2])
}

// ── OP-IMM ──────────────────────────────────────────────────────────

// execADDI 实现 addi。
func execADDI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]+uint64(in.Imm))
	return nil
}

// execSLTI 实现 slti：有符号比较。
func execSLTI(c *Core, in *isa.Insn) error {
	if int64(c.X[in.Rs1]) < in.Imm {
		c.SetReg(in.Rd, 1)
	} else {
		c.SetReg(in.Rd, 0)
	}
	return nil
}

// execSLTIU 实现 sltiu：无符号比较（立即数先符号扩展到 64 位再按无符号比较）。
func execSLTIU(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] < uint64(in.Imm) {
		c.SetReg(in.Rd, 1)
	} else {
		c.SetReg(in.Rd, 0)
	}
	return nil
}

// execXORI 实现 xori。
func execXORI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]^uint64(in.Imm))
	return nil
}

// execORI 实现 ori。
func execORI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]|uint64(in.Imm))
	return nil
}

// execANDI 实现 andi。
func execANDI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]&uint64(in.Imm))
	return nil
}

// execSLLI 实现 slli：RV64 移位量 6 位（in.Imm 已由 FmtIShift 取 6 位）。
func execSLLI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]<<uint(in.Imm&0x3f))
	return nil
}

// execSRLI 实现 srli：逻辑右移。
func execSRLI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]>>uint(in.Imm&0x3f))
	return nil
}

// execSRAI 实现 srai：算术右移（按有符号解释）。
func execSRAI(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(int64(c.X[in.Rs1])>>uint(in.Imm&0x3f)))
	return nil
}

// ── OP ──────────────────────────────────────────────────────────────

// execADD 实现 add。
func execADD(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]+c.X[in.Rs2])
	return nil
}

// execSUB 实现 sub。
func execSUB(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]-c.X[in.Rs2])
	return nil
}

// execSLL 实现 sll：只使用 rs2 的低 6 位作为移位量。
func execSLL(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]<<uint(c.X[in.Rs2]&0x3f))
	return nil
}

// execSLT 实现 slt：有符号比较。
func execSLT(c *Core, in *isa.Insn) error {
	if int64(c.X[in.Rs1]) < int64(c.X[in.Rs2]) {
		c.SetReg(in.Rd, 1)
	} else {
		c.SetReg(in.Rd, 0)
	}
	return nil
}

// execSLTU 实现 sltu：无符号比较。
func execSLTU(c *Core, in *isa.Insn) error {
	if c.X[in.Rs1] < c.X[in.Rs2] {
		c.SetReg(in.Rd, 1)
	} else {
		c.SetReg(in.Rd, 0)
	}
	return nil
}

// execXOR 实现 xor。
func execXOR(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]^c.X[in.Rs2])
	return nil
}

// execSRL 实现 srl：逻辑右移。
func execSRL(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]>>uint(c.X[in.Rs2]&0x3f))
	return nil
}

// execSRA 实现 sra：算术右移。
func execSRA(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(int64(c.X[in.Rs1])>>uint(c.X[in.Rs2]&0x3f)))
	return nil
}

// execOR 实现 or。
func execOR(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]|c.X[in.Rs2])
	return nil
}

// execAND 实现 and。
func execAND(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, c.X[in.Rs1]&c.X[in.Rs2])
	return nil
}

// ── OP-IMM-32 / OP-32（RV64 字运算：只取低 32 位，结果符号扩展）─────

// execADDIW 实现 addiw。
func execADDIW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1]+uint64(in.Imm))))
	return nil
}

// execSLLIW 实现 slliw：移位量 5 位（bit25 必须为 0，由译码掩码保证）。
func execSLLIW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1])<<uint(in.Imm&0x1f)))
	return nil
}

// execSRLIW 实现 srliw：32 位逻辑右移。
func execSRLIW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1])>>uint(in.Imm&0x1f)))
	return nil
}

// execSRAIW 实现 sraiw：32 位算术右移。
func execSRAIW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(int64(int32(uint32(c.X[in.Rs1]))>>uint(in.Imm&0x1f))))
	return nil
}

// execADDW 实现 addw。
func execADDW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1]+c.X[in.Rs2])))
	return nil
}

// execSUBW 实现 subw。
func execSUBW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1]-c.X[in.Rs2])))
	return nil
}

// execSLLW 实现 sllw：5 位移位量，结果符号扩展。
func execSLLW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1])<<uint(c.X[in.Rs2]&0x1f)))
	return nil
}

// execSRLW 实现 srlw：32 位逻辑右移，结果符号扩展。
func execSRLW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, sext32(uint32(c.X[in.Rs1])>>uint(c.X[in.Rs2]&0x1f)))
	return nil
}

// execSRAW 实现 sraw：32 位算术右移，结果符号扩展。
func execSRAW(c *Core, in *isa.Insn) error {
	c.SetReg(in.Rd, uint64(int64(int32(uint32(c.X[in.Rs1]))>>uint(c.X[in.Rs2]&0x1f))))
	return nil
}
