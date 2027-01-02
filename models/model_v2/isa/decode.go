package isa

import "fmt"

// Decode decodes the instruction at pc from a 32-bit little-endian word.
// If the low two bits are not 0b11 the instruction is a 16-bit compressed
// instruction and is expanded to its RV64 equivalent (Inst.Raw then holds the
// expanded encoding, Inst.Len == 2, Inst.IsCompressed == true).
func Decode(pc uint64, word uint32) (Inst, error) {
	if word&0x3 != 0x3 {
		exp, ok := expandRVC(uint16(word))
		if !ok {
			return Inst{PC: pc, Len: 2, Class: ClassIllegal, Raw: word},
				fmt.Errorf("illegal compressed instruction %#04x at %#x", uint16(word), pc)
		}
		in, err := decode32(pc, exp)
		if err != nil {
			return in, err
		}
		in.Len = 2
		in.IsCompressed = true
		return in, nil
	}
	if word&0x1f == 0x1f {
		return Inst{PC: pc, Len: 4, Class: ClassIllegal, Raw: word},
			fmt.Errorf("unsupported >32-bit encoding %#08x at %#x", word, pc)
	}
	return decode32(pc, word)
}

func signExtend(v uint64, bits uint) int64 {
	shift := 64 - bits
	return int64(v<<shift) >> shift
}

func immI(w uint32) int64 { return signExtend(uint64(w)>>20&0xfff, 12) }
func immS(w uint32) int64 {
	return signExtend(uint64(w>>25)<<5|uint64(w>>7&0x1f), 12)
}
func immB(w uint32) int64 {
	v := uint64(w>>31&1)<<12 | uint64(w>>7&1)<<11 | uint64(w>>25&0x3f)<<5 |
		uint64(w>>8&0xf)<<1
	return signExtend(v, 13)
}
func immU(w uint32) int64 { return int64(int32(w & 0xfffff000)) }
func immJ(w uint32) int64 {
	v := uint64(w>>31&1)<<20 | uint64(w>>12&0xff)<<12 | uint64(w>>20&1)<<11 |
		uint64(w>>21&0x3ff)<<1
	return signExtend(v, 21)
}

func decode32(pc uint64, w uint32) (Inst, error) {
	in := Inst{Raw: w, PC: pc, Len: 4}
	op := w & 0x7f
	rd := uint8(w >> 7 & 0x1f)
	f3 := w >> 12 & 7
	rs1 := uint8(w >> 15 & 0x1f)
	rs2 := uint8(w >> 20 & 0x1f)
	f7 := w >> 25 & 0x7f
	in.Rd, in.Rs1, in.Rs2 = rd, rs1, rs2

	illegal := func() (Inst, error) {
		in.Class = ClassIllegal
		return in, fmt.Errorf("illegal instruction %#08x at %#x", w, pc)
	}

	switch op {
	case 0x37: // LUI
		in.Class, in.Imm = ClassLui, immU(w)
	case 0x17: // AUIPC
		in.Class, in.Imm = ClassAuipc, immU(w)
	case 0x6f: // JAL
		in.Class, in.Imm = ClassJal, immJ(w)
	case 0x67: // JALR
		if f3 != 0 {
			return illegal()
		}
		in.Class, in.Imm = ClassJalr, immI(w)
	case 0x63: // BRANCH
		switch f3 {
		case BrEq, BrNe, BrLt, BrGe, BrLtu, BrGeu:
			in.Class, in.Imm = ClassBranch, immB(w)
		default:
			return illegal()
		}
	case 0x03: // LOAD
		switch f3 {
		case 0:
			in.MemSize, in.Signed = 1, true
		case 1:
			in.MemSize, in.Signed = 2, true
		case 2:
			in.MemSize, in.Signed = 4, true
		case 3:
			in.MemSize, in.Signed = 8, true
		case 4:
			in.MemSize, in.Signed = 1, false
		case 5:
			in.MemSize, in.Signed = 2, false
		case 6:
			in.MemSize, in.Signed = 4, false
		default:
			return illegal()
		}
		in.Class, in.Imm = ClassLoad, immI(w)
	case 0x23: // STORE
		switch f3 {
		case 0:
			in.MemSize = 1
		case 1:
			in.MemSize = 2
		case 2:
			in.MemSize = 4
		case 3:
			in.MemSize = 8
		default:
			return illegal()
		}
		in.Class, in.Imm = ClassStore, immS(w)
	case 0x13: // OP-IMM (base I-type + Zbb/Zbs shifts and unary ops)
		// The low 12 bits are an immediate for the base forms, so the opcode is
		// split by funct3 and, for shifts, by funct6 (bits 31:26).
		in.Class = ClassOpImm
		shamt := int64(w >> 20 & 0x3f)
		f6 := w >> 26 & 0x3f
		switch f3 {
		case 0, 2, 3, 4, 6, 7: // addi slti sltiu xori ori andi
			in.Imm = immI(w)
		case 1:
			switch f6 {
			case 0x00: // slli
				in.Imm = shamt
			case 0x18: // clz/ctz/cpop/sext.b/sext.h (rs2 field selects)
				v := int64(w >> 20 & 0x1f)
				switch v {
				case 0, 1, 2, 4, 5:
					in.Imm = v
				default:
					return illegal()
				}
			case 0x0a, 0x12, 0x1a: // bseti / bclri / binvi
				in.Imm = shamt
			default:
				return illegal()
			}
		case 5:
			switch f6 {
			case 0x00, 0x10, 0x18: // srli / srai / rori
				in.Imm = shamt
			case 0x0a: // orc.b
				if w>>20&0xfff != 0x287 {
					return illegal()
				}
				in.Imm = 0x287
			case 0x12: // bexti
				in.Imm = shamt
			case 0x1a: // rev8
				if w>>20&0xfff != 0x6b8 {
					return illegal()
				}
				in.Imm = 0x6b8
			default:
				return illegal()
			}
		default:
			return illegal()
		}
	case 0x33: // OP / M / Zba / Zbb / Zbs / Zbc / Zicond
		switch f7 {
		case 0x00: // add sll slt sltu xor srl or and
			in.Class = ClassOp
		case 0x20: // sub sra andn orn xnor
			switch f3 {
			case 0, 4, 5, 6, 7:
				in.Class = ClassOp
			default:
				return illegal()
			}
		case 0x01: // M
			if f3 <= 3 {
				in.Class = ClassMul
			} else {
				in.Class = ClassDiv
			}
		case 0x10: // sh1add sh2add sh3add
			if f3 != 2 && f3 != 4 && f3 != 6 {
				return illegal()
			}
			in.Class = ClassOp
		case 0x05: // min/minu/max/maxu, clmul/clmulr/clmulh
			switch f3 {
			case 4, 5, 6, 7:
				in.Class = ClassOp
			case 1, 2, 3:
				in.Class = ClassMul
			default:
				return illegal()
			}
		case 0x30: // rol / ror
			if f3 != 1 && f3 != 5 {
				return illegal()
			}
			in.Class = ClassOp
		case 0x14: // bset
			if f3 != 1 {
				return illegal()
			}
			in.Class = ClassOp
		case 0x24: // bclr / bext
			if f3 != 1 && f3 != 5 {
				return illegal()
			}
			in.Class = ClassOp
		case 0x34: // binv
			if f3 != 1 {
				return illegal()
			}
			in.Class = ClassOp
		case 0x07: // czero.eqz / czero.nez
			if f3 != 5 && f3 != 7 {
				return illegal()
			}
			in.Class = ClassOp
		default:
			return illegal()
		}
	case 0x1b: // OP-IMM-32
		in.Class = ClassOpImm32
		f6 := w >> 26 & 0x3f
		switch f3 {
		case 0: // addiw
			in.Imm = immI(w)
		case 1:
			switch f6 {
			case 0x00: // slliw
				in.Imm = int64(w >> 20 & 0x1f)
			case 0x02: // slli.uw
				in.Imm = int64(w >> 20 & 0x3f)
			case 0x18: // clzw / ctzw / cpopw
				in.Imm = int64(w >> 20 & 0x7f)
			default:
				return illegal()
			}
		case 5:
			switch f6 {
			case 0x00, 0x10: // srliw / sraiw
				in.Imm = int64(w >> 20 & 0x1f)
			case 0x18: // roriw
				in.Imm = int64(w >> 20 & 0x1f)
			default:
				return illegal()
			}
		default:
			return illegal()
		}
	case 0x3b: // OP-32
		in.Class = ClassOp32
		switch f7 {
		case 0x00: // addw sllw srlw
			if f3 != 0 && f3 != 1 && f3 != 5 {
				return illegal()
			}
		case 0x20: // subw sraw
			if f3 != 0 && f3 != 5 {
				return illegal()
			}
		case 0x30: // rolw rorw
			if f3 != 1 && f3 != 5 {
				return illegal()
			}
		case 0x01: // mulw divw divuw remw remuw
			switch f3 {
			case 0:
				in.Class = ClassMul
			case 4, 5, 6, 7:
				in.Class = ClassDiv
			default:
				return illegal()
			}
		case 0x04: // add.uw / zext.h
			switch f3 {
			case 0:
			case 4:
				if rs2 != 0 {
					return illegal()
				}
			default:
				return illegal()
			}
		case 0x10: // sh1add.uw sh2add.uw sh3add.uw
			if f3 != 2 && f3 != 4 && f3 != 6 {
				return illegal()
			}
		default:
			return illegal()
		}
	case 0x2f: // AMO
		if f3 != 2 && f3 != 3 {
			return illegal()
		}
		in.MemSize = 4
		if f3 == 3 {
			in.MemSize = 8
		}
		f5 := w >> 27 & 0x1f
		switch f5 {
		case 0x02:
			in.Class, in.AmoOp = ClassLrSc, AmoLr
		case 0x03:
			in.Class, in.AmoOp = ClassLrSc, AmoSc
		case 0x01:
			in.Class, in.AmoOp = ClassAmo, AmoSwap
		case 0x00:
			in.Class, in.AmoOp = ClassAmo, AmoAdd
		case 0x04:
			in.Class, in.AmoOp = ClassAmo, AmoXor
		case 0x0c:
			in.Class, in.AmoOp = ClassAmo, AmoAnd
		case 0x08:
			in.Class, in.AmoOp = ClassAmo, AmoOr
		case 0x10:
			in.Class, in.AmoOp = ClassAmo, AmoMin
		case 0x14:
			in.Class, in.AmoOp = ClassAmo, AmoMax
		case 0x18:
			in.Class, in.AmoOp = ClassAmo, AmoMinu
		case 0x1c:
			in.Class, in.AmoOp = ClassAmo, AmoMaxu
		default:
			return illegal()
		}
	case 0x0f: // FENCE / FENCE.I
		if f3 != 0 && f3 != 1 {
			return illegal()
		}
		in.Class = ClassFence
	case 0x07: // LOAD-FP: FLH / FLW / FLD
		var width uint8
		switch f3 {
		case 1:
			width = 16
		case 2:
			width = 32
		case 3:
			width = 64
		default:
			return illegal()
		}
		size := uint8(2)
		if width == 32 {
			size = 4
		} else if width == 64 {
			size = 8
		}
		in.Class, in.Imm, in.MemSize, in.FpOp = ClassLoad, immI(w), size, FpLoadH
		in.FpWidth = width
	case 0x27: // STORE-FP: FSH / FSW / FSD
		var width uint8
		switch f3 {
		case 1:
			width = 16
		case 2:
			width = 32
		case 3:
			width = 64
		default:
			return illegal()
		}
		size := uint8(2)
		if width == 32 {
			size = 4
		} else if width == 64 {
			size = 8
		}
		in.Class, in.Imm, in.MemSize, in.FpOp = ClassStore, immS(w), size, FpStoreH
		in.FpWidth = width
	case 0x43, 0x47, 0x4b, 0x4f: // F[N]MADD/F[N]MSUB (H/S/D)
		var width uint8
		switch w >> 25 & 3 {
		case 0:
			width = 32
		case 1:
			width = 64
		case 2:
			width = 16
		default:
			return illegal()
		}
		var op uint8
		switch w & 0x7f {
		case 0x43:
			op = FpMaddH
		case 0x47:
			op = FpMsubH
		case 0x4b:
			op = FpNmsubH
		default:
			op = FpNmaddH
		}
		if f3 > 4 && f3 != 7 {
			return illegal()
		}
		in.Class, in.FpOp, in.Rm, in.Rs3 = ClassMul, op, uint8(f3), uint8(w>>27)
		in.FpWidth, in.FpDstWidth = width, width
	case 0x53: // OP-FP
		if err := decodeOPFP(&in, w); err != nil {
			return illegal()
		}
	case 0x73: // SYSTEM
		switch f3 {
		case 0:
			switch {
			case w == 0x00000073: // ecall
				in.Class = ClassSystem
				in.Imm = 0
				in.CsrOp = 0
			case w == 0x00100073: // ebreak
				in.Class = ClassSystem
				in.Imm = 1
			case w == 0x30200073: // mret
				in.Class = ClassSystem
				in.Imm = 2
			case w == 0x10200073: // sret
				in.Class = ClassSystem
				in.Imm = 5
			case w == 0x10500073: // wfi
				in.Class = ClassSystem
				in.Imm = 3
			case f7 == 0x09: // sfence.vma
				in.Class = ClassSystem
				in.Imm = 4
			default:
				return illegal()
			}
		case 1, 2, 3:
			in.Class = ClassCsr
			in.CsrAddr = uint16(w >> 20)
			in.CsrOp = uint8(f3 - 0) // 1=rw 2=rs 3=rc
		case 5, 6, 7:
			// immediate forms carry zimm in rs1
			in.Class = ClassCsr
			in.CsrAddr = uint16(w >> 20)
			in.CsrOp = uint8(f3 - 4)
			in.Rs1 = uint8(w >> 15 & 0x1f)
		default:
			return illegal()
		}
	default:
		return illegal()
	}

	if in.Class == ClassOpImm && w == 0x00000013 {
		in.Class = ClassNop
	}
	if in.FpOp != FpNone && in.FpWidth == 0 {
		in.FpWidth = 16
	}
	if in.FpOp != FpNone && in.FpDstWidth == 0 {
		in.FpDstWidth = in.FpWidth
	}
	// Normalise the fields that carry no meaning for the class so consumers
	// never mistake encoding residue (e.g. bits 7:11 of an S-type) for a
	// destination register.
	switch in.Class {
	case ClassStore, ClassBranch, ClassFence, ClassSystem:
		in.Rd = 0
	}
	switch in.Class {
	case ClassLui, ClassAuipc, ClassJal, ClassJalr, ClassLoad, ClassOpImm,
		ClassOpImm32, ClassCsr, ClassFence, ClassSystem, ClassNop:
		in.Rs2 = 0
	}
	switch in.Class {
	case ClassLui, ClassAuipc, ClassJal, ClassFence, ClassSystem, ClassNop:
		in.Rs1 = 0
	}
	return in, nil
}

// decodeOPFP decodes the OP-FP major opcode (0x53) for H, S and D.  The fmt
// field (bits 26:25) selects the operand format (0=S, 1=D, 2=H), except for
// the float-to-float conversions where it names the destination and rs2 the
// source.  The FpOp selector names are operation classes; FpWidth/FpDstWidth
// carry the precision.
func decodeOPFP(in *Inst, w uint32) error {
	fmtBits := w >> 25 & 3
	f5 := w >> 27 & 0x1f
	f3 := uint8(w >> 12 & 7)
	rs2 := w >> 20 & 0x1f
	// The rounding-mode field is only a rounding mode for the arithmetic and
	// conversion forms; the other forms use funct3 as a sub-op selector.  Rm
	// keeps the raw field so a decoded instruction always reproduces its
	// encoding.
	in.Rm = f3
	validRM := f3 <= 4 || f3 == 7

	var width uint8
	switch fmtBits {
	case 0:
		width = 32
	case 1:
		width = 64
	case 2:
		width = 16
	default:
		return fmt.Errorf("illegal FP format")
	}
	in.FpWidth, in.FpDstWidth = width, width

	if f5 == 0x08 { // fcvt.<fmt>.<rs2>: fmt is the destination, rs2 the source
		if !validRM {
			return fmt.Errorf("reserved rounding mode")
		}
		var src uint8
		switch rs2 {
		case 0:
			src = 32
		case 1:
			src = 64
		case 2:
			src = 16
		default:
			return fmt.Errorf("illegal float-to-float conversion")
		}
		if src == width {
			return fmt.Errorf("illegal same-format conversion")
		}
		in.Class = ClassOp
		in.FpWidth, in.FpDstWidth = src, width
		switch {
		case src == 16 && width == 32:
			in.FpOp = FpCvtSH
		case src == 16 && width == 64:
			in.FpOp = FpCvtDH
		case src == 32 && width == 16:
			in.FpOp = FpCvtHS
		case src == 64 && width == 16:
			in.FpOp = FpCvtHD
		case src == 64 && width == 32:
			in.FpOp = FpCvtSH // narrowing: execFD follows the widths
		case src == 32 && width == 64:
			in.FpOp = FpCvtHD // widening
		default:
			return fmt.Errorf("illegal conversion")
		}
		return nil
	}

	switch f5 {
	case 0x00, 0x01, 0x02, 0x03: // fadd fsub fmul fdiv
		if !validRM {
			return fmt.Errorf("reserved rounding mode")
		}
		in.Class = ClassOp
		in.FpOp = []uint8{FpAddH, FpSubH, FpMulH, FpDivH}[f5]
	case 0x0b: // fsqrt
		if rs2 != 0 || !validRM {
			return fmt.Errorf("illegal fsqrt")
		}
		in.Class, in.FpOp = ClassOp, FpSqrtH
	case 0x04: // fsgnj / fsgnjn / fsgnjx
		if f3 > 2 {
			return fmt.Errorf("illegal sign-injection")
		}
		in.Class, in.FpOp = ClassOp, FpSgnjH+f3
	case 0x05: // fmin / fmax
		if f3 > 1 {
			return fmt.Errorf("illegal fmin/fmax")
		}
		in.Class, in.FpOp = ClassOp, FpMinH+f3
	case 0x1a: // fcvt.<fmt>.{w,wu,l,lu}
		if rs2 > 3 || !validRM {
			return fmt.Errorf("illegal fcvt.int-to-float")
		}
		in.Class = ClassOp
		in.FpOp = []uint8{FpCvtHW, FpCvtHWu, FpCvtHL, FpCvtHLu}[rs2]
	case 0x18: // fcvt.{w,wu,l,lu}.<fmt>
		if rs2 > 3 || !validRM {
			return fmt.Errorf("illegal fcvt.float-to-int")
		}
		in.Class = ClassOp
		in.FpOp = []uint8{FpCvtWH, FpCvtWuH, FpCvtLH, FpCvtLuH}[rs2]
	case 0x14: // fle flt feq
		if f3 > 2 {
			return fmt.Errorf("illegal compare")
		}
		in.Class = ClassOp
		in.FpOp = []uint8{FpLeH, FpLtH, FpEqH}[f3]
	case 0x1c: // fmv.x.w/.d / fclass
		if rs2 != 0 || f3 > 1 {
			return fmt.Errorf("illegal fmv.x/fclass")
		}
		in.Class = ClassOp
		in.FpOp = []uint8{FpMvXH, FpClassH}[f3]
	case 0x1e: // fmv.w.x / fmv.d.x
		if rs2 != 0 || f3 != 0 {
			return fmt.Errorf("illegal fmv.x-to-f")
		}
		in.Class, in.FpOp = ClassOp, FpMvHX
	default:
		return fmt.Errorf("illegal OP-FP funct5 %#x", f5)
	}
	return nil
}

// ---------------------------------------------------------------------------
// RVC expansion.  Every implemented compressed instruction is expanded into
// the exact RV64 equivalent; reserved encodings report ok=false.
// ---------------------------------------------------------------------------

func encI(op, rd, f3, rs1, imm uint32) uint32 {
	return op | rd<<7 | f3<<12 | rs1<<15 | (imm&0xfff)<<20
}
func encR(op, rd, f3, rs1, rs2, f7 uint32) uint32 {
	return op | rd<<7 | f3<<12 | rs1<<15 | rs2<<20 | f7<<25
}
func encS(op, f3, rs1, rs2, imm uint32) uint32 {
	return op | (imm&0x1f)<<7 | f3<<12 | rs1<<15 | rs2<<20 | (imm>>5)<<25
}
func encB(op, f3, rs1, rs2, imm uint32) uint32 {
	return op | (imm>>11&1)<<7 | (imm>>1&0xf)<<8 | f3<<12 | rs1<<15 |
		rs2<<20 | (imm>>5&0x3f)<<25 | (imm>>12&1)<<31
}
func encU(op, rd, imm uint32) uint32 { return op | rd<<7 | (imm & 0xfffff000) }
func encJ(op, rd, imm uint32) uint32 {
	return op | rd<<7 | (imm>>12&0xff)<<12 | (imm>>11&1)<<20 |
		(imm>>1&0x3ff)<<21 | (imm>>20&1)<<31
}

// expandRVC expands a 16-bit compressed instruction.
func expandRVC(h uint16) (uint32, bool) {
	op := h & 0x3
	f3 := h >> 13 & 0x7
	rd := uint32(h>>7) & 0x1f
	rs2 := uint32(h>>2) & 0x1f
	r1 := uint32(h>>7) & 0x7 // rd'/rs1' (3-bit)
	r2 := uint32(h>>2) & 0x7 // rs2'

	// CI: imm[5] = bit12, imm[4:0] = bits 6:2
	ci := func() uint32 {
		v := uint32(h>>12&1)<<5 | uint32(h>>2&0x1f)
		return uint32(signExtend(uint64(v), 6)) & 0xfff
	}

	switch op {
	case 0: // quadrant 0
		switch f3 {
		case 0: // C.ADDI4SPN
			if h == 0 {
				return 0, false // all-zero is defined illegal
			}
			u := uint32(h>>11&0x3)<<4 | uint32(h>>7&0xf)<<6 | uint32(h>>6&1)<<2 |
				uint32(h>>5&1)<<3
			if u == 0 {
				return 0, false
			}
			return encI(0x13, r2+8, 0, 2, u), true
		case 2: // C.LW
			u := uint32(h>>10&0x7)<<3 | uint32(h>>6&1)<<2 | uint32(h>>5&1)<<6
			return encI(0x03, r2+8, 2, r1+8, u), true
		case 3: // C.LD
			u := uint32(h>>10&0x7)<<3 | uint32(h>>5&0x3)<<6
			return encI(0x03, r2+8, 3, r1+8, u), true
		case 6: // C.SW
			u := uint32(h>>10&0x7)<<3 | uint32(h>>6&1)<<2 | uint32(h>>5&1)<<6
			return encS(0x23, 2, r1+8, r2+8, u), true
		case 7: // C.SD
			u := uint32(h>>10&0x7)<<3 | uint32(h>>5&0x3)<<6
			return encS(0x23, 3, r1+8, r2+8, u), true
		default: // C.FLD/C.FLW/C.FSD/C.FSW (no F/D)
			return 0, false
		}
	case 1: // quadrant 1
		switch f3 {
		case 0: // C.NOP / C.ADDI
			imm := ci()
			if rd == 0 {
				if imm != 0 {
					return 0, false // hints
				}
				return 0x00000013, true
			}
			return encI(0x13, rd, 0, rd, imm), true
		case 1: // C.ADDIW
			if rd == 0 {
				return 0, false
			}
			return encI(0x1b, rd, 0, rd, ci()), true
		case 2: // C.LI
			return encI(0x13, rd, 0, 0, ci()), true
		case 3: // C.LUI / C.ADDI16SP
			imm := uint32(h>>12&1)<<17 | uint32(h>>2&0x1f)<<12
			if rd == 2 {
				u := uint32(h>>12&1)<<9 | uint32(h>>6&1)<<4 | uint32(h>>5&1)<<6 |
					uint32(h>>3&0x3)<<7 | uint32(h>>2&1)<<5
				su := uint32(signExtend(uint64(u), 10)) & 0xfff
				if su == 0 {
					return 0, false
				}
				return encI(0x13, 2, 0, 2, su), true
			}
			if rd == 0 {
				return 0, false
			}
			// Reserved: imm == 0. imm[16:12] lives in bits 6:2, imm[17] in bit 12.
			if uint32(h>>12&1) == 0 && uint32(h>>2&0x1f) == 0 {
				return 0, false
			}
			// imm[17] is the sign bit: copy it into bits 31:18 of the
			// 32-bit LUI encoding.
			sext := uint32(signExtend(uint64(imm), 18)) & 0xfffff000
			return encU(0x37, rd, sext), true
		case 4: // C.MISC-ALU
			f2 := h >> 10 & 0x3
			sr := uint32(h>>12&1)<<5 | uint32(h>>2&0x1f)
			switch f2 {
			case 0: // C.SRLI
				return encI(0x13, r1+8, 5, r1+8, sr), true
			case 1: // C.SRAI
				return encI(0x13, r1+8, 5, r1+8, sr|1<<10), true
			case 2:
				return encI(0x13, r1+8, 7, r1+8, ci()), true
			default:
				if h>>12&1 == 0 {
					var f3v uint32
					switch h >> 5 & 0x3 {
					case 0:
						f3v = 0 // sub
					case 1:
						f3v = 4 // xor
					case 2:
						f3v = 6 // or
					case 3:
						f3v = 7 // and
					}
					f7v := uint32(0)
					if f3v == 0 {
						f7v = 0x20
					}
					return encR(0x33, r1+8, f3v, r1+8, r2+8, f7v), true
				}
				switch h >> 5 & 0x3 {
				case 0: // C.SUBW
					return encR(0x3b, r1+8, 0, r1+8, r2+8, 0x20), true
				case 1: // C.ADDW
					return encR(0x3b, r1+8, 0, r1+8, r2+8, 0x00), true
				default:
					return 0, false
				}
			}
		case 5: // C.J
			u := uint32(h>>12&1)<<11 | uint32(h>>11&1)<<4 | uint32(h>>9&0x3)<<8 |
				uint32(h>>8&1)<<10 | uint32(h>>7&1)<<6 | uint32(h>>6&1)<<7 |
				uint32(h>>3&0x7)<<1 | uint32(h>>2&1)<<5
			su := uint32(signExtend(uint64(u), 12)) & 0x1fffff
			return encJ(0x6f, 0, su), true
		case 6, 7: // C.BEQZ / C.BNEZ
			u := uint32(h>>12&1)<<8 | uint32(h>>10&0x3)<<3 | uint32(h>>5&0x3)<<6 |
				uint32(h>>3&0x3)<<1 | uint32(h>>2&1)<<5
			su := uint32(signExtend(uint64(u), 9)) & 0x1fff
			f3v := uint32(0)
			if f3 == 7 {
				f3v = 1
			}
			return encB(0x63, f3v, r1+8, 0, su), true
		}
	case 2: // quadrant 2
		switch f3 {
		case 0: // C.SLLI
			if rd == 0 {
				return 0, false
			}
			return encI(0x13, rd, 1, rd, uint32(h>>12&1)<<5|uint32(h>>2&0x1f)), true
		case 2: // C.LWSP
			if rd == 0 {
				return 0, false
			}
			u := uint32(h>>4&0x7)<<2 | uint32(h>>12&1)<<5 | uint32(h>>2&0x3)<<6
			return encI(0x03, rd, 2, 2, u), true
		case 3: // C.LDSP
			if rd == 0 {
				return 0, false
			}
			u := uint32(h>>2&0x7)<<6 | uint32(h>>5&0x3)<<3 | uint32(h>>12&1)<<5
			return encI(0x03, rd, 3, 2, u), true
		case 4:
			switch {
			case h>>12&1 == 0:
				if rs2 == 0 { // C.JR
					if rd == 0 {
						return 0, false
					}
					return encI(0x67, 0, 0, rd, 0), true
				}
				if rd == 0 { // C.MV -> add x0, x0, rs2 = nop-ish
					return encR(0x33, 0, 0, 0, rs2, 0), true
				}
				return encR(0x33, rd, 0, 0, rs2, 0), true
			default:
				if rd == 0 && rs2 == 0 { // C.EBREAK
					return 0x00100073, true
				}
				if rs2 == 0 { // C.JALR
					return encI(0x67, 1, 0, rd, 0), true
				}
				if rd == 0 {
					return 0, false
				}
				return encR(0x33, rd, 0, rd, rs2, 0), true
			}
		case 6: // C.SWSP
			u := uint32(h>>9&0xf)<<2 | uint32(h>>7&0x3)<<6
			return encS(0x23, 2, 2, rs2, u), true
		case 7: // C.SDSP
			u := uint32(h>>10&0x7)<<3 | uint32(h>>7&0x7)<<6
			return encS(0x23, 3, 2, rs2, u), true
		default: // C.FLDSP/C.FSDSP
			return 0, false
		}
	}
	return 0, false
}
