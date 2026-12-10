// 本文件实现 OPENPIF ISS 的厂商（XThead）扩展：译码条目、执行器与门控。
//
// 覆盖指令（全部是 32 位 custom-0 编码，opcode=0x0b）：
//
//	整数/位操作  th.ext th.extu th.ff0 th.ff1 th.rev th.revw th.tst th.tstnbz
//	乘累加      th.mula th.muls th.mulah th.mulsh th.mulaw th.mulsw（XTheadMac）
//	索引访存    th.lrb th.lrh th.lrw th.lrd th.lrbu th.lrhu th.lrwu
//	            th.srb th.srh th.srw th.srd
//	双寄存器访存 th.ldd th.lwd th.lwud th.sdd th.swd（XTheadMemPair）
//	Cache 维护  th.dcache.call th.dcache.ciall th.dcache.iall
//	            th.icache.iall th.icache.ialls th.icache.iva th.dcache.civa
//	            th.dcache.cva th.dcache.cipa th.dcache.cpal1 th.dcache.cval1
//	            th.dcache.cpa th.dcache.ipa            （按 PA 单行 clean / invalid）
//	            th.l2cache.call th.l2cache.iall th.l2cache.ciall（L2 整表）
//
// 编码来源：R3S1 附录 B 的「指令格式」在转写中为位图（OCR 不可靠，与 A-31 同类），
// 因此 Match/Mask 取自 厂商 A 公开扩展规范 thead-extension-spec（XTheadBb / XTheadBs /
// XTheadMemIdx / XTheadCmo），并与 GNU binutils opcodes/riscv-opc.c 的 DECLARE_INSN
// 逐条对照（MATCH_TH_* / MASK_TH_*）。`iss_matrix_isa.md` 中标 NEEDS_SPEC 的条目
// 在此按公开规范冻结编码；若后续 PDF 目视结果不同，以 PDF 为准。
//
// 门控（R3S1 §3.2 开篇 PDF p50；§18.4 PDF p317）：
//   - 算术/位操作/访存类：MXSTATUS.CUSTISAEE==1 且 COPINSTEE==0 才可执行；
//   - Cache 维护类：CUSTISAEE 与 COPINSTEE 恰一为 1；
//   - 任一条件不满足 → 非法指令异常（cause=2，mtval=原始编码）。
//
// `COPINSTEE` 位号在 R3S1 中同样只存于图 19.28（A-31），本实现不建模，按复位 0 处理，
// 因此 Cache 类的「恰一为 1」退化为 CUSTISAEE==1，与算术/访存类同判。
//
// 本波次未实现的厂商子族（留待后续轨道，矩阵见 iss_matrix_isa.md §2）：
//   - XTheadArith（ADDSL/MULA/MULS/MULAW/MULSW/MULAH/MULSH/SRRI/SRRIW）与
//     XTheadCondMov（MVEQZ/MVNEZ）：本任务未列入，且部分条目在手册中为 NEEDS_SPEC；
//   - XTheadMemIdx 的「基地址自增」IA/IB 形式、无符号索引 LUR*/SUR*、其余宽度变体；
//   - XTheadFMemIdx、XTheadSync（尚未实现）；
//   - XTheadCmo：2026-11-13 第二波补齐 dcache.csw/cisw/isw 与 icache.ipa
//     （编码取证 official_compat.h + C906 译码器），五条均为 no-op 的门控执行器。
//     同日补齐了 dcache.iall /
//     dcache.cva / icache.ialls（见上）；dcache.iall/icache.ialls 在 RTL 侧
//     有真实 cacheop 动作，但功能级 ISS 无 Cache 层次 → 架构可见效果仍为 no-op。
//   - XTheadFp16 归 FP 轨（且不受本门控，PDF p50）；XTheadCop 为 OUT_OF_SCOPE（表 3.12）。
//
// @spec-ref R3S1 §3.2（PDF p50–p58）、§18.4（PDF p317）、§18.3.13/§18.3.34/§18.3.37/
// §18.3.42/§18.3.57（MemPair 五条）；spec/ip/isa.md §1.3、§2.9–§2.10；
// spec/ip/cache_mmu.md §4；thead-extension-spec（XTheadBb/Bs/MemIdx/Cmo/MemPair）
// @agent-caution
//   - 本文件不修改 core.go：只通过 RegisterGated 注册门控执行器，并通过 isa.AddEntries
//     在 init 阶段合入译码条目（AddEntries 仅允许 init 阶段调用）。
//   - Entry.Fmt 取 FmtCustom 时 Insn 不填充 Rd/Rs1/Rs2（契约冻结行为），
//     本文件的执行器一律从 in.Raw 自行取字段。
package cpu

import (
	"math/bits"

	"openpif/iss/internal/isa"
)

// ── 门控 ────────────────────────────────────────────────────────────

// MXStatusCustISAEEBit 是 MXSTATUS 中 CUSTISAEE 的位号。
//
// R3S1 只以位图（图 19.28）给出该位号，仓库假设 A-31 记为 UNKNOWN；此处取 22，
// 依据是 厂商 A 公开规范 th.sxstatus.CUSTISAEE（bit 22）与 QEMU 的
// MXSTATUS_CUSTISAEE 定义，属 **OCR/外部规范推定，需核对 PDF**。
// 若核对结果不同，只需改此常量：门控判据从 CSR 读数，不散落在执行器里。
var MXStatusCustISAEEBit = 22

// custExtGateOverride 是门控的显式覆盖，仅供单元测试与集成过渡使用。
// nil 表示走默认判据（读 mxstatus CSR）。
var custExtGateOverride func(c *Core) bool

// SetCustExtGateOverride 安装/清除厂商扩展门控的显式覆盖。
//
// fn==nil 时恢复默认判据（MXSTATUS.CUSTISAEE）。该钩子只在 CSR 侧尚未建模
// mxstatus 位域（A-31 WIP）时供测试与集成方使用；生产路径必须保持 nil。
func SetCustExtGateOverride(fn func(c *Core) bool) { custExtGateOverride = fn }

// CustExtEnabled 返回当前 hart 上厂商扩展是否使能。
//
// 默认判据：从 mxstatus（CSR 0x7C0）读取 MXStatusCustISAEEBit。
// CSR 轨当前把 mxstatus 实现为 Mask=0 的哑寄存器（读到 0），因此默认结果是「关闭」，
// 恰好符合 A-31 的 WIP 状态；位域转录完成后本函数自动跟随 CSR 写路径。
func CustExtEnabled(c *Core) bool {
	if c == nil {
		return false
	}
	if custExtGateOverride != nil {
		return custExtGateOverride(c)
	}
	if MXStatusCustISAEEBit < 0 || MXStatusCustISAEEBit > 63 {
		return false
	}
	v, ok := c.CSRRead(isa.CSRMxstatus)
	if !ok {
		return false
	}
	return v&(1<<uint(MXStatusCustISAEEBit)) != 0
}

// RegisterGated 注册一个受门控的执行器。
//
// enableFn 在每次执行前求值；返回 false 时投递非法指令异常（cause=2，
// mtval=原始编码）且不执行 fn。name 与 Register 的约束一致，重复注册会 panic。
// enableFn 为 nil 属编程错误，同样 panic。
func RegisterGated(name string, fn ExecFn, enableFn func(c *Core) bool) {
	if enableFn == nil {
		panic("cpu: RegisterGated(" + name + ") 的使能函数为 nil")
	}
	Register(name, func(c *Core, in *isa.Insn) error {
		if !enableFn(c) {
			return c.illegalInsn(in)
		}
		return fn(c, in)
	})
}

// ── 译码条目 ────────────────────────────────────────────────────────

// xtEnt 构造一条厂商扩展条目。厂商指令统一为 32 位 custom-0、FmtCustom。
func xtEnt(name string, match, mask uint32) *isa.Entry {
	return &isa.Entry{
		Name:  name,
		Match: match,
		Mask:  mask,
		Fmt:   isa.FmtCustom,
		Ext:   isa.ExtNameXThead,
		Len:   4,
	}
}

// custExtEntries 是本波次实现的厂商扩展指令条目。
//
// 各条 Match/Mask 与 binutils riscv-opc.h 的 MATCH_TH_*/MASK_TH_* 一一对应：
//   - XTheadBb/Bs 位操作：funct3 + funct7（或 funct6+imm6）定位；
//   - XTheadMemIdx 索引访存：funct3(4/5) + bits31:27 + 可变 rs2/imm2(bits26:25)；
//   - XTheadCmo：funct3=0 + bits31:20 选择 + 可变 rs1。
//
// 掩码只固定真正编码了语义的位：例如 th.lrb 的 bits26:25 是 imm2（移位量），
// 不能进掩码，否则同一指令的不同移位量会被译码成不同条目。
var custExtEntries = []*isa.Entry{
	// ── XTheadBb：位段提取 ───────────────────────────────────────
	// th.ext  rd, rs1, imm1, imm2（imm1=bits31:26 为高位，imm2=bits25:20 为低位）。
	xtEnt("th.ext", 0x0000200b, 0x0000707f),
	xtEnt("th.extu", 0x0000300b, 0x0000707f),

	// ── XTheadBb：前导位/字节序/零字节测试 ──────────────────────
	xtEnt("th.ff0", 0x8400100b, 0xfff0707f),
	xtEnt("th.ff1", 0x8600100b, 0xfff0707f),
	xtEnt("th.rev", 0x8200100b, 0xfff0707f),
	xtEnt("th.revw", 0x9000100b, 0xfff0707f),
	xtEnt("th.tstnbz", 0x8000100b, 0xfff0707f),

	// ── XTheadBs：单比特测试（imm6=bits25:20 可变）────────────────
	xtEnt("th.tst", 0x8800100b, 0xfc00707f),

	// ── XTheadMac：乘累加（thead-extension-spec 第 12 章 / R3S1 §18.3）─────
	//   rd = rd ± (rs1 × rs2)，funct7（bits31:25）选操作：
	//     0010000 mula / 0010001 muls / 0010010 mulaw / 0010011 mulsw /
	//     0010100 mulah / 0010101 mulsh。
	//   编码取证：binutils include/opcode/riscv-opc.h 的 MATCH_TH_MULA/MULS/
	//   MULAW/MULSW/MULAH/MULSH（掩码 0xfe00707f）与公开规范 PDF 的位图逐位一致。
	xtEnt("th.mula", 0x2000100b, 0xfe00707f),
	xtEnt("th.muls", 0x2200100b, 0xfe00707f),
	xtEnt("th.mulaw", 0x2400100b, 0xfe00707f),
	xtEnt("th.mulsw", 0x2600100b, 0xfe00707f),
	xtEnt("th.mulah", 0x2800100b, 0xfe00707f),
	xtEnt("th.mulsh", 0x2a00100b, 0xfe00707f),

	// ── XTheadMemIdx：索引寻址 load（funct3=4）───────────────────
	// addr = rs1 + (rs2 << imm2)；bits31:27 选择宽度/符号，bits26:25 为 imm2。
	xtEnt("th.lrb", 0x0000400b, 0xf800707f),
	xtEnt("th.lrh", 0x2000400b, 0xf800707f),
	xtEnt("th.lrw", 0x4000400b, 0xf800707f),
	xtEnt("th.lrd", 0x6000400b, 0xf800707f),
	xtEnt("th.lrbu", 0x8000400b, 0xf800707f),
	xtEnt("th.lrhu", 0xa000400b, 0xf800707f),
	xtEnt("th.lrwu", 0xc000400b, 0xf800707f),

	// ── XTheadMemIdx：索引寻址 store（funct3=5，被存值在 rd）──────
	xtEnt("th.srb", 0x0000500b, 0xf800707f),
	xtEnt("th.srh", 0x2000500b, 0xf800707f),
	xtEnt("th.srw", 0x4000500b, 0xf800707f),
	xtEnt("th.srd", 0x6000500b, 0xf800707f),

	// ── XTheadMemIdx 的 UR 族（索引 zero_extend(rs2)）：选择子 = LR*/SR* + 2 ──
	xtEnt("th.lurb", 0x1000400b, 0xf800707f),
	xtEnt("th.lurh", 0x3000400b, 0xf800707f),
	xtEnt("th.lurw", 0x5000400b, 0xf800707f),
	xtEnt("th.lurd", 0x7000400b, 0xf800707f),
	xtEnt("th.lurbu", 0x9000400b, 0xf800707f),
	xtEnt("th.lurhu", 0xb000400b, 0xf800707f),
	xtEnt("th.lurwu", 0xd000400b, 0xf800707f),
	xtEnt("th.surb", 0x1000500b, 0xf800707f),
	xtEnt("th.surh", 0x3000500b, 0xf800707f),
	xtEnt("th.surw", 0x5000500b, 0xf800707f),
	xtEnt("th.surd", 0x7000500b, 0xf800707f),

	// ── XTheadMemPair：双寄存器访存（funct3=100 load / 101 store）──────
	// 编码布局（thead-extension-spec 第 10 章 = R3S1 §18.3.13/34/37/42/57）：
	//   bits31:27 = 11111(ldd/sdd) / 11110(lwud) / 11100(lwd/swd)
	//   bits26:25 = imm2（**位移量**，不是寄存器）；bits24:20 = rd2；
	//   bits19:15 = rs1（基址）；bits11:7 = rd1。
	//   地址 = rs1 + (zero_extend(imm2) << 4（64 位对）或 << 3（32 位对））。
	//   被存/被读的两个寄存器：rd1（bits11:7）与 rd2（bits24:20）。
	xtEnt("th.ldd", 0xf800400b, 0xf800707f),
	xtEnt("th.lwd", 0xe000400b, 0xf800707f),
	xtEnt("th.lwud", 0xf000400b, 0xf800707f),
	xtEnt("th.sdd", 0xf800500b, 0xf800707f),
	xtEnt("th.swd", 0xe000500b, 0xf800707f),

	// ── XTheadCmo：Cache 维护（funct3=0，bits31:20 选择操作）──────
	// 无 rs1 的指令用全 32 位精确匹配；带 rs1 的指令掩码放开 bits19:15。
	// 编码布局与 厂商 A C906 `aq_idu_id_decd.v` 的 Cache 扩展译码器逐条一致：
	// {inst[25]=有 rs1, inst[24:20]=操作号, inst[19:15]=rs1}。
	xtEnt("th.icache.iall", 0x0100000b, 0xffffffff),
	// icache.ialls = bits24:20=10001 → 0x0110000b（整表失效 + 广播，单核下等价
	// IALL）；编码取证同上（MATCH_ICACHE_IALLS）。
	xtEnt("th.icache.ialls", 0x0110000b, 0xffffffff),
	xtEnt("th.icache.iva", 0x0300000b, 0xfff07fff),
	// 整表 D-cache 维护（thead-extension-spec §3.1.1/§3.1.2 = R3S1 §18.4.1/§18.4.2）：
	//   dcache.call  = bits24:20=00001 → 0x0010000b（clean all，保留行有效）
	//   dcache.ciall = bits24:20=00011 → 0x0030000b（clean + invalidate all）
	xtEnt("th.dcache.call", 0x0010000b, 0xffffffff),
	//   dcache.iall = bits24:20=00010 → 0x0020000b（invalidate all，不写回）。
	//   编码取证：binutils include/opcode/riscv-opc.h 的 MATCH_DCACHE_IALL
	//   （上游 XTheadCmo 补丁，2022-04，RISC-V psABI 之外的 vendor 编码），
	//   与 utils/run_vendor_tb.sh 的 official_compat.h 的 x2 选择子一致。
	//   **不是** 0x0040_000b —— `plan/xthead_gaps_patch.md` §3.2 的该值
	//   与 binutils/compat 头不符，已在本波按上游修正。
	xtEnt("th.dcache.iall", 0x0020000b, 0xffffffff),
	xtEnt("th.dcache.ciall", 0x0030000b, 0xffffffff),
	xtEnt("th.dcache.civa", 0x0270000b, 0xfff07fff),
	xtEnt("th.dcache.cipa", 0x02b0000b, 0xfff07fff),
	xtEnt("th.dcache.cpal1", 0x0280000b, 0xfff07fff),
	xtEnt("th.dcache.cval1", 0x0240000b, 0xfff07fff),
	// 按虚拟地址单行 clean（作用域含 L2CACHE，R3S1 表 3.9）；编码取证同
	// MATCH_DCACHE_CVA（bits31:25=0000001、bits24:20=00101、rs1 自由）。
	xtEnt("th.dcache.cva", 0x0250000b, 0xfff07fff),
	// 按物理地址的单行 clean / invalidate（作用域含 L2CACHE，R3S1 表 3.9）：
	// 与已有的 cipa（clean+invalidate）合起来覆盖 L2 的 3 个单行 CMO 子操作。
	xtEnt("th.dcache.cpa", 0x0290000b, 0xfff07fff),
	xtEnt("th.dcache.ipa", 0x02a0000b, 0xfff07fff),
	// set/way 三条 + 按 VA/PA 的单行失效 2 条（2026-11-13 第二波）。
	//   选择子在 bits24:20（bits31:25 = 0000001）：csw=001、isw=010、cisw=011、
	//   iva=110、icache.ipa=0x18。rd 固定 0、rs1 自由（掩码 0xfff07fff）。
	//   与 utils/run_vendor_tb.sh 的 official_compat.h（TH_CMO_LINE 宏）逐值
	//   一致；厂商 A C906 RTL 的 Cache 译码器同构（{inst[25]=有 rs1,
	//   inst[24:20]=操作号, inst[19:15]=rs1}）。
	xtEnt("th.dcache.csw", 0x0210000b, 0xfff07fff),
	xtEnt("th.dcache.isw", 0x0220000b, 0xfff07fff),
	xtEnt("th.dcache.cisw", 0x0230000b, 0xfff07fff),
	xtEnt("th.dcache.iva", 0x0260000b, 0xfff07fff),
	xtEnt("th.icache.ipa", 0x0380000b, 0xfff07fff),
	// L2 整表 CMO：R3S1 附录 B-4 未收录（手册只到 DCACHE.CSW/ICACHE.IPA），
	// 编码取自 厂商 A C906 RTL 的 l2cache.call/iall/ciall 译码。
	xtEnt("th.l2cache.call", 0x0150000b, 0xffffffff),
	xtEnt("th.l2cache.iall", 0x0160000b, 0xffffffff),
	xtEnt("th.l2cache.ciall", 0x0170000b, 0xffffffff),

	// ── XTheadSync：4 条内存序/指令序屏障（2026-11-13，crt0 退出路径必需）──
	//   编码布局（厂商 A binutils 2.35 汇编 + objdump 双向取证）：
	//     bits31:25 = 0000000、funct3 = 000、rd = 0、rs1 = 0、opcode = custom-0；
	//     **bits24:20 是操作选择子**：24=sync / 25=sync.s / 26=sync.i /
	//     27=sync.is（0x0180_000b / 0x0190_000b / 0x01a0_000b / 0x01b0_000b）。
	//   选择子占的是 rs2 的位段，但它**不是寄存器号**，因此整条编码全固定：
	//   四条都用全 32 bit 精确匹配（Mask = ^0）。注意不能「放开 bits24:20 +
	//   Match 保留该位」—— scan 的判据是 `raw & Mask == Match`，被掩掉的位
	//   必须从 Match 里清零，否则永不命中（RTL 侧同一张表同样规则）。
	//   功能级 ISS 没有乱序访存与指令缓存，因此四条的**执行体都是 nop**；
	//   但它们是**顺序点**（在 RTL 侧并入 ex_is_sys，sync.i/sync.is 另触发
	//   L1I 整表失效），并且和所有厂商指令一样受 CUSTISAEE 门控 ——
	//   门控关闭时必须投递非法指令（与 RTL 的 ex_xt_illegal 同判据）。
	xtEnt("th.sync", 0x0180000b, 0xffffffff),
	xtEnt("th.sync.s", 0x0190000b, 0xffffffff),
	xtEnt("th.sync.i", 0x01a0000b, 0xffffffff),
	xtEnt("th.sync.is", 0x01b0000b, 0xffffffff),

	// ── XTheadCondMov：2 条条件搬移（2026-11-13）─────────────────────────
	//   编码（厂商 A binutils 2.35 汇编 + objdump 双向取证）：
	//     custom-0、funct3 = 001、bits31:25 = 0100000(mveqz) / 0100001(mvnez)、
	//     rs2 = 条件操作数、rs1 = 被搬值、rd = 目的：
	//       mveqz rd, rs1, rs2 → 0x4000_100b（掩码 0xfe00_707f）
	//       mvnez rd, rs1, rs2 → 0x4200_100b
	//   语义（厂商标定用例 C906_THEAD_ISA_EXTENSION.s 的 mveqz/mvnez 段取证）：
	//     条件成立时 rd ← rs1，**不成立时 rd 保持不变**（不是写 0）；
	//     `mveqz x7,x8,x4`（x4 非零）之后用例断言 x7 仍是旧值。
	//   与 XTheadMac（同 funct3=001，bits31:25 = 00100xx）不重叠。
	xtEnt("th.mveqz", 0x4000100b, 0xfe00707f),
	xtEnt("th.mvnez", 0x4200100b, 0xfe00707f),

	// ── XTheadMemIdx 的 IA/IB 形式 22 条（2026-11-13）───────────────────
	//   位域（thead-extension-spec §9.1.1～§9.1.22）：bits31:27 = 选择子、
	//   bits26:25 = imm2（移位量）、**bits24:20 = imm5（5 bit 有符号立即数）**、
	//   bits19:15 = rs1、funct3 = 100(load)/101(store)、bits11:7 = rd。
	//   选择子 = 同宽度 LR*/SR* 的选择子 + 1(IB) / +3(IA)：1..27 的全部奇数。
	//   掩码 0xf800707f：固定选择子 + funct3 + opcode，放开 imm2/imm5/rs1/rd。
	xtEnt("th.lbib", 0x0800400b, 0xf800707f),
	xtEnt("th.lbia", 0x1800400b, 0xf800707f),
	xtEnt("th.lhib", 0x2800400b, 0xf800707f),
	xtEnt("th.lhia", 0x3800400b, 0xf800707f),
	xtEnt("th.lwib", 0x4800400b, 0xf800707f),
	xtEnt("th.lwia", 0x5800400b, 0xf800707f),
	xtEnt("th.ldib", 0x6800400b, 0xf800707f),
	xtEnt("th.ldia", 0x7800400b, 0xf800707f),
	xtEnt("th.lbuib", 0x8800400b, 0xf800707f),
	xtEnt("th.lbuia", 0x9800400b, 0xf800707f),
	xtEnt("th.lhuib", 0xa800400b, 0xf800707f),
	xtEnt("th.lhuia", 0xb800400b, 0xf800707f),
	xtEnt("th.lwuib", 0xc800400b, 0xf800707f),
	xtEnt("th.lwuia", 0xd800400b, 0xf800707f),
	xtEnt("th.sbib", 0x0800500b, 0xf800707f),
	xtEnt("th.sbia", 0x1800500b, 0xf800707f),
	xtEnt("th.shib", 0x2800500b, 0xf800707f),
	xtEnt("th.shia", 0x3800500b, 0xf800707f),
	xtEnt("th.swib", 0x4800500b, 0xf800707f),
	xtEnt("th.swia", 0x5800500b, 0xf800707f),
	xtEnt("th.sdib", 0x6800500b, 0xf800707f),
	xtEnt("th.sdia", 0x7800500b, 0xf800707f),

	// ── FMemIdx（浮点索引访存）8 条（2026-11-13）────────────────────────
	//   位域与整数 LR*/UR 同构：bits31:27 选择子（rw=8/urw=10/rd=12/urd=14）、
	//   bits26:25 = imm2、bits19:15 = rs1、**bits24:20 = rs2 = 索引寄存器**、
	//   funct3 = 110(load)/111(store)、**bits11:7 = rd = FPR 号**。
	//   注意与普通 fsw 的差别：**fsw 的数据在 rs2 槽位，FMemIdx store 的数据在
	//   rd 槽位**（rs2 被索引占用）。
	//   地址：addr = rs1 + (idx << imm2)，UR 族 idx = zero_extend(rs2)。
	//   编码取证：ISA_THEAD 反汇编 flrw=0x4001e78b / flurw=0x5041e78b /
	//   flrd=0x6001e78b / flurd=0x7041e78b（掩码 0xf800_707f）。
	xtEnt("th.flrw", 0x4000600b, 0xf800707f),
	xtEnt("th.flurw", 0x5000600b, 0xf800707f),
	xtEnt("th.flrd", 0x6000600b, 0xf800707f),
	xtEnt("th.flurd", 0x7000600b, 0xf800707f),
	xtEnt("th.fsrw", 0x4000700b, 0xf800707f),
	xtEnt("th.fsurw", 0x5000700b, 0xf800707f),
	xtEnt("th.fsrd", 0x6000700b, 0xf800707f),
	xtEnt("th.fsurd", 0x7000700b, 0xf800707f),

	// ── XTheadBa：th.addsl rd, rs1, rs2, imm2（2026-11-13）──────────────
	//   编码（§5.1.1 位图 + 厂商 A objdump）：custom-0、funct3=001、
	//   bits31:27 = 00000、bits26:25 = imm2、rs2 = bits24:20、rs1 = bits19:15、
	//   rd = bits11:7 ⇒ Mask 0xf800707f / Match 0x0000100b（imm2 在掩码之外，
	//   否则只能命中 imm2=2 一种形态）。
	//   语义：reg[rd] := reg[rs1] + (reg[rs2] << imm2)；无标志位、无异常、全特权级。
	xtEnt("th.addsl", 0x0000100b, 0xf800707f),

	// ── XTheadBb：两条循环右移（2026-11-13）────────────────────────────
	//   th.srri  rd, rs1, imm6：bits31:26 = 000100、imm6 = bits25:20、funct3=001
	//     ⇒ Mask 0xfc00707f / Match 0x1000100b（取证 srri=0x10d3138b）。
	//   th.srriw rd, rs1, imm5：bits31:26 = 000101、bit25=0、imm5 = bits24:20
	//     ⇒ Mask 0xfe00707f / Match 0x1400100b（取证 srriw=0x14d3138b）。
	xtEnt("th.srri", 0x1000100b, 0xfc00707f),
	xtEnt("th.srriw", 0x1400100b, 0xfe00707f),
}

// init 注册译码条目与门控执行器。
//
// 条目必须在 init 阶段合表（isa.AddEntries 的运行期调用无并发保护）；
// 执行器名与条目 Name 逐字一致，否则 TestAllInScopeHaveHandlers 会报缺口。
func init() {
	isa.AddEntries(custExtEntries...)

	RegisterGated("th.ext", execThExt, CustExtEnabled)
	RegisterGated("th.extu", execThExtu, CustExtEnabled)
	RegisterGated("th.ff0", execThFF0, CustExtEnabled)
	RegisterGated("th.ff1", execThFF1, CustExtEnabled)
	RegisterGated("th.rev", execThRev, CustExtEnabled)
	RegisterGated("th.revw", execThRevW, CustExtEnabled)
	RegisterGated("th.tst", execThTst, CustExtEnabled)
	RegisterGated("th.tstnbz", execThTstNbz, CustExtEnabled)

	// ── XTheadMac：六条乘累加（rd 同时是累积源）────────────────────────
	RegisterGated("th.mula", func(c *Core, in *isa.Insn) error {
		return xtMac(c, in, macMode{Sub: false, Kind: macD})
	}, CustExtEnabled)
	RegisterGated("th.muls", func(c *Core, in *isa.Insn) error {
		return xtMac(c, in, macMode{Sub: true, Kind: macD})
	}, CustExtEnabled)
	RegisterGated("th.mulaw", func(c *Core, in *isa.Insn) error {
		return xtMac(c, in, macMode{Sub: false, Kind: macW})
	}, CustExtEnabled)
	RegisterGated("th.mulsw", func(c *Core, in *isa.Insn) error {
		return xtMac(c, in, macMode{Sub: true, Kind: macW})
	}, CustExtEnabled)
	RegisterGated("th.mulah", func(c *Core, in *isa.Insn) error {
		return xtMac(c, in, macMode{Sub: false, Kind: macH})
	}, CustExtEnabled)
	RegisterGated("th.mulsh", func(c *Core, in *isa.Insn) error {
		return xtMac(c, in, macMode{Sub: true, Kind: macH})
	}, CustExtEnabled)

	RegisterGated("th.lrb", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 1, true, false)
	}, CustExtEnabled)
	RegisterGated("th.lrh", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 2, true, false)
	}, CustExtEnabled)
	RegisterGated("th.lrw", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 4, true, false)
	}, CustExtEnabled)
	RegisterGated("th.lrd", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 8, true, false)
	}, CustExtEnabled)
	RegisterGated("th.lrbu", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 1, false, false)
	}, CustExtEnabled)
	RegisterGated("th.lrhu", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 2, false, false)
	}, CustExtEnabled)
	RegisterGated("th.lrwu", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 4, false, false)
	}, CustExtEnabled)

	RegisterGated("th.srb", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 1, false)
	}, CustExtEnabled)
	RegisterGated("th.srh", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 2, false)
	}, CustExtEnabled)
	RegisterGated("th.srw", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 4, false)
	}, CustExtEnabled)
	RegisterGated("th.srd", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 8, false)
	}, CustExtEnabled)

	// ── UR 族：与 LR*/SR* 同构，索引 zero_extend(rs2) ───────────────────
	RegisterGated("th.lurb", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 1, true, true)
	}, CustExtEnabled)
	RegisterGated("th.lurh", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 2, true, true)
	}, CustExtEnabled)
	RegisterGated("th.lurw", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 4, true, true)
	}, CustExtEnabled)
	RegisterGated("th.lurd", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 8, true, true)
	}, CustExtEnabled)
	RegisterGated("th.lurbu", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 1, false, true)
	}, CustExtEnabled)
	RegisterGated("th.lurhu", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 2, false, true)
	}, CustExtEnabled)
	RegisterGated("th.lurwu", func(c *Core, in *isa.Insn) error {
		return xtIndexedLoad(c, in, 4, false, true)
	}, CustExtEnabled)
	RegisterGated("th.surb", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 1, true)
	}, CustExtEnabled)
	RegisterGated("th.surh", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 2, true)
	}, CustExtEnabled)
	RegisterGated("th.surw", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 4, true)
	}, CustExtEnabled)
	RegisterGated("th.surd", func(c *Core, in *isa.Insn) error {
		return xtIndexedStore(c, in, 8, true)
	}, CustExtEnabled)

	// ── XTheadMemPair：rd1（bits11:7）与 rd2（bits24:20）成对访存 ──────
	RegisterGated("th.ldd", func(c *Core, in *isa.Insn) error {
		return xtMemPairLoad(c, in, 8, false)
	}, CustExtEnabled)
	RegisterGated("th.lwd", func(c *Core, in *isa.Insn) error {
		return xtMemPairLoad(c, in, 4, true)
	}, CustExtEnabled)
	RegisterGated("th.lwud", func(c *Core, in *isa.Insn) error {
		return xtMemPairLoad(c, in, 4, false)
	}, CustExtEnabled)
	RegisterGated("th.sdd", func(c *Core, in *isa.Insn) error {
		return xtMemPairStore(c, in, 8)
	}, CustExtEnabled)
	RegisterGated("th.swd", func(c *Core, in *isa.Insn) error {
		return xtMemPairStore(c, in, 4)
	}, CustExtEnabled)

	RegisterGated("th.icache.iall", execThCacheOp, CustExtEnabled)
	RegisterGated("th.icache.ialls", execThCacheOp, CustExtEnabled)
	RegisterGated("th.icache.iva", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.call", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.iall", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.ciall", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.cva", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.civa", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.cipa", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.cpal1", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.cval1", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.cpa", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.ipa", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.csw", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.isw", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.cisw", execThCacheOp, CustExtEnabled)
	RegisterGated("th.dcache.iva", execThCacheOp, CustExtEnabled)
	RegisterGated("th.icache.ipa", execThCacheOp, CustExtEnabled)
	RegisterGated("th.l2cache.call", execThCacheOp, CustExtEnabled)
	RegisterGated("th.l2cache.iall", execThCacheOp, CustExtEnabled)
	RegisterGated("th.l2cache.ciall", execThCacheOp, CustExtEnabled)

	// ── XTheadSync：四条屏障（U 态合法；只受 CUSTISAEE 门控）────────
	RegisterGated("th.sync", execThSync, CustExtEnabled)
	RegisterGated("th.sync.s", execThSync, CustExtEnabled)
	RegisterGated("th.sync.i", execThSync, CustExtEnabled)
	RegisterGated("th.sync.is", execThSync, CustExtEnabled)

	// ── XTheadCondMov：rd 无条件写回 cond ? rs1 : rd（等价于条件搬移）────
	RegisterGated("th.mveqz", func(c *Core, in *isa.Insn) error {
		return xtCondMov(c, in, true)
	}, CustExtEnabled)
	RegisterGated("th.mvnez", func(c *Core, in *isa.Insn) error {
		return xtCondMov(c, in, false)
	}, CustExtEnabled)

	// ── XTheadMemIdx IA/IB 22 条 ────────────────────────────────────────
	RegisterGated("th.lbib", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 1, true, false)
	}, CustExtEnabled)
	RegisterGated("th.lbia", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 1, true, true)
	}, CustExtEnabled)
	RegisterGated("th.lhib", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 2, true, false)
	}, CustExtEnabled)
	RegisterGated("th.lhia", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 2, true, true)
	}, CustExtEnabled)
	RegisterGated("th.lwib", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 4, true, false)
	}, CustExtEnabled)
	RegisterGated("th.lwia", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 4, true, true)
	}, CustExtEnabled)
	RegisterGated("th.ldib", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 8, true, false)
	}, CustExtEnabled)
	RegisterGated("th.ldia", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 8, true, true)
	}, CustExtEnabled)
	RegisterGated("th.lbuib", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 1, false, false)
	}, CustExtEnabled)
	RegisterGated("th.lbuia", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 1, false, true)
	}, CustExtEnabled)
	RegisterGated("th.lhuib", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 2, false, false)
	}, CustExtEnabled)
	RegisterGated("th.lhuia", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 2, false, true)
	}, CustExtEnabled)
	RegisterGated("th.lwuib", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 4, false, false)
	}, CustExtEnabled)
	RegisterGated("th.lwuia", func(c *Core, in *isa.Insn) error {
		return xtIdxLoad(c, in, 4, false, true)
	}, CustExtEnabled)
	RegisterGated("th.sbib", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 1, false)
	}, CustExtEnabled)
	RegisterGated("th.sbia", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 1, true)
	}, CustExtEnabled)
	RegisterGated("th.shib", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 2, false)
	}, CustExtEnabled)
	RegisterGated("th.shia", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 2, true)
	}, CustExtEnabled)
	RegisterGated("th.swib", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 4, false)
	}, CustExtEnabled)
	RegisterGated("th.swia", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 4, true)
	}, CustExtEnabled)
	RegisterGated("th.sdib", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 8, false)
	}, CustExtEnabled)
	RegisterGated("th.sdia", func(c *Core, in *isa.Insn) error {
		return xtIdxStore(c, in, 8, true)
	}, CustExtEnabled)

	// ── FMemIdx 8 条（load → FPR / store ← FPR[rd]）────────────────────
	RegisterGated("th.flrw", func(c *Core, in *isa.Insn) error {
		return xtFpIdxLoad(c, in, 4, fmtS, false)
	}, CustExtEnabled)
	RegisterGated("th.flurw", func(c *Core, in *isa.Insn) error {
		return xtFpIdxLoad(c, in, 4, fmtS, true)
	}, CustExtEnabled)
	RegisterGated("th.flrd", func(c *Core, in *isa.Insn) error {
		return xtFpIdxLoad(c, in, 8, fmtD, false)
	}, CustExtEnabled)
	RegisterGated("th.flurd", func(c *Core, in *isa.Insn) error {
		return xtFpIdxLoad(c, in, 8, fmtD, true)
	}, CustExtEnabled)
	RegisterGated("th.fsrw", func(c *Core, in *isa.Insn) error {
		return xtFpIdxStore(c, in, 4, false)
	}, CustExtEnabled)
	RegisterGated("th.fsurw", func(c *Core, in *isa.Insn) error {
		return xtFpIdxStore(c, in, 4, true)
	}, CustExtEnabled)
	RegisterGated("th.fsrd", func(c *Core, in *isa.Insn) error {
		return xtFpIdxStore(c, in, 8, false)
	}, CustExtEnabled)
	RegisterGated("th.fsurd", func(c *Core, in *isa.Insn) error {
		return xtFpIdxStore(c, in, 8, true)
	}, CustExtEnabled)

	// ── XTheadBa：addsl ────────────────────────────────────────────────
	RegisterGated("th.addsl", execThAddsl, CustExtEnabled)
	// ── XTheadBb：srri / srriw（循环右移）───────────────────────────────
	RegisterGated("th.srri", func(c *Core, in *isa.Insn) error {
		return xtSrri(c, in, false)
	}, CustExtEnabled)
	RegisterGated("th.srriw", func(c *Core, in *isa.Insn) error {
		return xtSrri(c, in, true)
	}, CustExtEnabled)
}

// ── 字段提取 ────────────────────────────────────────────────────────

// xtRd / xtRs1 / xtRs2 从原始编码取标准寄存器槽位（FmtCustom 不填充 Insn 字段）。
func xtRd(raw uint32) uint8  { return uint8((raw >> 7) & 0x1f) }
func xtRs1(raw uint32) uint8 { return uint8((raw >> 15) & 0x1f) }
func xtRs2(raw uint32) uint8 { return uint8((raw >> 20) & 0x1f) }

// xtShift 返回索引寻址的移位量 imm2（bits26:25，0..3）。
func xtShift(raw uint32) uint { return uint((raw >> 25) & 0x3) }

// xtIndexedAddr 计算 addr = rs1 + (rs2 << imm2)。x0 由 Core.SetReg 保证恒为 0。
func xtIndexedAddr(c *Core, raw uint32, zidx bool) uint64 {
	idx := c.X[xtRs2(raw)]
	if zidx {
		// UR 族（th.lurb/surb…）：索引按 zero_extend(rs2) 参与地址计算
		// （thead-extension-spec §9.1.34/§9.1.41 的 Operation 行）。
		idx = uint64(uint32(idx))
	}
	return c.X[xtRs1(raw)] + (idx << xtShift(raw))
}

// xtIdxUpdDelta 计算 IA/IB 的基址增量：sext(imm5) << imm2。
//
// imm5 是 **bits24:20 的 5 bit 有符号立即数**（不是 rs2 寄存器），imm2 是
// bits26:25 的移位次数（thead-extension-spec §9.1.1/§9.1.2 的 Operation 行）。
func xtIdxUpdDelta(raw uint32) uint64 {
	imm5 := int64(int32(uint32((raw>>20)&0x1f)<<27) >> 27) // sext5
	return uint64(imm5) << ((raw >> 25) & 0x3)
}

// xtIdxLoad 实现 IA/IB 形式的 load（th.lbia/lbib/lhia/lhib/lbuia/…/lwuib）。
//
// 语义逐行取 thead-extension-spec 的 Operation：
//
//	IA（§9.1.1 …）: rd := load[rs1];  rs1 := rs1 + (sext(imm5) << imm2)
//	IB（§9.1.2 …）: rs1 := rs1 + (sext(imm5) << imm2);  rd := load[rs1]
//
// 寄存器写回的**先后顺序按规范语句顺序**，因为它决定 retire trace 的
// 「rd/wdata」（ISS 只记录最后一次 SetReg，RTL 的 WB 主写口与之对齐）：
//   IA → 最后一次写是 rs1；IB → 最后一次写是 rd。
// 访存出错时**不**回写 rs1（IA 的 rs1 更新在 load 之后；IB 的更新虽在规范里
// 写在 load 之前，但本核按「异常不提交任何回写」的精确例外口径处理 —— 与 RTL
// 的 MEM 级例外不写回一致，定向用例不构造这种 UNPREDICTABLE 情形）。
func xtIdxLoad(c *Core, in *isa.Insn, size uint, signed, ia bool) error {
	base := c.X[xtRs1(in.Raw)]
	addr := base
	if !ia {
		addr = base + xtIdxUpdDelta(in.Raw)
	}
	v, err := c.loadMem(addr, size)
	if err != nil {
		return err
	}
	if signed {
		switch size {
		case 1:
			v = uint64(int64(int8(v)))
		case 2:
			v = uint64(int64(int16(v)))
		case 4:
			v = uint64(int64(int32(v)))
		}
	}
	if ia {
		c.SetReg(xtRd(in.Raw), v)
		c.SetReg(xtRs1(in.Raw), base+xtIdxUpdDelta(in.Raw))
	} else {
		c.SetReg(xtRs1(in.Raw), addr)
		c.SetReg(xtRd(in.Raw), v)
	}
	return nil
}

// xtIdxStore 实现 IA/IB 形式的 store（th.sbia/sbib/shia/shib/swia/swib/sdia/sdib）。
// 被存值取自 rd 槽位（与 SR* 同口径）；基址只在 store 成功后更新。
func xtIdxStore(c *Core, in *isa.Insn, size uint, ia bool) error {
	base := c.X[xtRs1(in.Raw)]
	addr := base
	if !ia {
		addr = base + xtIdxUpdDelta(in.Raw)
	}
	if err := c.storeMem(addr, size, c.X[xtRd(in.Raw)]); err != nil {
		return err
	}
	c.SetReg(xtRs1(in.Raw), base+xtIdxUpdDelta(in.Raw))
	return nil
}

// execThAddsl 实现 th.addsl：rd = rs1 + (rs2 << imm2)，imm2 = bits26:25。
//
// 规范 §5.1.1 的 Operation 就是一条加法（无进位/溢出标志、不触发异常），
// 64 位算术自然回绕；`rd` 可以与 `rs1`/`rs2` 相同（先取源再写回）。
func execThAddsl(c *Core, in *isa.Insn) error {
	sh := (in.Raw >> 25) & 0x3
	c.SetReg(xtRd(in.Raw), c.X[xtRs1(in.Raw)]+(c.X[xtRs2(in.Raw)]<<sh))
	return nil
}

// xtSrri 实现 th.srri / th.srriw（循环右移）。
//
//	srri （§6.1.1）：imm6 = bits25:20（0..63），rd = (rs1 >> imm6) | (rs1 << (64-imm6))
//	srriw（§6.1.2）：imm5 = bits24:20（0..31），32 位循环右移后 **sext.w**
//
// imm=0 时按「移位宽度 = XLEN」处理为 0，于是 (x>>0)|(x<<XLEN) = x，即原值。
//
// @agent-caution srriw 的**高 32 位**语义是 U-ISA-15（规范 Operation 字面在 64 位
//   寄存器上求值会污染高位）。本实现取「sext.w」（与其它 *W 运算一致）；厂商 A
//   gcc 生成后总用 `extu rd,rd,31,0` 掩回 32 位，因此对编译器生成代码不可观测。
func xtSrri(c *Core, in *isa.Insn, word bool) error {
	if word {
		sh := uint((in.Raw >> 20) & 0x1f)
		d := uint32(c.X[xtRs1(in.Raw)])
		rot := d>>sh | d<<((32-sh)&0x1f)
		if sh == 0 {
			rot = d // 规避 Go 的 shift-by-32（uint32 << 32 合法且有定义，这里显式写清）
		}
		c.SetReg(xtRd(in.Raw), uint64(int64(int32(rot))))
		return nil
	}
	sh := uint((in.Raw >> 20) & 0x3f)
	v := c.X[xtRs1(in.Raw)]
	var rot uint64
	if sh == 0 {
		rot = v
	} else {
		rot = v>>sh | v<<(64-sh)
	}
	c.SetReg(xtRd(in.Raw), rot)
	return nil
}

// ── FMemIdx 执行器 ──────────────────────────────────────────────────

// xtFpIdxAddr 计算 FMemIdx 的地址：rs1 + (idx << imm2)，UR 族 idx 取 zext.w。
func xtFpIdxAddr(c *Core, raw uint32, ur bool) uint64 {
	idx := c.X[xtRs2(raw)]
	if ur {
		idx = uint64(uint32(idx))
	}
	return c.X[xtRs1(raw)] + (idx << xtShift(raw))
}

// xtFpIdxLoad 实现 th.flrw/flrd/flurw/flurd：读内存后 NaN-box 写 FPR[rd]
// （rw 按 FP32 装箱、rd 原生 64 bit，与 flw/fld 同口径）。
func xtFpIdxLoad(c *Core, in *isa.Insn, size uint, f *fpFmt, ur bool) error {
	if err := fpRequire(c, in); err != nil {
		return err
	}
	v, err := c.loadMem(xtFpIdxAddr(c, in.Raw, ur), size)
	if err != nil {
		return err
	}
	fpWrite(c, xtRd(in.Raw), v, f)
	c.fpMarkDirty()
	return nil
}

// xtFpIdxStore 实现 th.fsrw/fsrd/fsurw/fsurd：把 **FPR[rd]** 的低 size 字节写回内存
// （不检查 NaN-boxing，与 fsw/fsd 同口径）。
//
// 注意与 fsw 的差别：普通 fsw 的数据在 **rs2** 槽位，FMemIdx store 的 rs2 被索引
// 占用，数据在 **rd** 槽位（bits11:7）—— 这是本族最容易写错的一点。
func xtFpIdxStore(c *Core, in *isa.Insn, size uint, ur bool) error {
	if err := fpRequire(c, in); err != nil {
		return err
	}
	if err := c.storeMem(xtFpIdxAddr(c, in.Raw, ur), size, c.F[xtRd(in.Raw)]); err != nil {
		return err
	}
	c.fpMarkDirty()
	return nil
}

// ── 位操作执行器 ────────────────────────────────────────────────────

// xtExtract 从 v 中取出 [hi:lo] 位段并零扩展，返回位段值与位宽。
//
// R3S1/公开规范只给出 Sail 写法 reg[rs1][imm1:imm2]，未定义 imm1 < imm2 的位段；
// 本实现把这种编码视为空位段（返回 0、位宽 0），避免 Go 中越界移位。
func xtExtract(v uint64, hi, lo uint) (uint64, uint) {
	if hi < lo {
		return 0, 0
	}
	width := hi - lo + 1
	if width >= 64 {
		return v, 64
	}
	return (v >> lo) & (1<<width - 1), width
}

// xtSignExtend 把 width 位的值符号扩展为 64 位；width 为 0 或 64 时原样返回。
func xtSignExtend(v uint64, width uint) uint64 {
	if width == 0 || width >= 64 {
		return v
	}
	shift := 64 - width
	return uint64(int64(v<<shift) >> shift)
}

// execThExt 实现 th.ext：取位段后符号扩展。
// 编码：funct3=010，bits31:26=imm1（高位），bits25:20=imm2（低位）。
func execThExt(c *Core, in *isa.Insn) error {
	hi := uint((in.Raw >> 26) & 0x3f)
	lo := uint((in.Raw >> 20) & 0x3f)
	v, width := xtExtract(c.X[xtRs1(in.Raw)], hi, lo)
	c.SetReg(xtRd(in.Raw), xtSignExtend(v, width))
	return nil
}

// execThExtu 实现 th.extu：取位段后零扩展（编码同 th.ext，funct3=011）。
func execThExtu(c *Core, in *isa.Insn) error {
	hi := uint((in.Raw >> 26) & 0x3f)
	lo := uint((in.Raw >> 20) & 0x3f)
	v, _ := xtExtract(c.X[xtRs1(in.Raw)], hi, lo)
	c.SetReg(xtRd(in.Raw), v)
	return nil
}

// execThFF0 实现 th.ff0：从最高位起数连续 1 的个数；全 1 返回 64。
// 等价于对 rs1 取反后的前导零计数（bits.LeadingZeros64(0)==64 恰好覆盖全 1 情形）。
func execThFF0(c *Core, in *isa.Insn) error {
	c.SetReg(xtRd(in.Raw), uint64(bits.LeadingZeros64(^c.X[xtRs1(in.Raw)])))
	return nil
}

// execThFF1 实现 th.ff1：从最高位起数连续 0 的个数；全 0 返回 64。
func execThFF1(c *Core, in *isa.Insn) error {
	c.SetReg(xtRd(in.Raw), uint64(bits.LeadingZeros64(c.X[xtRs1(in.Raw)])))
	return nil
}

// execThRev 实现 th.rev：64 位字节序反转。
func execThRev(c *Core, in *isa.Insn) error {
	c.SetReg(xtRd(in.Raw), bits.ReverseBytes64(c.X[xtRs1(in.Raw)]))
	return nil
}

// execThRevW 实现 th.revw：只反转低 32 位的字节序，结果按 32 位符号扩展（isa.md §1.3）。
func execThRevW(c *Core, in *isa.Insn) error {
	w := bits.ReverseBytes32(uint32(c.X[xtRs1(in.Raw)]))
	c.SetReg(xtRd(in.Raw), uint64(int64(int32(w))))
	return nil
}

// execThTst 实现 th.tst：被测位号 imm6 在 bits25:20，结果 0/1。
func execThTst(c *Core, in *isa.Insn) error {
	bit := (in.Raw >> 20) & 0x3f
	c.SetReg(xtRd(in.Raw), (c.X[xtRs1(in.Raw)]>>bit)&1)
	return nil
}

// execThTstNbz 实现 th.tstnbz：逐字节测试，源字节为 0 时结果对应字节置 0xff。
func execThTstNbz(c *Core, in *isa.Insn) error {
	v := c.X[xtRs1(in.Raw)]
	var out uint64
	for i := uint(0); i < 8; i++ {
		if byte(v>>(8*i)) == 0 {
			out |= uint64(0xff) << (8 * i)
		}
	}
	c.SetReg(xtRd(in.Raw), out)
	return nil
}

// ── 乘累加执行器（XTheadMac）──────────────────────────────────────────

// macKind 选择操作数/结果的宽度口径（公开规范第 12 章的 sext.w / sext.h 写法）。
type macKind int

const (
	macD macKind = iota // 双字：操作数与结果都是完整 64 位
	macW                // 字：操作数 sext.w，结果 sext.w
	macH                // 半字：操作数 sext.h（再 sext.w），结果 sext.w
)

// macMode 是 xtMac 的操作描述：Sub 选加/减，Kind 选宽度口径。
type macMode struct {
	Sub  bool
	Kind macKind
}

// xtMac 实现 th.mula / th.muls / th.mulah / th.mulsh / th.mulaw / th.mulsw。
//
// 规范 Operation（thead-extension-spec §12.1；R3S1 §18.3 同名条目）：
//
//	mula  M := reg[rs1] * reg[rs2]                  ; reg[rd] := reg[rd] + M
//	muls  M := reg[rs1] * reg[rs2]                  ; reg[rd] := reg[rd] - M
//	mulah M := sext.w(reg[rs1][15:0]) * sext.w(reg[rs2][15:0])
//	      reg[rd] := sext.w(reg[rd] + M)
//	mulaw M := sext.w(reg[rs1]) * sext.w(reg[rs2])  ; reg[rd] := sext.w(reg[rd] + M)
//	（mulsh / mulsw 同 width 口径，运算符换成减）
//
// 实现要点：
//   - rd 是**累积源**（与普通 R-type 不同），必须在写回前取值；
//   - 双字形的乘积按 XLEN 截断（寄存器写回天然截断，这里显式取低 64 位以
//     避免 Go 的 128 位语义差异）；
//   - 字/半字形的结果按「先算 `reg[rd] ± M` 的低 32 位，再 sext.w」落地。
func xtMac(c *Core, in *isa.Insn, m macMode) error {
	rd := xtRd(in.Raw)
	a := c.X[xtRs1(in.Raw)]
	b := c.X[xtRs2(in.Raw)]
	acc := c.X[rd]

	var sum uint64
	switch m.Kind {
	case macH:
		prod := uint64(int64(int16(a)) * int64(int16(b)))
		if m.Sub {
			sum = acc - prod
		} else {
			sum = acc + prod
		}
		sum = uint64(int64(int32(uint32(sum))))
	case macW:
		prod := uint64(int64(int32(a)) * int64(int32(b)))
		if m.Sub {
			sum = acc - prod
		} else {
			sum = acc + prod
		}
		sum = uint64(int64(int32(uint32(sum))))
	default: // macD
		prod := a * b // Go 的 uint64 乘法天然取低 64 位
		if m.Sub {
			sum = acc - prod
		} else {
			sum = acc + prod
		}
	}
	c.SetReg(rd, sum)
	return nil
}

// ── 索引寻址访存执行器 ──────────────────────────────────────────────

// xtIndexedLoad 实现 XTheadMemIdx 的 load 族：按 size 读内存并按需符号扩展。
// 对齐/访问错误/页错误统一由 Core.loadMem 投递（返回 ErrTrap）。
func xtIndexedLoad(c *Core, in *isa.Insn, size uint, signed, zidx bool) error {
	v, err := c.loadMem(xtIndexedAddr(c, in.Raw, zidx), size)
	if err != nil {
		return err
	}
	if signed {
		switch size {
		case 1:
			v = uint64(int64(int8(v)))
		case 2:
			v = uint64(int64(int16(v)))
		case 4:
			v = uint64(int64(int32(v)))
		}
	}
	c.SetReg(xtRd(in.Raw), v)
	return nil
}

// xtIndexedStore 实现 XTheadMemIdx 的 store 族：被存值取自 rd 槽位（规范语义）。
func xtIndexedStore(c *Core, in *isa.Insn, size uint, zidx bool) error {
	return c.storeMem(xtIndexedAddr(c, in.Raw, zidx), size, c.X[xtRd(in.Raw)])
}

// ── 双寄存器访存执行器（XTheadMemPair）────────────────────────────────

// xtMemPairAddr 计算 MemPair 的起始地址：
//
//	addr = rs1 + (zero_extend(imm2) << log2(2*size))，imm2 = bits26:25。
//
// 注意 imm2 在这里是**位移量**（不是 MemIdx 那种移位次数），位移量由「一对的
// 总字节数」决定：2×8=16 B → << 4（ldd/sdd），2×4=8 B → << 3（lwd/lwud/swd）。
// 第二笔访问的地址等于 addr + size。基址在**任何寄存器写回之前**取值（rd1 可能
// 等于 rs1，规范禁止这种编码，按 UNPREDICTABLE 处理）。
func xtMemPairAddr(c *Core, raw uint32, size uint) uint64 {
	imm2 := uint64((raw >> 25) & 0x3)
	shift := uint(bits.TrailingZeros(uint(size))) + 1 // log2(2*size)
	return c.X[xtRs1(raw)] + (imm2 << shift)
}

// xtMemPairLoad 实现 th.ldd/th.lwd/th.lwud：向两个 GPR 装相邻的两个值。
//
// 第一笔写 rd1（bits11:7）、第二笔写 rd2（bits24:20），与规范的 Operation 顺序
// 一致——trace 的 rd/wdata 因而报告 rd2（ISS 以「最后一次 SetReg」为准，RTL 的
// 退休观测同口径，见 openpif_core.sv「退休观测」）。
//
// 异常语义与「两条对应的 load」相同：第一笔就出错时两笔都不写任何架构状态
// （两个值先读齐再写回）；第二笔出错时 rd1 同样不写（load 无副作用可泄漏）。
// 对齐由 loadMem 统一判定（每笔的地址同余于 size）。
func xtMemPairLoad(c *Core, in *isa.Insn, size uint, signed bool) error {
	addr := xtMemPairAddr(c, in.Raw, size)
	v1, err := c.loadMem(addr, size)
	if err != nil {
		return err
	}
	v2, err := c.loadMem(addr+uint64(size), size)
	if err != nil {
		return err
	}
	if signed && size == 4 {
		v1 = uint64(int64(int32(v1)))
		v2 = uint64(int64(int32(v2)))
	}
	c.SetReg(xtRd(in.Raw), v1)  // rd1
	c.SetReg(xtRs2(in.Raw), v2) // rd2（bits24:20）
	return nil
}

// xtMemPairStore 实现 th.sdd/th.swd：把两个 GPR 的相邻两份值写进存储器。
//
// 与「两条对应的 store」等价（规范：拆分为两条 store）：第一笔先落盘，第二笔
// 若出错，第一笔的写已经生效——这与两条独立 store 的可观察行为一致。两个被存
// 值在任何写之前取值（rd1/rd2 都可能是源）。
func xtMemPairStore(c *Core, in *isa.Insn, size uint) error {
	addr := xtMemPairAddr(c, in.Raw, size)
	v1 := c.X[xtRd(in.Raw)]  // rd1
	v2 := c.X[xtRs2(in.Raw)] // rd2
	if err := c.storeMem(addr, size, v1); err != nil {
		return err
	}
	return c.storeMem(addr+uint64(size), size, v2)
}

// ── Cache 维护执行器 ────────────────────────────────────────────────

// execThCacheOp 实现 XTheadCmo 子集。
//
// 功能级 ISS 没有 Cache 层次，指令的架构可见效果为空：不访存、不改寄存器、
// 不刷新 TLB。需要建模的是执行权限（R3S1 §18.4 PDF p317 / §19.4.3.7 p415）：
//   - U 态：非法指令（比 厂商 A 公开规范更严格，按 R3S1 执行）；
//   - S 态：`MCPER.SPER`=0 时非法（TEE 下 M 态收紧 S 态 cache 指令权限），
//     SPER=1（复位值）时允许；M 态不受 SPER 约束。
// 权限范围按 A-169 取**全部 cache 类指令**（表 3.9 的 18 条），与 RTL
// `openpif_core.sv` 的 `ex_xt_illegal` 判据逐条同口径（两侧都在译码后、执行前采样）。
//
// 覆盖 th.icache.{iall,ialls,iva,ipa}、
// th.dcache.{call,iall,ciall,cva,civa,cipa,cpal1,cval1,cpa,ipa,csw,cisw,isw,iva}、
// th.l2cache.{call,iall,ciall}。其中 dcache.call/ciall 是**L1D 本地**的整表维护
// （clean / clean+invalidate），其余 5 条在 RTL 侧会真的向 L2 发 CMO（type=3）：
// 由于 clean 类只把脏数据写回、invalidate 类只丢表项，而功能级 ISS 的存储器
// 始终持有最新值，两者的架构可见结果相同（数据不丢），因此 no-op 是精确模型；
// 差异只在「失效后未 clean 的脏数据」上，那属 UNPREDICTABLE 用法，定向用例不构造。
func execThCacheOp(c *Core, in *isa.Insn) error {
	if c.Priv == PrivU {
		return c.illegalInsn(in)
	}
	if c.Priv == PrivS && c.csrPeek(csrMcper)&mcperSper == 0 {
		return c.illegalInsn(in)
	}
	return nil
}

// ── XTheadSync 执行器 ───────────────────────────────────────────────

// execThSync 实现 th.sync / th.sync.s / th.sync.i / th.sync.is。
//
// 功能级 ISS 是**严格顺序**执行的：所有访存立即生效、没有乱序、没有指令缓存，
// 因此四条屏障的执行体都是 nop（与 fence / fence.i 在 ISS 里的处理同款）。
//
// 需要注意两点：
//   - 它们**不是**特权指令：R3S1/公开规范没有给 sync 族加 M/S-only 限制，
//     因此 U 态也合法（与 Cache 维护类的「U 态非法」不同）；
//   - 它们与其它厂商指令一样受 mxstatus.CUSTISAEE 门控（RegisterGated 已包）。
//
// RTL 侧对应实现：4 条都并入 ex_is_sys（顺序点），sync.i / sync.is 另复用
// fence.i 的 L1I 整表失效 FSM（rtl/core/openpif_core.sv 的 OPCODE_CUSTOM0 分支）。
func execThSync(c *Core, in *isa.Insn) error {
	return nil
}

// ── XTheadCondMov 执行器 ────────────────────────────────────────────

// xtCondMov 实现 th.mveqz / th.mvnez。
//
// 语义（thead-extension-spec §8.1.1/§8.1.2 的 Operation）：
//
//	if (reg[rs2] == 0x0) reg[rd] := reg[rs1]   // mveqz
//	if (reg[rs2] != 0x0) reg[rd] := reg[rs1]   // mvnez
//
// 条件不成立时 **rd 保持不变**（规范原文 "the value of rd does not change"），
// 不是写 0。本实现按「无条件写回 cond ? rs1 : 旧 rd」执行：架构上等价，且与
// RTL 的 `openpif_xt` 逐位一致（都产生一次写，retire trace 同口径）。
func xtCondMov(c *Core, in *isa.Insn, eqz bool) error {
	cond := c.X[xtRs2(in.Raw)] == 0
	rd := xtRd(in.Raw)
	val := c.X[rd]
	if cond == eqz {
		val = c.X[xtRs1(in.Raw)]
	}
	c.SetReg(rd, val)
	return nil
}
