// 本文件实现 OPENPIF ISS 的软浮点内核：half（binary16）与 single（binary32）
// 的算术、开方、比较、分类、整数/格式转换，以及 IEEE-754 异常标志的产生。
//
// 设计要点：
//   - 数值以「符号 + 有效数 sig + 指数 exp」（value = ±sig×2^exp）的整数形式
//     精确表示；对齐、乘、加在 128 位无符号整数上完成，只在最终打包时
//     按 IEEE-754 规则舍入一次，因此 FMA 是真正的融合乘加（无中间舍入）。
//   - 支持 RISC-V 的全部五种舍入模式：RNE/RTZ/RDN/RUP/RMM（rm=0..4）。
//   - 标志语义：NV（非法）/DZ（除零）/OF（上溢）/UF（下溢）/NX（不精确）。
//     UF 采用 RISC-V 要求的「舍入后检测 tininess」；次正规数不 flush-to-zero
//     （A-30：F/H 一律按 RISC-V 标准实现）。
//   - 不实现 double（A-17：D 指令一律非法），因此所有格式参数都只取
//     fmtH / fmtS / fmtD（D 的位宽=64，box/unbox 退化为恒等）。
//   - NaN 输出恒为规范 NaN（RISC-V 要求），输入 signaling NaN 置 NV。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 11 章（F）、Zfh 1.0；
//
//	IEEE-754-2008（binary16/binary32）；spec/design/assumptions.md A-17、A-30
//
// @agent-caution 舍入与标志逻辑集中在本文件：执行器只做取指、装箱与 CSR 累积，
// 不得在别处自行实现舍入或标志判定。
package cpu

import "math/bits"

// IEEE-754 异常标志位。位序与 fflags CSR 一致，可直接按位累积进 fcsr。
const (
	fpNX uint8 = 1 << 0 // inexact
	fpUF uint8 = 1 << 1 // underflow
	fpOF uint8 = 1 << 2 // overflow
	fpDZ uint8 = 1 << 3 // divide by zero
	fpNV uint8 = 1 << 4 // invalid operation
)

// 舍入模式编码（与 frm/rm 字段一致）。
const (
	rmRNE uint8 = 0 // round to nearest, ties to even
	rmRTZ uint8 = 1 // round toward zero
	rmRDN uint8 = 2 // round down（toward -inf）
	rmRUP uint8 = 3 // round up（toward +inf）
	rmRMM uint8 = 4 // round to nearest, ties away from zero
)

// fpFmt 描述一种 IEEE-754 二进制交换格式的字段宽度。
type fpFmt struct {
	name     string
	expBits  int
	fracBits int
	bias     int
}

// fmtH 是 binary16（Zfh）、fmtS 是 binary32（F）、fmtD 是 binary64（D）格式。
//
//	D 的位宽正好 64：mask() 得 ^0（1<<64 在 uint64 上为 0），box/unbox 退化为
//	恒等，与 RTL 侧 fpu_box_fmt 的「D 不装箱」逐位一致。
var (
	fmtH = &fpFmt{name: "H", expBits: 5, fracBits: 10, bias: 15}
	// fmtBF 是 bfloat16（FXCR.BP16=1 时 16 bit 操作数的解释方式）：
	// 与 fp32 同指数域（8 bit）、尾数 7 bit，位型就是 fp32 的高 16 位，
	// 因此规范 qNaN = 0x7FC0、0x7FA0 = sNaN、0x7FF8 = qNaN。
	// 证据：official ISA_FP 的 BP16 段（ct_fpu_smoke.s:6 起），见 A-145。
	fmtBF = &fpFmt{name: "BF16", expBits: 8, fracBits: 7, bias: 127}
	fmtS  = &fpFmt{name: "S", expBits: 8, fracBits: 23, bias: 127}
	fmtD  = &fpFmt{name: "D", expBits: 11, fracBits: 52, bias: 1023}
)

// prec 返回含隐含位的有效数位数 p。
func (f *fpFmt) prec() int { return f.fracBits + 1 }

// width 返回格式总位宽（1 符号 + expBits + fracBits）。
func (f *fpFmt) width() int { return 1 + f.expBits + f.fracBits }

// eMax 返回规格化数的最大无偏指数。
func (f *fpFmt) eMax() int { return f.bias }

// eMin 返回规格化数的最小无偏指数（次正规数的指数固定为 eMin-fracBits）。
func (f *fpFmt) eMin() int { return 1 - f.bias }

// expMax 返回指数字段的全 1 值（Inf/NaN 的指数字段）。
func (f *fpFmt) expMax() uint64 { return uint64(1)<<f.expBits - 1 }

// fracMax 返回尾数字段的全 1 值。
func (f *fpFmt) fracMax() uint64 { return uint64(1)<<f.fracBits - 1 }

// signBit 返回符号位在位型中的掩码。
func (f *fpFmt) signBit() uint64 { return uint64(1) << (f.width() - 1) }

// mask 返回位型的有效低位掩码；高位为 NaN-boxing 填充区。
func (f *fpFmt) mask() uint64 { return uint64(1)<<f.width() - 1 }

// pack 由符号、指数字段与尾数字段合成位型。
func (f *fpFmt) pack(neg bool, expField, frac uint64) uint64 {
	v := (expField&f.expMax())<<f.fracBits | frac&f.fracMax()
	if neg {
		v |= f.signBit()
	}
	return v
}

// zero 返回带符号零的位型。
func (f *fpFmt) zero(neg bool) uint64 { return f.pack(neg, 0, 0) }

// inf 返回带符号无穷大的位型。
func (f *fpFmt) inf(neg bool) uint64 { return f.pack(neg, f.expMax(), 0) }

// canonicalNaN 返回规范 quiet NaN 的位型（RISC-V 规定所有 NaN 结果均为它）。
func (f *fpFmt) canonicalNaN() uint64 {
	return f.pack(false, f.expMax(), uint64(1)<<(f.fracBits-1))
}

// box 把裸位型 NaN-box 进 64 位浮点寄存器表示（高位补 1）。
func (f *fpFmt) box(v uint64) uint64 { return ^f.mask() | v&f.mask() }

// unbox 从浮点寄存器表示中取出裸位型；未被 NaN-box 的值按规范视作规范 NaN。
func (f *fpFmt) unbox(v uint64) uint64 {
	if v&^f.mask() != ^f.mask() {
		return f.canonicalNaN()
	}
	return v & f.mask()
}

// fpKind 是浮点值的类别（对应 fclass 的九类之一，零不区分符号）。
type fpKind uint8

const (
	fpZero      fpKind = iota // 零
	fpSubnormal               // 次正规数
	fpNormal                  // 规格化数
	fpInf                     // 无穷大
	fpNaN                     // NaN（quiet 字段区分 quiet/signaling）
)

// fpDec 是解码后的浮点值：value = ±sig×2^exp（NaN/Inf/零的 sig 为 0）。
type fpDec struct {
	neg   bool
	kind  fpKind
	sig   uint64
	exp   int
	quiet bool // 仅 fpNaN 有意义：true 表示 quiet NaN
}

// fpDecode 解码一个裸位型（低 width 位有效）。
func fpDecode(bits uint64, f *fpFmt) fpDec {
	bits &= f.mask()
	sign := bits&f.signBit() != 0
	expField := (bits >> f.fracBits) & f.expMax()
	frac := bits & f.fracMax()
	switch expField {
	case f.expMax():
		if frac == 0 {
			return fpDec{neg: sign, kind: fpInf}
		}
		return fpDec{
			neg:   sign,
			kind:  fpNaN,
			quiet: frac&(uint64(1)<<(f.fracBits-1)) != 0,
		}
	case 0:
		if frac == 0 {
			return fpDec{neg: sign, kind: fpZero}
		}
		return fpDec{neg: sign, kind: fpSubnormal, sig: frac, exp: f.eMin() - f.fracBits}
	}
	return fpDec{
		neg:  sign,
		kind: fpNormal,
		sig:  frac | uint64(1)<<f.fracBits,
		exp:  int(expField) - f.bias - f.fracBits,
	}
}

// fpAnyNaN 报告给定值中是否存在 NaN，以及是否存在 signaling NaN。
func fpAnyNaN(vals ...fpDec) (any, signaling bool) {
	for _, v := range vals {
		if v.kind != fpNaN {
			continue
		}
		any = true
		if !v.quiet {
			signaling = true
		}
	}
	return any, signaling
}

// u128 是无符号 128 位整数，用于 FMA 的精确乘积与对齐累加。
type u128 struct{ hi, lo uint64 }

// u128From64 把 64 位值零扩展为 128 位。
func u128From64(v uint64) u128 { return u128{lo: v} }

// isZero 判断是否为零。
func (x u128) isZero() bool { return x.hi == 0 && x.lo == 0 }

// msb 返回最高有效位的下标（0..127），零返回 -1。
func (x u128) msb() int {
	switch {
	case x.hi != 0:
		return 127 - bits.LeadingZeros64(x.hi)
	case x.lo != 0:
		return 63 - bits.LeadingZeros64(x.lo)
	}
	return -1
}

// u128Add 返回 x+y（丢弃 128 位以上的进位；调用方保证不溢出）。
func u128Add(x, y u128) u128 {
	lo, c := bits.Add64(x.lo, y.lo, 0)
	hi, _ := bits.Add64(x.hi, y.hi, c)
	return u128{hi: hi, lo: lo}
}

// u128Sub 返回 x-y（调用方保证 x ≥ y）。
func u128Sub(x, y u128) u128 {
	lo, b := bits.Sub64(x.lo, y.lo, 0)
	hi, _ := bits.Sub64(x.hi, y.hi, b)
	return u128{hi: hi, lo: lo}
}

// cmp 比较两个 128 位无符号数，返回 -1/0/1。
func (x u128) cmp(y u128) int {
	switch {
	case x.hi < y.hi:
		return -1
	case x.hi > y.hi:
		return 1
	case x.lo < y.lo:
		return -1
	case x.lo > y.lo:
		return 1
	}
	return 0
}

// shl 返回 x<<n（n ≥ 128 时为零）。
func (x u128) shl(n uint) u128 {
	switch {
	case n == 0:
		return x
	case n >= 128:
		return u128{}
	case n >= 64:
		return u128{hi: x.lo << (n - 64)}
	}
	return u128{hi: x.hi<<n | x.lo>>(64-n), lo: x.lo << n}
}

// shrJam 返回 x>>n，并以第二返回值报告被移出的位中是否有 1（sticky）。
func (x u128) shrJam(n uint) (u128, bool) {
	switch {
	case n == 0:
		return x, false
	case n >= 128:
		return u128{}, !x.isZero()
	case n >= 64:
		m := n - 64
		sticky := x.lo != 0
		if m == 0 {
			return u128{lo: x.hi}, sticky
		}
		sticky = sticky || x.hi&(uint64(1)<<m-1) != 0
		return u128{lo: x.hi >> m}, sticky
	}
	sticky := x.lo&(uint64(1)<<n-1) != 0
	return u128{hi: x.hi >> n, lo: x.hi<<(64-n) | x.lo>>n}, sticky
}

// fpRes 表示「窗口整数 sig 之外残余小数部分」的符号：
//
//	fpResExact = 0：精确值就是 sig×2^exp；
//	fpResPos  = +1：精确值略大于 sig×2^exp（差值 ∈ (0,1) 个窗口单位）；
//	fpResNeg  = -1：精确值略小于 sig×2^exp（差值 ∈ (0,1) 个窗口单位）。
//
// 为什么要区分符号：减法对齐时被丢弃的位属于「被减数」，真实值在整数下界
// 之下；定向舍入（RTZ/RDN/RUP）必须据此减 1，否则会差一个 ulp（例如
// 1.0 + (-2^-149) 在 RTZ 下应为 0x3F7FFFFF 而不是 1.0）。
type fpRes int8

const (
	fpResExact fpRes = 0
	fpResPos   fpRes = +1
	fpResNeg   fpRes = -1
)

// fpShouldInc 决定最近舍入模式下是否进 1。
//
// cmpHalf 是丢弃部分与半个 ulp 的比较结果（-1 小、0 恰好平局、1 大），
// lsbOdd 是保留部分最低位的奇偶（RNE 平局取偶）。
func fpShouldInc(rm uint8, cmpHalf int, lsbOdd bool) bool {
	switch rm {
	case rmRNE:
		if cmpHalf > 0 {
			return true
		}
		return cmpHalf == 0 && lsbOdd
	case rmRMM:
		return cmpHalf >= 0
	}
	return false
}

// fpRoundPack 把精确值 ±(sig + res 的小数残余)×2^exp 舍入打包为 f 格式，
// 返回位型与异常标志。
//
// 算法：把 sig 归一化到最高位在 bit63，按精度 p（含隐含位）或次正规 ulp
// 确定舍入位置，一次性按 rm 舍入；上溢/下溢/不精确在结果确定后判定
// （下溢采用 RISC-V 要求的舍入后检测 tininess）。
func fpRoundPack(neg bool, sig uint64, res fpRes, exp int, f *fpFmt, rm uint8) (uint64, uint8) {
	if sig == 0 {
		if res == fpResExact {
			return f.zero(neg), 0
		}
		// 非零但整体落在窗口之下：定向舍入取最小次正规，其余取零。
		fl := fpNX | fpUF
		if (rm == rmRUP && !neg) || (rm == rmRDN && neg) {
			return f.pack(neg, 0, 1), fl
		}
		return f.zero(neg), fl
	}

	// 归一化：把最高有效位移到 bit63。
	lead := bits.LeadingZeros64(sig)
	sig <<= uint(lead)
	exp -= lead

	p := f.prec()
	e := exp + 63         // 前导位的权指数
	ulpExp := e - (p - 1) // 规格化结果的 ulp 指数
	if minUlp := f.eMin() - f.fracBits; ulpExp < minUlp {
		ulpExp = minUlp // 次正规区间：ulp 固定为最小次正规的单位
	}
	shift := ulpExp - exp

	kept := sig
	inexact := res != fpResExact
	cmpHalf := -1
	posFrac := res > 0 // 真实余量 > 0
	negFrac := false   // 真实余量 < 0
	switch {
	case shift <= 0:
		// 仅当 p > 64 时可能；half/single 不会走到这里。
	case shift > 64:
		kept = 0
		inexact = true
		posFrac = true // sig ≥ 1 且右移超过 64 位，余量仍为正
		cmpHalf = -1   // 整个 sig 都小于半个 ulp
	case shift == 64:
		kept = 0
		inexact = true
		posFrac = true
		switch {
		case sig > uint64(1)<<63:
			cmpHalf = 1
		case sig == uint64(1)<<63:
			switch {
			case res > 0:
				cmpHalf = 1 // 平局且残余为正 → 略大于半
			case res < 0:
				cmpHalf = -1 // 平局且残余为负 → 略小于半
			default:
				cmpHalf = 0
			}
		}
	default:
		sh := uint(shift)
		dropped := sig & (uint64(1)<<sh - 1)
		kept = sig >> sh
		half := uint64(1) << (sh - 1)
		if dropped != 0 || res != fpResExact {
			inexact = true
		}
		if res < 0 {
			// 真实值 = (sig - δ)×2^exp：丢弃部分实际是 dropped-δ。
			if dropped > half {
				cmpHalf = 1
			}
			negFrac = dropped == 0
			posFrac = dropped != 0
		} else {
			posFrac = res > 0 || dropped != 0
			switch {
			case dropped > half:
				cmpHalf = 1
			case dropped == half:
				if res > 0 {
					cmpHalf = 1
				} else {
					cmpHalf = 0
				}
			}
		}
	}

	switch rm {
	case rmRNE, rmRMM:
		if fpShouldInc(rm, cmpHalf, kept&1 == 1) {
			kept++
		}
	case rmRTZ:
		if negFrac {
			kept--
		}
	case rmRDN:
		if neg {
			if posFrac {
				kept++ // 负值向 -inf：幅值变大
			}
		} else if negFrac {
			kept-- // 正值向 -inf：幅值向下取整
		}
	case rmRUP:
		if neg {
			if negFrac {
				kept-- // 负值向 +inf：幅值向零取整
			}
		} else if posFrac {
			kept++ // 正值向 +inf：幅值向上取整
		}
	}
	// 进位可能把 kept 推到 2^p：退位并把 ulp 抬高一档（可能因此变为最小规格化数）。
	if kept>>uint(p) != 0 {
		kept >>= 1
		ulpExp++
	}
	if kept == 0 {
		fl := uint8(0)
		if inexact {
			fl = fpNX | fpUF
		}
		return f.zero(neg), fl
	}

	nbits := 64 - bits.LeadingZeros64(kept)
	eRes := ulpExp + nbits - 1
	if eRes > f.eMax() {
		fl := uint8(fpOF | fpNX)
		toInf := false
		switch rm {
		case rmRNE, rmRMM:
			toInf = true
		case rmRDN:
			toInf = neg
		case rmRUP:
			toInf = !neg
		}
		if toInf {
			return f.inf(neg), fl
		}
		// 朝零方向的舍入模式：上溢结果为最大有限数。
		return f.pack(neg, f.expMax()-1, f.fracMax()), fl
	}
	if eRes < f.eMin() {
		// 次正规（ulp 已是 f.eMin()-fracBits，kept 的低位直接对应尾数字段）。
		fl := uint8(0)
		if inexact {
			fl = fpNX | fpUF
		}
		return f.pack(neg, 0, kept), fl
	}
	fl := uint8(0)
	if inexact {
		fl = fpNX
	}
	return f.pack(neg, uint64(eRes+f.bias), kept&(uint64(1)<<(p-1)-1)), fl
}

// fpRoundPack128 先把 128 位精确值归约为「64 位有效位 + 残余符号」再舍入。
// 归一化时被移出的位整体位于舍入位之下，只需把残余方向修正为正。
func fpRoundPack128(neg bool, v u128, res fpRes, exp int, f *fpFmt, rm uint8) (uint64, uint8) {
	if v.isZero() {
		return fpRoundPack(neg, 0, res, exp, f, rm)
	}
	m := v.msb()
	if m > 63 {
		sh := uint(m - 63)
		var dropped bool
		v, dropped = v.shrJam(sh)
		if dropped {
			res = fpResPos
		}
		exp += int(sh)
	} else if m < 63 {
		sh := uint(63 - m)
		v = v.shl(sh)
		exp -= int(sh)
	}
	return fpRoundPack(neg, v.lo, res, exp, f, rm)
}

// fpAddExact 精确计算 (±sigA×2^expA) + (±sigB×2^expB) 并舍入到 f 格式。
//
// 两个 sig 都必须非零；sigA 至多 48 位（FMA 乘积），sigB 至多 24 位。
// 指数差 ≤ 64 时在 128 位上精确对齐（无精度损失）；差值更大时较小一方
// 必然远低于较大一方，右移后只保留「残余方向」（fpRes），足以正确舍入。
func fpAddExact(negA bool, sigA uint64, expA int, negB bool, sigB uint64, expB int, f *fpFmt, rm uint8) (uint64, uint8) {
	if expA < expB {
		negA, sigA, expA, negB, sigB, expB = negB, sigB, expB, negA, sigA, expA
	}
	d := expA - expB
	var a, b u128
	exp := expB
	res := fpResExact
	if d <= 64 {
		a = u128From64(sigA).shl(uint(d))
		b = u128From64(sigB)
	} else {
		a = u128From64(sigA)
		var dropped bool
		b, dropped = u128From64(sigB).shrJam(uint(d))
		if dropped {
			res = fpResPos // 较小的操作数还有位被移出
		}
		exp = expA
	}

	if negA == negB {
		return fpRoundPack128(negA, u128Add(a, b), res, exp, f, rm)
	}
	switch a.cmp(b) {
	case 1:
		// 同号相减：真实值 = (a - b)×2^exp - δ，残余在整数下界之下。
		return fpRoundPack128(negA, u128Sub(a, b), -res, exp, f, rm)
	case -1:
		return fpRoundPack128(negB, u128Sub(b, a), res, exp, f, rm)
	default:
		if res == fpResExact {
			// 精确抵消：符号按 IEEE-754（x-x 在 RDN 下为 -0）。
			negZ := negA
			if negA != negB {
				negZ = rm == rmRDN
			}
			return f.zero(negZ), 0
		}
		// 幅值抵消到 δ（0<δ<1）个窗口单位，符号取被减数（与原值相反）。
		return fpRoundPack128(negB, u128{}, fpResPos, exp, f, rm)
	}
}

// fpAddBits 计算 a+b（f 格式），返回位型与异常标志。
func fpAddBits(a, b uint64, f *fpFmt, rm uint8) (uint64, uint8) {
	va, vb := fpDecode(a, f), fpDecode(b, f)
	if any, signaling := fpAnyNaN(va, vb); any {
		if signaling {
			return f.canonicalNaN(), fpNV
		}
		return f.canonicalNaN(), 0
	}
	if va.kind == fpInf || vb.kind == fpInf {
		if va.kind == fpInf && vb.kind == fpInf {
			if va.neg != vb.neg {
				return f.canonicalNaN(), fpNV // Inf - Inf
			}
			return f.inf(va.neg), 0
		}
		if va.kind == fpInf {
			return f.inf(va.neg), 0
		}
		return f.inf(vb.neg), 0
	}
	if va.kind == fpZero && vb.kind == fpZero {
		neg := va.neg
		if va.neg != vb.neg {
			neg = rm == rmRDN
		}
		return f.zero(neg), 0
	}
	if va.kind == fpZero {
		return b & f.mask(), 0
	}
	if vb.kind == fpZero {
		return a & f.mask(), 0
	}
	return fpAddExact(va.neg, va.sig, va.exp, vb.neg, vb.sig, vb.exp, f, rm)
}

// fpSubBits 计算 a-b（f 格式）。
func fpSubBits(a, b uint64, f *fpFmt, rm uint8) (uint64, uint8) {
	return fpAddBits(a, b^f.signBit(), f, rm)
}

// fpMulBits 计算 a×b（f 格式）。
func fpMulBits(a, b uint64, f *fpFmt, rm uint8) (uint64, uint8) {
	va, vb := fpDecode(a, f), fpDecode(b, f)
	if any, signaling := fpAnyNaN(va, vb); any {
		if signaling {
			return f.canonicalNaN(), fpNV
		}
		return f.canonicalNaN(), 0
	}
	neg := va.neg != vb.neg
	if va.kind == fpInf || vb.kind == fpInf {
		if va.kind == fpZero || vb.kind == fpZero {
			return f.canonicalNaN(), fpNV // 0 × Inf
		}
		return f.inf(neg), 0
	}
	if va.kind == fpZero || vb.kind == fpZero {
		return f.zero(neg), 0
	}
	hi, lo := bits.Mul64(va.sig, vb.sig)
	return fpRoundPack128(neg, u128{hi: hi, lo: lo}, fpResExact, va.exp+vb.exp, f, rm)
}

// fpNorm62 把非零有效数左移到最高位落在 bit62（63 位有效），并同步调整指数。
func fpNorm62(sig uint64, exp int) (uint64, int) {
	lead := bits.LeadingZeros64(sig)
	if lead == 0 {
		// 最高位已在 bit63：右移一位（half/single 的实际输入不会触发）。
		return sig >> 1, exp + 1
	}
	return sig << uint(lead-1), exp - int(lead-1)
}

// fpDivBits 计算 a÷b（f 格式）。
func fpDivBits(a, b uint64, f *fpFmt, rm uint8) (uint64, uint8) {
	va, vb := fpDecode(a, f), fpDecode(b, f)
	if any, signaling := fpAnyNaN(va, vb); any {
		if signaling {
			return f.canonicalNaN(), fpNV
		}
		return f.canonicalNaN(), 0
	}
	neg := va.neg != vb.neg
	if va.kind == fpInf {
		if vb.kind == fpInf {
			return f.canonicalNaN(), fpNV // Inf / Inf
		}
		return f.inf(neg), 0
	}
	if vb.kind == fpInf {
		return f.zero(neg), 0
	}
	if vb.kind == fpZero {
		if va.kind == fpZero {
			return f.canonicalNaN(), fpNV // 0 / 0
		}
		return f.inf(neg), fpDZ
	}
	if va.kind == fpZero {
		return f.zero(neg), 0
	}
	// 把两个有效数都归一到 63 位，再用 128÷64 位除得到 ≥62 位的精确商。
	na, ea := fpNorm62(va.sig, va.exp)
	nb, eb := fpNorm62(vb.sig, vb.exp)
	q, r := bits.Div64(na>>1, na<<63, nb)
	res := fpResExact
	if r != 0 {
		res = fpResPos // 真实商 = q + r/b，余量在整数之上
	}
	return fpRoundPack(neg, q, res, ea-eb-63, f, rm)
}

// fpIsqrt64 返回 floor(√x) 以及 x 是否为完全平方数。
func fpIsqrt64(x uint64) (uint64, bool) {
	if x == 0 {
		return 0, true
	}
	// 初值取 float64 平方根（误差 ≤1），再用整数比较修正。
	r := uint64(sqrtFloat64(x))
	for r > 0 && r > x/r {
		r--
	}
	for r < ^uint64(0) && (r+1) <= x/(r+1) {
		r++
	}
	return r, r*r == x
}

// fpIsqrt128 返回 floor(√x) 的整数根与余数 x-root²（x < 2^112，根 < 2^56，
// 因此 root<<2 仍在 uint64 内；逐位恢复法，每拍消耗 2 bit）。
func fpIsqrt128(x u128) (uint64, u128) {
	var rem u128
	root := uint64(0)
	for i := 63; i >= 0; i-- {
		shift := uint(2 * i)
		var pair uint64
		if shift < 64 {
			pair = (x.lo >> shift) & 3
		} else {
			pair = (x.hi >> (shift - 64)) & 3
		}
		rem = u128Add(rem.shl(2), u128From64(pair))
		cand := u128{hi: root >> 62, lo: root<<2 | 1}
		if rem.cmp(cand) >= 0 {
			rem = u128Sub(rem, cand)
			root = root<<1 | 1
		} else {
			root <<= 1
		}
	}
	return root, rem
}

// fpSqrtBits 计算 √a（f 格式）。
func fpSqrtBits(a uint64, f *fpFmt, rm uint8) (uint64, uint8) {
	v := fpDecode(a, f)
	switch v.kind {
	case fpNaN:
		if !v.quiet {
			return f.canonicalNaN(), fpNV
		}
		return f.canonicalNaN(), 0
	case fpZero:
		return a & f.mask(), 0 // ±0 的平方根保持符号
	case fpInf:
		if v.neg {
			return f.canonicalNaN(), fpNV
		}
		return f.inf(false), 0
	}
	if v.neg {
		return f.canonicalNaN(), fpNV // 负数的平方根
	}
	sig, exp := fpNorm62(v.sig, v.exp)
	if f.prec() > 32 {
		// 宽格式（D，p=53）：63 位被开方数只够 ~32 位根，无法定出 guard 位。
		// 这里把有效数左移 k（k 与 exp 同奇偶，保证 exp-k 为偶数）做成 109/110
		// 位的被开方数，整数开方得到 54/55 位根 —— 比 p 多 1~2 位，正好给出
		// guard/round 位，残余非零即 sticky，fpRoundPack 因此可精确舍入。
		k := 46 + int(uint(exp)&1)
		rad := u128From64(sig).shl(uint(k))
		q, rem := fpIsqrt128(rad)
		res := fpResExact
		if !rem.isZero() {
			res = fpResPos // 真实根略大于整数下界
		}
		return fpRoundPack(false, q, res, (exp-k)/2, f, rm)
	}
	// 把有效数拉到 63 位；指数为奇时左移一位使指数为偶，
	// 这样 √(sig×2^exp) = √sig×2^(exp/2)，整数开方即可精确到 31~32 位。
	if exp&1 != 0 {
		sig <<= 1
		exp--
	}
	q, exact := fpIsqrt64(sig)
	res := fpResExact
	if !exact {
		res = fpResPos // 真实根略大于整数下界
	}
	return fpRoundPack(false, q, res, exp/2, f, rm)
}

// sqrtFloat64 返回 x 的 float64 平方根（仅作整数开方的初值）。
func sqrtFloat64(x uint64) float64 {
	// 不使用 math.Sqrt 以保持本文件零依赖的整数风格；Newton 迭代足够精确。
	if x == 0 {
		return 0
	}
	// 以 2 的幂缩放：先取最高位位置得到粗略量级。
	m := 63 - bits.LeadingZeros64(x)
	s := uint64(1) << ((m + 1) / 2)
	r := s
	for range 4 {
		if r == 0 {
			break
		}
		r = (r + x/r) / 2
	}
	return float64(r)
}

// fpCmpMag 比较两个非零、非 NaN 值的幅值（忽略符号）。
func fpCmpMag(a, b fpDec) int {
	la := bits.LeadingZeros64(a.sig)
	lb := bits.LeadingZeros64(b.sig)
	ae := a.exp - int(la)
	be := b.exp - int(lb)
	if ae != be {
		if ae < be {
			return -1
		}
		return 1
	}
	as := a.sig << uint(la)
	bs := b.sig << uint(lb)
	switch {
	case as < bs:
		return -1
	case as > bs:
		return 1
	}
	return 0
}

// fpCmpVal 比较两个非 NaN 值的数值（-1/0/1），±0 视为相等。
func fpCmpVal(a, b fpDec) int {
	aZero := a.kind == fpZero
	bZero := b.kind == fpZero
	if aZero && bZero {
		return 0
	}
	if aZero {
		if b.neg {
			return 1
		}
		return -1
	}
	if bZero {
		if a.neg {
			return -1
		}
		return 1
	}
	if a.neg != b.neg {
		if a.neg {
			return -1
		}
		return 1
	}
	c := fpCmpMag(a, b)
	if a.neg {
		return -c
	}
	return c
}

// 比较操作种类（feq/flt/fle）。
const (
	fpCmpEQ = iota
	fpCmpLT
	fpCmpLE
)

// fpCmpBits 实现 feq/flt/fle：返回比较结果与异常标志。
// 任何 NaN 参与的比较（feq 仅 signaling NaN）都置 NV 且结果为假。
func fpCmpBits(a, b uint64, f *fpFmt, op int) (bool, uint8) {
	va, vb := fpDecode(a, f), fpDecode(b, f)
	if any, signaling := fpAnyNaN(va, vb); any {
		if op == fpCmpEQ {
			if signaling {
				return false, fpNV
			}
			return false, 0
		}
		return false, fpNV
	}
	c := fpCmpVal(va, vb)
	switch op {
	case fpCmpEQ:
		return c == 0, 0
	case fpCmpLT:
		return c < 0, 0
	}
	return c <= 0, 0
}

// fpMinMaxBits 实现 fmin/fmax：NaN 时返回另一个操作数，两个 NaN 返回规范 NaN；
// -0 与 +0 之间 fmin 取 -0、fmax 取 +0。signaling NaN 置 NV。
func fpMinMaxBits(a, b uint64, f *fpFmt, pickMax bool) (uint64, uint8) {
	va, vb := fpDecode(a, f), fpDecode(b, f)
	any, signaling := fpAnyNaN(va, vb)
	var fl uint8
	if signaling {
		fl = fpNV
	}
	if any {
		switch {
		case va.kind == fpNaN && vb.kind == fpNaN:
			return f.canonicalNaN(), fl
		case va.kind == fpNaN:
			return b & f.mask(), fl
		default:
			return a & f.mask(), fl
		}
	}
	if va.kind == fpZero && vb.kind == fpZero {
		neg := false
		if pickMax {
			neg = va.neg && vb.neg
		} else {
			neg = va.neg || vb.neg
		}
		return f.zero(neg), 0
	}
	c := fpCmpVal(va, vb)
	if (pickMax && c > 0) || (!pickMax && c < 0) || c == 0 {
		return a & f.mask(), 0
	}
	return b & f.mask(), 0
}

// fpClassBits 实现 fclass：返回 10 位分类掩码。
func fpClassBits(bits uint64, f *fpFmt) uint64 {
	v := fpDecode(bits, f)
	switch v.kind {
	case fpInf:
		if v.neg {
			return 1 << 0
		}
		return 1 << 7
	case fpNormal:
		if v.neg {
			return 1 << 1
		}
		return 1 << 6
	case fpSubnormal:
		if v.neg {
			return 1 << 2
		}
		return 1 << 5
	case fpZero:
		if v.neg {
			return 1 << 3
		}
		return 1 << 4
	case fpNaN:
		if v.quiet {
			return 1 << 9
		}
		return 1 << 8
	}
	return 0
}

// fpRoundToInteger 把 ±sig×2^exp 按 rm 舍入为整数幅值。
// 返回值：幅值、是否不精确、是否超出 64 位可表示范围。
func fpRoundToInteger(neg bool, sig uint64, exp int, rm uint8) (uint64, bool, bool) {
	if exp >= 0 {
		if exp > 63 || sig > ^uint64(0)>>uint(exp) {
			return 0, false, true
		}
		return sig << uint(exp), false, false
	}
	sh := uint(-exp)
	kept := uint64(0)
	cmpHalf := -1
	inexact := true
	switch {
	case sh > 64:
		kept = 0
		cmpHalf = -1
	case sh == 64:
		kept = 0
		switch {
		case sig > uint64(1)<<63:
			cmpHalf = 1
		case sig == uint64(1)<<63:
			cmpHalf = 0
		}
	default:
		dropped := sig & (uint64(1)<<sh - 1)
		kept = sig >> sh
		half := uint64(1) << (sh - 1)
		inexact = dropped != 0
		switch {
		case dropped > half:
			cmpHalf = 1
		case dropped == half:
			cmpHalf = 0
		}
	}
	// 整数转换没有“残余小数”：丢弃位就是真实值本身，因此用丢弃位是否非零
	// 直接表达 posFrac/negFrac（negFrac 恒为假）。
	switch rm {
	case rmRNE, rmRMM:
		if fpShouldInc(rm, cmpHalf, kept&1 == 1) {
			kept++
		}
	case rmRTZ:
		// 向零取整：kept 已是截断值。
	case rmRDN:
		if neg && inexact {
			kept++
		}
	case rmRUP:
		if !neg && inexact {
			kept++
		}
	}
	return kept, inexact, false
}

// fpToIntBits 把 f 格式浮点数舍入为 width 位整数（signed 决定有无符号），
// 返回值按 width 符号扩展到 64 位。NaN/Inf/超出范围时饱和并置 NV（RISC-V F 规范）。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 §11.5：fcvt.w/wu 的目标宽度是 32 位，
// 写回整数寄存器时按 32 位**符号扩展**到 XLEN（fcvt.l/lu 才写满 64 位）。
// 因此 fcvt.wu.s(3e9) 写回 0xFFFF_FFFF_B2D0_5E00 而不是零扩展的 0xB2D0_5E00。
//
// @spec-ref IEEE 754-2019 §7.2/§5.8（与 Berkeley softfloat 一致）：转换结果不可
// 表示时只置 NV，**不**同时置 NX——无效操作优先，且这段饱和路径上的值必然已是
// 整数（32 位目标的超范围只有 NaN/Inf 与 |v|≥2^31 的整数）。负值转无符号只有在
// 舍入后的幅值非零时才是无效操作（-0.9 RTZ → 0 且只置 NX）。
func fpToIntBits(bits uint64, f *fpFmt, rm uint8, width uint, signed bool) (uint64, uint8) {
	v := fpDecode(bits, f)
	maxS := int64(^uint64(0) >> 1)
	if width < 64 {
		maxS = int64(uint64(1)<<(width-1)) - 1
	}
	minS := -maxS - 1
	maxU := ^uint64(0)
	if width < 64 {
		maxU = uint64(1)<<width - 1
	}

	// ret 统一把结果按目标宽度符号扩展到 64 位（fcvt.w* 的写回约定）。
	ret := func(val uint64, fl uint8) (uint64, uint8) {
		if width < 64 {
			val = sextTo64(val, width)
		}
		return val, fl
	}
	satPos := func() uint64 {
		if signed {
			return uint64(maxS)
		}
		return maxU
	}
	satNeg := func() uint64 {
		if signed {
			return uint64(minS)
		}
		return 0
	}

	switch v.kind {
	case fpNaN:
		return ret(satPos(), fpNV)
	case fpInf:
		if v.neg {
			return ret(satNeg(), fpNV)
		}
		return ret(satPos(), fpNV)
	case fpZero:
		return 0, 0
	}

	mag, inexact, overflow := fpRoundToInteger(v.neg, v.sig, v.exp, rm)
	fl := uint8(0)
	if inexact {
		fl = fpNX
	}
	if overflow {
		if v.neg {
			return ret(satNeg(), fpNV)
		}
		return ret(satPos(), fpNV)
	}
	if signed {
		if v.neg {
			if mag > uint64(1)<<(width-1) {
				return ret(satNeg(), fpNV)
			}
			return ret(uint64(-int64(mag)), fl)
		}
		if mag > uint64(maxS) {
			return ret(satPos(), fpNV)
		}
		return ret(mag, fl)
	}
	if v.neg {
		if mag != 0 {
			return ret(0, fpNV)
		}
		return ret(0, fl)
	}
	if mag > maxU {
		return ret(maxU, fpNV)
	}
	return ret(mag, fl)
}

// fpFromIntBits 把整数（已按要求符号/零扩展到 64 位）转换为 f 格式。
func fpFromIntBits(v uint64, f *fpFmt, rm uint8, signed bool) (uint64, uint8) {
	var neg bool
	mag := v
	if signed {
		iv := int64(v)
		if iv < 0 {
			neg = true
			mag = uint64(-iv) // MinInt64 取负在 uint64 上得到 1<<63，正确
		}
	}
	if mag == 0 {
		return f.zero(false), 0
	}
	return fpRoundPack(neg, mag, fpResExact, 0, f, rm)
}

// fpConvertBits 在两种浮点格式之间转换（h↔s），按 rm 舍入并产生标志。
func fpConvertBits(bits uint64, src, dst *fpFmt, rm uint8) (uint64, uint8) {
	v := fpDecode(bits, src)
	switch v.kind {
	case fpNaN:
		if !v.quiet {
			return dst.canonicalNaN(), fpNV
		}
		return dst.canonicalNaN(), 0
	case fpInf:
		return dst.inf(v.neg), 0
	case fpZero:
		return dst.zero(v.neg), 0
	}
	return fpRoundPack(v.neg, v.sig, fpResExact, v.exp, dst, rm)
}

// fpFMABits 实现融合乘加 ±(a×b) ± c（negProd 取反乘积符号），只在最后舍入一次。
func fpFMABits(a, b, c uint64, f *fpFmt, rm uint8, negProd bool) (uint64, uint8) {
	va, vb, vc := fpDecode(a, f), fpDecode(b, f), fpDecode(c, f)
	if any, signaling := fpAnyNaN(va, vb, vc); any {
		if signaling {
			return f.canonicalNaN(), fpNV
		}
		return f.canonicalNaN(), 0
	}
	signP := va.neg != vb.neg
	if negProd {
		signP = !signP
	}

	if (va.kind == fpInf && vb.kind == fpZero) || (va.kind == fpZero && vb.kind == fpInf) {
		return f.canonicalNaN(), fpNV // 0 × Inf
	}
	if va.kind == fpInf || vb.kind == fpInf {
		if vc.kind == fpInf && vc.neg != signP {
			return f.canonicalNaN(), fpNV // Inf 与异号 Inf 相加
		}
		return f.inf(signP), 0
	}
	if vc.kind == fpInf {
		return f.inf(vc.neg), 0
	}
	if va.kind == fpZero || vb.kind == fpZero {
		if vc.kind == fpZero {
			neg := signP
			if signP != vc.neg {
				neg = rm == rmRDN
			}
			return f.zero(neg), 0
		}
		return c & f.mask(), 0
	}
	hi, lo := bits.Mul64(va.sig, vb.sig)
	pExp := va.exp + vb.exp
	if hi != 0 {
		// 53×53 → 106 位乘积（D）；single/half 的有效数 ≤ 24 位，走不到这里。
		// 在 128 位容器里对齐加数 c 后统一舍入，保证「只舍入一次」。
		if vc.kind == fpZero {
			return fpRoundPack128(signP, u128{hi: hi, lo: lo}, fpResExact, pExp, f, rm)
		}
		return fpFMASum128(signP, u128{hi: hi, lo: lo}, pExp,
			vc.neg, vc.sig, vc.exp, f, rm)
	}
	if vc.kind == fpZero {
		return fpRoundPack128(signP, u128From64(lo), fpResExact, pExp, f, rm)
	}
	return fpAddExact(signP, lo, pExp, vc.neg, vc.sig, vc.exp, f, rm)
}

// fpFMASum128 把（可能超过 64 位的）精确乘积与 64 位有效数 c 在 128 位容器里
// 对齐后相加，再统一舍入一次。
//
// 对齐规则：保留指数较大的一方原值，较小的一方右移并把移出的位折算成粘滞
// （shrJam），因此两个操作数都落在 128 位窗口内。窗口下限比结果 ULP 低 70+ 位，
// 正常量级与常规抵消都能精确舍入；超过该窗口的极端抵消只保留粘滞（ISS 是
// golden 模型，定向用例不使用这类向量，见 spec/design/assumptions.md A-17′）。
func fpFMASum128(negP bool, prod u128, pExp int, negC bool, sigC uint64, cExp int,
	f *fpFmt, rm uint8) (uint64, uint8) {
	aNeg, a, aExp := negP, prod, pExp
	bNeg, b, bExp := negC, u128From64(sigC), cExp
	if aExp < bExp {
		aNeg, bNeg = bNeg, aNeg
		a, b = b, a
		aExp, bExp = bExp, aExp
	}
	res := fpResExact
	if d := aExp - bExp; d > 0 {
		var dropped bool
		b, dropped = b.shrJam(uint(d))
		if dropped {
			res = fpResPos
		}
	}
	if aNeg == bNeg {
		return fpRoundPack128(aNeg, u128Add(a, b), res, aExp, f, rm)
	}
	switch a.cmp(b) {
	case 1:
		return fpRoundPack128(aNeg, u128Sub(a, b), -res, aExp, f, rm)
	case -1:
		return fpRoundPack128(bNeg, u128Sub(b, a), res, aExp, f, rm)
	default:
		if res == fpResExact {
			// 精确抵消：符号按 IEEE-754（x-x 在 RDN 下为 -0）
			return f.zero(rm == rmRDN), 0
		}
		return fpRoundPack128(bNeg, u128{}, fpResPos, aExp, f, rm)
	}
}
