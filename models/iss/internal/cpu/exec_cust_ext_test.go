// 本文件测试厂商（XThead）扩展：译码、门控开关、位操作、索引访存与 Cache 维护，
// 以及非法编码的 cause/mtval 报告。
//
// 所有编码由公开规范（thead-extension-spec）与 binutils MATCH_TH_* 的位布局构造；
// 关键条目同时用字面量断言，防止手工移位与规范不一致时测试和实现一起错。
//
// @spec-ref R3S1 §3.2（PDF p50–p58）、§18.4（PDF p317）；thead-extension-spec
package cpu

import (
	"strings"
	"testing"

	"openpif/iss/internal/isa"
)

// ── 编码构造 ────────────────────────────────────────────────────────

// encThR 按 custom-0 的 R 型布局构造指令字：funct7 | rs2 | rs1 | funct3 | rd | opcode。
func encThR(funct3, rd, rs1, rs2, funct7 uint32) uint32 {
	return 0x0b | rd<<7 | funct3<<12 | rs1<<15 | rs2<<20 | funct7<<25
}

// encThExt 构造 th.ext/th.extu：imm1 在 bits31:26（高位），imm2 在 bits25:20（低位）。
func encThExt(rd, rs1, imm1, imm2, funct3 uint32) uint32 {
	return 0x0b | rd<<7 | funct3<<12 | rs1<<15 | imm2<<20 | imm1<<26
}

// encThTst 构造 th.tst：funct6=0x22，被测位号 imm6 在 bits25:20。
func encThTst(rd, rs1, imm6 uint32) uint32 {
	return 0x0b | rd<<7 | 1<<12 | rs1<<15 | imm6<<20 | 0x22<<26
}

// encThIdx 构造 XTheadMemIdx 指令：top5 在 bits31:27，imm2 在 bits26:25。
func encThIdx(funct3, rd, rs1, rs2, imm2, top5 uint32) uint32 {
	return 0x0b | rd<<7 | funct3<<12 | rs1<<15 | rs2<<20 | imm2<<25 | top5<<27
}

// encThPair 构造 XTheadMemPair 指令：rd1 在 bits11:7、rd2 在 bits24:20、
// imm2（位移量）在 bits26:25、bits31:27 选择指令。布局见 thead-extension-spec
// 第 10 章（= R3S1 §18.3.13/34/37/42/57）。
func encThPair(funct3, rd1, rs1, rd2, imm2, top5 uint32) uint32 {
	return 0x0b | rd1<<7 | funct3<<12 | rs1<<15 | rd2<<20 | imm2<<25 | top5<<27
}

// xtInstructions 返回本文件实现的全部指令及其规范编码（各带非零操作数）。
// 供门控与译码测试复用，避免两处清单漂移。
func xtInstructions() []struct {
	name string
	raw  uint32
} {
	return []struct {
		name string
		raw  uint32
	}{
		{"th.ext", encThExt(10, 11, 7, 4, 2)},
		{"th.extu", encThExt(10, 11, 7, 4, 3)},
		{"th.ff0", encThR(1, 10, 11, 0, 0x42)},
		{"th.ff1", encThR(1, 10, 11, 0, 0x43)},
		{"th.rev", encThR(1, 10, 11, 0, 0x41)},
		{"th.revw", encThR(1, 10, 11, 0, 0x48)},
		{"th.tstnbz", encThR(1, 10, 11, 0, 0x40)},
		{"th.tst", encThTst(10, 11, 8)},
		// XTheadMac：rd=x10（累积源）、rs1=x11、rs2=x12。
		{"th.mula", encThR(1, 10, 11, 12, 0x10)},
		{"th.muls", encThR(1, 10, 11, 12, 0x11)},
		{"th.mulaw", encThR(1, 10, 11, 12, 0x12)},
		{"th.mulsw", encThR(1, 10, 11, 12, 0x13)},
		{"th.mulah", encThR(1, 10, 11, 12, 0x14)},
		{"th.mulsh", encThR(1, 10, 11, 12, 0x15)},
		{"th.lrb", encThIdx(4, 10, 11, 12, 2, 0x00)},
		{"th.lrh", encThIdx(4, 10, 11, 12, 2, 0x04)},
		{"th.lrw", encThIdx(4, 10, 11, 12, 2, 0x08)},
		{"th.lrd", encThIdx(4, 10, 11, 12, 2, 0x0c)},
		{"th.lrbu", encThIdx(4, 10, 11, 12, 2, 0x10)},
		{"th.lrhu", encThIdx(4, 10, 11, 12, 2, 0x14)},
		{"th.lrwu", encThIdx(4, 10, 11, 12, 2, 0x18)},
		{"th.srb", encThIdx(5, 10, 11, 12, 2, 0x00)},
		{"th.srh", encThIdx(5, 10, 11, 12, 2, 0x04)},
		{"th.srw", encThIdx(5, 10, 11, 12, 2, 0x08)},
		{"th.srd", encThIdx(5, 10, 11, 12, 2, 0x0c)},
		// XTheadMemPair：rd1=x10、基数 rs1=x11、rd2=x12、imm2=1。
		{"th.ldd", encThPair(4, 10, 11, 12, 1, 0x1f)},
		{"th.lwd", encThPair(4, 10, 11, 12, 1, 0x1c)},
		{"th.lwud", encThPair(4, 10, 11, 12, 1, 0x1e)},
		{"th.sdd", encThPair(5, 10, 11, 12, 1, 0x1f)},
		{"th.swd", encThPair(5, 10, 11, 12, 1, 0x1c)},
		{"th.icache.iall", 0x0100000b},
		{"th.icache.ialls", 0x0110000b},
		{"th.icache.iva", 0x0300000b | 11<<15},
		{"th.dcache.call", 0x0010000b},
		{"th.dcache.iall", 0x0020000b},
		{"th.dcache.ciall", 0x0030000b},
		{"th.dcache.cva", 0x0250000b | 11<<15},
		{"th.dcache.civa", 0x0270000b | 11<<15},
		{"th.dcache.cipa", 0x02b0000b | 11<<15},
		{"th.dcache.cpal1", 0x0280000b | 11<<15},
		{"th.dcache.cval1", 0x0240000b | 11<<15},
		// 按 PA 的单行 clean / invalidate（L2 作用域）+ L2 整表 CMO
		{"th.dcache.cpa", 0x0290000b | 11<<15},
		{"th.dcache.ipa", 0x02a0000b | 11<<15},
		// 2026-11-13 第二波：set/way 三条 + VA/PA 单行失效 2 条
		{"th.dcache.csw", 0x0210000b | 11<<15},
		{"th.dcache.isw", 0x0220000b | 11<<15},
		{"th.dcache.cisw", 0x0230000b | 11<<15},
		{"th.dcache.iva", 0x0260000b | 11<<15},
		{"th.icache.ipa", 0x0380000b | 11<<15},
		{"th.l2cache.call", 0x0150000b},
		{"th.l2cache.iall", 0x0160000b},
		{"th.l2cache.ciall", 0x0170000b},
	}
}

// xtEnableGate 打开门控并在测试结束时恢复默认判据。
func xtEnableGate(t *testing.T) {
	t.Helper()
	SetCustExtGateOverride(func(*Core) bool { return true })
	t.Cleanup(func() { SetCustExtGateOverride(nil) })
}

// xtStep 在全新 hart 上铺一条指令并单步执行；setup 用于预置寄存器/内存。
func xtStep(t *testing.T, raw uint32, setup func(*Core)) *Core {
	t.Helper()
	c := newTestCore(t)
	if setup != nil {
		setup(c)
	}
	if !c.Bus.Store(testBase, 4, uint64(raw)) {
		t.Fatalf("装载指令 0x%08x 失败", raw)
	}
	if err := c.Step(); err != nil {
		t.Fatalf("执行 0x%08x 失败: %v", raw, err)
	}
	return c
}

// xtWantTrap 断言最近一次异常为指定 cause/tval/epc。
func xtWantTrap(t *testing.T, c *Core, cause, tval, epc uint64) {
	t.Helper()
	if got := c.csrPeek(isa.CSRMcause); got != cause {
		t.Errorf("mcause=%d，期望 %d", got, cause)
	}
	if got := c.csrPeek(isa.CSRMtval); got != tval {
		t.Errorf("mtval=%#x，期望 %#x", got, tval)
	}
	if got := c.csrPeek(isa.CSRMepc); got != epc {
		t.Errorf("mepc=%#x，期望 %#x", got, epc)
	}
}

// ── 译码 ────────────────────────────────────────────────────────────

// TestXTheadDecode 校验手写 Match/Mask 与规范编码一致，且不与生成表冲突。
func TestXTheadDecode(t *testing.T) {
	for _, tc := range xtInstructions() {
		e, in, ok := isa.Decode(tc.raw)
		if !ok {
			t.Errorf("%s (0x%08x) 译码失败", tc.name, tc.raw)
			continue
		}
		if e.Name != tc.name {
			t.Errorf("0x%08x 译码为 %s，期望 %s", tc.raw, e.Name, tc.name)
		}
		if in.Raw != tc.raw || in.Len != 4 {
			t.Errorf("%s 的 Insn 字段异常：raw=0x%08x len=%d", tc.name, in.Raw, in.Len)
		}
	}

	// 关键条目的字面量编码（与 binutils MATCH_TH_* 一致），锁定位段位置。
	literal := []struct {
		raw  uint32
		name string
	}{
		{0x0000200b, "th.ext"},
		{0x0000300b, "th.extu"},
		{0x8400100b, "th.ff0"},
		{0x8600100b, "th.ff1"},
		{0x8200100b, "th.rev"},
		{0x9000100b, "th.revw"},
		{0x8000100b, "th.tstnbz"},
		{0x8800100b, "th.tst"},
		// XTheadMac：bits31:25 的操作号（binutils MATCH_TH_MULA..MULSH）。
		{0x2000100b, "th.mula"},
		{0x2200100b, "th.muls"},
		{0x2400100b, "th.mulaw"},
		{0x2600100b, "th.mulsw"},
		{0x2800100b, "th.mulah"},
		{0x2a00100b, "th.mulsh"},
		{0x0000400b, "th.lrb"},
		{0x2000400b, "th.lrh"},
		{0x4000400b, "th.lrw"},
		{0x6000400b, "th.lrd"},
		{0x8000400b, "th.lrbu"},
		{0xa000400b, "th.lrhu"},
		{0xc000400b, "th.lrwu"},
		{0x0000500b, "th.srb"},
		{0x2000500b, "th.srh"},
		{0x4000500b, "th.srw"},
		{0x6000500b, "th.srd"},
		// XTheadMemPair：最小编码（所有寄存器/imm2 = 0）的 bits31:27 定位。
		{0xf800400b, "th.ldd"},
		{0xe000400b, "th.lwd"},
		{0xf000400b, "th.lwud"},
		{0xf800500b, "th.sdd"},
		{0xe000500b, "th.swd"},
		{0x0100000b, "th.icache.iall"},
		{0x0110000b, "th.icache.ialls"},
		{0x0300000b, "th.icache.iva"},
		{0x0010000b, "th.dcache.call"},
		{0x0020000b, "th.dcache.iall"},
		{0x0030000b, "th.dcache.ciall"},
		{0x0250000b, "th.dcache.cva"},
		{0x0270000b, "th.dcache.civa"},
		{0x02b0000b, "th.dcache.cipa"},
		{0x0280000b, "th.dcache.cpal1"},
		{0x0240000b, "th.dcache.cval1"},
		// 第二波：set/way 与单行失效的 bits31:20 选择子（与 0x001/0x002/0x003
		// 等无 rs1 的整表操作**不同码**：bit25 为 1）
		{0x0210000b, "th.dcache.csw"},
		{0x0210000b | 5<<15, "th.dcache.csw"},
		{0x0220000b | 5<<15, "th.dcache.isw"},
		{0x0230000b | 5<<15, "th.dcache.cisw"},
		{0x0260000b | 5<<15, "th.dcache.iva"},
		{0x0380000b | 5<<15, "th.icache.ipa"},
	}
	for _, tc := range literal {
		e, _, ok := isa.Decode(tc.raw)
		if !ok || e.Name != tc.name {
			t.Errorf("字面量 0x%08x：译码为 %v，期望 %s", tc.raw, e, tc.name)
		}
	}

	// 未分配/越界编码必须译码失败（交给 Step 报非法指令）。
	for _, raw := range []uint32{
		0x0000600b,              // custom-0，funct3=110 未分配
		0x0000700b,              // custom-0，funct3=111 未分配
		0x8400100b | 1<<20,      // th.ff0 的 bits31:20 被改写
		0x8800100b | 0x04000000, // th.tst 的 funct6 被改写
		0xf000500b,              // 「th.swud」：规范无此指令（字对 store 只有 swd）
		0xe800400b,              // bits31:27 = 11101：MemPair 未分配的操作码
	} {
		if e, _, ok := isa.Decode(raw); ok {
			t.Errorf("非法编码 0x%08x 不应译码成功（得到 %s）", raw, e.Name)
		}
	}
}

// ── 门控 ────────────────────────────────────────────────────────────

// TestXTheadGateClosed 校验门控关闭时每条厂商指令都报非法指令，且不产生副作用。
func TestXTheadGateClosed(t *testing.T) {
	SetCustExtGateOverride(func(*Core) bool { return false })
	t.Cleanup(func() { SetCustExtGateOverride(nil) })

	for _, tc := range xtInstructions() {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, nil)
			xtWantTrap(t, c, isa.CauseIllegalInsn, uint64(tc.raw), testBase)
			if c.Instret != 0 {
				t.Errorf("非法指令不应退休：instret=%d", c.Instret)
			}
			if c.X[10] != 0 {
				t.Errorf("门控关闭时 rd 不应被写：x10=%#x", c.X[10])
			}
		})
	}
}

// TestXTheadGateReadsMXStatus 校验默认门控判据来自 mxstatus CSR（当前哑寄存器读到 0）。
func TestXTheadGateReadsMXStatus(t *testing.T) {
	SetCustExtGateOverride(nil)
	c := newTestCore(t)

	v, ok := c.CSRRead(isa.CSRMxstatus)
	if !ok {
		t.Fatal("mxstatus CSR 未登记")
	}
	want := v&(1<<uint(MXStatusCustISAEEBit)) != 0
	if got := CustExtEnabled(c); got != want {
		t.Fatalf("CustExtEnabled=%v，期望 %v（mxstatus=%#x）", got, want, v)
	}
	if want {
		t.Skip("mxstatus.CUSTISAEE 已为 1，门控默认开启，跳过关闭断言")
	}

	// 默认关闭时执行任意一条厂商指令都应非法。
	raw := encThR(1, 10, 11, 0, 0x41) // th.rev
	c = xtStep(t, raw, nil)
	xtWantTrap(t, c, isa.CauseIllegalInsn, uint64(raw), testBase)
}

// TestXTheadGateOpen 校验门控打开后指令正常退休。
func TestXTheadGateOpen(t *testing.T) {
	xtEnableGate(t)
	raw := encThR(1, 10, 11, 0, 0x41) // th.rev x10, x11
	c := xtStep(t, raw, func(c *Core) { c.X[11] = 0x0123456789abcdef })
	if c.Instret != 1 {
		t.Errorf("instret=%d，期望 1", c.Instret)
	}
	if c.PC != testBase+4 {
		t.Errorf("PC=%#x，期望 %#x", c.PC, testBase+4)
	}
	if c.X[10] != 0xefcdab8967452301 {
		t.Errorf("th.rev 结果=%#x", c.X[10])
	}
}

// ── 乘累加（XTheadMac）─────────────────────────────────────────────

// TestXTheadMac 覆盖六条乘累加的语义：rd 同时是累积源、加减方向、
// 双字/字/半字三种结果口径（sext.w / sext.h 组合）。
func TestXTheadMac(t *testing.T) {
	xtEnableGate(t)

	cases := []struct {
		name string
		raw  uint32
		acc  uint64
		rs1  uint64
		rs2  uint64
		want uint64
	}{
		// th.mula：rd + (rs1 × rs2)[63:0]
		{"mula 基本", encThR(1, 10, 11, 12, 0x10), 100, 7, 9, 163},
		{"mula 回绕", encThR(1, 10, 11, 12, 0x10), ^uint64(0), 2, 1, 1},
		{"mula 负乘", encThR(1, 10, 11, 12, 0x10), 10, ^uint64(0), 2, 8},
		// th.muls：rd - (rs1 × rs2)[63:0]
		{"muls 基本", encThR(1, 10, 11, 12, 0x11), 100, 7, 9, 37},
		{"muls 负数结果", encThR(1, 10, 11, 12, 0x11), 0, 2, 3, ^uint64(0) - 5},
		// th.mulaw：sext.w 操作数，结果 sext.w
		{"mulaw 截断到 32 位", encThR(1, 10, 11, 12, 0x12), 0x1_0000_0000, 3, 4, 12},
		{"mulaw 负积符号扩展", encThR(1, 10, 11, 12, 0x12), 0, ^uint64(0), 2, ^uint64(0) - 1},
		{"mulaw 只看低 32 位", encThR(1, 10, 11, 12, 0x12), 0, 0x1_0000_0005, 3, 15},
		// th.mulsw
		{"mulsw 基本", encThR(1, 10, 11, 12, 0x13), 100, 3, 4, 88},
		{"mulsw 负积", encThR(1, 10, 11, 12, 0x13), 100, 0xffff_fffe, 3, 106},
		// th.mulah：sext.h 操作数，结果 sext.w
		{"mulah 基本", encThR(1, 10, 11, 12, 0x14), 1, 0xffff_ffff_ffff_0003, 4, 13},
		{"mulah 负半字", encThR(1, 10, 11, 12, 0x14), 0, 0xffff, 2, ^uint64(0) - 1},
		// th.mulsh
		{"mulsh 基本", encThR(1, 10, 11, 12, 0x15), 20, 3, 4, 8},
		{"mulsh 负半字", encThR(1, 10, 11, 12, 0x15), 0, 0xffff, 2, 2},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			// 编码里的 rd 槽位是 x10、rs1 = x11、rs2 = x12。
			c := xtStep(t, tc.raw, func(c *Core) {
				c.X[10] = tc.acc
				c.X[11] = tc.rs1
				c.X[12] = tc.rs2
			})
			if c.X[10] != tc.want {
				t.Errorf("x10=%#x，期望 %#x", c.X[10], tc.want)
			}
		})
	}
}

// ── 位操作 ──────────────────────────────────────────────────────────

// TestXTheadBitOps 覆盖位段提取、前导位计数、字节序与位/零字节测试的典型值与边界。
func TestXTheadBitOps(t *testing.T) {
	xtEnableGate(t)

	cases := []struct {
		name  string
		raw   uint32
		setup func(*Core)
		want  uint64
	}{
		// th.ext：位段 [7:4] = 0x8，按 4 位符号扩展为全 1…1000。
		{"ext 符号扩展", encThExt(10, 11, 7, 4, 2), func(c *Core) { c.X[11] = 0x180 }, 0xfffffffffffffff8},
		// th.extu：同一-位段零扩展。
		{"extu 零扩展", encThExt(10, 11, 7, 4, 3), func(c *Core) { c.X[11] = 0x1f0 }, 0xf},
		// th.ext 全宽（imm1=63, imm2=0）：原值返回。
		{"ext 全宽", encThExt(10, 11, 63, 0, 2), func(c *Core) { c.X[11] = 0x8000000000000001 }, 0x8000000000000001},
		// th.ext bit0。
		{"ext bit0", encThExt(10, 11, 0, 0, 3), func(c *Core) { c.X[11] = 0x2 }, 0},
		// th.ext imm1<imm2：手册未定义，本实现按空位段返回 0。
		{"ext 空位段", encThExt(10, 11, 3, 5, 2), func(c *Core) { c.X[11] = ^uint64(0) }, 0},

		// th.ff0：前导 1 个数。
		{"ff0 最高位为 0", encThR(1, 10, 11, 0, 0x42), func(c *Core) { c.X[11] = 0 }, 0},
		{"ff0 全 1", encThR(1, 10, 11, 0, 0x42), func(c *Core) { c.X[11] = ^uint64(0) }, 64},
		{"ff0 前导 4 个 1", encThR(1, 10, 11, 0, 0x42), func(c *Core) { c.X[11] = 0xf000000000000000 }, 4},

		// th.ff1：前导 0 个数。
		{"ff1 全 0", encThR(1, 10, 11, 0, 0x43), func(c *Core) { c.X[11] = 0 }, 64},
		{"ff1 最高位为 1", encThR(1, 10, 11, 0, 0x43), func(c *Core) { c.X[11] = 0x8000000000000000 }, 0},
		{"ff1 前导 4 个 0", encThR(1, 10, 11, 0, 0x43), func(c *Core) { c.X[11] = 0x0f00000000000000 }, 4},

		// th.rev / th.revw。
		{"rev", encThR(1, 10, 11, 0, 0x41), func(c *Core) { c.X[11] = 0x0123456789abcdef }, 0xefcdab8967452301},
		{"revw 符号扩展", encThR(1, 10, 11, 0, 0x48), func(c *Core) { c.X[11] = 0x1122334455667788 }, 0xffffffff88776655},

		// th.tst：被测位号 8 / 9。
		{"tst 命中", encThTst(10, 11, 8), func(c *Core) { c.X[11] = 0x100 }, 1},
		{"tst 未命中", encThTst(10, 11, 9), func(c *Core) { c.X[11] = 0x100 }, 0},
		{"tst bit63", encThTst(10, 11, 63), func(c *Core) { c.X[11] = 0x8000000000000000 }, 1},

		// th.tstnbz：零字节位置输出 0xff。
		{"tstnbz", encThR(1, 10, 11, 0, 0x40), func(c *Core) { c.X[11] = 0x00ff00ff00ff00ff }, 0xff00ff00ff00ff00},
		{"tstnbz 无零字节", encThR(1, 10, 11, 0, 0x40), func(c *Core) { c.X[11] = ^uint64(0) }, 0},
		{"tstnbz 全零", encThR(1, 10, 11, 0, 0x40), func(c *Core) { c.X[11] = 0 }, ^uint64(0)},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, tc.setup)
			if c.X[10] != tc.want {
				t.Errorf("x10=%#x，期望 %#x", c.X[10], tc.want)
			}
		})
	}
}

// ── 索引访存 ────────────────────────────────────────────────────────

// xtMemSetup 把 rs1 指向数据区、rs2 作为索引；数据区内容由调用方写入。
func xtMemSetup(c *Core) {
	c.X[1] = testBase + 0x100
	c.X[2] = 4 // addr = rs1 + (rs2 << imm2) = +0x110（imm2=2）
}

// TestXTheadIndexedLoads 校验各种宽度的符号/零扩展 load。
func TestXTheadIndexedLoads(t *testing.T) {
	xtEnableGate(t)
	const dataAddr = testBase + 0x110
	const memVal = uint64(0xffff80008000ff80)

	cases := []struct {
		name string
		raw  uint32
		want uint64
	}{
		{"lrb 符号扩展", encThIdx(4, 10, 1, 2, 2, 0x00), 0xffffffffffffff80},
		{"lrbu 零扩展", encThIdx(4, 10, 1, 2, 2, 0x10), 0x80},
		{"lrh 符号扩展", encThIdx(4, 10, 1, 2, 2, 0x04), 0xffffffffffffff80},
		{"lrhu 零扩展", encThIdx(4, 10, 1, 2, 2, 0x14), 0xff80},
		{"lrw 符号扩展", encThIdx(4, 10, 1, 2, 2, 0x08), 0xffffffff8000ff80},
		{"lrwu 零扩展", encThIdx(4, 10, 1, 2, 2, 0x18), 0x8000ff80},
		{"lrd", encThIdx(4, 10, 1, 2, 2, 0x0c), memVal},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, func(c *Core) {
				xtMemSetup(c)
				if !c.Bus.Store(dataAddr, 8, memVal) {
					t.Fatalf("写入测试数据失败")
				}
			})
			if c.X[10] != tc.want {
				t.Errorf("x10=%#x，期望 %#x", c.X[10], tc.want)
			}
		})
	}
}

// TestXTheadIndexedStores 校验各宽度 store，以及被存值来自 rd 槽位。
func TestXTheadIndexedStores(t *testing.T) {
	xtEnableGate(t)
	const dataAddr = testBase + 0x110
	const storeVal = uint64(0x1122334455667788)

	cases := []struct {
		name string
		raw  uint32
		want uint64
	}{
		{"srb", encThIdx(5, 10, 1, 2, 2, 0x00), 0x88},
		{"srh", encThIdx(5, 10, 1, 2, 2, 0x04), 0x7788},
		{"srw", encThIdx(5, 10, 1, 2, 2, 0x08), 0x55667788},
		{"srd", encThIdx(5, 10, 1, 2, 2, 0x0c), storeVal},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, func(c *Core) {
				xtMemSetup(c)
				c.X[10] = storeVal
			})
			got, ok := c.Bus.Load(dataAddr, 8)
			if !ok {
				t.Fatal("读回测试数据失败")
			}
			if got != tc.want {
				t.Errorf("内存=%#x，期望 %#x", got, tc.want)
			}
		})
	}
}

// TestXTheadIndexedUR 校验 UR 族（th.lurb/lurh/lurw/lurd/lurbu/lurhu/lurwu、
// th.surb/surh/surw/surd）的**索引零扩展**：与 LR*/SR* 的唯一差别是
// addr = rs1 + (zero_extend(rs2) << imm2)（thead-extension-spec §9.1.34/§9.1.41）。
// 用例把索引的高 32 位全部置 1：UR 只看低 32 bit，SR/LR 会算出完全不同的地址。
func TestXTheadIndexedUR(t *testing.T) {
	xtEnableGate(t)

	// 索引 = 0xFFFF_FFFF_0000_0004：低 32 bit 与 xtMemSetup 相同（4），
	// 但高 32 位非零 —— 只有 zero_extend 才落到 +0x110。
	setup := func(c *Core) {
		xtMemSetup(c)
		c.X[2] = 0xffff_ffff_0000_0004
	}
	const dataAddr = testBase + 0x110
	const memVal = uint64(0xffff80008000ff80)

	loads := []struct {
		name string
		raw  uint32
		want uint64
	}{
		{"lurb", encThIdx(4, 10, 1, 2, 2, 0x02), 0xffffffffffffff80},
		{"lurh", encThIdx(4, 10, 1, 2, 2, 0x06), 0xffffffffffffff80},
		{"lurw", encThIdx(4, 10, 1, 2, 2, 0x0a), 0xffffffff8000ff80},
		{"lurd", encThIdx(4, 10, 1, 2, 2, 0x0e), memVal},
		{"lurbu", encThIdx(4, 10, 1, 2, 2, 0x12), 0x80},
		{"lurhu", encThIdx(4, 10, 1, 2, 2, 0x16), 0xff80},
		{"lurwu", encThIdx(4, 10, 1, 2, 2, 0x1a), 0x8000ff80},
	}
	for _, tc := range loads {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, func(c *Core) {
				setup(c)
				if !c.Bus.Store(dataAddr, 8, memVal) {
					t.Fatalf("写入测试数据失败")
				}
			})
			if c.X[10] != tc.want {
				t.Errorf("x10=%#x，期望 %#x", c.X[10], tc.want)
			}
		})
	}

	const storeVal = uint64(0x1122334455667788)
	stores := []struct {
		name string
		raw  uint32
		want uint64
	}{
		{"surb", encThIdx(5, 10, 1, 2, 2, 0x02), 0x88},
		{"surh", encThIdx(5, 10, 1, 2, 2, 0x06), 0x7788},
		{"surw", encThIdx(5, 10, 1, 2, 2, 0x0a), 0x55667788},
		{"surd", encThIdx(5, 10, 1, 2, 2, 0x0e), storeVal},
	}
	for _, tc := range stores {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, func(c *Core) {
				setup(c)
				c.X[10] = storeVal
			})
			got, ok := c.Bus.Load(dataAddr, 8)
			if !ok {
				t.Fatal("读回测试数据失败")
			}
			if got != tc.want {
				t.Errorf("内存=%#x，期望 %#x", got, tc.want)
			}
		})
	}

	// 反向证据：同样的索引交给 th.srb（非 UR）必须落到另一个地址（写不中 dataAddr）。
	t.Run("srb 不零扩展（对照）", func(t *testing.T) {
		c := xtStep(t, encThIdx(5, 10, 1, 2, 2, 0x00), func(c *Core) {
			setup(c)
			c.X[10] = storeVal
		})
		got, ok := c.Bus.Load(dataAddr, 8)
		if ok && got == storeVal&0xff {
			t.Errorf("th.srb 也写到了 +0x110：zero_extend 差异未被区分")
		}
	})
}

// TestXTheadIndexedAccessFaults 校验索引访存沿用基础 load/store 的异常语义。
func TestXTheadIndexedAccessFaults(t *testing.T) {
	xtEnableGate(t)

	// 非对齐 load：addr = base+0x100+1（imm2=0, rs2=1）。
	t.Run("load 非对齐", func(t *testing.T) {
		raw := encThIdx(4, 10, 1, 2, 0, 0x08) // th.lrw
		c := xtStep(t, raw, func(c *Core) {
			c.X[1] = testBase + 0x100
			c.X[2] = 1
			// MM=1（复位值）时硬件拆分非对齐访问；此处显式关闭以验证异常路径。
			c.csrPoke(isa.CSRMxstatus, 0)
		})
		xtWantTrap(t, c, isa.CauseLoadAddrMisalign, testBase+0x101, testBase)
	})

	// 非对齐 store。
	t.Run("store 非对齐", func(t *testing.T) {
		raw := encThIdx(5, 10, 1, 2, 0, 0x08) // th.srw
		c := xtStep(t, raw, func(c *Core) {
			c.X[1] = testBase + 0x100
			c.X[2] = 1
			c.X[10] = 0xaabbccdd
			c.csrPoke(isa.CSRMxstatus, 0)
		})
		xtWantTrap(t, c, isa.CauseStoreAddrMisalign, testBase+0x101, testBase)
	})

	// 越界访问：地址落在 RAM 之外**且不在 SO(Device) 段**。
	//   注：0x4000_0000 属 PMA 段 2（SO），按 A-150 数据访问是「强序旁路、读 0、
	//   不 fault」，因此这里改用 testBase+testSize（段 3 cacheable、未映射）来
	//   验证「未映射 cacheable 地址 → load access fault」。
	t.Run("load 越界", func(t *testing.T) {
		raw := encThIdx(4, 10, 1, 2, 0, 0x0c) // th.lrd
		c := xtStep(t, raw, func(c *Core) {
			c.X[1] = testBase + testSize
			c.X[2] = 0
		})
		xtWantTrap(t, c, isa.CauseLoadAccessFault, testBase+testSize, testBase)
	})

	// A-150 的反向证据：SO 段的数据访问**不** fault（读 0 / 写忽略）。
	t.Run("SO 段 load 不 fault（A-150）", func(t *testing.T) {
		raw := encThIdx(4, 10, 1, 2, 0, 0x0c) // th.lrd
		c := xtStep(t, raw, func(c *Core) {
			c.X[1] = 0x4000_0000 // PMA 段 2 = SO
			c.X[2] = 0
		})
		if got := c.X[10]; got != 0 {
			t.Errorf("SO 段读回 %#x，期望 0（强序旁路读 0）", got)
		}
	})
}

// ── 双寄存器访存（XTheadMemPair）──────────────────────────────────────

// TestXTheadMemPairLoads 校验 ldd/lwd/lwud 的成对装载、符号扩展与地址算
// （addr = rs1 + (imm2 << 4) 对 64 位对、<< 3 对 32 位对）。
//
// 退休口径：规范 Operation 先写 rd1 后写 rd2，ISS 以「最后一次 SetReg」作为
// trace 的 rd/wdata，因此这里同时断言 lastRd==rd2——RTL 的退休观测必须同口径
// （见 openpif_core.sv「退休观测」与 设计计划文档（未随仓分发））。
func TestXTheadMemPairLoads(t *testing.T) {
	xtEnableGate(t)
	const dataAddr = testBase + 0x300 // 16 B 对齐
	// 32 位对读到 [dataAddr+8, +16)；64 位对读到 [dataAddr+16, +32)。
	lo := uint64(0x8000_ff80_0000_0080) // 低 4B=0x00000080，高 4B=0x8000ff80
	p := uint64(0x1122_3344_5566_7788)
	q := uint64(0x99aa_bbcc_ddee_ff00)

	cases := []struct {
		name         string
		raw          uint32
		want1, want2 uint64
	}{
		// imm2=1 → +16（64 位对）/ +8（32 位对）
		{"ldd 64 位对", encThPair(4, 10, 1, 11, 1, 0x1f), p, q},
		{"lwd 符号扩展", encThPair(4, 10, 1, 11, 1, 0x1c),
			uint64(int64(int32(uint32(lo)))), uint64(int64(int32(uint32(lo >> 32))))},
		{"lwud 零扩展", encThPair(4, 10, 1, 11, 1, 0x1e),
			uint64(uint32(lo)), uint64(uint32(lo >> 32))},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, func(c *Core) {
				c.X[1] = dataAddr
				if !c.Bus.Store(dataAddr+8, 8, lo) ||
					!c.Bus.Store(dataAddr+16, 8, p) ||
					!c.Bus.Store(dataAddr+24, 8, q) {
					t.Fatalf("写入测试数据失败")
				}
			})
			if c.X[10] != tc.want1 || c.X[11] != tc.want2 {
				t.Errorf("x10=%#x x11=%#x，期望 %#x/%#x",
					c.X[10], c.X[11], tc.want1, tc.want2)
			}
			if !c.lastRdValid || c.lastRd != 11 {
				t.Errorf("退休 trace 的 rd 应报告 rd2（x11），实际 rd=%d valid=%v",
					c.lastRd, c.lastRdValid)
			}
		})
	}
}

// TestXTheadMemPairStores 校验 sdd/swd：两个源都在寄存器里（rd1/rd2），
// 落盘顺序 = 先低地址（rd1）后高地址（rd2）。
func TestXTheadMemPairStores(t *testing.T) {
	xtEnableGate(t)
	const dataAddr = testBase + 0x300
	v1 := uint64(0x1122_3344_5566_7788)
	v2 := uint64(0x99aa_bbcc_ddee_ff00)

	cases := []struct {
		name string
		raw  uint32
		want [2]uint64
	}{
		{"sdd", encThPair(5, 10, 1, 11, 1, 0x1f), [2]uint64{v1, v2}},
		{"swd", encThPair(5, 10, 1, 11, 1, 0x1c),
			[2]uint64{uint64(uint32(v1)), uint64(uint32(v2))}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := xtStep(t, tc.raw, func(c *Core) {
				c.X[1] = dataAddr
				c.X[10] = v1
				c.X[11] = v2
			})
			// sdd：(+16, +24) 各 8 B；swd：(+8, +12) 各 4 B。
			off, width := uint64(16), uint(8)
			if tc.name == "swd" {
				off, width = 8, 4
			}
			got1, ok1 := c.Bus.Load(dataAddr+off, width)
			got2, ok2 := c.Bus.Load(dataAddr+off+uint64(width), width)
			if !ok1 || !ok2 {
				t.Fatal("读回测试数据失败")
			}
			if got1 != tc.want[0] || got2 != tc.want[1] {
				t.Errorf("内存=%#x/%#x，期望 %#x/%#x", got1, got2, tc.want[0], tc.want[1])
			}
			if c.lastRdValid {
				t.Errorf("store 类不应报告 rd 写回（rd=%d）", c.lastRd)
			}
		})
	}
}

// TestXTheadMemPairFaults 校验异常语义与「两条对应 load/store」一致：
//   - 非对齐：第一笔即报 cause 4/6，台账（tval）是起始地址；
//   - 第二笔越界：load 两笔都不写寄存器（rd1 不变）；store 第一笔已生效
//     （与两条独立 store 的可观察行为一致）。
func TestXTheadMemPairFaults(t *testing.T) {
	xtEnableGate(t)

	t.Run("ldd 非对齐", func(t *testing.T) {
		c := xtStep(t, encThPair(4, 10, 1, 11, 0, 0x1f), func(c *Core) {
			c.X[1] = testBase + 0x301
			c.X[10] = 0xdead
			c.X[11] = 0xbeef
			c.csrPoke(isa.CSRMxstatus, 0) // 关闭 MM 拆分，强制异常
		})
		xtWantTrap(t, c, isa.CauseLoadAddrMisalign, testBase+0x301, testBase)
		if c.X[10] != 0xdead || c.X[11] != 0xbeef {
			t.Errorf("异常时不得写回：x10=%#x x11=%#x", c.X[10], c.X[11])
		}
	})

	t.Run("ldd 第二笔越界", func(t *testing.T) {
		// RAM 是 [testBase, testBase+1MiB)：第一笔落在末尾 8 B，第二笔越界。
		c := xtStep(t, encThPair(4, 10, 1, 11, 0, 0x1f), func(c *Core) {
			c.X[1] = testBase + testSize - 8
			c.X[10] = 0xdead
			c.X[11] = 0xbeef
		})
		xtWantTrap(t, c, isa.CauseLoadAccessFault, testBase+testSize, testBase)
		if c.X[10] != 0xdead || c.X[11] != 0xbeef {
			t.Errorf("load 对出错时两笔都不写：x10=%#x x11=%#x", c.X[10], c.X[11])
		}
	})

	t.Run("sdd 第二笔越界", func(t *testing.T) {
		c := xtStep(t, encThPair(5, 10, 1, 11, 0, 0x1f), func(c *Core) {
			c.X[1] = testBase + testSize - 8
			c.X[10] = 0x0123_4567_89ab_cdef
			c.X[11] = 0xfedc_ba98_7654_3210
		})
		xtWantTrap(t, c, isa.CauseStoreAccessFault, testBase+testSize, testBase)
		got, ok := c.Bus.Load(testBase+testSize-8, 8)
		if !ok || got != 0x0123_4567_89ab_cdef {
			t.Errorf("第一笔 store 应已生效：mem=%#x ok=%v", got, ok)
		}
	})
}

// ── Cache 维护 ──────────────────────────────────────────────────────
// TestXTheadCacheOps 校验 Cache 指令在 M/S 态是架构可见 no-op，U 态非法。
func TestXTheadCacheOps(t *testing.T) {
	xtEnableGate(t)

	for _, tc := range xtInstructions() {
		if !strings.HasPrefix(tc.name, "th.icache.") &&
			!strings.HasPrefix(tc.name, "th.dcache.") &&
			!strings.HasPrefix(tc.name, "th.l2cache.") {
			continue
		}
		t.Run(tc.name+"/M", func(t *testing.T) {
			c := xtStep(t, tc.raw, nil)
			if c.Instret != 1 || c.PC != testBase+4 {
				t.Errorf("Cache 指令应正常退休：instret=%d PC=%#x", c.Instret, c.PC)
			}
			if c.X[10] != 0 || c.X[11] != 0 {
				t.Errorf("Cache 指令不应改寄存器")
			}
		})
		t.Run(tc.name+"/U", func(t *testing.T) {
			c := xtStep(t, tc.raw, func(c *Core) { c.Priv = PrivU })
			xtWantTrap(t, c, isa.CauseIllegalInsn, uint64(tc.raw), testBase)
		})
	}
}

// ── handler 完整性 ──────────────────────────────────────────────────

// TestXTheadEntriesRegistered 保证每个条目都有同名执行器（门控包装后仍可见）。
func TestXTheadEntriesRegistered(t *testing.T) {
	for _, tc := range xtInstructions() {
		if handlerFor(tc.name) == nil {
			t.Errorf("%s 缺少执行器", tc.name)
		}
		if isa.FindByName(tc.name) == nil {
			t.Errorf("%s 缺少译码条目", tc.name)
		}
	}
}

// ── 门控的 CSR 路径（M3 XT：mxstatus.CUSTISAEE，A-31 位号推定）────────

// TestXTheadGateViaMXStatusCSR 校验门控**经 CSR 路径**开关：
//
//	csrs mxstatus, 1<<22 后读回 bit22=1，厂商指令由非法转正常；
//	csrc 关闭后同一指令再次非法（cause 2，mtval=原始编码）。
//
// 与 TestXTheadGateOpen 的 override 钩子不同，本测试走生产判据
// （CustExtEnabled 读 mxstatus），覆盖 CSR 位域与译码/门控的整条链路。
func TestXTheadGateViaMXStatusCSR(t *testing.T) {
	SetCustExtGateOverride(nil)
	t.Cleanup(func() { SetCustExtGateOverride(nil) })

	const bitMask uint64 = 1 << 22
	csrs := encCSR(2, 10, 12, isa.CSRMxstatus) // csrrs x10, mxstatus, x12
	csrc := encCSR(3, 10, 12, isa.CSRMxstatus) // csrrc x10, mxstatus, x12
	raw := encThR(1, 10, 11, 0, 0x41)          // th.rev x10, x11

	// 1) 复位后 bit22=0：厂商指令非法。
	c := xtStep(t, raw, nil)
	xtWantTrap(t, c, isa.CauseIllegalInsn, uint64(raw), testBase)

	// 2) csrs 打开门控 → 读回 bit22=1，随后 th.rev 正常退休。
	c = newTestCore(t)
	if !c.Bus.Store(testBase, 4, uint64(csrs)) {
		t.Fatal("装载 csrs 失败")
	}
	c.X[12] = bitMask
	if err := c.Step(); err != nil {
		t.Fatalf("执行 csrs 失败: %v", err)
	}
	// csrs 的目的寄存器拿到的是**旧值**（bit22=0），新值要另读 CSR 才可见。
	if v, ok := c.CSRRead(isa.CSRMxstatus); !ok || v&bitMask == 0 {
		t.Fatalf("csrs 后 mxstatus=%#x，期望 bit22 置位", v)
	}
	if !CustExtEnabled(c) {
		t.Fatal("csrs mxstatus 后 CustExtEnabled=false，期望 true")
	}
	if !c.Bus.Store(c.PC, 4, uint64(raw)) {
		t.Fatal("装载 th.rev 失败")
	}
	c.X[11] = 0x0123456789abcdef
	if err := c.Step(); err != nil {
		t.Fatalf("门控打开后执行 th.rev 失败: %v", err)
	}
	if c.X[10] != 0xefcdab8967452301 {
		t.Errorf("th.rev 结果=%#x，期望 %#x", c.X[10], uint64(0xefcdab8967452301))
	}
	if c.PC != testBase+8 {
		t.Errorf("PC=%#x，期望 %#x", c.PC, uint64(testBase+8))
	}

	// 3) csrc 关闭门控 → 同一指令再次非法（且读回 bit22=0）。
	c = newTestCore(t)
	if !c.Bus.Store(testBase, 4, uint64(csrs)) {
		t.Fatal("装载 csrs 失败")
	}
	c.X[12] = bitMask
	if err := c.Step(); err != nil {
		t.Fatalf("执行 csrs 失败: %v", err)
	}
	if !c.Bus.Store(c.PC, 4, uint64(csrc)) {
		t.Fatal("装载 csrc 失败")
	}
	c.X[12] = bitMask
	if err := c.Step(); err != nil {
		t.Fatalf("执行 csrc 失败: %v", err)
	}
	if got := c.X[10] & bitMask; got == 0 {
		t.Fatalf("csrc 前读回 x10.bit22=%#x，期望置位", got)
	}
	if CustExtEnabled(c) {
		t.Fatal("csrc mxstatus 后 CustExtEnabled=true，期望 false")
	}
	if !c.Bus.Store(c.PC, 4, uint64(raw)) {
		t.Fatal("装载 th.rev 失败")
	}
	epc := c.PC
	if err := c.Step(); err != nil {
		t.Fatalf("门控关闭后执行 th.rev 失败: %v", err)
	}
	xtWantTrap(t, c, isa.CauseIllegalInsn, uint64(raw), epc)
}

// TestXTheadGateBitSingleSource 钉住「门控判据位号」与「mxstatus 位域位号」同源。
//
// 2026-11-13 m3_xt ISS 死循环的根因即两处漂移：门控读 MXStatusCustISAEEBit(22)，
// 而 mxstatus 的写掩码只含 MM(21)，于是 `csrs mxstatus, 1<<22` 被静默丢弃 →
// 门控永远关闭 → 功能段每条厂商指令都报 cause 2 → 用例 trap handler 把 mepc 改回
// 过期的 s3（0x8000_0090），sweep 计数器 s7 越过条目数后永不退出 → 死循环。
// 此后任一常量单独改动都会复现同类问题，故此断言把它们锁在一起，
// 并要求「写 1<<bit 后读回可见」走真实 CSR 掩码路径。
func TestXTheadGateBitSingleSource(t *testing.T) {
	if MXStatusCustISAEEBit != mxstatusCustISAEEShift {
		t.Fatalf("门控位号 MXStatusCustISAEEBit=%d，mxstatus 位域位号=%d，两者必须一致",
			MXStatusCustISAEEBit, mxstatusCustISAEEShift)
	}
	bit := uint(MXStatusCustISAEEBit)

	c := newTestCore(t)
	if v, ok := c.CSRRead(isa.CSRMxstatus); !ok {
		t.Fatal("mxstatus 未登记")
	} else if v&(1<<bit) != 0 {
		t.Fatalf("复位后 mxstatus=%#x，期望 CUSTISAEE(bit%d)=0", v, bit)
	}

	// 走生产写路径：掩码不含该位时写入被吞，门控也就永远打不开。
	if !c.CSRWrite(isa.CSRMxstatus, 1<<bit) {
		t.Fatal("写 mxstatus 失败")
	}
	v, _ := c.CSRRead(isa.CSRMxstatus)
	if v&(1<<bit) == 0 {
		t.Fatalf("写 1<<%d 后 mxstatus=%#x，该位被掩码吞掉（门控将永远关闭）", bit, v)
	}
	if !CustExtEnabled(c) {
		t.Fatalf("mxstatus=%#x 时 CustExtEnabled=false，期望 true", v)
	}

	// csrc 关闭后必须回到关闭态（用例第 9 段依赖这一点）。
	if !c.CSRWrite(isa.CSRMxstatus, v&^(1<<bit)) {
		t.Fatal("写 mxstatus 失败")
	}
	if CustExtEnabled(c) {
		t.Fatal("清除 CUSTISAEE 后 CustExtEnabled=true，期望 false")
	}
}
