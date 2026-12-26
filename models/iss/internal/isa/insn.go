// Package isa 定义 OPENPIF ISS 的指令表示、编码表与译码入口。
//
// 设计要点：
//   - Insn 只保存「规范 32 位编码」上的字段。压缩指令在执行前由
//     ExpandCompressed 展开为等价 32 位指令，因此执行器完全不感知 C 扩展，
//     只需要在 trace 中记录 Insn.Len=2 与原始 16 位编码。
//   - Entry 用 (Match, Mask) 位模式描述，表由两部分合并而成：
//     tables_core.go 手写的 RV64I + system 条目，以及 tables_gen.go
//     （riscv-opcodes 生成）的全量条目。两者通过 AddEntries 在 init 阶段合表。
//
// @spec-ref R3S1 §1.2（ISA 组成）；RISC-V Unprivileged ISA 2.1 编码约定
// @agent-caution Insn/Format 的字段名与顺序被所有执行器引用，不得改名。
package isa

// Format 描述指令的操作数布局，决定 Entry.Fill 如何从编码中提取立即数。
type Format uint8

const (
	// FmtNone 无操作数（ecall/ebreak/mret/sret/wfi）。
	FmtNone Format = iota
	// FmtR 寄存器-寄存器：rd, rs1, rs2。
	FmtR
	// FmtI 立即数：rd, rs1, imm[11:0]（符号扩展）。
	FmtI
	// FmtIShift 移位立即数：rd, rs1, shamt（RV64 为 6 位，无符号）。
	FmtIShift
	// FmtS store：rs1, rs2, simm[11:0]。
	FmtS
	// FmtB 条件分支：rs1, rs2, simm[12:1]（已 <<1 并符号扩展）。
	FmtB
	// FmtU 高位立即数：rd, imm[31:12]（已 <<12 并符号扩展）。
	FmtU
	// FmtJ 无条件跳转：rd, jimm[20:1]（已 <<1 并符号扩展）。
	FmtJ
	// FmtR4 四操作数（FMA）：rd, rs1, rs2, rs3, rm。
	FmtR4
	// FmtFence fence/fence.i：rd, rs1, imm 保存 bits31:20 的原始字段。
	FmtFence
	// FmtCSR CSR 指令：rd, rs1, csr 地址（存于 Imm）。
	FmtCSR
	// FmtAmo 原子指令：rd, rs1, rs2, aq/rl 位保留在 Raw 中。
	FmtAmo
	// FmtV 向量寄存器-寄存器：vd/rd, vs2, vs1, vm。
	FmtV
	// FmtVImm 向量立即数：vd, rs1, zimm5/6（存于 Imm）。
	FmtVImm
	// FmtVSet vsetvli/vsetivli：vd, rs1, zimm11（存于 Imm）。
	FmtVSet
	// FmtVLoad 向量 load：vd, rs1, nf/mop/mew/lumop, vm。
	FmtVLoad
	// FmtVStore 向量 store：vs3, rs1, rs2, nf/mop/sumop, vm。
	FmtVStore
	// FmtVAMO 向量原子：vd, rs1, rs2, wd, vm。
	FmtVAMO
	// FmtCustom 自定义/厂商扩展，字段由具体执行器自行解释。
	FmtCustom
)

// String 返回 Format 的可读名，便于错误信息与 trace 调试。
func (f Format) String() string {
	switch f {
	case FmtNone:
		return "none"
	case FmtR:
		return "R"
	case FmtI:
		return "I"
	case FmtIShift:
		return "IShift"
	case FmtS:
		return "S"
	case FmtB:
		return "B"
	case FmtU:
		return "U"
	case FmtJ:
		return "J"
	case FmtR4:
		return "R4"
	case FmtFence:
		return "Fence"
	case FmtCSR:
		return "CSR"
	case FmtAmo:
		return "Amo"
	case FmtV:
		return "V"
	case FmtVImm:
		return "VImm"
	case FmtVSet:
		return "VSet"
	case FmtVLoad:
		return "VLoad"
	case FmtVStore:
		return "VStore"
	case FmtVAMO:
		return "VAMO"
	case FmtCustom:
		return "Custom"
	}
	return "unknown"
}

// Insn 是译码后的指令视图。
//
// Raw 永远是「32 位规范编码」：32 位指令为自身，压缩指令为展开后的等价指令。
// 需要原始 16 位编码时请使用 Len==2 并由取指端（Core.Step）另行记录。
type Insn struct {
	Raw uint32 // 32 位规范编码（压缩指令已展开）
	Len uint8  // 原始长度 2 或 4
	Rd  uint8  // bits 11:7
	Rs1 uint8  // bits 19:15
	Rs2 uint8  // bits 24:20
	Rs3 uint8  // bits 31:27
	Imm int64  // 按 Format 解码后的立即数（FmtS/B/J/U 已符号扩展；FmtIShift 为无符号 shamt）
	Rm  uint8  // 浮点舍入模式 bits 14:12
	Vm  bool   // 向量：bit25==0 表示使用掩码 → Vm=true 表示**未掩码**（RVV 1.0 §5.3；原实现反了，2026-11-13 修正）
	Nf  uint8  // 向量 load/store 字段数 bits 31:29
	Mop uint8  // 向量 load/store mop bits 27:26
	Eew uint8  // 向量 mew 位（bits 28）
	Lop uint8  // 向量 load/store 低 5 位（lumop/sumop，bits 24:20）
}

// SignExtend 把 v 的低 bits 位视为二进制补码并符号扩展为 int64。
// 用于所有立即数解码；bits==0 时返回 0。
func SignExtend(v uint32, bits uint) int64 {
	if bits == 0 {
		return 0
	}
	shift := 64 - bits
	// 先转 uint64 再移位：直接对 uint32 左移 >=32 位在 Go 中结果为 0。
	return int64(uint64(v)<<shift) >> shift
}

// immI 解码 I 型立即数 imm[11:0]。
func immI(raw uint32) int64 { return SignExtend((raw>>20)&0xfff, 12) }

// immS 解码 S 型立即数 imm[11:0] = {bits31:25, bits11:7}。
func immS(raw uint32) int64 {
	v := ((raw>>25)&0x7f)<<5 | ((raw >> 7) & 0x1f)
	return SignExtend(v, 12)
}

// immB 解码 B 型立即数 imm[12:1]（返回值为已 <<1 的字节偏移）。
func immB(raw uint32) int64 {
	v := ((raw>>31)&1)<<12 |
		((raw>>7)&1)<<11 |
		((raw>>25)&0x3f)<<5 |
		((raw>>8)&0xf)<<1
	return SignExtend(v, 13)
}

// immU 解码 U 型立即数：imm[31:12] << 12，并按 32 位符号扩展到 64 位。
func immU(raw uint32) int64 { return int64(int32(raw & 0xfffff000)) }

// immJ 解码 J 型立即数 imm[20:1]（返回值为已 <<1 的字节偏移）。
func immJ(raw uint32) int64 {
	v := ((raw>>31)&1)<<20 |
		((raw>>12)&0xff)<<12 |
		((raw>>20)&1)<<11 |
		((raw>>21)&0x3ff)<<1
	return SignExtend(v, 21)
}

// immShift 解码 RV64 的 6 位移位量 shamt（无符号，不符号扩展）。
func immShift(raw uint32) int64 { return int64((raw >> 20) & 0x3f) }

// Fill 按 Entry.Fmt 填充操作数字段，返回完整 Insn。
//
// 只填充该格式确实定义过的字段：例如 FmtI 的 bits24:20 是立即数高位，
// 若同时写进 Rs2 会让执行器误读到垃圾寄存器号。字段为零值即表示「本格式无此操作数」。
func (e *Entry) Fill(raw uint32) Insn {
	in := Insn{Raw: raw, Len: e.Len}
	if e.Len == 2 {
		in.Len = 2
	}

	// 各格式共用的 5 位寄存器字段位置（rd/Rs1/Rs2 均为编码中的固定槽位）。
	rd := uint8((raw >> 7) & 0x1f)
	rs1 := uint8((raw >> 15) & 0x1f)
	rs2 := uint8((raw >> 20) & 0x1f)

	switch e.Fmt {
	case FmtNone, FmtCustom:
		// 无操作数：保持零值。
	case FmtR, FmtAmo:
		in.Rd, in.Rs1, in.Rs2 = rd, rs1, rs2
	case FmtI:
		in.Rd, in.Rs1 = rd, rs1
		in.Imm = immI(raw)
	case FmtIShift:
		in.Rd, in.Rs1 = rd, rs1
		in.Imm = immShift(raw)
	case FmtS:
		in.Rs1, in.Rs2 = rs1, rs2
		in.Imm = immS(raw)
	case FmtB:
		in.Rs1, in.Rs2 = rs1, rs2
		in.Imm = immB(raw)
	case FmtU:
		in.Rd = rd
		in.Imm = immU(raw)
	case FmtJ:
		in.Rd = rd
		in.Imm = immJ(raw)
	case FmtR4:
		in.Rd, in.Rs1, in.Rs2 = rd, rs1, rs2
		in.Rs3 = uint8((raw >> 27) & 0x1f)
		in.Rm = uint8((raw >> 12) & 0x7)
	case FmtFence:
		// fence/fence.i 的 rd/rs1 字段保留但需原样暴露；succ/pred/fm 落在 bits31:20。
		in.Rd, in.Rs1 = rd, rs1
		in.Imm = int64(raw >> 20)
	case FmtCSR:
		in.Rd, in.Rs1 = rd, rs1
		in.Imm = int64((raw >> 20) & 0xfff) // CSR 地址
	case FmtV, FmtVAMO:
		in.Rd, in.Rs1, in.Rs2 = rd, rs1, rs2
		in.Vm = (raw>>25)&1 != 0
		in.Nf = uint8((raw >> 29) & 0x7)
		in.Mop = uint8((raw >> 26) & 0x3)
		in.Eew = uint8((raw >> 28) & 0x1)
		in.Lop = uint8((raw >> 20) & 0x1f)
	case FmtVImm:
		// 向量立即数：vd, vs2(=bits24:20), rs1, zimm5；vm 同 FmtV。
		in.Rd, in.Rs1, in.Rs2 = rd, rs1, rs2
		in.Imm = int64((raw >> 15) & 0x1f) // zimm5
		in.Vm = (raw>>25)&1 != 0
	case FmtVSet:
		in.Rd, in.Rs1 = rd, rs1
		in.Imm = int64((raw >> 20) & 0x7ff) // zimm11（vsetivli 的低 5 位有效）
	case FmtVLoad:
		// 向量 load：vd 落在 rd 槽位；vf/nf/mop/mew/lumop 全部暴露。
		in.Rd, in.Rs1 = rd, rs1
		in.Vm = (raw>>25)&1 != 0
		in.Nf = uint8((raw >> 29) & 0x7)
		in.Mop = uint8((raw >> 26) & 0x3)
		in.Eew = uint8((raw >> 28) & 0x1)
		in.Lop = uint8((raw >> 20) & 0x1f)
	case FmtVStore:
		// 向量 store：被存寄存器 vs3 落在 rd 槽位（命名为 Rd 以便统一取用）。
		in.Rd, in.Rs1, in.Rs2 = rd, rs1, rs2
		in.Vm = (raw>>25)&1 != 0
		in.Nf = uint8((raw >> 29) & 0x7)
		in.Mop = uint8((raw >> 26) & 0x3)
		in.Eew = uint8((raw >> 28) & 0x1)
		in.Lop = uint8((raw >> 20) & 0x1f)
	}
	return in
}
