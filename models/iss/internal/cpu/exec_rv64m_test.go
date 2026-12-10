// 本文件测试 RV64M 执行器：乘法的低位/高位积、有符号边界、除零、最小负数除法
// 溢出，以及 RV64 的 *W 字变体的符号扩展语义。
//
// 用例以机器码铺进 RAM，经 Step 走完「编码 → 译码 → 执行」整条链路。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 7 章；R3S1 §1.2.2
package cpu

import "testing"

// encR 编码 R 型 32 位指令：funct7 | rs2 | rs1 | funct3 | rd | opcode。
func encR(opcode, f3, f7 uint32, rd, rs1, rs2 uint8) uint32 {
	return f7<<25 | uint32(rs2)<<20 | uint32(rs1)<<15 | f3<<12 | uint32(rd)<<7 | opcode
}

// 测试统一使用的寄存器编号：rs1=x1、rs2=x2、rd=x5。
const (
	mRs1 uint8 = 1
	mRs2 uint8 = 2
	mRd  uint8 = 5
)

// mWord 编码一条 M 扩展指令。f7 固定为 0x01（M 扩展的 OP/OP-32 识别位）。
func mWord(w bool, f3 uint32) uint32 {
	opcode := uint32(0x33) // OP
	if w {
		opcode = 0x3b // OP-32
	}
	return encR(opcode, f3, 0x01, mRd, mRs1, mRs2)
}

// u64i 把 int64 转成补码位型，便于在表驱动用例里书写负数期望值。
func u64i(v int64) uint64 { return uint64(v) }

// runM 用给定的两个操作数执行一条 M 扩展指令，返回 rd 的最终值。
func runM(t *testing.T, word uint32, a, b uint64) uint64 {
	t.Helper()
	c := newTestCore(t, word)
	c.X[mRs1], c.X[mRs2] = a, b
	stepN(t, c, 1)
	return c.X[mRd]
}

// TestMULFamily 校验 mul/mulh/mulhsu/mulhu 的积位选择与符号修正。
func TestMULFamily(t *testing.T) {
	mul, mulh, mulhsu, mulhu := mWord(false, 0), mWord(false, 1), mWord(false, 2), mWord(false, 3)

	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		// mul：低位积，有符号/无符号相同。
		{"mul 5*3", mul, 5, 3, 15},
		{"mul -3*5", mul, u64i(-3), 5, u64i(-15)},
		{"mul min*-1", mul, 1 << 63, ^uint64(0), 1 << 63},
		{"mul wrap", mul, 0x0123456789ABCDEF, 0x10, 0x0123456789ABCDEF * 0x10},

		// mulh：有符号高位积。
		{"mulh -1*-1", mulh, u64i(-1), u64i(-1), 0},
		{"mulh min*min", mulh, 1 << 63, 1 << 63, 1 << 62},
		{"mulh max64*max64", mulh, 1<<63 - 1, 1<<63 - 1, 0x3FFF_FFFF_FFFF_FFFF},
		{"mulh -2*3", mulh, u64i(-2), 3, u64i(-1)},

		// mulhsu：有符号 × 无符号高位积。
		{"mulhsu -1*maxu", mulhsu, u64i(-1), ^uint64(0), ^uint64(0)},
		{"mulhsu min*2", mulhsu, 1 << 63, 2, u64i(-1)},
		{"mulhsu 3*5", mulhsu, 3, 5, 0},

		// mulhu：无符号高位积。
		{"mulhu maxu*maxu", mulhu, ^uint64(0), ^uint64(0), 0xFFFF_FFFF_FFFF_FFFE},
		{"mulhu 2^63*2", mulhu, 1 << 63, 2, 1},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := runM(t, tc.word, tc.a, tc.b); got != tc.want {
				t.Errorf("rd=0x%016x，期望 0x%016x", got, tc.want)
			}
		})
	}
}

// TestDIVREM 校验有符号/无符号除法的除零、溢出与向零取整语义。
func TestDIVREM(t *testing.T) {
	div, divu := mWord(false, 4), mWord(false, 5)
	rem, remu := mWord(false, 6), mWord(false, 7)

	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		{"div 7/2", div, 7, 2, 3},
		{"div -7/2", div, u64i(-7), 2, u64i(-3)},
		{"div 7/-2", div, 7, u64i(-2), u64i(-3)},
		{"div -7/-2", div, u64i(-7), u64i(-2), 3},
		{"div by zero", div, 5, 0, u64i(-1)},
		{"div min/-1 overflow", div, 1 << 63, u64i(-1), 1 << 63},

		{"divu maxu/2", divu, ^uint64(0), 2, ^uint64(0) / 2},
		{"divu 7/2", divu, 7, 2, 3},
		{"divu by zero", divu, 5, 0, ^uint64(0)},

		{"rem 7%2", rem, 7, 2, 1},
		{"rem -7%2", rem, u64i(-7), 2, u64i(-1)},
		{"rem 7%-2", rem, 7, u64i(-2), 1},
		{"rem -7%-2", rem, u64i(-7), u64i(-2), u64i(-1)},
		{"rem by zero", rem, 5, 0, 5},
		{"rem min%-1 overflow", rem, 1 << 63, u64i(-1), 0},

		{"remu 7%2", remu, 7, 2, 1},
		{"remu by zero", remu, 5, 0, 5},
		{"remu maxu%10", remu, ^uint64(0), 10, ^uint64(0) % 10},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := runM(t, tc.word, tc.a, tc.b); got != tc.want {
				t.Errorf("rd=0x%016x，期望 0x%016x", got, tc.want)
			}
		})
	}
}

// TestWordMulDiv 校验 *W 变体只对低 32 位运算并把结果符号扩展到 64 位。
func TestWordMulDiv(t *testing.T) {
	const (
		neg1 = uint64(0xFFFF_FFFF) // 32 位 -1 的零扩展位型
	)
	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		// mulw
		{"mulw 0x7fffffff*2", mWord(true, 0), 0x7FFF_FFFF, 2, 0xFFFF_FFFF_FFFF_FFFE},
		{"mulw 0x80000000*2", mWord(true, 0), 0x8000_0000, 2, 0},
		{"mulw -1*1", mWord(true, 0), neg1, 1, u64i(-1)},

		// divw
		{"divw min/-1 overflow", mWord(true, 4), 0x8000_0000, neg1, 0xFFFF_FFFF_8000_0000},
		{"divw by zero", mWord(true, 4), 5, 0, u64i(-1)},
		{"divw -7/2", mWord(true, 4), u64i(-7), 2, u64i(-3)},
		{"divw -1/-1", mWord(true, 4), neg1, neg1, 1},

		// divuw
		{"divuw by zero", mWord(true, 5), 5, 0, u64i(-1)},
		{"divuw 0x80000000/2", mWord(true, 5), 0x8000_0000, 2, 0x4000_0000},
		{"divuw 0xffffffff/2", mWord(true, 5), neg1, 2, 0x7FFF_FFFF},

		// remw
		{"remw by zero", mWord(true, 6), 5, 0, 5},
		{"remw min%-1 overflow", mWord(true, 6), 0x8000_0000, neg1, 0},
		{"remw -7%2", mWord(true, 6), u64i(-7), 2, u64i(-1)},

		// remuw
		{"remuw 7%2", mWord(true, 7), 7, 2, 1},
		{"remuw by zero", mWord(true, 7), 5, 0, 5},
		{"remuw 0xffffffff%2", mWord(true, 7), neg1, 2, 1},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := runM(t, tc.word, tc.a, tc.b); got != tc.want {
				t.Errorf("rd=0x%016x，期望 0x%016x", got, tc.want)
			}
		})
	}
}

// TestMHandlersCoverRV64M 确认 RV64M 的 13 条指令全部注册到译码表同名条目上，
// 避免「表里有、执行器漏」导致运行期 unimplemented 致命错误。
func TestMHandlersCoverRV64M(t *testing.T) {
	names := []string{
		"mul", "mulh", "mulhsu", "mulhu", "mulw",
		"div", "divu", "divw", "divuw",
		"rem", "remu", "remw", "remuw",
	}
	for _, n := range names {
		if handlerFor(n) == nil {
			t.Errorf("RV64M 指令 %q 缺少执行器", n)
		}
	}
}
