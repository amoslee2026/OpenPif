// 本文件实现物理内存保护（PMP）与 Smepmp（ePMP）：表项编码（OFF/TOR/NA4/NAPOT）、
// 区域解码（A-46：NAPOT 以 pmpaddr bit9 参与匹配、bit[8:0] 忽略）、
// 锁定语义（pmpcfg.L / mseccfg.RLB）、M/S/U 权限矩阵，以及表 19.1 的
// MML 逐行规则。
//
// 状态与所有权：
//   - pmpcfg / pmpaddr / mseccfg 的**落库**仍在 CSR 文件（csr_defs.go，CSR 轨所有），
//     本文件不重复登记 CSR。
//   - 锁定语义需要「按写入顺序」判定（先写地址再写 L 合法；先写 L 再改地址非法），
//     所以本文件在运行期把已登记的 CSRDef.Write 包装一层过滤器
//     （installPMPHooks，只在首次构造 PMP 时执行一次），而不是修改 csr_defs.go。
//     过滤器直接拒绝非法写入（返回锁定值），因此落库值与影子副本始终一致。
//   - 表项数量可配置（8/16/32/64，手册 §6.4.1），默认 16。
//
// @spec-ref R3S1 §6.4.1–§6.4.2（PDF p84–p87）、表 6.7/6.8；§19.1.4.2（PDF p375–p376）
// 表 19.1；spec/ip/memory_model.md §4.1–§4.6；spec/design/assumptions.md#A-46。
// @agent-caution
//   - NA4（A=2'b10）按手册表 6.7 的说明**不支持**：CSR 写入侧（writePMPCfg）
//     已把 NA4 归一为 OFF；本文件的解码函数对 NA4 同样按「不匹配」处理，
//     双重保证 NA4 不会产生 4 字节粒度的保护区。
//   - 手册 §6.4.2.2 正文「bit[9:0] 不参与鉴权」与表 6.8「bit9 参与」冲突，
//     按 A-46 取表 6.8：NAPOT 解码把 pmpaddr[8:0] 视为恒 1，bit9 参与编码。
//   - installPMPHooks 会改写全局 CSRDefs 中的 Write 字段（不新增登记，不 panic）。
//     未挂接 PMP 的 hart 走原钩子，行为不变。
package cpu

import "sync"

// PMP 表项配置字节（pmpcfg）的位域，见 R3S1 表 6.7。
const (
	// PMPR 匹配地址可读。
	PMPR uint8 = 1 << 0
	// PMPW 匹配地址可写。
	PMPW uint8 = 1 << 1
	// PMPX 匹配地址可执行。
	PMPX uint8 = 1 << 2
	// PMPL 锁定：置 1 后表项不可修改，且所有模式都按 R/W/X 判定。
	PMPL uint8 = 1 << 7

	// pmpAFieldMask / pmpAShift 定位 A[1:0]（bit4:3）。
	pmpAFieldMask uint8 = 0x18
	pmpAShift           = 3
)

// PMP 地址匹配模式（pmpcfg.A 字段，R3S1 表 6.7）。
//
// 常量是**已定位**的配置字节位型（A 字段占 bit4:3），因此可直接与
// PMPR/PMPW/PMPX/PMPL 位或拼成合法配置字节。
const (
	// PMPAddrOff 表项无效。
	PMPAddrOff uint8 = 0 << pmpAShift
	// PMPAddrTor 区间上界（下界取前一个表项的 pmpaddr）。
	PMPAddrTor uint8 = 1 << pmpAShift
	// PMPAddrNA4 4 字节区间；手册**不支持**该模式（表 6.7 说明）。
	PMPAddrNA4 uint8 = 2 << pmpAShift
	// PMPAddrNapot 自然对齐的 2 的幂区间（最小 4 KiB）。
	PMPAddrNapot uint8 = 3 << pmpAShift
)

// PMPAddrModeName 返回 A 字段（未移位的 0..3）的可读名字。
func PMPAddrModeName(a uint8) string {
	switch a {
	case PMPAddrOff:
		return "OFF"
	case PMPAddrTor:
		return "TOR"
	case PMPAddrNA4:
		return "NA4"
	case PMPAddrNapot:
		return "NAPOT"
	}
	return "?"
}

// PMP CSR 地址与位域（本文件自带一份，避免与 csr_defs.go 的私有常量重名）。
const (
	pmpCSRCfgBase  uint16 = 0x3a0 // pmpcfg0/2/4/.../14
	pmpCSRAddrBase uint16 = 0x3b0 // pmpaddr0..63
	pmpCSRMseccfg  uint16 = 0x747 // mseccfg（Smepmp）

	// mseccfg 字段（图 19.8 OCR 残缺，按标准布局 bit0/1/2 建模，见 memory_model §4.5）。
	pmpMseccfgMML  uint64 = 1 << 0 // Machine Mode Lockdown
	pmpMseccfgMMWP uint64 = 1 << 1 // Machine Mode Whitelist Policy
	pmpMseccfgRLB  uint64 = 1 << 2 // Rule Locking Bypass
	pmpMseccfgMask uint64 = pmpMseccfgMML | pmpMseccfgMMWP | pmpMseccfgRLB

	// pmpAddrGranuleMask 掩掉 pmpaddr 的 bit[8:0]：OPENPIF 最小粒度 4 KiB（§6.4.2.2）。
	pmpAddrGranuleMask uint64 = 0x1ff

	// pmpNapotBits 是 pmpaddr 的实现位宽（PA_W=40 ⇒ pmpaddr = PA[39:2]，38 bit）。
	pmpNapotBits = 38

	// fullPhysLimit 是「整个物理地址空间」的上界（覆盖 40 bit PA）。
	fullPhysLimit uint64 = 1 << 40
)

// PMPConfig 是 PMP 的静态配置。
type PMPConfig struct {
	// Entries 是表项数量：手册允许 8/16/32/64（§6.4.1），默认 16。
	Entries int
	// Smepmp 表示是否实现 EPMP（手册表 1.1 中为可配置项）。
	// 未实现时 mseccfg 与表 19.1 规则不生效（§4.5）。
	Smepmp bool
}

// DefaultPMPConfig 返回默认配置：16 表项 + EPMP（手册声明支持扩展 PMP）。
func DefaultPMPConfig() PMPConfig { return PMPConfig{Entries: 16, Smepmp: true} }

// PMPEntry 是表项快照（供测试与调试）。
type PMPEntry struct {
	Addr   uint64 // pmpaddr 落库值（address[PA-1:2]）
	Cfg    uint8  // 配置字节
	Mode   uint8  // A 字段（已定位的位型，与 PMPAddr* 常量同域）
	Locked bool   // L 位
}

// PMP 是一个 hart 的物理内存保护单元。
type PMP struct {
	core *Core
	cfg  PMPConfig

	// 影子副本：写入过滤器据此判定锁定，判定路径据此解码区间。
	cfgSh   [64]uint8
	addrSh  [64]uint64
	mseccfg uint64
}

// NewPMP 构造 PMP、安装写入过滤器并从 CSR 拉取一次初值。
func NewPMP(c *Core, cfg PMPConfig) *PMP {
	if cfg.Entries < 8 || cfg.Entries > 64 {
		cfg.Entries = 16
	}
	p := &PMP{core: c, cfg: cfg}
	installPMPHooks()
	pmpRegistry.Store(c, p)
	p.Sync()
	return p
}

// Config 返回 PMP 的静态配置副本。
func (p *PMP) Config() PMPConfig { return p.cfg }

// SmepmpEnabled 表示 EPMP（mseccfg + 表 19.1）是否生效。
func (p *PMP) SmepmpEnabled() bool { return p.cfg.Smepmp }

// Mseccfg 返回当前生效的 mseccfg 值（锁定归一之后的视图）。
func (p *PMP) Mseccfg() uint64 { return p.mseccfg }

// Entries 返回表项快照（最多 Config().Entries 项）。
func (p *PMP) Entries() []PMPEntry {
	p.Sync()
	out := make([]PMPEntry, p.cfg.Entries)
	for i := range out {
		c := p.cfgSh[i]
		out[i] = PMPEntry{Addr: p.addrSh[i], Cfg: c, Mode: c & pmpAFieldMask, Locked: c&PMPL != 0}
	}
	return out
}

// ── CSR 视图 ────────────────────────────────────────────────────────

// cfgCSRFor 返回表项 i 所在的 pmpcfg CSR 地址。
func cfgCSRFor(i int) uint16 { return pmpCSRCfgBase + uint16(2*(i/8)) }

// cfgByteShift 返回表项 i 在其 pmpcfg 寄存器内的字节位移。
func cfgByteShift(i int) uint { return uint(i%8) * 8 }

// cfgByteFrom 从 pmpcfg 的 64 位落库值取第 i 个字节。
func cfgByteFrom(v uint64, i int) uint8 { return uint8(v >> cfgByteShift(i)) }

// setCfgByte 把 pmpcfg 寄存器值中第 i 个字节替换为 b。
func setCfgByte(v uint64, i int, b uint8) uint64 {
	sh := cfgByteShift(i)
	return v&^(uint64(0xff)<<sh) | uint64(b)<<sh
}

// readCfg 读取表项 i 的配置字节。
func (p *PMP) readCfg(i int) uint8 {
	v, ok := p.core.CSRRead(cfgCSRFor(i))
	if !ok {
		return 0
	}
	return cfgByteFrom(v, i)
}

// readAddr 读取表项 i 的 pmpaddr。
func (p *PMP) readAddr(i int) uint64 {
	v, ok := p.core.CSRRead(pmpCSRAddrBase + uint16(i))
	if !ok {
		return 0
	}
	return v
}

// Sync 把 CSR 落库值同步到影子副本。写入过滤器保证了落库值已满足锁定规则，
// 因此这里是单向拉取（不做事后回滚）。
func (p *PMP) Sync() {
	if p.cfg.Smepmp {
		if v, ok := p.core.CSRRead(pmpCSRMseccfg); ok {
			p.mseccfg = v & pmpMseccfgMask
		}
	}
	for i := range p.cfg.Entries {
		p.cfgSh[i] = p.readCfg(i)
		p.addrSh[i] = p.readAddr(i)
	}
}

// ── 写入过滤器（锁定语义的唯一执行点） ──────────────────────────────

// pmpHookOnce 保证全局 CSRDefs 只被包装一次。
var pmpHookOnce sync.Once

// installPMPHooks 把 pmpcfg/pmpaddr/mseccfg 的写钩子包一层 PMP 过滤器。
//
// @agent-caution 这是对全局 CSRDefs 的**运行期包装**（不新增登记、不改 csr_defs.go）。
// 未挂接 PMP 的 hart（corePMP 返回 nil）直接走原钩子，行为与此前完全一致。
func installPMPHooks() {
	pmpHookOnce.Do(func() {
		for r := range 8 {
			wrapCSRWrite(pmpCSRCfgBase+uint16(2*r), func(p *PMP, _, in uint64) uint64 {
				return p.filterCfgWrite(r, in)
			})
		}
		for i := range 64 {
			wrapCSRWrite(pmpCSRAddrBase+uint16(i), func(p *PMP, _, in uint64) uint64 {
				return p.filterAddrWrite(i, in)
			})
		}
		wrapCSRWrite(pmpCSRMseccfg, func(p *PMP, _, in uint64) uint64 {
			return p.filterMseccfgWrite(in)
		})
	})
}

// wrapCSRWrite 把 addr 的写钩子包装成「先原钩子、再 PMP 过滤」。
func wrapCSRWrite(addr uint16, filter func(p *PMP, old, in uint64) uint64) {
	d := CSRDefs[addr]
	if d == nil {
		return // 该 CSR 未登记：不包装（避免凭空造寄存器）
	}
	prev := d.Write
	d.Write = func(c *Core, old, in uint64) uint64 {
		v := in
		if prev != nil {
			v = prev(c, old, in)
		}
		if p := corePMP(c); p != nil {
			v = filter(p, old, v)
		}
		return v
	}
}

// pmpRegistry 按 hart 记录已构造的 PMP（独立于 MMU 是否挂接，
// 这样单测/CLI 可以只构造 PMP）。写入过滤器用它定位当前 hart 的 PMP。
var pmpRegistry sync.Map // map[*Core]*PMP

// detachPMP 解除 hart 与 PMP 的关联（hart 回收或 DetachMMU 时调用）。
// 不清理会让写入过滤器继续对已摘除的 hart 施加上一次会话的锁定状态。
func detachPMP(c *Core) {
	if c != nil {
		pmpRegistry.Delete(c)
	}
}

// corePMP 返回 hart 的 PMP；未构造返回 nil（过滤器旁路）。
func corePMP(c *Core) *PMP {
	if c == nil {
		return nil
	}
	if v, ok := pmpRegistry.Load(c); ok {
		return v.(*PMP)
	}
	return nil
}

// filterCfgWrite 过滤一次 pmpcfg 寄存器写入（reg 为寄存器序号 0..7）。
//   - L=1 且 RLB=0 的表项字节不可修改（含 L 位本身）；
//   - 其余字节正常落库。
func (p *PMP) filterCfgWrite(reg int, in uint64) uint64 {
	v := in
	for j := range 8 {
		i := reg*8 + j
		if i >= p.cfg.Entries {
			break
		}
		b := cfgByteFrom(v, i)
		if b == p.cfgSh[i] {
			continue
		}
		if p.cfgSh[i]&PMPL != 0 && p.rlb() == 0 {
			v = setCfgByte(v, i, p.cfgSh[i]) // 拒绝：保留锁定值
			continue
		}
		p.cfgSh[i] = b
	}
	return v
}

// filterAddrWrite 过滤一次 pmpaddr 写入。
//   - 自身 L=1 的表项不可改地址；
//   - 后一个表项是「锁定 TOR」时，本表项地址也不可改（§6.4.2.1）。
func (p *PMP) filterAddrWrite(i int, in uint64) uint64 {
	if i >= p.cfg.Entries {
		return in // 超出实现表项数：CSR 仍可读写，但不参与鉴权
	}
	if p.rlb() == 0 && (p.cfgSh[i]&PMPL != 0 || p.torPredecessorLocked(i)) {
		return p.addrSh[i]
	}
	p.addrSh[i] = in
	return in
}

// filterMseccfgWrite 过滤一次 mseccfg 写入：
//   - MML / MMWP 一旦置位只能硬复位（粘滞）；
//   - 存在 L=1 表项且 RLB=0 时整个 mseccfg 冻结（RLB 也不能再置位）。
func (p *PMP) filterMseccfgWrite(in uint64) uint64 {
	if !p.cfg.Smepmp {
		return in
	}
	v := in & pmpMseccfgMask
	if p.mseccfg&pmpMseccfgMML != 0 {
		v |= pmpMseccfgMML
	}
	if p.mseccfg&pmpMseccfgMMWP != 0 {
		v |= pmpMseccfgMMWP
	}
	if p.mseccfg&pmpMseccfgRLB == 0 && p.anyLocked() {
		v = p.mseccfg // 冻结
	}
	p.mseccfg = v
	return v
}

// rlb 返回 mseccfg.RLB（Rule Locking Bypass）。RLB=1 时 L 位仍可编辑。
func (p *PMP) rlb() uint64 {
	if !p.cfg.Smepmp {
		return 0
	}
	return p.mseccfg & pmpMseccfgRLB
}

// anyLocked 判断是否已存在 L=1 的表项。
func (p *PMP) anyLocked() bool {
	for i := range p.cfg.Entries {
		if p.cfgSh[i]&PMPL != 0 {
			return true
		}
	}
	return false
}

// torPredecessorLocked 判断表项 i 是否因「后一个表项是锁定的 TOR」而地址锁定
// （R3S1 §6.4.2.1：L=1 的 TOR 表项，其前一个表项的地址寄存器也不可修改）。
func (p *PMP) torPredecessorLocked(i int) bool {
	j := i + 1
	if j >= p.cfg.Entries {
		return false
	}
	c := p.cfgSh[j]
	return c&PMPL != 0 && c&pmpAFieldMask == PMPAddrTor
}

// ── 区域解码（表 6.8） ─────────────────────────────────────────────

// rangeOf 返回表项 i 的保护区 [lo, hi)。ok=false 表示该表项不参与匹配
// （OFF、不支持的 NA4、以及保留的「全 1」NAPOT 编码）。
func (p *PMP) rangeOf(i int) (lo, hi uint64, ok bool) {
	c := p.cfgSh[i]
	switch c & pmpAFieldMask {
	case PMPAddrTor:
		if i == 0 {
			lo = 0
		} else {
			lo = (p.addrSh[i-1] &^ pmpAddrGranuleMask) << 2
		}
		hi = (p.addrSh[i] &^ pmpAddrGranuleMask) << 2
		return lo, hi, hi > lo
	case PMPAddrNapot:
		return napotRange(p.addrSh[i])
	default:
		// OFF 与 NA4（手册不支持，表 6.7 说明）都不产生保护区。
		return 0, 0, false
	}
}

// napotRange 解码 NAPOT 编码的 pmpaddr 为 [lo, hi)。
//
// A-46：pmpaddr[8:0] 不参与匹配（按 4 KiB 粒度视为全 1），bit9 参与编码。
// 于是「低位连续 1 的个数 ones」从 9 起算：ones=9 → 4 KiB，ones=10 → 8 KiB，……
// 编码全 1（pmpaddr 全部位为 1）覆盖整个地址空间：priv spec NAPOT 的定义使
// size = 2^(ones+3) 超过实现位宽 ⇒ 视为 base=0、覆盖全空间。OpenSBI
// `pmp_set(log2len=XLEN)` 正是写 pmpaddr=-1 给 domain 开整空间 RWX。
func napotRange(addr uint64) (lo, hi uint64, ok bool) {
	a := addr | pmpAddrGranuleMask
	ones := 0
	for ones < pmpNapotBits && a&(uint64(1)<<uint(ones)) != 0 {
		ones++
	}
	if ones >= pmpNapotBits {
		// @spec-why 全 1 = 覆盖整个物理地址空间（不是「保留、不匹配」）。
		return 0, fullPhysLimit, true
	}
	size := uint64(1) << uint(ones+3)
	lo = (a &^ ((uint64(1) << uint(ones)) - 1)) << 2
	return lo, lo + size, true
}

// ── 判定 ────────────────────────────────────────────────────────────

// Check 判定 priv 模式对物理地址 [paddr, paddr+size) 做 acc 访问是否允许。
//
// R3S1 §6.4 的规则组合：
//   - 命中表项按最低编号优先；访问必须**完整落在**命中区间内，跨界的访问
//     一律拒绝（PMP 不支持跨区访问）。
//   - 未命中任何表项：M 模式放行（MMWP=1 时拒绝），S/U 模式拒绝。
//   - 命中表项 L=0：M 模式放行，S/U 按 R/W/X 判定。
//   - 命中表项 L=1：所有模式都按 R/W/X 判定。
//   - EPMP + MML=1：改用表 19.1 的 16 行矩阵；未命中一律拒绝。
func (p *PMP) Check(paddr uint64, size uint, acc AccessType, priv Priv) bool {
	if size == 0 {
		return true
	}
	p.Sync()

	idx, lo, hi := p.matchEntry(paddr)
	if idx < 0 {
		if p.mml() {
			return false // MML=1：白名单外一律拒绝
		}
		if priv == PrivM {
			return !p.mmwp()
		}
		return false
	}
	if paddr < lo || paddr+uint64(size) > hi {
		return false // 跨界访问：PMP 不支持
	}
	c := p.cfgSh[idx]
	if p.mml() {
		return smepmpAllow(c, priv == PrivM, acc)
	}
	if c&PMPL != 0 {
		return pmpPerm(c, acc) // 锁定表项：M 也要按 R/W/X
	}
	if priv == PrivM {
		return true
	}
	return pmpPerm(c, acc)
}

// matchEntry 返回覆盖 paddr 的最低编号表项下标；未命中返回 -1。
func (p *PMP) matchEntry(paddr uint64) (idx int, lo, hi uint64) {
	for i := range p.cfg.Entries {
		l, h, ok := p.rangeOf(i)
		if !ok || paddr < l || paddr >= h {
			continue
		}
		return i, l, h
	}
	return -1, 0, 0
}

// mml / mmwp 返回 mseccfg 的 MML / MMWP 是否置位（未实现 EPMP 时恒 false）。
func (p *PMP) mml() bool {
	return p.cfg.Smepmp && p.mseccfg&pmpMseccfgMML != 0
}

func (p *PMP) mmwp() bool {
	return p.cfg.Smepmp && p.mseccfg&pmpMseccfgMMWP != 0
}

// pmpPerm 判断标准（非 MML）规则下配置字节是否允许本次访问。
func pmpPerm(c uint8, acc AccessType) bool {
	switch acc {
	case AccessFetch:
		return c&PMPX != 0
	case AccessStore:
		return c&PMPW != 0
	default:
		return c&PMPR != 0
	}
}

// smepmpPerm 是表 19.1 中一行的权限集合。
type smepmpPerm struct {
	mR, mW, mX bool // M 模式
	sR, sW, sX bool // S/U 模式
}

// smepmpTable 是 R3S1 表 19.1（PDF p375–p376）的 16 行规则，
// 下标为 L<<3 | R<<2 | W<<1 | X。
//
// @agent-caution 本表逐行照抄手册，不做「看起来更合理」的修正；
// 修改前必须先回查表 19.1 并同步 memory_model.md §4.5。
var smepmpTable = [16]smepmpPerm{
	/* 0000 */ {},
	/* 0001 */ {sX: true}, // M: 拒绝；S/U: 仅可执行
	/* 0010 */ {mR: true, mW: true, sR: true}, // M: 可读可写；S/U: 只读
	/* 0011 */ {mR: true, mW: true, sR: true, sW: true},
	/* 0100 */ {sR: true}, // M: 拒绝；S/U: 只读
	/* 0101 */ {sR: true, sX: true}, // M: 拒绝；S/U: 可读可执行
	/* 0110 */ {sR: true, sW: true}, // M: 拒绝；S/U: 可读可写
	/* 0111 */ {sR: true, sW: true, sX: true},
	/* 1000 */ {},
	/* 1001 */ {mX: true}, // M: 锁定仅可执行；S/U: 拒绝
	/* 1010 */ {mX: true, sX: true}, // 锁定共享代码段：两边都只可执行
	/* 1011 */ {mR: true, mX: true, sX: true}, // M: 可读可执行；S/U: 仅可执行
	/* 1100 */ {mR: true}, // M: 锁定只读；S/U: 拒绝
	/* 1101 */ {mR: true, mX: true}, // M: 可读可执行；S/U: 拒绝
	/* 1110 */ {mR: true, mW: true}, // M: 可读可写；S/U: 拒绝
	/* 1111 */ {mR: true, sR: true}, // 锁定共享数据段：两边都只读
}

// smepmpAllow 按表 19.1 判定：entry 配置字节 + 是否 M 模式 + 访问类型。
func smepmpAllow(c uint8, inM bool, acc AccessType) bool {
	idx := 0
	if c&PMPL != 0 {
		idx |= 8
	}
	if c&PMPR != 0 {
		idx |= 4
	}
	if c&PMPW != 0 {
		idx |= 2
	}
	if c&PMPX != 0 {
		idx |= 1
	}
	r := smepmpTable[idx]
	if inM {
		switch acc {
		case AccessFetch:
			return r.mX
		case AccessStore:
			return r.mW
		default:
			return r.mR
		}
	}
	switch acc {
	case AccessFetch:
		return r.sX
	case AccessStore:
		return r.sW
	default:
		return r.sR
	}
}
