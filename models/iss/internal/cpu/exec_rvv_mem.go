// 本文件实现 RVV 1.0 的单位步长访存指令族：
//   - vle8/16/32/64.v（单位步长 load）；
//   - vle8/16/32/64ff.v（fault-only-first load）；
//   - vse8/16/32/64.v（单位步长 store）；
//   - vlm.v / vsm.v（掩码寄存器 load/store）。
//
// 语义要点：
//   - 元素有效地址 = base + i×EEW/8，逐个按 EEW 对齐检查（loadMem/storeMem 负责
//     投递 load/store address-misaligned，越界投递 access-fault）；
//   - 精确异常：出错元素索引 i 同时写回 vl 与 vstart（RVV 1.0 §7.4），供恢复执行；
//   - fault-only-first 只在元素 0 出错时取异常，其余情况把 vl 截断到 i；
//   - 掩码关闭的元素：VMA=1 保持原值，VMA=0 写全 1；尾部元素由 VTA 决定；
//   - EEW≠SEW 时寄存器组按 EMUL=EEW/SEW×LMUL 分组（§4.4），组号必须按 EMUL 对齐。
//
// 未实现（会以 "unimplemented" 致命错误暴露，而不是静默错算）：段访存
// （nf≠0）、strided（mop=10）、indexed（mop=01/11）、整寄存器 vNre/vNr、
// mew=1 的宽元素访存。
//
// @spec-ref RVV 1.0 §7（向量访存）、§4.4（寄存器分组）、§11.8（vlm/vsm）
// @agent-caution 向量访存的 base 只加不变式 addr += EEW/8；不要在此处引入
// 跨元素合并读写，否则会破坏「按元素精确异常」的建模。
package cpu

import (
	"fmt"

	"openpif/iss/internal/isa"
)

// 向量访存的 lumop/sumop 编码（bits 24:20）：0x00=单位步长、0x08=整寄存器、
// 0x0b=掩码寄存器（vlm/vsm）、0x10=fault-only-first。注册表按指令名分派，
// 因此这里不在执行期再判一次；编码细节见本文件头注释。

// vecUnimplemented 报告向量族的未实现编码（致命错误，交给 Run 终止）。
func vecUnimplemented(in *isa.Insn, what string) error {
	return fmt.Errorf("unimplemented: rvv %s (raw=0x%08x)", what, in.Raw)
}

// vecCheckMemEncoding 校验单位步长访存的公共编码约束。
func vecCheckMemEncoding(in *isa.Insn) error {
	if in.Nf != 0 {
		return vecUnimplemented(in, "segment load/store")
	}
	if in.Mop != 0 {
		return vecUnimplemented(in, "strided/indexed load/store")
	}
	if in.Eew != 0 {
		return vecUnimplemented(in, "mew=1 load/store")
	}
	return nil
}

// vecAccessFaulty 预判一次元素访问是否会取异常（不投递异常）。
//
// fault-only-first 需要在「出错」时静默截断，而 loadMem/storeMem 一旦判错就会
// 立即经 Trap 落 mepc/mcause；因此 ff 路径必须先做无副作用的预判：
//   - 非自然对齐：只有在 mxstatus.MM=1 且每个字节都落在 RAM 内时才允许拆分；
//   - 自然对齐：要求整段被映射。
func vecAccessFaulty(c *Core, va uint64, size uint) bool {
	if size == 1 || va%uint64(size) == 0 {
		return !c.Bus.Mapped(va, size)
	}
	return !c.unalignedAllowed(va, size)
}

// vecUnitLoad 实现单位步长 load（ff 为 true 时是 fault-only-first 变体）。
func vecUnitLoad(c *Core, in *isa.Insn, eew uint, ff bool) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if err := vecCheckMemEncoding(in); err != nil {
		return err
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	g := c.vecGroupFor(in.Rd, eew, vs.vt)
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	size := eew / 8
	// 元素 i 的地址 = base + i*EEW；从 vstart 续算时地址同样要前移到 vstart
	// （RVV §7.4：vstart 表示「从第几个元素继续」，不是「从基址继续」）。
	addr := c.X[in.Rs1&0x1f] + vs.vstart*uint64(size)
	for i := vs.vstart; i < vs.vl; i++ {
		if ff && i > 0 && vecAccessFaulty(c, addr, size) {
			// 先判后访：避免 Trap 已在 loadMem 内部把异常落到 mepc/mcause。
			c.V.VL = i
			c.V.VStart = 0
			vs.done(c)
			return nil
		}
		v, lerr := c.loadMem(addr, size)
		if lerr != nil {
			if ff && i > 0 {
				// fault-only-first：首元素之后的错误静默截断，把 vl 收缩到 i。
				c.V.VL = i
				c.V.VStart = 0
				vs.done(c)
				return nil
			}
			// 精确异常：vl 与 vstart 都退回到出错元素（§7.4）。
			c.V.VL = i
			c.V.VStart = i
			return lerr
		}
		c.writeElem(in, vs, g, i, v)
		addr += uint64(size)
	}
	c.fillTail(vs, g)
	vs.done(c)
	return nil
}

// vecUnitStore 实现单位步长 store。掩码关闭的元素不写内存。
func vecUnitStore(c *Core, in *isa.Insn, eew uint) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if err := vecCheckMemEncoding(in); err != nil {
		return err
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	g := c.vecGroupFor(in.Rd, eew, vs.vt) // FmtVStore：vs3 落在 Rd 槽位
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	size := eew / 8
	// 同 load：vstart≠0 时地址从 base + vstart*EEW 起（RVV §7.4）。
	addr := c.X[in.Rs1&0x1f] + vs.vstart*uint64(size)
	for i := vs.vstart; i < vs.vl; i++ {
		if maskEnabled(in) && !c.VecReadMask(i) {
			addr += uint64(size)
			continue
		}
		if serr := c.storeMem(addr, size, g.read(i)); serr != nil {
			c.V.VL = i
			c.V.VStart = i
			return serr
		}
		addr += uint64(size)
	}
	vs.done(c)
	return nil
}

// vecMaskLoad 实现 vlm.v：把内存中的 vl 个掩码位装进目的寄存器（位序 little-endian）。
func vecMaskLoad(c *Core, in *isa.Insn) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if in.Mop != 0 || in.Eew != 0 || in.Nf != 0 {
		return vecUnimplemented(in, "mask load variant")
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	f := vecStateOf(c)
	addr := c.X[in.Rs1&0x1f]
	nbytes := int((vs.vl + 7) / 8)
	for j := 0; j < nbytes; j++ {
		b, lerr := c.loadMem(addr+uint64(j), 1)
		if lerr != nil {
			idx := uint64(j * 8)
			c.V.VL = idx
			c.V.VStart = idx
			return lerr
		}
		for k := uint(0); k < 8; k++ {
			idx := uint64(j*8) + uint64(k)
			if idx >= vs.vl {
				break
			}
			if idx < vs.vstart {
				continue
			}
			f.writeBits(in.Rd, uint(idx), 1, (b>>k)&1)
		}
	}
	// 掩码寄存器尾部（i ≥ vl）恒为 0。
	for i := vs.vl; i < vs.vt.VLMAX(c.Cfg.VLEN); i++ {
		f.writeBits(in.Rd, uint(i), 1, 0)
	}
	vs.done(c)
	return nil
}

// vecMaskStore 实现 vsm.v：把掩码寄存器中 vl 个位按字节写回内存。
func vecMaskStore(c *Core, in *isa.Insn) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if in.Mop != 0 || in.Eew != 0 || in.Nf != 0 {
		return vecUnimplemented(in, "mask store variant")
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	f := vecStateOf(c)
	addr := c.X[in.Rs1&0x1f]
	nbytes := int((vs.vl + 7) / 8)
	for j := 0; j < nbytes; j++ {
		var b uint64
		for k := uint(0); k < 8; k++ {
			idx := uint64(j*8) + uint64(k)
			if idx < vs.vl {
				b |= f.readBits(in.Rd, uint(idx), 1) << k
			}
		}
		if serr := c.storeMem(addr+uint64(j), 1, b); serr != nil {
			idx := uint64(j * 8)
			c.V.VL = idx
			c.V.VStart = idx
			return serr
		}
	}
	vs.done(c)
	return nil
}

// 单位步长 load/store 的注册表：名字里带元素位宽，Handler 按位宽特化。
type vecMemSpec struct {
	name string
	eew  uint
	ff   bool
}

var (
	vecLoadNames = []vecMemSpec{
		{"vle8.v", 8, false},
		{"vle16.v", 16, false},
		{"vle32.v", 32, false},
		{"vle64.v", 64, false},
		{"vle8ff.v", 8, true},
		{"vle16ff.v", 16, true},
		{"vle32ff.v", 32, true},
		{"vle64ff.v", 64, true},
	}
	vecStoreNames = []vecMemSpec{
		{"vse8.v", 8, false},
		{"vse16.v", 16, false},
		{"vse32.v", 32, false},
		{"vse64.v", 64, false},
	}
)

func init() {
	for _, s := range vecLoadNames {
		s := s
		Register(s.name, func(c *Core, in *isa.Insn) error { return vecUnitLoad(c, in, s.eew, s.ff) })
	}
	for _, s := range vecStoreNames {
		s := s
		Register(s.name, func(c *Core, in *isa.Insn) error { return vecUnitStore(c, in, s.eew) })
	}
	Register("vlm.v", vecMaskLoad)
	Register("vsm.v", vecMaskStore)
}
