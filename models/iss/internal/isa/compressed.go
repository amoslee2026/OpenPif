// 本文件实现 RV64C（含 RV64 专用的 C.ADDIW/C.LD/C.SD/C.SLLI 语义）的
// 16 位编码 → 等价 32 位编码展开。
//
// 展开策略（与 Spike 一致）：压缩指令不做独立执行器，而是翻译成完全等价的
// 32 位基础指令，再走同一张译码表与同一套执行器。这样：
//   - 执行器只处理规范 32 位操作，避免 2^n 个特化分支；
//   - trace 仍能通过 Insn.Len==2 与 Core 记录的原始半字区分压缩指令。
//
// 压缩 D 档：C.FLD/C.FSD/C.FLDSP/C.FSDSP 已实现（assumptions A-17b），
// 展开为 FLD/FSD；其中 C.FLDSP 的 rd 是 **fregidx**，f0 合法（I-155：与 RTL 同口径）。
//
// 保留/非法编码的处理（全部返回 ok=false → 上层投递非法指令异常）：
//   - RV64 下 Q0 funct3=100 与 Q2 funct3=100（funct3=100 且 bit12=1 的部分组合）
//     为保留编码；
//   - 保留值：C.ADDI4SPN 的 nzuimm==0、C.ADDI16SP 的 nzimm==0、C.LUI 的 rd==0
//     或 imm==0、C.LWSP/C.LDSP 的 rd==0、C.JR 的 rs1==0。
//   - **C.FLDSP 的 rd==0 不是保留**（对照 C.LWSP/C.LDSP：那两条的 rd 是 regidx，
//     SAIL 写的是 `when rd != zreg`；C_FLDSP 的参数类型是 fregidx，无该约束）。
//
// @spec-ref RISC-V Unprivileged ISA 20191213 §16（C 扩展）；R3S1 §1.2.2 表 1.3
// @agent-caution 展开结果的 rd/rs1/rs2 编码位置必须严格符合 32 位格式，
// 否则执行器会读到错误的寄存器号（单元测试 compressed_test.go 全覆盖校验）。
package isa

// ── 32 位编码拼装辅助（只被本文件的展开逻辑使用）─────────────────────

// encI 拼装 I 型指令：opcode | rd | funct3 | rs1 | imm[11:0]。
func encI(op uint32, rd, funct3, rs1 uint32, imm int64) uint32 {
	return op | rd<<7 | funct3<<12 | rs1<<15 | uint32(imm&0xfff)<<20
}

// encS 拼装 S 型指令：imm[11:5] 落在 bits31:25，imm[4:0] 落在 bits11:7。
func encS(op uint32, funct3, rs1, rs2 uint32, imm int64) uint32 {
	u := uint32(imm & 0xfff)
	return op | (u&0x1f)<<7 | funct3<<12 | rs1<<15 | rs2<<20 | (u>>5)<<25
}

// encB 拼装 B 型指令：offset 为字节偏移（偶数，范围 ±4KiB）。
// 位域：imm[12]→31，imm[10:5]→30:25，imm[4:1]→11:8，imm[11]→7。
func encB(op uint32, funct3, rs1, rs2 uint32, imm int64) uint32 {
	u := uint32(imm)
	return op | (((u >> 1) & 0xf) << 8) | (((u >> 5) & 0x3f) << 25) |
		(((u >> 11) & 1) << 7) | (((u >> 12) & 1) << 31) | funct3<<12 | rs1<<15 | rs2<<20
}

// encU 拼装 U 型指令（imm 已包含低 12 位 0）。
func encU(op uint32, rd uint32, imm int64) uint32 {
	return op | rd<<7 | (uint32(imm) & 0xfffff000)
}

// encJ 拼装 J 型指令：offset 为字节偏移（偶数，范围 ±1MiB）。
func encJ(op uint32, rd uint32, imm int64) uint32 {
	u := uint32(imm)
	return op | rd<<7 |
		(u&0x100000)<<11 | // imm[20] → bit31
		(u&0x7fe)<<20 | // imm[10:1] → bits30:21
		(u&0x800)<<9 | // imm[11] → bit20
		(u & 0xff000) // imm[19:12] → bits19:12
}

// encR 拼装 R 型指令。
func encR(op, funct7, funct3, rd, rs1, rs2 uint32) uint32 {
	return op | rd<<7 | funct3<<12 | rs1<<15 | rs2<<20 | funct7<<25
}

// encShift 拼装 RV64 移位立即数指令（funct6 位于 bits31:26）。
func encShift(op, funct6, funct3, rd, rs1, shamt uint32) uint32 {
	return op | rd<<7 | funct3<<12 | rs1<<15 | (shamt&0x3f)<<20 | funct6<<26
}

// rdPrime 解码压缩指令的 rd'（x8..x15），取自 bits4:2。
func rdPrime(h uint16) uint32 { return 8 + uint32((h>>2)&0x7) }

// rs1Prime 解码压缩指令的 rs1'（x8..x15），取自 bits9:7。
func rs1Prime(h uint16) uint32 { return 8 + uint32((h>>7)&0x7) }

// ExpandCompressed 把 16 位压缩指令展开为等价 32 位编码。
//
// 返回值：
//   - raw32：等价 32 位规范编码（ok 为 true 时有效）
//   - name ：原压缩指令名（"c.addi" 形式），仅用于 trace/调试
//   - len2 ：恒为 true（保留字段，与契约签名一致）
//   - ok   ：false 表示非法/不支持的压缩编码
func ExpandCompressed(h uint16) (raw32 uint32, name string, len2 bool, ok bool) {
	switch h & 0x3 {
	case 0:
		return expandQ0(h)
	case 1:
		return expandQ1(h)
	case 2:
		return expandQ2(h)
	default:
		// quadrant 3 不是压缩指令（低 2 位 0b11 表示 32 位指令）。
		return 0, "", true, false
	}
}

// expandQ0 处理 quadrant 0（低 2 位 = 00）：
// C.ADDI4SPN / C.LW / C.LD / C.SW / C.SD / C.FLD / C.FSD（D 扩展，A-17b）。
func expandQ0(h uint16) (uint32, string, bool, bool) {
	invalid := func() (uint32, string, bool, bool) { return 0, "", true, false }
	switch (h >> 13) & 0x7 {
	case 0: // C.ADDI4SPN: addi rd', x2, nzuimm[9:2]
		// uimm = {h[10:7]→[9:6], h[12:11]→[5:4], h[6]→[2], h[5]→[3]}
		imm := uint32((h>>7)&0xf)<<6 | uint32((h>>11)&0x3)<<4 |
			uint32((h>>6)&1)<<2 | uint32((h>>5)&1)<<3
		if imm == 0 {
			return invalid() // 全 0 为保留编码
		}
		return encI(OpOPImm, rdPrime(h), 0, 2, int64(imm)), "c.addi4spn", true, true
	case 1: // C.FLD: fld rd', uimm(rs1')
		// uimm[5:3]=h[12:10]、uimm[7:6]=h[6:5]（与 C.LD/C.SD 同形）
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>5)&0x3)<<6
		return encI(OpLoadFP, rdPrime(h), 3, rs1Prime(h), int64(imm)), "c.fld", true, true
	case 2: // C.LW: lw rd', uimm(rs1')
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>6)&1)<<2 | uint32((h>>5)&1)<<6
		return encI(OpLoad, rdPrime(h), 2, rs1Prime(h), int64(imm)), "c.lw", true, true
	case 3: // C.LD (RV64): ld rd', uimm(rs1')
		// uimm[5:3]=h[12:10]、uimm[7:6]=h[6:5]（与 C.LW 的位域不同）
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>5)&0x3)<<6
		return encI(OpLoad, rdPrime(h), 3, rs1Prime(h), int64(imm)), "c.ld", true, true
	case 4: // 保留（RV128/C.Zcb 未纳入本 ISS 范围）
		return invalid()
	case 5: // C.FSD: fsd rs2', uimm(rs1')（数据寄存器在 rd' 槽位）
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>5)&0x3)<<6
		return encS(OpStoreFP, 3, rs1Prime(h), rdPrime(h), int64(imm)), "c.fsd", true, true
	case 6: // C.SW: sw rs2', uimm(rs1')
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>6)&1)<<2 | uint32((h>>5)&1)<<6
		return encS(OpStore, 2, rs1Prime(h), rdPrime(h), int64(imm)), "c.sw", true, true
	default: // case 7: C.SD (RV64)，uimm 排布同 C.LD
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>5)&0x3)<<6
		return encS(OpStore, 3, rs1Prime(h), rdPrime(h), int64(imm)), "c.sd", true, true
	}
}

// expandQ1 处理 quadrant 1（低 2 位 = 01）：
// C.NOP/C.ADDI/C.ADDIW/C.LI/C.LUI/C.ADDI16SP/C.SRLI/C.SRAI/C.ANDI/
// C.SUB/C.XOR/C.OR/C.AND/C.SUBW/C.ADDW/C.J/C.BEQZ/C.BNEZ。
func expandQ1(h uint16) (uint32, string, bool, bool) {
	invalid := func() (uint32, string, bool, bool) { return 0, "", true, false }
	rd := uint32((h >> 7) & 0x1f)
	// 6 位有符号立即数（C.ADDI/C.LI/C.ANDI/C.LUI 共用）
	imm6 := SignExtend(uint32((h>>12)&1)<<5|uint32((h>>2)&0x1f), 6)
	switch (h >> 13) & 0x7 {
	case 0: // C.ADDI: addi rd, rd, imm6；rd==0 且 imm==0 即 C.NOP
		if rd == 0 && imm6 == 0 {
			return encI(OpOPImm, 0, 0, 0, 0), "c.nop", true, true
		}
		return encI(OpOPImm, rd, 0, rd, imm6), "c.addi", true, true
	case 1: // C.ADDIW: addiw rd, rd, imm6；rd==0 为保留
		if rd == 0 {
			return invalid()
		}
		return encI(OpOPImm32, rd, 0, rd, imm6), "c.addiw", true, true
	case 2: // C.LI: addi rd, x0, imm6
		return encI(OpOPImm, rd, 0, 0, imm6), "c.li", true, true
	case 3: // C.ADDI16SP（rd==2）/ C.LUI（其它 rd）
		if rd == 2 {
			// nzimm = {h[12]→[9], h[4:3]→[8:7], h[5]→[6], h[2]→[5], h[6]→[4]}
			v := uint32((h>>12)&1)<<9 | uint32((h>>3)&0x3)<<7 |
				uint32((h>>5)&1)<<6 | uint32((h>>2)&1)<<5 | uint32((h>>6)&1)<<4
			nz := SignExtend(v, 10)
			if nz == 0 {
				return invalid() // 保留
			}
			return encI(OpOPImm, 2, 0, 2, nz), "c.addi16sp", true, true
		}
		if imm6 == 0 {
			return invalid() // C.LUI 的 imm==0 为保留编码
		}
		return encU(OpLUI, rd, imm6<<12), "c.lui", true, true
	case 4: // misc-alu：C.SRLI/C.SRAI/C.ANDI/C.SUB|XOR|OR|AND(-W)
		rp := rs1Prime(h)
		shamt := uint32((h>>12)&1)<<5 | uint32((h>>2)&0x1f)
		switch (h >> 10) & 0x3 {
		case 0: // C.SRLI（shamt==0 为 HINT，按 srli 展开不改变架构状态）
			return encShift(OpOPImm, 0x00, 5, rp, rp, shamt), "c.srli", true, true
		case 1: // C.SRAI
			return encShift(OpOPImm, 0x10, 5, rp, rp, shamt), "c.srai", true, true
		case 2: // C.ANDI
			return encI(OpOPImm, rp, 7, rp, imm6), "c.andi", true, true
		default: // funct2==11：bit12 与 bits6:5 共同选择 ALU 操作
			// rd' 取自 bits9:7，rs2' 取自 bits4:2（与 load/store 的位域分配相反）
			d := rs1Prime(h)
			s2 := rdPrime(h)
			switch (h >> 5) & 0x3 {
			case 0: // 00: C.SUB / C.SUBW
				if (h>>12)&1 == 1 {
					return encR(OpOP32, 0x20, 0, d, d, s2), "c.subw", true, true
				}
				return encR(OpOP, 0x20, 0, d, d, s2), "c.sub", true, true
			case 1: // 01: C.XOR / C.ADDW
				if (h>>12)&1 == 1 {
					return encR(OpOP32, 0x00, 0, d, d, s2), "c.addw", true, true
				}
				return encR(OpOP, 0x00, 4, d, d, s2), "c.xor", true, true
			case 2: // 10: C.OR（RV64 下 bit12==1 为保留）
				if (h>>12)&1 == 1 {
					return invalid()
				}
				return encR(OpOP, 0x00, 6, d, d, s2), "c.or", true, true
			default: // 11: C.AND（RV64 下 bit12==1 为保留）
				if (h>>12)&1 == 1 {
					return invalid()
				}
				return encR(OpOP, 0x00, 7, d, d, s2), "c.and", true, true
			}
		}
	case 5: // C.J: jal x0, offset
		// off = {h[12]→[11], h[8]→[10], h[10:9]→[9:8], h[6]→[7], h[7]→[6],
		//        h[2]→[5], h[11]→[4], h[5:3]→[3:1]}
		v := uint32((h>>12)&1)<<11 | uint32((h>>8)&1)<<10 | uint32((h>>9)&0x3)<<8 |
			uint32((h>>7)&1)<<6 | uint32((h>>6)&1)<<7 | uint32((h>>2)&1)<<5 |
			uint32((h>>11)&1)<<4 | uint32((h>>3)&0x7)<<1
		return encJ(OpJAL, 0, SignExtend(v, 12)), "c.j", true, true
	case 6: // C.BEQZ: beq rs1', x0, offset
		// off = {h[12]→[8], h[6:5]→[7:6], h[2]→[5], h[11:10]→[4:3], h[4:3]→[2:1]}
		v := uint32((h>>12)&1)<<8 | uint32((h>>5)&0x3)<<6 | uint32((h>>2)&1)<<5 |
			uint32((h>>10)&0x3)<<3 | uint32((h>>3)&0x3)<<1
		return encB(OpBranch, 0, rs1Prime(h), 0, SignExtend(v, 9)), "c.beqz", true, true
	default: // case 7: C.BNEZ
		v := uint32((h>>12)&1)<<8 | uint32((h>>5)&0x3)<<6 | uint32((h>>2)&1)<<5 |
			uint32((h>>10)&0x3)<<3 | uint32((h>>3)&0x3)<<1
		return encB(OpBranch, 1, rs1Prime(h), 0, SignExtend(v, 9)), "c.bnez", true, true
	}
}

// expandQ2 处理 quadrant 2（低 2 位 = 10）：
// C.SLLI/C.LWSP/C.LDSP/C.JR/C.MV/C.EBREAK/C.JALR/C.ADD/C.SWSP/C.SDSP。
func expandQ2(h uint16) (uint32, string, bool, bool) {
	invalid := func() (uint32, string, bool, bool) { return 0, "", true, false }
	rd := uint32((h >> 7) & 0x1f)
	switch (h >> 13) & 0x7 {
	case 0: // C.SLLI: slli rd, rd, shamt（rd==0 为 HINT，展开不改变状态）
		shamt := uint32((h>>12)&1)<<5 | uint32((h>>2)&0x1f)
		return encShift(OpOPImm, 0x00, 1, rd, rd, shamt), "c.slli", true, true
	case 1: // C.FLDSP: fld rd, uimm(x2)；**f0 是合法目的**（I-155/I-154）
		// rd 是 fregidx：SAIL `C_FLDSP : (bits(6), fregidx)` 无 `rd != zreg`
		// （对照 `C_LWSP`/`C_LDSP` 的 `when rd != zreg`），R3S1 §17.5.13 亦无保留
		// 说明；binutils 会生成 `c.fldsp f0,imm(sp)`（官方 sleep ELF 有 72 处）。
		// 旧写法把 rd==0 判保留 ⇒ 与 RTL（I-154 起合法）分叉、ISS lockstep 假红。
		// uimm = {h[6:5]→[4:3], h[4:2]→[8:6], h[12]→[5]}（与 C.LDSP 同形）
		imm := uint32((h>>5)&0x3)<<3 | uint32((h>>2)&0x7)<<6 | uint32((h>>12)&1)<<5
		return encI(OpLoadFP, rd, 3, 2, int64(imm)), "c.fldsp", true, true
	case 2: // C.LWSP: lw rd, uimm(x2)；rd==0 为保留
		if rd == 0 {
			return invalid()
		}
		// uimm = {h[6:4]→[4:2], h[3:2]→[7:6], h[12]→[5]}
		imm := uint32((h>>4)&0x7)<<2 | uint32((h>>2)&0x3)<<6 | uint32((h>>12)&1)<<5
		return encI(OpLoad, rd, 2, 2, int64(imm)), "c.lwsp", true, true
	case 3: // C.LDSP (RV64): ld rd, uimm(x2)；rd==0 为保留
		if rd == 0 {
			return invalid()
		}
		// uimm = {h[6:5]→[4:3], h[4:2]→[8:6], h[12]→[5]}
		imm := uint32((h>>5)&0x3)<<3 | uint32((h>>2)&0x7)<<6 | uint32((h>>12)&1)<<5
		return encI(OpLoad, rd, 3, 2, int64(imm)), "c.ldsp", true, true
	case 4: // C.JR / C.MV / C.EBREAK / C.JALR / C.ADD
		rs1 := uint32((h >> 7) & 0x1f)
		rs2 := uint32((h >> 2) & 0x1f)
		if (h>>12)&1 == 0 {
			if rs2 == 0 {
				if rs1 == 0 {
					return invalid() // 保留编码
				}
				return encI(OpJALR, 0, 0, rs1, 0), "c.jr", true, true
			}
			// C.MV: add rd, x0, rs2（rd==0 为 HINT）
			return encR(OpOP, 0x00, 0, rd, 0, rs2), "c.mv", true, true
		}
		if rs1 == 0 && rs2 == 0 {
			return 0x00100073, "c.ebreak", true, true // 与 ebreak 完全等价
		}
		if rs2 == 0 {
			// C.JALR: jalr x1, 0(rs1)，rd 固定为 x1（返回地址）
			return encI(OpJALR, 1, 0, rs1, 0), "c.jalr", true, true
		}
		// C.ADD: add rd, rd, rs2（rd==0 为 HINT）
		return encR(OpOP, 0x00, 0, rd, rd, rs2), "c.add", true, true
	case 5: // C.FSDSP: fsd rs2, uimm(x2)
		rs2 := uint32((h >> 2) & 0x1f)
		// uimm = {h[12:10]→[5:3], h[9:7]→[8:6]}（与 C.SDSP 同形）
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>7)&0x7)<<6
		return encS(OpStoreFP, 3, 2, rs2, int64(imm)), "c.fsdsp", true, true
	case 6: // C.SWSP: sw rs2, uimm(x2)
		rs2 := uint32((h >> 2) & 0x1f)
		// uimm = {h[12:9]→[5:2], h[8:7]→[7:6]}
		imm := uint32((h>>9)&0xf)<<2 | uint32((h>>7)&0x3)<<6
		return encS(OpStore, 2, 2, rs2, int64(imm)), "c.swsp", true, true
	default: // case 7: C.SDSP (RV64)
		rs2 := uint32((h >> 2) & 0x1f)
		// uimm = {h[12:10]→[5:3], h[9:7]→[8:6]}
		imm := uint32((h>>10)&0x7)<<3 | uint32((h>>7)&0x7)<<6
		return encS(OpStore, 3, 2, rs2, int64(imm)), "c.sdsp", true, true
	}
}
