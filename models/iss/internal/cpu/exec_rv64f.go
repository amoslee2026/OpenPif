// 本文件实现 F（single）与 Zfh（half）浮点指令的执行器：浮点 load/store、
// 融合乘加、加减乘除开方、符号注入、min/max、比较、分类、整数/格式转换、
// 浮点寄存器与整数寄存器之间的搬运。
//
// 编码约定（与 exec_rv64i.go 一致）：
//   - 译码与操作数提取由 isa 包完成；本文件只处理浮点语义；
//   - 浮点寄存器写回一律经 c.SetFReg（保证 trace 的 rd/wdata 字段完整）；
//   - 访存一律经 c.loadMem/c.storeMem（对齐检查、访问错误、trace 记账集中一处）；
//   - 舍入与标志判定全部委托给 softfloat.go，本文件不重复实现。
//
// 范围：
//   - 不实现 D（double）指令：A-17 规定 D 指令一律判非法；
//   - Zfa（fli/fround/fminm/fmaxm/fleq/fltq 等）与 Zfhmin 的差异项不在本波次，
//     译码表中这些条目由软硬门测试按扩展轨豁免；
//   - 半精度按 Zfh 完整实现（含 flh/fsh 与全部转换），手册 §3.2.6 声明其无门控。
//
// 输入侧 NaN-boxing（RISC-V F 规范 §11.3「NaN Boxing of Narrower Values」）：
//   - 以浮点寄存器为**浮点源操作数**的所有指令必须先解箱：填充区
//     （single 的 [63:32]、half 的 [63:16]）不是全 1 的操作数按该格式的
//     **规范 qNaN** 参与运算（quiet，因此不置 NV）；
//   - 解箱点唯一：fpRead → softfloat.go 的 fpFmt.unbox（输出侧装箱由 fpWrite
//     经 fpFmt.box 完成，输入/输出互不复用，避免装箱值被再次误判）；
//   - 规范仅豁免两处「位型原样搬运」，二者经 fpReadRaw 显式标注：fmv.x.w /
//     fmv.x.h（"The bits are not modified in the transfer"）与 fsh/fsw
//     （存储不检查装箱）。RTL 侧同规则见 rtl/core/openpif_core.sv 文件头与
//     openpif_fpu_defs_pkg::fpu_unbox，两轨必须逐位一致。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 11 章（F）、Zfh 1.0；
//
//	R3S1 §3.2.6 表 3.11（半精度浮点）、§19.1.2.1（mstatus.FS）、§19.3.1（fcsr）；
//	spec/design/assumptions.md A-17、A-30
//
// @agent-caution 浮点 CSR 的读写必须经 CSRRead/CSRWrite：
//   - fflags/frm/fcsr 的别名视图、WARL 掩码与只读位由 CSR 轨（csr_defs.go）统一
//     实现，本文件不得直接触碰 CSRFile.Val；
//   - mstatus.FS==0 时浮点指令必须投递非法指令异常（R3S1 §19.1.2.1），执行成功
//     后 FS 置 Dirty；SD 位由 mstatus 的读钩子统一汇总，本文件不写。
package cpu

import "openpif/iss/internal/isa"

// fpCSRGet 读浮点相关 CSR 的架构值（含 fcsr 的 frm/fflags 别名视图）。
// 内部硬件路径不检查特权级：CSRRead 只做登记/掩码/读钩子。
func fpCSRGet(c *Core, addr uint16) uint64 {
	v, _ := c.CSRRead(addr)
	return v
}

// fpCSRSet 写浮点相关 CSR；Mask 与 WARL 钩子由 CSR 框架统一应用。
func fpCSRSet(c *Core, addr uint16, v uint64) {
	c.CSRWrite(addr, v)
}

// fpRaise 把 IEEE-754 异常标志累积到 fflags（fcsr 的低 5 位），不覆盖已有标志。
func (c *Core) fpRaise(flags uint8) {
	if flags == 0 {
		return
	}
	old := fpCSRGet(c, isa.CSRFflags)
	fpCSRSet(c, isa.CSRFflags, old|uint64(flags))
}

// fpRequire 检查 mstatus.FS：FS==Off 时浮点指令为非法指令（R3S1 §19.1.2.1）。
func fpRequire(c *Core, in *isa.Insn) error {
	if fpCSRGet(c, isa.CSRMstatus)&isa.MstatusFS == 0 {
		return c.Trap(isa.CauseIllegalInsn, uint64(in.Raw))
	}
	return nil
}

// fpMarkDirty 在执行浮点指令后把 mstatus.FS 置为 Dirty。
// FS 的 WARL 掩码由 CSR 轨保证；这里只写该 2 位字段。
func (c *Core) fpMarkDirty() {
	ms := fpCSRGet(c, isa.CSRMstatus)
	if ms&isa.MstatusFS == isa.FSDirty<<13 {
		return
	}
	fpCSRSet(c, isa.CSRMstatus, ms&^isa.MstatusFS|isa.FSDirty<<13)
}

// fpRoundMode 解析并校验本指令的舍入模式：rm=7（DYN）取 frm，5/6 以及
// frm 中的非法值按非法指令处理（RISC-V F 规范）。
func fpRoundMode(c *Core, in *isa.Insn) (uint8, error) {
	if err := fpRequire(c, in); err != nil {
		return 0, err
	}
	rm := in.Rm
	if rm == 7 {
		rm = uint8(fpCSRGet(c, isa.CSRFrm) & 0x7)
	}
	if rm > rmRMM {
		return 0, c.Trap(isa.CauseIllegalInsn, uint64(in.Raw))
	}
	return rm, nil
}

// fpRead 读取浮点寄存器并按 f 格式解箱，是**浮点源操作数的唯一读口**。
//
// 未按 f 格式 NaN-box 的寄存器值按规范 qNaN 返回（RISC-V F 规范 §11.3），
// 因此 fpRead 的调用方不需要（也不允许）再自行比对填充区。
func fpRead(c *Core, r uint8, f *fpFmt) uint64 { return f.unbox(c.F[r]) }

// fpReadRaw 读取浮点寄存器的原始 64 位表示，**不**做 NaN-boxing 检查。
//
// 只允许两个规范明文豁免的调用点：
//   - fmv.x.w / fmv.x.h："The bits are not modified in the transfer, and in
//     particular, the payloads of non-canonical NaNs are preserved"
//     （RISC-V F 规范 §11.6；Zfh 1.0 同文），故未装箱也原样搬低位；
//   - fsh/fsw：存储按宽度截取低位（§11.5/§11.6），不检查装箱。
//
// 其余任何以 FPR 为浮点源的路径都必须走 fpRead。
func fpReadRaw(c *Core, r uint8) uint64 { return c.F[r] }

// fpWrite 把 f 格式的裸位型 NaN-box 后写回浮点寄存器（含 trace 记账）。
//
// @agent-caution f0 是普通浮点寄存器（不像 x0 硬连接为零），而 Core.SetFReg
// 目前对 rd==0 提前返回（core.go 归 CSR 轨所有，本轨不改）。这里直接写 c.F
// 保证 f0 语义正确；rd!=0 时再经 SetFReg 记录 trace 写回字段。
func fpWrite(c *Core, r uint8, bits uint64, f *fpFmt) {
	v := f.box(bits)
	c.F[r] = v
	// trace 写回字段：等价于 Core.SetFReg 的记账部分，且对 f0 同样生效。
	c.lastRd = r
	c.lastRdValid = true
	c.lastWdata = v
}

// sextTo64 把 width 位值符号扩展到 64 位（fmv.x.w/fmv.x.h 的规格要求）。
func sextTo64(v uint64, width uint) uint64 {
	sh := 64 - width
	return uint64(int64(v<<sh) >> sh)
}

// init 注册全部 F/Zfh 执行器。名字必须与 isa.Entry.Name 逐字一致。
func init() {
	for name, fn := range fpHandlers {
		Register(name, fn)
	}
}

// fpHFmt 把「按 16 bit 格式执行」的执行器包一层：FXCR.BP16=1 时按 bfloat16
// （fmtBF）执行，否则按 Zfh 的 binary16（fmtH）执行。
//
// 为什么连 load/store/搬运类一起包：16 bit 的**规范 qNaN**随模式变（half 0x7E00
// vs bf16 0x7FC0），而 fpRead 的解箱替换、fpWrite 的装箱、fclass、格式转换全都
// 用同一个 fpFmt，因此模式必须在执行期解析，不能在 init 期固化。
// 证据：official ISA_FP 的 BP16 段（mas_backend.md §3.2.1 D-MAS-BE-23）。
func fpHFmt(build func(*fpFmt) ExecFn) ExecFn {
	h := build(fmtH)
	bf := build(fmtBF)
	return func(c *Core, in *isa.Insn) error {
		if c.FXCRBP16 {
			return bf(c, in)
		}
		return h(c, in)
	}
}

// fpHandlers 是「指令名 → 执行器」的完整映射（F 30 条 + Zfh 32 条）。
var fpHandlers = map[string]ExecFn{
	// ── 浮点 load/store ────────────────────────────────────────────
	"flh": fpHFmt(func(f *fpFmt) ExecFn { return fpLoad(f, 2) }),
	"fsh": fpStore(sizeH),
	"flw": fpLoad(fmtS, 4),
	"fsw": fpStore(sizeS),

	// ── 加减乘除、开方 ─────────────────────────────────────────────
	"fadd.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpArith2(fpAddBits, f) }),
	"fadd.s":  fpArith2(fpAddBits, fmtS),
	"fsub.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpArith2(fpSubBits, f) }),
	"fsub.s":  fpArith2(fpSubBits, fmtS),
	"fmul.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpArith2(fpMulBits, f) }),
	"fmul.s":  fpArith2(fpMulBits, fmtS),
	"fdiv.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpArith2(fpDivBits, f) }),
	"fdiv.s":  fpArith2(fpDivBits, fmtS),
	"fsqrt.h": fpHFmt(func(f *fpFmt) ExecFn { return fpSqrt(f) }),
	"fsqrt.s": fpSqrt(fmtS),

	// ── 融合乘加（fmadd=a·b+c，fmsub=a·b−c，fnmsub=−a·b+c，fnmadd=−a·b−c）
	"fmadd.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpFMA(f, false, false) }),
	"fmadd.s":  fpFMA(fmtS, false, false),
	"fmsub.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpFMA(f, false, true) }),
	"fmsub.s":  fpFMA(fmtS, false, true),
	"fnmsub.h": fpHFmt(func(f *fpFmt) ExecFn { return fpFMA(f, true, false) }),
	"fnmsub.s": fpFMA(fmtS, true, false),
	"fnmadd.h": fpHFmt(func(f *fpFmt) ExecFn { return fpFMA(f, true, true) }),
	"fnmadd.s": fpFMA(fmtS, true, true),

	// ── 符号注入 ───────────────────────────────────────────────────
	"fsgnj.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpSgnj(f, fpSgnjJ) }),
	"fsgnj.s":  fpSgnj(fmtS, fpSgnjJ),
	"fsgnjn.h": fpHFmt(func(f *fpFmt) ExecFn { return fpSgnj(f, fpSgnjN) }),
	"fsgnjn.s": fpSgnj(fmtS, fpSgnjN),
	"fsgnjx.h": fpHFmt(func(f *fpFmt) ExecFn { return fpSgnj(f, fpSgnjX) }),
	"fsgnjx.s": fpSgnj(fmtS, fpSgnjX),

	// ── min/max ────────────────────────────────────────────────────
	"fmin.h": fpHFmt(func(f *fpFmt) ExecFn { return fpMinMax(f, false) }),
	"fmin.s": fpMinMax(fmtS, false),
	"fmax.h": fpHFmt(func(f *fpFmt) ExecFn { return fpMinMax(f, true) }),
	"fmax.s": fpMinMax(fmtS, true),

	// ── 比较（写整数寄存器）────────────────────────────────────────
	"feq.h": fpHFmt(func(f *fpFmt) ExecFn { return fpCompare(f, fpCmpEQ) }),
	"feq.s": fpCompare(fmtS, fpCmpEQ),
	"flt.h": fpHFmt(func(f *fpFmt) ExecFn { return fpCompare(f, fpCmpLT) }),
	"flt.s": fpCompare(fmtS, fpCmpLT),
	"fle.h": fpHFmt(func(f *fpFmt) ExecFn { return fpCompare(f, fpCmpLE) }),
	"fle.s": fpCompare(fmtS, fpCmpLE),

	// ── 浮点 → 整数 ────────────────────────────────────────────────
	"fcvt.w.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpCvtToInt(f, 32, true) }),
	"fcvt.w.s":  fpCvtToInt(fmtS, 32, true),
	"fcvt.wu.h": fpHFmt(func(f *fpFmt) ExecFn { return fpCvtToInt(f, 32, false) }),
	"fcvt.wu.s": fpCvtToInt(fmtS, 32, false),
	"fcvt.l.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpCvtToInt(f, 64, true) }),
	"fcvt.l.s":  fpCvtToInt(fmtS, 64, true),
	"fcvt.lu.h": fpHFmt(func(f *fpFmt) ExecFn { return fpCvtToInt(f, 64, false) }),
	"fcvt.lu.s": fpCvtToInt(fmtS, 64, false),

	// ── 整数 → 浮点 ────────────────────────────────────────────────
	"fcvt.h.w":  fpHFmt(func(f *fpFmt) ExecFn { return fpCvtFromInt(f, 32, true) }),
	"fcvt.s.w":  fpCvtFromInt(fmtS, 32, true),
	"fcvt.h.wu": fpHFmt(func(f *fpFmt) ExecFn { return fpCvtFromInt(f, 32, false) }),
	"fcvt.s.wu": fpCvtFromInt(fmtS, 32, false),
	"fcvt.h.l":  fpHFmt(func(f *fpFmt) ExecFn { return fpCvtFromInt(f, 64, true) }),
	"fcvt.s.l":  fpCvtFromInt(fmtS, 64, true),
	"fcvt.h.lu": fpHFmt(func(f *fpFmt) ExecFn { return fpCvtFromInt(f, 64, false) }),
	"fcvt.s.lu": fpCvtFromInt(fmtS, 64, false),

	// ── 浮点格式之间转换 ───────────────────────────────────────────
	"fcvt.s.h": fpHFmt(func(f *fpFmt) ExecFn { return fpCvtFmt(f, fmtS) }),
	"fcvt.h.s": fpHFmt(func(f *fpFmt) ExecFn { return fpCvtFmt(fmtS, f) }),

	// ── 浮点/整数寄存器搬运与分类 ──────────────────────────────────
	"fmv.x.h":  fpHFmt(func(f *fpFmt) ExecFn { return fpMvToInt(f) }),
	"fmv.x.w":  fpMvToInt(fmtS),
	"fmv.h.x":  fpHFmt(func(f *fpFmt) ExecFn { return fpMvFromInt(f) }),
	"fmv.w.x":  fpMvFromInt(fmtS),
	"fclass.h": fpHFmt(func(f *fpFmt) ExecFn { return fpClass(f) }),
	"fclass.s": fpClass(fmtS),
}

// 浮点 load/store 的访问宽度。
const (
	sizeH uint = 2
	sizeS uint = 4
)

// fsgnj 的三种符号注入方式。
const (
	fpSgnjJ = iota // 取 rs2 的符号
	fpSgnjN        // 取 rs2 符号的反
	fpSgnjX        // 两侧符号异或
)

// fpLoad 实现 flh/flw：按 size 读取内存并 NaN-box 写入浮点寄存器。
func fpLoad(f *fpFmt, size uint) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		v, err := c.loadMem(c.X[in.Rs1]+uint64(in.Imm), size)
		if err != nil {
			return err
		}
		fpWrite(c, in.Rd, v, f)
		c.fpMarkDirty()
		return nil
	}
}

// fpStore 实现 fsh/fsw：把浮点寄存器低 size 字节写回内存（不检查 NaN-boxing）。
func fpStore(size uint) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		if err := c.storeMem(c.X[in.Rs1]+uint64(in.Imm), size, fpReadRaw(c, in.Rs2)); err != nil {
			return err
		}
		c.fpMarkDirty()
		return nil
	}
}

// fpArith2 构造二元浮点算术执行器（fadd/fsub/fmul/fdiv 共用）。
func fpArith2(op func(a, b uint64, f *fpFmt, rm uint8) (uint64, uint8), f *fpFmt) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		rm, err := fpRoundMode(c, in)
		if err != nil {
			return err
		}
		r, fl := op(fpRead(c, in.Rs1, f), fpRead(c, in.Rs2, f), f, rm)
		fpWrite(c, in.Rd, r, f)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpSqrt 构造 fsqrt 执行器。
func fpSqrt(f *fpFmt) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		rm, err := fpRoundMode(c, in)
		if err != nil {
			return err
		}
		r, fl := fpSqrtBits(fpRead(c, in.Rs1, f), f, rm)
		fpWrite(c, in.Rd, r, f)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpFMA 构造融合乘加执行器：negProd 取反 a×b 的符号，negAdd 取反 c 的符号。
func fpFMA(f *fpFmt, negProd, negAdd bool) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		rm, err := fpRoundMode(c, in)
		if err != nil {
			return err
		}
		a := fpRead(c, in.Rs1, f)
		b := fpRead(c, in.Rs2, f)
		cc := fpRead(c, in.Rs3, f)
		if negAdd {
			cc ^= f.signBit()
		}
		r, fl := fpFMABits(a, b, cc, f, rm, negProd)
		fpWrite(c, in.Rd, r, f)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpSgnj 构造 fsgnj/fsgnjn/fsgnjx 执行器（纯符号位操作，不产生异常标志）。
func fpSgnj(f *fpFmt, op int) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		a := fpRead(c, in.Rs1, f)
		b := fpRead(c, in.Rs2, f)
		signA := a & f.signBit()
		signB := b & f.signBit()
		out := a &^ f.signBit()
		switch op {
		case fpSgnjJ:
			out |= signB
		case fpSgnjN:
			out |= signB ^ f.signBit()
		default:
			out |= signA ^ signB
		}
		fpWrite(c, in.Rd, out, f)
		c.fpMarkDirty()
		return nil
	}
}

// fpMinMax 构造 fmin/fmax 执行器。
func fpMinMax(f *fpFmt, pickMax bool) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		r, fl := fpMinMaxBits(fpRead(c, in.Rs1, f), fpRead(c, in.Rs2, f), f, pickMax)
		fpWrite(c, in.Rd, r, f)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpCompare 构造 feq/flt/fle 执行器：结果写整数寄存器（0/1）。
func fpCompare(f *fpFmt, op int) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		ok, fl := fpCmpBits(fpRead(c, in.Rs1, f), fpRead(c, in.Rs2, f), f, op)
		var v uint64
		if ok {
			v = 1
		}
		c.SetReg(in.Rd, v)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpCvtToInt 构造 fcvt.{w,wu,l,lu}.{h,s} 执行器。
func fpCvtToInt(f *fpFmt, width uint, signed bool) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		rm, err := fpRoundMode(c, in)
		if err != nil {
			return err
		}
		v, fl := fpToIntBits(fpRead(c, in.Rs1, f), f, rm, width, signed)
		c.SetReg(in.Rd, v)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpCvtFromInt 构造 fcvt.{h,s}.{w,wu,l,lu} 执行器（源操作数取自整数寄存器）。
func fpCvtFromInt(f *fpFmt, width uint, signed bool) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		rm, err := fpRoundMode(c, in)
		if err != nil {
			return err
		}
		v := c.X[in.Rs1]
		if width == 32 {
			if signed {
				v = uint64(int64(int32(v)))
			} else {
				v = uint64(uint32(v))
			}
		}
		r, fl := fpFromIntBits(v, f, rm, signed)
		fpWrite(c, in.Rd, r, f)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpCvtFmt 构造浮点格式之间的转换执行器（fcvt.s.h / fcvt.h.s）。
func fpCvtFmt(src, dst *fpFmt) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		rm, err := fpRoundMode(c, in)
		if err != nil {
			return err
		}
		r, fl := fpConvertBits(fpRead(c, in.Rs1, src), src, dst, rm)
		fpWrite(c, in.Rd, r, dst)
		c.fpRaise(fl)
		c.fpMarkDirty()
		return nil
	}
}

// fpMvToInt 构造 fmv.x.h/fmv.x.w：把低 width 位的原始位型符号扩展后写整数寄存器。
//
// 规范豁免输入侧 NaN-boxing 检查（见 fpReadRaw）：未装箱的寄存器也原样搬低位。
func fpMvToInt(f *fpFmt) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		c.SetReg(in.Rd, sextTo64(fpReadRaw(c, in.Rs1)&f.mask(), uint(f.width())))
		c.fpMarkDirty()
		return nil
	}
}

// fpMvFromInt 构造 fmv.h.x/fmv.w.x：把整数寄存器低 width 位 NaN-box 写入浮点寄存器。
func fpMvFromInt(f *fpFmt) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		fpWrite(c, in.Rd, c.X[in.Rs1]&f.mask(), f)
		c.fpMarkDirty()
		return nil
	}
}

// fpClass 构造 fclass 执行器。
func fpClass(f *fpFmt) ExecFn {
	return func(c *Core, in *isa.Insn) error {
		if err := fpRequire(c, in); err != nil {
			return err
		}
		c.SetReg(in.Rd, fpClassBits(fpRead(c, in.Rs1, f), f))
		c.fpMarkDirty()
		return nil
	}
}
