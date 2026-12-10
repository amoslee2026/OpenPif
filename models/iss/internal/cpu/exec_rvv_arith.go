// 本文件实现 RVV 1.0 的向量整型运算族（不依赖浮点软核的部分）：
//   - 逐元素二元运算 vv/vx/vi：vadd/vsub/vrsub、vand/vor/vxor、vsll/vsrl/vsra、
//     vmin(u)/vmax(u)、vsadd(u)/vssub(u)（带 vxsat）、vmul/vmulh(u/su)、
//     vdiv(u)/vrem(u)；
//   - 整型比较（写掩码寄存器）：vmseq/vmsne/vmslt(u)/vmsle(u)/vmsgt(u)；
//   - 掩码寄存器逻辑：vmand/vmnand/vmor/vmnor/vmxor/vmxnor/vmandn/vmorn；
//   - 搬移/构造：vmv.v.v/.x/.i、vmv.x.s、vmv.s.x、vmerge、vid.v；
//   - 整型归约：vredsum/vredmax(u)/vredmin(u)/vredand/vredor/vredxor（.vs）。
//
// 操作数顺序遵循 §11：二元运算写作 op(vs2, vs1)（即 vd = vs2 OP vs1），
// 因此 vsub 是 vs2−vs1、vrsub 是 vs1−vs2；.vx 的标量按 SEW 截断后参与运算，
// .vi 的 5 位立即数按 SEW 符号扩展。
//
// @spec-ref RVV 1.0 §11.1–§11.15；§4.2（vxsat 饱和标志）
// @agent-caution
//   - 掩码使能一律用 maskEnabled(in) 判定（bit25=0 才是 v0.t 形式）；不要用
//     isa.Insn.Vm，其字段注释与 RVV 规范的掩码方向相反，容易把掩码写反。
//   - 比较/掩码类指令的尾部（i ≥ vl）恒清零，不受 vta 支配（§11.5）。
package cpu

import (
	"math/bits"

	"openpif/iss/internal/isa"
)

// vecSrc 描述第二个操作数（vs1）的来源。
type vecSrc uint8

const (
	srcVec vecSrc = iota // vs1 是向量寄存器
	srcX                 // rs1 是标量整数寄存器（按 SEW 截断）
	srcImm               // 5 位立即数（按 SEW 符号扩展）
)

// suffix 返回该来源对应的指令名后缀。
func (s vecSrc) suffix() string {
	switch s {
	case srcX:
		return "vx"
	case srcImm:
		return "vi"
	default:
		return "vv"
	}
}

// vecBinOp 是逐元素二元运算。参数顺序为 (vs2, vs1)，返回值第二项表示是否发生
// 饱和（用于置 vxsat）。
type vecBinOp func(vs2, vs1 uint64, sew uint) (uint64, bool)

// vecCmpOp 是逐元素比较谓词（参数顺序 (vs2, vs1)），结果写入掩码寄存器。
type vecCmpOp func(vs2, vs1 uint64, sew uint) bool

// imm5 返回 .vi 形式立即数按 SEW 符号扩展后的值。
func imm5(in *isa.Insn, sew uint) uint64 {
	v := sextElem(uint64(in.Imm)&0x1f, 5)
	return uint64(v) & elemMask(sew)
}

// minSigned 返回 SEW 位宽有符号数的下界。
func minSigned(sew uint) int64 {
	if sew >= 64 {
		return -1 << 63
	}
	return -(int64(1) << (sew - 1))
}

// maxSigned 返回 SEW 位宽有符号数的上界。
func maxSigned(sew uint) int64 {
	if sew >= 64 {
		return 1<<63 - 1
	}
	return int64(1)<<(sew-1) - 1
}

// ── 逐元素二元运算的公共骨架 ────────────────────────────────────────

// vecApplyBin 执行一条逐元素二元向量指令。
func vecApplyBin(c *Core, in *isa.Insn, src vecSrc, op vecBinOp) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	sew := vs.vt.SEW
	g := c.vecGroupFor(in.Rd, sew, vs.vt)
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	s2 := c.vecGroupFor(vecVs2(in), sew, vs.vt)
	if err := c.checkVecGroup(in, s2); err != nil {
		return err
	}
	var s1 vecGroup
	var scalar uint64
	switch src {
	case srcVec:
		s1 = c.vecGroupFor(in.Rs1, sew, vs.vt)
		if err := c.checkVecGroup(in, s1); err != nil {
			return err
		}
	case srcX:
		scalar = c.X[in.Rs1&0x1f]
	case srcImm:
		scalar = imm5(in, sew)
	}
	sat := false
	for i := vs.vstart; i < vs.vl; i++ {
		y := scalar
		if src == srcVec {
			y = s1.read(i)
		}
		v, s := op(s2.read(i), y, sew)
		if s {
			sat = true
		}
		c.writeElem(in, vs, g, i, v)
	}
	if sat {
		c.V.VXSat = 1
	}
	c.fillTail(vs, g)
	vs.done(c)
	return nil
}

// vecApplyCmp 执行一条整型比较指令，结果写入掩码寄存器。
func vecApplyCmp(c *Core, in *isa.Insn, src vecSrc, cmp vecCmpOp) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	sew := vs.vt.SEW
	s2 := c.vecGroupFor(vecVs2(in), sew, vs.vt)
	if err := c.checkVecGroup(in, s2); err != nil {
		return err
	}
	var s1 vecGroup
	var scalar uint64
	switch src {
	case srcVec:
		s1 = c.vecGroupFor(in.Rs1, sew, vs.vt)
		if err := c.checkVecGroup(in, s1); err != nil {
			return err
		}
	case srcX:
		scalar = c.X[in.Rs1&0x1f]
	case srcImm:
		scalar = imm5(in, sew)
	}
	for i := vs.vstart; i < vs.vl; i++ {
		y := scalar
		if src == srcVec {
			y = s1.read(i)
		}
		c.writeMaskBit(in, vs, in.Rd, i, cmp(s2.read(i), y, sew))
	}
	c.clearMaskTail(vs, in.Rd)
	vs.done(c)
	return nil
}

// vecMap 执行一条一元逐元素指令（vd[i] = fn(i)）。
func vecMap(c *Core, in *isa.Insn, fn func(i uint64) uint64) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	g := c.vecGroupFor(in.Rd, vs.vt.SEW, vs.vt)
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	for i := vs.vstart; i < vs.vl; i++ {
		c.writeElem(in, vs, g, i, fn(i))
	}
	c.fillTail(vs, g)
	vs.done(c)
	return nil
}

// ── 算术/逻辑运算实现 ──────────────────────────────────────────────

func opAdd(x, y uint64, sew uint) (uint64, bool) { return (x + y) & elemMask(sew), false }
func opSub(x, y uint64, sew uint) (uint64, bool) { return (x - y) & elemMask(sew), false }
func opRsub(x, y uint64, sew uint) (uint64, bool) {
	return (y - x) & elemMask(sew), false
}
func opAnd(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	return x & y & m, false
}
func opOr(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	return (x | y) & m, false
}
func opXor(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	return (x ^ y) & m, false
}

func opSll(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	return ((x & m) << (y & (uint64(sew) - 1))) & m, false
}
func opSrl(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	return (x & m) >> (y & (uint64(sew) - 1)), false
}
func opSra(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	return uint64(sextElem(x, sew)>>(y&(uint64(sew)-1))) & m, false
}

func opMinS(x, y uint64, sew uint) (uint64, bool) {
	if sextElem(x, sew) <= sextElem(y, sew) {
		return x & elemMask(sew), false
	}
	return y & elemMask(sew), false
}
func opMaxS(x, y uint64, sew uint) (uint64, bool) {
	if sextElem(x, sew) >= sextElem(y, sew) {
		return x & elemMask(sew), false
	}
	return y & elemMask(sew), false
}
func opMinU(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	if x&m <= y&m {
		return x & m, false
	}
	return y & m, false
}
func opMaxU(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	if x&m >= y&m {
		return x & m, false
	}
	return y & m, false
}

// satAddU 是无符号饱和加：溢出时取全 1。
func satAddU(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	s, carry := bits.Add64(x&m, y&m, 0)
	if carry != 0 || s > m {
		return m, true
	}
	return s, false
}

// satAddS 是有符号饱和加。
func satAddS(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	sx, sy := sextElem(x, sew), sextElem(y, sew)
	if sew < 64 {
		s := sx + sy
		if s > maxSigned(sew) {
			return uint64(maxSigned(sew)) & m, true
		}
		if s < minSigned(sew) {
			return uint64(minSigned(sew)) & m, true
		}
		return uint64(s) & m, false
	}
	sum, _ := bits.Add64(x, y, 0)
	if (x>>63) == (y>>63) && (sum>>63) != (x>>63) {
		if x>>63 == 0 {
			return uint64(maxSigned(64)), true
		}
		return uint64(minSigned(64)), true
	}
	return sum, false
}

// satSubU 是无符号饱和减：下溢取 0。
func satSubU(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	a, b := x&m, y&m
	if a < b {
		return 0, true
	}
	return a - b, false
}

// satSubS 是有符号饱和减。
func satSubS(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	sx, sy := sextElem(x, sew), sextElem(y, sew)
	if sew < 64 {
		s := sx - sy
		if s > maxSigned(sew) {
			return uint64(maxSigned(sew)) & m, true
		}
		if s < minSigned(sew) {
			return uint64(minSigned(sew)) & m, true
		}
		return uint64(s) & m, false
	}
	diff, _ := bits.Sub64(x, y, 0)
	if (x>>63) != (y>>63) && (diff>>63) != (x>>63) {
		if x>>63 == 0 {
			return uint64(maxSigned(64)), true
		}
		return uint64(minSigned(64)), true
	}
	return diff, false
}

func opMul(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	return (x & m) * (y & m) & m, false
}

// mulHighU 返回无符号乘积的高 SEW 位。
func mulHighU(x, y uint64, sew uint) uint64 {
	m := elemMask(sew)
	if sew < 64 {
		return ((x & m) * (y & m) >> sew) & m
	}
	hi, _ := bits.Mul64(x, y)
	return hi
}

// mulHighS 返回有符号乘积的高 SEW 位。
func mulHighS(x, y uint64, sew uint) uint64 {
	m := elemMask(sew)
	sx, sy := sextElem(x, sew), sextElem(y, sew)
	if sew < 64 {
		return uint64(sx*sy>>sew) & m
	}
	hi, _ := bits.Mul64(uint64(sx), uint64(sy))
	if sx < 0 {
		hi -= uint64(sy)
	}
	if sy < 0 {
		hi -= uint64(sx)
	}
	return hi
}

// mulHighSU 返回「有符号 × 无符号」乘积的高 SEW 位。
func mulHighSU(x, y uint64, sew uint) uint64 {
	m := elemMask(sew)
	sx := sextElem(x, sew)
	uy := y & m
	if sew < 64 {
		return uint64(sx*int64(uy)>>sew) & m
	}
	hi, _ := bits.Mul64(uint64(sx), uy)
	if sx < 0 {
		hi -= uy
	}
	return hi
}

func opMulhu(x, y uint64, sew uint) (uint64, bool) { return mulHighU(x, y, sew), false }
func opMulh(x, y uint64, sew uint) (uint64, bool)  { return mulHighS(x, y, sew), false }
func opMulhsu(x, y uint64, sew uint) (uint64, bool) {
	return mulHighSU(x, y, sew), false
}

func opDivU(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	a, b := x&m, y&m
	if b == 0 {
		return m, false // 除零：商全 1
	}
	return a / b, false
}

func opDivS(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	sx, sy := sextElem(x, sew), sextElem(y, sew)
	if sy == 0 {
		return m, false // 除零：商全 1
	}
	if sx == minSigned(sew) && sy == -1 {
		return uint64(minSigned(sew)) & m, false // 溢出：商 = 被除数
	}
	return uint64(sx/sy) & m, false
}

func opRemU(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	a, b := x&m, y&m
	if b == 0 {
		return a, false // 除零：余数 = 被除数
	}
	return a % b, false
}

func opRemS(x, y uint64, sew uint) (uint64, bool) {
	m := elemMask(sew)
	sx, sy := sextElem(x, sew), sextElem(y, sew)
	if sy == 0 {
		return x & m, false
	}
	if sx == minSigned(sew) && sy == -1 {
		return 0, false
	}
	return uint64(sx%sy) & m, false
}

// ── 比较谓词实现 ──────────────────────────────────────────────────

func cmpEq(x, y uint64, sew uint) bool { m := elemMask(sew); return x&m == y&m }
func cmpNe(x, y uint64, sew uint) bool { return !cmpEq(x, y, sew) }
func cmpLtU(x, y uint64, sew uint) bool {
	m := elemMask(sew)
	return x&m < y&m
}
func cmpLeU(x, y uint64, sew uint) bool {
	m := elemMask(sew)
	return x&m <= y&m
}
func cmpGtU(x, y uint64, sew uint) bool {
	m := elemMask(sew)
	return x&m > y&m
}
func cmpLtS(x, y uint64, sew uint) bool { return sextElem(x, sew) < sextElem(y, sew) }
func cmpLeS(x, y uint64, sew uint) bool { return sextElem(x, sew) <= sextElem(y, sew) }
func cmpGtS(x, y uint64, sew uint) bool { return sextElem(x, sew) > sextElem(y, sew) }

// ── 掩码寄存器逻辑运算 ────────────────────────────────────────────

// vecMaskLogical 执行一条掩码寄存器逻辑运算（.mm 形式）。
func vecMaskLogical(c *Core, in *isa.Insn, op func(a, b bool) bool) error {
	u := in
	vs, err := c.vecBegin(u)
	if err != nil {
		return err
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	f := vecStateOf(c)
	dst, a, b := u.Rd&0x1f, u.Rs2&0x1f, u.Rs1&0x1f
	for i := vs.vstart; i < vs.vl; i++ {
		res := op(f.readBits(a, uint(i), 1) != 0, f.readBits(b, uint(i), 1) != 0)
		var bit uint64
		if res {
			bit = 1
		}
		f.writeBits(dst, uint(i), 1, bit)
	}
	c.clearMaskTail(vs, dst)
	vs.done(c)
	return nil
}

// ── 搬移 / 合并 / 索引 ────────────────────────────────────────────

// opMoveX 用于 vmv.v.x / vmv.v.i：所有元素取第二个操作数。
func opMoveX(_, y uint64, _ uint) (uint64, bool) { return y, false }

// execVMvXS 实现 vmv.x.s rd, vs2：取元素 0 符号扩展到 XLEN。
func execVMvXS(c *Core, in *isa.Insn) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if vs.vl == 0 || vs.vstart >= vs.vl {
		vs.done(c)
		return nil
	}
	g := c.vecGroupFor(vecVs2(in), vs.vt.SEW, vs.vt)
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	c.SetReg(in.Rd, uint64(sextElem(g.read(0), vs.vt.SEW)))
	vs.done(c)
	return nil
}

// execVMvSX 实现 vmv.s.x vd, rs1：把标量写进元素 0，其余元素保持不变。
func execVMvSX(c *Core, in *isa.Insn) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	if vs.vl == 0 || vs.vstart > 0 {
		vs.done(c)
		return nil
	}
	g := c.vecGroupFor(in.Rd, vs.vt.SEW, vs.vt)
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	g.write(0, c.X[in.Rs1&0x1f]&elemMask(vs.vt.SEW))
	vs.done(c)
	return nil
}

// execVMerge 实现 vmerge.vvm/vxm/vim：vd[i] = v0[i] ? src : vs2。
func execVMerge(c *Core, in *isa.Insn, src vecSrc) error {
	u := in
	vs, err := c.vecBegin(u)
	if err != nil {
		return err
	}
	if vs.vl == 0 {
		vs.done(c)
		return nil
	}
	sew := vs.vt.SEW
	g := c.vecGroupFor(u.Rd, sew, vs.vt)
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	s2 := c.vecGroupFor(vecVs2(u), sew, vs.vt)
	if err := c.checkVecGroup(in, s2); err != nil {
		return err
	}
	var s1 vecGroup
	var scalar uint64
	switch src {
	case srcVec:
		s1 = c.vecGroupFor(u.Rs1, sew, vs.vt)
		if err := c.checkVecGroup(in, s1); err != nil {
			return err
		}
	case srcX:
		scalar = c.X[u.Rs1&0x1f]
	case srcImm:
		scalar = imm5(u, sew)
	}
	for i := vs.vstart; i < vs.vl; i++ {
		v := s2.read(i)
		if c.VecReadMask(i) {
			if src == srcVec {
				v = s1.read(i)
			} else {
				v = scalar
			}
		}
		g.write(i, v)
	}
	c.fillTail(vs, g)
	vs.done(c)
	return nil
}

// execVid 实现 vid.v：vd[i] = i。
func execVid(c *Core, in *isa.Insn) error {
	return vecMap(c, in, func(i uint64) uint64 { return i })
}

// ── 注册 ──────────────────────────────────────────────────────────

// ── 整型归约（RVV §14.1）─────────────────────────────────────────
//
// 语义：初值 = vs1[0]；只累加「掩码允许且在 [vstart, vl) 内」的元素；
// 结果写 vd[0]；其余元素按 tail 策略（VTA）。与 RTL `openpif_vu` 的
// `vu_red_step` 逐条同口径（有符号 max/min 用 SEW 符号扩展比较）。
type vecRedOp func(acc, val uint64, sew uint) uint64

func vecReduce(c *Core, in *isa.Insn, op vecRedOp) error {
	vs, err := c.vecBegin(in)
	if err != nil {
		return err
	}
	sew := vs.vt.SEW
	g := c.vecGroupFor(in.Rd, sew, vs.vt)
	if err := c.checkVecGroup(in, g); err != nil {
		return err
	}
	s2 := c.vecGroupFor(vecVs2(in), sew, vs.vt)
	if err := c.checkVecGroup(in, s2); err != nil {
		return err
	}
	s1 := c.vecGroupFor(in.Rs1, sew, vs.vt)
	if err := c.checkVecGroup(in, s1); err != nil {
		return err
	}
	acc := s1.read(0) & elemMask(sew)
	for i := vs.vstart; i < vs.vl; i++ {
		if maskEnabled(in) && !c.VecReadMask(i) {
			continue
		}
		acc = op(acc, s2.read(i), sew)
	}
	if vs.vl > 0 {
		c.writeElem(in, vs, g, 0, acc)
	}
	c.fillTail(vs, g)
	vs.done(c)
	return nil
}

func redSum(acc, val uint64, sew uint) uint64 { return (acc + val) & elemMask(sew) }
func redAnd(acc, val uint64, sew uint) uint64 { return acc & val & elemMask(sew) }
func redOr(acc, val uint64, sew uint) uint64  { return acc | (val & elemMask(sew)) }
func redXor(acc, val uint64, sew uint) uint64 { return acc ^ (val & elemMask(sew)) }
func redMaxS(acc, val uint64, sew uint) uint64 {
	if sextElem(val, sew) > sextElem(acc, sew) {
		return val & elemMask(sew)
	}
	return acc
}
func redMinS(acc, val uint64, sew uint) uint64 {
	if sextElem(val, sew) < sextElem(acc, sew) {
		return val & elemMask(sew)
	}
	return acc
}
func redMaxU(acc, val uint64, sew uint) uint64 {
	if val&elemMask(sew) > acc {
		return val & elemMask(sew)
	}
	return acc
}
func redMinU(acc, val uint64, sew uint) uint64 {
	if val&elemMask(sew) < acc {
		return val & elemMask(sew)
	}
	return acc
}

// regVecRed 登记一条归约指令（只有 .vs 一种形式）。
func regVecRed(name string, op vecRedOp) {
	Register(name, func(c *Core, in *isa.Insn) error { return vecReduce(c, in, op) })
}

// regVecBin 按形式后缀（.vv/.vx/.vi）批量登记逐元素二元运算。
func regVecBin(base string, op vecBinOp, forms ...vecSrc) {
	for _, f := range forms {
		src, o := f, op
		Register(base+"."+src.suffix(), func(c *Core, in *isa.Insn) error {
			return vecApplyBin(c, in, src, o)
		})
	}
}

// regVecCmp 按形式后缀批量登记整型比较指令。
func regVecCmp(base string, cmp vecCmpOp, forms ...vecSrc) {
	for _, f := range forms {
		src, o := f, cmp
		Register(base+"."+src.suffix(), func(c *Core, in *isa.Insn) error {
			return vecApplyCmp(c, in, src, o)
		})
	}
}

func init() {
	// 算术 / 逻辑 / 移位
	regVecBin("vadd", opAdd, srcVec, srcX, srcImm)
	regVecBin("vsub", opSub, srcVec, srcX)
	regVecBin("vrsub", opRsub, srcX, srcImm)
	regVecBin("vand", opAnd, srcVec, srcX, srcImm)
	regVecBin("vor", opOr, srcVec, srcX, srcImm)
	regVecBin("vxor", opXor, srcVec, srcX, srcImm)
	regVecBin("vsll", opSll, srcVec, srcX, srcImm)
	regVecBin("vsrl", opSrl, srcVec, srcX, srcImm)
	regVecBin("vsra", opSra, srcVec, srcX, srcImm)
	regVecBin("vmin", opMinS, srcVec, srcX)
	regVecBin("vminu", opMinU, srcVec, srcX)
	regVecBin("vmax", opMaxS, srcVec, srcX)
	regVecBin("vmaxu", opMaxU, srcVec, srcX)

	// 饱和运算（置 vxsat）
	regVecBin("vsaddu", satAddU, srcVec, srcX, srcImm)
	regVecBin("vsadd", satAddS, srcVec, srcX, srcImm)
	// vssub/vssubu 只有 .vv/.vx 形式（ISA 未定义 .vi）。
	regVecBin("vssubu", satSubU, srcVec, srcX)
	regVecBin("vssub", satSubS, srcVec, srcX)

	// 乘除
	regVecBin("vmul", opMul, srcVec, srcX)
	regVecBin("vmulhu", opMulhu, srcVec, srcX)
	regVecBin("vmulh", opMulh, srcVec, srcX)
	regVecBin("vmulhsu", opMulhsu, srcVec, srcX)
	regVecBin("vdiv", opDivS, srcVec, srcX)
	regVecBin("vdivu", opDivU, srcVec, srcX)
	regVecBin("vrem", opRemS, srcVec, srcX)
	regVecBin("vremu", opRemU, srcVec, srcX)

	// 整型比较（写掩码寄存器）
	regVecCmp("vmseq", cmpEq, srcVec, srcX, srcImm)
	regVecCmp("vmsne", cmpNe, srcVec, srcX, srcImm)
	regVecCmp("vmslt", cmpLtS, srcVec, srcX)
	regVecCmp("vmsltu", cmpLtU, srcVec, srcX)
	regVecCmp("vmsle", cmpLeS, srcVec, srcX, srcImm)
	regVecCmp("vmsleu", cmpLeU, srcVec, srcX, srcImm)
	regVecCmp("vmsgt", cmpGtS, srcX, srcImm)
	regVecCmp("vmsgtu", cmpGtU, srcX, srcImm)

	// 整型归约（.vs）：初值 = vs1[0]，结果写 vd[0]
	regVecRed("vredsum.vs", redSum)
	regVecRed("vredand.vs", redAnd)
	regVecRed("vredor.vs", redOr)
	regVecRed("vredxor.vs", redXor)
	regVecRed("vredmax.vs", redMaxS)
	regVecRed("vredmin.vs", redMinS)
	regVecRed("vredmaxu.vs", redMaxU)
	regVecRed("vredminu.vs", redMinU)

	// 掩码寄存器逻辑运算（.mm，要求 vm 位为 1）
	Register("vmand.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return a && b })
	})
	Register("vmnand.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return !(a && b) })
	})
	Register("vmandn.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return a && !b })
	})
	Register("vmor.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return a || b })
	})
	Register("vmnor.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return !(a || b) })
	})
	Register("vmorn.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return a || !b })
	})
	Register("vmxor.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return a != b })
	})
	Register("vmxnor.mm", func(c *Core, in *isa.Insn) error {
		return vecMaskLogical(c, in, func(a, b bool) bool { return a == b })
	})

	// 搬移 / 合并 / 索引
	// vmv.v.v 的源寄存器落在 vs1 字段（vs2 固定为 0），因此与 vmv.v.x/.i 同用
	// opMoveX：它返回第二个操作数（向量形式下即 vs1 的元素）。
	Register("vmv.v.v", func(c *Core, in *isa.Insn) error {
		return vecApplyBin(c, in, srcVec, opMoveX)
	})
	Register("vmv.v.x", func(c *Core, in *isa.Insn) error {
		return vecApplyBin(c, in, srcX, opMoveX)
	})
	Register("vmv.v.i", func(c *Core, in *isa.Insn) error {
		return vecApplyBin(c, in, srcImm, opMoveX)
	})
	Register("vmv.x.s", execVMvXS)
	Register("vmv.s.x", execVMvSX)
	Register("vid.v", execVid)
	Register("vmerge.vvm", func(c *Core, in *isa.Insn) error { return execVMerge(c, in, srcVec) })
	Register("vmerge.vxm", func(c *Core, in *isa.Insn) error { return execVMerge(c, in, srcX) })
	Register("vmerge.vim", func(c *Core, in *isa.Insn) error { return execVMerge(c, in, srcImm) })
}
