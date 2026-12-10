// 本文件实现 OPENPIF 的分页地址转换（Sv39/Sv48）：页表走查、PTE 权限检查、
// A/D 位硬件更新、Svnapot（64 KiB NAPOT）、Svpbmt 属性译码，以及
// 页错误 / 访问错误的 cause 与 tval 生成。
//
// 分层约定：
//   - MMU 只做「虚拟地址 → 物理地址 + 属性」与 PMP 判定，**不投递异常**；
//     异常投递由 mmu_attach.go 的 Core 包装函数完成，这样本文件可以脱离
//     Core.Step 单测。
//   - 页表走查本身是 S 模式的隐式访问，受 PMP 约束（RISC-V 特权规范 §3.7.2；
//     手册只说受 PMP 约束，见 R3S1 §6.2.3 第 1 步；MAS M-M-14 定特权级为 S）。
//   - 功能级模型不做 TLB 缓存：每次访问都走查页表，因此 sfence.vma 的
//     失效语义天然成立（InvalidateTLB 是空实现，A-36 的强制同步自动满足）。
//
// @spec-ref R3S1 §6.2.1–§6.2.4（PDF p79–p83）、表 6.3/6.4/6.5/6.6；
// spec/ip/memory_model.md §3.1–§3.6；spec/design/iss_contract.md §3（MMU 签名）；
// spec/design/assumptions.md#A-45（PA40 截断）、#A-47（Svnapot/PBMT 门控）、
// #A-48（A/D 硬件置位）。
// @agent-caution
//   - 本文件不修改 core.go；接入点（AttachMMU + 4 处访问 hook）见 mmu_attach.go 文件头。
//   - PTE 的位号取 RISC-V 标准布局；memory_model.md 图 6.3 的 PPN[3] 位宽为 OCR
//     残缺值，实现按标准：PPN[3] = pte[53:37]（17 位），其余 PPN 各 9 位。
package cpu

import (
	"fmt"

	"openpif/iss/internal/isa"
)

// ── 访问类型与访存故障 ──────────────────────────────────────────────

// AccessType 区分一次访存的通道：取指/读/写。它同时决定权限位与页错误 cause。
type AccessType uint8

const (
	// AccessFetch 取指（要求 PTE.X；mstatus.MXR 不适用于取指）。
	AccessFetch AccessType = iota
	// AccessLoad 数据读（AMO 的读阶段按 load 检查）。
	AccessLoad
	// AccessStore 数据写（AMO 的写阶段按 store 检查）。
	AccessStore
)

// String 返回访问类型的日志名。
func (a AccessType) String() string {
	switch a {
	case AccessFetch:
		return "fetch"
	case AccessLoad:
		return "load"
	case AccessStore:
		return "store"
	}
	return "?"
}

// MemFault 描述一次访存失败：Cause 写入 xcause，Tval 写入 xtval（契约 §3）。
type MemFault struct {
	Cause uint64 // 异常 cause（12/13/15 页错误；1/5/7 访问错误）
	Tval  uint64 // 出错地址（页错误/访问错误均为触发访问的虚拟地址）
}

// String 便于测试与日志打印。
func (f *MemFault) String() string {
	return fmt.Sprintf("memfault{cause:%d tval:%#x}", f.Cause, f.Tval)
}

// pageFaultCause 返回访问类型对应的页错误 cause（R3S1 表 5.2）。
func pageFaultCause(acc AccessType) uint64 {
	switch acc {
	case AccessFetch:
		return isa.CauseInsnPageFault
	case AccessStore:
		return isa.CauseStorePageFault
	default:
		return isa.CauseLoadPageFault
	}
}

// accessFaultCause 返回访问类型对应的访问错误 cause（R3S1 表 5.2）。
func accessFaultCause(acc AccessType) uint64 {
	switch acc {
	case AccessFetch:
		return isa.CauseInsnAccessFault
	case AccessStore:
		return isa.CauseStoreAccessFault
	default:
		return isa.CauseLoadAccessFault
	}
}

// ── satp / PTE / menvcfg 位域 ───────────────────────────────────────

const (
	// satp.MODE[63:60]、ASID[59:44]、PPN[43:0]（R3S1 图 6.4 / 表 6.6）。
	satpModeShift = 60
	satpASIDShift = 44
	satpASIDMask  = 0xffff
	satpPPNMask   = 1<<44 - 1

	// pte 位域（RISC-V 标准布局；N/PBMT 来自 Svnapot/Svpbmt 扩展）。
	pteV uint64 = 1 << 0
	pteR uint64 = 1 << 1
	pteW uint64 = 1 << 2
	pteX uint64 = 1 << 3
	pteU uint64 = 1 << 4
	pteG uint64 = 1 << 5
	pteA uint64 = 1 << 6
	pteD uint64 = 1 << 7
	pteN uint64 = 1 << 63
	// xtMTMask 是 厂商 A 遗留内存类型编码所占的位（bits[62:60]）：_PAGE_IO_CUST 用
	// bits 63|60、_PAGE_NOCACHE_CUST 用 61|60、_PAGE_PMA_CUST 用 62|61|60。
	// A-220：这三位非零时 bit63 是遗留位，不再当作 Svnapot 的 N 位。
	xtMTMask     uint64 = 0x7 << 60
	ptePBMTShift        = 61
	ptePBMTMask  uint64 = 3 << ptePBMTShift
	ptePPNShift         = 10
	ptePPNMask   uint64 = 1<<44 - 1 // PTE 的 PPN 字段共 44 位

	// menvcfg.PBMTE = bit62（R3S1 §19.2.4，PDF p352）。
	menvcfgPBMTE uint64 = 1 << 62

	// svNapot64K 是 64 KiB NAPOT 的「napot bits」数（R3S1 表 6.3）。
	svNapot64KBits = 4
)

// ptePPN 提取 PTE 的物理页号：PPN 字段位于 bits[53:10]，宽 44 位。
func ptePPN(pte uint64) uint64 { return (pte >> ptePPNShift) & ptePPNMask }

// SatpMode 是 satp.MODE 的取值（R3S1 表 6.6）。
type SatpMode uint8

const (
	// SatpBare 不翻译、不保护。
	SatpBare SatpMode = 0
	// SatpSv39 39 位虚拟地址、三级页表。
	SatpSv39 SatpMode = 8
	// SatpSv48 48 位虚拟地址、四级页表。
	SatpSv48 SatpMode = 9
)

// String 返回 satp.MODE 的名字。
func (m SatpMode) String() string {
	switch m {
	case SatpBare:
		return "Bare"
	case SatpSv39:
		return "Sv39"
	case SatpSv48:
		return "Sv48"
	}
	return fmt.Sprintf("Reserved(%d)", uint8(m))
}

// SatpModeOf 提取 satp 的 MODE 字段（不做合法性归一）。
func SatpModeOf(satp uint64) SatpMode { return SatpMode(satp >> satpModeShift) }

// SatpValue 按 (MODE, ASID, PPN) 拼装 satp 写入值，供测试与 CLI 使用。
func SatpValue(mode SatpMode, asid, ppn uint64) uint64 {
	return uint64(mode)<<satpModeShift | (asid&satpASIDMask)<<satpASIDShift | (ppn & satpPPNMask)
}

// ── MMU 配置与走查结果 ─────────────────────────────────────────────

// MMUConfig 是 MMU 的静态配置（构造后不再变化）。
type MMUConfig struct {
	Sv39    bool // 是否实现 Sv39（表 1.1：配置为 Sv48 时可同时支持 Sv39）
	Sv48    bool // 是否实现 Sv48
	PAWidth uint // 物理地址位宽：40 或 48（A-23 默认 40，A-45 约定截断方式）
	PBMT    bool // 是否实现 Svpbmt（实际生效还需 menvcfg.PBMTE=1）
	Svnapot bool // 是否实现 Svnapot（A-47：无独立使能位）
}

// DefaultMMUConfig 返回 OPENPIF R3S1 的默认 MMU 配置：
// Sv48 + Sv39 双模式、PA40（A-23）、Svpbmt + Svnapot 实现。
func DefaultMMUConfig() MMUConfig {
	return MMUConfig{Sv39: true, Sv48: true, PAWidth: 40, PBMT: true, Svnapot: true}
}

// Translation 是一次成功翻译的结果。
type Translation struct {
	PAddr    uint64 // 物理地址（已按 PAWidth 截断）
	PBMT     uint8  // Svpbmt 属性（0=PMA，1=NC，2=IO；未使能时恒 0）
	PageSize uint64 // 命中页尺寸：4KiB/64KiB/2MiB/1GiB/512GiB；Bare 恒 0
	PTEAddr  uint64 // 叶子 PTE 的物理地址（A/D 回写点；Bare 恒 0）
	PTE      uint64 // 叶子 PTE 原值（更新 A/D 之前）
	Napot    bool   // 是否命中 Svnapot 扩展表项
}

// ptwPriv 是页表隐式访问（PTE 读与 A/D 回写）做 PMP 判定时使用的特权级。
//
// RISC-V Privileged Spec §3.7.2 明文：「The effective privilege mode for
// implicit page-table accesses is S」；OPENPIF 手册只说「检查该地址是否具有
// PMP 读权限」未给特权级，MAS 按 S 落定（spec/design/mas_memory.md §9
// M-M-14），RTL `openpif_mmu.sv` 的 MM_PMP_CHK/MM_PMP_WR 同样选 PRIV_S。
// 因此这里 MUST 与 RTL 同口径，且与发起请求的 U/S 无关。
const ptwPriv = PrivS

// MMU 是一个 hart 的分页单元。它读取该 hart 的 satp/mstatus/menvcfg，
// 通过总线访问页表，并把最终物理地址交给 PMP 判定。
type MMU struct {
	core *Core
	cfg  MMUConfig
	pmp  *PMP

	// fetchFault 记录最近一次 Fetch 的失败原因，供 core.go 的取指错误分支
	// 精确选择 cause（页错误 12 vs 访问错误 1）。成功取指后清空。
	fetchFault *MemFault
	// pteUpdates 统计 A/D 硬件回写次数，便于测试断言「确实走了硬件置位」。
	pteUpdates uint64
}

// NewMMU 在 hart 上构造 MMU（默认配置）。PMP 需另经 AttachPMP 挂接；
// 通常直接使用 AttachMMU(c) 一步完成。
func NewMMU(c *Core, cfg MMUConfig) *MMU {
	if cfg.PAWidth != 40 && cfg.PAWidth != 48 {
		cfg.PAWidth = 40 // A-23：默认 PA40；非法取值按默认处理
	}
	return &MMU{core: c, cfg: cfg}
}

// Config 返回 MMU 的静态配置副本。
func (m *MMU) Config() MMUConfig { return m.cfg }

// PMP 返回挂接的 PMP（可能为 nil）。
func (m *MMU) PMP() *PMP { return m.pmp }

// AttachPMP 挂接 PMP。为 nil 表示不做物理地址保护（等价于全部放行）。
func (m *MMU) AttachPMP(p *PMP) { m.pmp = p }

// PTEUpdates 返回 A/D 硬件回写的累计次数。
func (m *MMU) PTEUpdates() uint64 { return m.pteUpdates }

// InvalidateTLB 是 TLB 失效入口。
//
// 功能级模型不做 TLB 缓存（每次访问都走查页表），所以本函数是空实现；
// sfence.vma/sinval.vma 的同步语义由此天然满足（A-36）。
func (m *MMU) InvalidateTLB() {}

// ── CSR 视图（只读） ────────────────────────────────────────────────

// mstatus 返回 mstatus 的架构读值。
func (m *MMU) mstatus() uint64 {
	if v, ok := m.core.CSRRead(isa.CSRMstatus); ok {
		return v
	}
	return 0
}

// satp 返回 satp 的落库值。
func (m *MMU) satp() uint64 {
	if v, ok := m.core.CSRRead(isa.CSRSatp); ok {
		return v
	}
	return 0
}

// menvcfg 返回 menvcfg 的架构读值（Svpbmt 的 PBMTE 门控）。
func (m *MMU) menvcfg() uint64 {
	if v, ok := m.core.CSRRead(isa.CSRMenvcfg); ok {
		return v
	}
	return 0
}

// EffectivePriv 返回本次访问实际生效的特权级。
//
// mstatus.MPRV=1 且当前处于 M 模式时，数据访问（load/store）按 MPP 的特权级
// 执行；取指不受 MPRV 影响（RISC-V Privileged Spec §3.1.6.3）。
func (m *MMU) EffectivePriv(acc AccessType) Priv {
	p := m.core.Priv
	if p != PrivM || acc == AccessFetch {
		return p
	}
	ms := m.mstatus()
	if ms&isa.MstatusMPRV == 0 {
		return PrivM
	}
	switch (ms & isa.MstatusMPP) >> isa.MstatusMPPShift {
	case uint64(PrivU):
		return PrivU
	case uint64(PrivS):
		return PrivS
	case uint64(PrivM):
		return PrivM
	}
	// MPP=2'b10 是保留编码；WARL 已归一，这里按 U 处理（防御性）。
	return PrivU
}

// ── 翻译主流程 ──────────────────────────────────────────────────────

// Translate 翻译并检查一次访问：返回物理地址与页属性，或一个已定好
// cause/tval 的 MemFault（调用方负责经 Trap 投递）。
//
// size 是本次访问的字节数，用于 PMP 的区域覆盖判定与跨界拒绝。
func (m *MMU) Translate(vaddr uint64, acc AccessType, size uint) (Translation, *MemFault) {
	eff := m.EffectivePriv(acc)
	if eff == PrivM {
		// M 模式不做分页翻译（只受 PMP 约束）。
		return m.identity(vaddr, acc, size, eff)
	}
	mode := SatpModeOf(m.satp())
	switch mode {
	case SatpSv39:
		if m.cfg.Sv39 {
			return m.walk(vaddr, acc, size, eff, 3)
		}
	case SatpSv48:
		if m.cfg.Sv48 {
			return m.walk(vaddr, acc, size, eff, 4)
		}
	}
	// Bare 或实现中不存在的 MODE：按 Bare 处理。
	// （satp.MODE 的 WARL 归一属写入侧职责；这里做防御性降级，避免把
	//  未实现的模式误报成页错误而让软件无法恢复。）
	return m.identity(vaddr, acc, size, eff)
}

// identity 是恒等映射路径（Bare / M 模式）：只做 PMP 检查。
func (m *MMU) identity(vaddr uint64, acc AccessType, size uint, eff Priv) (Translation, *MemFault) {
	if !m.pmpAllow(vaddr, size, acc, eff) {
		return Translation{}, &MemFault{Cause: accessFaultCause(acc), Tval: vaddr}
	}
	return Translation{PAddr: vaddr}, nil
}

// pmpAllow 是 PMP 判定的内部封装：未挂接 PMP 时全部放行。
func (m *MMU) pmpAllow(paddr uint64, size uint, acc AccessType, priv Priv) bool {
	if m.pmp == nil {
		return true
	}
	return m.pmp.Check(paddr, size, acc, priv)
}

// walk 执行页表走查（levels = 3 为 Sv39，4 为 Sv48）。
func (m *MMU) walk(vaddr uint64, acc AccessType, size uint, eff Priv, levels int) (Translation, *MemFault) {
	vaBits := 12 + 9*levels
	// 虚拟地址高位的符号扩展检查（两段式检索要求高位全等于 bit[vaBits-1]）。
	shift := uint(64 - vaBits)
	if int64(vaddr<<shift)>>shift != int64(vaddr) {
		return Translation{}, &MemFault{Cause: pageFaultCause(acc), Tval: vaddr}
	}

	tableAddr := (m.satp() & satpPPNMask) << 12
	for i := levels - 1; i >= 0; i-- {
		vpn := (vaddr >> (12 + 9*uint(i))) & 0x1ff
		pteAddr := tableAddr + vpn*8
		// 第 1 步：页表访问本身是 S 模式隐式读（§3.7.2 / M-M-14），受 PMP 约束。
		if !m.pmpAllow(pteAddr, 8, AccessLoad, ptwPriv) {
			return Translation{}, &MemFault{Cause: accessFaultCause(acc), Tval: vaddr}
		}
		pte, ok := m.core.Bus.Load(pteAddr, 8)
		if !ok {
			// 页表所在物理地址不可访问：访问错误（不是页错误）。
			return Translation{}, &MemFault{Cause: accessFaultCause(acc), Tval: vaddr}
		}
		// 无效表项：V=0，或 R=0 且 W=1（保留组合，表 6.5）。
		if pte&pteV == 0 || (pte&pteR == 0 && pte&pteW != 0) {
			return Translation{}, &MemFault{Cause: pageFaultCause(acc), Tval: vaddr}
		}
		if pte&(pteR|pteX) != 0 {
			return m.leaf(pte, pteAddr, i, vaddr, acc, size, eff)
		}
		// 非叶子表项：继续下一级。
		if i == 0 {
			return Translation{}, &MemFault{Cause: pageFaultCause(acc), Tval: vaddr}
		}
		tableAddr = ptePPN(pte) << 12
	}
	// levels 级走完仍无叶子（防御性分支，正常流程不会到达）。
	return Translation{}, &MemFault{Cause: pageFaultCause(acc), Tval: vaddr}
}

// leaf 处理叶子表项：地址合成（普通页/超页/NAPOT）、PBMT 译码、
// 权限检查、PMP 检查与 A/D 硬件置位。
func (m *MMU) leaf(pte, pteAddr uint64, level int, vaddr uint64, acc AccessType, size uint, eff Priv) (Translation, *MemFault) {
	t := Translation{PTEAddr: pteAddr, PTE: pte}
	ppn := ptePPN(pte)

	switch {
	case pte&pteN != 0 && pte&xtMTMask == 0: // Svnapot（A-47：无使能位，N=1 即生效；A-220：XT 遗留 MT 编码位非零时 bit63 不算 N）
		if !m.cfg.Svnapot || level != 0 || ppn&0xf != 1<<(svNapot64KBits-1) {
			// 手册表 6.3：只有「最低级 + pte.ppn[0] 形如 xxxx1000」的 64 KiB
			// 组合合法，其余 NAPOT 组合视为保留 → 页错误、表项无效。
			return t, &MemFault{Cause: pageFaultCause(acc), Tval: vaddr}
		}
		t.Napot = true
		t.PageSize = 64 << 10
		ppn = (ppn &^ 0xf) | ((vaddr >> 12) & 0xf)
		t.PAddr = ppn<<12 | (vaddr & 0xfff)

	case level > 0: // 超页：PPN 的低 9×level 位必须为 0
		if ppn&((1<<(9*uint(level)))-1) != 0 {
			return t, &MemFault{Cause: pageFaultCause(acc), Tval: vaddr}
		}
		t.PageSize = 1 << (12 + 9*uint(level))
		t.PAddr = ppn<<12 | (vaddr & (t.PageSize - 1))

	default: // 4 KiB 普通页
		t.PageSize = 4 << 10
		t.PAddr = ppn<<12 | (vaddr & 0xfff)
	}

	// PA40 配置：PTE 采用 PA48 布局，物理地址取低 40 位（A-45）。
	t.PAddr &= (uint64(1) << m.cfg.PAWidth) - 1

	// Svpbmt：menvcfg.PBMTE=0 时 PTE 的 PBMT 按 PMA 忽略（A-47）。
	pbmt := uint8((pte & ptePBMTMask) >> ptePBMTShift)
	if m.cfg.PBMT && m.menvcfg()&menvcfgPBMTE != 0 {
		// mode 3（表 6.4「保留，未来定义」）按 PMA 处理，**不**报页错误（A-216 修订）：
		// 厂商 A 遗留内存类型编码 bits[62:60]=111（_PAGE_PMA_CUST）落在本字段，
		// Linux 在 alternatives patching 之前建立的 trampoline 页表必然带这三位。
		if pbmt != 3 {
			t.PBMT = pbmt
		}
	}

	if !m.checkPerm(pte, acc, eff) {
		return t, &MemFault{Cause: pageFaultCause(acc), Tval: vaddr}
	}
	if !m.pmpAllow(t.PAddr, size, acc, eff) {
		return t, &MemFault{Cause: accessFaultCause(acc), Tval: vaddr}
	}
	if fa := m.updateAD(t, acc, vaddr); fa != nil {
		return t, fa
	}
	return t, nil
}

// checkPerm 判定 PTE 的 X/W/R/U 是否允许本次访问（表 6.5 + mstatus.SUM/MXR）。
func (m *MMU) checkPerm(pte uint64, acc AccessType, eff Priv) bool {
	ms := m.mstatus()
	// XWR 与访问类型的对应：取指要 X；读要 R（MXR=1 时 X 亦可）；写要 W。
	switch acc {
	case AccessFetch:
		if pte&pteX == 0 {
			return false
		}
	case AccessLoad:
		perm := pte&pteR != 0
		if !perm && ms&isa.MstatusMXR != 0 && pte&pteX != 0 {
			perm = true
		}
		if !perm {
			return false
		}
	case AccessStore:
		if pte&pteW == 0 {
			return false
		}
	}
	// U 位与特权级：U 模式只能访问 U 页；S 模式访问 U 页要求 SUM=1，
	// 且 SUM 只放宽数据访问，不放宽取指（Privileged Spec §4.1.1 / §3.1.6.3）。
	isUser := pte&pteU != 0
	switch eff {
	case PrivU:
		return isUser
	case PrivS:
		if !isUser {
			return true
		}
		return acc != AccessFetch && ms&isa.MstatusSUM != 0
	}
	return true
}

// updateAD 实现 A-48：A/D 由硬件置位、不产生 page fault。
//   - 任何成功翻译都把 A 置 1；
//   - store 额外把 D 置 1。
//
// 回写是对页表的隐式 S 模式写（§3.7.2 / M-M-14），同样受 PMP 约束；
// 写失败按访问错误处理。
func (m *MMU) updateAD(t Translation, acc AccessType, vaddr uint64) *MemFault {
	want := t.PTE | pteA
	if acc == AccessStore {
		want |= pteD
	}
	if want == t.PTE {
		return nil
	}
	if !m.pmpAllow(t.PTEAddr, 8, AccessStore, ptwPriv) {
		return &MemFault{Cause: accessFaultCause(acc), Tval: vaddr}
	}
	if !m.core.Bus.Store(t.PTEAddr, 8, want) {
		return &MemFault{Cause: accessFaultCause(acc), Tval: vaddr}
	}
	m.pteUpdates++
	return nil
}

// ── 访存入口（翻译 + 总线访问） ─────────────────────────────────────

// Fetch 取指：翻译 + PMP + 物理读。失败时把原因记入 fetchFault 并返回
// (0, fault)；成功时清空 fetchFault。低半字总会返回（与 core.Fetch32 一致），
// 高半字不可读时按 16 位指令处理。
func (m *MMU) Fetch(pc uint64) (uint32, *MemFault) {
	loTr, fa := m.Translate(pc, AccessFetch, 2)
	if fa != nil {
		m.fetchFault = fa
		return 0, fa
	}
	lo, ok := m.core.Bus.Load(loTr.PAddr, 2)
	if !ok {
		fa = &MemFault{Cause: isa.CauseInsnAccessFault, Tval: pc}
		m.fetchFault = fa
		return 0, fa
	}
	// 高半字单独翻译：跨页取指时两半可能落在不同物理页。
	hiTr, fa := m.Translate(pc+2, AccessFetch, 2)
	m.fetchFault = nil
	if fa != nil {
		return uint32(lo), nil
	}
	hi, ok := m.core.Bus.Load(hiTr.PAddr, 2)
	if !ok {
		return uint32(lo), nil
	}
	return uint32(lo) | uint32(hi)<<16, nil
}

// FetchFault 返回最近一次 Fetch 的失败原因；没有记录时按取指访问错误处理。
func (m *MMU) FetchFault(pc uint64) (cause, tval uint64) {
	if m.fetchFault != nil {
		return m.fetchFault.Cause, m.fetchFault.Tval
	}
	return isa.CauseInsnAccessFault, pc
}

// pmaSO 判定物理地址是否落在 SO（Device / 强序）段（A-42/A-44 冻结的 8 段）。
//
// 与 RTL 的 `openpif_core_defs_pkg::openpif_pma_so()` 逐段一致：段 0/3/5/7 是
// cacheable，段 1/2/4/6 是 SO。改一处 MUST 同步另一处。
func pmaSO(pa uint64) bool {
	switch {
	case pa < 0x00_0100_0000:
		return false // 段 0：SRAM / cacheable
	case pa < 0x00_0200_0000:
		return true // 段 1：print 等特殊函数写
	case pa < 0x00_8000_0000:
		return true // 段 2：APB
	case pa < 0x00_B000_0000:
		return false // 段 3：cacheable
	case pa < 0x00_FFFF_F000:
		return true // 段 4：Device
	case pa < 0x40_0000_0000:
		return false // 段 5：cacheable
	case pa < 0x50_0000_0000:
		return true // 段 6：Device
	default:
		return false // 段 7：cacheable（PA40 上界内）
	}
}

// Load 数据读：翻译 + PMP + 物理读。
//
// **A-150**：命中 SO（Device/强序）段的**数据**访问按「强序旁路」处理 ——
// 不进 cache、**不报 access fault**、读回 0（等价硬件把事务发到总线后由设备
// 侧吸收）。取指与 PTW 的 PTE 读仍按 SO 拒绝（它们走 Bus.Load/Store，不经过本函数）。
func (m *MMU) Load(vaddr uint64, size uint) (uint64, *MemFault) {
	tr, fa := m.Translate(vaddr, AccessLoad, size)
	if fa != nil {
		return 0, fa
	}
	if !m.core.Bus.Mapped(tr.PAddr, size) {
		if pmaSO(tr.PAddr) {
			return 0, nil // A-150：强序旁路，读 0、不 fault
		}
		return 0, &MemFault{Cause: isa.CauseLoadAccessFault, Tval: vaddr}
	}
	return m.core.Bus.Read(tr.PAddr, size), nil
}

// Store 数据写：翻译 + PMP + 物理写。
// 写路径走 Bus.Write，因此 tohost 观察钩子照常生效。
// **A-150**：SO 段的**数据**写按「强序旁路」吸收（写忽略、不 fault）。
func (m *MMU) Store(vaddr uint64, size uint, val uint64) *MemFault {
	tr, fa := m.Translate(vaddr, AccessStore, size)
	if fa != nil {
		return fa
	}
	if !m.core.Bus.Mapped(tr.PAddr, size) {
		if pmaSO(tr.PAddr) {
			return nil // A-150：强序旁路，写忽略、不 fault
		}
		return &MemFault{Cause: isa.CauseStoreAccessFault, Tval: vaddr}
	}
	m.core.Bus.Write(tr.PAddr, size, uint(val))
	return nil
}
