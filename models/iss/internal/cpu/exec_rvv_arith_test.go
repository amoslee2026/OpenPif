// 本文件测试 RVV 整型运算族：逐元素加减/逻辑/移位、min/max、饱和运算（vxsat）、
// 乘除（含除零语义）、整型比较（写掩码寄存器、尾部清零）、掩码寄存器逻辑、
// 搬移/合并/索引、掩码与 vstart 的执行语义，以及 LMUL>1 的寄存器分组。
//
// @spec-ref RVV 1.0 §11.1–§11.15；§5.3（掩码）、§11.5（比较指令的尾部）
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// runVecOne 装载一条向量指令、配置 vtype/vl，执行 setup 后跑这一个指令并返回 Core。
func runVecOne(t *testing.T, instr uint32, sew uint, lmul int, vta, vma bool, vl uint64, setup func(c *Core)) *Core {
	t.Helper()
	c := newTestCore(t, instr)
	vecConfig(c, sew, lmul, vta, vma, vl)
	if setup != nil {
		setup(c)
	}
	stepN(t, c, 1)
	return c
}

// writeElems 批量写向量寄存器的前若干元素。
func writeElems(c *Core, reg uint8, vals ...uint64) {
	for i, v := range vals {
		c.VecWriteElem(reg, uint64(i), v)
	}
}

// readElems 读取向量寄存器的前 n 个元素。
func readElems(c *Core, reg uint8, n int) []uint64 {
	out := make([]uint64, n)
	for i := range n {
		out[i] = c.VecReadElem(reg, uint64(i))
	}
	return out
}

// checkElems 比对元素值。
func checkElems(t *testing.T, c *Core, reg uint8, want []uint64) {
	t.Helper()
	got := readElems(c, reg, len(want))
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("v%d[%d]=0x%x，期望 0x%x", reg, i, got[i], want[i])
		}
	}
}

// TestVecAddSub 校验加减与立即数/标量形式（含回绕）。
func TestVecAddSub(t *testing.T) {
	const m32 = 0xffff_ffff
	t.Run("vadd.vv", func(t *testing.T) {
		c := runVecOne(t, encVec(0x00, 1, 2, 3, vecF3IVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, m32, 0x8000_0000)
			writeElems(c, 3, 1, m32, 1, 0x8000_0000)
		})
		checkElems(t, c, 4, []uint64{2, 1, 0, 0}) // 全部按 32 位回绕
	})
	t.Run("vadd.vx", func(t *testing.T) {
		c := runVecOne(t, encVec(0x00, 1, 2, 5, vecF3IVX, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, 3, 4)
			c.X[5] = 10
		})
		checkElems(t, c, 4, []uint64{11, 12, 13, 14})
	})
	t.Run("vadd.vi 负立即数", func(t *testing.T) {
		// imm5 = 0b11111 = -1 → 加 0xffffffff
		c := runVecOne(t, encVec(0x00, 1, 2, 0x1f, vecF3IVI, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, 0, m32)
		})
		checkElems(t, c, 4, []uint64{0, 1, m32, m32 - 1})
	})
	t.Run("vsub.vv", func(t *testing.T) {
		c := runVecOne(t, encVec(0x02, 1, 2, 3, vecF3IVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 5, 0, 1, m32)
			writeElems(c, 3, 3, 1, 1, 1)
		})
		checkElems(t, c, 4, []uint64{2, m32, 0, m32 - 1})
	})
	t.Run("vrsub.vx", func(t *testing.T) {
		c := runVecOne(t, encVec(0x03, 1, 2, 5, vecF3IVX, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, 3, 4)
			c.X[5] = 100
		})
		checkElems(t, c, 4, []uint64{99, 98, 97, 96})
	})
}

// TestVecLogicShift 校验逻辑与移位（含 .vi 立即数、算术右移）。
func TestVecLogicShift(t *testing.T) {
	t.Run("vand/vor/vxor", func(t *testing.T) {
		c := runVecOne(t, encVec(0x09, 1, 2, 3, vecF3IVV, 4), 16, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0xff00, 0x0ff0, 0x1234, 0xffff)
			writeElems(c, 3, 0x00ff, 0x00ff, 0x00ff, 0x0000)
		})
		checkElems(t, c, 4, []uint64{0x0000, 0x00f0, 0x0034, 0x0000})

		c2 := runVecOne(t, encVec(0x0a, 1, 2, 1, vecF3IVI, 4), 16, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0x0100, 0x0200, 0x0000, 0xffff)
		})
		checkElems(t, c2, 4, []uint64{0x0101, 0x0201, 0x0001, 0xffff})

		c3 := runVecOne(t, encVec(0x0b, 1, 2, 3, vecF3IVV, 4), 16, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0xffff, 0xaaaa, 0, 0x0f0f)
			writeElems(c, 3, 0xffff, 0x5555, 0, 0xf0f0)
		})
		checkElems(t, c3, 4, []uint64{0, 0xffff, 0, 0xffff})
	})
	t.Run("vsll.vi / vsrl.vx / vsra.vi", func(t *testing.T) {
		c := runVecOne(t, encVec(0x25, 1, 2, 3, vecF3IVI, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, 0x8000_0000, 0xffff_ffff)
		})
		checkElems(t, c, 4, []uint64{8, 16, 0, 0xffff_fff8})

		c2 := runVecOne(t, encVec(0x28, 1, 2, 5, vecF3IVX, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0x8000_0000, 0xffff_ffff, 8, 0)
			c.X[5] = 2
		})
		checkElems(t, c2, 4, []uint64{0x2000_0000, 0x3fff_ffff, 2, 0})

		c3 := runVecOne(t, encVec(0x29, 1, 2, 1, vecF3IVI, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0x8000_0000, 0xffff_ffff, 8, 1)
		})
		checkElems(t, c3, 4, []uint64{0xc000_0000, 0xffff_ffff, 4, 0})
	})
}

// TestVecMinMax 校验有符号/无符号 min/max 的区别。
func TestVecMinMax(t *testing.T) {
	const neg1 = 0xffff_ffff // e32 下的 -1
	t.Run("vmin.vv 有符号", func(t *testing.T) {
		c := runVecOne(t, encVec(0x05, 1, 2, 3, vecF3IVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, neg1, 5, 0x7fff_ffff, 0x8000_0000)
			writeElems(c, 3, 1, 6, 0x8000_0000, 0x7fff_ffff)
		})
		checkElems(t, c, 4, []uint64{neg1, 5, 0x8000_0000, 0x8000_0000})
	})
	t.Run("vminu.vx 无符号", func(t *testing.T) {
		c := runVecOne(t, encVec(0x04, 1, 2, 5, vecF3IVX, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, neg1, 5, 0x7fff_ffff, 0x8000_0000)
			c.X[5] = 0x8000_0000
		})
		checkElems(t, c, 4, []uint64{0x8000_0000, 5, 0x7fff_ffff, 0x8000_0000})
	})
	t.Run("vmax.vv / vmaxu.vx", func(t *testing.T) {
		c := runVecOne(t, encVec(0x07, 1, 2, 3, vecF3IVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, neg1, 5, 0x7fff_ffff, 0x8000_0000)
			writeElems(c, 3, 1, 6, 0x8000_0000, 0x7fff_ffff)
		})
		checkElems(t, c, 4, []uint64{1, 6, 0x7fff_ffff, 0x7fff_ffff})

		c2 := runVecOne(t, encVec(0x06, 1, 2, 5, vecF3IVX, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, neg1, 5, 0, 0xffff_fffe)
			c.X[5] = 0x8000_0000
		})
		checkElems(t, c2, 4, []uint64{neg1, 0x8000_0000, 0x8000_0000, 0xffff_fffe})
	})
}

// TestVecSaturating 校验饱和加减与 vxsat 标志。
func TestVecSaturating(t *testing.T) {
	t.Run("vsaddu.vv e8 上溢", func(t *testing.T) {
		c := runVecOne(t, encVec(0x20, 1, 2, 3, vecF3IVV, 4), 8, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 200, 255, 0, 1)
			writeElems(c, 3, 100, 1, 0, 254)
		})
		checkElems(t, c, 4, []uint64{255, 255, 0, 255})
		if sat, _ := c.CSRRead(isa.CSRVxsat); sat != 1 {
			t.Errorf("vxsat=%d，期望 1", sat)
		}
		// vcsr 的 bit0 应反映 vxsat。
		if v, _ := c.CSRRead(isa.CSRVcsr); v&1 != 1 {
			t.Errorf("vcsr=0x%x，vxsat 位未置位", v)
		}
	})
	t.Run("vsadd.vi e8 有符号饱和", func(t *testing.T) {
		// 每个元素 +7：100→107，125→127（饱和），-128→-121，-125→-118
		c := runVecOne(t, encVec(0x21, 1, 2, 7, vecF3IVI, 4), 8, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 100, 125, 0x80, 0x83)
		})
		checkElems(t, c, 4, []uint64{107, 127, 0x87, 0x8a})
		if sat, _ := c.CSRRead(isa.CSRVxsat); sat != 1 {
			t.Errorf("vxsat=%d，期望 1", sat)
		}
	})
	t.Run("vssubu/vssub 下溢", func(t *testing.T) {
		c := runVecOne(t, encVec(0x22, 1, 2, 3, vecF3IVV, 4), 8, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0, 1, 5, 255)
			writeElems(c, 3, 1, 2, 5, 1)
		})
		checkElems(t, c, 4, []uint64{0, 0, 0, 254})

		c2 := runVecOne(t, encVec(0x23, 1, 2, 3, vecF3IVV, 4), 8, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0x80, 0x7f, 0, 5) // -128, 127
			writeElems(c, 3, 1, 0x80, 0, 10)
		})
		// -128-1 → -128（饱和）；127-(-128) → 127（饱和）；5-10 → -5（不饱和）
		checkElems(t, c2, 4, []uint64{0x80, 0x7f, 0, 0xfb})
	})
}

// TestVecMulDiv 校验乘除与除零/溢出语义。
func TestVecMulDiv(t *testing.T) {
	t.Run("vmul/vmulh/vmulhu/vmulhsu", func(t *testing.T) {
		c := runVecOne(t, encVec(0x25, 1, 2, 3, vecF3MVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0x10000, 0xffff_ffff, 2, 0)
			writeElems(c, 3, 0x10000, 2, 0x8000_0000, 7)
		})
		checkElems(t, c, 4, []uint64{0, 0xffff_fffe, 0, 0})

		c2 := runVecOne(t, encVec(0x27, 1, 2, 3, vecF3MVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0xffff_ffff, 0x4000_0000, 0xffff_ffff, 0)
			writeElems(c, 3, 0xffff_ffff, 0x4000_0000, 2, 7)
		})
		// (-1 × -1) >> 32 = 0；0x40000000² = 2^60 → 高 32 位 0x10000000；(-1 × 2) 高 32 位 = -1
		checkElems(t, c2, 4, []uint64{0, 0x1000_0000, 0xffff_ffff, 0})

		c3 := runVecOne(t, encVec(0x24, 1, 2, 3, vecF3MVX, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0xffff_ffff, 2, 0, 1)
			c.X[3] = 0xffff_ffff
		})
		checkElems(t, c3, 4, []uint64{0xffff_fffe, 1, 0, 0})
	})
	t.Run("vdiv/vdivu 除零与溢出", func(t *testing.T) {
		c := runVecOne(t, encVec(0x21, 1, 2, 3, vecF3MVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 10, 0x8000_0000, 7, 5)
			writeElems(c, 3, 2, 0xffff_ffff, 0, 5)
		})
		// 5/0 → 全 1；INT_MIN/-1 → INT_MIN
		checkElems(t, c, 4, []uint64{5, 0x8000_0000, 0xffff_ffff, 1})

		c2 := runVecOne(t, encVec(0x20, 1, 2, 3, vecF3MVX, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 10, 0xffff_ffff, 7, 1)
			c.X[3] = 0
		})
		checkElems(t, c2, 4, []uint64{0xffff_ffff, 0xffff_ffff, 0xffff_ffff, 0xffff_ffff})
	})
	t.Run("vrem/vremu 除零与溢出", func(t *testing.T) {
		c := runVecOne(t, encVec(0x23, 1, 2, 3, vecF3MVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 10, 0x8000_0000, 7, 5)
			writeElems(c, 3, 3, 0xffff_ffff, 0, 5)
		})
		// 7 % 0 → 7；INT_MIN % -1 → 0
		checkElems(t, c, 4, []uint64{1, 0, 7, 0})

		c2 := runVecOne(t, encVec(0x22, 1, 2, 3, vecF3MVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 10, 0xffff_ffff, 7, 5)
			writeElems(c, 3, 3, 0, 0, 5)
		})
		checkElems(t, c2, 4, []uint64{1, 0xffff_ffff, 7, 0})
	})
}

// TestVecCompare 校验整型比较写掩码寄存器，以及尾部（i ≥ vl）恒清零。
func TestVecCompare(t *testing.T) {
	t.Run("vmseq.vv 尾部清零", func(t *testing.T) {
		c := runVecOne(t, encVec(0x18, 1, 2, 3, vecF3IVV, 0), 32, 1, true, true, 2, func(c *Core) {
			writeElems(c, 2, 5, 6, 5, 5)
			writeElems(c, 3, 5, 7, 5, 5)
			// 预置尾部为 1，验证比较指令会清零。
			c.VecWriteMask(2, true)
			c.VecWriteMask(3, true)
		})
		want := []bool{true, false, false, false}
		for i, w := range want {
			if got := c.VecReadMask(uint64(i)); got != w {
				t.Errorf("mask[%d]=%v，期望 %v", i, got, w)
			}
		}
	})
	t.Run("vmslt.vv / vmsltu.vx 符号差异", func(t *testing.T) {
		c := runVecOne(t, encVec(0x1b, 1, 2, 3, vecF3IVV, 0), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0xffff_ffff, 1, 0x7fff_ffff, 0)
			writeElems(c, 3, 0, 2, 0x8000_0000, 0)
		})
		want := []bool{true, true, false, false} // -1<0, 1<2, MAX<MIN(有符号)=false, 0<0=false
		for i, w := range want {
			if got := c.VecReadMask(uint64(i)); got != w {
				t.Errorf("vmslt mask[%d]=%v，期望 %v", i, got, w)
			}
		}

		c2 := runVecOne(t, encVec(0x1a, 1, 2, 5, vecF3IVX, 0), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0xffff_ffff, 1, 0x7fff_ffff, 0)
			c.X[5] = 0x8000_0000
		})
		wantU := []bool{false, true, true, true} // 0xffffffff 无符号大于 0x80000000
		for i, w := range wantU {
			if got := c2.VecReadMask(uint64(i)); got != w {
				t.Errorf("vmsltu mask[%d]=%v，期望 %v", i, got, w)
			}
		}
	})
	t.Run("vmsle.vi / vmsgtu.vi", func(t *testing.T) {
		// imm5=3、有符号比较：0xffffffff 解释为 -1，故 -1 <= 3 为真
		c := runVecOne(t, encVec(0x1d, 1, 2, 3, vecF3IVI, 0), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0, 3, 4, 0xffff_ffff)
		})
		want := []bool{true, true, false, true}
		for i, w := range want {
			if got := c.VecReadMask(uint64(i)); got != w {
				t.Errorf("vmsle.vi mask[%d]=%v，期望 %v", i, got, w)
			}
		}

		// imm5=3：vs2 > 3（无符号）
		c2 := runVecOne(t, encVec(0x1e, 1, 2, 3, vecF3IVI, 0), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0, 3, 4, 0xffff_ffff)
		})
		want2 := []bool{false, false, true, true}
		for i, w := range want2 {
			if got := c2.VecReadMask(uint64(i)); got != w {
				t.Errorf("vmsgtu.vi mask[%d]=%v，期望 %v", i, got, w)
			}
		}
	})
	t.Run("vmsgt.vx 有符号", func(t *testing.T) {
		c := runVecOne(t, encVec(0x1f, 1, 2, 5, vecF3IVX, 0), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0xffff_ffff, 0, 7, 0x8000_0000)
			c.X[5] = 0
		})
		want := []bool{false, false, true, false} // -1>0 假，7>0 真，INT_MIN>0 假
		for i, w := range want {
			if got := c.VecReadMask(uint64(i)); got != w {
				t.Errorf("vmsgt.vx mask[%d]=%v，期望 %v", i, got, w)
			}
		}
	})
	t.Run("掩码形式：关闭位保持原值（VMA=1）", func(t *testing.T) {
		c := runVecOne(t, encVec(0x18, 0, 2, 3, vecF3IVV, 8), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 5, 6, 5, 6)
			writeElems(c, 3, 5, 7, 5, 7)
			c.VecWriteMask(1, true) // 只对元素 1 生效
			vecStateOf(c).writeBits(8, 0, 1, 1)
		})
		f := vecStateOf(c)
		wantBits := []uint64{1, 0, 0, 0} // 元素 0 未使能 → 保持原值 1
		for i, w := range wantBits {
			if got := f.readBits(8, uint(i), 1); got != w {
				t.Errorf("v8 bit%d=%d，期望 %d", i, got, w)
			}
		}
	})
}

// TestVecMaskLogical 校验掩码寄存器逻辑运算与尾部清零。
func TestVecMaskLogical(t *testing.T) {
	c := runVecOne(t, encVec(0x19, 1, 2, 3, vecF3MVV, 8), 32, 1, true, true, 4, func(c *Core) {
		f := vecStateOf(c)
		// v2 = 1100，v3 = 1010（按位，元素 0..3）
		f.writeBits(2, 0, 1, 1)
		f.writeBits(2, 1, 1, 1)
		f.writeBits(3, 0, 1, 1)
		f.writeBits(3, 2, 1, 1)
	})
	f := vecStateOf(c)
	want := []uint64{1, 0, 0, 0} // vmand：1100 & 1010 = 1000
	for i, w := range want {
		if got := f.readBits(8, uint(i), 1); got != w {
			t.Errorf("vmand.mm v8 bit%d=%d，期望 %d", i, got, w)
		}
	}

	// vmxor.mm 的尾部（i ≥ vl）仍须清零，即使操作数位为 1。
	c2 := runVecOne(t, encVec(0x1b, 1, 2, 3, vecF3MVV, 8), 32, 1, true, true, 2, func(c *Core) {
		f := vecStateOf(c)
		for i := uint(0); i < 4; i++ {
			f.writeBits(2, i, 1, 1)
			f.writeBits(3, i, 1, 0)
			f.writeBits(8, i, 1, 1)
		}
	})
	f2 := vecStateOf(c2)
	for i := uint(0); i < 4; i++ {
		wantBit := uint64(0)
		if i < 2 {
			wantBit = 1
		}
		if got := f2.readBits(8, i, 1); got != wantBit {
			t.Errorf("vmxor.mm v8 bit%d=%d，期望 %d", i, got, wantBit)
		}
	}
}

// TestVecMove 校验搬移指令族（含 vmv.x.s 的符号扩展与 vmv.s.x 只写元素 0）。
func TestVecMove(t *testing.T) {
	t.Run("vmv.v.x 广播", func(t *testing.T) {
		c := runVecOne(t, encVec(0x17, 1, 0, 5, vecF3IVX, 1), 16, 1, true, true, 4, func(c *Core) {
			c.X[5] = 0x1234_abcd
		})
		checkElems(t, c, 1, []uint64{0xabcd, 0xabcd, 0xabcd, 0xabcd})
	})
	t.Run("vmv.v.i", func(t *testing.T) {
		c := runVecOne(t, encVec(0x17, 1, 0, 0x1f, vecF3IVI, 2), 8, 1, true, true, 4, nil)
		checkElems(t, c, 2, []uint64{0xff, 0xff, 0xff, 0xff})
	})
	t.Run("vmv.v.v", func(t *testing.T) {
		c := runVecOne(t, encVec(0x17, 1, 0, 3, vecF3IVV, 1), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 3, 0x11, 0x22, 0x33, 0x44)
		})
		checkElems(t, c, 1, []uint64{0x11, 0x22, 0x33, 0x44})
	})
	t.Run("vmv.x.s 符号扩展", func(t *testing.T) {
		// e16：元素 0 = 0x8000 → x10 = 0xffff_ffff_ffff_8000
		c := runVecOne(t, encVec(0x10, 1, 2, 0, vecF3MVV, 10), 16, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 0x8000, 1)
		})
		if c.X[10] != 0xffff_ffff_ffff_8000 {
			t.Errorf("x10=0x%x，期望 0xffff_ffff_ffff_8000", c.X[10])
		}
	})
	t.Run("vmv.s.x 只写元素 0", func(t *testing.T) {
		c := runVecOne(t, encVec(0x10, 1, 0, 5, vecF3MVX, 1), 32, 1, true, true, 4, func(c *Core) {
			c.X[5] = 0xdead_beef
			writeElems(c, 1, 1, 2, 3, 4)
		})
		checkElems(t, c, 1, []uint64{0xdead_beef, 2, 3, 4})
	})
}

// TestVecMerge 校验 vmerge 以 v0 作为选择位。
func TestVecMerge(t *testing.T) {
	c := runVecOne(t, encVec(0x17, 0, 2, 3, vecF3IVV, 4), 32, 1, true, true, 4, func(c *Core) {
		writeElems(c, 2, 0x10, 0x11, 0x12, 0x13) // vs2
		writeElems(c, 3, 0x20, 0x21, 0x22, 0x23) // vs1
		c.VecWriteMask(0, true)
		c.VecWriteMask(2, true)
	})
	// v0[0]=1 → 取 vs1；v0[1]=0 → 取 vs2
	checkElems(t, c, 4, []uint64{0x20, 0x11, 0x22, 0x13})

	c2 := runVecOne(t, encVec(0x17, 0, 2, 7, vecF3IVX, 4), 32, 1, true, true, 2, func(c *Core) {
		writeElems(c, 2, 0x10, 0x11)
		c.X[7] = 0x77
		c.VecWriteMask(1, true)
	})
	checkElems(t, c2, 4, []uint64{0x10, 0x77})
}

// TestVecVid 校验 vid.v 产生索引序列，且尾部遵循 VTA。
func TestVecVid(t *testing.T) {
	c := runVecOne(t, encVec(0x14, 1, 0, 0x11, vecF3MVV, 4), 8, 1, false, true, 2, func(c *Core) {
		c.VecWriteElem(4, 2, 0xaa)
		c.VecWriteElem(4, 3, 0xbb)
	})
	checkElems(t, c, 4, []uint64{0, 1, 0xff, 0xff}) // ta=agnostic → 尾部写全 1

	c2 := runVecOne(t, encVec(0x14, 1, 0, 0x11, vecF3MVV, 4), 8, 1, true, true, 2, func(c *Core) {
		c.VecWriteElem(4, 2, 0xaa)
	})
	checkElems(t, c2, 4, []uint64{0, 1, 0xaa, 0})
}

// TestVecMaskedArith 校验掩码执行下的 VMA/VTA 语义与 vstart 续跑。
func TestVecMaskedArith(t *testing.T) {
	t.Run("VMA=1 保持原值", func(t *testing.T) {
		c := runVecOne(t, encVec(0x00, 0, 2, 3, vecF3IVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, 3, 4)
			writeElems(c, 3, 10, 20, 30, 40)
			writeElems(c, 4, 0xaa, 0xbb, 0xcc, 0xdd)
			c.VecWriteMask(1, true)
		})
		checkElems(t, c, 4, []uint64{0xaa, 22, 0xcc, 0xdd})
	})
	t.Run("VMA=0 写全 1", func(t *testing.T) {
		c := runVecOne(t, encVec(0x00, 0, 2, 3, vecF3IVV, 4), 32, 1, true, false, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, 3, 4)
			writeElems(c, 3, 10, 20, 30, 40)
			c.VecWriteMask(1, true)
		})
		checkElems(t, c, 4, []uint64{0xffff_ffff, 22, 0xffff_ffff, 0xffff_ffff})
	})
	t.Run("vstart 之前的元素不动", func(t *testing.T) {
		c := runVecOne(t, encVec(0x00, 1, 2, 3, vecF3IVV, 4), 32, 1, true, true, 4, func(c *Core) {
			writeElems(c, 2, 1, 2, 3, 4)
			writeElems(c, 3, 10, 20, 30, 40)
			writeElems(c, 4, 0xaa, 0xbb, 0xcc, 0xdd)
			c.CSRWrite(isa.CSRVstart, 2)
		})
		checkElems(t, c, 4, []uint64{0xaa, 0xbb, 33, 44})
		if c.V.VStart != 0 {
			t.Errorf("vstart=%d，执行完应归零", c.V.VStart)
		}
	})
}

// TestVecLMUL2 校验 LMUL=2 的寄存器分组（元素跨寄存器）与组号对齐约束。
func TestVecLMUL2(t *testing.T) {
	c := runVecOne(t, encVec(0x00, 1, 6, 8, vecF3IVV, 4), 32, 2, true, true, 8, func(c *Core) {
		for i := uint64(0); i < 8; i++ {
			c.VecWriteElem(6, i, i)
			c.VecWriteElem(8, i, 100+i)
		}
	})
	// 组 v4/v5；元素 0..3 在 v4，4..7 在 v5。
	for i := uint64(0); i < 8; i++ {
		if got := c.VecReadElem(4, i); got != 100+2*i {
			t.Errorf("v4/%v[%d]=%d，期望 %d", "v5", i, got, 100+2*i)
		}
	}
	// 精确到 limb：元素 4、5 落在 v5 的第 0 个 limb（低/高 32 位）。
	if got := c.VecReg(5)[0]; got != 108|110<<32 {
		t.Errorf("v5 limb0=0x%x，期望 0x%x", got, uint64(108)|110<<32)
	}

	// 组号未按 LMUL 对齐 → 非法指令。
	c2 := newTestCore(t, encVec(0x00, 1, 6, 8, vecF3IVV, 5)) // vd=5 未按 2 对齐
	vecConfig(c2, 32, 2, true, true, 8)
	cause, _ := loadFault(t, c2)
	if cause != isa.CauseIllegalInsn {
		t.Errorf("组号未对齐 mcause=%d，期望 %d", cause, isa.CauseIllegalInsn)
	}
}

// TestVecFractionalLMUL 校验分数 LMUL（SEW=32、LMUL=1/2 → VLMAX=2）。
func TestVecFractionalLMUL(t *testing.T) {
	c := runVecOne(t, encVec(0x00, 1, 2, 3, vecF3IVV, 4), 32, -2, false, true, 1, func(c *Core) {
		writeElems(c, 2, 1, 2)
		writeElems(c, 3, 10, 20)
	})
	// vl=1：元素 0 计算结果，元素 1 是尾元素（VTA=0 → 全 1）。
	checkElems(t, c, 4, []uint64{11, 0xffff_ffff})
	// 分数 LMUL 下 VLMAX=2：元素 2 及以后不属于尾元素，必须保持不动。
	if got := c.VecReadElem(4, 2); got != 0 {
		t.Errorf("v4[2]=0x%x，期望 0（VLMAX 之外不动）", got)
	}
}
