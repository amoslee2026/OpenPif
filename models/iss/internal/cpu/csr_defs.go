// 本文件登记 OPENPIF 的 CSR 实例与位域：M/S/U 三模式标准 CSR、厂商扩展 CSR、
// 以及手册列出但 ISS 不建模硬件行为的哑寄存器。
//
// 组织方式：
//   - 位域常量集中在本文件顶部（mstatus/mie/mip 的位号按 A-29 取 RISC-V 标准布局，
//     mstatus[10:9]=VS 取手册 §19.1.2.1 的厂商私有位）；
//   - 每个模式一段登记函数，顺序与 iss_matrix_csr.md 的表 4.3–4.8 一致；
//   - 只读/信息寄存器用 Read 钩子返回常量，避免落库值与真实值不一致；
//   - 手册列出但 OUT_OF_SCOPE 的寄存器族用 registerDumbRange 批量登记（A-30）。
//
// @spec-ref R3S1 §19.1–§19.4（PDF p365–p420）；spec/design/iss_matrix_csr.md；
// spec/design/assumptions.md#A-29、#A-30、#A-32、#A-33、#A-39
// @agent-caution
//   - mxstatus（0x7C0）只建模两位：MM（非对齐访问使能，位号 15，图 19.28 与
//     图 18.27 双图交叉验证 + 厂商 core_mmu.s 的 MXSTATUS_MM 宏一致）与
//     CUSTISAEE（厂商扩展使能，位号 22）。bit21 是 **MAEE**（另一字段），
//     本核不建模。
//     CUSTISAEE 的位号与 exec_cust_ext.go 的 MXStatusCustISAEEBit 同源
//     （bit 22，厂商 A 公开规范 th.sxstatus.CUSTISAEE / QEMU 定义）。
//     其余字段（COPINSTEE/PMDU…）仍按哑寄存器处理（读 0）。
//   - fflags/frm/fcsr 的 VXSAT/VXRM 镜像（手册 PDF p388–389 仅给了说法、未给位号）
//     未建模：vcsr 是唯一的权威入口，待 VEC 轨给出位号后补齐。
package cpu

import "openpif/iss/internal/isa"

// ── 本地补足的 CSR 地址 ────────────────────────────────────────────
// isa/const.go 由 CORE 轨维护，只收录了骨架阶段用到的地址；其余手册地址在此补足。
// 命名与 isa 包保持同一风格，便于后续合并。
const (
	csrMconfigptr   uint16 = 0xf15 // mconfigptr：0 表示无配置数据结构（PDF p366）
	csrMseccfg      uint16 = 0x747 // mseccfg：Smepmp 的 MML/MMWP/RLB
	csrMrvbr        uint16 = 0x7c7 // mrvbr：复位向量基址（RO，PDF p404）
	csrSenvcfg      uint16 = 0x10a // senvcfg：S 态环境配置（PDF p385）
	csrScountovf    uint16 = 0xda0 // scountovf：S 态计数器溢出（RO，位定义 UNKNOWN）
	csrStimecmp     uint16 = 0x14d // stimecmp：S 态定时器比较（PDF p387）
	csrScontext     uint16 = 0x5a8 // scontext：触发器匹配用的 S 态 context
	csrScycle       uint16 = 0x5e0 // scycle：S 态周期计数器（PDF p418）
	csrSinstret     uint16 = 0x5e2 // sinstret：S 态退休指令计数器（PDF p418）
	csrPmpcfgBase   uint16 = 0x3a0 // pmpcfg0；偶数号有效（0x3A0/2/4/.../0x3AE）
	csrPmpaddrBase  uint16 = 0x3b0 // pmpaddr0..63（0x3B0–0x3EF）
	csrMhpmcounter3 uint16 = 0xb03 // mhpmcounter3..31（0xB03–0xB1F）
	csrMhpmevent3   uint16 = 0x323 // mhpmevent3..31（0x323–0x33F）
	csrTinfo        uint16 = 0x7a4 // tinfo（RO，PDF p380）

	// 厂商扩展配置/ECC/Cache 访问/分区组（表 4.6，PDF p66–67）。这些地址在
	// RTL 侧有真实位域（掩码/宽度/复位值），ISS 侧按同一组常量建模（见
	// registerCustExtCSRs）；未在此列出的同组地址仍是哑寄存器。
	csrMcor    uint16 = 0x7c2 // mcor：硬件操作（操作位自清 + 单拍脉冲）
	csrMccr2   uint16 = 0x7c3 // mccr2：L2 配置（可写位见 mccr2Mask）
	csrMcer2   uint16 = 0x7c4 // mcer2：L2 ECC 上报（软件只清不写）
	csrMrmr    uint16 = 0x7c6 // mrmr：R1S4+ 已删除（读 0、写无效、不报异常）
	csrMcdata0 uint16 = 0x7d4 // mcdata0：M-RO（读 0、写非法；I-111）
	csrMcdata1 uint16 = 0x7d5 // mcdata1：M-RO（读 0、写非法；I-111）
	csrMcer    uint16 = 0x7c8 // mcer：L1 ECC 上报（软件只清不写）
	csrMeicr   uint16 = 0x7d6 // meicr：L1 ECC 注错
	csrMeicr2  uint16 = 0x7d7 // meicr2：L2 ECC 注错
	csrMcper   uint16 = 0x7d9 // mcper：TEE 下 cache 权限（SPER=bit0）
	csrMzoneid uint16 = 0x7f5 // mzoneid：zone id（44 位）
	csrMllcpid uint16 = 0x7f6 // mllcpid：细粒度回填 ID（3 位）
	csrMsbepa  uint16 = 0x7fb // msbepa：L1 ECC 单比特错误物理地址（PA_W 位）
	csrMsbepa2 uint16 = 0x7fc // msbepa2：L2 ECC 单比特错误物理地址（PA_W 位）
)

// 扩展 CSR 的位宽/掩码（与 RTL `openpif_csr.sv` 的 WMASK 逐位一致；
// PA_W=40 与 `openpif_params_pkg` 的物理地址宽度同源）。
const (
	// mcperMask / mcperSper：SPER 位号按图 19.44 推定为 bit0（A-203）。
	mcperMask uint64 = 1 << 0
	mcperSper uint64 = 1 << 0
	// mccr2Mask：L2EN(0)/TPRF(16)/DLAT(22:20)/TLAT(27:25)/IPRF(31:30)/PAE(32)。
	// 其余位（RFE/ECCEN/TSETUP/DSETUP 与保留位）是硬件只读镜像，写入忽略。
	mccr2Mask uint64 = 1<<0 | 1<<16 | 0x7<<20 | 0x7<<25 | 0x3<<30 | 1<<32
	// meicrMask：RAMID(31:29)/FATAL_INJ(1)/INJ_EN(0)（图 19.45）。
	meicrMask uint64 = 0x7<<29 | 0x3
	// mzoneidMask / mllcpidMask：RTL 的存储宽度（44 / 3 位）。
	mzoneidMask uint64 = 1<<44 - 1
	mllcpidMask uint64 = 0x7
	// sbePaMask：msbepa/msbepa2 存的是物理地址（PA_W=40）。
	sbePaMask uint64 = 1<<40 - 1
)

// ── mxstatus 位域（R3S1 §19.4.1.1，PDF p393） ───────────────────────
const (
	// mxstatusMMShift 是 MM（非对齐访问使能）的位号。
	//
	// 图 19.28（R3S1）与图 18.27（R2S1）双图交叉验证一致给出 **bit 15**
	// （见 spec/ip/mxstatus_bitmap.md）；厂商 tests/lib/core_mmu.s 的
	// `MXSTATUS_MM` 宏同样用 0x8000，而 0x200000（bit21）是 **MAEE** 另一字段。
	mxstatusMMShift = 15
	// mxstatusMM 置 1 时硬件处理非对齐访存；复位值为 1（PDF p393）。
	mxstatusMM uint64 = 1 << mxstatusMMShift
	// mxstatusCustISAEEShift 是 CUSTISAEE（厂商扩展使能）的位号。
	//
	// @agent-caution 位号 22 是推定值（A-31）：厂商 A 公开规范 th.sxstatus 的
	// CUSTISAEE 位与 QEMU 的 MXSTATUS_CUSTISAEE 均取 22，但手册图 19.28 为
	// 位图（OCR 不可用）。此处与 exec_cust_ext.go 的 MXStatusCustISAEEBit 必须
	// 字面一致；位图核准后两处一起改。
	mxstatusCustISAEEShift = 22
	// mxstatusCustISAEE 置 1 时允许执行厂商扩展指令（复位值 0 = 关闭）。
	mxstatusCustISAEE uint64 = 1 << mxstatusCustISAEEShift

	// 其余字段的位号（2026-11-13 定准，assumptions.md A-155；RTL 侧同一组常量
	// 在 openpif_core_defs_pkg::MXSTATUS_*）：
	//   证据链 = 手册 §16.1 的「MXSTATUS = 0x638000」复位/最优值（bit22|21|17|
	//   16|15）+ §3.2 正文「n[9]（即 SPCE 位）」+ mxstatus 字段布局（UCME=16、
	//   CLINTEE=17、PMP4K=14、PMDM=13、PMDS=11、
	//   PMDU=10、PM=[31:30]）+ 图 19.28 的 drawio 几何（SPCE=9、OFINT=8）。
	mxstatusUCMEShift    = 16
	mxstatusClinteeShift = 17
	mxstatusOfintShift   = 8
	mxstatusSpceShift    = 9
	mxstatusPMDUShift    = 10
	mxstatusPMDSShift    = 11
	mxstatusPMDMShift    = 13
	mxstatusPMP4KShift   = 14 // 固定 0（本核只支持 4KB PMP 粒度）
	mxstatusPMLsb        = 30 // PM[31:30]：只读派生（当前特权级）

	// mxstatusZKTEShift/mxstatusZKTE：ZKTE（zkt 固定延时使能，bit 23）。
	//
	// 依据 **UM R3S1 §19.4.1.1（PDF p394）** 原文「OpenPifV3 中固定为 1」⇒ 该位
	// 是**只读常量 1**，软件写 0 无效（不是迁就 RTL：RTL 侧
	// `openpif_core_defs_pkg::MXSTATUS_ZKTE_BIT` 与本常量同源同值，两处一起改）。
	// 位号取证：`spec/ip/mxstatus_bitmap.md`（图 19.28 逐格还原，ZKTE=23）。
	mxstatusZKTEShift = 23
	// mxstatusZKTE 恒 1（只读、不进 mxstatusModeledMask）。
	mxstatusZKTE uint64 = 1 << mxstatusZKTEShift

	mxstatusUCME    uint64 = 1 << mxstatusUCMEShift
	mxstatusClintee uint64 = 1 << mxstatusClinteeShift
	mxstatusOfint   uint64 = 1 << mxstatusOfintShift
	mxstatusSpce    uint64 = 1 << mxstatusSpceShift
	mxstatusPMDU    uint64 = 1 << mxstatusPMDUShift
	mxstatusPMDS    uint64 = 1 << mxstatusPMDSShift
	mxstatusPMDM    uint64 = 1 << mxstatusPMDMShift

	// mxstatusModeledMask 是本实现暴露的 mxstatus 可写位（PM 只读派生，
	// PMP4K 固定 0，其余位读 0、写忽略）。
	mxstatusModeledMask = mxstatusMM | mxstatusCustISAEE |
		mxstatusUCME | mxstatusClintee | mxstatusSpce | mxstatusOfint |
		mxstatusPMDU | mxstatusPMDS | mxstatusPMDM
	// mxstatusReset 是手册 §16.1 / 图 19.28 Reset 行的复位值 0x638000。
	mxstatusReset uint64 = 0x638000
)

// ── mstatus 位域（R3S1 图 19.1 + A-29 标准位号） ────────────────────
const (
	// mstatusFSShift / mstatusVSShift / mstatusXSShift 是 FS/VS/XS 三个 2 位
	// 扩展状态字段（Off=00/Initial=01/Clean=10/Dirty=11）的位号。
	// FS/XS 按 A-29 取标准位号；VS 是厂商私有字段 [10:9]（手册 §19.1.2.1）。
	mstatusFSShift = 13
	mstatusVSShift = 9
	mstatusXSShift = 15
	// mstatusVS 是厂商私有字段 VS[10:9]（矢量扩展状态，手册显式给位号）。
	mstatusVS uint64 = stateDirty << mstatusVSShift
	// mstatusSDMask 是 bit63 的 SD（dirty 汇总，只读计算位）。
	mstatusSDMask uint64 = 1 << 63
	// mstatusUXLMask / mstatusSXLMask 是 UXL[33:32]/SXL[35:34]（只读常量 2）。
	mstatusUXLMask uint64 = 3 << 32
	mstatusSXLMask uint64 = 3 << 34
	// mstatusUXLValue / mstatusSXLValue 是只读字段的架构值：2 = XLEN 64。
	mstatusUXLValue uint64 = 2 << 32
	mstatusSXLValue uint64 = 2 << 34
)

// mstatusWritableMask 是 mstatus 的硬件可写位集合。
// XS 恒 0（无扩展单元，手册 §19.1.2.1）、UXL/SXL 恒 2、SD 由计算得出，均不可写。
const mstatusWritableMask = isa.MstatusUIE | isa.MstatusSIE | isa.MstatusMIE |
	isa.MstatusUPIE | isa.MstatusSPIE | isa.MstatusMPIE | isa.MstatusSPP |
	isa.MstatusMPP | mstatusVS | isa.MstatusFS | isa.MstatusMPRV |
	isa.MstatusSUM | isa.MstatusMXR | isa.MstatusTVM | isa.MstatusTW | isa.MstatusTSR

// sstatusReadMask 是 sstatus 从 mstatus 投影的位集合（手册 §19.2.1.1 的字段清单）。
const sstatusReadMask = isa.MstatusSIE | isa.MstatusSPIE | isa.MstatusSPP |
	isa.MstatusFS | isa.MstatusXS | isa.MstatusSUM | isa.MstatusMXR |
	mstatusUXLMask | mstatusSDMask

// sstatusWritableMask 是 sstatus 的可写位：去掉只读的 UXL/SD 与恒 0 的 XS。
const sstatusWritableMask = isa.MstatusSIE | isa.MstatusSPIE | isa.MstatusSPP |
	isa.MstatusFS | isa.MstatusSUM | isa.MstatusMXR

// ── 中断位（mie/mip/mideleg 共用位号，A-29 标准布局） ──────────────
const (
	// 位号与 RISC-V 标准布局一致（A-29）；未显式标注类型，便于在
	// uint64 掩码表达式与仲裁序列表中直接使用。
	intrBitSSI   = 1  // SSI/SSIE/SSIP
	intrBitMSI   = 3  // MSI/MSIE/MSIP
	intrBitSTI   = 5  // STI/STIE/STIP
	intrBitMTI   = 7  // MTI/MTIE/MTIP
	intrBitSEI   = 9  // SEI/SEIE/SEIP
	intrBitMEI   = 11 // MEI/MEIE/MEIP
	intrBitLCOFI = 13 // PMU 溢出（LCOFI）
	intrBitMCI   = 16 // L1 ECC（MCI/MCIP）
)

const (
	// mipWritableMask 是 mip 的软件可写位。
	// 手册只显式声明 MSIP 只读（csr.md §3.1）；MTIP/MEIP/MCIP 由外部单元驱动，
	// ISS 无中断控制器，按只读处理（其余四位允许软件置位/清除）。
	mipWritableMask = 1<<intrBitSSI | 1<<intrBitSTI | 1<<intrBitSEI | 1<<intrBitLCOFI
	// mieMask 是 mie 的使能位集合（8 个中断源，按标准位号）。
	mieMask = 1<<intrBitSSI | 1<<intrBitMSI | 1<<intrBitSTI | 1<<intrBitMTI |
		1<<intrBitSEI | 1<<intrBitMEI | 1<<intrBitLCOFI | 1<<intrBitMCI
	// midelegMask 是可降级中断位：S 态三源 + PMU 溢出 + L1 ECC（A-39）；
	// M 态三源（3/7/11）不可降级，对应位恒 0。
	midelegMask = 1<<intrBitSSI | 1<<intrBitSTI | 1<<intrBitSEI |
		1<<intrBitLCOFI | 1<<intrBitMCI
	// medelegMask 是异常降级位：仅低 16 位有效（A-29），且 medeleg[11]（M 态
	// ecall）恒 0（A-39：机器模式发生的异常不受委托控制）。
	medelegMask uint64 = 0xffff &^ (1 << isa.CauseEcallM)
)

// ── PMP / 计数器 / 信息寄存器常量 ──────────────────────────────────
const (
	// misaValue 是手册给出的复位值（RV64IMAFCSUV + 遗留 D 位，A-32），但 **B 位
	// 已按用户决策 1-02（2026-11-17 / A-226）清 0**：本实现对 Zba/Zbb/Zbs 零译码，
	// 保留置位等于向软件虚报。MXL=2（RV64），扩展位 A/C/D/F/I/M/S/U/V/X。
	misaValue uint64 = 0x8000_0000_00b4_112d
	// mvendoridValue 是手册给出的 JEDEC 厂商号（PDF p365）。
	mvendoridValue uint64 = 0x5b7
	// pmpcfgAllMask 是 pmpcfg 八个表项拼成 64 位的掩码。
	pmpcfgAllMask uint64 = 0x9f9f_9f9f_9f9f_9f9f
	// pmpaddrMask 是 pmpaddr 的有效位：**按本核实现位宽**（PA_W=40 ⇒
	// pmpaddr = PA[39:2]，38 位），与 RTL `openpif_pmp` 的 `PMP_ADDR_W = PA_W-2`
	// 逐位一致（写 -1 读回 0x3F_FFFF_FFFF）。私有规范允许实现少于此宽度；
	// 若这里写成 RV64 的最大 54 位，CSR 读回值会与 RTL 分叉，TOR 的 `<<2` 还会
	// 算出超过 40 bit 物理空间的界（2026-11-13 修复）。
	// 4KB 粒度下 bit[8:0] 不参与鉴权但仍可读写（A-46 的 NAPOT bit9 语义）。
	// 宽度唯一来源是 pmp.go 的 `pmpNapotBits`（NAPOT 解码也用它）。
	pmpaddrMask uint64 = 1<<pmpNapotBits - 1
	// vstartMask 是 vstart 的有效位（VLEN=128 → 7 位索引）。
	vstartMask uint64 = 0x7f
	// stateDirty 是 FS/VS/XS 的 dirty 编码（11b）。
	stateDirty uint64 = 3
)

// fcsr 视图字段（fflags=[4:0]，frm=[7:5]）。
const (
	fcsrFFlagsMask uint64 = 0x1f
	fcsrFrmShift          = 5
	fcsrFrmMask    uint64 = 0x7 << fcsrFrmShift
	fcsrMask       uint64 = fcsrFFlagsMask | fcsrFrmMask
)

// init 在包初始化时登记全部 CSR 定义。
func init() { registerCSRDefs() }

// ResetCSRs 把 CSR 落库值置为架构复位值。New 在每个 hart 构造时调用一次。
//
// 手册明确给出的复位值只有 mstatus.MPP=2'b11 与 mstatus.SPP=1（csr.md §3.2）；
// 其余寄存器复位为 0。只读信息寄存器由 Read 钩子直接返回常量，无需落库。
func ResetCSRs(c *Core) {
	c.csrPoke(isa.CSRMstatus, uint64(PrivM)<<isa.MstatusMPPShift|isa.MstatusSPP)
	// mxstatus 复位（A-155）：**只置 MM**。手册 §16.1 给出的「最优配置值」
	// 0x638000 在复位行同样出现，但其中 5 个置 1 位里 COPINSTEE/ZKTE/INSDE 的
	// 归属未被 OCR 位图确认，且 CUSTISAEE 复位 1 会推翻 A-31 的「扩展默认
	// 关闭」安全口径（RTL 与既有定向用例都依赖它）→ 切换复位值记为 A-155 的
	// open 项，待原厂位图确认后 RTL/ISS 同批改。
	c.csrPoke(isa.CSRMxstatus, mxstatusMM)
	// MCPER.SPER 复位 1（图 19.44，A-203）：保持既有「S 态可执行 cache 指令」
	// 的行为；与 RTL `openpif_csr` 的 mcper_q 复位值同源。
	c.csrPoke(csrMcper, mcperSper)
}

// registerCSRDefs 按手册表 4.3–4.8 的顺序登记所有 CSR。
func registerCSRDefs() {
	registerMachineCSRs()
	registerSupervisorCSRs()
	registerUserCSRs()
	registerCustExtCSRs()
	registerDumbCSRs()
}

// registerMachineCSRs 登记 M 模式 CSR（表 4.3，PDF p63–p67）。
func registerMachineCSRs() {
	// ── 信息寄存器组（M-RO） ──────────────────────────────────────
	RegisterCSR(isa.CSRMvendorid, &CSRDef{
		Name: "mvendorid", RO: true,
		Read: func(*Core, uint64) uint64 { return mvendoridValue },
	})
	RegisterCSR(isa.CSRMarchid, &CSRDef{
		Name: "marchid", RO: true,
		// 手册未给具体值（"复位值由产品决定"，PDF p365），ISS 按 0 处理。
		Read: func(*Core, uint64) uint64 { return 0 },
	})
	RegisterCSR(isa.CSRMimpid, &CSRDef{
		Name: "mimpid", RO: true,
		// 版本号字段 [27:24]/[23:18]/[17:12] 手册未给具体取值，ISS 按 0 处理。
		Read: func(*Core, uint64) uint64 { return 0 },
	})
	RegisterCSR(isa.CSRMhartid, &CSRDef{
		Name: "mhartid", RO: true,
		Read: func(c *Core, _ uint64) uint64 { return uint64(c.HartID) },
	})
	RegisterCSR(isa.CSRMsmpr, &CSRDef{
		Name: "msmpr", Mask: 1,
		// bit0 = SMPEN（多核一致性使能，R3S1 PDF p157）。其余位未定义 ⇒ WARL：
		// 写忽略、读 0。与 RTL `openpif_csr` 的 `msmp_q`（WMASK=1、复位 0）同口径，
		// 保证 `m4_coh_smpen` 一类用例的 RTL/ISS 对拍不分叉。
		Read: func(_ *Core, v uint64) uint64 { return v & 1 },
	})
	RegisterCSR(csrMconfigptr, &CSRDef{
		Name: "mconfigptr", RO: true,
		// 0 表示不存在配置数据结构（PDF p366）。
		Read: func(*Core, uint64) uint64 { return 0 },
	})

	// ── 异常/中断配置寄存器组 ────────────────────────────────────
	RegisterCSR(isa.CSRMstatus, &CSRDef{
		Name: "mstatus", Mask: mstatusWritableMask,
		Read: readMstatus, Write: writeMstatus,
	})
	RegisterCSR(isa.CSRMisa, &CSRDef{
		Name: "misa", Mask: 0, // 写无效且不报异常（手册 §19.1.2.2，A-32）
		Read: func(*Core, uint64) uint64 { return misaValue },
	})
	RegisterCSR(isa.CSRMedeleg, &CSRDef{
		Name: "medeleg", Mask: medelegMask,
	})
	RegisterCSR(isa.CSRMideleg, &CSRDef{
		Name: "mideleg", Mask: midelegMask,
	})
	RegisterCSR(isa.CSRMie, &CSRDef{
		Name: "mie", Mask: mieMask,
	})
	RegisterCSR(isa.CSRMtvec, &CSRDef{
		Name: "mtvec", Mask: ^uint64(0), Write: writeTvec,
	})
	RegisterCSR(isa.CSRMcounteren, &CSRDef{
		Name: "mcounteren", Mask: 0xffff_ffff,
	})
	RegisterCSR(isa.CSRMenvcfg, &CSRDef{
		Name: "menvcfg",
		// STCE=63、PBMTE=62、CBZE=7、CBCFE=6、CBIE=[5:4]、FIOM=0（图 19.7）。
		Mask: 1<<63 | 1<<62 | 1<<7 | 1<<6 | 3<<4 | 1<<0,
	})
	RegisterCSR(csrMseccfg, &CSRDef{
		Name: "mseccfg",
		// MML=0、MMWP=1、RLB=2；一次性锁定语义由 PMP 轨实现，本轨只保存写入值。
		Mask: 0x7,
	})

	// ── 异常处理寄存器组 ────────────────────────────────────────
	RegisterCSR(isa.CSRMscratch, &CSRDef{Name: "mscratch", Mask: ^uint64(0)})
	RegisterCSR(isa.CSRMepc, &CSRDef{
		Name: "mepc",
		// 支持 16 位指令：bit0 恒 0（WARL，PDF p372）。
		Mask: ^uint64(1),
	})
	RegisterCSR(isa.CSRMcause, &CSRDef{Name: "mcause", Mask: ^uint64(0)})
	RegisterCSR(isa.CSRMtval, &CSRDef{Name: "mtval", Mask: ^uint64(0)})
	RegisterCSR(isa.CSRMip, &CSRDef{
		Name: "mip", Mask: mipWritableMask,
	})

	// ── 内存保护寄存器组（PMP） ─────────────────────────────────
	// 登记范围 = **实现集**，只到预置表项数为止（A-157 定 16 项 ⇒
	// pmpcfg0/pmpcfg2 + pmpaddr0..15）：
	//   - RV64 只有偶数号 pmpcfg（每字 8 项），奇数号 0x3A1/0x3A3 不存在；
	//   - `pmpcfg4..0x3AE`（表项数不足 64 时）与 `pmpaddr16..63`（0x3C0–0x3EF）
	//     不在实现集 ⇒ **不登记** ⇒ 读写都投递非法指令（A-63/A-157 + A-217）。
	// 与 RTL `openpif_csr.f_is_pmpcfg` / `f_is_pmpaddr`（按 `PMP_ENTRIES` 截断、
	// 仅偶地址）逐位一致；此前 ISS 把 8 个字 + 64 个地址全部登记，导致
	// `pmpaddr16..63` 在 ISS 可读写而 RTL 报 cause 2（2026-11-14 修复）。
	pmpEntries := DefaultPMPConfig().Entries
	for i := range pmpEntries / 8 {
		RegisterCSR(csrPmpcfgBase+2*uint16(i), &CSRDef{
			Name: "pmpcfg", Mask: pmpcfgAllMask, Write: writePMPCfg,
		})
	}
	for i := range pmpEntries {
		RegisterCSR(csrPmpaddrBase+uint16(i), &CSRDef{
			Name: "pmpaddr", Mask: pmpaddrMask,
		})
	}

	// ── 计时/计数寄存器组 ──────────────────────────────────────
	RegisterCSR(isa.CSRMcycle, &CSRDef{
		Name: "mcycle", Mask: 0, // ISS 计数器由 Step 驱动，写入无效（不报异常）
		Read: func(c *Core, _ uint64) uint64 { return c.Cycles },
	})
	RegisterCSR(isa.CSRMinstret, &CSRDef{
		Name: "minstret", Mask: 0,
		Read: func(c *Core, _ uint64) uint64 { return c.Instret },
	})
	for i := uint16(3); i < 32; i++ {
		RegisterCSR(csrMhpmcounter3+i-3, &CSRDef{Name: "mhpmcounter", Mask: ^uint64(0)})
	}
	RegisterCSR(isa.CSRMcountinhibit, &CSRDef{
		Name: "mcountinhibit",
		// bit0(CY)、bit2(IR)、bit3..31(HPMn)；ISS 不建模禁止递增。
		Mask: 0xffff_fffd,
	})
	for i := uint16(3); i < 32; i++ {
		RegisterCSR(csrMhpmevent3+i-3, &CSRDef{Name: "mhpmevent", Mask: ^uint64(0)})
	}

	// ── 厂商扩展寄存器组 ───────────────────────────────────────
	RegisterCSR(isa.CSRMxstatus, &CSRDef{
		Name: "mxstatus", Mask: mxstatusModeledMask,
		// 可写位见 mxstatusModeledMask；PM[31:30] 是当前特权级的只读派生
		// （RTL openpif_csr 同口径），其余未建模位读 0、写忽略。
		// ZKTE(bit23) 是**只读常量 1**（UM R3S1 p394「OpenPifV3 中固定为 1」），
		// 与 RTL 的 `mxstatus_read` 同口径：写忽略、读恒 1。
		Read: func(c *Core, v uint64) uint64 {
			return (v & mxstatusModeledMask) | mxstatusZKTE |
			       uint64(c.Priv)<<mxstatusPMLsb
		},
	})
	RegisterCSR(csrMrvbr, &CSRDef{
		Name: "mrvbr", Mask: 0, RO: true,
		// Resetvectorbase[39:0]，复位值由输入引脚决定（PDF p404）。
		// **M-RO**（spec/ip/csr.md §2.1「只读」）：读 = RESET_PC[39:0]，
		// 写投递非法指令。RTL 自 I-111 起按地址级只读判据在 E1 拦截 0x7C7
		// （此前 RTL 静默忽略、与本模型分叉的 W-CSR-EXT-7 已收敛）。
		Read: func(c *Core, _ uint64) uint64 { return c.Cfg.BootPC & (1<<40 - 1) },
	})
}

// registerSupervisorCSRs 登记 S 模式 CSR（表 4.4，PDF p64–p65）。
func registerSupervisorCSRs() {
	RegisterCSR(isa.CSRSstatus, &CSRDef{
		Name: "sstatus", Mask: sstatusWritableMask,
		Read: readSstatus, Write: writeSstatus,
	})
	RegisterCSR(isa.CSRSie, &CSRDef{
		Name: "sie", Mask: midelegMask,
		Read:  func(c *Core, _ uint64) uint64 { return c.csrPeek(isa.CSRMie) & c.csrPeek(isa.CSRMideleg) },
		Write: writeSIe, // 写权限逐位受 mideleg 约束（PDF p384）
	})
	RegisterCSR(isa.CSRStvec, &CSRDef{
		Name: "stvec", Mask: ^uint64(0), Write: writeTvec,
	})
	RegisterCSR(isa.CSRScounteren, &CSRDef{
		Name: "scounteren", Mask: 0xffff_ffff,
	})
	RegisterCSR(csrScountovf, &CSRDef{
		Name: "scountovf", RO: true,
		// 位定义 UNKNOWN（csr.md U-5），ISS 读 0。
		Read: func(*Core, uint64) uint64 { return 0 },
	})
	RegisterCSR(csrSenvcfg, &CSRDef{
		Name: "senvcfg",
		// CBZE=7、CBCFE=6、CBIE=[5:4]、FIOM=0（图 19.20）。
		Mask: 1<<7 | 1<<6 | 3<<4 | 1<<0,
	})
	RegisterCSR(isa.CSRSscratch, &CSRDef{Name: "sscratch", Mask: ^uint64(0)})
	RegisterCSR(isa.CSRSepc, &CSRDef{
		Name: "sepc", Mask: ^uint64(1), // bit0 恒 0（PDF p386）
	})
	RegisterCSR(isa.CSRScause, &CSRDef{Name: "scause", Mask: ^uint64(0)})
	RegisterCSR(isa.CSRStval, &CSRDef{Name: "stval", Mask: ^uint64(0)})
	RegisterCSR(isa.CSRSip, &CSRDef{
		Name: "sip", Mask: mipWritableMask & midelegMask,
		Read:  func(c *Core, _ uint64) uint64 { return c.csrPeek(isa.CSRMip) & c.csrPeek(isa.CSRMideleg) },
		Write: writeSIp,
	})
	RegisterCSR(isa.CSRSatp, &CSRDef{
		Name: "satp", Mask: ^uint64(0),
		// MODE/ASID/PPN 的合法性由 MMU 轨在 sfence/翻译路径校验（本轨只保存）。
	})
	RegisterCSR(csrScontext, &CSRDef{Name: "scontext", Mask: ^uint64(0)})
	RegisterCSR(csrStimecmp, &CSRDef{
		Name: "stimecmp", Mask: ^uint64(0),
		// 读写条件（menvcfg.STCE=1 且 mcounteren.TM=1）属特权检查范畴，
		// 待 CLINT/Sstc 轨接管；本轨只保存写入值。
	})
	RegisterCSR(csrScycle, &CSRDef{
		Name: "scycle", Mask: 0,
		Read: func(c *Core, _ uint64) uint64 { return c.Cycles },
	})
	RegisterCSR(csrSinstret, &CSRDef{
		Name: "sinstret", Mask: 0,
		Read: func(c *Core, _ uint64) uint64 { return c.Instret },
	})
}

// FXCR（0x800）的位掩码：BP16 = bit31（16 bit 浮点按 bfloat16 解释）、
// FE = bit5（|fflags 的累积视图）、fflags 见 fcsrFFlagsMask。
const (
	fxcrBp16Mask uint64 = 1 << 31
	fxcrFeMask   uint64 = 1 << 5
	fxcrRmLsb           = 24 // FXCR[26:24] = fcsr.frm 的映射视图
)

// registerUserCSRs 登记 U 模式 CSR（表 4.5，PDF p65–p66）。
func registerUserCSRs() {
	// ── 浮点控制（fflags/frm 是 fcsr 的视图） ───────────────────
	RegisterCSR(isa.CSRFcsr, &CSRDef{Name: "fcsr", Mask: fcsrMask})
	RegisterCSR(isa.CSRFflags, &CSRDef{
		Name: "fflags", Mask: fcsrFFlagsMask,
		Read: func(c *Core, _ uint64) uint64 {
			return c.csrPeek(isa.CSRFcsr) & fcsrFFlagsMask
		},
		Write: func(c *Core, _, in uint64) uint64 {
			// 只改 fflags 字段，frm 必须原样保留（Go 的 | 与 & 同优先级，
			// 不写括号会算成 ((f &^ mask) | in) & mask 把 frm 一起清掉）。
			f := c.csrPeek(isa.CSRFcsr)
			c.csrPoke(isa.CSRFcsr, (f&^fcsrFFlagsMask)|(in&fcsrFFlagsMask))
			return in
		},
	})
	RegisterCSR(isa.CSRFrm, &CSRDef{
		Name: "frm", Mask: 0x7,
		// frm CSR 自身的取值是 fcsr.frm 字段的右对齐副本（bits[2:0]）；
		// 落库仍以 fcsr 为权威存储，fcsr 中的字段位于 bits[7:5]。
		Read: func(c *Core, _ uint64) uint64 {
			return (c.csrPeek(isa.CSRFcsr) >> fcsrFrmShift) & 0x7
		},
		Write: func(c *Core, _, in uint64) uint64 {
			f := c.csrPeek(isa.CSRFcsr)
			c.csrPoke(isa.CSRFcsr, (f&^fcsrFrmMask)|((in<<fcsrFrmShift)&fcsrFrmMask))
			return in
		},
	})

	// FXCR（0x800，厂商私有，R3S1 §19.6.1.1）：只有 BP16（bit31）可写；
	// NX..NV（bits[4:0]）与 FE（bit5=|fflags）是 fcsr 的只读映射，BF16（bit6）
	// 保留为 0（图 19.50 的 OCR 单元格存疑，语义以厂商用例为准，见 A-145）。
	// 读回：BP16 | FE | fflags，其余为 0。
	RegisterCSR(isa.CSRFxcr, &CSRDef{
		Name: "fxcr", Mask: fxcrBp16Mask | 0x7f | (0x7 << fxcrRmLsb),
		Read: func(c *Core, _ uint64) uint64 {
			fl := c.csrPeek(isa.CSRFcsr) & fcsrFFlagsMask
			v := fl
			if fl != 0 {
				v |= fxcrFeMask
			}
			if c.FXCRBP16 {
				v |= fxcrBp16Mask
			}
			// [26:24] = fcsr.frm 的映射视图（与 RTL 同构）
			v |= (c.csrPeek(isa.CSRFcsr) >> fcsrFrmShift & 0x7) << fxcrRmLsb
			return v
		},
		Write: func(c *Core, _, in uint64) uint64 {
			c.FXCRBP16 = in&fxcrBp16Mask != 0
			// NX..NV 是 fcsr.fflags 的可写映射（FE 由 |fflags 派生）：
			// 厂商用例用 `csrrc x0, fxcr, 0x7f` 清标志（fp_macro_inst.h 的 FPUEXCHK）。
			f := c.csrPeek(isa.CSRFcsr)
			// NX..NV 写穿到 fflags；[26:24] 写穿到 frm（R3S1 图 19.50：
			// 「舍入模式：FCSR 对应位的映射」；厂商宏 FPURMCH 用 slli 24 写这三位）。
			f = (f &^ fcsrFFlagsMask) | (in & fcsrFFlagsMask)
			f = (f &^ fcsrFrmMask) | ((in >> fxcrRmLsb & 0x7) << fcsrFrmShift)
			c.csrPoke(isa.CSRFcsr, f)
			return in
		},
	})

	// ── 计数器（U-RO，授权由 CheckCSRPriv 校验） ────────────────
	RegisterCSR(isa.CSRCycle, &CSRDef{
		Name: "cycle", RO: true,
		Read: func(c *Core, _ uint64) uint64 { return c.Cycles },
	})
	RegisterCSR(isa.CSRTime, &CSRDef{
		Name: "time", RO: true,
		// MTIME 属 CLINT 模型（A-25）。ISS 没有外设，`time` 取与 `cycle` 同源的
		// 指令计数（A-152）：语义上「单调递增」与真实平台一致，但**具体值不参与
		// lockstep 比对**（RTL 侧是 TB 的周期计数器，两侧数值本就不同步）。
		Read: func(c *Core, _ uint64) uint64 { return c.Cycles },
	})
	RegisterCSR(isa.CSRInstret, &CSRDef{
		Name: "instret", RO: true,
		Read: func(c *Core, _ uint64) uint64 { return c.Instret },
	})
	for i := uint16(3); i < 32; i++ {
		RegisterCSR(isa.CSRCycle+i, &CSRDef{
			Name: "hpmcounter", RO: true,
			Read: func(c *Core, _ uint64) uint64 {
				return c.csrPeek(csrMhpmcounter3 + i - 3)
			},
		})
	}

	// ── 矢量状态 ───────────────────────────────────────────────
	RegisterCSR(isa.CSRVstart, &CSRDef{
		Name: "vstart", Mask: vstartMask,
		Read: func(c *Core, _ uint64) uint64 { return c.V.VStart & vstartMask },
		Write: func(c *Core, _, in uint64) uint64 {
			c.V.VStart = in
			return in
		},
	})
	RegisterCSR(isa.CSRVxsat, &CSRDef{
		Name: "vxsat", Mask: 1,
		Read: func(c *Core, _ uint64) uint64 { return c.V.VXSat & 1 },
		Write: func(c *Core, _, in uint64) uint64 {
			c.V.VXSat = in
			return in
		},
	})
	RegisterCSR(isa.CSRVxrm, &CSRDef{
		Name: "vxrm", Mask: 3,
		Read: func(c *Core, _ uint64) uint64 { return c.V.VXRM & 3 },
		Write: func(c *Core, _, in uint64) uint64 {
			c.V.VXRM = in
			return in
		},
	})
	RegisterCSR(isa.CSRVcsr, &CSRDef{
		Name: "vcsr", Mask: 0x7, // vcsr[2:1]=vxrm、vcsr[0]=vxsat
		Read: func(c *Core, _ uint64) uint64 {
			return (c.V.VXRM&3)<<1 | c.V.VXSat&1
		},
		Write: func(c *Core, _, in uint64) uint64 {
			c.V.VXRM = (in >> 1) & 3
			c.V.VXSat = in & 1
			return in
		},
	})
	RegisterCSR(isa.CSRVL, &CSRDef{
		Name: "vl", RO: true,
		Read: func(c *Core, _ uint64) uint64 { return c.V.VL },
	})
	RegisterCSR(isa.CSRVtype, &CSRDef{
		Name: "vtype", RO: true,
		Read: func(c *Core, _ uint64) uint64 { return c.V.VTYPE },
	})
	RegisterCSR(isa.CSRVlenb, &CSRDef{
		Name: "vlenb", RO: true,
		// VLEN/8：VLEN=128 时为 16（PDF p392）。
		Read: func(c *Core, _ uint64) uint64 { return uint64(c.Cfg.VLEN / 8) },
	})
}

// registerCustExtCSRs 登记厂商扩展配置/ECC/Cache 访问/分区组的**位域**。
//
// 这一组地址原先走 registerDumbCSRs 的「读回写入值、无位掩码」策略，导致
// RTL 的 WARL 截断（mccr2/mcper/mzoneid/mllcpid/meicr/msbepa）、操作位自清
// 脉冲（mcor）、「写只清不写」（mcer/mcer2）、RO 常量（mrvbr）在 golden 里看不到——定向用例
// 一断言掩码就必然与 ISS 分叉。这里按 RTL 的 WMASK 逐位建模，使两侧同口径
// （掩码来源：rtl/core/openpif_csr.sv 的 MCCR2_WMASK/MCPER_SPER_BIT 与
//  rtl/core/openpif_ecc_report.sv 的 MCER/MEICR/SBEPA 位域）。
//
// 仍未建模的同组地址（mcins/mcindex/mbeaddr/mhint/mllwp/
// mcer 的硬件错误字段）保持哑寄存器：它们的 RTL 存储是整 64 位，哑寄存器
// 的读回语义已经与 RTL 一致，不需要专门钩子。
func registerCustExtCSRs() {
	// mcor：操作位自清 + 单拍脉冲（as-built RTL o_mcor_pulse：写 1 后下一拍
	// 有效、读回恒 0；I-99/I-107 期间从 W1S 改为自清）。写入值不落库，只作为
	// Core.McorPulse 在下一拍输出；csrw 写 0 不产生脉冲。
	RegisterCSR(csrMcor, &CSRDef{
		Name: "mcor", Mask: ^uint64(0),
		Read: func(*Core, uint64) uint64 { return 0 },
		Write: func(c *Core, _, in uint64) uint64 {
			c.McorPulse = in
			c.mcorPulseFresh = true
			return 0
		},
	})
	// mccr2：只有 RW 位可写；其余位是硬件只读镜像（本 ISS 不建模硬件配置值，
	// 读回 0）。定向用例只断言 RW 位，只读位列在 waiver（W-CSR-EXT-2）。
	RegisterCSR(csrMccr2, &CSRDef{Name: "mccr2", Mask: mccr2Mask})
	// mcer/mcer2：软件写只做「写 0 清除」，不存储字段；无错误时读 0。
	RegisterCSR(csrMcer, &CSRDef{Name: "mcer", Mask: 0})
	RegisterCSR(csrMcer2, &CSRDef{Name: "mcer2", Mask: 0})
	// meicr/meicr2：RAMID/FATAL_INJ/INJ_EN 可写，其余位读 0。
	RegisterCSR(csrMeicr, &CSRDef{Name: "meicr", Mask: meicrMask})
	RegisterCSR(csrMeicr2, &CSRDef{Name: "meicr2", Mask: meicrMask})
	// mcper：SPER=bit0（复位 1，见 ResetCSRs）。
	RegisterCSR(csrMcper, &CSRDef{Name: "mcper", Mask: mcperMask})
	// mzoneid/mllcpid：RTL 只存 44/3 位，高位读 0。
	RegisterCSR(csrMzoneid, &CSRDef{Name: "mzoneid", Mask: mzoneidMask})
	RegisterCSR(csrMllcpid, &CSRDef{Name: "mllcpid", Mask: mllcpidMask})
	// msbepa/msbepa2：存物理地址（PA_W=40 位）。
	RegisterCSR(csrMsbepa, &CSRDef{Name: "msbepa", Mask: sbePaMask})
	RegisterCSR(csrMsbepa2, &CSRDef{Name: "msbepa2", Mask: sbePaMask})
	// mrmr：R1S4+ 已删除 —— 读 0、写无效、不报异常（表 4.6 注）。
	RegisterCSR(csrMrmr, &CSRDef{Name: "mrmr", Mask: 0})
	// mcdata0/1：手册 §19.4.3.3 **机器模式只读** —— 读 0、写投递非法。
	// 与 RTL I-111 的 E1 地址级只读判据同口径（0x7D4/0x7D5 是 01 编码）。
	RegisterCSR(csrMcdata0, &CSRDef{
		Name: "mcdata0", RO: true,
		Read: func(*Core, uint64) uint64 { return 0 },
	})
	RegisterCSR(csrMcdata1, &CSRDef{
		Name: "mcdata1", RO: true,
		Read: func(*Core, uint64) uint64 { return 0 },
	})
}

// registerDumbCSRs 登记手册列出但 ISS 不建模的寄存器族（哑寄存器策略，A-30）。
//
// 覆盖范围见 iss_matrix_csr.md §3.2：调试/触发器组、厂商 Cache/ECC/PMU/分区组、
// S 态扩展组。这些寄存器读回写入值、写忽略，绝不产生非法指令异常。
func registerDumbCSRs() {
	// 触发器组（调试单元）：tinfo 只读，其余可读写。
	RegisterCSR(csrTinfo, &CSRDef{
		Name: "tinfo", RO: true,
		Read: func(*Core, uint64) uint64 { return 0 },
	})
	registerDumbRange(isa.CSRTselect, isa.CSRTdata2+1) // tselect/tdata1/tdata2/tdata3
	registerDumbRange(0x7a5, 0x7a5)                    // tcontrol
	registerDumbRange(0x7a8, 0x7a8)                    // mcontext
	registerDumbRange(0x7b0, 0x7b3)                    // dcsr/dpc/dscratch0/dscratch1

	// 厂商 M 态扩展：mhcr..mcounterwen、Cache 访问组、PMU 事件组、
	// 扩展寄存器组 2、型号/调试信息组。
	registerDumbRange(0x7c1, 0x7c9)
	registerDumbRange(0x7d2, 0x7d9)
	registerDumbRange(0x7e0, 0x7e1)
	registerDumbRange(0x7f0, 0x7f7)
	registerDumbRange(0x7fb, 0x7fc)
	registerDumbRange(0xfc0, 0xfc3)
	registerDumbRange(0xfe0, 0xfe3)

	// 厂商 S 态扩展：sxstatus..sllwp、sbeaddr..ssbepa2、shpmcounter3..31。
	registerDumbRange(0x5c0, 0x5cd)
	registerDumbRange(0x5d0, 0x5d2)
	registerDumbRange(0x5f3, 0x5ff)
}

// registerDumbRange 把 [lo, hi] 内尚未登记的地址登记为哑寄存器。
func registerDumbRange(lo, hi uint16) {
	for a := lo; ; a++ {
		if _, ok := CSRDefs[a]; !ok {
			RegisterCSR(a, &CSRDef{Name: "dumb", Mask: ^uint64(0)})
		}
		if a == hi {
			return
		}
	}
}

// ── mstatus / sstatus 视图 ─────────────────────────────────────────

// statusSDOf 按 FS/VS/XS 汇总 mstatus/sstatus 的 SD 位（bit63）：
// 三个 2 位状态字段中任一为 Dirty(11b) 时 SD=1，其余情况下 SD=0。
//
// SD 是只读计算位（Priv 1.12 §3.1.6.6；手册 §19.1.2.1），不落库、不可写：
// mstatusWritableMask / sstatusWritableMask 都不含它，读路径在每次读取时重算。
// XS 在 OPENPIF 上恒 0（无扩展单元），保留判断是为了将来接入扩展单元时不漏汇总。
func statusSDOf(v uint64) uint64 {
	if (v&isa.MstatusFS)>>mstatusFSShift == stateDirty ||
		(v&mstatusVS)>>mstatusVSShift == stateDirty ||
		(v&isa.MstatusXS)>>mstatusXSShift == stateDirty {
		return mstatusSDMask
	}
	return 0
}

// MarkFSDirty 把 mstatus.FS 置为 Dirty(11b)。浮点指令退休时由 FP 执行器调用。
//
// SD 不在这里写：它是只读计算位，readMstatus/readSstatus 读时由 statusSDOf 合成。
// 写路径经 CSRWrite，因此 FS 的 WARL 掩码与 MPP 保留编码规则照常生效。
func (c *Core) MarkFSDirty() { c.markExtStateDirty(isa.MstatusFS, mstatusFSShift) }

// MarkVSDirty 把 mstatus.VS 置为 Dirty(11b)。向量指令退休时由 VEC 执行器调用。
// VS 是厂商私有字段 [10:9]（手册 §19.1.2.1），语义与 FS 相同。
func (c *Core) MarkVSDirty() { c.markExtStateDirty(mstatusVS, mstatusVSShift) }

// markExtStateDirty 是 FS/VS 置脏的唯一实现（stateDirty 的写入语义只此一处）。
// 字段已是 Dirty 时提前返回，避免每条浮点/向量指令都做一次 CSR 写。
func (c *Core) markExtStateDirty(field uint64, shift uint) {
	ms := c.csrPeek(isa.CSRMstatus)
	if (ms&field)>>shift == stateDirty {
		return
	}
	c.CSRWrite(isa.CSRMstatus, ms&^field|stateDirty<<shift)
}

// readMstatus 返回 mstatus 的架构读值：XS 恒 0、UXL/SXL 恒 2、SD 由 FS/VS 汇总。
func readMstatus(_ *Core, v uint64) uint64 {
	v &^= isa.MstatusXS | mstatusUXLMask | mstatusSXLMask | mstatusSDMask
	v |= mstatusUXLValue | mstatusSXLValue | statusSDOf(v)
	return v
}

// writeMstatus 是 mstatus 的 WARL 钩子：MPP=2'b10 是保留编码，写入时保持原值。
func writeMstatus(_ *Core, old, in uint64) uint64 {
	if (in>>isa.MstatusMPPShift)&0x3 == 2 {
		in = in&^isa.MstatusMPP | old&isa.MstatusMPP
	}
	return in & mstatusWritableMask
}

// readSstatus 返回 sstatus：mstatus 的字段投影（只读位由 readMstatus 补全）。
func readSstatus(c *Core, _ uint64) uint64 {
	return readMstatus(c, c.csrPeek(isa.CSRMstatus)) & sstatusReadMask
}

// writeSstatus 把 sstatus 的可写字段合并进 mstatus。
func writeSstatus(c *Core, _, in uint64) uint64 {
	ms := c.csrPeek(isa.CSRMstatus)
	nv := ms&^sstatusReadMask | in&sstatusWritableMask
	c.csrPoke(isa.CSRMstatus, writeMstatus(c, ms, nv))
	return in
}

// writeSIe 把 sie 的写入按 mideleg 逐位合并进 mie：未委托的位写无效。
func writeSIe(c *Core, _, in uint64) uint64 {
	mie := c.csrPeek(isa.CSRMie)
	deleg := c.csrPeek(isa.CSRMideleg)
	c.csrPoke(isa.CSRMie, mie&^deleg|in&deleg)
	return in & deleg
}

// writeSIp 把 sip 的写入按 mideleg 逐位合并进 mip：未委托的位写无效。
func writeSIp(c *Core, _, in uint64) uint64 {
	mip := c.csrPeek(isa.CSRMip)
	deleg := c.csrPeek(isa.CSRMideleg)
	c.csrPoke(isa.CSRMip, mip&^deleg|in&deleg)
	return in & deleg
}

// writeTvec 是 mtvec/stvec 的 WARL 钩子：BASE 低 2 位为 MODE。
// MODE ∈ {0,1} 有效；2'b10/2'b11 按保留处理，落回 direct（MODE=0，A-40）。
func writeTvec(_ *Core, _, in uint64) uint64 {
	mode := in & 0x3
	if mode > 1 {
		mode = 0
	}
	return in&^uint64(0x3) | mode
}

// writePMPCfg 是 pmpcfg 的 WARL 钩子：A=2'b10（NA4）不被支持（表 6.7），
// 逐字节把 NA4 归一为 OFF（A=2'b00）。
func writePMPCfg(_ *Core, _, in uint64) uint64 {
	out := in & pmpcfgAllMask
	for i := uint(0); i < 8; i++ {
		sh := i * 8
		if (out>>sh>>3)&0x3 == 2 {
			// NA4（A=2'b10）不支持：归一为 OFF，L/R/W/X 保留。
			out &^= uint64(0x18) << sh
		}
	}
	return out
}
