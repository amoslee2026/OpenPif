// 本文件测试 PMP / Smepmp：OFF/TOR/NA4/NAPOT 表项解码（A-46 的 bit9 语义）、
// NAPOT 4 KiB/8 KiB/64 KiB 与保留编码、TOR 边界与跨界拒绝、M/S/U 权限矩阵、
// L 位锁定的不可修改性、mseccfg 的 MML/MMWP/RLB 规则与表 19.1 逐行判定。
//
// 测试核心不带默认 PMP 表项（便于验证「无表项 → M 放行、S/U 拒绝」）；
// MMU 测试用的 allowTestRAM 也在本文件，供 mmu_test.go 复用。
//
// @spec-ref R3S1 §6.4.1–§6.4.2（表 6.7/6.8）、§19.1.4.2（表 19.1）；
// spec/ip/memory_model.md §4.1–§4.6；spec/design/assumptions.md#A-46
package cpu

import (
	"testing"

	"openpif/iss/internal/mem"
)

// newPMPTestCore 构造只挂 PMP（无表项）的 hart。
func newPMPTestCore(t *testing.T) (*Core, *PMP) {
	t.Helper()
	bus := mem.NewBus()
	if ram := bus.AddRAM(mmuTestBase, mmuTestSize); ram.Size != mmuTestSize {
		t.Fatalf("RAM 分配失败：期望 %d，实际 %d", mmuTestSize, ram.Size)
	}
	c := New(DefaultConfig(), bus, nil)
	return c, NewPMP(c, DefaultPMPConfig())
}

// setPMPCfg 写表项 i 的配置字节（其余字节保持不变）。
func setPMPCfg(t *testing.T, c *Core, i int, b uint8) {
	t.Helper()
	addr := pmpCSRCfgBase + uint16(2*(i/8))
	v, ok := c.CSRRead(addr)
	if !ok {
		t.Fatalf("pmpcfg%d 未登记", i)
	}
	sh := cfgByteShift(i)
	v = v&^(uint64(0xff)<<sh) | uint64(b)<<sh
	if !c.CSRWrite(addr, v) {
		t.Fatalf("写 pmpcfg%d 失败", i)
	}
}

// pmpCfgOf 读表项 i 的配置字节。
func pmpCfgOf(t *testing.T, c *Core, i int) uint8 {
	t.Helper()
	addr := pmpCSRCfgBase + uint16(2*(i/8))
	v, ok := c.CSRRead(addr)
	if !ok {
		t.Fatalf("pmpcfg%d 未登记", i)
	}
	return cfgByteFrom(v, i)
}

// setPMPAddr 写表项 i 的 pmpaddr。
func setPMPAddr(t *testing.T, c *Core, i int, a uint64) {
	t.Helper()
	if !c.CSRWrite(pmpCSRAddrBase+uint16(i), a) {
		t.Fatalf("写 pmpaddr%d 失败", i)
	}
}

// pmpAddrOf 读表项 i 的 pmpaddr。
func pmpAddrOf(t *testing.T, c *Core, i int) uint64 {
	t.Helper()
	v, ok := c.CSRRead(pmpCSRAddrBase + uint16(i))
	if !ok {
		t.Fatalf("pmpaddr%d 未登记", i)
	}
	return v
}

// allowTestRAM 给测试 RAM 装一个 TOR 表项（R/W/X），让 S 模式可访问，
// 供 MMU 测试使用（它们关注分页而不是 PMP）。
//
// entry0 置 OFF 只用来提供 TOR 的下界（R3S1 §6.4.2.1）。
func allowTestRAM(t *testing.T, c *Core) {
	t.Helper()
	setPMPAddr(t, c, 0, mmuTestBase>>2)
	setPMPCfg(t, c, 0, PMPAddrOff)
	setPMPAddr(t, c, 1, (mmuTestBase+mmuTestSize)>>2)
	setPMPCfg(t, c, 1, PMPAddrTor|PMPR|PMPW|PMPX)
}

// TestPMPNoMatchMatrix 校验「无表项匹配」时的模式矩阵：
// M 放行、S/U 拒绝（RISC-V 标准语义；MMWP=1 时 M 也拒绝，见 Smepmp 用例）。
func TestPMPNoMatchMatrix(t *testing.T) {
	_, p := newPMPTestCore(t)
	for _, acc := range []AccessType{AccessFetch, AccessLoad, AccessStore} {
		if !p.Check(mmuTestBase, 4, acc, PrivM) {
			t.Errorf("无表项时 M 模式的 %v 应放行", acc)
		}
		if p.Check(mmuTestBase, 4, acc, PrivS) {
			t.Errorf("无表项时 S 模式的 %v 应拒绝", acc)
		}
		if p.Check(mmuTestBase, 4, acc, PrivU) {
			t.Errorf("无表项时 U 模式的 %v 应拒绝", acc)
		}
	}
}

// TestPMPNapotGranules 校验 NAPOT 各档边界与 A-46（bit9 参与、bit[8:0] 忽略）。
func TestPMPNapotGranules(t *testing.T) {
	c, p := newPMPTestCore(t)
	base := mmuTestBase >> 2 // pmpaddr 单位是 address[PA-1:2]
	setPMPCfg(t, c, 0, PMPAddrNapot|PMPR|PMPW)

	// 4 KiB：pmpaddr bit9=0。
	setPMPAddr(t, c, 0, base)
	if !p.Check(mmuTestBase+0x0ffc, 4, AccessLoad, PrivS) {
		t.Error("4 KiB NAPOT 的首页末 4 字节应命中")
	}
	if p.Check(mmuTestBase+0x1000, 4, AccessLoad, PrivS) {
		t.Error("4 KiB NAPOT 不应覆盖第 2 页")
	}

	// 8 KiB：pmpaddr bit9=1、bit10=0（A-46：bit9 参与匹配）。
	setPMPAddr(t, c, 0, base|0x200)
	if !p.Check(mmuTestBase+0x1ffc, 4, AccessLoad, PrivS) {
		t.Error("8 KiB NAPOT 应覆盖前两页")
	}
	if p.Check(mmuTestBase+0x2000, 4, AccessLoad, PrivS) {
		t.Error("8 KiB NAPOT 不应覆盖第 3 页")
	}

	// A-46 反证：清掉 bit9 后区间退回 4 KiB。
	setPMPAddr(t, c, 0, base)
	if p.Check(mmuTestBase+0x1000, 4, AccessLoad, PrivS) {
		t.Error("清除 bit9 后区间应退回 4 KiB")
	}

	// 64 KiB：bit9..12=1、bit13=0。
	setPMPAddr(t, c, 0, base|0x1e00)
	if !p.Check(mmuTestBase+0xffff, 1, AccessLoad, PrivS) {
		t.Error("64 KiB NAPOT 的末字节应命中")
	}
	if p.Check(mmuTestBase+0x1_0000, 1, AccessLoad, PrivS) {
		t.Error("64 KiB NAPOT 不应覆盖下一区间")
	}

	// 全 1 编码：覆盖整个地址空间（OpenSBI pmp_set(log2len=XLEN) 的用法）。
	setPMPAddr(t, c, 0, (1<<38)-1)
	if !p.Check(mmuTestBase, 4, AccessLoad, PrivS) {
		t.Error("全 1 NAPOT 应覆盖整个地址空间（S 态放行）")
	}
	if !p.Check(0x0, 4, AccessLoad, PrivS) {
		t.Error("全 1 NAPOT 的下界应为 0")
	}
	if !p.Check(1<<39, 4, AccessLoad, PrivS) {
		t.Error("全 1 NAPOT 应覆盖高地址")
	}
}

// TestPMPTor 校验 TOR 的 [下界, 上界) 语义、0 号表项下界为 0，以及跨界拒绝。
func TestPMPTor(t *testing.T) {
	c, p := newPMPTestCore(t)
	// entry0: [0, mmuTestBase) 只读；entry1: [mmuTestBase, +8 KiB) 读写。
	setPMPAddr(t, c, 0, mmuTestBase>>2)
	setPMPCfg(t, c, 0, PMPAddrTor|PMPR)
	setPMPAddr(t, c, 1, (mmuTestBase+0x2000)>>2)
	setPMPCfg(t, c, 1, PMPAddrTor|PMPR|PMPW)

	if !p.Check(0x1000, 4, AccessLoad, PrivS) {
		t.Error("entry0 的 [0, base) 区间应允许 S 模式 load")
	}
	if p.Check(0x1000, 4, AccessStore, PrivS) {
		t.Error("entry0 只读，S 模式 store 应拒绝")
	}
	if !p.Check(mmuTestBase, 4, AccessStore, PrivS) {
		t.Error("entry1 的下界应包含 mmuTestBase")
	}
	if !p.Check(mmuTestBase+0x1ffc, 4, AccessLoad, PrivS) {
		t.Error("entry1 的上界前一字节应命中")
	}
	if p.Check(mmuTestBase+0x2000, 4, AccessLoad, PrivS) {
		t.Error("上界本身不属于 entry1")
	}
	if p.Check(mmuTestBase+0x1ffc, 8, AccessLoad, PrivS) {
		t.Error("跨 TOR 边界的访问必须拒绝")
	}
	if p.Check(mmuTestBase, 4, AccessFetch, PrivS) {
		t.Error("entry1 无 X，S 模式取指应拒绝")
	}
}

// TestPMPNA4Unsupported 校验 NA4（A=2'b10）按手册不支持：CSR 写入被归一为 OFF，
// 且不会产生 4 字节粒度的保护区。
func TestPMPNA4Unsupported(t *testing.T) {
	c, p := newPMPTestCore(t)
	setPMPAddr(t, c, 0, (mmuTestBase+0x100)>>2)
	setPMPCfg(t, c, 0, PMPAddrNA4|PMPR|PMPW)
	if got := (pmpCfgOf(t, c, 0) & pmpAFieldMask) >> pmpAShift; got != PMPAddrOff {
		t.Errorf("NA4 写入后 A=%s，期望归一为 OFF", PMPAddrModeName(got))
	}
	if p.Check(mmuTestBase+0x100, 4, AccessLoad, PrivS) {
		t.Error("NA4 不支持，不应产生 4 字节保护区")
	}
}

// TestPMPLockSemantics 校验 L=1：M 模式也按 R/W/X 判定，且表项不可再修改。
func TestPMPLockSemantics(t *testing.T) {
	c, p := newPMPTestCore(t)
	setPMPAddr(t, c, 0, mmuTestBase>>2)
	locked := uint8(PMPAddrNapot | PMPR | PMPL)
	setPMPCfg(t, c, 0, locked)

	if !p.Check(mmuTestBase, 4, AccessLoad, PrivM) {
		t.Error("L=1 且 R=1：M 模式 load 应允许")
	}
	if p.Check(mmuTestBase, 4, AccessStore, PrivM) {
		t.Error("L=1 且 W=0：M 模式 store 应拒绝")
	}
	if p.Check(mmuTestBase, 4, AccessFetch, PrivM) {
		t.Error("L=1 且 X=0：M 模式取指应拒绝")
	}

	// 试图清除 L/R → 被 Sync 回滚。
	setPMPCfg(t, c, 0, 0)
	p.Check(mmuTestBase, 4, AccessLoad, PrivM)
	if got := pmpCfgOf(t, c, 0); got != locked {
		t.Errorf("锁定表项被改写为 %#x，期望回滚为 %#x", got, locked)
	}

	// 锁定表项的 pmpaddr 也不可修改。
	setPMPAddr(t, c, 0, 0x1234)
	p.Check(mmuTestBase, 4, AccessLoad, PrivM)
	if got := pmpAddrOf(t, c, 0); got != mmuTestBase>>2 {
		t.Errorf("锁定表项的 pmpaddr 被改为 %#x，期望回滚", got)
	}
}

// TestPMPTorPredecessorLock 校验「锁定 TOR 表项的前一个地址寄存器也不可修改」。
func TestPMPTorPredecessorLock(t *testing.T) {
	c, p := newPMPTestCore(t)
	setPMPAddr(t, c, 0, mmuTestBase>>2)
	setPMPCfg(t, c, 0, PMPAddrOff)
	setPMPAddr(t, c, 1, (mmuTestBase+0x1000)>>2)
	setPMPCfg(t, c, 1, PMPAddrTor|PMPL|PMPR)

	setPMPAddr(t, c, 0, 0xdead) // 非法改写
	p.Check(mmuTestBase, 4, AccessLoad, PrivM)
	if got := pmpAddrOf(t, c, 0); got != mmuTestBase>>2 {
		t.Errorf("锁定 TOR 的前一个 pmpaddr 被改为 %#x，期望回滚", got)
	}
}

// TestPMPMseccfgSticky 校验 MML/MMWP 一次性置位与「L=1 且 RLB=0 时 mseccfg 冻结」。
func TestPMPMseccfgSticky(t *testing.T) {
	c, p := newPMPTestCore(t)
	c.CSRWrite(pmpCSRMseccfg, pmpMseccfgMML|pmpMseccfgMMWP)
	p.Sync()
	if p.Mseccfg()&pmpMseccfgMML == 0 || p.Mseccfg()&pmpMseccfgMMWP == 0 {
		t.Fatalf("mseccfg=%#x，期望 MML/MMWP 置位", p.Mseccfg())
	}

	// 试图清除 → 回滚。
	c.CSRWrite(pmpCSRMseccfg, 0)
	p.Sync()
	if got, _ := c.CSRRead(pmpCSRMseccfg); got != pmpMseccfgMML|pmpMseccfgMMWP {
		t.Errorf("mseccfg 回读 %#x，期望 MML/MMWP 保持置位", got)
	}

	// MMWP=1：未命中表项的 M 模式访问被拒绝。
	if p.Check(mmuTestBase, 4, AccessLoad, PrivM) {
		t.Error("MMWP=1 时未命中的 M 模式访问应拒绝")
	}

	// L=1 且 RLB=0：RLB 也无法再置位。
	setPMPAddr(t, c, 0, mmuTestBase>>2)
	setPMPCfg(t, c, 0, PMPAddrNapot|PMPR|PMPL)
	p.Sync()
	c.CSRWrite(pmpCSRMseccfg, pmpMseccfgMML|pmpMseccfgMMWP|pmpMseccfgRLB)
	p.Sync()
	if got, _ := c.CSRRead(pmpCSRMseccfg); got&pmpMseccfgRLB != 0 {
		t.Error("存在 L=1 表项且 RLB=0 时，RLB 不应被置位")
	}
}

// TestPMPMmlTable 逐行抽查表 19.1（MML=1）的 M/S 权限。
func TestPMPMmlTable(t *testing.T) {
	c, p := newPMPTestCore(t)
	c.CSRWrite(pmpCSRMseccfg, pmpMseccfgMML)
	p.Sync()
	setPMPAddr(t, c, 0, mmuTestBase>>2)

	// L=0,R=0,W=1,X=0：M 可读可写；S/U 只读。
	setPMPCfg(t, c, 0, PMPAddrNapot|PMPW)
	if !p.Check(mmuTestBase, 4, AccessLoad, PrivM) || !p.Check(mmuTestBase, 4, AccessStore, PrivM) {
		t.Error("表 19.1 (0,0,1,0)：M 应可读可写")
	}
	if p.Check(mmuTestBase, 4, AccessFetch, PrivM) {
		t.Error("表 19.1 (0,0,1,0)：M 不应可取指")
	}
	if !p.Check(mmuTestBase, 4, AccessLoad, PrivS) {
		t.Error("表 19.1 (0,0,1,0)：S 应只读")
	}
	if p.Check(mmuTestBase, 4, AccessStore, PrivS) {
		t.Error("表 19.1 (0,0,1,0)：S 不应可写")
	}

	// L=1,R=1,W=1,X=1：M 与 S/U 都只读（锁定共享数据段）。
	// L=1 的表项不可再重配，因此每行用独立的表项与地址区间。
	lockBase := mmuTestBase + 0x1000
	setPMPAddr(t, c, 1, lockBase>>2)
	setPMPCfg(t, c, 1, PMPAddrNapot|PMPR|PMPW|PMPX|PMPL)
	if !p.Check(lockBase, 4, AccessLoad, PrivM) || p.Check(lockBase, 4, AccessStore, PrivM) {
		t.Error("表 19.1 (1,1,1,1)：M 应只读")
	}
	if !p.Check(lockBase, 4, AccessLoad, PrivS) || p.Check(lockBase, 4, AccessStore, PrivS) {
		t.Error("表 19.1 (1,1,1,1)：S 应只读")
	}

	// L=1,R=0,W=0,X=1：M 仅可执行；S/U 一律拒绝。
	xBase := mmuTestBase + 0x2000
	setPMPAddr(t, c, 2, xBase>>2)
	setPMPCfg(t, c, 2, PMPAddrNapot|PMPX|PMPL)
	if !p.Check(xBase, 4, AccessFetch, PrivM) {
		t.Error("表 19.1 (1,0,0,1)：M 应可取指")
	}
	if p.Check(xBase, 4, AccessLoad, PrivM) {
		t.Error("表 19.1 (1,0,0,1)：M 不应可读")
	}
	if p.Check(xBase, 4, AccessFetch, PrivS) || p.Check(xBase, 4, AccessLoad, PrivS) {
		t.Error("表 19.1 (1,0,0,1)：S/U 应一律拒绝")
	}

	// MML=1 时未命中任何表项的地址对 M 也拒绝。
	if p.Check(0x1000, 4, AccessLoad, PrivM) {
		t.Error("MML=1 时白名单外的 M 模式访问应拒绝")
	}
}

// TestPMPRlbBypass 校验 RLB=1 时锁定表项仍可重配（Rule Locking Bypass）。
func TestPMPRlbBypass(t *testing.T) {
	c, p := newPMPTestCore(t)
	c.CSRWrite(pmpCSRMseccfg, pmpMseccfgRLB)
	p.Sync()
	setPMPAddr(t, c, 0, mmuTestBase>>2)
	setPMPCfg(t, c, 0, PMPAddrNapot|PMPR|PMPL)

	// RLB=1：改写锁定表项应被接受。
	setPMPCfg(t, c, 0, PMPAddrNapot|PMPR|PMPW|PMPL)
	p.Sync()
	if got := pmpCfgOf(t, c, 0); got != PMPAddrNapot|PMPR|PMPW|PMPL {
		t.Errorf("RLB=1 时表项应可重配，实际 %#x", got)
	}
	if !p.Check(mmuTestBase, 4, AccessStore, PrivS) {
		t.Error("重配后 W=1，S 模式 store 应允许")
	}
}

// TestPMPEntrySnapshot 校验 Entries() 快照的字段映射。
func TestPMPEntrySnapshot(t *testing.T) {
	c, p := newPMPTestCore(t)
	setPMPAddr(t, c, 2, mmuTestBase>>2)
	setPMPCfg(t, c, 2, PMPAddrNapot|PMPR|PMPL)

	es := p.Entries()
	if len(es) != DefaultPMPConfig().Entries {
		t.Fatalf("Entries() 返回 %d 项，期望 %d", len(es), DefaultPMPConfig().Entries)
	}
	e := es[2]
	if e.Addr != mmuTestBase>>2 || e.Mode != PMPAddrNapot || !e.Locked || e.Cfg&PMPR == 0 {
		t.Errorf("entry2 快照不符：%+v", e)
	}
}
