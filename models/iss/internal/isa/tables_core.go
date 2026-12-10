// 本文件手写 RV64I 基础整数指令与 system 指令的编码条目。
//
// 之所以手写而非只依赖生成表：ISS 的 I1 骨架必须在 riscv-opcodes 生成文件
// 缺席时也能独立编译、自测；生成表（tables_gen.go）随后以同样格式合入，
// 二者按 (Match,Mask) 去重由「先入表者优先」保证语义一致。
//
// 顺序纪律：把更特化的条目放在更通用的条目之前。本表内部各 opcode 互不重叠，
// 因此顺序只影响可读性。
//
// @spec-ref RISC-V Unprivileged ISA 2.1（RV64I 编码）；R3S1 §1.2.2 表 1.3
// @agent-caution 条目 Name 必须与 cpu 包 Register 注册名逐字一致，
// cpu 包有硬门测试（TestAllInScopeHaveHandlers）校验。
package isa

// mkEnt 是条目构造的简写，减少表行噪声。
func mkEnt(name string, match, mask uint32, f Format, ext string) *Entry {
	return &Entry{Name: name, Match: match, Mask: mask, Fmt: f, Ext: ext, Len: 4}
}

// coreEntries 是 RV64I（含 OP-32 字运算）+ system 指令的手写条目。
var coreEntries = []*Entry{
	// ── U 型：高位立即数 ─────────────────────────────────────────────
	mkEnt("lui", 0x37, MaskOpcode, FmtU, ExtNameI),
	mkEnt("auipc", 0x17, MaskOpcode, FmtU, ExtNameI),

	// ── J / I 型跳转 ────────────────────────────────────────────────
	mkEnt("jal", 0x6f, MaskOpcode, FmtJ, ExtNameI),
	mkEnt("jalr", 0x67, MaskFunct3, FmtI, ExtNameI),

	// ── B 型条件分支 ────────────────────────────────────────────────
	mkEnt("beq", 0x0063, MaskFunct3, FmtB, ExtNameI),
	mkEnt("bne", 0x1063, MaskFunct3, FmtB, ExtNameI),
	mkEnt("blt", 0x4063, MaskFunct3, FmtB, ExtNameI),
	mkEnt("bge", 0x5063, MaskFunct3, FmtB, ExtNameI),
	mkEnt("bltu", 0x6063, MaskFunct3, FmtB, ExtNameI),
	mkEnt("bgeu", 0x7063, MaskFunct3, FmtB, ExtNameI),

	// ── load（I 型，funct3 区分宽度/符号）─────────────────────────────
	mkEnt("lb", 0x0003, MaskFunct3, FmtI, ExtNameI),
	mkEnt("lh", 0x1003, MaskFunct3, FmtI, ExtNameI),
	mkEnt("lw", 0x2003, MaskFunct3, FmtI, ExtNameI),
	mkEnt("ld", 0x3003, MaskFunct3, FmtI, ExtNameI),
	mkEnt("lbu", 0x4003, MaskFunct3, FmtI, ExtNameI),
	mkEnt("lhu", 0x5003, MaskFunct3, FmtI, ExtNameI),
	mkEnt("lwu", 0x6003, MaskFunct3, FmtI, ExtNameI),

	// ── store（S 型）────────────────────────────────────────────────
	mkEnt("sb", 0x0023, MaskFunct3, FmtS, ExtNameI),
	mkEnt("sh", 0x1023, MaskFunct3, FmtS, ExtNameI),
	mkEnt("sw", 0x2023, MaskFunct3, FmtS, ExtNameI),
	mkEnt("sd", 0x3023, MaskFunct3, FmtS, ExtNameI),

	// ── OP-IMM（立即数算术；移位单独用 funct6 掩码）────────────────────
	mkEnt("addi", 0x0013, MaskFunct3, FmtI, ExtNameI),
	mkEnt("slti", 0x2013, MaskFunct3, FmtI, ExtNameI),
	mkEnt("sltiu", 0x3013, MaskFunct3, FmtI, ExtNameI),
	mkEnt("xori", 0x4013, MaskFunct3, FmtI, ExtNameI),
	mkEnt("ori", 0x6013, MaskFunct3, FmtI, ExtNameI),
	mkEnt("andi", 0x7013, MaskFunct3, FmtI, ExtNameI),
	// RV64 的移位立即数使用 6 位 shamt（bits25:20），funct6 固定。
	mkEnt("slli", 0x1013, MaskFunct6, FmtIShift, ExtNameI),
	mkEnt("srli", 0x5013, MaskFunct6, FmtIShift, ExtNameI),
	mkEnt("srai", 0x40005013, MaskFunct6, FmtIShift, ExtNameI),

	// ── OP（寄存器-寄存器）──────────────────────────────────────────
	mkEnt("add", 0x0033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("sub", 0x40000033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("sll", 0x1033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("slt", 0x2033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("sltu", 0x3033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("xor", 0x4033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("srl", 0x5033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("sra", 0x40005033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("or", 0x6033, MaskFunct7, FmtR, ExtNameI),
	mkEnt("and", 0x7033, MaskFunct7, FmtR, ExtNameI),

	// ── OP-IMM-32 / OP-32（RV64 的 32 位字运算，结果符号扩展到 64 位）──
	mkEnt("addiw", 0x001b, MaskFunct3, FmtI, ExtNameI),
	mkEnt("slliw", 0x101b, MaskFunct7, FmtIShift, ExtNameI),
	mkEnt("srliw", 0x501b, MaskFunct7, FmtIShift, ExtNameI),
	mkEnt("sraiw", 0x4000501b, MaskFunct7, FmtIShift, ExtNameI),
	mkEnt("addw", 0x003b, MaskFunct7, FmtR, ExtNameI),
	mkEnt("subw", 0x4000003b, MaskFunct7, FmtR, ExtNameI),
	mkEnt("sllw", 0x103b, MaskFunct7, FmtR, ExtNameI),
	mkEnt("srlw", 0x503b, MaskFunct7, FmtR, ExtNameI),
	mkEnt("sraw", 0x4000503b, MaskFunct7, FmtR, ExtNameI),

	// ── MISC-MEM ───────────────────────────────────────────────────
	// fence 的低 4 位为 fm/pred/succ；fence.i 复用 opcode 0x0f 但 funct3=001。
	mkEnt("fence", 0x000f, MaskFunct3, FmtFence, ExtNameI),
	mkEnt("fence.i", 0x100f, MaskFunct3, FmtFence, ExtNameI),

	// ── SYSTEM ─────────────────────────────────────────────────────
	// 精确匹配的条目必须放在最前，避免被笼统的 system 掩码截获。
	mkEnt("ecall", 0x00000073, MaskAll, FmtNone, ExtNameI),
	mkEnt("ebreak", 0x00100073, MaskAll, FmtNone, ExtNameI),
	mkEnt("sret", 0x10200073, MaskAll, FmtNone, ExtNameS),
	mkEnt("mret", 0x30200073, MaskAll, FmtNone, ExtNameSystem),
	mkEnt("wfi", 0x10500073, MaskAll, FmtNone, ExtNameSystem),
	// sfence.vma 的 rs1/rs2 可任意，因此只固定 funct7 与 funct3。
	mkEnt("sfence.vma", 0x12000073, 0xfe007fff, FmtR, ExtNameS),
}
