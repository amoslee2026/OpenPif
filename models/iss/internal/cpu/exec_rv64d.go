// 本文件实现 RV64D（double，binary64）执行器：浮点 load/store、加减乘除开方、
// 融合乘加、符号注入、min/max、比较、分类、格式转换与寄存器搬运。
//
// 实现方式：全部复用 exec_rv64f.go 的执行器工厂（fpLoad/fpArith2/fpCvtFmt …），
// 只把格式参数换成 fmtD —— 数值语义由 softfloat.go 的格式参数化整数算法给出，
// 不为 D 复制第二套算术。D 与 S/H 的唯一差别是位宽 64（box/unbox 退化为恒等：
// D 值不做 NaN-boxing，见 softfloat.go 的 fmtD 注释）。
//
// 覆盖：riscv-opcodes rv_d/rv64_d 的 30 条（含 fld/fsd 与 4 个 S/H↔D 转换）。
// Zfa 的 D 变体（fli.d/fminm.d/fmaxm.d/fleq.d/fltq.d/fcvtmod.w.d）不在本波次，
// 译码表也没有这些条目（Zfa 整体未进 ISS），见 spec/design/assumptions.md A-17′。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 11 章（D）；R3S1 §19.1.2.1（mstatus.FS）、
//	§19.3.1（fcsr）；spec/design/assumptions.md A-17′
package cpu

// sizeD 是 fld/fsd 的访问宽度（8 B）。
const sizeD uint = 8

// init 注册全部 D 执行器（名字与 tables_d.go 的 Entry.Name 逐字一致）。
func init() {
	for name, fn := range dHandlers {
		Register(name, fn)
	}
}

// dHandlers 是「D 指令名 → 执行器」的完整映射（30 条）。
var dHandlers = map[string]ExecFn{
	// ── 浮点 load/store ────────────────────────────────────────────
	"fld": fpLoad(fmtD, sizeD),
	"fsd": fpStore(sizeD),

	// ── 加减乘除、开方 ─────────────────────────────────────────────
	"fadd.d":  fpArith2(fpAddBits, fmtD),
	"fsub.d":  fpArith2(fpSubBits, fmtD),
	"fmul.d":  fpArith2(fpMulBits, fmtD),
	"fdiv.d":  fpArith2(fpDivBits, fmtD),
	"fsqrt.d": fpSqrt(fmtD),

	// ── 融合乘加（fmadd=a·b+c，fmsub=a·b−c，fnmsub=−a·b+c，fnmadd=−a·b−c）
	"fmadd.d":  fpFMA(fmtD, false, false),
	"fmsub.d":  fpFMA(fmtD, false, true),
	"fnmsub.d": fpFMA(fmtD, true, false),
	"fnmadd.d": fpFMA(fmtD, true, true),

	// ── 符号注入 ───────────────────────────────────────────────────
	"fsgnj.d":  fpSgnj(fmtD, fpSgnjJ),
	"fsgnjn.d": fpSgnj(fmtD, fpSgnjN),
	"fsgnjx.d": fpSgnj(fmtD, fpSgnjX),

	// ── min/max ────────────────────────────────────────────────────
	"fmin.d": fpMinMax(fmtD, false),
	"fmax.d": fpMinMax(fmtD, true),

	// ── 比较（写整数寄存器）────────────────────────────────────────
	"feq.d": fpCompare(fmtD, fpCmpEQ),
	"flt.d": fpCompare(fmtD, fpCmpLT),
	"fle.d": fpCompare(fmtD, fpCmpLE),

	// ── 浮点 → 整型 ────────────────────────────────────────────────
	"fcvt.w.d":  fpCvtToInt(fmtD, 32, true),
	"fcvt.wu.d": fpCvtToInt(fmtD, 32, false),
	"fcvt.l.d":  fpCvtToInt(fmtD, 64, true),
	"fcvt.lu.d": fpCvtToInt(fmtD, 64, false),

	// ── 整型 → 浮点 ────────────────────────────────────────────────
	"fcvt.d.w":  fpCvtFromInt(fmtD, 32, true),
	"fcvt.d.wu": fpCvtFromInt(fmtD, 32, false),
	"fcvt.d.l":  fpCvtFromInt(fmtD, 64, true),
	"fcvt.d.lu": fpCvtFromInt(fmtD, 64, false),

	// ── 浮点格式之间转换 ───────────────────────────────────────────
	"fcvt.s.d": fpCvtFmt(fmtD, fmtS),
	"fcvt.d.s": fpCvtFmt(fmtS, fmtD),
	"fcvt.h.d": fpCvtFmt(fmtD, fmtH),
	"fcvt.d.h": fpCvtFmt(fmtH, fmtD),

	// ── 浮点/整数寄存器搬运与分类 ──────────────────────────────────
	"fmv.x.d":  fpMvToInt(fmtD),
	"fmv.d.x":  fpMvFromInt(fmtD),
	"fclass.d": fpClass(fmtD),
}
