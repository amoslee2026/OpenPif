// 本文件锁定 Zicbop 预取提示（prefetch.i / prefetch.r / prefetch.w）的 ISS 语义。
//
// 设计取舍（与 RTL 同源，见 rtl/core/pkg/openpif_core_defs_pkg.sv::openpif_is_prefetch）：
//   - 三条预取都是**提示指令**，规范允许实现为完全 NOP：不写 GPR、不产生异常、
//     不改变架构状态、不依赖特权级、不受 mxstatus.CUSTISAEE 门控。
//   - ISS 不为它们单独建译码条目：它们与 `ori x0, rs1, imm` 是同一个编码格子
//     （opcode=0x13、funct3=110、rd=0），而 x0 写回被 SetReg 直接丢弃，
//     因此 ori 的执行体天然就是「NOP 退休」。本测试把这个等价关系**钉死**：
//     将来若有人给 ori 加副作用（例如把它当顺序点、加门控或写回 x0），这里会失败。
//   - 编码覆盖两种字段布局：厂商 A binutils 2.35 把 offset 放 imm[11:5]、
//     选择子放 imm[1:0]（i=0/r=1/w=3）；imm[11:5] 非零与负偏移两组证明
//     「形状判定」不依赖具体布局（取证见 spec/ip/isa.md §1.6）。
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// TestPrefetchRetiresAsNOP 校验三条预取在 M/S/U 三态、门控关闭时都是
// 「退休 + 无异常 + 无状态变化」。
func TestPrefetchRetiresAsNOP(t *testing.T) {
	// 取证（厂商 A-900-gcc V2.8.1 / binutils 2.35）：
	//   prefetch.i 0(x5)  = 0x0002e013   prefetch.r 0(x5)  = 0x0012e013
	//   prefetch.w 0(x5)  = 0x0032e013   prefetch.i 64(x5) = 0x0402e013
	//   prefetch.r 192(x10) = 0x0c156013 prefetch.w 448(x11) = 0x1c35e013
	raws := []struct {
		name string
		raw  uint32
	}{
		{"prefetch.i_0_x5", 0x0002e013},
		{"prefetch.r_0_x5", 0x0012e013},
		{"prefetch.w_0_x5", 0x0032e013},
		{"prefetch.i_64_x5", 0x0402e013},
		{"prefetch.r_192_x10", 0x0c156013},
		{"prefetch.w_448_x11", 0x1c35e013},
		{"prefetch.i_imm_hi_nonzero", 0x0c02e013}, // imm[11:5] 非零的另一布局
		{"prefetch.max_imm", 0x7ff2e013},          // imm12 = 0x7ff
		{"prefetch.neg_imm", 0x8002e013},          // imm12 = 0x800（符号位为 1）
		{"prefetch.i_zero_base", 0x00006013},      // prefetch.i 0(x0)
	}

	privs := []struct {
		name string
		priv Priv
	}{
		{"M", PrivM},
		{"S", PrivS},
		{"U", PrivU},
	}

	for _, p := range privs {
		for _, tc := range raws {
			t.Run(p.name+"/"+tc.name, func(t *testing.T) {
				c := newTestCore(t, tc.raw)
				c.Priv = p.priv

				// 门控关闭（复位值）：预取属基础 ISA，不得因此报非法指令。
				if CustExtEnabled(c) {
					t.Fatalf("前置条件不成立：复位后 CUSTISAEE 应为 0")
				}
				before := c.X // 数组按值拷贝：寄存器堆快照

				if err := c.Step(); err != nil {
					t.Fatalf("%s: 预取不得返回错误：%v", tc.name, err)
				}
				if got := c.csrPeek(isa.CSRMcause); got != 0 {
					t.Fatalf("%s: 预取不得产生异常（mcause=%d，mtval=%#x）",
						tc.name, got, c.csrPeek(isa.CSRMtval))
				}
				if c.X != before {
					t.Fatalf("%s: 预取改变了架构状态（含 x0）", tc.name)
				}
				if c.Instret != 1 {
					t.Fatalf("%s: instret=%d，期望 1（正常退休）", tc.name, c.Instret)
				}
				if c.PC != testBase+4 {
					t.Fatalf("%s: pc=%#x，期望 %#x", tc.name, c.PC, testBase+4)
				}
			})
		}
	}
}
