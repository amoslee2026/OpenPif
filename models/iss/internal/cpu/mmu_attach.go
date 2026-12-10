// 本文件是 MMU/PMP 的接入层：把 mmu.go / pmp.go 的能力挂到 Core 的
// 取指、load、store 三条访问路径上，同时保持 core.go 不被修改。
//
// 设计（契约 §3 的 MMU 签名 + 本任务的「导出包装类型 + 显式 Attach」纪律）：
//   - AttachMMU(c) 为 hart 构造 MMU 与 PMP，并在包内注册表登记（按 *Core 索引）；
//   - Core 上的包装方法 MemLoad / MemStore / FetchWord / FetchFault 是 core.go
//     唯一需要的接入形态：**未 Attach 时行为与 core.go 现状完全一致**（恒等映射、
//     无 PMP），因此接入与否是显式可选的；
//   - Translate / PMPCheck 是契约 §3 冻结的 Core 方法，实现在此处委托给 MMU/PMP。
//
// 主会话需要在 core.go 加的接入点：第 1 行 AttachMMU(c) 是必须的挂接开关，
// 其后 4 处访问点各一行调用才让保护真正生效（只加 AttachMMU 不改变任何行为）。
// 除此之外 core.go 无需其它改动。
//
//	// New() 末尾（ResetCSRs 之后）
//	AttachMMU(c)
//
//	// Step()：取指失败分支改为使用 FetchFault 给出的精确 cause
//	w, ok := c.FetchWord(pc)            // 原 c.Fetch32(pc)
//	if !ok {
//		cause, tval := c.FetchFault(pc) // 原 isa.CauseInsnAccessFault, pc
//		return c.faultTrap(pc, priv, 0, 4, cause, tval)
//	}
//
//	// Fetch32：函数体替换为一行
//	return c.FetchWord(pc)
//
//	// loadMem：对齐检查之后
//	return c.MemLoad(va, size)          // 替换 Mapped/Read/NoteMem 三行
//
//	// storeMem：对齐检查之后
//	return c.MemStore(va, size, val)    // 替换 Mapped/Write/NoteMem 三行
//
// 非对齐访存拆分路径（core.go 的 loadMemUnaligned/storeMemUnaligned，mxstatus.MM=1）
// 同样只经 Bus 直接按物理地址访问。接入 MMU 时请在其入口先整体翻译一次，
// 否则 S 模式开启分页后会把虚拟地址当物理地址读：
//
//	if m := AttachedMMU(c); m != nil {
//		if _, fa := m.Translate(va, AccessLoad, size); fa != nil { // store 用 AccessStore
//			return 0, c.Trap(fa.Cause, fa.Tval)
//		}
//	}
//
// 预期行为：
//   - satp.MODE = Bare 或 M 模式（MPRV=0）：虚拟地址即物理地址，与现状一致；
//   - satp.MODE = Sv39/Sv48 且 S/U 模式（或 M 模式 + MPRV=1）：按页表翻译，
//     页错误投递 cause 12/13/15（取指/读/写），xtval = 触发访问的虚拟地址；
//   - 页表走查本身的 PMP 违规、物理地址不可访问 → 访问错误 cause 1/5/7；
//   - 无 PMP 表项时 M 模式放行、S/U 模式拒绝（RISC-V 标准语义）；
//   - trace 的 mem.addr 仍记录**虚拟地址**（与 RTL 侧 trace 对齐）。
//
// @spec-ref spec/design/iss_contract.md §3（Translate/PMPCheck 签名）、§4（trace）；
// R3S1 §6.2.3–§6.4.2；spec/design/assumptions.md#A-45、#A-47、#A-48。
// @agent-caution
//   - 本文件不修改 core.go；如主会话决定暂不接入，本包所有单测仍独立可跑。
//   - 注册表按 *Core 指针索引，hart 销毁前请 DetachMMU（ISS 只在测试里做）。
package cpu

import (
	"sync"

	"openpif/iss/internal/isa"
)

// mmuRegistry 保存每个 hart 挂接的 MMU。ISS 的 hart 数是个位数，
// sync.Map 只是为了避免并行测试中的数据竞争。
var mmuRegistry sync.Map // map[*Core]*MMU

// AttachMMU 在 hart 上启用 MMU + PMP（默认配置），返回挂接后的 MMU。
// 重复调用返回同一个实例（幂等）。
func AttachMMU(c *Core) *MMU {
	return AttachMMUWith(c, DefaultMMUConfig(), DefaultPMPConfig())
}

// AttachMMUWith 以显式配置挂接 MMU + PMP，供配置扫描与单测使用。
// 已挂接时先 DetachMMU 再重建，保证配置生效。
func AttachMMUWith(c *Core, cfg MMUConfig, pcfg PMPConfig) *MMU {
	if c == nil {
		return nil
	}
	if v, ok := mmuRegistry.Load(c); ok {
		if old := v.(*MMU); sameMMUConfig(old, cfg) && old.PMP() != nil && old.PMP().Config() == pcfg {
			return old
		}
	}
	m := NewMMU(c, cfg)
	m.AttachPMP(NewPMP(c, pcfg))
	mmuRegistry.Store(c, m)
	return m
}

// sameMMUConfig 判断静态配置是否一致（避免重复 Attach 时重建状态）。
func sameMMUConfig(a *MMU, b MMUConfig) bool {
	return a != nil && a.cfg == b
}

// AttachedMMU 返回 hart 已挂接的 MMU；未挂接（保护关闭、恒等映射）返回 nil。
func AttachedMMU(c *Core) *MMU {
	if c == nil {
		return nil
	}
	if v, ok := mmuRegistry.Load(c); ok {
		return v.(*MMU)
	}
	return nil
}

// DetachMMU 解除挂接并丢弃状态（测试与 hart 回收用）。
// 同时解除 PMP 的写入过滤器，避免已摘除 hart 仍带锁定语义。
func DetachMMU(c *Core) {
	if c == nil {
		return
	}
	mmuRegistry.Delete(c)
	detachPMP(c)
}

// ── 契约 §3：Core 级翻译与 PMP 入口 ────────────────────────────────

// Translate 翻译一个虚拟地址并按访问类型做 PMP 检查（契约 §3）。
// 返回的 fault 非 nil 时，调用方负责经 Trap 投递（cause/tval 已填好）。
// 未挂接 MMU 时退化为恒等映射。
func (c *Core) Translate(vaddr uint64, acc AccessType) (uint64, *MemFault) {
	m := AttachedMMU(c)
	if m == nil {
		return vaddr, nil
	}
	tr, fa := m.Translate(vaddr, acc, 1)
	return tr.PAddr, fa
}

// PMPCheck 判定物理地址访问是否被 PMP 允许（契约 §3）。
// 未挂接 MMU/PMP 时恒为 true。
func (c *Core) PMPCheck(paddr uint64, size uint, acc AccessType) bool {
	m := AttachedMMU(c)
	if m == nil || m.PMP() == nil {
		return true
	}
	return m.PMP().Check(paddr, size, acc, m.EffectivePriv(acc))
}

// ── 三条访问路径的接入包装（core.go 的 4 处 hook 调用它们） ─────────

// MemLoad 是数据读出口的 MMU/PMP 版本：翻译 + PMP + 总线读 + trace 记账。
// 对齐检查由调用方（core.loadMem）先做；出错时异常已投递，返回 ErrTrap。
func (c *Core) MemLoad(va uint64, size uint) (uint64, error) {
	m := AttachedMMU(c)
	if m == nil {
		// 未挂接：保持 core.go 的恒等语义（未映射 → load access fault）。
		if !c.Bus.Mapped(va, size) {
			return 0, c.Trap(isa.CauseLoadAccessFault, va)
		}
		v := c.Bus.Read(va, size)
		c.NoteMem(va, size, false, v)
		return v, nil
	}
	v, fa := m.Load(va, size)
	if fa != nil {
		return 0, c.Trap(fa.Cause, fa.Tval)
	}
	c.NoteMem(va, size, false, v)
	return v, nil
}

// MemStore 是数据写出口的 MMU/PMP 版本，语义与 MemLoad 对称。
func (c *Core) MemStore(va uint64, size uint, val uint64) error {
	m := AttachedMMU(c)
	if m == nil {
		if !c.Bus.Mapped(va, size) {
			return c.Trap(isa.CauseStoreAccessFault, va)
		}
		c.Bus.Write(va, size, uint(val))
		c.NoteMem(va, size, true, val)
		return nil
	}
	if fa := m.Store(va, size, val); fa != nil {
		return c.Trap(fa.Cause, fa.Tval)
	}
	c.NoteMem(va, size, true, val)
	return nil
}

// FetchWord 是取指出口的 MMU/PMP 版本：翻译 + PMP + 物理读。
// 失败时 ok=false，原因可用 FetchFault 取回（页错误 12 与访问错误 1 的区分）。
func (c *Core) FetchWord(pc uint64) (uint32, bool) {
	m := AttachedMMU(c)
	if m == nil {
		return c.Fetch32(pc)
	}
	w, fa := m.Fetch(pc)
	return w, fa == nil
}

// FetchFault 返回最近一次 FetchWord 失败时的 (cause, tval)；
// 未挂接 MMU 时按取指访问错误处理（与 core.go 现有行为一致）。
func (c *Core) FetchFault(pc uint64) (cause, tval uint64) {
	if m := AttachedMMU(c); m != nil {
		return m.FetchFault(pc)
	}
	return isa.CauseInsnAccessFault, pc
}
