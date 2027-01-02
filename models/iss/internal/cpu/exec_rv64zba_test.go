// 本文件测试 Zba 执行器：*.uw 的 zext.w 口径、shNadd 的移位加、slli.uw 的
// 6 位移位量（含 shamt=0/31/32/63 边界），以及结果不做 *W 符号扩展这一点。
//
// 用例以机器码铺进 RAM，经 Step 走完「编码 → 译码 → 执行」整条链路。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zba v1.0
package cpu

import "testing"

// 测试统一使用的寄存器编号：rs1=x1、rs2=x2、rd=x5。
const (
	zRs1 uint8 = 1
	zRs2 uint8 = 2
	zRd  uint8 = 5
)

// zWordR 编码一条 Zba 寄存器型指令（funct7 | rs2 | rs1 | funct3 | rd | opcode）。
func zWordR(opcode uint32, f3 uint32, f7 uint32) uint32 {
	return encR(opcode, f3, f7, zRd, zRs1, zRs2)
}

// zWordSLLIuw 编码一条 slli.uw rd, rs1, shamt（funct6=000010、shamt 6 位）。
func zWordSLLIuw(shamt uint32) uint32 {
	return 0x02<<26 | (shamt&0x3f)<<20 | uint32(zRs1)<<15 | 1<<12 | uint32(zRd)<<7 | 0x1b
}

// runZ 用两个操作数执行一条 Zba 指令，返回 rd 的值。
func runZ(t *testing.T, word uint32, a, b uint64) uint64 {
	t.Helper()
	c := newTestCore(t, word)
	c.X[zRs1], c.X[zRs2] = a, b
	stepN(t, c, 1)
	return c.X[zRd]
}

// TestZbaExec 覆盖 Zba 8 条指令的语义与边界。
func TestZbaExec(t *testing.T) {
	slliUW := func(shamt uint32) uint32 { return zWordSLLIuw(shamt) }

	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		// slli.uw：zext.w(rs1) << shamt；shamt 为 6 位，>=32 时把低位推进高 32 位。
		{"slli.uw shamt=0", slliUW(0), ^uint64(0), 0, 0x0000_0000_FFFF_FFFF},
		{"slli.uw shamt=1", slliUW(1), ^uint64(0), 0, 0x0000_0001_FFFF_FFFE},
		{"slli.uw shamt=31", slliUW(31), ^uint64(0), 0, 0x7FFF_FFFF_8000_0000},
		{"slli.uw shamt=32", slliUW(32), ^uint64(0), 0, 0xFFFF_FFFF_0000_0000},
		{"slli.uw shamt=32 低位有效", slliUW(32), 0x0000_0001_8000_0001, 0, 0x8000_0001_0000_0000},
		{"slli.uw shamt=63", slliUW(63), ^uint64(0), 0, 0x8000_0000_0000_0000},
		{"slli.uw 零源", slliUW(63), 0, 0, 0},

		// add.uw：rs2 + zext.w(rs1)，结果不符号扩展。
		{"add.uw 进位到 bit32", zWordR(0x3b, 0, 0x04), ^uint64(0), 1, 0x1_0000_0000},
		{"add.uw 高位丢弃", zWordR(0x3b, 0, 0x04), 0x1_0000_0005, 0, 5},
		{"add.uw + (-1)", zWordR(0x3b, 0, 0x04), ^uint64(0), ^uint64(0), 0xFFFF_FFFE},
		{"add.uw 落地", zWordR(0x3b, 0, 0x04), 0xFFFF_FFFF, 0xFFFF_FFFF, 0x1_FFFF_FFFE},

		// shNadd：完整 64 位左移后加 rs2（高位自然溢出丢弃）。
		{"sh1add 左移出界", zWordR(0x33, 2, 0x10), 1 << 63, 1, 1},
		{"sh1add 高位", zWordR(0x33, 2, 0x10), 0x4000_0000_0000_0000, 0, 0x8000_0000_0000_0000},
		{"sh1add 负数 rs2", zWordR(0x33, 2, 0x10), 0, ^uint64(0), ^uint64(0)},
		{"sh1add 一般值", zWordR(0x33, 2, 0x10), 0x1234, 0x10, 0x2478},
		{"sh2add 高位", zWordR(0x33, 4, 0x10), 0x2000_0000_0000_0000, 0, 0x8000_0000_0000_0000},
		{"sh3add 高位", zWordR(0x33, 6, 0x10), 0x1000_0000_0000_0000, 0, 0x8000_0000_0000_0000},

		// shNadd.uw：只有 rs1 的低 32 位参与，移位后仍是 64 位加。
		{"sh1add.uw 高位丢弃", zWordR(0x3b, 2, 0x10), ^uint64(0), 0, 0x1_FFFF_FFFE},
		{"sh1add.uw 移出 32 位", zWordR(0x3b, 2, 0x10), 0xFFFF_FFFF_8000_0000, 0, 0x1_0000_0000},
		{"sh1add.uw 负数 rs2", zWordR(0x3b, 2, 0x10), 0, ^uint64(0), ^uint64(0)},
		{"sh2add.uw", zWordR(0x3b, 4, 0x10), ^uint64(0), 2, 0x3_FFFF_FFFE},
		{"sh3add.uw", zWordR(0x3b, 6, 0x10), ^uint64(0), 0, 0x7_FFFF_FFF8},
	}

	for _, tc := range cases {
		if got := runZ(t, tc.word, tc.a, tc.b); got != tc.want {
			t.Errorf("%s：a=0x%x b=0x%x 得 0x%x，期望 0x%x", tc.name, tc.a, tc.b, got, tc.want)
		}
	}
}

// TestZbaInstret 校验 Zba 指令正常退休（不是 trap、不是 unimplemented）。
func TestZbaInstret(t *testing.T) {
	c := newTestCore(t,
		zWordSLLIuw(32),
		zWordR(0x3b, 0, 0x04),
		zWordR(0x33, 6, 0x10),
	)
	stepN(t, c, 3)
	if c.Instret != 3 {
		t.Errorf("instret=%d，期望 3", c.Instret)
	}
}
