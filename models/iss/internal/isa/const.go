// 本文件集中定义常量：异常 cause、CSR 地址、mstatus 位、扩展位、编码掩码。
//
// 常量只提供「名字」，不做任何特权级/门控判断；判断逻辑属于 cpu 包。
//
// @spec-ref R3S1 第 4 章（CSR）、第 5 章（异常与中断）；RISC-V Privileged Spec 1.12
// @agent-caution CSR 地址与 cause 编码为冻结值，必须与手册附录 C/D 完全一致。
package isa

// 同步异常 cause（mcause/scause/ucause 的低位，最高位为 0）。
const (
	CauseInsnAddrMisalign  uint64 = 0  // 取指地址未对齐（C 扩展下 PC 为奇数）
	CauseInsnAccessFault   uint64 = 1  // 取指访问错误
	CauseIllegalInsn       uint64 = 2  // 非法指令
	CauseBreakpoint        uint64 = 3  // 断点（ebreak）
	CauseLoadAddrMisalign  uint64 = 4  // load 地址未对齐
	CauseLoadAccessFault   uint64 = 5  // load 访问错误
	CauseStoreAddrMisalign uint64 = 6  // store 地址未对齐
	CauseStoreAccessFault  uint64 = 7  // store 访问错误
	CauseEcallU            uint64 = 8  // U 模式环境调用
	CauseEcallS            uint64 = 9  // S 模式环境调用
	CauseEcallM            uint64 = 11 // M 模式环境调用
	CauseInsnPageFault     uint64 = 12 // 取指页错误
	CauseLoadPageFault     uint64 = 13 // load 页错误
	CauseStorePageFault    uint64 = 15 // store 页错误
)

// 异步中断编号（写入 mcause 时需与 InterruptBit 或运算）。
const (
	IntrUserSoft        uint64 = 0
	IntrSupervisorSoft  uint64 = 1
	IntrMachineSoft     uint64 = 3
	IntrUserTimer       uint64 = 4
	IntrSupervisorTimer uint64 = 5
	IntrMachineTimer    uint64 = 7
	IntrUserExternal    uint64 = 8
	IntrSupervisorExt   uint64 = 9
	IntrMachineExt      uint64 = 11
	IntrSupervisorGuest uint64 = 12
)

// InterruptBit 是 mcause 的最高位：为 1 表示异步中断。
const InterruptBit uint64 = 1 << 63

// InterruptCause 把中断编号合成为 mcause 值（最高位置 1）。
func InterruptCause(code uint64) uint64 { return InterruptBit | code }

// IsInterrupt 判断 mcause 值是否为中断。
func IsInterrupt(cause uint64) bool { return cause&InterruptBit != 0 }

// CSR 地址（12 位）。命名遵循特权规范，厂商私有寄存器以 MX 前缀区分。
const (
	// 非特权/浮点
	CSRFflags uint16 = 0x001
	CSRFrm    uint16 = 0x002
	CSRFcsr   uint16 = 0x003
	CSRVstart uint16 = 0x008
	CSRVxsat  uint16 = 0x009
	CSRVxrm   uint16 = 0x00a
	CSRVcsr   uint16 = 0x00f
	// CSRFxcr 是厂商私有寄存器（0x800，R3S1 §19.6.1.1）：本 ISS 只建模
	// BP16/BF16 位（bit31，1 = 16 bit 浮点按 bfloat16 解释）；读回另含
	// FCSR 的 fflags/FE 只读映射（与 RTL 同构，见 assumptions.md A-145）。
	CSRFxcr    uint16 = 0x800
	CSRCycle   uint16 = 0xc00
	CSRTime    uint16 = 0xc01
	CSRInstret uint16 = 0xc02
	CSRVL      uint16 = 0xc20
	CSRVtype   uint16 = 0xc21
	CSRVlenb   uint16 = 0xc22

	// U 模式
	CSRUstatus  uint16 = 0x000
	CSRUie      uint16 = 0x004
	CSRUtvec    uint16 = 0x005
	CSRUsCratch uint16 = 0x040
	CSRUepc     uint16 = 0x041
	CSRUcause   uint16 = 0x042
	CSRUtval    uint16 = 0x043
	CSRUip      uint16 = 0x044

	// S 模式
	CSRSstatus    uint16 = 0x100
	CSRSedeleg    uint16 = 0x102
	CSRSideleg    uint16 = 0x103
	CSRSie        uint16 = 0x104
	CSRStvec      uint16 = 0x105
	CSRScounteren uint16 = 0x106
	CSRSscratch   uint16 = 0x140
	CSRSepc       uint16 = 0x141
	CSRScause     uint16 = 0x142
	CSRStval      uint16 = 0x143
	CSRSip        uint16 = 0x144
	CSRSatp       uint16 = 0x180

	// M 模式
	CSRMstatus       uint16 = 0x300
	CSRMisa          uint16 = 0x301
	CSRMedeleg       uint16 = 0x302
	CSRMideleg       uint16 = 0x303
	CSRMie           uint16 = 0x304
	CSRMtvec         uint16 = 0x305
	CSRMcounteren    uint16 = 0x306
	CSRMenvcfg       uint16 = 0x30a
	CSRMstatush      uint16 = 0x310
	CSRMscratch      uint16 = 0x340
	CSRMepc          uint16 = 0x341
	CSRMcause        uint16 = 0x342
	CSRMtval         uint16 = 0x343
	CSRMip           uint16 = 0x344
	CSRPmpcfg0       uint16 = 0x3a0
	CSRPmpaddr0      uint16 = 0x3b0
	CSRMcountinhibit uint16 = 0x320
	CSRMhpmevent3    uint16 = 0x323
	CSRMcycle        uint16 = 0xb00
	CSRMinstret      uint16 = 0xb02
	CSRMhartid       uint16 = 0xf14
	// MSMPR（厂商 A 私有，R3S1 PDF p157）：bit0 = SMPEN（多核一致性使能），
	// 复位 0。WARL：只存 bit0，其余位读 0、写忽略（与 RTL `openpif_csr` 同口径）。
	CSRMsmpr     uint16 = 0x7f3
	CSRMvendorid uint16 = 0xf11
	CSRMarchid   uint16 = 0xf12
	CSRMimpid    uint16 = 0xf13

	// 厂商扩展（R3S1 附录 C：MXSTATUS/MHCR/MHINT 等）
	CSRMxstatus uint16 = 0x7c0
	CSRMhcr     uint16 = 0x7c1
	CSRMhint    uint16 = 0x7c5

	// 调试/触发（后续 DFX 轨使用，此处仅占位命名）
	CSRTselect uint16 = 0x7a0
	CSRTdata1  uint16 = 0x7a1
	CSRTdata2  uint16 = 0x7a2
	CSRTdata3  uint16 = 0x7a3
	CSRTinfo   uint16 = 0x7a4 // 只读：触发器信息
)

// CSRAddrPriv 返回 CSR 地址中编码的最小特权级（bits9:8）。
func CSRAddrPriv(addr uint16) uint8 { return uint8((addr >> 8) & 0x3) }

// CSRAddrReadOnly 返回 CSR 是否为只读（bits11:10 == 0b11）。
func CSRAddrReadOnly(addr uint16) bool { return (addr>>10)&0x3 == 0x3 }

// mstatus 位定义（M 模式视角）。
const (
	MstatusUIE      uint64 = 1 << 0  // 中断使能影子位（U）
	MstatusSIE      uint64 = 1 << 1  // 中断使能影子位（S）
	MstatusMIE      uint64 = 1 << 3  // 全局中断使能（M）
	MstatusUPIE     uint64 = 1 << 4  // 先前中断使能（U）
	MstatusSPIE     uint64 = 1 << 5  // 先前中断使能（S）
	MstatusMPIE     uint64 = 1 << 7  // 先前中断使能（M）
	MstatusSPP      uint64 = 1 << 8  // xret 前的特权级（S）
	MstatusMPP      uint64 = 3 << 11 // xret 前的特权级（M），2 bit
	MstatusMPPShift        = 11
	MstatusFS       uint64 = 3 << 13 // 浮点状态
	MstatusXS       uint64 = 3 << 15 // 扩展状态
	MstatusMPRV     uint64 = 1 << 17 // 修改特权级生效于数据访问
	MstatusSUM      uint64 = 1 << 18 // 允许 S 模式访问 U 页
	MstatusMXR      uint64 = 1 << 19 // 允许读可执行页
	MstatusTVM      uint64 = 1 << 20 // 拦截 satp 访问
	MstatusTW       uint64 = 1 << 21 // 拦截 wfi
	MstatusTSR      uint64 = 1 << 22 // 拦截 sret
	MstatusUXL      uint64 = 1 << 32 // 用户态 XLEN=64
	MstatusSXL      uint64 = 2 << 34 // 管理态 XLEN=64
	MstatusSD       uint64 = 1 << 63 // 脏状态位（FS/XS 非零时置位）
)

// mstatusFS 字段内编码的浮点状态值。
const (
	FSDirty uint64 = 3
	FSOff   uint64 = 0
)

// 扩展位掩码（misa 布局与 Entry.Ext 字符串共用同一套字母）。
const (
	ExtA uint64 = 1 << 0
	ExtC uint64 = 1 << 2
	ExtD uint64 = 1 << 3
	ExtF uint64 = 1 << 5
	ExtI uint64 = 1 << 8
	ExtM uint64 = 1 << 12
	ExtS uint64 = 1 << 18
	ExtU uint64 = 1 << 20
	ExtV uint64 = 1 << 21
)

// 扩展名字符串：Entry.Ext 与执行器门控都使用这些取值。
const (
	ExtNameI      = "I"
	ExtNameM      = "M"
	ExtNameA      = "A"
	ExtNameF      = "F"
	ExtNameD      = "D"
	ExtNameC      = "C"
	ExtNameV      = "V"
	ExtNameS      = "S"
	ExtNameZba    = "Zba"
	ExtNameZbb    = "Zbb"
	ExtNameZbc    = "Zbc"
	ExtNameZbs    = "Zbs"
	ExtNameZbkb   = "Zbkb"
	ExtNameZbkx   = "Zbkx"
	ExtNameZicond = "Zicond"
	ExtNameZfh    = "Zfh"
	ExtNameZfa    = "Zfa"
	ExtNameZc     = "Zc"
	ExtNameZicsr  = "Zicsr"
	ExtNameSystem = "System"
	ExtNameXThead = "XThead"
)

// 常用编码掩码，供手写表与生成表统一引用。
const (
	// MaskOpcode 仅匹配 bits6:0（主 opcode）。
	MaskOpcode uint32 = 0x7f
	// MaskFunct3 匹配 opcode + funct3。
	MaskFunct3 uint32 = 0x707f
	// MaskFunct7 匹配 opcode + funct3 + funct7（R 型全定长变体）。
	MaskFunct7 uint32 = 0xfe00707f
	// MaskFunct6 匹配 opcode + funct3 + funct6（RV64 移位立即数）。
	MaskFunct6 uint32 = 0xfc00707f
	// MaskAll 全 32 位精确匹配。
	MaskAll uint32 = 0xffffffff
	// MaskHalf 全 16 位精确匹配（压缩指令）。
	MaskHalf uint32 = 0xffff
)

// 主 opcode 常量，便于手写表核对。
const (
	OpLUI     uint32 = 0x37
	OpAUIPC   uint32 = 0x17
	OpJAL     uint32 = 0x6f
	OpJALR    uint32 = 0x67
	OpBranch  uint32 = 0x63
	OpLoad    uint32 = 0x03
	OpStore   uint32 = 0x23
	OpOPImm   uint32 = 0x13
	OpOP      uint32 = 0x33
	OpOPImm32 uint32 = 0x1b
	OpOP32    uint32 = 0x3b
	OpMiscMem uint32 = 0x0f
	OpSystem  uint32 = 0x73
	OpLoadFP  uint32 = 0x07
	OpStoreFP uint32 = 0x27
	OpOPFP    uint32 = 0x53
	OpOPV     uint32 = 0x57
	OpLoadV   uint32 = 0x07
	OpStoreV  uint32 = 0x27
	OpAMO     uint32 = 0x2f
	OpCustom0 uint32 = 0x0b
)
