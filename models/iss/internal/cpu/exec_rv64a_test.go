// 本文件测试 RV64A 执行器：LR/SC 的成功与失败路径、保留集失效（被打断）、
// AMO 的全部九种语义（w/d 两种宽度）、符号扩展规则以及未对齐异常。
//
// 用例以机器码铺进 RAM，经 Step 走完「编码 → 译码 → 执行」整条链路；
// 内存中的数据区位于 testBase+0x100，避免与测试程序的取指区重叠。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 8 章；R3S1 §1.2.2
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// AMO 的 funct5 编码（与 riscv-opcodes 一致）。
const (
	f5AMOAdd  uint32 = 0x00
	f5AMOSwap uint32 = 0x01
	f5LR      uint32 = 0x02
	f5SC      uint32 = 0x03
	f5AMOXor  uint32 = 0x04
	f5AMOOr   uint32 = 0x08
	f5AMOAnd  uint32 = 0x0c
	f5AMOMin  uint32 = 0x10
	f5AMOMax  uint32 = 0x14
	f5AMOMinU uint32 = 0x18
	f5AMOMaxU uint32 = 0x1c
)

// amoF3W / amoF3D 是 AMO 指令的 funct3（访问宽度编码）。
const (
	amoF3W uint32 = 2
	amoF3D uint32 = 3
)

// amoData 是 A 扩展测试的数据区基址。
const amoData uint64 = testBase + 0x100

// encAMO 编码一条 AMO/LR/SC 指令：funct5 | aq | rl | rs2 | rs1 | funct3 | rd | 0x2f。
func encAMO(f5 uint32, aq, rl bool, rd, rs1, rs2 uint8, f3 uint32) uint32 {
	w := f5 << 27
	if aq {
		w |= 1 << 26
	}
	if rl {
		w |= 1 << 25
	}
	return w | uint32(rs2)<<20 | uint32(rs1)<<15 | f3<<12 | uint32(rd)<<7 | 0x2f
}

// loadMemOrFail 从测试 RAM 读取指定宽度，失败即终止测试。
func loadMemOrFail(t *testing.T, c *Core, addr uint64, size uint) uint64 {
	t.Helper()
	v, ok := c.Bus.Load(addr, size)
	if !ok {
		t.Fatalf("读取 [0x%x, +%d) 失败", addr, size)
	}
	return v
}

// storeMemOrFail 向测试 RAM 写入指定宽度，失败即终止测试。
func storeMemOrFail(t *testing.T, c *Core, addr uint64, size uint, val uint64) {
	t.Helper()
	c.Bus.Write(addr, size, uint(val))
	if got := loadMemOrFail(t, c, addr, size); got != val&maskOf(size) {
		t.Fatalf("预置内存 [0x%x] 失败：得到 0x%x，期望 0x%x", addr, got, val)
	}
}

// maskOf 返回 size 字节宽度对应的位掩码。
func maskOf(size uint) uint64 {
	if size >= 8 {
		return ^uint64(0)
	}
	return 1<<(size*8) - 1
}

// TestLRSCDoubleWord 校验 lr.d/sc.d 的成功路径：读值、建立保留、写入、清空保留。
func TestLRSCDoubleWord(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D), // lr.d  a0, (a1)
		encAMO(f5SC, false, false, 6, 1, 2, amoF3D), // sc.d  a1, a2, (a1)
	)
	const oldVal = uint64(0xDEAD_BEEF_CAFE_BABE)
	const newVal = uint64(0x1122_3344_5566_7788)
	c.X[1] = amoData
	c.X[2] = newVal
	storeMemOrFail(t, c, amoData, 8, oldVal)

	if err := c.Step(); err != nil {
		t.Fatalf("lr.d 执行失败: %v", err)
	}
	if got := c.X[5]; got != oldVal {
		t.Errorf("lr.d rd=0x%016x，期望 0x%016x", got, oldVal)
	}
	if c.Reservation != amoData {
		t.Errorf("lr.d 后 Reservation=0x%x，期望 0x%x", c.Reservation, amoData)
	}

	if err := c.Step(); err != nil {
		t.Fatalf("sc.d 执行失败: %v", err)
	}
	if got := c.X[6]; got != 0 {
		t.Errorf("sc.d 成功时 rd=%d，期望 0", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != newVal {
		t.Errorf("sc.d 后内存=0x%016x，期望 0x%016x", got, newVal)
	}
	if c.Reservation != 0 {
		t.Errorf("sc.d 后 Reservation=0x%x，期望清空", c.Reservation)
	}
}

// TestLRSCWord 校验 .w 宽度：lr.w 符号扩展读值，sc.w 只写低 32 位。
func TestLRSCWord(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3W), // lr.w  a0, (a1)
		encAMO(f5SC, false, false, 6, 1, 2, amoF3W), // sc.w  a1, a2, (a1)
	)
	const upper = uint64(0xAABB_CCDD) << 32
	c.X[1] = amoData
	c.X[2] = 0xFFFF_0000
	storeMemOrFail(t, c, amoData, 8, upper|0x8000_0000)

	if err := c.Step(); err != nil {
		t.Fatalf("lr.w 执行失败: %v", err)
	}
	if got, want := c.X[5], uint64(0xFFFF_FFFF_8000_0000); got != want {
		t.Errorf("lr.w rd=0x%016x，期望 0x%016x（符号扩展）", got, want)
	}

	if err := c.Step(); err != nil {
		t.Fatalf("sc.w 执行失败: %v", err)
	}
	if got := c.X[6]; got != 0 {
		t.Errorf("sc.w 成功时 rd=%d，期望 0", got)
	}
	if got, want := loadMemOrFail(t, c, amoData, 8), upper|0xFFFF_0000; got != want {
		t.Errorf("sc.w 后内存=0x%016x，期望 0x%016x（仅低 32 位被写）", got, want)
	}
}

// TestSCFailsWithoutReservation 校验没有 LR 建立保留时 SC 必然失败且不访存。
func TestSCFailsWithoutReservation(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5SC, false, false, 6, 1, 2, amoF3D), // sc.d a1, a2, (a1)
	)
	c.X[1] = amoData
	c.X[2] = ^uint64(0)
	storeMemOrFail(t, c, amoData, 8, 0x1234)

	if err := c.Step(); err != nil {
		t.Fatalf("sc.d 执行失败: %v", err)
	}
	if got := c.X[6]; got != 1 {
		t.Errorf("无保留时 sc.d rd=%d，期望 1", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x1234 {
		t.Errorf("失败的 sc.d 改写了内存：0x%x", got)
	}
}

// TestReservationReplacedBySecondLR 校验第二次 LR 覆盖保留地址（保留集只记一个地址）。
func TestReservationReplacedBySecondLR(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D), // lr.d a0, (a1)
		encAMO(f5LR, false, false, 6, 3, 0, amoF3D), // lr.d a1, (a3)
		encAMO(f5SC, false, false, 7, 1, 2, amoF3D), // sc.d a2, a2, (a1) → rd=x7
	)
	c.X[1] = amoData
	c.X[3] = amoData + 8
	c.X[2] = 0x77
	storeMemOrFail(t, c, amoData, 8, 0x11)
	storeMemOrFail(t, c, amoData+8, 8, 0x22)

	stepN(t, c, 3)

	if got := c.X[7]; got != 1 {
		t.Errorf("旧地址上的 sc.d rd=%d，期望 1（保留已被第二次 LR 覆盖）", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x11 {
		t.Errorf("失败的 sc.d 改写了旧地址：0x%x", got)
	}
}

// TestSCSucceedsOnlyOnce 校验成功的 SC 会清空保留，后续 SC 必须失败。
func TestSCSucceedsOnlyOnce(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D), // lr.d a0, (a1)
		encAMO(f5SC, false, false, 6, 1, 2, amoF3D), // sc.d a1, a2, (a1)
		encAMO(f5SC, false, false, 7, 1, 2, amoF3D), // sc.d a2, a2, (a1) → 第二次必须失败
	)
	c.X[1] = amoData
	c.X[2] = 0x99
	storeMemOrFail(t, c, amoData, 8, 0x11)

	stepN(t, c, 3)

	if got := c.X[6]; got != 0 {
		t.Errorf("第一次 sc.d rd=%d，期望 0", got)
	}
	if got := c.X[7]; got != 1 {
		t.Errorf("第二次 sc.d rd=%d，期望 1（保留已清空）", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x99 {
		t.Errorf("内存=0x%x，期望 0x99（只有第一次 SC 写入）", got)
	}
}

// TestSCWrongAddressFails 校验 SC 地址与保留地址不匹配时失败，并清空保留。
func TestSCWrongAddressFails(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D), // lr.d a0, (a1)
		encAMO(f5SC, false, false, 6, 3, 2, amoF3D), // sc.d a1, a2, (a3) → rd=x6
	)
	c.X[1] = amoData
	c.X[3] = amoData + 8
	c.X[2] = 0x55
	storeMemOrFail(t, c, amoData, 8, 0x11)
	storeMemOrFail(t, c, amoData+8, 8, 0x22)

	stepN(t, c, 2)

	if got := c.X[6]; got != 1 {
		t.Errorf("地址不匹配时 sc.d rd=%d，期望 1", got)
	}
	if got := loadMemOrFail(t, c, amoData+8, 8); got != 0x22 {
		t.Errorf("失败的 sc.d 改写了目标地址：0x%x", got)
	}
	if c.Reservation != 0 {
		t.Errorf("失败的 sc.d 未清空 Reservation：0x%x", c.Reservation)
	}
}

// TestSCInterruptedByAMO 校验同 hart 对保留地址的原子写使保留失效（被打断）。
//
// 时序：lr.d 建立保留 → 同地址 amoadd.d 写入 → sc.d 必须失败。
func TestSCInterruptedByAMO(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D),     // lr.d      a0, (a1)
		encAMO(f5AMOAdd, false, false, 7, 1, 2, amoF3D), // amoadd.d a2, a2, (a1) → rd=x7
		encAMO(f5SC, false, false, 6, 1, 2, amoF3D),     // sc.d      a1, a2, (a1)
	)
	c.X[1] = amoData
	c.X[2] = 0x100
	storeMemOrFail(t, c, amoData, 8, 0x200)

	stepN(t, c, 2)
	if got := c.X[7]; got != 0x200 {
		t.Errorf("amoadd.d rd=0x%x，期望旧值 0x200", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x300 {
		t.Errorf("amoadd.d 后内存=0x%x，期望 0x300", got)
	}
	if c.Reservation != 0 {
		t.Errorf("AMO 之后 Reservation=0x%x，期望清零", c.Reservation)
	}

	if err := c.Step(); err != nil {
		t.Fatalf("sc.d 执行失败: %v", err)
	}
	if got := c.X[6]; got != 1 {
		t.Errorf("被 AMO 打断后 sc.d rd=%d，期望 1（失败）", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x300 {
		t.Errorf("失败的 sc.d 改写了内存：0x%x", got)
	}
}

// TestAMOAllOps 校验两种宽度下九种 AMO 语义、写回旧值与 .w 的符号扩展。
func TestAMOAllOps(t *testing.T) {
	type tc struct {
		name    string
		f5      uint32
		f3      uint32
		size    uint
		init    uint64 // 初始内存（.w 只用低 32 位）
		operand uint64 // rs2
		wantMem uint64 // 期望内存（.w 只用低 32 位）
		wantRd  uint64 // 期望 rd（.w 为符号扩展后的 64 位值）
	}
	// upper 用于验证 .w 指令不会破坏高 32 位。
	const upper = uint64(0xAABB_CCDD) << 32
	cases := []tc{
		// ── .d ──
		{"amoswap.d", f5AMOSwap, amoF3D, 8, 0x0123_4567_89AB_CDEF, 0x1111_2222_3333_4444,
			0x1111_2222_3333_4444, 0x0123_4567_89AB_CDEF},
		{"amoadd.d", f5AMOAdd, amoF3D, 8, 5, 7, 12, 5},
		{"amoadd.d wrap", f5AMOAdd, amoF3D, 8, ^uint64(0), 1, 0, ^uint64(0)},
		{"amoxor.d", f5AMOXor, amoF3D, 8, 0xF0F0_F0F0_F0F0_F0F0, 0x0FF0_0FF0_0FF0_0FF0,
			0xFF00_FF00_FF00_FF00, 0xF0F0_F0F0_F0F0_F0F0},
		{"amoand.d", f5AMOAnd, amoF3D, 8, 0xF0F0_F0F0_F0F0_F0F0, 0x0FF0_0FF0_0FF0_0FF0,
			0x00F0_00F0_00F0_00F0, 0xF0F0_F0F0_F0F0_F0F0},
		{"amoor.d", f5AMOOr, amoF3D, 8, 0xF0F0_F0F0_F0F0_F0F0, 0x0FF0_0FF0_0FF0_0FF0,
			0xFFF0_FFF0_FFF0_FFF0, 0xF0F0_F0F0_F0F0_F0F0},
		{"amomin.d", f5AMOMin, amoF3D, 8, u64i(-5), 3, u64i(-5), u64i(-5)},
		{"amomax.d", f5AMOMax, amoF3D, 8, u64i(-5), 3, 3, u64i(-5)},
		{"amominu.d", f5AMOMinU, amoF3D, 8, ^uint64(0), 1, 1, ^uint64(0)},
		{"amomaxu.d", f5AMOMaxU, amoF3D, 8, ^uint64(0), 1, ^uint64(0), ^uint64(0)},

		// ── .w ──
		{"amoswap.w", f5AMOSwap, amoF3W, 4, 0xFFFF_8000, 7, 7, 0xFFFF_FFFF_FFFF_8000},
		{"amoadd.w", f5AMOAdd, amoF3W, 4, 0x7FFF_FFFF, 1, 0x8000_0000, 0x7FFF_FFFF},
		{"amoadd.w wrap", f5AMOAdd, amoF3W, 4, 0xFFFF_FFFF, 1, 0, 0xFFFF_FFFF_FFFF_FFFF},
		{"amoxor.w", f5AMOXor, amoF3W, 4, 0xF0F0_F0F0, 0x0FF0_0FF0, 0xFF00_FF00,
			0xFFFF_FFFF_F0F0_F0F0},
		{"amoand.w", f5AMOAnd, amoF3W, 4, 0xF0F0_F0F0, 0x0FF0_0FF0, 0x00F0_00F0,
			0xFFFF_FFFF_F0F0_F0F0},
		{"amoor.w", f5AMOOr, amoF3W, 4, 0xF0F0_F0F0, 0x0FF0_0FF0, 0xFFF0_FFF0,
			0xFFFF_FFFF_F0F0_F0F0},
		{"amomin.w", f5AMOMin, amoF3W, 4, 0x8000_0000, 1, 0x8000_0000, 0xFFFF_FFFF_8000_0000},
		{"amomax.w", f5AMOMax, amoF3W, 4, 0x8000_0000, 1, 1, 0xFFFF_FFFF_8000_0000},
		{"amominu.w", f5AMOMinU, amoF3W, 4, 0xFFFF_FFFF, 1, 1, 0xFFFF_FFFF_FFFF_FFFF},
		{"amomaxu.w", f5AMOMaxU, amoF3W, 4, 0xFFFF_FFFF, 1, 0xFFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			// rd=x5, rs1=x1(地址), rs2=x2(操作数)
			word := encAMO(tc.f5, false, false, 5, 1, 2, tc.f3)
			c := newTestCore(t, word)
			c.X[1] = amoData
			c.X[2] = tc.operand
			initVal := tc.init
			if tc.size == 4 {
				// .w 用例在数据上方放标记位，用于验证高 32 位不被破坏。
				initVal = upper | (tc.init & 0xFFFF_FFFF)
			}
			storeMemOrFail(t, c, amoData, 8, initVal)

			stepN(t, c, 1)

			if got := c.X[5]; got != tc.wantRd {
				t.Errorf("rd=0x%016x，期望 0x%016x（旧值%s）", got, tc.wantRd,
					map[bool]string{true: "符号扩展", false: ""}[tc.size == 4])
			}
			want := upper
			if tc.size == 4 {
				want |= tc.wantMem & 0xFFFF_FFFF
			} else {
				want = tc.wantMem
			}
			if got := loadMemOrFail(t, c, amoData, 8); got != want {
				t.Errorf("内存=0x%016x，期望 0x%016x", got, want)
			}
		})
	}
}

// TestAMOAqRlHints 校验 aq/rl 位不影响单 hart 的架构结果（只作排序提示）。
func TestAMOAqRlHints(t *testing.T) {
	word := encAMO(f5AMOAdd, true, true, 5, 1, 2, amoF3D) // amoadd.d aq=1 rl=1
	c := newTestCore(t, word)
	c.X[1] = amoData
	c.X[2] = 9
	storeMemOrFail(t, c, amoData, 8, 4)

	stepN(t, c, 1)

	if got := c.X[5]; got != 4 {
		t.Errorf("rd=0x%x，期望旧值 4", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 13 {
		t.Errorf("内存=0x%x，期望 13", got)
	}
}

// TestAtomicMisalignedTraps 校验 LR/SC/AMO 的未对齐异常 cause 与 tval。
//
// 规则：LR → load 地址未对齐（4）；SC/AMO → store/AMO 地址未对齐（6）。
func TestAtomicMisalignedTraps(t *testing.T) {
	cases := []struct {
		name  string
		word  uint32
		addr  uint64
		cause uint64
	}{
		{"lr.w 半字对齐", encAMO(f5LR, false, false, 5, 1, 0, amoF3W), amoData + 2, isa.CauseLoadAddrMisalign},
		{"lr.d 半字对齐", encAMO(f5LR, false, false, 5, 1, 0, amoF3D), amoData + 4, isa.CauseLoadAddrMisalign},
		{"sc.w 半字对齐", encAMO(f5SC, false, false, 5, 1, 2, amoF3W), amoData + 2, isa.CauseStoreAddrMisalign},
		{"sc.d 半字对齐", encAMO(f5SC, false, false, 5, 1, 2, amoF3D), amoData + 4, isa.CauseStoreAddrMisalign},
		{"amoadd.d 字节偏移", encAMO(f5AMOAdd, false, false, 5, 1, 2, amoF3D), amoData + 1, isa.CauseStoreAddrMisalign},
		{"amoswap.w 非字对齐", encAMO(f5AMOSwap, false, false, 5, 1, 2, amoF3W), amoData + 6, isa.CauseStoreAddrMisalign},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newTestCore(t, tc.word)
			c.X[1] = tc.addr
			c.X[2] = 0x55
			c.X[5] = 0xDEAD_BEEF // 哨兵：异常时 rd 不得被写
			storeMemOrFail(t, c, amoData, 8, 0x1122_3344_5566_7788)

			// 同步异常对 ISS 而言是正常退休路径（Step 返回 nil，PC 转向 mtvec）。
			stepN(t, c, 1)

			if got := c.CSR.Val[isa.CSRMcause]; got != tc.cause {
				t.Errorf("mcause=%d，期望 %d", got, tc.cause)
			}
			if got := c.CSR.Val[isa.CSRMtval]; got != tc.addr {
				t.Errorf("mtval=0x%x，期望 0x%x", got, tc.addr)
			}
			if got := c.X[5]; got != 0xDEAD_BEEF {
				t.Errorf("异常时 rd 被改写为 0x%x", got)
			}
			if got := loadMemOrFail(t, c, amoData, 8); got != 0x1122_3344_5566_7788 {
				t.Errorf("异常时内存被改写为 0x%x", got)
			}
			if c.Reservation != 0 {
				t.Errorf("异常路径建立了保留：0x%x", c.Reservation)
			}
		})
	}
}

// TestSCSubsetRuleWordLRDoubleSC 校验 LR.W→SC.D 必失败：SC 要写的 8 B 不是
// 4 B 保留集的子集（Unpriv 2.1 §8.2），且失败路径不写内存。
func TestSCSubsetRuleWordLRDoubleSC(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3W), // lr.w a0, (a1)
		encAMO(f5SC, false, false, 6, 1, 2, amoF3D), // sc.d x6, a2, (a1)
	)
	c.X[1] = amoData
	c.X[2] = 0xFFFF_FFFF_FFFF_FFFF
	storeMemOrFail(t, c, amoData, 8, 0x1122_3344_5566_7788)

	stepN(t, c, 2)

	if got := c.X[5]; got != 0x0000_0000_5566_7788 {
		t.Errorf("lr.w rd=0x%x，期望符号扩展后的 0x55667788", got)
	}
	if got := c.X[6]; got != 1 {
		t.Errorf("lr.w→sc.d rd=%d，期望 1（写区间不是保留集子集）", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x1122_3344_5566_7788 {
		t.Errorf("失败的 sc.d 改写了内存：0x%x", got)
	}
}

// TestSCSubsetRuleDoubleLRWordSC 校验 LR.D→SC.W 成功：SC 的 4 B 是 8 B 保留集
// 的子集，且只写低 32 位。
func TestSCSubsetRuleDoubleLRWordSC(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D), // lr.d a0, (a1)
		encAMO(f5SC, false, false, 6, 1, 2, amoF3W), // sc.w x6, a2, (a1)
	)
	c.X[1] = amoData
	c.X[2] = 0xAABB_CCDD
	storeMemOrFail(t, c, amoData, 8, 0x1122_3344_5566_7788)

	stepN(t, c, 2)

	if got := c.X[6]; got != 0 {
		t.Errorf("lr.d→sc.w rd=%d，期望 0（4 B 是 8 B 保留集的子集）", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x1122_3344_AABB_CCDD {
		t.Errorf("sc.w 后内存=0x%x，期望只改低 32 位", got)
	}
}

// TestSCInterruptedByPlainStore 校验同 hart 的普通 store 写到保留区间后，
// 保留失效、随后同地址 SC 必失败（as-built RTL 的 clearReservationOnStore）。
func TestSCInterruptedByPlainStore(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D), // lr.d a0, (a1)
		encStore(3, 1, 2, 0),                        // sd   a2, 0(a1)
		encAMO(f5SC, false, false, 6, 1, 2, amoF3D), // sc.d x6, a2, (a1)
	)
	c.X[1] = amoData
	c.X[2] = 0x3333
	storeMemOrFail(t, c, amoData, 8, 0x1111)

	stepN(t, c, 2)
	if c.Reservation != 0 {
		t.Errorf("普通 store 之后 Reservation=0x%x，期望清零", c.Reservation)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x3333 {
		t.Errorf("普通 store 后内存=0x%x，期望 0x3333", got)
	}

	if err := c.Step(); err != nil {
		t.Fatalf("sc.d 执行失败: %v", err)
	}
	if got := c.X[6]; got != 1 {
		t.Errorf("被普通 store 打断后 sc.d rd=%d，期望 1", got)
	}
	if got := loadMemOrFail(t, c, amoData, 8); got != 0x3333 {
		t.Errorf("失败的 sc.d 改写了内存：0x%x", got)
	}
}

// TestTrapInvalidatesReservation 校验取异常即清空保留（as-built RTL 的 i_rsv_clr）。
func TestTrapInvalidatesReservation(t *testing.T) {
	c := newTestCore(t,
		encAMO(f5LR, false, false, 5, 1, 0, amoF3D), // lr.d a0, (a1)
	)
	c.X[1] = amoData
	storeMemOrFail(t, c, amoData, 8, 0x42)

	stepN(t, c, 1)
	if c.Reservation != amoData || c.ReservationSize != 8 {
		t.Fatalf("lr.d 后 Reservation=0x%x/%d，期望 0x%x/8",
			c.Reservation, c.ReservationSize, amoData)
	}

	_ = c.Trap(isa.CauseBreakpoint, 0) // 直接投递一次异常（模拟 trap 入口）
	if c.Reservation != 0 || c.ReservationSize != 0 {
		t.Errorf("取异常后 Reservation=0x%x/%d，期望清零", c.Reservation, c.ReservationSize)
	}
}

// TestAtomicHandlersCoverRV64A 确认 A 扩展 22 条指令全部注册。
func TestAtomicHandlersCoverRV64A(t *testing.T) {
	names := append([]string{"lr.w", "lr.d", "sc.w", "sc.d"}, func() (ns []string) {
		for _, e := range amoTable {
			ns = append(ns, e.name)
		}
		return ns
	}()...)
	if len(names) != 22 {
		t.Fatalf("A 扩展指令数=%d，期望 22", len(names))
	}
	for _, n := range names {
		if handlerFor(n) == nil {
			t.Errorf("A 扩展指令 %q 缺少执行器", n)
		}
	}
}
