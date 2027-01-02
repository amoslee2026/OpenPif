// 本文件集中实现 LR/SC 保留集（reservation set）的区间语义与失效钩子。
//
// 为什么单独成文件：保留集是**跨执行器**的状态（LR/SC 建立与消费、普通
// store/AMO 失效、异常/中断/xret 失效），把判据集中在一处，避免每个执行器
// 各写一份「地址相等」的近似实现。逐条语义见 exec_rv64a.go 的文件头。
//
// as-built 对齐（RTL 侧实现见 rtl/core/openpif_lsu_m3.sv 的 `rsv_*` 状态）：
//   - 保留 = 字节区间 [Reservation, Reservation+ReservationSize)；
//   - SC 成功 ⇔ SC 的写区间 ⊆ 保留区间；
//   - 同 hart 的任何 store/AMO 写区间与保留区间相交 → 清空；
//   - 取异常/中断、mret/sret → 清空。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 §8.2（LR/SC 保留集与 SC 失败条件）
// @agent-caution `Reservation==0` 是「无保留」哨兵，因此 0 地址上的 LR 记录为
//
//	无保留（见 exec_rv64a.go 文件头 caution；平台不在物理 0 布置可执行 RAM）。
package cpu

// reservationCovers 判断 [addr, addr+size) 是否被当前保留区间完整覆盖。
func (c *Core) reservationCovers(addr, size uint64) bool {
	if c.Reservation == 0 || c.ReservationSize == 0 {
		return false
	}
	return addr >= c.Reservation &&
		addr+size <= c.Reservation+c.ReservationSize
}

// clearReservationOnStore 在某次成功的 store/AMO 之后调用：写区间与保留区间
// 相交则清空保留（「同地址/同保留集的写打断 LR/SC」路径）。
func (c *Core) clearReservationOnStore(addr, size uint64) {
	if c.Reservation == 0 || c.ReservationSize == 0 {
		return
	}
	if addr < c.Reservation+c.ReservationSize && c.Reservation < addr+size {
		c.Reservation, c.ReservationSize = 0, 0
	}
}

// clearReservation 无条件清空保留（异常/中断入口、xret）。
func (c *Core) clearReservation() {
	c.Reservation, c.ReservationSize = 0, 0
}
