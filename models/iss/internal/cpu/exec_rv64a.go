// 本文件实现 RV64A 原子扩展的全部执行器：LR/SC 与 AMO{swap,add,xor,and,or,
// min,max,minu,maxu}.{w,d}。
//
// 单 hart 功能级模型的取舍（OPENPIF ISS 只做架构可见行为，不做缓存一致性时序）：
//   - 保留集（reservation set）按 hart 粒度记录一个**字节区间**：
//     Core.Reservation（起始地址，0 表示无保留）+ Core.ReservationSize（字节数）。
//     LR 建立保留，SC 成功当且仅当「SC 要写的字节区间 ⊆ 保留区间」
//     （Unpriv 2.1 §8.2：SC 只对保留集子集成功，因此 LR.W→SC.D 必失败）。
//   - SC 无论成功还是失败都会清空保留（规范允许失败即让保留失效）。
//   - 同 hart 的**任何**普通 store/AMO 写到保留区间 → 保留失效（对齐到
//     as-built RTL 的 LSU 判据：`rsv_set ∩ 写入区间 != ∅` 即清）。
//   - 取异常/中断、mret/sret 都清空保留（as-built RTL 的 `i_rsv_clr`）。
//   - aq/rl 位在单 hart、无并发观察者的模型里不影响结果，只需正确译码后忽略。
//
// 异常规则：
//   - AMO 与 SC 地址未对齐 → store/AMO 地址未对齐（cause 6，tval=地址）；
//   - LR 地址未对齐 → load 地址未对齐（cause 4，tval=地址）。
//     所有真实访存都经 c.loadMem/c.storeMem，保证 MMU/PMP 接入后自动继承翻译与
//     PMP 检查（不在本文件另造内存访问路径）。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 8 章（A 扩展）；R3S1 §1.2.2 表 1.3
// @agent-caution
//   - 保留地址目前记录的是虚拟地址（I1 取指/访存尚为恒等映射）。MMU 轨接入后，
//     LR/SC 必须改为使用翻译后的物理地址，且译码失败时不得建立保留。
//   - 契约把 Core.Reservation==0 定义为「无保留」，因此地址 0 上的 LR 无法表达
//     有效保留（SC 会失败）。OPENPIF 平台不在物理 0 布置可执行 RAM，可接受。
//   - 普通 store 的失效钩子在 core.MemStore/storeMem（见 clearReservationOnStore）。
//     本文件不再单独写 AMO 的失效逻辑：AMO 的写在 storeMem 里统一处理。
//   - 保留区间用「地址 + 字节数」表达（不是「地址相等」），否则 LR.W→SC.D 会
//     错误地成功（该序列必须失败，见 TestLRWThenSCD）。
package cpu

import "openpif/iss/internal/isa"

// amoOp 是原子内存操作（AMO）的语义编号，与 funct5 一一对应。
type amoOp uint8

const (
	amoSwap amoOp = iota
	amoAdd
	amoXor
	amoAnd
	amoOr
	amoMin
	amoMax
	amoMinU
	amoMaxU
)

// amoTable 声明 A 扩展的 AMO 指令：指令名 → 语义 + 访问宽度（字节）。
//
// 指令名必须与 isa.Entry.Name 逐字一致（译码表来自 riscv-opcodes）。
var amoTable = []struct {
	name string
	op   amoOp
	size uint
}{
	{"amoswap.w", amoSwap, 4},
	{"amoswap.d", amoSwap, 8},
	{"amoadd.w", amoAdd, 4},
	{"amoadd.d", amoAdd, 8},
	{"amoxor.w", amoXor, 4},
	{"amoxor.d", amoXor, 8},
	{"amoand.w", amoAnd, 4},
	{"amoand.d", amoAnd, 8},
	{"amoor.w", amoOr, 4},
	{"amoor.d", amoOr, 8},
	{"amomin.w", amoMin, 4},
	{"amomin.d", amoMin, 8},
	{"amomax.w", amoMax, 4},
	{"amomax.d", amoMax, 8},
	{"amominu.w", amoMinU, 4},
	{"amominu.d", amoMinU, 8},
	{"amomaxu.w", amoMaxU, 4},
	{"amomaxu.d", amoMaxU, 8},
}

// init 注册 LR/SC 与全部 AMO 执行器。
func init() {
	Register("lr.w", func(c *Core, in *isa.Insn) error { return execLR(c, in, 4) })
	Register("lr.d", func(c *Core, in *isa.Insn) error { return execLR(c, in, 8) })
	Register("sc.w", func(c *Core, in *isa.Insn) error { return execSC(c, in, 4) })
	Register("sc.d", func(c *Core, in *isa.Insn) error { return execSC(c, in, 8) })
	for _, e := range amoTable {
		name, op, size := e.name, e.op, e.size
		Register(name, func(c *Core, in *isa.Insn) error { return execAMO(c, in, op, size) })
	}
}

// ── LR / SC ─────────────────────────────────────────────────────────

// execLR 实现 lr.{w,d}：读内存并在本 hart 建立保留。
// size==4 时把读到的 32 位值符号扩展到 64 位写入 rd。
func execLR(c *Core, in *isa.Insn, size uint) error {
	addr := c.X[in.Rs1]
	// 对齐检查与访问错误统一交给 loadMemStrict（cause 4 / 5，tval=地址）。
	// 原子访问不做非对齐拆分：mxstatus.MM 不放宽 LR/SC/AMO 的自然对齐要求。
	v, err := c.loadMemStrict(addr, size)
	if err != nil {
		return err
	}
	// 保留集是「地址区间」的状态：新的 LR 直接覆盖旧的保留（即使覆盖为
	// 「无保留」）。地址 0 是契约的「无保留」哨兵，因此对 0 地址的 LR 记录为
	// 无保留（见文件头 caution），绝不能保留上一次 LR 的陈旧地址。
	c.Reservation = addr
	c.ReservationSize = uint64(size)
	if size == 4 {
		v = sext32(uint32(v))
	}
	c.SetReg(in.Rd, v)
	return nil
}

// execSC 实现 sc.{w,d}：保留集命中时写入 rs2 并令 rd=0，否则不写内存并令 rd=1。
func execSC(c *Core, in *isa.Insn, size uint) error {
	addr := c.X[in.Rs1]
	// SC 的未对齐归入 store/AMO 地址未对齐（cause 6）。
	if addr%uint64(size) != 0 {
		return c.Trap(isa.CauseStoreAddrMisalign, addr)
	}

	// 成功条件（Unpriv 2.1 §8.2）：存在保留，且 SC 要写的字节区间是保留
	// 区间的子集（地址相同 + 尺寸不超过保留；LR.W→SC.D 因此必失败）。
	// 无论成败，SC 之后保留一律清空。
	ok := addr != 0 && c.reservationCovers(addr, uint64(size))
	c.Reservation, c.ReservationSize = 0, 0
	if !ok {
		// 失败路径不访存，也不产生访问异常（与规范「SC 可失败」一致）。
		c.SetReg(in.Rd, 1)
		return nil
	}

	// sc.w 只写低 32 位，storeMem 按 size 截断。
	if err := c.storeMem(addr, size, c.X[in.Rs2]); err != nil {
		return err
	}
	c.SetReg(in.Rd, 0)
	return nil
}

// ── AMO ─────────────────────────────────────────────────────────────

// execAMO 执行一条 AMO：读旧值、按 op 计算新值、写回内存，并把旧值写 rd。
// size==4 时旧值符号扩展到 64 位写入 rd，运算与写内存都只用低 32 位。
func execAMO(c *Core, in *isa.Insn, op amoOp, size uint) error {
	addr := c.X[in.Rs1]
	// AMO 必须自然对齐；未对齐归入 store/AMO 地址未对齐（cause 6）。
	if addr%uint64(size) != 0 {
		return c.Trap(isa.CauseStoreAddrMisalign, addr)
	}

	old, err := c.loadMem(addr, size)
	if err != nil {
		return err
	}

	var newVal uint64
	if size == 4 {
		newVal = uint64(amoApply32(op, uint32(old), uint32(c.X[in.Rs2])))
	} else {
		newVal = amoApply64(op, old, c.X[in.Rs2])
	}

	// 先完成写内存，再写回 rd：若写内存取异常，rd 不应已被改写，
	// 这样外部观察到的架构状态不会出现「半条 AMO」。
	if err := c.storeMem(addr, size, newVal); err != nil {
		return err
	}
	if size == 4 {
		c.SetReg(in.Rd, sext32(uint32(old)))
	} else {
		c.SetReg(in.Rd, old)
	}
	return nil
}

// amoApply32 按语义 op 对 32 位值做运算（min/max 按有符号解释）。
func amoApply32(op amoOp, a, b uint32) uint32 {
	switch op {
	case amoSwap:
		return b
	case amoAdd:
		return a + b
	case amoXor:
		return a ^ b
	case amoAnd:
		return a & b
	case amoOr:
		return a | b
	case amoMin:
		if int32(a) < int32(b) {
			return a
		}
		return b
	case amoMax:
		if int32(a) > int32(b) {
			return a
		}
		return b
	case amoMinU:
		if a < b {
			return a
		}
		return b
	case amoMaxU:
		if a > b {
			return a
		}
		return b
	}
	// 不可达：amoOp 只由 amoTable 产生。返回旧值保持内存不变，避免 panic。
	return a
}

// amoApply64 按语义 op 对 64 位值做运算（min/max 按有符号解释）。
func amoApply64(op amoOp, a, b uint64) uint64 {
	switch op {
	case amoSwap:
		return b
	case amoAdd:
		return a + b
	case amoXor:
		return a ^ b
	case amoAnd:
		return a & b
	case amoOr:
		return a | b
	case amoMin:
		if int64(a) < int64(b) {
			return a
		}
		return b
	case amoMax:
		if int64(a) > int64(b) {
			return a
		}
		return b
	case amoMinU:
		if a < b {
			return a
		}
		return b
	case amoMaxU:
		if a > b {
			return a
		}
		return b
	}
	return a
}
