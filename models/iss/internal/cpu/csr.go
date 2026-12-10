// 本文件实现 CSR 框架：注册表、特权级/只读判定、读写路径与 mask/WARL 钩子。
//
// 分层约定（契约 §3「CSR 框架」）：
//   - CSRDef 描述单个 CSR 的可写掩码（Mask）、读钩子（Read）、WARL 写钩子（Write）
//     与只读属性（RO）；具体寄存器实例见 csr_defs.go。
//   - CSRRead/CSRWrite 是执行器（exec_csr.go）与 trap/xret 路径（trap.go）的唯一
//     入口：只做「查表 + 掩码 + 钩子」，不做特权判断；特权判断由 CheckCSRPriv 承担。
//   - 未登记的地址视为不存在：CSRRead 返回 ok=false、CSRWrite 返回 false，
//     调用方据此投递非法指令异常。手册列出但 ISS 不建模硬件行为的寄存器
//     （Cache/ECC/PMU/触发器等）在 csr_defs.go 中登记为哑寄存器，
//     因此不会误报异常（assumptions.md#A-30、iss_matrix_csr.md §3.2）。
//
// 写路径顺序固定为：Mask 掩码 → Write 钩子 → 再次 Mask。二次掩码保证 WARL 钩子
// 无法把值写进硬件不存在的位，这是唯一一处「钩子返回值被约束」的地方。
//
// @spec-ref RISC-V Privileged Spec 1.12 §3.1（CSR 访问）；R3S1 §4.6（表 4.3–4.8）
//
// @agent-caution CSR 注册表归 CSR 轨所有，其它轨不得调用 RegisterCSR（重复登记会
// panic，作为编程错误立即暴露）。需要新增/修改 CSR 定义请走集成方协调。
package cpu

import "openpif/iss/internal/isa"

// CSRDef 描述一个 CSR 的访问属性。
//
// 字段语义：
//   - Name：寄存器助记名（用于文档与调试，不参与译码）；
//   - Mask：硬件可写位，写入值先与 Mask 相与；0 表示写入无效（如 misa），
//     ^uint64(0) 表示全 64 位可写；
//   - Read：读钩子，入参为落库原始值，返回架构读值（存放位置受限的寄存器
//     ——如 sstatus 映射 mstatus——在此做投影与只读位拼装）；nil 表示直接读落库值；
//   - Write：WARL 钩子，入参为 (旧落库值, 已 Mask 的写入值)，返回新的落库值；
//     nil 表示按 Mask 直接落库；
//   - RO：写操作是否产生非法指令异常。地址自身只读（bits[11:10]==0b11）的 CSR
//     无论 RO 取值如何都不可写。
type CSRDef struct {
	Name  string
	Mask  uint64
	Read  func(c *Core, v uint64) uint64
	Write func(c *Core, old, in uint64) uint64
	RO    bool
}

// CSRFile 是 CSR 的落库存储，按 12 位地址索引。
//
// 计算型寄存器（mcycle/minstret/sstatus/sie/sip/vl/...）的落库值可能只是
// 「视图源」或完全未用：它们的架构值由 CSRDef.Read 钩子生成。
type CSRFile struct {
	Val [4096]uint64
}

// CSRDefs 是全局 CSR 注册表，键为 12 位 CSR 地址。
// 所有登记都在包 init 阶段完成，运行期只读，因此多 hart 并发读安全。
var CSRDefs = map[uint16]*CSRDef{}

// RegisterCSR 登记一个 CSR 定义。空名字、nil 定义或重复地址都是编程错误（panic）。
func RegisterCSR(addr uint16, d *CSRDef) {
	if d == nil {
		panic("cpu: RegisterCSR 的定义为 nil")
	}
	if d.Name == "" {
		panic("cpu: RegisterCSR 的寄存器名为空")
	}
	if _, dup := CSRDefs[addr]; dup {
		panic("cpu: 重复登记 CSR 地址")
	}
	CSRDefs[addr&0xfff] = d
}

// CSRRead 返回 CSR 的架构读值。未登记的地址返回 ok=false，
// 调用方必须据此投递非法指令异常（契约 §3）。
//
// 本函数不做特权级检查：调用方先用 CheckCSRPriv 判定权限。
func (c *Core) CSRRead(addr uint16) (uint64, bool) {
	d, ok := CSRDefs[addr&0xfff]
	if !ok {
		return 0, false
	}
	v := c.CSR.Val[addr&0xfff]
	if d.Read != nil {
		v = d.Read(c, v)
	}
	return v, true
}

// CSRWrite 把 v 写入 CSR，返回是否成功。
//
// 返回 false 的两种情形：地址未登记、CSR 只读（CSRDef.RO 或地址编码只读）。
// 这两种情形都必须由调用方翻译成非法指令异常。Mask==0 的寄存器（如 misa）
// 返回 true 但不改变落库值——写无效不是异常。
func (c *Core) CSRWrite(addr uint16, v uint64) bool {
	d, ok := CSRDefs[addr&0xfff]
	if !ok {
		return false
	}
	if d.RO || isa.CSRAddrReadOnly(addr) {
		return false
	}
	old := c.CSR.Val[addr&0xfff]
	nv := v & d.Mask
	if d.Write != nil {
		nv = d.Write(c, old, nv) & d.Mask
	}
	c.CSR.Val[addr&0xfff] = nv
	return true
}

// CheckCSRPriv 判定当前特权级能否访问 addr，覆盖以下规则：
//   - 地址 bits[9:8] 编码的最小特权级（M/S/U）；
//   - mstatus.TVM 置位时 S 态访问 satp 为非法（csr.md §3.2）；
//   - mstatus.FS==0 时浮点 CSR 不可访问（Priv 1.12 §3.1.6.6）；
//   - 计数器 CSR 的授权链：S 需 mcounteren 对应位，U 还需 scounteren 对应位
//     （A-33：违规按非法指令异常处理）。
//
// 只读属性的判定不在此处：读只读 CSR 合法，写由 CSRWrite 返回 false 拒绝。
func (c *Core) CheckCSRPriv(addr uint16) bool {
	if c.Priv < Priv(isa.CSRAddrPriv(addr)) {
		return false
	}
	ms := c.csrPeek(isa.CSRMstatus)
	if addr&0xfff == isa.CSRMhartid && c.Priv != PrivM {
		// R3S1 PDF p365：mhartid 的地址编码只要求 S 态，但手册明确「非机器模式
		// 访问…导致非法指令异常」⇒ 单独加 M-only 门（与 RTL csr_mhartid_gate 同口径）。
		return false
	}
	if addr&0xfff == isa.CSRSatp && c.Priv == PrivS && ms&isa.MstatusTVM != 0 {
		return false
	}
	if isFPControlCSR(addr) && ms&isa.MstatusFS == 0 {
		return false
	}
	if bit, ok := counterCSRBit(addr); ok {
		if c.Priv == PrivM {
			return true
		}
		if c.csrPeek(isa.CSRMcounteren)&(1<<bit) == 0 {
			return false
		}
		if c.Priv == PrivU && c.csrPeek(isa.CSRScounteren)&(1<<bit) == 0 {
			return false
		}
	}
	return true
}

// isFPControlCSR 判断地址是否属于浮点控制状态（fflags/frm/fcsr）。
func isFPControlCSR(addr uint16) bool {
	switch addr & 0xfff {
	case isa.CSRFflags, isa.CSRFrm, isa.CSRFcsr:
		return true
	}
	return false
}

// counterCSRBit 返回非特权计数器 CSR（cycle/time/instret/hpmcounter3..31）
// 对应的 mcounteren/scounteren 位号。
func counterCSRBit(addr uint16) (uint, bool) {
	a := addr & 0xfff
	if a < isa.CSRCycle || a > isa.CSRCycle+0x1f {
		return 0, false
	}
	return uint(a - isa.CSRCycle), true
}

// csrPeek 返回 CSR 的落库原始值，绕过 Read 钩子与特权检查。
//
// @agent-caution 仅供包内测试构造初值与内部状态搬移（trap/xret 读取 mstatus 等）；
// 架构访问路径必须用 CSRRead，否则会漏掉只读位拼装与计算型寄存器的语义。
func (c *Core) csrPeek(addr uint16) uint64 { return c.CSR.Val[addr&0xfff] }

// csrPoke 直接改写 CSR 落库值，绕过 Mask/WARL/只读检查。
//
// @agent-caution 仅供包内测试构造初值与 trap/xret 的状态搬移；架构路径必须用
// CSRWrite，否则 WARL 约束（mepc[0]、mstatus.MPP=2b10 等）会失效。
func (c *Core) csrPoke(addr uint16, v uint64) { c.CSR.Val[addr&0xfff] = v }
