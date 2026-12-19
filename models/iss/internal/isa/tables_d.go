// 本文件手写 RV64D（double）译码条目。
//
// 背景：tables_gen.go 由 models/iss/scripts/gen_decode.py 生成，生成时按 A-17（不实现 D）
// 把 D/Q 全部排除；2026-11-13 的 X-02=2-01 决策把 D 纳入实现（A-17′），因此 D 条目
// 在本文件手写，并在 init 阶段用 AddEntries 合入（与 tables_core.go 同一机制，
// 不改生成文件的可复现性）。
//
// 编码来源：riscv-opcodes `rv_d` / `rv64_d`（外部参考语料，未随仓分发），
//   Match/Mask 换算规则与 tables_gen.go 一致；Fmt 与同类 F 条目对齐
//   （带 rm 的运算/转换 = FmtR4，符号/比较/分类/搬运 = FmtR 或 FmtI，
//     load/store = FmtI/FmtS）。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 11 章（D）；spec/design/assumptions.md A-17′
// @agent-caution 条目名即执行器注册键（exec_rv64d.go），改名必须同步两处。
package isa

// dEntry 构造一条 D 扩展条目（Len 固定 4：D 无压缩形式）。
func dEntry(name string, match, mask uint32, f Format) *Entry {
	return &Entry{Name: name, Match: match, Mask: mask, Fmt: f, Ext: ExtNameD, Len: 4}
}

// dEntries 是 RV64D 的全部 30 条指令（含 fld/fsd 与 S/H↔D 转换）。
var dEntries = []*Entry{
	// ── 浮点 load/store（funct3 = 011）─────────────────────────────
	dEntry("fld", 0x00003007, MaskFunct3, FmtI),
	dEntry("fsd", 0x00003027, MaskFunct3, FmtS),

	// ── 加减乘除、开方（fmt = 01 → funct7 bit25 = 1）───────────────
	dEntry("fadd.d", 0x02000053, 0xfe00007f, FmtR4),
	dEntry("fsub.d", 0x0a000053, 0xfe00007f, FmtR4),
	dEntry("fmul.d", 0x12000053, 0xfe00007f, FmtR4),
	dEntry("fdiv.d", 0x1a000053, 0xfe00007f, FmtR4),
	dEntry("fsqrt.d", 0x5a000053, 0xfe00007f, FmtR4),

	// ── 融合乘加 ──────────────────────────────────────────────────
	dEntry("fmadd.d", 0x02000043, 0x0600007f, FmtR4),
	dEntry("fmsub.d", 0x02000047, 0x0600007f, FmtR4),
	dEntry("fnmsub.d", 0x0200004b, 0x0600007f, FmtR4),
	dEntry("fnmadd.d", 0x0200004f, 0x0600007f, FmtR4),

	// ── 符号注入 / min-max / 比较 ─────────────────────────────────
	dEntry("fsgnj.d", 0x22000053, 0xfe00707f, FmtR),
	dEntry("fsgnjn.d", 0x22001053, 0xfe00707f, FmtR),
	dEntry("fsgnjx.d", 0x22002053, 0xfe00707f, FmtR),
	dEntry("fmin.d", 0x2a000053, 0xfe00707f, FmtR),
	dEntry("fmax.d", 0x2a001053, 0xfe00707f, FmtR),
	dEntry("feq.d", 0xa2002053, 0xfe00707f, FmtR),
	dEntry("flt.d", 0xa2001053, 0xfe00707f, FmtR),
	dEntry("fle.d", 0xa2000053, 0xfe00707f, FmtR),

	// ── 浮点 → 整型 / 整型 → 浮点（rs2 = 目标/源类型）─────────────
	dEntry("fcvt.w.d", 0xc2000053, 0xfff0007f, FmtR4),
	dEntry("fcvt.wu.d", 0xc2100053, 0xfff0007f, FmtR4),
	dEntry("fcvt.l.d", 0xc2200053, 0xfff0007f, FmtR4),
	dEntry("fcvt.lu.d", 0xc2300053, 0xfff0007f, FmtR4),
	dEntry("fcvt.d.w", 0xd2000053, 0xfff0007f, FmtR4),
	dEntry("fcvt.d.wu", 0xd2100053, 0xfff0007f, FmtR4),
	dEntry("fcvt.d.l", 0xd2200053, 0xfff0007f, FmtR4),
	dEntry("fcvt.d.lu", 0xd2300053, 0xfff0007f, FmtR4),

	// ── 浮点格式之间转换（fmt = 目的格式，rs2 = 源格式）───────────
	dEntry("fcvt.s.d", 0x40100053, 0xfff0007f, FmtR4),
	dEntry("fcvt.d.s", 0x42000053, 0xfff0007f, FmtR4),
	dEntry("fcvt.h.d", 0x44100053, 0xfff0007f, FmtR4),
	dEntry("fcvt.d.h", 0x42200053, 0xfff0007f, FmtR4),

	// ── 浮点/整数寄存器搬运与分类 ─────────────────────────────────
	dEntry("fmv.x.d", 0xe2000053, 0xfff0707f, FmtI),
	dEntry("fmv.d.x", 0xf2000053, 0xfff0707f, FmtI),
	dEntry("fclass.d", 0xe2001053, 0xfff0707f, FmtI),
}

func init() { AddEntries(dEntries...) }
