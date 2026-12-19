// 本文件测试 F/Zfh 执行器（exec_rv64f.go）：编码→译码→执行全链路、NaN-boxing、
// fflags/fcsr 累积、mstatus.FS 门控与置脏、加载/存储与转换的边界行为。
//
// 编码辅助函数会先用 isa.Decode 校验指令名，避免测试用例本身的编码笔误
// 把「执行器正确」误判为「测试通过」。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 11 章、Zfh 1.0；R3S1 §3.2.6、§19.1.2.1、§19.3.1
package cpu

import (
	"strings"
	"testing"

	"openpif/iss/internal/isa"
)

// opFP 编码 OP-FP 型指令：funct7 已含 fmt 位（single 的 fmt=00、half 的 fmt=10）。
func opFP(funct7, rs2, rs1 uint32, funct3 uint8, rd uint32) uint32 {
	return funct7<<25 | rs2<<20 | rs1<<15 | uint32(funct3)<<12 | rd<<7 | 0x53
}

// fmaInsn 编码 FMA 型指令：opcode 区分 fmadd/fmsub/fnmadd/fnmsub。
func fmaInsn(opcode, fmtField, rs3, rs2, rs1 uint32, round uint8, rd uint32) uint32 {
	return rs3<<27 | fmtField<<25 | rs2<<20 | rs1<<15 | uint32(round)<<12 | rd<<7 | opcode
}

// loadFP/storeFP 编码浮点 load/store（funct3：1=half，2=single）。
func loadFP(imm, rs1, funct3, rd uint32) uint32 {
	return imm<<20 | rs1<<15 | funct3<<12 | rd<<7 | 0x07
}

func storeFP(imm, rs2, rs1, funct3 uint32) uint32 {
	return (imm>>5)<<25 | rs2<<20 | rs1<<15 | funct3<<12 | (imm&0x1f)<<7 | 0x27
}

// word 校验编码确实译码为期望的指令名，然后返回该编码。
func word(t *testing.T, name string, raw uint32) uint32 {
	t.Helper()
	e, _, ok := isa.Decode(raw)
	if !ok {
		t.Fatalf("编码 %#08x 无法译码（期望 %s）", raw, name)
	}
	if e.Name != name {
		t.Fatalf("编码 %#08x 译码为 %s，期望 %s", raw, e.Name, name)
	}
	return raw
}

// enableFS 把 mstatus.FS 置为 Dirty，使浮点指令合法（保留其余字段）。
func enableFS(c *Core) {
	ms, _ := c.CSRRead(isa.CSRMstatus)
	c.CSRWrite(isa.CSRMstatus, ms&^isa.MstatusFS|isa.FSDirty<<13)
}

// fpFlags 读取 fflags。
func fpFlags(c *Core) uint64 {
	v, _ := c.CSRRead(isa.CSRFflags)
	return v
}

// TestExecFPLoadStore 校验 flw/fsw/flh/fsh 的宽度、NaN-boxing 与回写。
func TestExecFPLoadStore(t *testing.T) {
	c := newTestCore(t,
		word(t, "flw", loadFP(0x400, 1, 2, 1)),  // flw  f1, 0x400(x1)
		word(t, "fsw", storeFP(0x404, 1, 1, 2)), // fsw  f1, 0x404(x1)
		word(t, "flh", loadFP(0x408, 1, 1, 2)),  // flh  f2, 0x408(x1)
		word(t, "fsh", storeFP(0x40a, 2, 1, 1)), // fsh  f2, 0x40a(x1)
	)
	c.X[1] = testBase
	enableFS(c)
	c.Bus.Write(testBase+0x400, 4, 0x3FC0_0000) // 1.5f
	c.Bus.Write(testBase+0x408, 2, 0x3C00)      // 1.0h

	stepN(t, c, 4)

	if want := fmtS.box(0x3FC0_0000); c.F[1] != want {
		t.Fatalf("flw 装箱错误: 得到 %#x，期望 %#x", c.F[1], want)
	}
	if got := c.Bus.Read(testBase+0x404, 4); got != 0x3FC0_0000 {
		t.Fatalf("fsw 写回错误: %#x", got)
	}
	if want := fmtH.box(0x3C00); c.F[2] != want {
		t.Fatalf("flh 装箱错误: 得到 %#x，期望 %#x", c.F[2], want)
	}
	if got := c.Bus.Read(testBase+0x40a, 2); got != 0x3C00 {
		t.Fatalf("fsh 写回错误: %#x", got)
	}
}

// TestExecFPInputNaNBoxing 校验**输入侧** NaN-boxing 检查（RISC-V F 规范 §11.3）：
// 浮点源操作数的填充区不是全 1 时，按该格式的规范 qNaN 参与运算——结果为本格式
// 的规范 qNaN，且因为是 quiet NaN 而不置 NV。
//
// D 扩展不可用（A-17：fld/fsd 非法），所以这里直接把 64 位图案铺进浮点寄存器，
// 等价于 `fld` 装入任意 64 位图案后的寄存器内容。
//
// 期望的 FPR 结果按输出侧装箱（single 高 32 位全 1、half 高 48 位全 1）；
// 写 GPR 的指令（feq/fle/fclass/fcvt.*.to-int）不装箱。
func TestExecFPInputNaNBoxing(t *testing.T) {
	// 填充区非全 1 的源图案。
	const (
		rawS uint64 = 0x1234_5678_DEAD_BEEF // single：高位为 0x1234_5678
		rawH uint64 = 0x0000_FFFF_0000_3C00 // half：高 48 位为 0x0000_FFFF_0000
	)
	boxS, boxH := fmtS.box(sOne), fmtH.box(hOne)
	canonS, canonH := fmtS.box(sCanon), fmtH.box(hCanon)

	cases := []struct {
		name   string
		insn   uint32
		f1, f2 uint64 // 预设源浮点寄存器（原始 64 位）
		wantF  uint64 // 期望 f3（未写则 0）
		wantX  uint64 // 期望 x3（未写则 0）
		wantFl uint8
	}{
		{
			name: "fadd.s 非装箱源 → 规范 qNaN",
			insn: word(t, "fadd.s", opFP(0x00, 2, 1, rmRNE, 3)), f1: rawS, f2: boxS,
			wantF: canonS, wantFl: 0,
		},
		{
			name: "fadd.s 复位值 0 是非装箱值 → 规范 qNaN",
			insn: word(t, "fadd.s", opFP(0x00, 2, 1, rmRNE, 3)), f1: 0, f2: 0,
			wantF: canonS, wantFl: 0,
		},
		{
			name: "fadd.s 低位是带载荷的负 NaN，仍取正规范 qNaN",
			insn: word(t, "fadd.s", opFP(0x00, 2, 1, rmRNE, 3)), f1: 0x0000_0000_FFC0_0001, f2: boxS,
			wantF: canonS, wantFl: 0,
		},
		{
			name: "fadd.s 正确装箱的 sNaN 仍置 NV",
			insn: word(t, "fadd.s", opFP(0x00, 2, 1, rmRNE, 3)), f1: fmtS.box(sSNaN), f2: boxS,
			wantF: canonS, wantFl: fpNV,
		},
		{
			name: "fadd.h 非装箱源 → 规范 qNaN",
			insn: word(t, "fadd.h", opFP(0x02, 2, 1, rmRNE, 3)), f1: rawH, f2: boxH,
			wantF: canonH, wantFl: 0,
		},
		{
			name: "fadd.h 正确装箱的 sNaN 仍置 NV",
			insn: word(t, "fadd.h", opFP(0x02, 2, 1, rmRNE, 3)), f1: fmtH.box(hSNaN), f2: boxH,
			wantF: canonH, wantFl: fpNV,
		},
		{
			name: "fmul.s 非装箱源 → 规范 qNaN",
			insn: word(t, "fmul.s", opFP(0x08, 2, 1, rmRNE, 3)), f1: rawS, f2: boxS,
			wantF: canonS, wantFl: 0,
		},
		{
			name: "fsqrt.s 非装箱源 → 规范 qNaN",
			insn: word(t, "fsqrt.s", opFP(0x2c, 0, 1, rmRNE, 3)), f1: rawS,
			wantF: canonS, wantFl: 0,
		},
		{
			name: "fmin.s 非装箱源返回另一操作数",
			insn: word(t, "fmin.s", opFP(0x14, 2, 1, 0, 3)), f1: rawS, f2: boxS,
			wantF: boxS, wantFl: 0,
		},
		{
			name: "feq.s 非装箱源 → 假且不置 NV",
			insn: word(t, "feq.s", opFP(0x50, 2, 1, 2, 3)), f1: rawS, f2: boxS,
			wantX: 0, wantFl: 0,
		},
		{
			name: "fle.s 非装箱源 → 假且置 NV（NaN 参与有序比较）",
			insn: word(t, "fle.s", opFP(0x50, 2, 1, 0, 3)), f1: rawS, f2: boxS,
			wantX: 0, wantFl: fpNV,
		},
		{
			name: "fclass.s 非装箱源 → 分类为 quiet NaN",
			insn: word(t, "fclass.s", opFP(0x70, 0, 1, 1, 3)), f1: rawS,
			wantX: 1 << 9, wantFl: 0,
		},
		{
			name: "fclass.h 非装箱源 → 分类为 quiet NaN",
			insn: word(t, "fclass.h", opFP(0x72, 0, 1, 1, 3)), f1: rawH,
			wantX: 1 << 9, wantFl: 0,
		},
		{
			name: "fcvt.w.s 非装箱源 → 正饱和并置 NV",
			insn: word(t, "fcvt.w.s", opFP(0x60, 0, 1, rmRNE, 3)), f1: rawS,
			wantX: 0x7FFF_FFFF, wantFl: fpNV,
		},
		{
			name: "fcvt.w.h 非装箱源 → 正饱和并置 NV",
			insn: word(t, "fcvt.w.h", opFP(0x62, 0, 1, rmRNE, 3)), f1: rawH,
			wantX: 0x7FFF_FFFF, wantFl: fpNV,
		},
		{
			name: "fcvt.s.h 非装箱源 → single 规范 qNaN",
			insn: word(t, "fcvt.s.h", opFP(0x20, 2, 1, rmRNE, 3)), f1: rawH,
			wantF: canonS, wantFl: 0,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newTestCore(t, tc.insn)
			enableFS(c)
			c.F[1], c.F[2] = tc.f1, tc.f2
			stepN(t, c, 1)
			if c.F[3] != tc.wantF {
				t.Fatalf("f3 得到 %#x，期望 %#x", c.F[3], tc.wantF)
			}
			if c.X[3] != tc.wantX {
				t.Fatalf("x3 得到 %#x，期望 %#x", c.X[3], tc.wantX)
			}
			if got := fpFlags(c); got != uint64(tc.wantFl) {
				t.Fatalf("fflags 得到 %#x，期望 %#x", got, tc.wantFl)
			}
		})
	}
}

// TestExecFMvXIgnoresNaNBoxing 校验 fmv.x.w/fmv.x.h 按规范「位型原样搬运」：
// 不检查 NaN-boxing（未装箱也搬低位），低位按宽度符号扩展到 XLEN。
func TestExecFMvXIgnoresNaNBoxing(t *testing.T) {
	c := newTestCore(t,
		word(t, "fmv.x.w", opFP(0x70, 0, 1, 0, 5)),
		word(t, "fmv.x.h", opFP(0x72, 0, 2, 0, 6)),
	)
	enableFS(c)
	c.F[1] = 0x0000_0000_8000_0001 // 非装箱；低 32 位最高位为 1
	c.F[2] = 0x1234_5678_9ABC_8001 // 非装箱；低 16 位最高位为 1

	stepN(t, c, 2)

	if want := uint64(0xFFFF_FFFF_8000_0001); c.X[5] != want {
		t.Fatalf("fmv.x.w 得到 %#x，期望 %#x（原样搬低位 + 符号扩展）", c.X[5], want)
	}
	if want := uint64(0xFFFF_FFFF_FFFF_8001); c.X[6] != want {
		t.Fatalf("fmv.x.h 得到 %#x，期望 %#x（原样搬低位 + 符号扩展）", c.X[6], want)
	}
	if got := fpFlags(c); got != 0 {
		t.Fatalf("fflags 得到 %#x，期望 0（位搬运不产生异常）", got)
	}
}

// TestExecFPStoreIgnoresNaNBoxing 校验 fsw/fsh 按宽度写回低位原始位型，
// 不检查也不规范化 NaN-boxing；只有重新 load 进 FPR 时才装箱。
//
// 这覆盖「非装箱 FPR（等价 `fld` 装入的任意图案）→ 存储 → 逐位往返」。
func TestExecFPStoreIgnoresNaNBoxing(t *testing.T) {
	c := newTestCore(t,
		word(t, "fsw", storeFP(0x400, 1, 1, 2)), // fsw f1, 0x400(x1)
		word(t, "flw", loadFP(0x400, 1, 2, 9)),  // flw f9, 0x400(x1)
		word(t, "fsh", storeFP(0x408, 2, 1, 1)), // fsh f2, 0x408(x1)
		word(t, "flh", loadFP(0x408, 1, 1, 11)), // flh f11, 0x408(x1)
	)
	c.X[1] = testBase
	enableFS(c)
	c.F[1] = 0x0000_0000_3FC0_0000 // 非装箱 single（1.5f）
	c.F[2] = 0x1234_5678_DEAD_3C00 // 非装箱 half（1.0h）

	stepN(t, c, 4)

	if got := c.Bus.Read(testBase+0x400, 4); got != 0x3FC0_0000 {
		t.Fatalf("fsw 得到 %#x，期望 3FC00000（原样低 32 位）", got)
	}
	if got := c.Bus.Read(testBase+0x408, 2); got != 0x3C00 {
		t.Fatalf("fsh 得到 %#x，期望 3C00（原样低 16 位）", got)
	}
	if want := fmtS.box(0x3FC0_0000); c.F[9] != want {
		t.Fatalf("flw 得到 %#x，期望 %#x（装入时才装箱）", c.F[9], want)
	}
	if want := fmtH.box(0x3C00); c.F[11] != want {
		t.Fatalf("flh 得到 %#x，期望 %#x（装入时才装箱）", c.F[11], want)
	}
	if got := fpFlags(c); got != 0 {
		t.Fatalf("fflags 得到 %#x，期望 0（访存不产生异常标志）", got)
	}
}

// TestExecFF0Writable 校验 f0 是普通浮点寄存器（不像 x0 硬连接为零）。
func TestExecFF0Writable(t *testing.T) {
	c := newTestCore(t, word(t, "fadd.s", opFP(0x00, 2, 1, rmRNE, 0)))
	enableFS(c)
	c.F[1] = fmtS.box(0x3F80_0000)
	c.F[2] = fmtS.box(0x4000_0000)
	stepN(t, c, 1)
	if want := fmtS.box(0x4040_0000); c.F[0] != want {
		t.Fatalf("f0 得到 %#x，期望 3.0（f0 不是硬连接零）", c.F[0])
	}
}

// TestExecFPLoadMisaligned 校验 flw 的非对齐行为：
// mxstatus.MM=1（复位值）时按字节拆分完成访问，MM=0 时投递 cause=4。
func TestExecFPLoadMisaligned(t *testing.T) {
	raw := word(t, "flw", loadFP(0x402, 1, 2, 1))

	t.Run("MM=1 拆分访问", func(t *testing.T) {
		c := newTestCore(t, raw)
		c.X[1] = testBase
		enableFS(c)
		c.Bus.Write(testBase+0x400, 8, 0x1122_3344_5566_7788)
		stepN(t, c, 1)
		if want := fmtS.box(0x3344_5566); c.F[1] != want {
			t.Fatalf("拆分读得到 %#x，期望 %#x", c.F[1], want)
		}
	})

	t.Run("MM=0 非对齐异常", func(t *testing.T) {
		c := newTestCore(t, raw)
		c.X[1] = testBase
		enableFS(c)
		c.CSRWrite(isa.CSRMxstatus, 0)
		if err := c.Step(); err != nil {
			t.Fatalf("Step 返回致命错误: %v", err)
		}
		if got, _ := c.CSRRead(isa.CSRMcause); got != isa.CauseLoadAddrMisalign {
			t.Fatalf("mcause 得到 %d，期望 %d", got, isa.CauseLoadAddrMisalign)
		}
		if got, _ := c.CSRRead(isa.CSRMtval); got != testBase+0x402 {
			t.Fatalf("mtval 得到 %#x，期望 %#x", got, testBase+0x402)
		}
		if c.F[1] != 0 {
			t.Fatalf("异常指令不应写回浮点寄存器: %#x", c.F[1])
		}
	})
}

// TestExecFArith 校验 fadd/fsub/fmul/fdiv/fsqrt 的端到端行为与 fflags 累积。
func TestExecFArith(t *testing.T) {
	c := newTestCore(t,
		word(t, "fadd.s", opFP(0x00, 2, 1, rmRNE, 3)),
		word(t, "fsub.s", opFP(0x04, 1, 2, rmRNE, 4)),
		word(t, "fmul.s", opFP(0x08, 2, 1, rmRNE, 5)),
		word(t, "fdiv.s", opFP(0x0c, 1, 2, rmRNE, 6)),
		word(t, "fsqrt.s", opFP(0x2c, 0, 2, rmRNE, 7)),
	)
	enableFS(c)
	c.F[1] = fmtS.box(0x3F80_0000) // 1.0
	c.F[2] = fmtS.box(0x4000_0000) // 2.0

	stepN(t, c, 5)

	want := map[uint8]uint64{
		3: fmtS.box(0x4040_0000), // 3.0
		4: fmtS.box(0x3F80_0000), // 1.0
		5: fmtS.box(0x4000_0000), // 2.0
		6: fmtS.box(0x4000_0000), // 2.0
		7: fmtS.box(0x3FB5_04F3), // √2
	}
	for r, w := range want {
		if c.F[r] != w {
			t.Fatalf("f%d 得到 %#x，期望 %#x", r, c.F[r], w)
		}
	}
	// 只有 fsqrt(2) 不精确。
	if got := fpFlags(c); got != uint64(fpNX) {
		t.Fatalf("fflags 得到 %#x，期望 %#x", got, fpNX)
	}
}

// TestExecFFlagsAccum 校验标志累积、fcsr 别名视图与 DYN 舍入模式。
func TestExecFFlagsAccum(t *testing.T) {
	c := newTestCore(t,
		word(t, "fdiv.s", opFP(0x0c, 2, 1, rmRNE, 3)), // 1.0/0.0 → Inf, DZ
		word(t, "fadd.s", opFP(0x00, 5, 1, rmRNE, 4)), // 1.0+2^-24 → 1.0, NX
		word(t, "fadd.s", opFP(0x00, 7, 1, 7, 6)),     // DYN：取 frm
	)
	enableFS(c)
	c.F[1] = fmtS.box(0x3F80_0000) // 1.0
	c.F[2] = fmtS.box(0x0000_0000) // 0.0
	c.F[5] = fmtS.box(0x3380_0000) // 2^-24
	c.F[7] = fmtS.box(0x3380_0000) // 2^-24

	stepN(t, c, 2)
	if got := fpFlags(c); got != uint64(fpDZ|fpNX) {
		t.Fatalf("fflags 得到 %#x，期望 %#x", got, fpDZ|fpNX)
	}
	if c.F[3] != fmtS.box(0x7F80_0000) {
		t.Fatalf("1.0/0.0 得到 %#x，期望 +Inf", c.F[3])
	}
	// fcsr 是 frm/fflags 的别名视图：初值 frm=0。
	if got, _ := c.CSRRead(isa.CSRFcsr); got != uint64(fpDZ|fpNX) {
		t.Fatalf("fcsr 得到 %#x，期望 %#x", got, fpDZ|fpNX)
	}
	// 置 frm=RUP 后，DYN 指令应向上舍入到 1+2^-23。
	c.CSRWrite(isa.CSRFrm, uint64(rmRUP))
	if got, _ := c.CSRRead(isa.CSRFcsr); got != uint64(rmRUP)<<5|uint64(fpDZ|fpNX) {
		t.Fatalf("置 frm 后 fcsr 得到 %#x", got)
	}
	if err := c.Step(); err != nil {
		t.Fatalf("Step 失败: %v", err)
	}
	if want := fmtS.box(0x3F80_0001); c.F[6] != want {
		t.Fatalf("DYN(RUP) 结果得到 %#x，期望 %#x", c.F[6], want)
	}
}

// TestExecFRoundModeIllegal 校验保留的 rm 与非法 frm 都投递非法指令异常。
func TestExecFRoundModeIllegal(t *testing.T) {
	t.Run("rm=5", func(t *testing.T) {
		c := newTestCore(t, word(t, "fadd.s", opFP(0x00, 2, 1, 5, 3)))
		enableFS(c)
		c.F[1] = fmtS.box(0x3F80_0000)
		c.F[2] = fmtS.box(0x3F80_0000)
		if err := c.Step(); err != nil {
			t.Fatalf("Step 失败: %v", err)
		}
		if got, _ := c.CSRRead(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Fatalf("mcause 得到 %d，期望 %d", got, isa.CauseIllegalInsn)
		}
	})
	t.Run("frm=5", func(t *testing.T) {
		c := newTestCore(t, word(t, "fadd.s", opFP(0x00, 2, 1, 7, 3)))
		enableFS(c)
		c.CSRWrite(isa.CSRFrm, 5)
		c.F[1] = fmtS.box(0x3F80_0000)
		c.F[2] = fmtS.box(0x3F80_0000)
		if err := c.Step(); err != nil {
			t.Fatalf("Step 失败: %v", err)
		}
		if got, _ := c.CSRRead(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Fatalf("mcause 得到 %d，期望 %d", got, isa.CauseIllegalInsn)
		}
	})
}

// TestExecFSgnjMinMaxCmp 校验符号注入、min/max 与比较指令。
func TestExecFSgnjMinMaxCmp(t *testing.T) {
	c := newTestCore(t,
		word(t, "fsgnj.s", opFP(0x10, 2, 1, 0, 3)),
		word(t, "fsgnjn.s", opFP(0x10, 2, 1, 1, 4)),
		word(t, "fsgnjx.s", opFP(0x10, 2, 1, 2, 5)),
		word(t, "fmin.s", opFP(0x14, 2, 1, 0, 6)),
		word(t, "fmax.s", opFP(0x14, 2, 1, 1, 7)),
		word(t, "feq.s", opFP(0x50, 1, 1, 2, 5)),
		word(t, "flt.s", opFP(0x50, 2, 1, 1, 6)),
		word(t, "fle.s", opFP(0x50, 1, 2, 0, 7)),
	)
	enableFS(c)
	c.F[1] = fmtS.box(0x3F80_0000) // 1.0
	c.F[2] = fmtS.box(0xC000_0000) // -2.0

	stepN(t, c, 8)

	if want := fmtS.box(0xBF80_0000); c.F[3] != want {
		t.Fatalf("fsgnj 得到 %#x，期望 -1.0", c.F[3])
	}
	if want := fmtS.box(0x3F80_0000); c.F[4] != want {
		t.Fatalf("fsgnjn 得到 %#x，期望 +1.0", c.F[4])
	}
	if want := fmtS.box(0xBF80_0000); c.F[5] != want {
		t.Fatalf("fsgnjx 得到 %#x，期望 -1.0", c.F[5])
	}
	if want := fmtS.box(0xC000_0000); c.F[6] != want {
		t.Fatalf("fmin 得到 %#x，期望 -2.0", c.F[6])
	}
	if want := fmtS.box(0x3F80_0000); c.F[7] != want {
		t.Fatalf("fmax 得到 %#x，期望 1.0", c.F[7])
	}
	for reg, want := range map[int]uint64{5: 1, 6: 0, 7: 1} {
		if c.X[reg] != want {
			t.Fatalf("x%d 得到 %d，期望 %d", reg, c.X[reg], want)
		}
	}
	if got := fpFlags(c); got != 0 {
		t.Fatalf("比较/注入不应置标志，得到 %#x", got)
	}
}

// TestExecFCvt 校验整数↔浮点、h↔s 转换与饱和/标志。
func TestExecFCvt(t *testing.T) {
	c := newTestCore(t,
		0x0030_0293, // addi x5, x0, 3
		word(t, "fcvt.s.w", opFP(0x68, 0, 5, 0, 1)),
		word(t, "fcvt.w.s", opFP(0x60, 0, 1, 0, 6)),
		0xFFF0_0393, // addi x7, x0, -1
		word(t, "fcvt.s.w", opFP(0x68, 0, 7, 0, 2)),
		word(t, "fcvt.w.s", opFP(0x60, 0, 2, 0, 8)),
		word(t, "fcvt.h.s", opFP(0x22, 0, 1, 0, 3)),
		word(t, "fcvt.s.h", opFP(0x20, 2, 3, 0, 4)),
		word(t, "fcvt.w.h", opFP(0x62, 0, 3, 0, 9)),
		word(t, "fcvt.h.s", opFP(0x22, 0, 6, 0, 5)),
		word(t, "fcvt.wu.s", opFP(0x60, 1, 2, 0, 10)),
	)
	enableFS(c)
	c.F[6] = fmtS.box(0x4974_2400) // 1e6，转 half 上溢

	stepN(t, c, 11)

	if want := fmtS.box(0x4040_0000); c.F[1] != want {
		t.Fatalf("fcvt.s.w(3) 得到 %#x", c.F[1])
	}
	if c.X[6] != 3 {
		t.Fatalf("fcvt.w.s(3.0) 得到 %d", c.X[6])
	}
	if want := fmtS.box(0xBF80_0000); c.F[2] != want {
		t.Fatalf("fcvt.s.w(-1) 得到 %#x", c.F[2])
	}
	if c.X[8] != ^uint64(0) {
		t.Fatalf("fcvt.w.s(-1.0) 得到 %#x，期望 -1", c.X[8])
	}
	if want := fmtH.box(0x4200); c.F[3] != want {
		t.Fatalf("fcvt.h.s(3.0) 得到 %#x", c.F[3])
	}
	if want := fmtS.box(0x4040_0000); c.F[4] != want {
		t.Fatalf("fcvt.s.h(3.0h) 得到 %#x", c.F[4])
	}
	if c.X[9] != 3 {
		t.Fatalf("fcvt.w.h 得到 %d", c.X[9])
	}
	if want := fmtH.box(hInf); c.F[5] != want {
		t.Fatalf("fcvt.h.s(1e6) 得到 %#x，期望 +Inf", c.F[5])
	}
	if c.X[10] != 0 {
		t.Fatalf("fcvt.wu.s(-1.0) 得到 %#x，期望 0", c.X[10])
	}
	// 上溢（OF|NX）+ 负值转无符号（NV）。
	if got := fpFlags(c); got != uint64(fpOF|fpNX|fpNV) {
		t.Fatalf("fflags 得到 %#x，期望 %#x", got, fpOF|fpNX|fpNV)
	}
}

// TestExecFCvtToIntBoundary 对齐 riscv-tests rv64uf/fcvt_w.S 的每条子用例：
// fcvt.{w,wu,l,lu}.s 在 NaN/±Inf/超范围/负值转无符号与各舍入模式下的结果和
// fflags。重点锁住两件事：
//   - fcvt.w* 的 32 位结果按符号扩展写回 XLEN（fcvt.wu.s(3e9) = 0xFFFF_FFFF_B2D0_5E00）；
//   - 无效转换只置 NV（不叠 NX），负值舍入到 0 只置 NX。
func TestExecFCvtToIntBoundary(t *testing.T) {
	cases := []struct {
		name   string
		insn   string
		funct7 uint32
		rs2    uint32
		rm     uint8
		src    uint64
		want   uint64
		flags  uint8
	}{
		// ── fcvt.w.s（fcvt_w.S test 2..9, 42..54）──
		{"w -1.1 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, fb32(-1.1), ^uint64(0), fpNX},
		{"w -1.0 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, sNegOne, ^uint64(0), 0},
		{"w -0.9 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, fb32(-0.9), 0, fpNX},
		{"w 0.9 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, fb32(0.9), 0, fpNX},
		{"w 1.0 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, sOne, 1, 0},
		{"w 1.1 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, fb32(1.1), 1, fpNX},
		{"w -3e9 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, fb32(-3e9), 0xFFFF_FFFF_8000_0000, fpNV},
		{"w 3e9 rtz", "fcvt.w.s", 0x60, 0, rmRTZ, fb32(3e9), 0x7FFF_FFFF, fpNV},
		{"w -NaN", "fcvt.w.s", 0x60, 0, 0, sNegQNaN, 0x7FFF_FFFF, fpNV},
		{"w +NaN", "fcvt.w.s", 0x60, 0, 0, sQNaN, 0x7FFF_FFFF, fpNV},
		{"w -Inf", "fcvt.w.s", 0x60, 0, 0, sNegInf, 0xFFFF_FFFF_8000_0000, fpNV},
		{"w +Inf", "fcvt.w.s", 0x60, 0, 0, sInf, 0x7FFF_FFFF, fpNV},
		{"w 3.7 rup", "fcvt.w.s", 0x60, 0, rmRUP, fb32(3.7), 4, fpNX},
		{"w -3.7 rdn", "fcvt.w.s", 0x60, 0, rmRDN, fb32(-3.7), ^uint64(3), fpNX},

		// ── fcvt.wu.s（test 12..19, 62..65）──
		{"wu -3.0 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, fb32(-3.0), 0, fpNV},
		{"wu -1.0 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, sNegOne, 0, fpNV},
		{"wu -0.9 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, fb32(-0.9), 0, fpNX},
		{"wu 0.9 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, fb32(0.9), 0, fpNX},
		{"wu 1.0 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, sOne, 1, 0},
		{"wu 1.1 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, fb32(1.1), 1, fpNX},
		{"wu -3e9 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, fb32(-3e9), 0, fpNV},
		{"wu 3e9 rtz", "fcvt.wu.s", 0x60, 1, rmRTZ, fb32(3e9), 0xFFFF_FFFF_B2D0_5E00, 0},
		{"wu 2^31", "fcvt.wu.s", 0x60, 1, 0, fb32(2147483648), 0xFFFF_FFFF_8000_0000, 0},
		{"wu -NaN", "fcvt.wu.s", 0x60, 1, 0, sNegQNaN, ^uint64(0), fpNV},
		{"wu +NaN", "fcvt.wu.s", 0x60, 1, 0, sQNaN, ^uint64(0), fpNV},
		{"wu -Inf", "fcvt.wu.s", 0x60, 1, 0, sNegInf, 0, fpNV},
		{"wu +Inf", "fcvt.wu.s", 0x60, 1, 0, sInf, ^uint64(0), fpNV},
		{"wu -0.5 rdn", "fcvt.wu.s", 0x60, 1, rmRDN, fb32(-0.5), 0, fpNV},

		// ── fcvt.l.s（test 22..27, 43..55）──
		{"l -1.1 rtz", "fcvt.l.s", 0x60, 2, rmRTZ, fb32(-1.1), ^uint64(0), fpNX},
		{"l 1.1 rtz", "fcvt.l.s", 0x60, 2, rmRTZ, fb32(1.1), 1, fpNX},
		{"l -NaN", "fcvt.l.s", 0x60, 2, 0, sNegQNaN, 0x7FFF_FFFF_FFFF_FFFF, fpNV},
		{"l -Inf", "fcvt.l.s", 0x60, 2, 0, sNegInf, 0x8000_0000_0000_0000, fpNV},

		// ── fcvt.lu.s（test 32..38, 66..69）──
		{"lu -3.0 rtz", "fcvt.lu.s", 0x60, 3, rmRTZ, fb32(-3.0), 0, fpNV},
		{"lu -0.9 rtz", "fcvt.lu.s", 0x60, 3, rmRTZ, fb32(-0.9), 0, fpNX},
		{"lu 1.1 rtz", "fcvt.lu.s", 0x60, 3, rmRTZ, fb32(1.1), 1, fpNX},
		{"lu -NaN", "fcvt.lu.s", 0x60, 3, 0, sNegQNaN, ^uint64(0), fpNV},
		{"lu -Inf", "fcvt.lu.s", 0x60, 3, 0, sNegInf, 0, fpNV},

		// ── half 源：共用同一转换内核 ──
		{"h.w -NaN", "fcvt.w.h", 0x62, 0, 0, hQNaN, 0x7FFF_FFFF, fpNV},
		{"h.wu -NaN", "fcvt.wu.h", 0x62, 1, 0, hQNaN, ^uint64(0), fpNV},
		{"h.w maxfin", "fcvt.w.h", 0x62, 0, rmRTZ, hMaxFin, 65504, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			raw := word(t, tc.insn, opFP(tc.funct7, tc.rs2, 1, tc.rm, 10))
			c := newTestCore(t, raw)
			enableFS(c)
			// 源位型按指令的源格式 NaN-box（".h" 用 fmtH，其余 fmtS）。
			if strings.HasSuffix(tc.insn, ".h") {
				c.F[1] = fmtH.box(tc.src)
			} else {
				c.F[1] = fmtS.box(tc.src)
			}
			stepN(t, c, 1)
			if c.X[10] != tc.want {
				t.Fatalf("结果得到 %#x，期望 %#x", c.X[10], tc.want)
			}
			if got := fpFlags(c); got != uint64(tc.flags) {
				t.Fatalf("fflags 得到 %#x，期望 %#x", got, tc.flags)
			}
		})
	}
}

// TestExecFMvClass 校验 fmv.* 与 fclass 的位搬运/分类。
func TestExecFMvClass(t *testing.T) {
	c := newTestCore(t,
		word(t, "fmv.w.x", opFP(0x78, 0, 5, 0, 1)),
		word(t, "fmv.x.w", opFP(0x70, 0, 1, 0, 6)),
		word(t, "fmv.x.h", opFP(0x72, 0, 2, 0, 7)),
		word(t, "fmv.h.x", opFP(0x7a, 0, 8, 0, 3)),
		word(t, "fclass.s", opFP(0x70, 0, 4, 1, 9)),
		word(t, "fclass.h", opFP(0x72, 0, 2, 1, 10)),
	)
	enableFS(c)
	c.X[5] = 0x3F80_0000
	c.X[8] = 0x1234
	c.F[2] = fmtH.box(hNegZero)    // -0.0h
	c.F[4] = fmtS.box(0xBFC0_0000) // -1.5

	stepN(t, c, 6)

	if want := fmtS.box(0x3F80_0000); c.F[1] != want {
		t.Fatalf("fmv.w.x 得到 %#x", c.F[1])
	}
	if c.X[6] != 0x3F80_0000 {
		t.Fatalf("fmv.x.w 得到 %#x", c.X[6])
	}
	if want := ^uint64(0x7FFF); c.X[7] != want {
		t.Fatalf("fmv.x.h 得到 %#x，期望符号扩展的 0x8000", c.X[7])
	}
	if want := fmtH.box(0x1234); c.F[3] != want {
		t.Fatalf("fmv.h.x 得到 %#x", c.F[3])
	}
	if c.X[9] != 1<<1 {
		t.Fatalf("fclass(-1.5) 得到 %#x，期望负规格化位", c.X[9])
	}
	if c.X[10] != 1<<3 {
		t.Fatalf("fclass(-0.0h) 得到 %#x，期望 -0 位", c.X[10])
	}
}

// TestExecFMA 校验四种融合乘加指令的符号与融合语义。
func TestExecFMA(t *testing.T) {
	c := newTestCore(t,
		word(t, "fmadd.s", fmaInsn(0x43, 0, 4, 2, 1, rmRNE, 3)),
		word(t, "fmsub.s", fmaInsn(0x47, 0, 4, 2, 1, rmRNE, 5)),
		word(t, "fnmsub.s", fmaInsn(0x4b, 0, 4, 2, 1, rmRNE, 6)),
		word(t, "fnmadd.s", fmaInsn(0x4f, 0, 4, 2, 1, rmRNE, 7)),
	)
	enableFS(c)
	c.F[1] = fmtS.box(0x3F80_0001) // 1+2^-23
	c.F[2] = fmtS.box(0x3F7F_FFFE) // 1-2^-23
	c.F[4] = fmtS.box(0xBF80_0000) // -1

	stepN(t, c, 4)

	if want := fmtS.box(0xA880_0000); c.F[3] != want { // -2^-46
		t.Fatalf("fmadd 得到 %#x，期望 -2^-46", c.F[3])
	}
	if want := fmtS.box(0x4000_0000); c.F[5] != want { // 2 - 2^-46 → 2.0（不精确）
		t.Fatalf("fmsub 得到 %#x，期望 2.0", c.F[5])
	}
	if want := fmtS.box(0xC000_0000); c.F[6] != want { // -2 + 2^-46 → -2.0
		t.Fatalf("fnmsub 得到 %#x，期望 -2.0", c.F[6])
	}
	if want := fmtS.box(0x2880_0000); c.F[7] != want { // 2^-46
		t.Fatalf("fnmadd 得到 %#x，期望 2^-46", c.F[7])
	}
	if got := fpFlags(c); got != uint64(fpNX) {
		t.Fatalf("fflags 得到 %#x，期望 NX", got)
	}
}

// TestExecFHalf 校验半精度指令（Zfh）的端到端行为。
func TestExecFHalf(t *testing.T) {
	c := newTestCore(t,
		word(t, "fadd.h", opFP(0x02, 2, 1, rmRNE, 3)),
		word(t, "fmul.h", opFP(0x0A, 1, 1, rmRNE, 4)),
		word(t, "fsqrt.h", opFP(0x2e, 0, 6, rmRNE, 5)),
		word(t, "fdiv.h", opFP(0x0e, 8, 1, rmRNE, 7)),
	)
	enableFS(c)
	c.F[1] = fmtH.box(hOne)   // 1.0h
	c.F[2] = fmtH.box(hOne)   // 1.0h
	c.F[6] = fmtH.box(0x4400) // 4.0h
	c.F[8] = fmtH.box(hZero)  // 0.0h

	stepN(t, c, 4)

	if want := fmtH.box(0x4000); c.F[3] != want {
		t.Fatalf("fadd.h 得到 %#x，期望 2.0h", c.F[3])
	}
	if want := fmtH.box(hOne); c.F[4] != want {
		t.Fatalf("fmul.h 得到 %#x，期望 1.0h", c.F[4])
	}
	if want := fmtH.box(0x4000); c.F[5] != want {
		t.Fatalf("fsqrt.h 得到 %#x，期望 2.0h", c.F[5])
	}
	if want := fmtH.box(hInf); c.F[7] != want {
		t.Fatalf("fdiv.h 得到 %#x，期望 +Inf", c.F[7])
	}
	if got := fpFlags(c); got != uint64(fpDZ) {
		t.Fatalf("fflags 得到 %#x，期望 DZ", got)
	}
}

// TestExecFPBF16Mode 校验 FXCR.BP16（bit31）=1 时 16 bit 操作数按 **bfloat16**
// 解释（exp 8 / frac 7 / bias 127）：规范 qNaN 是 0x7FC0、0x7FA0 是 sNaN（置 NV）、
// 0x7FF8 是 qNaN（不置 NV）、fcvt.h.s 取 fp32 高 16 位。
//
// 判别向量取自 official ISA_FP 的 BP16 段（`ct_fpu_smoke.s`，见 assumptions.md#A-145）：
// 同样的 0x7FA0/0x7FF8 在 half 下都是 qNaN（不置 NV），只有 bf16 的 quiet 位
// （frac[6]）能区分它们——这组用例锁死「模式位真的改变了解释方式」。
func TestExecFPBF16Mode(t *testing.T) {
	const (
		bfOne   uint64 = 0x3F80 // 1.0
		bfSnan  uint64 = 0x7FA0 // sNaN（quiet 位 = frac[6] = 0）
		bfQnan  uint64 = 0x7FF8 // qNaN
		bfSmall uint64 = 0x0030 // 小正规数
		bfNeg0  uint64 = 0x8000 // -0.0
	)
	boxBF := func(v uint64) uint64 { return fmtBF.box(v) }

	cases := []struct {
		name   string
		insn   uint32
		f1, f2 uint64
		wantF  uint64
		wantFl uint8
	}{
		{
			name:  "fadd.h(bf16) 1.0+1.0 = 2.0",
			insn:  word(t, "fadd.h", opFP(0x02, 2, 1, rmRNE, 3)),
			f1:    boxBF(bfOne),
			f2:    boxBF(bfOne),
			wantF: boxBF(0x4000),
		},
		{
			name:   "fadd.h(bf16) sNaN+小正规数 → 规范 qNaN 0x7FC0 + NV",
			insn:   word(t, "fadd.h", opFP(0x02, 2, 1, rmRNE, 3)),
			f1:     boxBF(bfSnan),
			f2:     boxBF(bfSmall),
			wantF:  boxBF(0x7FC0),
			wantFl: fpNV,
		},
		{
			name:  "fadd.h(bf16) qNaN+小正规数 → 0x7FC0，不置 NV",
			insn:  word(t, "fadd.h", opFP(0x02, 2, 1, rmRNE, 3)),
			f1:    boxBF(bfQnan),
			f2:    boxBF(bfSmall),
			wantF: boxBF(0x7FC0),
		},
		{
			name:  "fcvt.h.s(0x7E000000) = 0x7E00（bf16 取高 16 位，无溢出）",
			insn:  word(t, "fcvt.h.s", opFP(0x22, 0, 1, 0, 3)),
			f1:    fmtS.box(0x7E00_0000),
			wantF: boxBF(0x7E00),
		},
		{
			name:   "fcvt.s.h(0x7FA0) = fp32 规范 qNaN + NV（bf16 的 sNaN）",
			insn:   word(t, "fcvt.s.h", opFP(0x20, 2, 1, 0, 3)),
			f1:     boxBF(bfSnan),
			wantF:  fmtS.box(0x7FC0_0000),
			wantFl: fpNV,
		},
		{
			name:   "fmax.h(bf16 sNaN, -0.0) = -0.0 + NV",
			insn:   word(t, "fmax.h", opFP(0x16, 2, 1, 1, 3)),
			f1:     boxBF(bfSnan),
			f2:     boxBF(bfNeg0),
			wantF:  boxBF(bfNeg0),
			wantFl: fpNV,
		},
		{
			name:  "fdiv.h(bf16 +inf, +0) = +inf，不置 DZ（IEEE §7.3）",
			insn:  word(t, "fdiv.h", opFP(0x0e, 2, 1, rmRNE, 3)),
			f1:    boxBF(0x7F80), // +inf
			f2:    boxBF(0x0000), // +0.0
			wantF: boxBF(0x7F80),
		},
		{
			name:  "fmax.h(bf16 qNaN, -0.0) = -0.0，不置 NV",
			insn:  word(t, "fmax.h", opFP(0x16, 2, 1, 1, 3)),
			f1:    boxBF(bfQnan),
			f2:    boxBF(bfNeg0),
			wantF: boxBF(bfNeg0),
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newTestCore(t, tc.insn)
			enableFS(c)
			if !c.CSRWrite(isa.CSRFxcr, 1<<31) { // FXCR.BP16 = 1
				t.Fatalf("写 FXCR 失败（未登记？）")
			}
			c.F[1], c.F[2] = tc.f1, tc.f2
			stepN(t, c, 1)
			if c.F[3] != tc.wantF {
				t.Fatalf("结果得到 %#x，期望 %#x", c.F[3], tc.wantF)
			}
			if got := fpFlags(c); got != uint64(tc.wantFl) {
				t.Fatalf("fflags 得到 %#x，期望 %#x", got, tc.wantFl)
			}
		})
	}

	// 反证：BP16 复位为 0 时同一指令走 half 口径（1.0h+1.0h = 2.0h，位型 0x4000）；
	// 若模式位失效，上面的 bf16 期望值不可能同时成立。
	c := newTestCore(t, word(t, "fadd.h", opFP(0x02, 2, 1, rmRNE, 3)))
	enableFS(c)
	c.F[1], c.F[2] = fmtH.box(0x3C00), fmtH.box(0x3C00)
	stepN(t, c, 1)
	if c.F[3] != fmtH.box(0x4000) {
		t.Fatalf("半精度口径（BP16=0）下 1.0h+1.0h 得到 %#x，期望 2.0h", c.F[3])
	}
}

// TestExecFSGating 校验 mstatus.FS=Off 时浮点指令非法，执行成功后 FS 置 Dirty。
func TestExecFSGating(t *testing.T) {
	fadd := word(t, "fadd.s", opFP(0x00, 2, 1, rmRNE, 3))
	flw := word(t, "flw", loadFP(0x400, 1, 2, 1))

	t.Run("FS=Off", func(t *testing.T) {
		cases := []struct {
			name string
			raw  uint32
		}{
			{"fadd.s", fadd},
			{"flw", flw},
		}
		for _, tc := range cases {
			c := newTestCore(t, tc.raw)
			c.F[1] = fmtS.box(0x3F80_0000)
			c.F[2] = fmtS.box(0x3F80_0000)
			if err := c.Step(); err != nil {
				t.Fatalf("%s: Step 失败: %v", tc.name, err)
			}
			if got, _ := c.CSRRead(isa.CSRMcause); got != isa.CauseIllegalInsn {
				t.Fatalf("%s: mcause 得到 %d，期望非法指令", tc.name, got)
			}
			if got, _ := c.CSRRead(isa.CSRMtval); got != uint64(tc.raw) {
				t.Fatalf("%s: mtval 得到 %#x，期望 %#x", tc.name, got, tc.raw)
			}
			if c.F[3] != 0 {
				t.Fatalf("%s: 非法指令不应写回浮点寄存器: %#x", tc.name, c.F[3])
			}
		}
	})

	t.Run("FS=Dirty", func(t *testing.T) {
		c := newTestCore(t, fadd)
		c.CSRWrite(isa.CSRMstatus, 1<<13) // FS=Initial（非零即可执行）
		c.F[1] = fmtS.box(0x3F80_0000)
		c.F[2] = fmtS.box(0x3F80_0000)
		stepN(t, c, 1)
		if want := fmtS.box(0x4000_0000); c.F[3] != want {
			t.Fatalf("执行结果得到 %#x", c.F[3])
		}
		ms, _ := c.CSRRead(isa.CSRMstatus)
		if ms&isa.MstatusFS != isa.FSDirty<<13 {
			t.Fatalf("mstatus.FS 未置 Dirty: %#x", ms)
		}
		if ms&isa.MstatusSD == 0 {
			t.Fatalf("FS=Dirty 时 mstatus.SD 应为 1: %#x", ms)
		}
	})
}

// TestFPInstructionCoverage 确认译码表中全部 F/D/Zfh 条目都有执行器
// （A-17′，2026-11-13：D 已实现，条目由 tables_d.go 手写合入）。
func TestFPInstructionCoverage(t *testing.T) {
	for _, e := range isa.Entries {
		switch e.Ext {
		case isa.ExtNameF, isa.ExtNameD, isa.ExtNameZfh:
		default:
			continue
		}
		if handlerFor(e.Name) == nil {
			t.Errorf("%s（%s）缺少执行器", e.Name, e.Ext)
		}
	}
	// D 必须已进入译码表且有执行器
	for _, d := range []string{"fld", "fsd", "fcvt.s.d", "fmv.x.d", "fadd.d"} {
		if isa.FindByName(d) == nil {
			t.Errorf("译码表缺少 D 指令 %s", d)
		}
		if handlerFor(d) == nil {
			t.Errorf("D 指令 %s 缺少执行器", d)
		}
	}
}
