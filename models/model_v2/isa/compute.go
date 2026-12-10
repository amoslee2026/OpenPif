package isa

import "math/bits"

// Compute evaluates the integer datapath of in from its source values and
// returns the destination value, the architectural next PC and whether the
// transfer is taken.  It touches no architectural state and performs no memory
// access, so an out-of-order pipeline can use it at issue to compute branch
// targets, effective addresses, store data and ALU results.
//
// ok is false for instructions whose value is not a pure integer function:
// CSR/system operations, AMOs and the floating-point ALU (classify them as
// commit-time operations instead).
func Compute(in Inst, rs1v, rs2v uint64) (dst, next uint64, taken, ok bool) {
	next = in.PC + uint64(in.Len)
	switch in.Class {
	case ClassNop, ClassFence:
		return 0, next, false, true
	case ClassLui:
		return uint64(in.Imm), next, false, true
	case ClassAuipc:
		return in.PC + uint64(in.Imm), next, false, true
	case ClassJal:
		return in.PC + uint64(in.Len), in.PC + uint64(in.Imm), true, true
	case ClassJalr:
		return in.PC + uint64(in.Len), (rs1v + uint64(in.Imm)) &^ 1, true, true
	case ClassBranch:
		if branchTaken(in, rs1v, rs2v) {
			return 0, in.PC + uint64(in.Imm), true, true
		}
		return 0, next, false, true
	case ClassLoad, ClassStore:
		// rs1+imm is the effective address; it is pure even for the FP
		// halfword loads/stores.
		return rs1v + uint64(in.Imm), next, false, true
	case ClassAmo, ClassLrSc:
		return rs1v, next, false, true
	case ClassOp, ClassOpImm, ClassOp32, ClassOpImm32, ClassMul, ClassDiv:
		if in.FpOp != FpNone {
			return 0, next, false, false
		}
		return intValue(in, rs1v, rs2v), next, false, true
	}
	return 0, next, false, false
}

// branchTaken answers a conditional branch from its function code.
func branchTaken(in Inst, rs1v, rs2v uint64) bool {
	switch in.Raw >> 12 & 7 {
	case BrEq:
		return rs1v == rs2v
	case BrNe:
		return rs1v != rs2v
	case BrLt:
		return int64(rs1v) < int64(rs2v)
	case BrGe:
		return int64(rs1v) >= int64(rs2v)
	case BrLtu:
		return rs1v < rs2v
	case BrGeu:
		return rs1v >= rs2v
	}
	return false
}

// intValue is the single implementation of the integer ALU (RV64I M A Zb*
// Zicond).  Exec writes its result to the destination register; Compute
// returns it to the pipeline.
func intValue(in Inst, rs1v, rs2v uint64) uint64 {
	v := uint64(0)
	setRd := func(x uint64) { v = x }

	switch in.Class {
	case ClassOpImm:
		f3 := in.Raw >> 12 & 7
		f6 := in.Raw >> 26 & 0x3f
		shamt := uint(in.Imm & 0x3f)
		switch f3 {
		case 0:
			setRd(rs1v + uint64(in.Imm))
		case 1:
			switch f6 {
			case 0x00: // slli (shamt[5] lives in bit25)
				setRd(rs1v << shamt)
			case 0x18: // clz ctz cpop sext.b sext.h
				switch in.Imm {
				case 0:
					setRd(uint64(bits.LeadingZeros64(rs1v)))
				case 1:
					setRd(uint64(bits.TrailingZeros64(rs1v)))
				case 2:
					setRd(uint64(bits.OnesCount64(rs1v)))
				case 4:
					setRd(uint64(int64(int8(rs1v))))
				case 5:
					setRd(uint64(int64(int16(rs1v))))
				}
			case 0x0a: // bseti
				setRd(rs1v | uint64(1)<<shamt)
			case 0x12: // bclri
				setRd(rs1v &^ (uint64(1) << shamt))
			case 0x1a: // binvi
				setRd(rs1v ^ uint64(1)<<shamt)
			}
		case 2:
			if int64(rs1v) < in.Imm {
				setRd(1)
			} else {
				setRd(0)
			}
		case 3:
			if rs1v < uint64(in.Imm) {
				setRd(1)
			} else {
				setRd(0)
			}
		case 4:
			setRd(rs1v ^ uint64(in.Imm))
		case 5:
			switch f6 {
			case 0x00: // srli
				setRd(rs1v >> shamt)
			case 0x10: // srai
				setRd(uint64(int64(rs1v) >> shamt))
			case 0x18: // rori
				setRd(bits.RotateLeft64(rs1v, -int(shamt)))
			case 0x0a: // orc.b
				setRd(orcB(rs1v))
			case 0x12: // bexti
				setRd(rs1v >> shamt & 1)
			case 0x1a: // rev8
				setRd(bits.ReverseBytes64(rs1v))
			}
		case 6:
			setRd(rs1v | uint64(in.Imm))
		case 7:
			setRd(rs1v & uint64(in.Imm))
		}
	case ClassOp:
		f3 := in.Raw >> 12 & 7
		f7 := in.Raw >> 25 & 0x7f
		switch f7 {
		case 0x00: // add sll slt sltu xor srl or and
			switch f3 {
			case 0:
				setRd(rs1v + rs2v)
			case 1:
				setRd(rs1v << (rs2v & 0x3f))
			case 2:
				if int64(rs1v) < int64(rs2v) {
					setRd(1)
				} else {
					setRd(0)
				}
			case 3:
				if rs1v < rs2v {
					setRd(1)
				} else {
					setRd(0)
				}
			case 4:
				setRd(rs1v ^ rs2v)
			case 5:
				setRd(rs1v >> (rs2v & 0x3f))
			case 6:
				setRd(rs1v | rs2v)
			case 7:
				setRd(rs1v & rs2v)
			}
		case 0x20: // sub sra andn orn xnor
			switch f3 {
			case 0:
				setRd(rs1v - rs2v)
			case 4:
				setRd(^(rs1v ^ rs2v)) // xnor
			case 5:
				setRd(uint64(int64(rs1v) >> (rs2v & 0x3f)))
			case 6:
				setRd(rs1v | ^rs2v) // orn
			case 7:
				setRd(rs1v &^ rs2v) // andn
			}
		case 0x10: // sh1add sh2add sh3add
			shift := uint(1)
			switch f3 {
			case 4:
				shift = 2
			case 6:
				shift = 3
			}
			setRd(rs1v<<shift + rs2v)
		case 0x05: // min minu max maxu
			switch f3 {
			case 4:
				setRd(minInt(rs1v, rs2v))
			case 5:
				setRd(minUint(rs1v, rs2v))
			case 6:
				setRd(maxInt(rs1v, rs2v))
			case 7:
				setRd(maxUint(rs1v, rs2v))
			}
		case 0x30: // rol / ror
			if f3 == 1 {
				setRd(bits.RotateLeft64(rs1v, int(rs2v&0x3f)))
			} else {
				setRd(bits.RotateLeft64(rs1v, -int(rs2v&0x3f)))
			}
		case 0x14: // bset
			setRd(rs1v | uint64(1)<<(rs2v&0x3f))
		case 0x24:
			if f3 == 1 { // bclr
				setRd(rs1v &^ (uint64(1) << (rs2v & 0x3f)))
			} else { // bext
				setRd(rs1v >> (rs2v & 0x3f) & 1)
			}
		case 0x34: // binv
			setRd(rs1v ^ uint64(1)<<(rs2v&0x3f))
		case 0x07: // czero.eqz / czero.nez
			if f3 == 5 {
				if rs2v == 0 {
					setRd(0)
				} else {
					setRd(rs1v)
				}
			} else {
				if rs2v != 0 {
					setRd(0)
				} else {
					setRd(rs1v)
				}
			}
		}
	case ClassOpImm32:
		f3 := in.Raw >> 12 & 7
		f6 := in.Raw >> 26 & 0x3f
		shamt := uint(in.Imm & 0x3f)
		switch f3 {
		case 0: // addiw (bits31:20 are the immediate)
			setRd(uint64(int64(int32(rs1v + uint64(in.Imm)))))
		case 1:
			switch f6 {
			case 0x00: // slliw
				setRd(uint64(int64(int32(uint32(rs1v) << (shamt & 0x1f)))))
			case 0x02: // slli.uw (Zba): funct6=000010, shamt[5]=bit25
				setRd(uint64(uint32(rs1v)) << (shamt & 0x3f))
			case 0x18: // clzw cpopw ctzw
				switch shamt {
				case 0:
					setRd(uint64(bits.LeadingZeros32(uint32(rs1v))))
				case 1:
					setRd(uint64(bits.TrailingZeros32(uint32(rs1v))))
				case 2:
					setRd(uint64(bits.OnesCount32(uint32(rs1v))))
				}
			}
		case 5:
			switch f6 {
			case 0x00: // srliw
				setRd(uint64(int64(int32(uint32(rs1v) >> (shamt & 0x1f)))))
			case 0x10: // sraiw
				setRd(uint64(int64(int32(rs1v) >> (shamt & 0x1f))))
			case 0x18: // roriw
				setRd(uint64(int64(int32(bits.RotateLeft32(uint32(rs1v), -int(shamt&0x1f))))))
			}
		}
	case ClassOp32:
		f3 := in.Raw >> 12 & 7
		f7 := in.Raw >> 25 & 0x7f
		switch f7 {
		case 0x00: // addw sllw srlw
			switch f3 {
			case 0:
				setRd(uint64(int64(int32(rs1v) + int32(rs2v))))
			case 1:
				setRd(uint64(int64(int32(rs1v) << (rs2v & 0x1f))))
			case 5:
				setRd(uint64(int64(int32(uint32(rs1v) >> (rs2v & 0x1f)))))
			}
		case 0x20: // subw sraw
			if f3 == 0 {
				setRd(uint64(int64(int32(rs1v) - int32(rs2v))))
			} else {
				setRd(uint64(int64(int32(rs1v) >> (rs2v & 0x1f))))
			}
		case 0x30: // rolw / rorw
			if f3 == 1 {
				setRd(uint64(int64(int32(bits.RotateLeft32(uint32(rs1v), int(rs2v&0x1f))))))
			} else {
				setRd(uint64(int64(int32(bits.RotateLeft32(uint32(rs1v), -int(rs2v&0x1f))))))
			}
		case 0x04:
			if f3 == 0 { // add.uw
				setRd(uint64(uint32(rs1v)) + rs2v)
			} else { // zext.h
				setRd(uint64(uint16(rs1v)))
			}
		case 0x10: // sh1add.uw sh2add.uw sh3add.uw
			shift := uint(1)
			switch f3 {
			case 4:
				shift = 2
			case 6:
				shift = 3
			}
			setRd(uint64(uint32(rs1v))<<shift + rs2v)
		}
	case ClassMul:
		// 0x33: mul/mulh/mulhsu/mulhu and Zbc clmul/clmulr/clmulh; 0x3b: mulw
		if in.Raw>>25&0x7f == 0x05 { // Zbc carry-less multiply
			hi, lo := clmul128(rs1v, rs2v)
			switch in.Raw >> 12 & 7 {
			case 1: // clmul
				setRd(lo)
			case 2: // clmulr
				setRd(hi<<1 | lo>>63)
			case 3: // clmulh
				setRd(hi)
			}
		} else if in.Raw&0x7f == 0x3b { // mulw
			setRd(uint64(int64(int32(uint32(rs1v) * uint32(rs2v)))))
		} else {
			switch in.Raw >> 12 & 7 {
			case 0:
				setRd(rs1v * rs2v)
			case 1:
				setRd(uint64(mulh(int64(rs1v), int64(rs2v))))
			case 2:
				setRd(uint64(mulhsu(int64(rs1v), rs2v)))
			case 3:
				setRd(mulhu(rs1v, rs2v))
			}
		}
	case ClassDiv:
		// divide-by-zero results and the MinInt/-1 overflow case follow the ISA.
		if in.Raw&0x7f == 0x3b { // divw / divuw / remw / remuw
			a, b := int32(rs1v), int32(rs2v)
			switch in.Raw >> 12 & 7 {
			case 4: // divw
				switch {
				case b == 0:
					setRd(^uint64(0))
				case a == -1<<31 && b == -1:
					setRd(uint64(int64(a)))
				default:
					setRd(uint64(int64(a / b)))
				}
			case 5: // divuw
				if b == 0 {
					setRd(^uint64(0))
				} else {
					setRd(uint64(int64(int32(uint32(a) / uint32(b)))))
				}
			case 6: // remw
				switch {
				case b == 0:
					setRd(uint64(int64(a)))
				case a == -1<<31 && b == -1:
					setRd(0)
				default:
					setRd(uint64(int64(a % b)))
				}
			case 7: // remuw
				if b == 0 {
					setRd(uint64(int64(int32(uint32(a)))))
				} else {
					setRd(uint64(int64(int32(uint32(a) % uint32(b)))))
				}
			}
		} else {
			switch in.Raw >> 12 & 7 {
			case 4: // div
				switch {
				case rs2v == 0:
					setRd(^uint64(0))
				case rs1v == 1<<63 && rs2v == ^uint64(0):
					setRd(rs1v)
				default:
					setRd(uint64(int64(rs1v) / int64(rs2v)))
				}
			case 5: // divu
				if rs2v == 0 {
					setRd(^uint64(0))
				} else {
					setRd(rs1v / rs2v)
				}
			case 6: // rem
				switch {
				case rs2v == 0:
					setRd(rs1v)
				case rs1v == 1<<63 && rs2v == ^uint64(0):
					setRd(0)
				default:
					setRd(uint64(int64(rs1v) % int64(rs2v)))
				}
			case 7: // remu
				if rs2v == 0 {
					setRd(rs1v)
				} else {
					setRd(rs1v % rs2v)
				}
			}
		}
	}
	return v
}
