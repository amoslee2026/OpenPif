// 本文件测试软浮点内核（softfloat.go）：IEEE-754 边界（NaN 传播、±0、Inf-Inf、
// 次正规、上溢/下溢、五种舍入模式）、异常标志、整数/格式转换的饱和语义。
//
// 期望值尽量以位型常量给出（而非经 float 计算），避免「用被测实现的同类路径
// 生成期望值」的自证陷阱；纯数值用例才用 math.Float32bits 生成平凡值。
//
// @spec-ref IEEE-754-2008 binary16/binary32；RISC-V Unprivileged ISA 2.1 第 11 章、Zfh 1.0
package cpu

import (
	"math"
	"testing"
)

// fb32 返回 float64 常量对应的 single 位型（仅用于精确可表示的小整数/幂）。
func fb32(v float64) uint64 { return uint64(math.Float32bits(float32(v))) }

// 单精度常用位型。
const (
	sZero    uint64 = 0x0000_0000
	sNegZero uint64 = 0x8000_0000
	sOne     uint64 = 0x3F80_0000
	sNegOne  uint64 = 0xBF80_0000
	sMaxFin  uint64 = 0x7F7F_FFFF
	sMinNorm uint64 = 0x0080_0000
	sInf     uint64 = 0x7F80_0000
	sNegInf  uint64 = 0xFF80_0000
	sQNaN    uint64 = 0x7FC0_0000
	sNegQNaN uint64 = 0xFFC0_0000
	sSNaN    uint64 = 0x7F80_0001
	sCanon   uint64 = 0x7FC0_0000
)

// 半精度常用位型。
const (
	hZero    uint64 = 0x0000
	hNegZero uint64 = 0x8000
	hOne     uint64 = 0x3C00
	hMaxFin  uint64 = 0x7BFF
	hMinNorm uint64 = 0x0400
	hInf     uint64 = 0x7C00
	hQNaN    uint64 = 0x7E00
	hSNaN    uint64 = 0x7C01
	hCanon   uint64 = 0x7E00
)

// checkFP 比较位型与标志，失败时给出可读的十六进制差异。
func checkFP(t *testing.T, what string, gotBits uint64, gotFlags uint8, wantBits uint64, wantFlags uint8) {
	t.Helper()
	if gotBits != wantBits || gotFlags != wantFlags {
		t.Fatalf("%s: 得到 bits=%#x flags=%#02x，期望 bits=%#x flags=%#02x",
			what, gotBits, gotFlags, wantBits, wantFlags)
	}
}

// TestFPAddSingle 覆盖单精度加法的 IEEE-754 边界。
func TestFPAddSingle(t *testing.T) {
	twoNeg24 := uint64(0x3380_0000) // 2^-24（1.0 的半个 ulp，恰好平局）
	twoNeg25 := uint64(0x3300_0000) // 2^-25
	leastSub := uint64(0x0000_0001) // 最小次正规 2^-149

	cases := []struct {
		name      string
		a, b      uint64
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		{"1+2", fb32(1), fb32(2), rmRNE, fb32(3), 0},
		{"x+(-x)", sOne, sNegOne, rmRNE, sZero, 0},
		{"x-x RDN", sOne, sNegOne, rmRDN, sNegZero, 0},
		{"-0++0", sNegZero, sZero, rmRNE, sZero, 0},
		{"-0++0 RDN", sNegZero, sZero, rmRDN, sNegZero, 0},
		{"-0+-0", sNegZero, sNegZero, rmRNE, sNegZero, 0},
		{"Inf+-Inf", sInf, sNegInf, rmRNE, sCanon, fpNV},
		{"qNaN", sQNaN, sOne, rmRNE, sCanon, 0},
		{"sNaN", sSNaN, sOne, rmRNE, sCanon, fpNV},
		{"sub+sub", leastSub, leastSub, rmRNE, 0x0000_0002, 0},
		{"1+2^-24 RNE", sOne, twoNeg24, rmRNE, sOne, fpNX},
		{"1+2^-24 RMM", sOne, twoNeg24, rmRMM, 0x3F80_0001, fpNX},
		{"1+2^-24 RUP", sOne, twoNeg24, rmRUP, 0x3F80_0001, fpNX},
		{"1+2^-24 RDN", sOne, twoNeg24, rmRDN, sOne, fpNX},
		{"1+2^-25 RNE", sOne, twoNeg25, rmRNE, sOne, fpNX},
		{"-1-2^-24 RNE", sNegOne, twoNeg24 | 0x8000_0000, rmRNE, sNegOne, fpNX},
		{"-1-2^-24 RMM", sNegOne, twoNeg24 | 0x8000_0000, rmRMM, 0xBF80_0001, fpNX},
		{"-1-2^-24 RDN", sNegOne, twoNeg24 | 0x8000_0000, rmRDN, 0xBF80_0001, fpNX},
		{"-1-2^-24 RUP", sNegOne, twoNeg24 | 0x8000_0000, rmRUP, sNegOne, fpNX},
		{"max+max RNE", sMaxFin, sMaxFin, rmRNE, sInf, fpOF | fpNX},
		{"max+max RTZ", sMaxFin, sMaxFin, rmRTZ, sMaxFin, fpOF | fpNX},
		{"max+max RDN", sMaxFin, sMaxFin, rmRDN, sMaxFin, fpOF | fpNX},
		{"1+minSub", sOne, leastSub, rmRNE, sOne, fpNX},
		// 减法对齐时被丢弃的位在整数下界之下：定向舍入必须再减一个 ulp。
		{"1-minSub RNE", sOne, leastSub | 0x8000_0000, rmRNE, sOne, fpNX},
		{"1-minSub RTZ", sOne, leastSub | 0x8000_0000, rmRTZ, 0x3F7F_FFFF, fpNX},
		{"1-minSub RDN", sOne, leastSub | 0x8000_0000, rmRDN, 0x3F7F_FFFF, fpNX},
		{"1-minSub RUP", sOne, leastSub | 0x8000_0000, rmRUP, sOne, fpNX},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			b, fl := fpAddBits(tc.a, tc.b, fmtS, tc.rm)
			checkFP(t, tc.name, b, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPAddHalf 覆盖半精度加法的边界与次正规数。
func TestFPAddHalf(t *testing.T) {
	cases := []struct {
		name      string
		a, b      uint64
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		{"1+2", hOne, 0x4000, rmRNE, 0x4200, 0},
		{"minSub+minSub", 0x0001, 0x0001, rmRNE, 0x0002, 0},
		{"overflow", hMaxFin, hMaxFin, rmRNE, hInf, fpOF | fpNX},
		{"inf-inf", hInf, 0xFC00, rmRNE, hCanon, fpNV},
		{"sNaN", hSNaN, hOne, rmRNE, hCanon, fpNV},
		{"qNaN", hQNaN, hOne, rmRNE, hCanon, 0},
		// 1.0 + 2^-11 恰为半精度平局：RNE 取偶、RMM 远离零。
		{"tie RNE", hOne, 0x1000, rmRNE, hOne, fpNX},
		{"tie RMM", hOne, 0x1000, rmRMM, 0x3C01, fpNX},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			b, fl := fpAddBits(tc.a, tc.b, fmtH, tc.rm)
			checkFP(t, tc.name, b, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPMulSingle 覆盖乘法：0×Inf、符号、上溢/下溢、次正规结果。
func TestFPMulSingle(t *testing.T) {
	// 1.5×2^-100 与 2^-49 的乘积 = 1.5×2^-149，落在次正规区且不精确。
	a := uint64(0x0DC0_0000)
	b := uint64(0x2700_0000)
	cases := []struct {
		name      string
		a, b      uint64
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		{"1.5*2", fb32(1.5), fb32(2), rmRNE, fb32(3), 0},
		{"0*Inf", sZero, sInf, rmRNE, sCanon, fpNV},
		{"0*-2", sZero, fb32(-2), rmRNE, sNegZero, 0},
		{"Inf*-2", sInf, fb32(-2), rmRNE, sNegInf, 0},
		{"overflow", sMaxFin, fb32(2), rmRNE, sInf, fpOF | fpNX},
		{"overflow RTZ", sMaxFin, fb32(2), rmRTZ, sMaxFin, fpOF | fpNX},
		{"subnormal exact", uint64(0x0080_0000), fb32(0.5), rmRNE, 0x0040_0000, 0},
		{"subnormal inexact", a, b, rmRNE, 0x0000_0002, fpUF | fpNX},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpMulBits(tc.a, tc.b, fmtS, tc.rm)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPDivSingle 覆盖除法：除零、0/0、舍入模式与精确性。
func TestFPDivSingle(t *testing.T) {
	cases := []struct {
		name      string
		a, b      uint64
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		{"1/2", sOne, fb32(2), rmRNE, fb32(0.5), 0},
		{"1/0", sOne, sZero, rmRNE, sInf, fpDZ},
		{"-1/0", sNegOne, sZero, rmRNE, sNegInf, fpDZ},
		{"0/0", sZero, sZero, rmRNE, sCanon, fpNV},
		{"Inf/Inf", sInf, sInf, rmRNE, sCanon, fpNV},
		{"1/Inf", sOne, sInf, rmRNE, sZero, 0},
		{"1/3 RNE", sOne, fb32(3), rmRNE, 0x3EAA_AAAB, fpNX},
		{"1/3 RTZ", sOne, fb32(3), rmRTZ, 0x3EAA_AAAA, fpNX},
		{"1/3 RUP", sOne, fb32(3), rmRUP, 0x3EAA_AAAB, fpNX},
		{"1/3 RDN", sOne, fb32(3), rmRDN, 0x3EAA_AAAA, fpNX},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpDivBits(tc.a, tc.b, fmtS, tc.rm)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPSqrtSingle 覆盖开方：精确/不精确、负零、负数、Inf、次正规输入。
func TestFPSqrtSingle(t *testing.T) {
	cases := []struct {
		name      string
		a         uint64
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		{"sqrt(4)", fb32(4), rmRNE, fb32(2), 0},
		{"sqrt(2) RNE", fb32(2), rmRNE, 0x3FB5_04F3, fpNX},
		{"sqrt(2) RTZ", fb32(2), rmRTZ, 0x3FB5_04F3, fpNX},
		{"sqrt(0)", sZero, rmRNE, sZero, 0},
		{"sqrt(-0)", sNegZero, rmRNE, sNegZero, 0},
		{"sqrt(-1)", sNegOne, rmRNE, sCanon, fpNV},
		{"sqrt(Inf)", sInf, rmRNE, sInf, 0},
		{"sqrt(-Inf)", sNegInf, rmRNE, sCanon, fpNV},
		{"sqrt(NaN)", sQNaN, rmRNE, sCanon, 0},
		{"sqrt(sNaN)", sSNaN, rmRNE, sCanon, fpNV},
		// √(2^-149) = √2×2^-75，单精度可表示但需舍入。
		{"sqrt(minSub)", 0x0000_0001, rmRNE, 0x1A35_04F3, fpNX},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpSqrtBits(tc.a, fmtS, tc.rm)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPRoundTininess 用 roundPack 直接验证「舍入后检测 tininess」与次正规舍入。
func TestFPRoundTininess(t *testing.T) {
	cases := []struct {
		name      string
		neg       bool
		sig       uint64
		res       fpRes
		exp       int
		f         *fpFmt
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		// 恰好是最大次正规与最小规格化数的中点：RNE 取偶（规格化），只置 NX。
		{"tie to min normal", false, 0xFFFF_FF, fpResExact, -150, fmtS, rmRNE, sMinNorm, fpNX},
		// 同一平局在 RTZ 下落到最大次正规，结果 tiny → UF|NX。
		{"tie to max subnormal", false, 0xFFFF_FF, fpResExact, -150, fmtS, rmRTZ, 0x007F_FFFF, fpUF | fpNX},
		// (1+δ)×2^-25 在半精度下是 0.5 个最小次正规：残余方向决定平局方向。
		{"half half-ulp above", false, 1, fpResPos, -25, fmtH, rmRNE, 0x0001, fpUF | fpNX},
		{"half half-ulp exact tie", false, 1, fpResExact, -25, fmtH, rmRNE, 0x0000, fpUF | fpNX},
		{"half half-ulp RMM", false, 1, fpResExact, -25, fmtH, rmRMM, 0x0001, fpUF | fpNX},
		// 残余在整数下界之下（减法对齐）：平局应向下，RTZ 应再减一个 ulp。
		{"half half-ulp below", false, 1, fpResNeg, -25, fmtH, rmRNE, 0x0000, fpUF | fpNX},
		// 次正规数精确可表示：不置任何标志。
		{"exact subnormal", false, 3, fpResExact, -24, fmtH, rmRNE, 0x0003, 0},
		{"exact min normal", false, 1024, fpResExact, -24, fmtH, rmRNE, hMinNorm, 0},
		// 负值定向舍入：RUP 向零、RDN 远离零。
		{"negative RUP", true, 1, fpResPos, -25, fmtH, rmRUP, 0x8000, fpUF | fpNX},
		{"negative RDN", true, 1, fpResPos, -25, fmtH, rmRDN, 0x8001, fpUF | fpNX},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpRoundPack(tc.neg, tc.sig, tc.res, tc.exp, tc.f, tc.rm)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPToInt 覆盖浮点→整数转换的舍入、饱和与异常标志。
func TestFPToInt(t *testing.T) {
	cases := []struct {
		name      string
		a         uint64
		rm        uint8
		width     uint
		signed    bool
		want      uint64
		wantFlags uint8
	}{
		{"3.7 RNE", fb32(3.7), rmRNE, 32, true, 4, fpNX},
		{"3.7 RTZ", fb32(3.7), rmRTZ, 32, true, 3, fpNX},
		{"3.7 RDN", fb32(3.7), rmRDN, 32, true, 3, fpNX},
		{"3.7 RUP", fb32(3.7), rmRUP, 32, true, 4, fpNX},
		{"-3.7 RNE", fb32(-3.7), rmRNE, 32, true, ^uint64(3), fpNX},
		{"-3.7 RTZ", fb32(-3.7), rmRTZ, 32, true, ^uint64(2), fpNX},
		{"-1.1 RTZ", fb32(-1.1), rmRTZ, 32, true, ^uint64(0), fpNX},
		{"-1.0 RTZ", fb32(-1.0), rmRTZ, 32, true, ^uint64(0), 0},
		{"-0.9 RTZ", fb32(-0.9), rmRTZ, 32, true, 0, fpNX},
		{"-0.9 RDN", fb32(-0.9), rmRDN, 32, true, ^uint64(0), fpNX},
		{"1.1 RTZ", fb32(1.1), rmRTZ, 32, true, 1, fpNX},
		{"2.5 tie RNE", fb32(2.5), rmRNE, 32, true, 2, fpNX},
		{"2.5 tie RMM", fb32(2.5), rmRMM, 32, true, 3, fpNX},
		{"-2.5 tie RNE", fb32(-2.5), rmRNE, 32, true, ^uint64(1), fpNX},
		{"-2.5 RDN", fb32(-2.5), rmRDN, 32, true, ^uint64(2), fpNX},
		{"exact 7", fb32(7), rmRNE, 32, true, 7, 0},
		{"2^31 overflow w", fb32(2147483648), rmRNE, 32, true, 0x7FFF_FFFF, fpNV},
		{"3e9 w", fb32(3e9), rmRTZ, 32, true, 0x7FFF_FFFF, fpNV},
		{"-3e9 w", fb32(-3e9), rmRTZ, 32, true, 0xFFFF_FFFF_8000_0000, fpNV},
		{"-2^31 w", fb32(-2147483648), rmRNE, 32, true, 0xFFFF_FFFF_8000_0000, 0},
		// fcvt.w* 的 32 位结果按符号扩展写回 XLEN（RISC-V §11.5）。
		{"2^31 wu sext", fb32(2147483648), rmRNE, 32, false, 0xFFFF_FFFF_8000_0000, 0},
		{"3e9 wu sext", fb32(3e9), rmRTZ, 32, false, 0xFFFF_FFFF_B2D0_5E00, 0},
		{"-0.5 wu RNE", fb32(-0.5), rmRNE, 32, false, 0, fpNX},
		{"-0.5 wu RDN", fb32(-0.5), rmRDN, 32, false, 0, fpNV},
		{"-0.6 wu", fb32(-0.6), rmRNE, 32, false, 0, fpNV},
		{"-1.0 wu", fb32(-1.0), rmRNE, 32, false, 0, fpNV},
		{"-3e9 wu", fb32(-3e9), rmRTZ, 32, false, 0, fpNV},
		{"+Inf w", sInf, rmRNE, 32, true, 0x7FFF_FFFF, fpNV},
		{"-Inf w", sNegInf, rmRNE, 32, true, 0xFFFF_FFFF_8000_0000, fpNV},
		{"-Inf wu", sNegInf, rmRNE, 32, false, 0, fpNV},
		{"+Inf wu", sInf, rmRNE, 32, false, 0xFFFF_FFFF_FFFF_FFFF, fpNV},
		{"NaN w", sQNaN, rmRNE, 32, true, 0x7FFF_FFFF, fpNV},
		{"-NaN w", sNegQNaN, rmRNE, 32, true, 0x7FFF_FFFF, fpNV},
		{"NaN wu", sQNaN, rmRNE, 32, false, 0xFFFF_FFFF_FFFF_FFFF, fpNV},
		{"-NaN wu", sNegQNaN, rmRNE, 32, false, 0xFFFF_FFFF_FFFF_FFFF, fpNV},
		// 64 位目标不做符号扩展以外的事：饱和值就是满宽极值。
		{"2^63 l", 0x5F00_0000, rmRNE, 64, true, ^uint64(0) >> 1, fpNV},
		{"2^63 lu", 0x5F00_0000, rmRNE, 64, false, uint64(1) << 63, 0},
		{"-2^63 l", 0xDF00_0000, rmRNE, 64, true, uint64(1) << 63, 0},
		{"-Inf l", sNegInf, rmRNE, 64, true, uint64(1) << 63, fpNV},
		{"-Inf lu", sNegInf, rmRNE, 64, false, 0, fpNV},
		{"NaN lu", sQNaN, rmRNE, 64, false, ^uint64(0), fpNV},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpToIntBits(tc.a, fmtS, tc.rm, tc.width, tc.signed)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPFromInt 覆盖整数→浮点转换的舍入与标志。
func TestFPFromInt(t *testing.T) {
	cases := []struct {
		name      string
		v         uint64
		rm        uint8
		signed    bool
		want      uint64
		wantFlags uint8
	}{
		{"0", 0, rmRNE, true, sZero, 0},
		{"-3", ^uint64(2), rmRNE, true, fb32(-3), 0},
		{"2^24 exact", 1 << 24, rmRNE, true, 0x4B80_0000, 0},
		{"2^24+1 RNE", 1<<24 + 1, rmRNE, true, 0x4B80_0000, fpNX},
		{"2^24+1 RUP", 1<<24 + 1, rmRUP, true, 0x4B80_0001, fpNX},
		{"uint32 max wu", 0xFFFF_FFFF, rmRNE, false, 0x4F80_0000, fpNX},
		{"2^63 lu", uint64(1) << 63, rmRNE, false, 0x5F00_0000, 0},
		{"-2^63 l", uint64(1) << 63, rmRNE, true, 0xDF00_0000, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpFromIntBits(tc.v, fmtS, tc.rm, tc.signed)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPConvertFmt 覆盖 h↔s 转换：精确、上溢、下溢、NaN。
func TestFPConvertFmt(t *testing.T) {
	cases := []struct {
		name      string
		bits      uint64
		src, dst  *fpFmt
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		{"h->s 1.0", hOne, fmtH, fmtS, rmRNE, sOne, 0},
		{"h->s subnormal", 0x0001, fmtH, fmtS, rmRNE, 0x3380_0000, 0},
		{"h->s sNaN", hSNaN, fmtH, fmtS, rmRNE, sCanon, fpNV},
		{"h->s qNaN", hQNaN, fmtH, fmtS, rmRNE, sCanon, 0},
		{"s->h 1.0", sOne, fmtS, fmtH, rmRNE, hOne, 0},
		{"s->h overflow", fb32(1e6), fmtS, fmtH, rmRNE, hInf, fpOF | fpNX},
		{"s->h overflow RTZ", fb32(1e6), fmtS, fmtH, rmRTZ, hMaxFin, fpOF | fpNX},
		{"s->h tiny RNE", fb32(1e-8), fmtS, fmtH, rmRNE, hZero, fpUF | fpNX},
		{"s->h tiny RUP", fb32(1e-8), fmtS, fmtH, rmRUP, 0x0001, fpUF | fpNX},
		{"s->h neg zero", sNegZero, fmtS, fmtH, rmRNE, hNegZero, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpConvertBits(tc.bits, tc.src, tc.dst, tc.rm)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPFMA 覆盖融合乘加：无中间舍入、0×Inf、Inf 抵消、符号变体。
func TestFPFMA(t *testing.T) {
	a := uint64(0x3F80_0001) // 1+2^-23
	b := uint64(0x3F7F_FFFE) // 1-2^-23
	c := uint64(0xBF80_0000) // -1
	cases := []struct {
		name      string
		a, b, c   uint64
		negProd   bool
		rm        uint8
		want      uint64
		wantFlags uint8
	}{
		// 融合：a×b = 1-2^-46，加 -1 得到 -2^-46（非融合实现会得到 0）。
		{"fused", a, b, c, false, rmRNE, 0xA880_0000, 0},
		// -(a×b) + 1 = 2^-46：同样依赖乘积不先舍入。
		{"neg product", a, b, 0x3F80_0000, true, rmRNE, 0x2880_0000, 0},
		{"0*Inf", sZero, sInf, sOne, false, rmRNE, sCanon, fpNV},
		{"Inf-Inf", sInf, sOne, sNegInf, false, rmRNE, sCanon, fpNV},
		{"Inf+Inf", sInf, sOne, sInf, false, rmRNE, sInf, 0},
		{"zero product", sZero, sOne, fb32(2), false, rmRNE, fb32(2), 0},
		{"zero product -0", sNegZero, sOne, sZero, false, rmRNE, sZero, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpFMABits(tc.a, tc.b, tc.c, fmtS, tc.rm, tc.negProd)
			checkFP(t, tc.name, got, fl, tc.want, tc.wantFlags)
		})
	}
}

// TestFPMinMax 覆盖 fmin/fmax 的 NaN 与 ±0 语义。
func TestFPMinMax(t *testing.T) {
	cases := []struct {
		name    string
		a, b    uint64
		pickMax bool
		want    uint64
		flags   uint8
	}{
		{"min(-0,+0)", sNegZero, sZero, false, sNegZero, 0},
		{"max(-0,+0)", sNegZero, sZero, true, sZero, 0},
		{"min(1,NaN)", sOne, sQNaN, false, sOne, 0},
		{"max(NaN,2)", sQNaN, fb32(2), true, fb32(2), 0},
		{"min(sNaN,2)", sSNaN, fb32(2), false, fb32(2), fpNV},
		{"both NaN", sQNaN, sSNaN, false, sCanon, fpNV},
		{"min(-1,1)", sNegOne, sOne, false, sNegOne, 0},
		{"max(-1,1)", sNegOne, sOne, true, sOne, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpMinMaxBits(tc.a, tc.b, fmtS, tc.pickMax)
			checkFP(t, tc.name, got, fl, tc.want, tc.flags)
		})
	}
}

// TestFPCompare 覆盖 feq/flt/fle 的 NaN 与 ±0 语义。
func TestFPCompare(t *testing.T) {
	cases := []struct {
		name  string
		a, b  uint64
		op    int
		want  bool
		flags uint8
	}{
		{"0==-0", sZero, sNegZero, fpCmpEQ, true, 0},
		{"1<2", sOne, fb32(2), fpCmpLT, true, 0},
		{"2<=1", fb32(2), sOne, fpCmpLE, false, 0},
		{"NaN==NaN", sQNaN, sQNaN, fpCmpEQ, false, 0},
		{"sNaN==x", sSNaN, sOne, fpCmpEQ, false, fpNV},
		{"NaN<x", sQNaN, sOne, fpCmpLT, false, fpNV},
		{"NaN<=x", sQNaN, sOne, fpCmpLE, false, fpNV},
		{"-1<0", sNegOne, sZero, fpCmpLT, true, 0},
		{"-0<=0", sNegZero, sZero, fpCmpLE, true, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, fl := fpCmpBits(tc.a, tc.b, fmtS, tc.op)
			if got != tc.want || fl != tc.flags {
				t.Fatalf("%s: 得到 %v flags=%#02x，期望 %v flags=%#02x",
					tc.name, got, fl, tc.want, tc.flags)
			}
		})
	}
}

// TestFPClass 覆盖 fclass 的十类编码。
func TestFPClass(t *testing.T) {
	cases := []struct {
		name string
		bits uint64
		want uint64
	}{
		{"-Inf", sNegInf, 1 << 0},
		{"neg normal", sNegOne, 1 << 1},
		{"neg subnormal", 0x8000_0001, 1 << 2},
		{"-0", sNegZero, 1 << 3},
		{"+0", sZero, 1 << 4},
		{"pos subnormal", 0x0000_0001, 1 << 5},
		{"pos normal", sOne, 1 << 6},
		{"+Inf", sInf, 1 << 7},
		{"sNaN", sSNaN, 1 << 8},
		{"qNaN", sQNaN, 1 << 9},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := fpClassBits(tc.bits, fmtS); got != tc.want {
				t.Fatalf("%s: 得到 %#x，期望 %#x", tc.name, got, tc.want)
			}
		})
	}
}

// TestFPNaNBoxing 覆盖浮点寄存器的 NaN-boxing 规则。
func TestFPNaNBoxing(t *testing.T) {
	if got := fmtS.box(sOne); got != 0xFFFF_FFFF_3F80_0000 {
		t.Fatalf("single 装箱错误: %#x", got)
	}
	if got := fmtH.box(hOne); got != 0xFFFF_FFFF_FFFF_3C00 {
		t.Fatalf("half 装箱错误: %#x", got)
	}
	if got := fmtS.unbox(0x0000_0000_3F80_0000); got != sCanon {
		t.Fatalf("未装箱值应视作规范 NaN: %#x", got)
	}
	if got := fmtH.unbox(0xFFFF_FFFF_0000_3C00); got != hCanon {
		t.Fatalf("半精度未装箱值应视作规范 NaN: %#x", got)
	}
	if got := fmtS.unbox(0xFFFF_FFFF_3F80_0000); got != sOne {
		t.Fatalf("single 解箱错误: %#x", got)
	}
}
