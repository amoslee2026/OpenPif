// 本文件测试 RV64D 执行器（exec_rv64d.go）：编码→译码→执行全链路、D 值不做
// NaN-boxing、S/H 值参与 D 运算时的位型解释、fflags 累积与 mstatus.FS 置脏。
//
// 期望值一律来自 IEEE-754 binary64 的独立计算（Python struct / 手工推导），
// 不从 DUT 反推；编码辅助函数先用 isa.Decode 校验指令名，避免测试本身的编码笔误。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 11 章（D）；spec/design/assumptions.md A-17′
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// dFP 编码 fmt=01 的 OP-FP 指令（D）。
func dFP(funct5, rs2, rs1 uint32, funct3 uint8, rd uint32) uint32 {
	return opFP(funct5<<2|1, rs2, rs1, funct3, rd)
}

// TestDFPLoadStore 校验 fld/fsd 的 64 bit 宽度（D 不装箱，符号位与全部尾数位保留）。
func TestDFPLoadStore(t *testing.T) {
	c := newTestCore(t,
		word(t, "fld", loadFP(0x400, 1, 3, 1)),  // fld f1, 0x400(x1)
		word(t, "fsd", storeFP(0x408, 1, 1, 3)), // fsd f1, 0x408(x1)
	)
	c.X[1] = testBase
	enableFS(c)
	const neg = 0xC00E_0000_0000_0000 // -3.75
	c.Bus.Write(testBase+0x400, 8, neg)

	stepN(t, c, 2)

	if c.F[1] != neg {
		t.Fatalf("fld 未原样装载: %#x", c.F[1])
	}
	if got := c.Bus.Read(testBase+0x408, 8); got != neg {
		t.Fatalf("fsd 写回错误: %#x", got)
	}
}

// TestDArith 校验 D 的加减乘除开方（含 1/3 与 √2 的精确舍入位型）。
func TestDArith(t *testing.T) {
	c := newTestCore(t,
		word(t, "fadd.d", dFP(0b00000, 2, 1, 0, 3)),
		word(t, "fsub.d", dFP(0b00001, 2, 1, 0, 4)),
		word(t, "fmul.d", dFP(0b00010, 2, 1, 0, 5)),
		word(t, "fdiv.d", dFP(0b00011, 2, 1, 0, 6)),
		word(t, "fsqrt.d", dFP(0b01011, 0, 1, 0, 7)),
	)
	const a = 0x3FF8000000000000 // 1.5
	const b = 0x4002000000000000 // 2.25
	c.F[1] = a
	c.F[2] = b
	enableFS(c)

	stepN(t, c, 3)
	if got, want := c.F[3], uint64(0x400E000000000000); got != want { // 3.75
		t.Fatalf("fadd.d: 得到 %#x，期望 %#x", got, want)
	}
	if got, want := c.F[4], uint64(0xBFE8000000000000); got != want { // -0.75
		t.Fatalf("fsub.d: 得到 %#x，期望 %#x", got, want)
	}
	if got, want := c.F[5], uint64(0x400B000000000000); got != want { // 3.375
		t.Fatalf("fmul.d: 得到 %#x，期望 %#x", got, want)
	}
	if fl := fpFlags(c); fl != 0 {
		t.Fatalf("精确的加减乘不应产生 fflags: %#x", fl)
	}

	// 1/3 与 √2 用独立计算的位型核对
	c.F[1] = 0x3FF0000000000000 // 1.0
	c.F[2] = 0x4008000000000000 // 3.0
	stepN(t, c, 1)
	if got, want := c.F[6], uint64(0x3FD5555555555555); got != want {
		t.Fatalf("fdiv.d 1/3: 得到 %#x，期望 %#x", got, want)
	}
	c.F[1] = 0x4000000000000000 // 2.0
	stepN(t, c, 1)
	if got, want := c.F[7], uint64(0x3FF6A09E667F3BCD); got != want {
		t.Fatalf("fsqrt.d(2): 得到 %#x，期望 %#x", got, want)
	}
	if fl := fpFlags(c); fl != 0x1 { // 1/3 与 √2 都不精确 → NX
		t.Fatalf("应只置 NX: %#x", fl)
	}
}

// TestDFMA 校验 D 的融合乘加（单次舍入）与取反变体。
func TestDFMA(t *testing.T) {
	c := newTestCore(t,
		fmaInsn(0x43, 1, 3, 2, 1, 0, 4), // fmadd.d f4, f1, f2, f3
		fmaInsn(0x4b, 1, 3, 2, 1, 0, 5), // fnmsub.d f5, f1, f2, f3
	)
	c.F[1] = 0x4000000000000000 // 2.0
	c.F[2] = 0x4008000000000000 // 3.0
	c.F[3] = 0x3FF0000000000000 // 1.0
	enableFS(c)

	stepN(t, c, 2)
	if got, want := c.F[4], uint64(0x401C000000000000); got != want { // 7.0
		t.Fatalf("fmadd.d: 得到 %#x，期望 %#x", got, want)
	}
	if got, want := c.F[5], uint64(0xC014000000000000); got != want { // -5.0
		t.Fatalf("fnmsub.d: 得到 %#x，期望 %#x", got, want)
	}
}

// TestDConvert 校验整型↔D、S↔D、H↔D 的双向转换与舍入/标志。
func TestDConvert(t *testing.T) {
	// fcvt.d.s：源 1.5f（boxed single）→ 1.5d，宽化精确
	c := newTestCore(t, word(t, "fcvt.d.s", dFP(0b01000, 0, 1, 0, 2)))
	c.F[1] = fmtS.box(0x3FC00000)
	enableFS(c)
	stepN(t, c, 1)
	if got, want := c.F[2], uint64(0x3FF8000000000000); got != want {
		t.Fatalf("fcvt.d.s: 得到 %#x，期望 %#x", got, want)
	}

	// fcvt.s.d：源 1.5d → 1.5f（装箱）
	cs := newTestCore(t, word(t, "fcvt.s.d", opFP(0b01000<<2, 1, 1, 0, 3)))
	cs.F[1] = 0x3FF8000000000000
	enableFS(cs)
	stepN(t, cs, 1)
	if got, want := cs.F[3], fmtS.box(0x3FC00000); got != want {
		t.Fatalf("fcvt.s.d: 得到 %#x，期望 %#x", got, want)
	}

	// 整型→D→整型：fcvt.d.w(-3) = -3.0；fcvt.w.d(2.9, rtz) = 2 + NX
	ci := newTestCore(t, word(t, "fcvt.d.w", dFP(0b11010, 0, 11, 0, 4)))
	ci.X[11] = ^uint64(2) // -3
	enableFS(ci)
	stepN(t, ci, 1)
	if got, want := ci.F[4], uint64(0xC008000000000000); got != want {
		t.Fatalf("fcvt.d.w: 得到 %#x，期望 %#x", got, want)
	}

	cw := newTestCore(t, word(t, "fcvt.w.d", dFP(0b11000, 0, 1, 1, 12))) // rtz
	cw.F[1] = 0x4007333333333333                                        // 2.9
	enableFS(cw)
	stepN(t, cw, 1)
	if got := cw.X[12]; got != 2 {
		t.Fatalf("fcvt.w.d(2.9, rtz): 得到 %d，期望 2", got)
	}
	if fl := fpFlags(cw); fl != 0x1 { // NX
		t.Fatalf("2.9 → 2 应只置 NX: %#x", fl)
	}

	// fcvt.lu.d：负值 → 饱和 0 且置 NV（RISC-V F §11.6 无效操作优先）
	cl := newTestCore(t, word(t, "fcvt.lu.d", dFP(0b11000, 3, 1, 1, 12)))
	cl.F[1] = 0xBFF8000000000000 // -1.5
	enableFS(cl)
	stepN(t, cl, 1)
	if got := cl.X[12]; got != 0 {
		t.Fatalf("fcvt.lu.d(-1.5): 得到 %#x，期望 0", got)
	}
	if fl := fpFlags(cl); fl != 0x10 {
		t.Fatalf("负值转无符号应置 NV: %#x", fl)
	}

	// S↔D 窄化：1.0 + 2^-30 在 D 上可表示，转 S 时丢失 → NX，RNE 得 1.0f
	c2 := newTestCore(t, word(t, "fcvt.s.d", opFP(0b01000<<2, 1, 1, 0, 3)))
	c2.F[1] = 0x3FF0000000400000
	enableFS(c2)
	stepN(t, c2, 1)
	if got, want := c2.F[3], fmtS.box(0x3F800000); got != want {
		t.Fatalf("fcvt.s.d 窄化: 得到 %#x，期望 %#x", got, want)
	}
	if fl := fpFlags(c2); fl != 0x1 {
		t.Fatalf("窄化应只置 NX: %#x", fl)
	}

	// H↔D：1.0h → 1.0d → 1.0h
	c3 := newTestCore(t,
		word(t, "fcvt.d.h", dFP(0b01000, 2, 1, 0, 2)),
		word(t, "fcvt.h.d", opFP(0b01000<<2|2, 1, 2, 0, 3)),
	)
	c3.F[1] = fmtH.box(0x3C00)
	enableFS(c3)
	stepN(t, c3, 2)
	if got, want := c3.F[2], uint64(0x3FF0000000000000); got != want {
		t.Fatalf("fcvt.d.h: 得到 %#x，期望 %#x", got, want)
	}
	if got, want := c3.F[3], fmtH.box(0x3C00); got != want {
		t.Fatalf("fcvt.h.d: 得到 %#x，期望 %#x", got, want)
	}
}

// TestDMvClassCompare 校验 fmv.x.d/fmv.d.x 的全 64 位搬运、fclass.d 与比较结果。
func TestDMvClassCompare(t *testing.T) {
	c := newTestCore(t,
		word(t, "fmv.x.d", dFP(0b11100, 0, 1, 0, 10)),
		word(t, "fmv.d.x", dFP(0b11110, 0, 11, 0, 2)),
		word(t, "fclass.d", dFP(0b11100, 0, 1, 1, 12)),
		word(t, "feq.d", dFP(0b10100, 2, 1, 2, 13)),
		word(t, "flt.d", dFP(0b10100, 2, 1, 1, 14)),
	)
	const qnan = 0x7FF8000000000001 // 带载荷的 qNaN：搬运必须逐位保留
	c.F[1] = qnan
	c.X[11] = 0x8000000000000000 // -0.0
	enableFS(c)

	stepN(t, c, 1)
	if c.X[10] != qnan {
		t.Fatalf("fmv.x.d 未原样搬运: %#x", c.X[10])
	}
	stepN(t, c, 1)
	if c.F[2] != 0x8000000000000000 {
		t.Fatalf("fmv.d.x 未原样写入: %#x", c.F[2])
	}
	stepN(t, c, 1)
	if got := c.X[12]; got != 0x200 { // qNaN → bit9
		t.Fatalf("fclass.d(qNaN): 得到 %#x，期望 0x200", got)
	}

	c.F[1] = 0x3FF0000000000000 // 1.0
	c.F[2] = 0x4000000000000000 // 2.0
	stepN(t, c, 2)
	if c.X[13] != 0 {
		t.Fatalf("feq.d(1,2) 应为 0")
	}
	if c.X[14] != 1 {
		t.Fatalf("flt.d(1,2) 应为 1")
	}
}

// TestDNaNBoxing 校验 D 源**不做** NaN-boxing 检查：S 装箱值的全部 64 位被当作
// binary64 位型参与运算，且 fmv.x.d 原样返回该 64 位。
func TestDNaNBoxing(t *testing.T) {
	c := newTestCore(t,
		word(t, "fmv.x.d", dFP(0b11100, 0, 1, 0, 10)),
		word(t, "fadd.d", dFP(0b00000, 2, 1, 0, 3)),
	)
	const boxedS = 0xFFFFFFFF3F800000 // 装箱的 1.0f
	c.F[1] = boxedS
	c.F[2] = boxedS
	enableFS(c)

	stepN(t, c, 1)
	if c.X[10] != boxedS {
		t.Fatalf("fmv.x.d 不应解箱: %#x", c.X[10])
	}
	stepN(t, c, 1)
	// 0xFFFFFFFF3F800000 的指数字段 = 0x7FF、尾数非零 → sNaN/qNaN（quiet）
	// 两个 NaN 相加 → 规范 qNaN，不置 NV
	if got, want := c.F[3], uint64(0x7FF8000000000000); got != want {
		t.Fatalf("D 源未按 binary64 解释: 得到 %#x，期望 %#x", got, want)
	}
	if fl := fpFlags(c); fl != 0 {
		t.Fatalf("qNaN 运算不应置 NV: %#x", fl)
	}
}

// TestDFlags 校验 D 的 DZ/NV/OF 与 FS 置脏。
func TestDFlags(t *testing.T) {
	c := newTestCore(t,
		word(t, "fdiv.d", dFP(0b00011, 2, 1, 0, 3)), // 1/0
	)
	c.F[1] = 0x3FF0000000000000
	c.F[2] = 0
	enableFS(c)
	stepN(t, c, 1)
	if got := c.F[3]; got != 0x7FF0000000000000 {
		t.Fatalf("fdiv.d 1/0: %#x", got)
	}
	if fl := fpFlags(c); fl != 0x8 { // DZ
		t.Fatalf("1/0 应置 DZ: %#x", fl)
	}
	ms, _ := c.CSRRead(isa.CSRMstatus)
	if ms&isa.MstatusFS != isa.FSDirty<<13 {
		t.Fatalf("D 指令退休后 FS 应为 Dirty: %#x", ms)
	}

	c2 := newTestCore(t, word(t, "fdiv.d", dFP(0b00011, 2, 1, 0, 3))) // 0/0
	c2.F[1] = 0
	c2.F[2] = 0
	enableFS(c2)
	stepN(t, c2, 1)
	if got := c2.F[3]; got != 0x7FF8000000000000 {
		t.Fatalf("fdiv.d 0/0: %#x", got)
	}
	if fl := fpFlags(c2); fl != 0x10 { // NV
		t.Fatalf("0/0 应置 NV: %#x", fl)
	}
}

// TestDDivOverflow 校验 D 除法上溢（最大有限值 / 0.5 → inf + OF|NX）。
func TestDDivOverflow(t *testing.T) {
	c := newTestCore(t, word(t, "fdiv.d", dFP(0b00011, 2, 1, 0, 3)))
	c.F[1] = 0x7FEFFFFFFFFFFFFF // max finite
	c.F[2] = 0x3FE0000000000000 // 0.5
	enableFS(c)
	stepN(t, c, 1)
	if got := c.F[3]; got != 0x7FF0000000000000 {
		t.Fatalf("上溢应得 +inf: %#x", got)
	}
	if fl := fpFlags(c); fl != 0x5 { // OF|NX
		t.Fatalf("上溢应置 OF|NX: %#x", fl)
	}
}
