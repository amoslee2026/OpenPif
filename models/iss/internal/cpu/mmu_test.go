// 本文件测试 MMU：Sv39 三级 / Sv48 四级翻译、非规范地址、超页对齐、
// PTE 权限（XWR/U + SUM/MXR）、A/D 硬件置位（A-48）、Svnapot 64 KiB（A-47）、
// Svpbmt 门控、MPRV、PA40 截断（A-45），以及 Core 级包装（MemLoad/MemStore/
// FetchWord/FetchFault）的异常投递。
//
// 页表在测试 RAM 内现场构造：RAM 从 0x8000_0000 起 4 MiB，
// 页表页从 +0x10_0000 起按需分配，被映射的数据页也在 RAM 内。
//
// @spec-ref spec/ip/memory_model.md §3.1–§3.6；R3S1 表 6.3/6.4/6.5；
// spec/design/assumptions.md#A-45、#A-47、#A-48
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
	"openpif/iss/internal/mem"
)

const (
	mmuTestBase uint64 = 0x8000_0000 // 测试 RAM 基址（与 core_test 的 testBase 一致）
	mmuTestSize uint64 = 1 << 22     // 4 MiB

	mmuRootPA  uint64 = mmuTestBase + 0x0010_0000 // 页表页分配起点
	mmuDataPA  uint64 = mmuTestBase + 0x0001_8000 // 被映射的 4 KiB 数据页
	mmuData2PA uint64 = mmuTestBase + 0x0002_0000 // 64 KiB 对齐：Svnapot 用
)

// newMMUTestCore 构造一个挂接了 MMU+PMP 的 hart（RAM 4 MiB）。
func newMMUTestCore(t *testing.T, cfg MMUConfig) (*Core, *MMU) {
	t.Helper()
	bus := mem.NewBus()
	if ram := bus.AddRAM(mmuTestBase, mmuTestSize); ram.Size != mmuTestSize {
		t.Fatalf("RAM 分配失败：期望 %d，实际 %d", mmuTestSize, ram.Size)
	}
	cc := DefaultConfig()
	cc.BootPC = mmuTestBase
	c := New(cc, bus, nil)
	m := AttachMMUWith(c, cfg, DefaultPMPConfig())
	allowTestRAM(t, c) // 让 S 模式能访问测试 RAM（PMP 由 pmp_test.go 专测）
	return c, m
}

// mkPTE 把物理地址与标志位拼成 PTE（PPN 位于 bits[53:10]）。
func mkPTE(pa, flags uint64) uint64 { return (pa>>12)<<ptePPNShift | flags }

// writePTE / readPTE 直接读写页表页。
func writePTE(t *testing.T, c *Core, addr, pte uint64) {
	t.Helper()
	if !c.Bus.Store(addr, 8, pte) {
		t.Fatalf("写 PTE 失败：%#x", addr)
	}
}

func readPTE(t *testing.T, c *Core, addr uint64) uint64 {
	t.Helper()
	v, ok := c.Bus.Load(addr, 8)
	if !ok {
		t.Fatalf("读 PTE 失败：%#x", addr)
	}
	return v
}

// setSatp 把 satp 设成 (mode, rootPA)。
func setSatp(t *testing.T, c *Core, mode SatpMode, rootPA uint64) {
	t.Helper()
	if !c.CSRWrite(isa.CSRSatp, SatpValue(mode, 0, rootPA>>12)) {
		t.Fatalf("写 satp 失败")
	}
}

// satpModeForLevels 把页表级数映射到 satp.MODE。
func satpModeForLevels(levels int) SatpMode {
	if levels == 4 {
		return SatpSv48
	}
	return SatpSv39
}

// ptBuilder 按需在测试 RAM 内分配页表页并建立映射。
type ptBuilder struct {
	t    *testing.T
	c    *Core
	next uint64
}

// newPTBuilder 创建构造器；页表页从 mmuRootPA 起分配。
func newPTBuilder(t *testing.T, c *Core) *ptBuilder {
	t.Helper()
	return &ptBuilder{t: t, c: c, next: mmuRootPA}
}

// alloc 分配一个 4 KiB 页表页。
func (b *ptBuilder) alloc() uint64 {
	pa := b.next
	b.next += 4096
	if b.next > mmuTestBase+mmuTestSize {
		b.t.Fatalf("页表页分配越界：%#x", pa)
	}
	return pa
}

// root 建立 levels 级页表的根并设置 satp。
func (b *ptBuilder) root(levels int) uint64 {
	root := b.alloc()
	setSatp(b.t, b.c, satpModeForLevels(levels), root)
	return root
}

// leaf 把 vaddr 对应的第 level 级表项写成叶子 PTE。
func (b *ptBuilder) leaf(levels int, root, vaddr uint64, level int, leafPTE uint64) {
	tbl := root
	for i := levels - 1; i > level; i-- {
		vpn := (vaddr >> (12 + 9*uint(i))) & 0x1ff
		next := readPTE(b.t, b.c, tbl+vpn*8)
		if next == 0 {
			np := b.alloc()
			writePTE(b.t, b.c, tbl+vpn*8, mkPTE(np, pteV))
			tbl = np
			continue
		}
		tbl = ptePPN(next) << 12
	}
	vpn := (vaddr >> (12 + 9*uint(level))) & 0x1ff
	writePTE(b.t, b.c, tbl+vpn*8, leafPTE)
}

// page 建立 4 KiB 叶映射。
func (b *ptBuilder) page(levels int, root, vaddr, pa, flags uint64) {
	b.leaf(levels, root, vaddr, 0, mkPTE(pa, flags))
}

// napot 建立 64 KiB NAPOT 映射：Svnapot 要求覆盖该 64 KiB 区间的 16 个
// 最低级表项内容相同（硬件按 VPN[0] 取表项，再按 napot 位扩到 64 KiB）。
func (b *ptBuilder) napot(levels int, root, vaddr uint64, leafPTE uint64) {
	// 先用一次普通 leaf 写入把中间级表项建好。
	b.leaf(levels, root, vaddr, 0, leafPTE)
	tbl := root
	for i := levels - 1; i > 0; i-- {
		vpn := (vaddr >> (12 + 9*uint(i))) & 0x1ff
		tbl = ptePPN(readPTE(b.t, b.c, tbl+vpn*8)) << 12
	}
	groupVPN := (vaddr >> 12) & 0x1f0 // VPN[0] 的 64 KiB 组基址（16 项对齐）
	for v := range 16 {
		writePTE(b.t, b.c, tbl+(groupVPN|uint64(v))*8, leafPTE)
	}
}

// TestMMUSv39ThreeLevel 校验三级走查、地址合成、页尺寸与 A/D 硬件置位（A-48）。
func TestMMUSv39ThreeLevel(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS

	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000
	b.page(3, root, va, mmuDataPA, pteV|pteR|pteW|pteX)

	tr, fa := m.Translate(va+0x123, AccessLoad, 4)
	if fa != nil {
		t.Fatalf("Sv39 翻译失败：%v", fa)
	}
	if tr.PAddr != mmuDataPA+0x123 {
		t.Errorf("PA=%#x，期望 %#x", tr.PAddr, mmuDataPA+0x123)
	}
	if tr.PageSize != 4096 {
		t.Errorf("PageSize=%d，期望 4096", tr.PageSize)
	}
	if tr.PTE&pteA != 0 {
		t.Error("走查前的 PTE 副本不应含 A 位")
	}
	// A-48：load 只置 A，不置 D。
	leaf := readPTE(t, c, tr.PTEAddr)
	if leaf&pteA == 0 {
		t.Error("load 后 PTE.A 应由硬件置位")
	}
	if leaf&pteD != 0 {
		t.Error("load 不应置 PTE.D")
	}
	if m.PTEUpdates() == 0 {
		t.Error("应记录过一次 A/D 硬件回写")
	}

	// store：A 已置位，只需补 D。
	if fa := m.Store(va+0x40, 8, 0xdead_beef); fa != nil {
		t.Fatalf("store 失败：%v", fa)
	}
	if readPTE(t, c, tr.PTEAddr)&pteD == 0 {
		t.Error("store 后 PTE.D 应由硬件置位")
	}
	if v, fa := m.Load(va+0x40, 8); fa != nil || v != 0xdead_beef {
		t.Errorf("回读 %#x（fault=%v），期望 0xdeadbeef", v, fa)
	}
}

// TestMMUSv48FourLevel 校验四级走查：VPN[3] 非零的地址也能正确翻译。
func TestMMUSv48FourLevel(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS

	b := newPTBuilder(t, c)
	root := b.root(4)
	const va = 0x0000_0100_0000_0000 // VPN[3]=2
	if got := (va >> 39) & 0x1ff; got != 2 {
		t.Fatalf("测试地址的 VPN[3]=%d，期望 2", got)
	}
	b.page(4, root, va, mmuDataPA, pteV|pteR|pteW)

	tr, fa := m.Translate(va+0x888, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("Sv48 翻译失败：%v", fa)
	}
	if tr.PAddr != mmuDataPA+0x888 {
		t.Errorf("PA=%#x，期望 %#x", tr.PAddr, mmuDataPA+0x888)
	}

	// 同一 satp（Sv48）下 48 位非规范地址（bit47=1 但高 16 位为 0）→ 页错误。
	bad := uint64(0x0000_8000_0000_0000)
	if _, fa := m.Translate(bad, AccessLoad, 4); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("非规范地址应产生 load page fault，实际 %v", fa)
	}
}

// TestMMUNonCanonical 校验 Sv39 高位符号扩展检查与各访问类型的页错误 cause。
func TestMMUNonCanonical(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	b.root(3)

	bad := uint64(1) << 39 // bit39=1 但高 25 位为 0 → 非规范
	cases := []struct {
		acc   AccessType
		cause uint64
	}{
		{AccessFetch, isa.CauseInsnPageFault},
		{AccessLoad, isa.CauseLoadPageFault},
		{AccessStore, isa.CauseStorePageFault},
	}
	for _, tc := range cases {
		_, fa := m.Translate(bad, tc.acc, 4)
		if fa == nil {
			t.Fatalf("%v：期望页错误", tc.acc)
		}
		if fa.Cause != tc.cause || fa.Tval != bad {
			t.Errorf("%v：cause=%d tval=%#x，期望 cause=%d tval=%#x",
				tc.acc, fa.Cause, fa.Tval, tc.cause, bad)
		}
	}
}

// TestMMUSuperpageAlignment 校验超页 PPN 对齐检查与超页地址合成。
func TestMMUSuperpageAlignment(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4020_0000 // VPN[1]=1

	// 非对齐的 2 MiB 叶：ppn 低 9 位非 0 → 页错误。
	b.leaf(3, root, va, 1, mkPTE(mmuDataPA, pteV|pteR))
	if _, fa := m.Translate(va+0x1000, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("未对齐的 2 MiB 超页应产生页错误，实际 %v", fa)
	}

	// 对齐的 2 MiB 叶（PA 2 MiB 对齐）→ 正常映射。
	b.leaf(3, root, va, 1, mkPTE(mmuTestBase, pteV|pteR|pteW))
	tr, fa := m.Translate(va+0x1_2345, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("对齐超页翻译失败：%v", fa)
	}
	if tr.PAddr != mmuTestBase+0x1_2345 {
		t.Errorf("超页 PA=%#x，期望 %#x", tr.PAddr, mmuTestBase+0x1_2345)
	}
	if tr.PageSize != 2<<20 {
		t.Errorf("PageSize=%d，期望 %d", tr.PageSize, 2<<20)
	}
}

// TestMMUPermissions 校验 XWR/U 权限矩阵与 SUM/MXR 的影响。
func TestMMUPermissions(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000
	b.page(3, root, va, mmuDataPA, pteV|pteX) // 仅可执行

	// X-only：取指通过；load 在 MXR=0 时页错误。
	if _, fa := m.Translate(va, AccessFetch, 4); fa != nil {
		t.Errorf("X-only 页取指应通过，实际 %v", fa)
	}
	if _, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("X-only 页 MXR=0 的 load 应页错误，实际 %v", fa)
	}
	c.CSRWrite(isa.CSRMstatus, isa.MstatusMXR)
	if _, fa := m.Translate(va, AccessLoad, 8); fa != nil {
		t.Errorf("MXR=1 时 X-only 页 load 应通过，实际 %v", fa)
	}
	// MXR 不放宽 store。
	if _, fa := m.Translate(va, AccessStore, 8); fa == nil || fa.Cause != isa.CauseStorePageFault {
		t.Errorf("X-only 页 store 应页错误，实际 %v", fa)
	}

	// R-only：取指页错误。
	b.page(3, root, va, mmuDataPA, pteV|pteR)
	if _, fa := m.Translate(va, AccessFetch, 4); fa == nil || fa.Cause != isa.CauseInsnPageFault {
		t.Errorf("R-only 页取指应页错误，实际 %v", fa)
	}

	// U 页在 S 模式：SUM=0 拒绝，SUM=1 允许数据访问但不允许取指。
	b.page(3, root, va, mmuDataPA, pteV|pteR|pteX|pteU)
	c.CSRWrite(isa.CSRMstatus, isa.MstatusMXR) // 清 SUM
	if _, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("S 模式 SUM=0 访问 U 页应页错误，实际 %v", fa)
	}
	c.CSRWrite(isa.CSRMstatus, isa.MstatusSUM)
	if _, fa := m.Translate(va, AccessLoad, 8); fa != nil {
		t.Errorf("S 模式 SUM=1 访问 U 页应通过，实际 %v", fa)
	}
	if _, fa := m.Translate(va, AccessFetch, 4); fa == nil || fa.Cause != isa.CauseInsnPageFault {
		t.Errorf("SUM 不放宽取指：U 页取指应页错误，实际 %v", fa)
	}

	// U 模式：非 U 页拒绝，U 页允许。
	b.page(3, root, va, mmuDataPA, pteV|pteR)
	c.Priv = PrivU
	if _, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("U 模式访问非 U 页应页错误，实际 %v", fa)
	}
	b.page(3, root, va, mmuDataPA, pteV|pteR|pteU)
	if _, fa := m.Translate(va, AccessLoad, 8); fa != nil {
		t.Errorf("U 模式访问 U 页应通过，实际 %v", fa)
	}
}

// TestMMUNapot64K 校验 Svnapot（A-47）：64 KiB 表项的地址合成与保留组合。
func TestMMUNapot64K(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000

	// 64 KiB 区间基址 mmuData2PA；PTE 的 ppn[0] 低 4 位必须是 0b1000。
	basePPN := mmuData2PA >> 12
	napotPTE := (basePPN|1<<(svNapot64KBits-1))<<ptePPNShift | pteV | pteR | pteN
	b.napot(3, root, va, napotPTE)

	tr, fa := m.Translate(va+0x2abc, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("Svnapot 翻译失败：%v", fa)
	}
	if !tr.Napot || tr.PageSize != 64<<10 {
		t.Errorf("Napot=%v PageSize=%d，期望 true/65536", tr.Napot, tr.PageSize)
	}
	if tr.PAddr != mmuData2PA+0x2abc {
		t.Errorf("NAPOT PA=%#x，期望 %#x", tr.PAddr, mmuData2PA+0x2abc)
	}
	// 区间最后一字节也命中。
	if _, fa := m.Translate(va+0xffff, AccessLoad, 1); fa != nil {
		t.Errorf("64 KiB 区间末字节应命中，实际 %v", fa)
	}

	// 非标准 PPN 组合（低 4 位不是 0b1000）→ 页错误、表项无效。
	badPPN := (mmuData2PA >> 12) | 0b0100
	b.napot(3, root, va, badPPN<<ptePPNShift|pteV|pteR|pteN)
	if _, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("非标准 NAPOT PPN 应页错误，实际 %v", fa)
	}

	// 非最低级的 N=1 也是保留组合 → 页错误。
	b.leaf(3, root, va, 1, ((mmuTestBase>>12)|1<<(svNapot64KBits-1))<<ptePPNShift|pteV|pteR|pteN)
	if _, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("非最低级的 N=1 应页错误，实际 %v", fa)
	}
}

// TestMMUXtMTCompat 校验 A-220：厂商 A 遗留内存类型编码（bits[62:60]≠0）里
// bit63 是遗留位、不算 Svnapot 的 N 位，这类表项按普通 4 KiB 叶子翻译。
func TestMMUXtMTCompat(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000

	// PPN[3:0]=0x9 不是合法 NAPOT 组合；若 bit63 被当 N 位（A-220 之前）必报保留编码页错误。
	ppn := (mmuDataPA >> 12) | 0x1

	// _PAGE_IO_CUST = bits 63|60（Linux 给 UART 的 PAGE_KERNEL_IO 形状）。
	xtIO := ppn<<ptePPNShift | pteV | pteR | pteW | pteA | pteD | 1<<63 | 1<<60
	b.leaf(3, root, va, 0, xtIO)
	// 4 KiB 页内偏移：0xabc < 0x1000（超出即落到相邻表项，会误判成 V=0）。
	tr, fa := m.Translate(va+0xabc, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("A-220：XT IO 编码页（bits63|60）应翻译成功，实际 %v", fa)
	}
	if tr.Napot || tr.PageSize != 4<<10 {
		t.Errorf("Napot=%v PageSize=%d，期望 false/4096（bit63 不算 N）", tr.Napot, tr.PageSize)
	}
	if tr.PAddr != ppn<<12|0xabc {
		t.Errorf("PA=%#x，期望 %#x", tr.PAddr, ppn<<12|0xabc)
	}

	// 对照 1：bits[62:60]==0 且 N=1 非合法 NAPOT → 仍报页错误（A-47 口径不变）。
	b.leaf(3, root, va, 0, ppn<<ptePPNShift|pteV|pteR|pteN)
	if _, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadPageFault {
		t.Errorf("N=1 且非合法 NAPOT 应页错误，实际 %v", fa)
	}

	// 对照 2：_PAGE_NOCACHE_CUST = bits 61|60（bit63=0）→ 普通 4 KiB 叶子。
	b.leaf(3, root, va, 0, ppn<<ptePPNShift|pteV|pteR|1<<61|1<<60)
	if _, fa := m.Translate(va, AccessLoad, 8); fa != nil {
		t.Errorf("XT NOCACHE 编码页应翻译成功，实际 %v", fa)
	}

	// 对照 3：合法 NAPOT（bits[62:60]==0、PPN[3:0]=0b1000）仍是 64 KiB。
	basePPN := (mmuData2PA >> 12) | 1<<(svNapot64KBits-1) // PPN[3:0]=0b1000 才是合法 64 KiB NAPOT
	b.napot(3, root, va, basePPN<<ptePPNShift|pteV|pteR|pteN)
	if tr, fa := m.Translate(va+0x10, AccessLoad, 8); fa != nil || !tr.Napot || tr.PageSize != 64<<10 {
		t.Errorf("合法 NAPOT 应仍是 64 KiB，实际 tr=%+v fa=%v", tr, fa)
	}
}

// TestMMUPBMT 校验 Svpbmt 的 menvcfg.PBMTE 门控与保留编码（A-47）。
func TestMMUPBMT(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000
	nearLeaf := mkPTE(mmuDataPA, pteV|pteR) | 1<<ptePBMTShift // PBMT=NC

	b.page(3, root, va, 0, nearLeaf)
	// PBMTE=0：PBMT 按 PMA 忽略。
	tr, fa := m.Translate(va, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("PBMTE=0 时不应出错：%v", fa)
	}
	if tr.PBMT != 0 {
		t.Errorf("PBMTE=0 时 PBMT=%d，期望 0（忽略）", tr.PBMT)
	}

	// PBMTE=1：PBMT=1 生效。
	if !c.CSRWrite(isa.CSRMenvcfg, menvcfgPBMTE) {
		t.Fatal("写 menvcfg.PBMTE 失败")
	}
	tr, fa = m.Translate(va, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("PBMTE=1 时翻译失败：%v", fa)
	}
	if tr.PBMT != 1 {
		t.Errorf("PBMT=%d，期望 1", tr.PBMT)
	}

	// PBMT=3（表 6.4「保留，未来定义」）按 PMA 处理，不报页错误（A-216 修订）：
	// 厂商 A 遗留编码 _PAGE_PMA_CUST（bits[62:60]=111）落在本字段，Linux 在
	// alternatives patching 之前建立的 trampoline 页表必然带这三位。
	b.page(3, root, va, 0, mkPTE(mmuDataPA, pteV|pteR)|3<<ptePBMTShift)
	tr, fa = m.Translate(va, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("PBMT=3 不应页错误（按 PMA 处理），实际 %v", fa)
	}
	if tr.PBMT != 0 {
		t.Errorf("PBMT=3 时 PBMT=%d，期望 0（按 PMA）", tr.PBMT)
	}
}

// TestMMUMPRV 校验 MPRV：M 模式数据访问按 MPP 翻译，取指不受影响。
func TestMMUMPRV(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000
	b.page(3, root, va, mmuDataPA, pteV|pteR|pteW|pteX)

	// M 模式且 MPRV=0：恒等映射（不做分页翻译）。
	if c.Priv != PrivM {
		t.Fatalf("前提失败：Priv=%v", c.Priv)
	}
	if tr, fa := m.Translate(va, AccessLoad, 8); fa != nil || tr.PAddr != va || tr.PageSize != 0 {
		t.Errorf("M 模式 MPRV=0 应恒等映射，实际 PA=%#x fault=%v", tr.PAddr, fa)
	}

	// MPRV=1 + MPP=S：数据访问按 S 模式翻译。
	c.CSRWrite(isa.CSRMstatus, isa.MstatusMPRV|uint64(PrivS)<<isa.MstatusMPPShift)
	tr, fa := m.Translate(va+0x10, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("MPRV=1 的 load 翻译失败：%v", fa)
	}
	if tr.PAddr != mmuDataPA+0x10 {
		t.Errorf("MPRV load PA=%#x，期望 %#x", tr.PAddr, mmuDataPA+0x10)
	}

	// 取指不受 MPRV 影响。
	if tr, fa := m.Translate(va, AccessFetch, 4); fa != nil || tr.PAddr != va {
		t.Errorf("MPRV 不应影响取指，实际 PA=%#x fault=%v", tr.PAddr, fa)
	}
	// store 同样受 MPRV 影响。
	if tr, fa := m.Translate(va+0x20, AccessStore, 8); fa != nil || tr.PAddr != mmuDataPA+0x20 {
		t.Errorf("MPRV store PA=%#x fault=%v，期望 %#x", tr.PAddr, fa, mmuDataPA+0x20)
	}
}

// TestMMUPAWidthTruncate 校验 A-45：PA40 配置下 PTE 的高位 PPN 被忽略。
func TestMMUPAWidthTruncate(t *testing.T) {
	const highPA = uint64(0x01_0000_9000) // 41 位地址

	for _, tc := range []struct {
		width uint
		want  uint64
	}{
		{40, highPA & (1<<40 - 1)},
		{48, highPA},
	} {
		cfg := DefaultMMUConfig()
		cfg.PAWidth = tc.width
		c, m := newMMUTestCore(t, cfg)
		m.AttachPMP(nil) // 本用例只验证地址合成，避免截断后的地址被 PMP 拒绝
		c.Priv = PrivS
		b := newPTBuilder(t, c)
		root := b.root(3)
		b.page(3, root, 0x4000_0000, 0, mkPTE(highPA, pteV|pteR))

		tr, fa := m.Translate(0x4000_0000, AccessLoad, 8)
		if fa != nil {
			t.Fatalf("PA%d：翻译失败 %v", tc.width, fa)
		}
		if tr.PAddr != tc.want {
			t.Errorf("PA%d：PAddr=%#x，期望 %#x", tc.width, tr.PAddr, tc.want)
		}
	}
}

// TestMMUBareIdentity 校验 satp.MODE=Bare 时的恒等映射。
func TestMMUBareIdentity(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	if got := SatpModeOf(c.csrPeek(isa.CSRSatp)); got != SatpBare {
		t.Fatalf("复位后 satp.MODE=%v，期望 Bare", got)
	}
	tr, fa := m.Translate(mmuDataPA+0x30, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("Bare 模式不应出错：%v", fa)
	}
	if tr.PAddr != mmuDataPA+0x30 || tr.PageSize != 0 {
		t.Errorf("Bare 模式 PA=%#x PageSize=%d，期望恒等映射", tr.PAddr, tr.PageSize)
	}
}

// TestMMUCoreWrappers 校验 Core 级接入：MemLoad/MemStore/FetchWord/FetchFault
// 与契约方法 Translate/PMPCheck，含页错误的 cause/tval 投递。
func TestMMUCoreWrappers(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000
	b.page(3, root, va, mmuDataPA, pteV|pteR|pteW|pteX)
	if !c.Bus.Store(mmuDataPA, 4, 0x00b5_0513) { // addi a0, a0, 11
		t.Fatal("装载指令失败")
	}
	c.Priv = PrivS

	// 契约方法。
	if pa, fa := c.Translate(va+0x8, AccessLoad); fa != nil || pa != mmuDataPA+0x8 {
		t.Errorf("Core.Translate → %#x (%v)，期望 %#x", pa, fa, mmuDataPA+0x8)
	}
	if !c.PMPCheck(mmuDataPA, 8, AccessLoad) {
		t.Error("allowTestRAM 覆盖的区间应允许 S 模式访问")
	}
	if c.PMPCheck(0x5000_0000, 8, AccessLoad) {
		t.Error("PMP 表项之外的区域必须拒绝 S 模式访问")
	}

	// MemStore / MemLoad 走翻译。
	if err := c.MemStore(va+0x100, 8, 0x1234_5678); err != nil {
		t.Fatalf("MemStore 失败：%v", err)
	}
	if v, err := c.MemLoad(va+0x100, 8); err != nil || v != 0x1234_5678 {
		t.Errorf("MemLoad → %#x (%v)，期望 0x12345678", v, err)
	}
	if m.PTEUpdates() == 0 {
		t.Error("MemStore/MemLoad 应触发 A/D 硬件回写")
	}

	// 取指经翻译。
	w, ok := c.FetchWord(va)
	if !ok || w != 0x00b5_0513 {
		t.Errorf("FetchWord → %#x ok=%v，期望 0x00b50513", w, ok)
	}

	// 页错误：cause 与 tval 必须按访问类型精确投递。
	const unmapped = 0x5000_0000
	if _, err := c.MemLoad(unmapped, 8); err != ErrTrap {
		t.Fatalf("未映射 load 应返回 ErrTrap，实际 %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseLoadPageFault {
		t.Errorf("mcause=%d，期望 %d", got, isa.CauseLoadPageFault)
	}
	if got := c.csrPeek(isa.CSRMtval); got != unmapped {
		t.Errorf("mtval=%#x，期望 %#x", got, unmapped)
	}

	// 取指页错误：FetchWord 失败后 FetchFault 给出 cause 12 而非访问错误 1。
	// 上一步的 trap 已把特权级切到 M（trap 入口语义），这里恢复 S 模式。
	c.Priv = PrivS
	if _, ok := c.FetchWord(unmapped); ok {
		t.Fatal("未映射取指应失败")
	}
	if cause, tval := c.FetchFault(unmapped); cause != isa.CauseInsnPageFault || tval != unmapped {
		t.Errorf("FetchFault → cause=%d tval=%#x，期望 %d/%#x", cause, tval, isa.CauseInsnPageFault, unmapped)
	}

	// 未挂接 MMU 时包装函数退回恒等语义。
	DetachMMU(c)
	if pa, fa := c.Translate(va, AccessLoad); fa != nil || pa != va {
		t.Errorf("未挂接时 Translate 应恒等，实际 %#x (%v)", pa, fa)
	}
	if !c.PMPCheck(0, 8, AccessLoad) {
		t.Error("未挂接时 PMPCheck 应放行")
	}
	if cause, _ := c.FetchFault(0x1234); cause != isa.CauseInsnAccessFault {
		t.Errorf("未挂接时 FetchFault cause=%d，期望 %d", cause, isa.CauseInsnAccessFault)
	}
}

// TestMMUWalkPMPPrivilege 校验页表隐式访问（PTE 读 + A/D 回写）的 PMP 判定
// 特权级为 S，与 RTL `openpif_mmu.sv` 的 MM_PMP_CHK/MM_PMP_WR（PRIV_S）同口径。
//
// 依据：RISC-V 特权规范 §3.7.2「The effective privilege mode for implicit
// page-table accesses is S」；OPENPIF 手册只说走查受 PMP 约束（§6.2.3 第 1 步），
// MAS 按 S 落定（spec/design/mas_memory.md §9 M-M-14）。
//
// 页表根页由一个低编号、**非锁定**的 NAPOT 表项单独限制；entry1 覆盖整个
// 测试 RAM（R/W/X）。非锁定表项对 M 模式一律放行、对 S 模式按 R/W 判定，
// 因此「按 S 判」与「按 M 判」结果相反：回退到 PrivM 时本用例必然失败。
func TestMMUWalkPMPPrivilege(t *testing.T) {
	c, m := newMMUTestCore(t, DefaultMMUConfig())
	c.Priv = PrivS
	b := newPTBuilder(t, c)
	root := b.root(3)
	const va = 0x4000_0000
	// 1 GiB 超级页：叶子 PTE 落在根页表页内，一个表项即可同时覆盖
	// 「PTE 读」和「A/D 回写」两条隐式路径。
	b.leaf(3, root, va, 2, mkPTE(mmuTestBase, pteV|pteR))

	// entry0（编号低 → 优先）：只看根页表页；entry1：整个测试 RAM。
	setPMPAddr(t, c, 0, root>>2)
	setPMPAddr(t, c, 1, (mmuTestBase>>2)|0x7ffff)

	// ① PTE 读：根页表页对 S 关闭读 → 页表读失败，按访问错误报出。
	setPMPCfg(t, c, 0, PMPAddrNapot) // R=W=X=0
	setPMPCfg(t, c, 1, PMPAddrNapot|PMPR|PMPW|PMPX)
	if tr, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadAccessFault {
		t.Fatalf("PTE 页对 S 不可读时应报 load access fault，实际 tr=%+v fa=%v", tr, fa)
	} else if fa.Tval != va {
		t.Errorf("tval=%#x，期望 %#x", fa.Tval, va)
	}

	// ② A/D 回写：PTE 页对 S 可读但不可写 → 置 A 失败，按访问错误报出。
	setPMPCfg(t, c, 0, PMPAddrNapot|PMPR)
	if tr, fa := m.Translate(va, AccessLoad, 8); fa == nil || fa.Cause != isa.CauseLoadAccessFault {
		t.Fatalf("PTE 页对 S 不可写时 A/D 回写应报 load access fault，实际 tr=%+v fa=%v", tr, fa)
	}

	// ③ 对照：PTE 页对 S 可读写 → 翻译成功（①② 的拒绝只来自特权口径）。
	setPMPCfg(t, c, 0, PMPAddrNapot|PMPR|PMPW)
	tr, fa := m.Translate(va, AccessLoad, 8)
	if fa != nil {
		t.Fatalf("PTE 页对 S 可读写时翻译应成功，实际 %v", fa)
	}
	if tr.PAddr != mmuTestBase {
		t.Errorf("PA=%#x，期望 %#x", tr.PAddr, mmuTestBase)
	}
	if readPTE(t, c, tr.PTEAddr)&pteA == 0 {
		t.Error("翻译成功后 PTE.A 应被硬件置位")
	}
}
