// 本文件实现 RVV 1.0 的向量架构状态：
//   - 32 个 VLEN 位向量寄存器（VecState）；
//   - vtype 解析视图（SEW / LMUL / VTA / VMA / vill）与 VLMAX 计算；
//   - 元素/掩码位读写辅助（位偏移寻址，不假设寄存器内容布局）；
//   - vl / vtype / vstart / vlenb / vxsat / vxrm / vcsr 的 CSR 挂接（兜底登记）。
//
// 存储归属：core.go（CORE 轨独占）只保留 VState 的几个标量字段（vl/vtype/
// vstart/vxsat/vxrm），没有寄存器文件，且本轨不得修改 core.go。按并行纪律，
// 寄存器文件用「导出包装类型 + 显式 Attach」接入：VecState 由 AttachVec 绑定到
// Core，内部经包级映射查询。集成时若 core.go 增加 `VR *VecState` 字段，只需让
// vecStateOf 改走该字段，本文件其余部分无需改动。
//
// 寄存器组布局（RVV 1.0 §4.4）：LMUL>1 时，组内 m 个寄存器的位串按地址递增
// 顺序串接成 m×VLEN 的位数组，元素 i 位于位偏移 i×EEW；分数 LMUL 时只使用
// 基寄存器的低位部分（可用元素数 = VLMAX < VLEN/SEW）。
//
// @spec-ref RISC-V Unprivileged ISA "V" 1.0 §3（vtype/vl/vstart）、§4（寄存器分组）、§11（向量 CSR）
// @spec-ref R3S1 §8（向量扩展，VLEN=128）
// @agent-caution
//   - 元素不跨 64 位 limb：VLEN 必须是 64 的倍数（OPENPIF 为 128），且 EEW 是
//     2 的幂且 ≤ 64，位偏移按 EEW 对齐，因此单元素必落在同一 limb 内。
//   - 本文件不写 c.X / c.F / c.PC；标量写回必须经 c.SetReg。
//   - vill=1 时任何向量指令都是非法指令（§4.2）；由 vecBegin 统一判定。
package cpu

import (
	"sync"

	"openpif/iss/internal/isa"
)

// vtype 位域（RVV 1.0 §4.2）：vlmul[2:0]、vsew[5:3]、vta[6]、vma[7]，
// 其余位保留必须为 0；vill 是 vtype 的最高位（XLEN-1）。
const (
	vtypeVLMULMask uint64 = 0x7
	vtypeVSewShift uint   = 3
	vtypeVSewMask  uint64 = 0x7 << vtypeVSewShift
	vtypeVTA       uint64 = 1 << 6
	vtypeVMA       uint64 = 1 << 7
	vtypeDefined   uint64 = 0xff    // vtype 低 8 位是全部已定义字段
	vtypeVill      uint64 = 1 << 63 // vill 固定在 XLEN-1（RV64）
	vTypeMaxSEW    uint   = 64      // ELEN=64：SEW 上限（A-17 的 V 扩展配置）
)

// 向量 CSR 与 mstatus.VS 相关的本地常量。
//
// VS[10:9] 用厂商私有位号（手册 §19.1.2.1，与 csr_defs.go 的 mstatusVS 同义）；
// 这里单独命名，避免跨轨依赖对方的私有常量名。
const (
	vecMstatusVS    uint64 = 0x3 << 9 // mstatus.VS 字段
	vecMstatusDirty uint64 = 0x3      // VS=11b：脏
)

// VType 是 vtype 寄存器的解析视图。
//
// LMUL 为负数表示分数倍率：-2 = 1/2、-4 = 1/4、-8 = 1/8。这样
// 「组内寄存器数 = max(1, LMUL)」「VLMAX = VLEN/SEW×LMUL」都能直接计算。
type VType struct {
	SEW  uint // 元素位宽：8 / 16 / 32 / 64
	LMUL int  // 寄存器组倍率：1/2/4/8，或 -2/-4/-8 表示 1/2、1/4、1/8
	VTA  bool // 尾部元素：true=undisturbed（保持原值），false=agnostic（本实现写全 1）
	VMA  bool // 掩码关闭元素：true=undisturbed，false=agnostic（写全 1）
	Vill bool // 非法 vtype：置位后任何向量指令都是非法指令
}

// ParseVType 解析 vtype 寄存器值。vlen 是 VLEN（位），用于判定分数 LMUL 是否
// 可行（要求 VLEN/SEW×LMUL ≥ 1，即 VLEN ≥ SEW/|LMUL|）。
//
// 判定为非法（Vill=true）的情形：
//   - vill 位已置位；
//   - 保留位（bit 8 及以上）非零；
//   - vsew > 3（SEW=128/256/... 超过 ELEN=64）；
//   - vlmul = 4（保留编码）；
//   - 分数 LMUL 下 VLMAX = 0（例如 VLEN=128、SEW=64、LMUL=1/4）。
func ParseVType(v uint64, vlen int) VType {
	vt := VType{}
	if vlen <= 0 {
		vlen = 128
	}
	if v&vtypeVill != 0 || v&^vtypeDefined != 0 {
		vt.Vill = true
		return vt
	}
	sewField := (v & vtypeVSewMask) >> vtypeVSewShift
	if sewField > 3 {
		vt.Vill = true
		return vt
	}
	lmulField := v & vtypeVLMULMask
	switch lmulField {
	case 0:
		vt.LMUL = 1
	case 1:
		vt.LMUL = 2
	case 2:
		vt.LMUL = 4
	case 3:
		vt.LMUL = 8
	case 5:
		vt.LMUL = -8
	case 6:
		vt.LMUL = -4
	case 7:
		vt.LMUL = -2
	default: // 4：保留编码
		vt.Vill = true
		return vt
	}
	vt.SEW = 8 << sewField
	vt.VTA = v&vtypeVTA != 0
	vt.VMA = v&vtypeVMA != 0
	// ELEN=64：SEW 上限已由 vsew ≤ 3 保证。
	if vt.SEW > vTypeMaxSEW || vt.VLMAX(vlen) == 0 {
		vt.Vill = true
	}
	return vt
}

// Encode 把解析视图编码回 vtype 寄存器值。Vill 时只返回 vill 位
// （规范只要求 vill 置位后其余字段不可用；置零便于复现与比较）。
func (vt VType) Encode() uint64 {
	if vt.Vill {
		return vtypeVill
	}
	var v uint64
	switch {
	case vt.LMUL >= 8:
		v = 3
	case vt.LMUL >= 4:
		v = 2
	case vt.LMUL >= 2:
		v = 1
	case vt.LMUL >= 1:
		v = 0
	case vt.LMUL == -2:
		v = 7
	case vt.LMUL == -4:
		v = 6
	default: // -8 及更小的分数倍率
		v = 5
	}
	switch vt.SEW {
	case 16:
		v |= 1 << vtypeVSewShift
	case 32:
		v |= 2 << vtypeVSewShift
	case 64:
		v |= 3 << vtypeVSewShift
	}
	if vt.VTA {
		v |= vtypeVTA
	}
	if vt.VMA {
		v |= vtypeVMA
	}
	return v
}

// VLMAX 返回当前配置下的最大元素数：VLEN/SEW×LMUL（分数 LMUL 向下取整）。
func (vt VType) VLMAX(vlen int) uint64 {
	if vlen <= 0 || vt.SEW == 0 || vt.LMUL == 0 || vt.Vill {
		return 0
	}
	per := uint64(vlen) / uint64(vt.SEW)
	if vt.LMUL > 0 {
		return per * uint64(vt.LMUL)
	}
	return per / uint64(-vt.LMUL)
}

// emulRatio 返回「本指令的有效倍率」EMUL = EEW/SEW × LMUL 的分子/分母。
//
// EMUL 决定寄存器组的整寄存器数（分子/分母，向下取整，至少 1）与元素容量。
// 例：SEW=8、LMUL=1、EEW=32（vle32.v 配 e8,m1）→ 4/1，即组占 4 个寄存器。
func (vt VType) emulRatio(eew uint) (num, den int) {
	if eew == 0 {
		eew = vt.SEW
	}
	if vt.LMUL > 0 {
		return vt.LMUL * int(eew), int(vt.SEW)
	}
	return int(eew), int(-vt.LMUL) * int(vt.SEW)
}

// elemMask 返回 width 位宽的掩码；width ≥ 64 时返回全 1。
func elemMask(width uint) uint64 {
	if width >= 64 {
		return ^uint64(0)
	}
	return 1<<width - 1
}

// sextElem 把 SEW 位宽的元素值符号扩展到 64 位。
func sextElem(v uint64, sew uint) int64 {
	v &= elemMask(sew)
	if sew >= 64 {
		return int64(v)
	}
	sh := 64 - sew
	return int64(v<<sh) >> sh
}

// onesElem 返回 SEW 位宽的全 1 向量（agnostic 元素的写入值）。
func onesElem(sew uint) uint64 { return elemMask(sew) }

// VecState 是一个 hart 的向量寄存器文件：32 个寄存器，每个 VLEN 位，
// 按 64 位 limb 存储（little-endian）。
type VecState struct {
	vlen  int      // VLEN（位）
	nlimb int      // 每寄存器 limb 数
	limb  []uint64 // 扁平存储：32×nlimb 个 limb，下标 = 寄存器号×nlimb + 寄存器内 limb 号
}

// NewVecState 按 VLEN（位）分配寄存器文件。vlen ≤ 0 取 128（OPENPIF 手册值），
// vlen 向上取整到 64 的倍数（元素不跨 limb 的实现前提）。
func NewVecState(vlen int) *VecState {
	if vlen <= 0 {
		vlen = 128
	}
	limb := (vlen + 63) / 64
	f := &VecState{vlen: limb * 64, nlimb: limb}
	f.limb = make([]uint64, 32*limb)
	return f
}

// VLEN 返回寄存器位宽（位）。
func (f *VecState) VLEN() int { return f.vlen }

// readBits 读取寄存器 reg 中自 off 位起、宽 width 位的字段。
// 调用方保证 width 是 2 的幂、≤64，且 off 按 width 对齐（故不跨 limb）。
func (f *VecState) readBits(reg uint8, off uint, width uint) uint64 {
	if int(reg) >= 32 {
		return 0
	}
	at := int(reg)*f.nlimb + int(off)/64
	sh := uint(off) % 64
	return (f.limb[at] >> sh) & elemMask(width)
}

// writeBits 把 v 的低 width 位写入寄存器 reg 自 off 位起的字段。
// 对齐约束同 readBits。
func (f *VecState) writeBits(reg uint8, off uint, width uint, v uint64) {
	if int(reg) >= 32 {
		return
	}
	at := int(reg)*f.nlimb + int(off)/64
	sh := uint(off) % 64
	m := elemMask(width)
	f.limb[at] = f.limb[at]&^(m<<sh) | (v&m)<<sh
}

// vecStates 把 VecState 绑定到 Core。map 只在 AttachVec/vecStateOf/DetachVec
// 中读写（互斥保护）；指令执行路径只做一次查表，故把锁粒度控制在这里。
var (
	vecMu     sync.Mutex
	vecStates = map[*Core]*VecState{}
)

// AttachVec 把向量寄存器文件绑定到 c 并返回它；重复调用返回同一实例。
// 多 hart 时每个 Core 各自持有一份，互不共享。
func AttachVec(c *Core) *VecState {
	if c == nil {
		return nil
	}
	vecMu.Lock()
	defer vecMu.Unlock()
	if f, ok := vecStates[c]; ok {
		return f
	}
	f := NewVecState(c.Cfg.VLEN)
	vecStates[c] = f
	return f
}

// DetachVec 解除绑定并释放寄存器文件。仅供测试/复位使用：
// 运行期一个 hart 不应中途更换寄存器文件。
func DetachVec(c *Core) {
	if c == nil {
		return
	}
	vecMu.Lock()
	delete(vecStates, c)
	vecMu.Unlock()
}

// vecStateOf 返回 c 的寄存器文件，未绑定时惰性绑定。
func vecStateOf(c *Core) *VecState { return AttachVec(c) }

// vecGroup 是按 EMUL 展开的向量寄存器组视图：元素 i 位于位偏移 i×EEW，
// 跨越 VLEN 边界时落到组内下一个寄存器。
type vecGroup struct {
	f    *VecState
	base uint8 // 组起始寄存器号
	eew  uint  // 元素位宽
	nreg int   // 组内整寄存器数（≥1）
}

// vecGroupFor 按 base 与元素位宽 eew 构造寄存器组视图（EMUL 由当前 vtype 决定）。
func (c *Core) vecGroupFor(base uint8, eew uint, vt VType) vecGroup {
	num, den := vt.emulRatio(eew)
	nreg := num / den
	if nreg < 1 {
		nreg = 1
	}
	return vecGroup{f: vecStateOf(c), base: base, eew: eew, nreg: nreg}
}

// loc 返回元素 i 所在的寄存器号与寄存器内位偏移。
func (g vecGroup) loc(i uint64) (uint8, uint) {
	bit := i * uint64(g.eew)
	return g.base + uint8(bit/uint64(g.f.vlen)), uint(bit % uint64(g.f.vlen))
}

// read 读取元素 i（零扩展到 64 位）。
func (g vecGroup) read(i uint64) uint64 {
	reg, off := g.loc(i)
	return g.f.readBits(reg, off, g.eew)
}

// write 写入元素 i 的低 eew 位。
func (g vecGroup) write(i uint64, v uint64) {
	reg, off := g.loc(i)
	g.f.writeBits(reg, off, g.eew, v)
}

// capacity 返回组内可容纳的元素数（= VLMAX）。
func (g vecGroup) capacity() uint64 {
	return uint64(g.nreg) * uint64(g.f.vlen) / uint64(g.eew)
}

// VecReadElem 读取向量寄存器 reg 的第 idx 个元素（按当前 vtype 的 SEW，零扩展
// 到 64 位）。供测试、调试与需要元素级访问的辅助代码使用。
func (c *Core) VecReadElem(reg uint8, idx uint64) uint64 {
	vt := ParseVType(c.V.VTYPE, c.Cfg.VLEN)
	if vt.Vill {
		vt = VType{SEW: 8, LMUL: 1}
	}
	return c.vecGroupFor(reg, vt.SEW, vt).read(idx)
}

// VecWriteElem 写入向量寄存器 reg 的第 idx 个元素（按当前 vtype 的 SEW）。
// 不施加掩码/vstart/vta 规则：这些规则属于指令语义，由执行器自行处理。
func (c *Core) VecWriteElem(reg uint8, idx uint64, val uint64) {
	vt := ParseVType(c.V.VTYPE, c.Cfg.VLEN)
	if vt.Vill {
		vt = VType{SEW: 8, LMUL: 1}
	}
	c.vecGroupFor(reg, vt.SEW, vt).write(idx, val)
}

// VecReadMask 读取掩码寄存器 v0 的第 idx 位。
func (c *Core) VecReadMask(idx uint64) bool {
	return vecStateOf(c).readBits(0, uint(idx), 1) != 0
}

// VecWriteMask 写入掩码寄存器 v0 的第 idx 位。
func (c *Core) VecWriteMask(idx uint64, b bool) {
	var v uint64
	if b {
		v = 1
	}
	vecStateOf(c).writeBits(0, uint(idx), 1, v)
}

// VecReg 返回寄存器 reg 的 limb 切片（只读用途：trace/调试/对比）。
func (c *Core) VecReg(reg uint8) []uint64 {
	f := vecStateOf(c)
	base := int(reg&0x1f) * f.nlimb
	return f.limb[base : base+f.nlimb]
}

// markVecDirty 把 mstatus.VS 置为脏（厂商私有字段 VS[10:9]）。
// 经 CSR 读写钩子完成，避免绕过 WARL 掩码；读写失败（未登记）时静默忽略。
func markVecDirty(c *Core) {
	old, ok := c.CSRRead(isa.CSRMstatus)
	if !ok {
		return
	}
	c.CSRWrite(isa.CSRMstatus, old&^vecMstatusVS|vecMstatusDirty<<9)
}

// setVTypeVL 落下 vtype/vl 并把 mstatus.VS 标脏。
// vsetvl 家族与需要改动 vl 的向量异常路径都经此函数，保证 CSR 视图同步。
func setVTypeVL(c *Core, vt VType, vl uint64) {
	c.V.VTYPE = vt.Encode()
	c.V.VL = vl
	markVecDirty(c)
}

// vecCtx 是执行一条向量指令所需的解析后状态快照。
type vecCtx struct {
	vt     VType
	vl     uint64
	vstart uint64
}

// vecBegin 解析并校验当前向量类型/长度，返回执行器共用的状态快照。
//
// 规则（RVV 1.0 §4.2、§6.3）：
//   - vtype.vill=1 → 非法指令（mtval=指令编码）；
//   - vl 超过 VLMAX 视为内部不一致（vsetvl 保证不会发生），按 VLMAX 截断；
//   - vstart 超过 vl 时视为无元素可做（保留原值不动）。
func (c *Core) vecBegin(in *isa.Insn) (*vecCtx, error) {
	vt := ParseVType(c.V.VTYPE, c.Cfg.VLEN)
	if vt.Vill {
		return nil, c.illegalInsn(in)
	}
	vl := c.V.VL
	if vlmax := vt.VLMAX(c.Cfg.VLEN); vl > vlmax {
		vl = vlmax
	}
	return &vecCtx{vt: vt, vl: vl, vstart: c.V.VStart}, nil
}

// illegalVec 用指令编码投递非法指令异常（用于向量专用的编码约束，例如组
// 寄存器号未按 EMUL 对齐、mew≠0、mop 与当前实现不符）。
func (c *Core) illegalVec(in *isa.Insn) error { return c.illegalInsn(in) }

// done 结束一条向量指令：把 vstart 归零。所有正常完成路径都必须调用。
func (vs *vecCtx) done(c *Core) {
	if c.V.VStart != 0 {
		c.V.VStart = 0
	}
	markVecDirty(c)
}

// vecVs2 返回 OP-V 编码里的 vs2 字段（bits 24:20）。
//
// 为什么不直接用 isa.Insn.Rs2：FmtVImm 的 Fill 面向 vmv.v.i（该指令 vs2 固定为
// 0），只填了 Rd/Rs1，没有填 Rs2；而 vadd.vi/vsadd.vi/vmseq.vi 等 .vi 形式的
// vs2 仍是真实向量操作数。统一从 Raw 取可同时覆盖 vv/vx/vi 三种形式。
func vecVs2(in *isa.Insn) uint8 { return uint8((in.Raw >> 20) & 0x1f) }

// maskEnabled 判定指令是否带掩码（v0.t 形式）。
//
// 编码约定（RVV 1.0 §5.3）：bit25=1 表示不使用掩码，bit25=0 表示带掩码。
// isa.Insn.Vm 的字段注释与取值方向（bit25==0 → true）容易误读为「未屏蔽」，
// 为避免语义反转，向量执行器一律用本函数判定。
func maskEnabled(in *isa.Insn) bool { return (in.Raw>>25)&1 == 0 }

// writeElem 按掩码与 vta/vma 规则写一个目的元素。
//
//   - i < vstart：不写（异常恢复时已写过的元素保持不变）；
//   - 带掩码且第 i 位为 0、VMA=true：保持原值；
//   - 带掩码且第 i 位为 0、VMA=false：写全 1（agnostic）；
//   - 其余：写 val。
func (c *Core) writeElem(in *isa.Insn, vs *vecCtx, g vecGroup, i uint64, val uint64) {
	if i < vs.vstart {
		return
	}
	if maskEnabled(in) && !c.VecReadMask(i) {
		if vs.vt.VMA {
			return
		}
		g.write(i, onesElem(g.eew))
		return
	}
	g.write(i, val&elemMask(g.eew))
}

// fillTail 处理尾部元素（i ∈ [vl, VLMAX)）：VTA=true 保持原值，
// VTA=false 写全 1（agnostic 语义的一个合法实现）。
//
// 上界必须取 VLMAX 而不是寄存器组容量：EEW≠SEW 或分数 LMUL 时，组容量可能大于
// VLMAX（例如 SEW=32、EEW=8 时组内能放 16 个字节，但 VLMAX 只有 4），多写的部分
// 不是「尾元素」，必须保持不动。
func (c *Core) fillTail(vs *vecCtx, g vecGroup) {
	if vs.vt.VTA {
		return
	}
	lim := vs.vt.VLMAX(c.Cfg.VLEN)
	if cap := g.capacity(); lim > cap {
		lim = cap
	}
	for i := vs.vl; i < lim; i++ {
		g.write(i, onesElem(g.eew))
	}
}

// writeMaskBit 按掩码写规则写一个目的掩码位（比较/掩码运算的结果）。
//
// 掩码寄存器的尾部（i ≥ vl）恒清零（不受 vta 支配，RVV 1.0 §11.5），
// 体部按 vm 位与 VMA 处理。
func (c *Core) writeMaskBit(in *isa.Insn, vs *vecCtx, dst uint8, i uint64, val bool) {
	if i < vs.vstart {
		return
	}
	if i >= vs.vl {
		return // 尾部由 clearMaskTail 统一清零
	}
	bit := c.VecReadMask(i)
	if maskEnabled(in) {
		if !bit {
			if vs.vt.VMA {
				return
			}
			vecStateOf(c).writeBits(dst, uint(i), 1, 1)
			return
		}
	}
	var b uint64
	if val {
		b = 1
	}
	vecStateOf(c).writeBits(dst, uint(i), 1, b)
}

// clearMaskTail 把目的掩码寄存器中 i ∈ [vl, VLMAX) 的位清零。
func (c *Core) clearMaskTail(vs *vecCtx, dst uint8) {
	for i := vs.vl; i < vs.vt.VLMAX(c.Cfg.VLEN); i++ {
		vecStateOf(c).writeBits(dst, uint(i), 1, 0)
	}
}

// checkVecGroup 校验寄存器组号是否按 EMUL 对齐。RVV 1.0 规定 LMUL>1 的
// 寄存器组起始号必须是组大小的整数倍，否则非法指令。
func (c *Core) checkVecGroup(in *isa.Insn, g vecGroup) error {
	if g.nreg < 2 {
		return nil
	}
	if int(g.base)%g.nreg != 0 {
		return c.illegalVec(in)
	}
	if int(g.base)+g.nreg > 32 {
		return c.illegalVec(in)
	}
	return nil
}

// registerVecCSRs 兜底登记向量 CSR。
//
// CSR 轨（csr_defs.go）已经登记了 vstart/vxsat/vxrm/vcsr/vl/vtype/vlenb；
// 本函数只在某个地址缺失时补登记，绝不重复 RegisterCSR（重复会 panic）。
// 这样 VEC 轨的执行器即使单独合入也能通过 CSR 读到向量状态。
func registerVecCSRs() {
	if CSRDefs[isa.CSRVstart] == nil {
		RegisterCSR(isa.CSRVstart, &CSRDef{
			Name: "vstart", Mask: 0x7f,
			Read: func(c *Core, _ uint64) uint64 { return c.V.VStart & 0x7f },
			Write: func(c *Core, _, in uint64) uint64 {
				c.V.VStart = in & 0x7f
				return in
			},
		})
	}
	if CSRDefs[isa.CSRVxsat] == nil {
		RegisterCSR(isa.CSRVxsat, &CSRDef{
			Name: "vxsat", Mask: 1,
			Read: func(c *Core, _ uint64) uint64 { return c.V.VXSat & 1 },
			Write: func(c *Core, _, in uint64) uint64 {
				c.V.VXSat = in & 1
				return in
			},
		})
	}
	if CSRDefs[isa.CSRVxrm] == nil {
		RegisterCSR(isa.CSRVxrm, &CSRDef{
			Name: "vxrm", Mask: 3,
			Read: func(c *Core, _ uint64) uint64 { return c.V.VXRM & 3 },
			Write: func(c *Core, _, in uint64) uint64 {
				c.V.VXRM = in & 3
				return in
			},
		})
	}
	if CSRDefs[isa.CSRVcsr] == nil {
		RegisterCSR(isa.CSRVcsr, &CSRDef{
			Name: "vcsr", Mask: 0x7,
			Read: func(c *Core, _ uint64) uint64 {
				return (c.V.VXRM&3)<<1 | c.V.VXSat&1
			},
			Write: func(c *Core, _, in uint64) uint64 {
				c.V.VXRM = (in >> 1) & 3
				c.V.VXSat = in & 1
				return in
			},
		})
	}
	if CSRDefs[isa.CSRVL] == nil {
		RegisterCSR(isa.CSRVL, &CSRDef{
			Name: "vl", RO: true,
			Read: func(c *Core, _ uint64) uint64 { return c.V.VL },
		})
	}
	if CSRDefs[isa.CSRVtype] == nil {
		RegisterCSR(isa.CSRVtype, &CSRDef{
			Name: "vtype", RO: true,
			Read: func(c *Core, _ uint64) uint64 { return c.V.VTYPE },
		})
	}
	if CSRDefs[isa.CSRVlenb] == nil {
		RegisterCSR(isa.CSRVlenb, &CSRDef{
			Name: "vlenb", RO: true,
			Read: func(c *Core, _ uint64) uint64 { return uint64(c.Cfg.VLEN / 8) },
		})
	}
}

func init() { registerVecCSRs() }
