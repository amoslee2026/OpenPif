// 自研扩展 th.fma.acc.{s,d,h}（A-232 / 用户批准 1-01）。
//
// 语义：与 fmadd.{s,d,h} **逐位相同**（单次舍入、fflags、FS 门控、rm 合法性）。
// 额外信息只是「rs3 是同一条 FMA 链上的累加数」的性能提示；RTL 用它做累加数
// 早唤醒 + 晚到加数旁路，ISS 不建模时序，因此复用同一个 fpFMA 执行器。
//
// 编码（spec/ip/isa.md §2.17）：opcode = CUSTOM-2 (0x5b)、bits[26:25] = fmt
// （00=S/01=D/10=H，11 保留）、funct3 = rm、R4 布局（rs3 = inst[31:27]）。
//
// @spec-ref spec/ip/isa.md §2.17；spec/design/assumptions.md#A-232
package cpu

import "openpif/iss/internal/isa"

// fmaAccEntries 是 CUSTOM-2 的三条合法编码。Mask 只保留 opcode + fmt[26:25]；
// rm 与操作数不参与匹配（rm 的保留值由执行器按 F 扩展同一判据拒绝）。
var fmaAccEntries = []*isa.Entry{
	{Name: "th.fma.acc.s", Match: 0x0000_005b, Mask: 0x0600_007f, Fmt: isa.FmtR4, Ext: "Custom", Len: 4},
	{Name: "th.fma.acc.d", Match: 0x0200_005b, Mask: 0x0600_007f, Fmt: isa.FmtR4, Ext: "Custom", Len: 4},
	{Name: "th.fma.acc.h", Match: 0x0400_005b, Mask: 0x0600_007f, Fmt: isa.FmtR4, Ext: "Custom", Len: 4},
}

func init() {
	isa.AddEntries(fmaAccEntries...)
	// .h 与 fmadd.h 同口径：FXCR.BP16=1 时按 bfloat16 解释。
	Register("th.fma.acc.s", fpFMA(fmtS, false, false))
	Register("th.fma.acc.d", fpFMA(fmtD, false, false))
	Register("th.fma.acc.h", fpHFmt(func(f *fpFmt) ExecFn { return fpFMA(f, false, false) }))
}
