// Package cpu 实现 OPENPIF 的指令级模型：取指、译码、执行、退休计数与 trace 发射。
//
// 本文件（core.go）是 I1 骨架的核心，职责边界：
//   - 维护架构可见状态（通用寄存器、PC、特权级、CSR 存储、保留集）；
//   - 单条指令的完整生命周期（Step）与批量运行（Run）；
//   - 提供执行器共用的出口：SetNextPC（唯一跳转出口）、SetReg（写回 + trace 记账）、
//     loadMem/storeMem（访存 + 异常 + trace 记账）；异常入口 Trap 见 trap.go。
//
// 执行器只允许通过上述出口改变架构状态，禁止直接写 c.PC。
//
// @spec-ref R3S1 §1.2（ISA）、§5（异常与中断，含 §5.3.2 中断响应）；
// spec/ip/exceptions.md §2.3（中断入口，PDF p74–p75）、§3.1（委托与响应特权级）；
// spec/design/iss_contract.md §3
// @agent-caution
//   - Step 在指令边界轮询中断（PendingInterrupt/TakeInterrupt），入口语义与
//     仲裁/委托规则全部留在 trap.go；本文件不得自建第二套仲裁。
//   - CSR 存储（CSRFile）、CSR 读写与 trap/xret 语义已迁入 csr.go / csr_defs.go /
//     trap.go，本文件不得再出现绕过 WARL 的 CSR 直写。
//   - VState 仍是 VEC 轨接管前的最小占位定义（契约把真实实现放在 vstate.go）；
//     VEC 轨接管时请删除本文件的 VState 定义，避免重复声明。
package cpu

import (
	"errors"
	"fmt"

	"openpif/iss/internal/isa"
	"openpif/iss/internal/mem"
	"openpif/iss/internal/trace"
)

// Priv 是 RISC-V 特权级（数值与规范一致，便于直接写入 mstatus.MPP）。
type Priv uint8

const (
	// PrivU 用户模式。
	PrivU Priv = 0
	// PrivS 管理（Supervisor）模式。
	PrivS Priv = 1
	// PrivM 机器（Machine）模式。
	PrivM Priv = 3
)

// String 返回特权级的单字母缩写，用于日志/trace。
func (p Priv) String() string {
	switch p {
	case PrivU:
		return "U"
	case PrivS:
		return "S"
	case PrivM:
		return "M"
	}
	return "?"
}

// Config 是 hart 的静态配置（构造后不再改变）。
type Config struct {
	Harts     int    // 工作负载期望的 hart 数（本阶段只实例化 1 个）
	VLEN      int    // 向量寄存器位宽，手册 §8 声明为 128
	MaxCycles uint64 // 指令预算；0 表示不限制
	BootPC    uint64 // 复位向量
	ToHost    uint64 // riscv-tests 退出寄存器地址；0 表示不检测
	// HartID 是 `mhartid`（0xF14）的读值，也是 retire trace 的 `hart` 字段。
	// 单核运行固定 0（默认）；多核模型（M4-C2）由上层按 hart 逐个实例化并赋 0..N-1。
	HartID int
	// TraceStart/TraceCount 界定 trace 窗口（以退休序号计）。
	// TraceCount==0 表示从 TraceStart 起全量记录。
	TraceStart, TraceCount uint64
	XThead                 bool // MXSTATUS.CUSTISAEE 初值
}

// DefaultConfig 返回与 OPENPIF R3S1 参考平台一致的默认配置。
func DefaultConfig() Config {
	return Config{
		Harts:     1,
		VLEN:      128,
		BootPC:    0x8000_0000, // 常见裸机链接基址，CLI 会按 ELF entry 覆盖
		MaxCycles: 0,
	}
}

// Core 是一个 hart 的完整架构状态与执行引擎。
type Core struct {
	Cfg    Config
	HartID int
	Bus    *mem.Bus
	Tr     *trace.Writer

	PC     uint64 // 当前指令地址
	NextPC uint64 // 下一条指令地址（唯一跳转出口的落点）
	PCSet  bool   // 本指令是否显式设置了 NextPC

	X [32]uint64 // 整数寄存器；X[0] 恒为 0
	F [32]uint64 // 浮点寄存器（NaN-boxed 原始位型，供 FP 轨使用）
	V VState     // 向量状态（占位；真实实现由 VEC 轨的 vstate.go 提供）

	Priv Priv // 当前特权级
	// FXCR.BP16（bit31）：1 = 16 bit 浮点按 bfloat16 解释，0 = IEEE binary16。
	// 只有该位是真存储，其余位是 fcsr 的只读映射（见 csr_defs.go 的 fxcr 登记）。
	FXCRBP16 bool
	CSR      CSRFile // CSR 存储；架构访问必须经 CSRRead/CSRWrite
	Cycles   uint64  // 已执行周期数（= Step 次数）
	Instret  uint64  // 已退休指令数

	Reservation     uint64 // LR/SC 保留区间起始地址；0 表示无保留
	ReservationSize uint64 // LR/SC 保留区间字节数（4/8）；0 表示无保留
	ExitCode        int    // tohost 退出码
	Exited          bool   // 是否已请求退出

	// McorPulse 是 mcor 操作位的单拍脉冲（RTL `o_mcor_pulse[63:0]` 的架构
	// 可见镜像）。mcor 落库恒 0（操作位自清），写入值只在写 mcor 的指令退休后
	// 的下一拍有效：写 1 → 下一拍 McorPulse 非 0；该拍结束自动清 0。消费方
	// （cache 失效等）在下一拍的执行器里读本字段。
	McorPulse uint64
	// mcorPulseFresh 标记本拍刚写入 mcor 脉冲：Step 末清脉冲时豁免这一拍，
	// 使脉冲恰好保持一个周期（见 Step）。
	mcorPulseFresh bool

	// ── 每条指令的 trace 暂存（Step 开头清空）────────────────────────
	lastRd      uint8       // 写回目的寄存器号
	lastRdValid bool        // 本指令是否写回
	lastWdata   uint64      // 写回值
	lastMem     *trace.Mem  // 访存记录
	lastCSR     *trace.CSR  // CSR 访问记录
	lastTrap    *trace.Trap // 异常记录
}

// Register/ExecFn 见 handlers.go；这里只放与状态相关的定义。

// ErrTrap 是控制流标记：执行器内部已取异常，Step 据此跳过顺序 PC 推进。
var ErrTrap = errors.New("trap taken")

// ErrMaxCycles 表示指令预算耗尽。
var ErrMaxCycles = errors.New("max cycles reached")

// ── 向量状态（占位） ────────────────────────────────────────────────
// CSRFile/CSRDef/CSRRead/CSRWrite 由 csr.go 提供，本文件不再有 CSR 占位定义。

// VState 是向量扩展的最小状态占位；真实实现由 VEC 轨的 vstate.go 提供。
type VState struct {
	VL     uint64 // 当前 vl
	VTYPE  uint64 // vtype（vlmul/vsew/vta/vma/vill）
	VStart uint64 // vstart
	VXSat  uint64 // vxsat
	VXRM   uint64 // vxrm
}

// ── 构造与状态访问 ──────────────────────────────────────────────────

// New 构造一个 hart 并把总线的写观察钩子接到 tohost 退出检测上。
// bus 必须已完成存储器/MMIO 映射（loader 装载也依赖它）。
func New(cfg Config, bus *mem.Bus, tr *trace.Writer) *Core {
	if cfg.VLEN == 0 {
		cfg.VLEN = 128
	}
	c := &Core{Cfg: cfg, HartID: cfg.HartID, Bus: bus, Tr: tr}
	c.PC = cfg.BootPC
	c.NextPC = cfg.BootPC
	// 复位后处于 M 模式；ResetCSRs 同时写入 mstatus 的复位值（MPP=M、SPP=1）。
	c.Priv = PrivM
	ResetCSRs(c)
	// MMU/PMP 接入（mmu_attach.go 的挂接开关）：必须放在 ResetCSRs 之后，
	// AttachMMU 会读取 pmpcfg/pmpaddr 复位值并安装写过滤器。
	AttachMMU(c)
	if bus != nil {
		// 总线写观察钩子：任何写都可能命中 tohost。
		bus.Observe = c.ObserveWrite
	}
	return c
}

// SetNextPC 是唯一的跳转出口：所有分支/跳转/异常都经由它设置下一条 PC。
func (c *Core) SetNextPC(pc uint64) {
	c.NextPC = pc
	c.PCSet = true
}

// SetReg 写入整数寄存器并记录 trace 写回信息。rd==0 时忽略写入。
// 执行器必须经此函数写回，否则 trace 的 rd/wdata 字段会缺失。
func (c *Core) SetReg(rd uint8, val uint64) {
	if rd == 0 {
		// x0 硬连接为 0：写 x0 不改变架构状态，也不产生 trace 写回。
		return
	}
	c.X[rd] = val
	c.lastRd = rd
	c.lastRdValid = true
	c.lastWdata = val
}

// SetFReg 写入浮点寄存器（原始位型）并记录 trace 写回信息。
// FP 轨使用；整数通道不感知 NaN-boxing 规则。
//
// f0 是普通浮点寄存器（R3S1 §4.4，PDF p61）：硬件不把 f0 硬连到 0，
// 因此这里**没有** rd==0 特判——x0 的硬连线只属于整型 SetReg。
func (c *Core) SetFReg(rd uint8, bits uint64) {
	c.F[rd] = bits
	c.lastRd = rd
	c.lastRdValid = true
	c.lastWdata = bits
}

// NoteMem 记录本次访存，供 trace 输出。
func (c *Core) NoteMem(addr uint64, size uint, we bool, data uint64) {
	c.lastMem = &trace.Mem{Addr: addr, Size: size, We: we, Data: data}
}

// NoteCSR 记录本次 CSR 访问，供 trace 输出。
func (c *Core) NoteCSR(addr uint16, old, new uint64, we bool) {
	c.lastCSR = &trace.CSR{Addr: addr, Old: old, New: new, We: we}
}

// ObserveWrite 是总线写观察钩子：检测 riscv-tests 的 tohost 结束写。
// tohost 约定：最低位为 1 表示测试结束，其余位为退出码。
func (c *Core) ObserveWrite(addr uint64, size uint, val uint) {
	if c.Cfg.ToHost == 0 || addr != c.Cfg.ToHost {
		return
	}
	// 只关心 8 字节/4 字节等宽写；tohost 是整字写入，取低 64 位即可。
	c.ExitCode = int(val >> 1)
	c.Exited = true
}

// ── 取指 ────────────────────────────────────────────────────────────

// Fetch32 读取 pc 处的 32 位指令字（**物理地址直读**，不做翻译）。
//
// 实现说明：按两个 16 位半字读取，这样即使 pc 位于 RAM 末尾（只剩 2 字节）
// 也能成功返回低半字——Step 只在需要时才解释高半字。
// 架构取指路径（Step / 中断 trace）使用 FetchWord，先 Translate + PMP 再读；
// 本函数仅供未挂 MMU 的内部路径（FetchWord 的退化分支）与调试使用。
//
// @agent-caution 架构执行路径 MUST 用 FetchWord，直接用本函数会绕过分页/保护。
func (c *Core) Fetch32(pc uint64) (uint32, bool) {
	lo, ok := c.Bus.Load(pc, 2)
	if !ok {
		return 0, false
	}
	hi, ok2 := c.Bus.Load(pc+2, 2)
	if !ok2 {
		// 只剩低半字：返回零扩展值，Step 会按 16 位指令处理。
		return uint32(lo), true
	}
	return uint32(lo) | uint32(hi)<<16, true
}

// ── 访存出口 ────────────────────────────────────────────────────────

// loadMem 是执行器唯一的内存读出口：做对齐检查、访问错误检查与 trace 记账。
// 出错时返回的 error 恒为 ErrTrap（异常已投递），调用方应原样向上返回。
//
// 非对齐语义（R3S1 §19.4.1.1，PDF p393）：
//   - mxstatus.MM=1（复位值）且整段落在普通 RAM 时，按字节拆分完成访问，
//     不产生 cause 4/6——跨 8B/cacheline/RAM 末尾边界同理；
//   - mxstatus.MM=0、或整段中任一字节落在 MMIO/未映射区间时按原行为报
//     cause 4（load）/6（store）：非对齐异常的优先级高于访问错误，
//     tval 为原始虚地址（低地址段优先，两段都非法时也只报一条）。
func (c *Core) loadMem(va uint64, size uint) (uint64, error) {
	if size != 1 && va%uint64(size) != 0 {
		// 非对齐拆分前先整体翻译一次：拆分用物理地址做 RAM/MMIO 判定，
		// trace 仍记录虚拟地址（契约 §4）。
		pa := va
		if m := AttachedMMU(c); m != nil {
			tr, fa := m.Translate(va, AccessLoad, size)
			if fa != nil {
				return 0, c.Trap(fa.Cause, fa.Tval)
			}
			pa = tr.PAddr
		}
		if v, ok := c.loadMemUnaligned(pa, size); ok {
			c.NoteMem(va, size, false, v)
			return v, nil
		}
		return 0, c.Trap(isa.CauseLoadAddrMisalign, va)
	}
	return c.MemLoad(va, size)
}

// loadMemStrict 与 loadMem 相同，但禁止非对齐拆分：非自然对齐一律 cause 4。
//
// 用于原子语义访问（LR）：RISC-V A 规范要求原子指令自然对齐，mxstatus.MM
// 只放宽普通 load/store，不放宽原子访问。
func (c *Core) loadMemStrict(va uint64, size uint) (uint64, error) {
	if size != 1 && va%uint64(size) != 0 {
		return 0, c.Trap(isa.CauseLoadAddrMisalign, va)
	}
	return c.loadMem(va, size)
}

// storeMem 是执行器唯一的内存写出口。语义与 loadMem 对称。
func (c *Core) storeMem(va uint64, size uint, val uint64) error {
	if size != 1 && va%uint64(size) != 0 {
		pa := va
		if m := AttachedMMU(c); m != nil {
			tr, fa := m.Translate(va, AccessStore, size)
			if fa != nil {
				return c.Trap(fa.Cause, fa.Tval)
			}
			pa = tr.PAddr
		}
		if c.storeMemUnaligned(pa, size, val) {
			c.NoteMem(va, size, true, val)
			c.clearReservationOnStore(va, uint64(size))
			return nil
		}
		return c.Trap(isa.CauseStoreAddrMisalign, va)
	}
	if err := c.MemStore(va, size, val); err != nil {
		return err
	}
	c.clearReservationOnStore(va, uint64(size))
	return nil
}

// loadMemUnaligned 以字节为单位完成一次非对齐读，返回 (值, 是否成功)。
// 入参 pa 是**已翻译的物理地址**（未挂 MMU 时即虚拟地址），由 loadMem 在
// 入口整体 Translate 后传入；失败表示调用方应投递非对齐异常。
func (c *Core) loadMemUnaligned(pa uint64, size uint) (uint64, bool) {
	if !c.unalignedAllowed(pa, size) {
		return 0, false
	}
	var v uint64
	for i := range size {
		b, ok := c.Bus.Load(pa+uint64(i), 1)
		if !ok {
			return 0, false
		}
		v |= b << (8 * i) // 小端：低地址字节对应低位
	}
	return v, true
}

// storeMemUnaligned 以字节为单位完成一次非对齐写，返回是否成功。
// 入参 pa 同 loadMemUnaligned，是已翻译的物理地址。
func (c *Core) storeMemUnaligned(pa uint64, size uint, val uint64) bool {
	if !c.unalignedAllowed(pa, size) {
		return false
	}
	for i := range size {
		c.Bus.Write(pa+uint64(i), 1, uint(val>>(8*i))&0xff)
	}
	return true
}

// unalignedAllowed 判断本次非对齐访问能否由硬件拆分完成：mxstatus.MM=1，
// 且 [pa, pa+size) 的每个字节都落在普通 RAM（非 MMIO/Device）。
//
// 入参是物理地址：MMU 已挂接时由 loadMem/storeMem 先 Translate 再传入。
func (c *Core) unalignedAllowed(pa uint64, size uint) bool {
	if c.Bus == nil || c.csrPeek(isa.CSRMxstatus)&mxstatusMM == 0 {
		return false
	}
	for i := range size {
		if c.Bus.RamAt(pa+uint64(i)) == nil {
			return false
		}
	}
	return true
}

// ── 单步执行 ────────────────────────────────────────────────────────

// tracing 判断当前退休序号是否落在 trace 窗口内。
func (c *Core) tracing() bool {
	if c.Tr == nil {
		return false
	}
	if c.Cfg.TraceCount == 0 {
		return true
	}
	return c.Instret >= c.Cfg.TraceStart && c.Instret < c.Cfg.TraceStart+c.Cfg.TraceCount
}

// emitTrace 输出一条退休记录。orig 是原始编码（压缩指令为 16 位值）。
func (c *Core) emitTrace(pc uint64, orig uint32, ilen uint8, priv Priv) {
	if !c.tracing() {
		return
	}
	rec := &trace.Record{
		Seq:  c.Instret,
		Hart: c.HartID,
		PC:   pc,
		Insn: orig,
		Len:  ilen,
		Mem:  c.lastMem,
		CSR:  c.lastCSR,
		Trap: c.lastTrap,
		Priv: uint8(priv),
	}
	if c.lastRdValid {
		rd := c.lastRd
		wd := c.lastWdata
		rec.Rd, rec.Wdata = &rd, &wd
	}
	// 写入错误（磁盘满等）在此刻无处上报，交给 Run 的最终 Close 暴露；
	// 这里保留返回值的空语句形态以便未来接错误计数。
	_ = c.Tr.Emit(rec)
}

// Step 执行一条指令。
//
// 流程：中断仲裁 → 取指（16 位对齐检查）→ 压缩展开 → 查表译码 → 查 handler →
// 执行 → 退休计数 → trace 发射（含异常记录）。tohost 检测由总线观察钩子完成。
//
// 本函数还负责 mcor 操作脉冲的宽度：写 mcor 的指令在其 Step 内把 McorPulse
// 置为写入值（mcorPulseFresh=true），脉冲在**下一拍**（下一条指令执行期间）
// 有效；那一拍结束时没有新的 mcor 写入就把脉冲清 0，因此脉冲恰好宽一拍
// （与 RTL `o_mcor_pulse` 的「写 1 后下一拍有效」一致）。
//
// 返回：
//   - nil：指令正常退休，或已取异常并进入 trap（异常对 ISS 而言不是致命错误）；
//   - 非 nil 且非 ErrTrap：致命错误（未实现指令、内部不一致），Run 会终止。
func (c *Core) Step() error {
	c.mcorPulseFresh = false
	err := c.step()
	if !c.mcorPulseFresh {
		c.McorPulse = 0
	}
	return err
}

// step 是 Step 的单拍主体；脉冲收尾由 Step 统一处理（见其注释）。
func (c *Core) step() error {
	c.Cycles++
	c.PCSet = false
	// 清空每指令的 trace 暂存，避免沿用上一条指令的记录。
	c.lastRdValid, c.lastWdata = false, 0
	c.lastMem, c.lastCSR, c.lastTrap = nil, nil, nil

	pc := c.PC
	priv := c.Priv

	// 指令边界响应异步中断（R3S1 §5.3.2 第 1 步）：xepc 保存这条尚未
	// 执行的指令的 PC，mret 后重新执行它。中断必须在取指/执行之前判定，
	// 否则 `j .` 这类自循环永远等不到中断（rv64mi-p-illegal 的矢量中断
	// 用例即卡在此处直到指令预算耗尽）。
	if code, ok := c.PendingInterrupt(); ok {
		return c.takeInterrupt(pc, priv, code)
	}

	// 压缩指令下 PC 仍必须 2 字节对齐；奇数 PC 是取指地址未对齐异常。
	if pc&1 != 0 {
		return c.faultTrap(pc, priv, 0, 2, isa.CauseInsnAddrMisalign, pc)
	}

	// 取指走 FetchWord（Translate + PMP + 物理读）；失败原因可能是页错误
	// （cause 12）或访问错误（cause 1），由 FetchFault 给出精确 cause/tval。
	w, ok := c.FetchWord(pc)
	if !ok {
		cause, tval := c.FetchFault(pc)
		return c.faultTrap(pc, priv, 0, 4, cause, tval)
	}

	// 原始编码与长度：压缩指令先展开成 32 位规范编码。
	var (
		raw  uint32
		orig uint32
		ilen uint8
	)
	lo := uint16(w)
	if lo&0x3 != 0x3 {
		// 低 2 位不是 0b11 → 16 位压缩指令。
		raw32, _, _, ok := isa.ExpandCompressed(lo)
		if !ok {
			// 展开失败即非法指令；mtval 记录原始 16 位编码。
			return c.faultTrap(pc, priv, uint32(lo), 2, isa.CauseIllegalInsn, uint64(lo))
		}
		raw, orig, ilen = raw32, uint32(lo), 2
	} else {
		raw, orig, ilen = w, w, 4
	}

	e, in, ok := isa.Decode(raw)
	if !ok {
		return c.faultTrap(pc, priv, orig, ilen, isa.CauseIllegalInsn, uint64(orig))
	}
	// 压缩指令的 Len 以原始长度为准（执行器需要它计算 jal 的返回地址）。
	in.Len = ilen

	// 顺序推进的默认目标；跳转类执行器会经 SetNextPC 覆盖。
	c.NextPC = pc + uint64(ilen)

	fn := handlerFor(e.Name)
	if fn == nil {
		// 未实现 ≠ 非法：这是 ISS 覆盖缺口，必须让上层看见（而不是静默 trap）。
		return fmt.Errorf("unimplemented: %s", e.Name)
	}

	err := fn(c, &in)
	if err == ErrTrap {
		// 异常已由 Trap 设置 NextPC（trap 入口）；异常指令不计入退休。
		c.PC = c.NextPC
		c.emitTrace(pc, orig, ilen, priv)
		return nil
	}
	if err != nil {
		return err
	}

	// 正常退休：PC 统一从 NextPC 取值。
	// 说明：契约要求「ErrTrap 时不自增」，此处两条路径都写 NextPC，
	// 因为默认值就是 pc+len，跳转路径已由执行器覆盖。
	c.PC = c.NextPC
	c.emitTrace(pc, orig, ilen, priv)
	c.Instret++

	// FP/VP 指令正常退休后把 mstatus.FS/VS 置 Dirty（RISC-V Priv 1.12 §3.1.6.6；
	// 手册侧见 csr.md 的 mstatus 位域）：trap 与上下文切换据此判定是否需要
	// 保存扩展状态。置脏入口由 CSR 轨提供（csr_defs.go），这里只按译码表的
	// 扩展归属分派，避免每个执行器各自重复维护。
	switch e.Ext {
	case isa.ExtNameF, isa.ExtNameD, isa.ExtNameZfh, isa.ExtNameZfa:
		c.MarkFSDirty()
	case isa.ExtNameV:
		c.MarkVSDirty()
	}
	return nil
}

// faultTrap 投递同步异常并输出一条带 trap 的 trace 记录。
// 取指阶段就能发现的异常（未对齐、访问错误、非法编码）都走这里。
func (c *Core) faultTrap(pc uint64, priv Priv, orig uint32, ilen uint8, cause, tval uint64) error {
	// Trap 会把 NextPC 设为 mtvec/stvec 入口；必须同步到 PC，否则异常指令会被反复执行
	// （2026-11-13 修复：非法指令在 PC 处死循环，直到指令预算耗尽）。
	_ = c.Trap(cause, tval)
	c.PC = c.NextPC
	c.emitTrace(pc, orig, ilen, priv)
	return nil
}

// takeInterrupt 在指令边界响应一次异步中断并输出 trace 记录。
//
// 被中断的指令尚未执行（mret 后重新执行），trace 仍按它的原始编码与长度
// 输出一条带 trap 对象的记录，保持 len ∈ {2,4} 的冻结约束；取指失败时
// 退回 (0,4)——此时中断先于取指响应，指令编码本就不可知。
func (c *Core) takeInterrupt(pc uint64, priv Priv, code uint64) error {
	c.clearReservation()
	_ = c.TakeInterrupt(code)
	c.PC = c.NextPC

	orig, ilen := uint32(0), uint8(4)
	if pc&1 == 0 {
		if w, ok := c.FetchWord(pc); ok {
			if lo := uint16(w); lo&0x3 != 0x3 {
				orig, ilen = uint32(lo), 2
			} else {
				orig = w
			}
		}
	}
	c.emitTrace(pc, orig, ilen, priv)
	return nil
}

// Run 持续执行直到 tohost 退出、指令预算耗尽或发生致命错误。
// 返回值：退出码与错误（正常退出时 error 为 nil）。
func (c *Core) Run() (int, error) {
	for !c.Exited {
		if c.Cfg.MaxCycles != 0 && c.Cycles >= c.Cfg.MaxCycles {
			return c.ExitCode, ErrMaxCycles
		}
		if err := c.Step(); err != nil {
			return c.ExitCode, err
		}
	}
	return c.ExitCode, nil
}
