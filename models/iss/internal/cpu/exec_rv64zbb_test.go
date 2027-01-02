// 本文件测试 Zbb 执行器：计数类边界（0/全 1）、32 位变体的低 32 位口径与
// sext.w、旋转量的掩码、逐字节/逐半字语义。
//
// @spec-ref RISC-V Bit-Manipulation ISA Zbb v1.0
package cpu

import "testing"

// TestZbbExec 覆盖 Zbb 23 条指令的代表性向量与边界。
func TestZbbExec(t *testing.T) {
	cases := []struct {
		name string
		word uint32
		a, b uint64
		want uint64
	}{
		{"andn", zWordR(0x33, 7, 0x20), ^uint64(0), 0x0F0F_0F0F_0F0F_0F0F, ^uint64(0x0F0F_0F0F_0F0F_0F0F)},
		{"orn", zWordR(0x33, 6, 0x20), 0, 0xff, ^uint64(0xff)},
		{"xnor", zWordR(0x33, 4, 0x20), ^uint64(0), 0, 0},

		{"clz 1", zWordI(0x13, 1, 0x18, 0), 1, 0, 63},
		{"clz 0", zWordI(0x13, 1, 0x18, 0), 0, 0, 64},
		{"clz 最高位", zWordI(0x13, 1, 0x18, 0), 1 << 63, 0, 0},
		{"clzw 低 32 位", zWordI(0x1b, 1, 0x18, 0), 0xFFFF_FFFF_0000_0001, 0, 31},
		{"clzw 零", zWordI(0x1b, 1, 0x18, 0), 0xFFFF_FFFF_0000_0000, 0, 32},
		{"ctz 1<<63", zWordI(0x13, 1, 0x18, 1), 1 << 63, 0, 63},
		{"ctz 0", zWordI(0x13, 1, 0x18, 1), 0, 0, 64},
		{"ctzw 低 32 位", zWordI(0x1b, 1, 0x18, 1), 0x8000_0000_0000_0008, 0, 3},
		{"ctzw 零", zWordI(0x1b, 1, 0x18, 1), 0x0000_0001_0000_0000, 0, 32},
		{"cpop", zWordI(0x13, 1, 0x18, 2), ^uint64(0), 0, 64},
		{"cpopw 高半忽略", zWordI(0x1b, 1, 0x18, 2), 0xFFFF_FFFF_0000_000F, 0, 4},

		{"max 有符号", zWordR(0x33, 6, 0x05), ^uint64(0), 1, 1},
		{"maxu 无符号", zWordR(0x33, 7, 0x05), ^uint64(0), 1, ^uint64(0)},
		{"min 有符号", zWordR(0x33, 4, 0x05), ^uint64(0), 1, ^uint64(0)},
		{"minu 无符号", zWordR(0x33, 5, 0x05), ^uint64(0), 1, 1},

		{"rol 1", zWordR(0x33, 1, 0x30), 1 << 63, 1, 1},
		{"rol 量掩码", zWordR(0x33, 1, 0x30), 0x1234, 64, 0x1234},
		{"ror 1", zWordR(0x33, 5, 0x30), 1, 1, 1 << 63},
		{"rolw sext", zWordR(0x3b, 1, 0x30), 0x4000_0000, 1, 0xFFFF_FFFF_8000_0000},
		{"rorw sext", zWordR(0x3b, 5, 0x30), 1, 1, 0xFFFF_FFFF_8000_0000},
		{"rori 1", zWordI(0x13, 5, 0x18, 1), 1, 0, 1 << 63},
		{"roriw sext", zWordI(0x1b, 5, 0x18, 1), 1, 0, 0xFFFF_FFFF_8000_0000},

		{"rev8", zWordI(0x13, 5, 0x1a, 56), 0x0102_0304_0506_0708, 0, 0x0807_0605_0403_0201},
		{"orc.b", zWordI(0x13, 5, 0x0a, 7), 0x00FF_0100_0000_FFFF, 0, 0x00FF_FF00_0000_FFFF},
		{"sext.b 负", zWordI(0x13, 1, 0x18, 4), 0x80, 0, 0xFFFF_FFFF_FFFF_FF80},
		{"sext.b 正", zWordI(0x13, 1, 0x18, 4), 0x7f, 0, 0x7f},
		{"sext.h 负", zWordI(0x13, 1, 0x18, 5), 0x8000, 0, 0xFFFF_FFFF_FFFF_8000},
		{"sext.h 正", zWordI(0x13, 1, 0x18, 5), 0x7fff, 0, 0x7fff},
	}
	for _, tc := range cases {
		if got := runZ(t, tc.word, tc.a, tc.b); got != tc.want {
			t.Errorf("%s：a=0x%x b=0x%x 得 0x%x，期望 0x%x", tc.name, tc.a, tc.b, got, tc.want)
		}
	}
}
