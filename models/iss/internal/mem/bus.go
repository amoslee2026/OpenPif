// 本文件实现物理地址总线：把地址区间映射到 RAM 或 MMIO 回调，
// 并提供一个可选的写观察钩子（Core 用它实现 tohost 退出检测）。
//
// 设计要点：
//   - 区间表是有序切片 + 线性扫描。OPENPIF ISS 的区间数量是个位数到十几个，
//     线性扫描比树更省内存、更容易调试（区间打印即全部映射）。
//   - 地址合法性由区间决定：未命中任何区间 → 访问错误（由执行器翻译成
//     load/store access fault）。
//   - MMIO 与 RAM 的区别只体现在实现方式；Read/Write 对上位调用者透明。
//
// @spec-ref R3S1 第 6 章（存储器映射）、第 12 章（协处理器/外设接口）
// @agent-caution Load/Store 只作用于 RAM 且不触发观察钩子，专供 loader 与
// signature dump 使用；指令执行路径必须走 Read/Write。
package mem

// Region 描述物理地址空间中的一个映射区间。
type Region struct {
	Name string // 便于调试：如 "ram0"、"clint"、"tohost"
	Base uint64 // 起始物理地址
	Size uint64 // 字节长度（1 字节粒度）
	RAM  *Ram   // 非 nil 表示后端是 RAM

	// MMIO 读回调：addr 为绝对物理地址，size ∈ {1,2,4,8}。
	ReadFn func(addr uint64, size uint) uint64
	// MMIO 写回调：val 的低 size 字节有效。
	WriteFn func(addr uint64, size uint, val uint)
}

// Contains 判断 [addr, addr+size) 是否完整落在本区间内。
func (r *Region) Contains(addr uint64, size uint) bool {
	end := addr + uint64(size)
	if end < addr {
		return false
	}
	return addr >= r.Base && end <= r.Base+r.Size
}

// Bus 是物理地址总线的区间表。
type Bus struct {
	Regions []*Region
	// Observe 是写观察钩子，任何 Write 成功后都会回调（含 MMIO 与 RAM）。
	// Core 用它检测 riscv-tests 的 tohost 退出写。可为 nil。
	Observe func(addr uint64, size uint, val uint)
}

// NewBus 构造一个空总线。
func NewBus() *Bus { return &Bus{} }

// AddRegion 追加一个区间并返回它。区间不允许重叠（重叠会让访问语义二义，
// 属于配置错误，这里采取「后加入者优先」但不 panic 的宽松策略）。
func (b *Bus) AddRegion(r *Region) *Region {
	b.Regions = append(b.Regions, r)
	return r
}

// AddRAM 在 [base, base+size) 挂载一块新分配的 RAM 并返回它。
func (b *Bus) AddRAM(base, size uint64) *Ram {
	r := NewRam(base, size)
	b.AddRegion(&Region{Name: "ram", Base: base, Size: size, RAM: r})
	return r
}

// AddMMIO 在 [base, base+size) 挂载 MMIO 设备回调。r/w 允许为 nil
// （nil 读返回 0，nil 写丢弃），便于只挂单向寄存器。
func (b *Bus) AddMMIO(base, size uint64, r func(addr uint64, size uint) uint64, w func(addr uint64, size uint, val uint)) {
	b.AddRegion(&Region{Name: "mmio", Base: base, Size: size, ReadFn: r, WriteFn: w})
}

// AddNamedMMIO 与 AddMMIO 相同，但可指定区间名（trace/调试友好）。
func (b *Bus) AddNamedMMIO(name string, base, size uint64, r func(addr uint64, size uint) uint64, w func(addr uint64, size uint, val uint)) {
	b.AddRegion(&Region{Name: name, Base: base, Size: size, ReadFn: r, WriteFn: w})
}

// find 返回覆盖 [addr, addr+size) 的区间；未映射返回 nil。
// 逆序查找使「后加入的区间优先」在重叠配置下成立。
func (b *Bus) find(addr uint64, size uint) *Region {
	for i := len(b.Regions) - 1; i >= 0; i-- {
		if b.Regions[i].Contains(addr, size) {
			return b.Regions[i]
		}
	}
	return nil
}

// Mapped 判断 [addr, addr+size) 是否被某个区间完整覆盖。
// 执行器在真正访问前用它把「未映射」翻译成 access fault 异常。
func (b *Bus) Mapped(addr uint64, size uint) bool { return b.find(addr, size) != nil }

// RamAt 返回覆盖 addr 的 RAM（用于 loader 批量写与 signature dump），
// 非 RAM 或未映射返回 nil。
func (b *Bus) RamAt(addr uint64) *Ram {
	r := b.find(addr, 1)
	if r == nil {
		return nil
	}
	return r.RAM
}

// Read 从物理地址读 size 字节（小端）。未映射或非法 size 返回 0，
// 调用方应先用 Mapped 判定以区分「读到 0」与「访问错误」。
func (b *Bus) Read(addr uint64, size uint) uint64 {
	r := b.find(addr, size)
	if r == nil {
		return 0
	}
	if r.RAM != nil {
		return r.RAM.Read(addr-r.Base, size)
	}
	if r.ReadFn == nil {
		return 0
	}
	return r.ReadFn(addr, size)
}

// Write 向物理地址写 size 字节（小端），随后触发观察钩子。
func (b *Bus) Write(addr uint64, size uint, val uint) {
	r := b.find(addr, size)
	if r == nil {
		return // 未映射写被丢弃；执行器已用 Mapped 判定并投递异常
	}
	if r.RAM != nil {
		r.RAM.Write(addr-r.Base, size, uint64(val))
	} else if r.WriteFn != nil {
		r.WriteFn(addr, size, val)
	}
	if b.Observe != nil {
		b.Observe(addr, size, val)
	}
}

// Load 只读 RAM，不触发 MMIO 与观察钩子；越界返回 ok=false。
// 用于 loader 写内存后的回读校验与 signature dump。
func (b *Bus) Load(addr uint64, size uint) (uint64, bool) {
	r := b.find(addr, size)
	if r == nil || r.RAM == nil {
		return 0, false
	}
	return r.RAM.Load(addr-r.Base, size)
}

// Store 只写 RAM，不触发 MMIO 与观察钩子；越界/非 RAM 返回 false。
// 用于 loader 装载程序段（不能把装载过程误当成设备写）。
func (b *Bus) Store(addr uint64, size uint, val uint64) bool {
	r := b.find(addr, size)
	if r == nil || r.RAM == nil {
		return false
	}
	return r.RAM.Store(addr-r.Base, size, val)
}

// PublicFind 返回覆盖地址的区间，供 CLI 打印存储器映射（只读诊断用）。
func (b *Bus) PublicFind(addr uint64) *Region { return b.find(addr, 1) }
