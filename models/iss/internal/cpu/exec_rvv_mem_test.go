// 本文件测试 RVV 单位步长访存族：vle8/16/32/64.v、vle*ff.v、vse*.v、vlm.v/vsm.v。
//
// 覆盖点：按 SEW 的元素装载/存储、vta/vma 对尾部与掩码关闭元素的作用、
// 地址非对齐（load/store address-misaligned）、越界（access-fault）、
// 精确异常下 vl/vstart 的收缩、fault-only-first 的静默截断、
// EEW≠SEW 时的 EMUL 分组与组号对齐约束。
//
// @spec-ref RVV 1.0 §7.1–§7.5（单位步长/ff）、§4.4（EMUL）、§11.8（vlm/vsm）
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// 向量访存测试的数据区基址（避开代码段）。
const vecDataAddr uint64 = testBase + 0x1000

// loadFault 执行一条会取异常的指令，返回 mcause/mtval。
func loadFault(t *testing.T, c *Core) (uint64, uint64) {
	t.Helper()
	if err := c.Step(); err != nil {
		t.Fatalf("Step 返回致命错误: %v", err)
	}
	cause, _ := c.CSRRead(isa.CSRMcause)
	tval, _ := c.CSRRead(isa.CSRMtval)
	return cause, tval
}

// TestVecUnitLoad32 校验 vle32.v 按 SEW 装载与尾部 agnostic 处理。
func TestVecUnitLoad32(t *testing.T) {
	c := newTestCore(t, encVecLoad(6, 1, 10, 0, 1)) // vle32.v v1, (a0)
	c.X[10] = vecDataAddr
	want := []uint64{0x1111_1111, 0x2222_2222, 0x3333_3333, 0x4444_4444}
	for i, w := range want {
		c.Bus.Store(vecDataAddr+uint64(i)*4, 4, w)
	}
	vecConfig(c, 32, 1, false, true, 4) // ta=agnostic, ma=undisturbed
	c.VecWriteElem(1, 2, 0xdead)        // 应被装载值覆盖
	stepN(t, c, 1)

	for i, w := range want {
		if got := c.VecReadElem(1, uint64(i)); got != w {
			t.Errorf("v1[%d]=0x%x，期望 0x%x", i, got, w)
		}
	}
	if c.V.VStart != 0 {
		t.Errorf("vstart=%d，执行完应归零", c.V.VStart)
	}
}

// TestVecUnitLoadTail 校验尾部元素在 VTA 两种取值下的行为。
func TestVecUnitLoadTail(t *testing.T) {
	for _, ta := range []bool{false, true} {
		c := newTestCore(t, encVecLoad(6, 1, 10, 0, 1))
		c.X[10] = vecDataAddr
		c.Bus.Store(vecDataAddr, 4, 7)
		c.Bus.Store(vecDataAddr+4, 4, 8)
		vecConfig(c, 32, 1, ta, true, 2) // vl=2 < VLMAX=4
		c.VecWriteElem(1, 2, 0xaaaa)
		c.VecWriteElem(1, 3, 0xbbbb)
		stepN(t, c, 1)

		if got := c.VecReadElem(1, 0); got != 7 {
			t.Errorf("ta=%v: v1[0]=%d，期望 7", ta, got)
		}
		want2, want3 := uint64(0xffff_ffff), uint64(0xffff_ffff)
		if ta { // undisturbed：尾部保持原值
			want2, want3 = 0xaaaa, 0xbbbb
		}
		if got := c.VecReadElem(1, 2); got != want2 {
			t.Errorf("ta=%v: v1[2]=0x%x，期望 0x%x", ta, got, want2)
		}
		if got := c.VecReadElem(1, 3); got != want3 {
			t.Errorf("ta=%v: v1[3]=0x%x，期望 0x%x", ta, got, want3)
		}
	}
}

// TestVecUnitLoadMasked 校验掩码关闭元素在 VMA 两种取值下的行为。
func TestVecUnitLoadMasked(t *testing.T) {
	for _, ma := range []bool{false, true} {
		c := newTestCore(t, encVecLoad(6, 1, 10, 0, 0)) // vm=0 → 使用 v0 掩码
		c.X[10] = vecDataAddr
		for i := 0; i < 4; i++ {
			c.Bus.Store(vecDataAddr+uint64(i)*4, 4, 0x100+uint64(i))
		}
		vecConfig(c, 32, 1, false, ma, 4)
		c.VecWriteMask(1, true)
		c.VecWriteElem(1, 0, 0x5555)
		c.VecWriteElem(1, 2, 0x6666)
		stepN(t, c, 1)

		if got := c.VecReadElem(1, 1); got != 0x101 {
			t.Errorf("ma=%v: 掩码使能元素 v1[1]=0x%x，期望 0x101", ma, got)
		}
		want0, want2 := uint64(0xffff_ffff), uint64(0xffff_ffff)
		if ma {
			want0, want2 = 0x5555, 0x6666
		}
		if got := c.VecReadElem(1, 0); got != want0 {
			t.Errorf("ma=%v: v1[0]=0x%x，期望 0x%x", ma, got, want0)
		}
		if got := c.VecReadElem(1, 2); got != want2 {
			t.Errorf("ma=%v: v1[2]=0x%x，期望 0x%x", ma, got, want2)
		}
	}
}

// TestVecUnitStore 校验 vse32.v 与掩码关闭元素不写内存。
func TestVecUnitStore(t *testing.T) {
	c := newTestCore(t, encVecStore(6, 3, 10, 0, 1)) // vse32.v v3, (a0)
	c.X[10] = vecDataAddr
	vecConfig(c, 32, 1, true, true, 4)
	c.VecWriteElem(3, 0, 0xa0)
	c.VecWriteElem(3, 1, 0xa1)
	c.VecWriteElem(3, 2, 0xa2)
	c.VecWriteElem(3, 3, 0xa3)
	stepN(t, c, 1)
	for i := uint64(0); i < 4; i++ {
		got, _ := c.Bus.Load(vecDataAddr+i*4, 4)
		if got != 0xa0+i {
			t.Errorf("mem[%d]=0x%x，期望 0x%x", i, got, 0xa0+i)
		}
	}

	// 掩码形式：只写掩码使能的元素，其余保持原值。
	c2 := newTestCore(t, encVecStore(6, 3, 10, 0, 0))
	c2.X[10] = vecDataAddr
	for i := uint64(0); i < 4; i++ {
		c2.Bus.Store(vecDataAddr+i*4, 4, 0xFF00+0x100*i)
	}
	vecConfig(c2, 32, 1, true, true, 4)
	c2.VecWriteElem(3, 0, 0xb0)
	c2.VecWriteElem(3, 1, 0xb1)
	c2.VecWriteElem(3, 2, 0xb2)
	c2.VecWriteElem(3, 3, 0xb3)
	c2.VecWriteMask(2, true)
	stepN(t, c2, 1)
	for i := uint64(0); i < 4; i++ {
		got, _ := c2.Bus.Load(vecDataAddr+i*4, 4)
		want := 0xFF00 + 0x100*i
		if i == 2 {
			want = 0xb2
		}
		if got != want {
			t.Errorf("掩码 store mem[%d]=0x%x，期望 0x%x", i, got, want)
		}
	}
}

// TestVecStoreVStartAddr 校验 vstart≠0 时**地址**随元素号前移（RVV §7.4）：
// 从元素 2 续算的 vse32.v 必须从 base+2*4 写入元素 2 的值（不是从 base 写）。
func TestVecStoreVStartAddr(t *testing.T) {
	c := newTestCore(t, encVecStore(6, 3, 10, 0, 1)) // vse32.v v3, (a0)
	c.X[10] = vecDataAddr
	for i := uint64(0); i < 4; i++ {
		c.Bus.Store(vecDataAddr+i*4, 4, 0x5a5a)
	}
	vecConfig(c, 32, 1, true, true, 4)
	c.VecWriteElem(3, 0, 0xa0)
	c.VecWriteElem(3, 1, 0xa1)
	c.VecWriteElem(3, 2, 0xa2)
	c.VecWriteElem(3, 3, 0xa3)
	c.V.VStart = 2
	stepN(t, c, 1)
	for i := uint64(0); i < 4; i++ {
		got, _ := c.Bus.Load(vecDataAddr+i*4, 4)
		want := uint64(0x5a5a)
		if i >= 2 {
			want = 0xa0 + i
		}
		if got != want {
			t.Errorf("mem[%d]=0x%x，期望 0x%x（vstart 续算必须前移地址）", i, got, want)
		}
	}
	if c.V.VStart != 0 {
		t.Errorf("vstart=%d，执行完应归零", c.V.VStart)
	}
}

// TestVecLoadMisaligned 校验按 SEW 的地址对齐语义：
//   - mxstatus.MM=1（复位值，硬件拆分非对齐访存）时非对齐 load/store 合法；
//   - mxstatus.MM=0 时非对齐即 load/store address-misaligned（cause 4/6）。
func TestVecLoadMisaligned(t *testing.T) {
	// MM=1：0x80001002 处的 4 字节 load 按字节拆分，读出内存真实内容。
	c := newTestCore(t, encVecLoad(6, 1, 10, 0, 1))
	c.X[10] = vecDataAddr + 2
	c.Bus.Store(vecDataAddr+2, 4, 0x8877_6655)
	vecConfig(c, 32, 1, true, true, 1)
	stepN(t, c, 1)
	if got := c.VecReadElem(1, 0); got != 0x8877_6655 {
		t.Errorf("MM=1 非对齐 load 得到 0x%x，期望 0x8877_6655", got)
	}

	// MM=0：非对齐必须取异常。
	c = newTestCore(t, encVecLoad(6, 1, 10, 0, 1)) // vle32.v：EEW=32 → 4 字节对齐
	c.X[10] = vecDataAddr + 2
	vecConfig(c, 32, 1, true, true, 2)
	c.CSRWrite(isa.CSRMxstatus, 0)
	cause, tval := loadFault(t, c)
	if cause != isa.CauseLoadAddrMisalign {
		t.Errorf("mcause=%d，期望 %d（load address misaligned）", cause, isa.CauseLoadAddrMisalign)
	}
	if tval != vecDataAddr+2 {
		t.Errorf("mtval=0x%x，期望 0x%x", tval, vecDataAddr+2)
	}

	c2 := newTestCore(t, encVecStore(6, 3, 10, 0, 1))
	c2.X[10] = vecDataAddr + 1
	vecConfig(c2, 32, 1, true, true, 2)
	c2.CSRWrite(isa.CSRMxstatus, 0)
	cause, tval = loadFault(t, c2)
	if cause != isa.CauseStoreAddrMisalign {
		t.Errorf("mcause=%d，期望 %d（store address misaligned）", cause, isa.CauseStoreAddrMisalign)
	}
	if tval != vecDataAddr+1 {
		t.Errorf("mtval=0x%x，期望 0x%x", tval, vecDataAddr+1)
	}

	// EEW=8 的 load 不做对齐检查：奇地址合法。
	c3 := newTestCore(t, encVecLoad(0, 1, 10, 0, 1))
	c3.X[10] = vecDataAddr + 3
	c3.Bus.Store(vecDataAddr+3, 1, 0x5a)
	vecConfig(c3, 8, 1, true, true, 1)
	stepN(t, c3, 1)
	if got := c3.VecReadElem(1, 0); got != 0x5a {
		t.Errorf("v1[0]=0x%x，期望 0x5a", got)
	}
}

// TestVecLoadAccessFault 校验越界访问投递 access-fault，且 vl/vstart 停在该元素。
func TestVecLoadAccessFault(t *testing.T) {
	c := newTestCore(t, encVecLoad(6, 1, 10, 0, 1))
	c.X[10] = 0x9000_0000 // 未映射区间
	vecConfig(c, 32, 1, true, true, 4)
	cause, tval := loadFault(t, c)
	if cause != isa.CauseLoadAccessFault {
		t.Errorf("mcause=%d，期望 %d（load access fault）", cause, isa.CauseLoadAccessFault)
	}
	if tval != 0x9000_0000 {
		t.Errorf("mtval=0x%x，期望 0x9000_0000", tval)
	}
	if c.V.VL != 0 || c.V.VStart != 0 {
		t.Errorf("vl=%d vstart=%d，期望 0/0", c.V.VL, c.V.VStart)
	}

	c2 := newTestCore(t, encVecStore(6, 3, 10, 0, 1))
	c2.X[10] = 0x9000_0000
	vecConfig(c2, 32, 1, true, true, 2)
	cause, _ = loadFault(t, c2)
	if cause != isa.CauseStoreAccessFault {
		t.Errorf("mcause=%d，期望 %d（store access fault）", cause, isa.CauseStoreAccessFault)
	}
}

// TestVecLoadPreciseTrap 校验中途出错时 vl/vstart 收缩到出错元素索引。
func TestVecLoadPreciseTrap(t *testing.T) {
	c := newTestCore(t, encVecLoad(6, 1, 10, 0, 1))
	base := testBase + testSize - 8 // 元素 0、1 在 RAM 内，元素 2 越界
	c.X[10] = base
	c.Bus.Store(base, 4, 0x11)
	c.Bus.Store(base+4, 4, 0x22)
	vecConfig(c, 32, 1, true, true, 4)
	cause, tval := loadFault(t, c)

	if cause != isa.CauseLoadAccessFault {
		t.Fatalf("mcause=%d，期望 %d", cause, isa.CauseLoadAccessFault)
	}
	if tval != testBase+testSize {
		t.Errorf("mtval=0x%x，期望 0x%x", tval, testBase+testSize)
	}
	if c.V.VL != 2 || c.V.VStart != 2 {
		t.Errorf("vl=%d vstart=%d，期望 2/2（精确异常收缩）", c.V.VL, c.V.VStart)
	}
	if got := c.VecReadElem(1, 0); got != 0x11 {
		t.Errorf("v1[0]=0x%x，期望 0x11（出错前元素已写入）", got)
	}
}

// TestVecLoadFaultOnlyFirst 校验 vle32ff.v 在非首元素出错时静默截断。
func TestVecLoadFaultOnlyFirst(t *testing.T) {
	c := newTestCore(t, encVecLoad(6, 1, 10, 0x10, 1)) // vle32ff.v
	base := testBase + testSize - 8
	c.X[10] = base
	c.Bus.Store(base, 4, 0x11)
	c.Bus.Store(base+4, 4, 0x22)
	vecConfig(c, 32, 1, true, true, 4)
	stepN(t, c, 1) // 不得取异常

	if cause, _ := c.CSRRead(isa.CSRMcause); cause != 0 {
		t.Errorf("mcause=%d，期望 0（ff 静默截断）", cause)
	}
	if c.V.VL != 2 {
		t.Errorf("vl=%d，期望 2", c.V.VL)
	}
	if got := c.VecReadElem(1, 1); got != 0x22 {
		t.Errorf("v1[1]=0x%x，期望 0x22", got)
	}
	// 首元素出错仍然取异常。
	c2 := newTestCore(t, encVecLoad(6, 1, 10, 0x10, 1))
	c2.X[10] = 0x9000_0000
	vecConfig(c2, 32, 1, true, true, 4)
	cause, _ := loadFault(t, c2)
	if cause != isa.CauseLoadAccessFault {
		t.Errorf("首元素出错 mcause=%d，期望 %d", cause, isa.CauseLoadAccessFault)
	}
}

// TestVecMaskLoadStore 校验 vlm.v/vsm.v 的位序与往返一致。
func TestVecMaskLoadStore(t *testing.T) {
	c := newTestCore(t, encVecStore(0, 0, 10, 0x0b, 1)) // vsm.v v0, (a0)
	c.X[10] = vecDataAddr
	vecConfig(c, 8, 1, true, true, 10)
	for i := uint64(0); i < 10; i += 3 {
		c.VecWriteMask(i, true)
	}
	stepN(t, c, 1)

	b0, _ := c.Bus.Load(vecDataAddr, 1)
	b1, _ := c.Bus.Load(vecDataAddr+1, 1)
	// 位 0、3、6、9 → 字节 0 = 0x49，字节 1 = bit1 = 0x02。
	if b0 != 0x49 || b1 != 0x02 {
		t.Errorf("掩码字节 = 0x%x 0x%x，期望 0x49 0x02", b0, b1)
	}

	// 反向：把同一份掩码字节写进新 hart 的内存，再用 vlm.v 装回。
	c2 := newTestCore(t, encVecLoad(0, 2, 10, 0x0b, 1)) // vlm.v v2, (a0)
	c2.X[10] = vecDataAddr
	c2.Bus.Store(vecDataAddr, 1, 0x49)
	c2.Bus.Store(vecDataAddr+1, 1, 0x02)
	vecConfig(c2, 8, 1, true, true, 10)
	stepN(t, c2, 1)
	f := vecStateOf(c2)
	for i := uint64(0); i < 10; i++ {
		got := f.readBits(2, uint(i), 1) != 0
		if want := i%3 == 0; got != want {
			t.Errorf("v2 掩码位 %d=%v，期望 %v", i, got, want)
		}
	}
	// 尾部（i ≥ vl）清零。
	if f.readBits(2, 10, 1) != 0 || f.readBits(2, 15, 1) != 0 {
		t.Error("vlm.v 未把 vl 之后的掩码位清零")
	}
}

// TestVecLoadEEWNotSEW 校验 EEW≠SEW 时的 EMUL 分组（§4.4）。
func TestVecLoadEEWNotSEW(t *testing.T) {
	// SEW=32、LMUL=1 配 vle8.v：EMUL=8/32=1/4 → 单寄存器、4 个 8 位元素。
	c := newTestCore(t, encVecLoad(0, 1, 10, 0, 1))
	c.X[10] = vecDataAddr
	c.Bus.Store(vecDataAddr, 4, 0x44332211)
	vecConfig(c, 32, 1, true, true, 4)
	stepN(t, c, 1)
	limb := c.VecReg(1)[0]
	for i := 0; i < 4; i++ {
		if got := uint8(limb >> (8 * i)); got != uint8(0x11*(i+1)) {
			t.Errorf("字节 %d=0x%x，期望 0x%x", i, got, 0x11*(i+1))
		}
	}
	// 组容量(16)＞VLMAX(4)：尾元素只到 VLMAX，字节 4..7 必须保持不动。
	if got := limb >> 32; got != 0 {
		t.Errorf("v1 字节 4..7 = 0x%x，不属于尾元素，应保持 0", got)
	}

	// SEW=8、LMUL=1 配 vle64.v：EMUL=8 → 组占 v8..v15，vl=16 个 64 位元素。
	c2 := newTestCore(t, encVecLoad(7, 8, 10, 0, 1))
	c2.X[10] = vecDataAddr
	for i := uint64(0); i < 16; i++ {
		c2.Bus.Store(vecDataAddr+i*8, 8, 0x1000+i)
	}
	vecConfig(c2, 8, 1, true, true, 16)
	stepN(t, c2, 1)
	if got := c2.VecReg(8)[0]; got != 0x1000 {
		t.Errorf("v8[0]=0x%x，期望 0x1000", got)
	}
	// 第 2 个 64 位元素落在 v8 的第二个 limb。
	if got := c2.VecReg(8)[1]; got != 0x1001 {
		t.Errorf("v8 第二个 limb=0x%x，期望 0x1001", got)
	}
	// 第 3 个元素跨入 v9。
	if got := c2.VecReg(9)[0]; got != 0x1002 {
		t.Errorf("v9[0]=0x%x，期望 0x1002", got)
	}

	// 组号未按 EMUL 对齐 → 非法指令。
	c3 := newTestCore(t, encVecLoad(7, 1, 10, 0, 1)) // vle64.v v1 配 e8,m1 → EMUL=8
	c3.X[10] = vecDataAddr
	vecConfig(c3, 8, 1, true, true, 4)
	cause, _ := loadFault(t, c3)
	if cause != isa.CauseIllegalInsn {
		t.Errorf("组号未对齐 mcause=%d，期望 %d", cause, isa.CauseIllegalInsn)
	}
}
