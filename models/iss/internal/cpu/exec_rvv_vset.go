// 本文件实现 RVV 1.0 的向量配置指令族：vsetvli / vsetivli / vsetvl。
//
// 三条指令是后续所有向量指令的前置条件：它们解析 vtype（SEW/LMUL/VTA/VMA），
// 按 AVL 约束选出新的 vl，并把结果写进 VState（vtype/vl 的 CSR 视图随之更新）。
//
// 关键语义（RVV 1.0 §6.3）：
//   - rs1=x0 → AVL=VLMAX（而不是 0）；
//   - vl 选择：AVL ≤ VLMAX 取 AVL；VLMAX < AVL < 2×VLMAX 取 ceil(AVL/2)；
//     2×VLMAX ≤ AVL 取 VLMAX；
//   - 不支持的 vtype → vill=1、vl=0，指令本身不产生异常；
//   - vsetvl 的 vtype 来自 rs2 的整寄存器值（可带任意高位，非法则 vill）。
//
// @spec-ref RVV 1.0 §6.1–§6.3；R3S1 §8.2
// @agent-caution vl/vtype 是只读 CSR（0xC20/0xC21），其值来自 VState 字段，
// 因此这里直接写 VState 而非 CSRWrite；写后必须经 markVecDirty 同步 mstatus.VS。
package cpu

import (
	"openpif/iss/internal/isa"
)

// selectVL 按 RVV 1.0 §6.3 的约束从 AVL 与 VLMAX 选出 vl。
func selectVL(avl, vlmax uint64) uint64 {
	switch {
	case vlmax == 0:
		return 0
	case avl <= vlmax:
		return avl
	case avl >= 2*vlmax:
		return vlmax
	default:
		return (avl + 1) / 2
	}
}

// doVSet 是三条 vset* 指令的公共尾部：解析 vtype、算 vl、落库、写 rd。
func doVSet(c *Core, in *isa.Insn, vtypei uint64, avlFromX0 bool, avl uint64) error {
	vt := ParseVType(vtypei, c.Cfg.VLEN)
	var vl uint64
	if !vt.Vill {
		vlmax := vt.VLMAX(c.Cfg.VLEN)
		if avlFromX0 {
			avl = vlmax
		}
		vl = selectVL(avl, vlmax)
	}
	setVTypeVL(c, vt, vl)
	if in.Rd != 0 {
		c.SetReg(in.Rd, vl)
	}
	return nil
}

// execVSetVli 实现 vsetvli rd, rs1, vtypei。
// 编码：zimm[10:0] 位于 bits 30:20；rs1=x0 时 AVL=VLMAX。
func execVSetVli(c *Core, in *isa.Insn) error {
	vtypei := (uint64(in.Raw) >> 20) & 0x7ff
	return doVSet(c, in, vtypei, in.Rs1 == 0, c.X[in.Rs1&0x1f])
}

// execVSetIvli 实现 vsetivli rd, uimm5, vtypei。
// 编码：zimm[9:0] = {bits 29:20, uimm5}；AVL 就是 uimm5（位于 rs1 字段）。
func execVSetIvli(c *Core, in *isa.Insn) error {
	vtypei := (uint64(in.Raw) >> 20) & 0x3ff
	avl := uint64(in.Rs1)
	return doVSet(c, in, vtypei, false, avl)
}

// execVSetVl 实现 vsetvl rd, rs1, rs2：vtype 取 x[rs2] 的全部 64 位。
func execVSetVl(c *Core, in *isa.Insn) error {
	vtypei := c.X[in.Rs2&0x1f]
	return doVSet(c, in, vtypei, in.Rs1 == 0, c.X[in.Rs1&0x1f])
}

func init() {
	Register("vsetvli", execVSetVli)
	Register("vsetivli", execVSetIvli)
	Register("vsetvl", execVSetVl)
}
