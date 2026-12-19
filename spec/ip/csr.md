---
title: 特权模式与系统控制寄存器规格（R3S1 第 4 章 + 附录 C）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, csr, privilege, pmp, mstatus, r3s1]
related_docs:
  - scope.md
  - ../design/iss_matrix_csr.md
  - ../design/assumptions.md
  - 变更记录.md
section_meta: []
---

# 特权模式与系统控制寄存器规格

## 快速导航

| 我需要... | 章节 |
|---|---|
| 知道 M/S/U 三模式的权限边界 | §1.2 |
| 查 GPR/FPR/VR 的数量、位宽、访问范围与约束 | §1.3 |
| 查标准 M 模式 CSR 地址与关键位域 | §2.1 |
| 查标准 S/U 模式 CSR 与映射关系 | §2.2–§2.3 |
| 查厂商扩展 CSR 分组与 `mxstatus` 字段 | §2.4 |
| 知道非法访问 CSR 会抛什么异常 | §3.1–§3.2 |
| 查 WARL 位与 PMP/mseccfg 锁定语义 | §3.3 |
| 查 ISS/RTL 建模的硬约束 | §3.4 |
| 查手册没写的地方（UNKNOWN）与建议假设 | §3.5–§3.6 |
| 查逐 CSR 的完整清单与实现状态 | [`../design/iss_matrix_csr.md`](../design/iss_matrix_csr.md) |

**取证与页码约定**

- 来源：R3S1 用户手册（Rev.11，442 页，）。页码 = **PDF 页序**（印刷页 = PDF 页 − 27）。
- 主取证区间：第 4 章（§4.1–§4.8，PDF p59–p70）；位域细则取自附录 C（§19，PDF p365–p420）与 PMP 章节（§6.4，PDF p84–p87）。
- 标注：VERIFIED = 手册文本直述；INFERENCE = 按 RISC-V 特权规范推导；UNKNOWN = 手册未给；[INFERENCE] 结论不进入 RTL 判据，须先转为假设（§3.6）。

## 1 模式与寄存器组织

### 1.1 与其它产物的分工

- **本文**：模式/寄存器组织、CSR 分类、访问权限与 trap 行为、WARL 与锁定语义、位域要点。
- **不重复**：逐 CSR 的地址/权限/状态全表见 [`../design/iss_matrix_csr.md`](../design/iss_matrix_csr.md)（ISS I0 矩阵），本文只给分类骨架与关键位域，**不重抄其逐行清单**。
- **异常/中断**语义（`mcause`/`mtval` 取值、降级路径）归第 5 章产物，本文只给寄存器侧约束。
- 手册未给细节处置见 `spec/design/assumptions.md#A-16`、`#A-17`。

### 1.2 处理器模式

| 模式 | 权限边界 | 出处 |
|---|---|---|
| M（机器模式） | 最高权限；对内存、I/O 与启动配置功能完全可用；复位后在该模式开始执行 | R3S1 §4.1（PDF p59） |
| S（超级用户模式） | 不可访问 M 态控制寄存器，受 PMP 限制；以页式虚拟内存为核心能力 | R3S1 §4.1（PDF p59） |
| U（用户模式） | 最低权限，只能访问分配给 U 态的寄存器 | R3S1 §4.1（PDF p59） |

- 三种模式的区别体现在三点：寄存器访问、特权指令使用、内存空间访问（R3S1 §4.1，PDF p59）。
- 绝大多数指令三模式均可执行；改变系统状态的特权指令仅 S/M 可执行，指令级执行权限见附录 A/B（R3S1 §4.1，PDF p59）。
- 异常/中断**默认不降级**时一律进入 M 模式响应；响应时特权提升，`mret`/`sret` 返回低特权（R3S1 §4.1，PDF p59）。
- 降级通道由 `medeleg`（异常）与 `mideleg`（中断）控制（R3S1 §19.1.2.3–19.1.2.4，PDF p368–p369）。

### 1.3 寄存器视图与组织

图 4.1（PDF p59–p60）为**纯位图、无可用文本**，以下组织取自正文：

| 寄存器组 | 数量 × 位宽 | 访问范围 | 关键约束 | 出处 |
|---|---|---|---|---|
| GPR（x0–x31） | 32 × 64 bit | 三模式 | `x0` 硬件绑 0；ABI 名称与 RISC-V 一致（表 4.1） | R3S1 §4.3 表 4.1（PDF p60–p61） |
| FPR（f0–f31） | 32 × 64 bit | 三模式均可访问 | `f0` **不**绑 0；单精度只用低 32 位，高 32 位必须全 1 否则为非数；半精度只用低 16 位，高 48 位必须全 1 | R3S1 §4.4（PDF p61）、§4.7.2（PDF p69） |
| VR（v0–v31） | 32 × 128 bit | 三模式均可访问 | VLEN=128，`vlenb`=16；元素位宽 8/16/32/64 | R3S1 §4.5（PDF p62）、§19.3.3.7（PDF p392） |
| CSR | 见 §2 | 按寄存器各自权限 | 访问 trap 规则见 §3；逐项清单见 `../design/iss_matrix_csr.md` | R3S1 §4.6（PDF p62–p68） |

- FPR 硬件**不做数据格式检测**：解析方式由执行的浮点指令决定，精度一致性由编译器/程序保证（R3S1 §4.4.2，PDF p62）。
- FPR↔GPR 传送：`FMV.X.H/FMV.H.X`、`FMV.X.W/FMV.W.X`（R3S1 §4.4.1，PDF p61）；VR↔GPR/VR↔FPR 传送指令见 §4.5.1–4.5.2（PDF p62）。
- 整型数据无大小端之分，只有有符号/无符号；本核**仅支持小端**，高位在左（R3S1 §4.7.1 PDF p68、§4.8 PDF p70）。
- 指令操作数/结果通常为 64 bit；操作数宽度可显式编码（load/store）或隐含（index operation、byte extraction）（R3S1 §4.8，PDF p70）。

## 2 CSR 分类

### 2.1 标准 M 模式（表 4.3，PDF p63–p64）

分组：信息寄存器组、异常配置寄存器组、异常处理寄存器组、环境配置寄存器组、内存保护寄存器组、计时计数寄存器组、计数器配置寄存器组、调试/追踪（Trace）寄存器组、调试模式寄存器组（R3S1 表 4.3，PDF p63–p64）。逐项清单见 [`../design/iss_matrix_csr.md`](../design/iss_matrix_csr.md) §1。

| CSR | 地址 | 权限 | 关键位域 | 出处 |
|---|---|---|---|---|
| `mvendorid` | 0xF11 | M-RO | 全 64 位绑 0x5B7 | R3S1 §19.1.1.1（PDF p365） |
| `mimpid` | 0xF13 | M-RO | `[27:24]` 主版本、`[23:18]` 子版本、`[17:12]` 补丁版本 | R3S1 §19.1.1.3（PDF p365） |
| `mhartid` | 0xF14 | M-RO | hart 逻辑编号 | R3S1 §19.1.1.4（PDF p365） |
| `mconfigptr` | 0xF15 | M-RO | 为 0 表示不存在配置数据结构 | R3S1 §19.1.1.5（PDF p366） |
| `mstatus` | 0x300 | M-RW | SIE/MIE/SPIE/MPIE/SPP/MPP/FS/XS/MPRV/SUM/MXR/TVM/TW/TSR/VS/UXL/SXL/SD；**UXL=SXL=2 只读**（S/U 态 64 bit）、**XS 恒 0**（无扩展单元） | R3S1 §19.1.2.1 图 19.1（PDF p366–p368） |
| `misa` | 0x301 | M-RW（写无效） | 复位值 `0x8000_0000_00b4_112d`（手册复位值的 **B(bit1) 已按决策 1-02（2026-11-17）清 0**：本实现无 Zb* 译码，保留即虚报）；不支持动态配置，写操作无效果 | R3S1 §19.1.2.2（PDF p368） |
| `medeleg` | 0x302 | M-RW | 低 16 bit 与异常向量表一一对应，1=降级到 S 响应 | R3S1 §19.1.2.3（PDF p368） |
| `mideleg` | 0x303 | M-RW | 含 MCIE_DELEG / LCOFIE / SEIE_DELEG / STIE_DELEG / SSIE_DELEG（位号仅位图，见 §3.5 U-2） | R3S1 §19.1.2.4 图 19.2（PDF p369） |
| `mie` | 0x304 | M-RW | SSIE/MSIE/STIE/MTIE/SEIE/MEIE/LCOFIE/MCIE 使能位（位号仅位图） | R3S1 §19.1.2.5 图 19.3（PDF p370–p371） |
| `mtvec` | 0x305 | M-RW | `BASE[63:2]`（reset 0）+ `MODE[1:0]`：00=统一 BASE，01=异常用 BASE、中断用 BASE+4×cause | R3S1 §19.1.2.6 图 19.4（PDF p371） |
| `mcounteren` | 0x306 | M-RW | `[31:3]`=HPM_n（对应 `shpmcounter_n`/`hpmcounter_n` 的 S 访问位）、2=IR、1=TM（`time`/`stimecmp`）、0=CY（`scycle`/`cycle`）；置 0 时 S 访问将发生非法指令异常 | R3S1 §15.3.1 表 15.1（PDF p160） |
| `mscratch` | 0x340 | M-RW | 整 64 位软件暂存 | R3S1 §19.1.3.1（PDF p371） |
| `mepc` | 0x341 | M-RW | 整 64 位；支持 16 bit 指令，**最低位恒 0** | R3S1 §19.1.3.2（PDF p372） |
| `mcause` | 0x342 | M-RW | `Interrupt` 最高位区分中断/异常 + `Exception Code` 低位向量号 | R3S1 §19.1.3.3 图 19.5（PDF p372） |
| `mtval` | 0x343 | M-RW | 位宽 = MXLEN，保存异常原因（地址/指令码等） | R3S1 §19.1.3.4（PDF p372） |
| `mip` | 0x344 | M-RW | SSIP/MSIP(RO)/STIP/MTIP/SEIP/MEIP/LCOFIP/MCIP；SSIP 在 M 态可读写，delegate 后 S 态可读写、否则只读 | R3S1 §19.1.3.5 图 19.6（PDF p372–p374） |
| `menvcfg` | 0x30A | M-RW | STCE=63、PBMTE=62、CBZE、CBCFE=6、CBIE=[5:4]、FIOM=0 | R3S1 §19.1.4.1 图 19.7（PDF p374–p375） |
| `mseccfg` | 0x747 | M-RW | MML/MMWP/RLB（Smepmp 扩展），含一次性锁定语义 | R3S1 §19.1.4.2 图 19.8（PDF p375） |
| `pmpcfg0/2/…/14` | 0x3A0/0x3A2/…/0x3AE | M-RW | 每寄存器 8 项 × 8 bit：R=0、W=1、X=2、A=[4:3]、L=7。**as-built：默认 `PMP_ENTRIES=16` ⇒ 仅 `0x3A0`/`0x3A2` 实现**；`0x3A4…0x3AE` 与奇地址 `0x3A1/0x3A3/…` 不在实现集 → 读写都报 cause 2（A-217） | R3S1 §6.4.2.1 表 6.7（PDF p84–p85） |
| `pmpaddr0…63` | 0x3B0…0x3EF | M-RW | 存 `address[PA-1:2]`（as-built 38 bit），`bit[8:0]` 不参与鉴权。**as-built：默认 `PMP_ENTRIES=16` ⇒ 仅 `0x3B0–0x3BF` 实现**，`0x3C0–0x3EF`（`pmpaddr16…63`）不在实现集 → 读写都报 cause 2（A-217；`-DOPENPIF_PMP_64` 时全实现） | R3S1 §6.4.2.2 图 6.7（PDF p87） |
| `mcycle`/`minstret` | 0xB00/0xB02 | M-RW | 64 位周期/退休指令计数 | R3S1 §19.1.6.1–19.1.6.2（PDF p377） |
| `mhpmcounter3…18`/`mhpmevent3…18`/`mcountinhibit` | 0xB03–0xB12/0x323–0x332/0x320 | M-RW | **手册口径：仅 3…18 存在；19–31 及其控制寄存器/控制位均不存在**（表 4.3 列名写到 31，以 §15.1 为准）。**as-built：地址由 `openpif_pmu` claim 应答**，读 0、写无效果、**不陷入**（这些地址属实现集，不受 A-217 约束；见 §3.4、`../../plan/gap_closure.md` GC-05） | R3S1 §15.1（PDF p159）、表 4.3（PDF p63–p64）、§19.1.7（PDF p377–p378） |
| `tselect`/`tdata1–3`/`tinfo`/`tcontrol`/`mcontext` | 0x7A0–0x7A8 | M-RW/M-RO | 调试/追踪触发器组（与调试模式共享） | R3S1 表 4.3（PDF p64）、§19.1.8（PDF p378–p381） |
| `dcsr`/`dpc`/`dscratch0-1` | 0x7B0–0x7B3 | D-RW | 调试模式寄存器组 | R3S1 表 4.3（PDF p64）、§19.1.9（PDF p381–p383） |

### 2.2 标准 S 模式（表 4.4，PDF p64–p65）

| CSR | 地址 | 权限 | 关键位域/关系 | 出处 |
|---|---|---|---|---|
| `sstatus` | 0x100 | M/S-RW，U 访问非法 | 是 `mstatus` 的**部分映射** | R3S1 §19.2.1.1（PDF p383） |
| `sie` | 0x104 | S 可读；写权限逐位由 `mideleg` 决定；U 访问非法 | `mie` 的部分映射 | R3S1 §19.2.1.2（PDF p384） |
| `stvec` | 0x105 | S-RW，U 访问非法 | `BASE[63:2]`+`MODE[1:0]`，同 `mtvec` | R3S1 §19.2.1.3 图 19.19（PDF p384） |
| `scounteren` | 0x106 | S-RW | 授权 U 访问对应计数器 | R3S1 §19.2.1.4（PDF p384） |
| `scountovf` | 0xDA0 | S-RO | sscofpmf 计数器溢出；位定义转引官方规范（UNKNOWN，见 §3.5 U-5） | R3S1 §19.2.1.5（PDF p384–p385） |
| `senvcfg` | 0x10A | S-RW，U 访问非法 | CBZE=7、CBCFE=6、CBIE=[5:4]、FIOM=0 | R3S1 §19.2.2.1 图 19.20（PDF p385） |
| `sscratch`/`sepc`/`scause`/`stval`/`sip` | 0x140–0x144 | S-RW，U 访问非法 | `sepc` 最低位恒 0；`scause` 同 `mcause` 布局；`sip` 为 `mip` 部分映射且写权限由 `mideleg` 决定 | R3S1 §19.2.3（PDF p385–p386） |
| `satp` | 0x180 | S-RW，U 访问非法 | `MODE[63:60]`（0=Bare、8=Sv39、9=Sv48，其余保留）、`ASID[59:44]`、`PPN[43:0]` | R3S1 §6.2 图 6.4 表 6.6（PDF p83）、§19.2.4.1（PDF p387） |
| `scontext` | 0x5A8 | S-RW | 供 trigger 匹配的 S 态 context | R3S1 §19.2.5.1 图 19.22（PDF p387） |
| `stimecmp` | 0x14D | 条件 S-RW | 需 `menvcfg.STCE=1` **且** `mcounteren.TM=1` 才可读写，否则非法指令；U 访问非法 | R3S1 §19.2.6.1 图 19.23（PDF p387） |

### 2.3 标准 U 模式（表 4.5，PDF p65–p66）

| 组 | CSR | 地址 | 权限 | 关键位域 | 出处 |
|---|---|---|---|---|---|
| 浮点控制 | `fflags`/`frm`/`fcsr` | 0x001/0x002/0x003 | U-RW | `fflags` 为 `fcsr` 异常累积域映射；`frm` 为舍入模式映射 | R3S1 §19.3.1（PDF p388） |
| 计数（只读） | `cycle`/`time`/`instret` | 0xC00/0xC01/0xC02 | U-RO | 64 位；`cycle`=mcycle、`instret`=minstret、**`time` = CLINT mtime**（A-25）。as-built（A-152）：RTL 的 `openpif_core.i_mtime` 由集成层提供（`USE_RTL_PIC=1` 时取内部 PIC 的 mtime，否则取端口），MUST 与 CLINT 的 MTIMECMP **同源**；ISS 侧取指令计数，`rdtime` 的**值不参与 lockstep 比对** | R3S1 §19.3.2（PDF p389）；A-25/A-152 |
| 计数（只读） | `hpmcounter3…18` | 0xC03…0xC12 | U-RO | `mhpmcounter n` 的 U 态映射；19–31 不存在（见表 4.5 与 §15.1 的差异，U-12）。**as-built：地址由 `openpif_pmu` claim 应答**，读 0、**不陷入**（A-30 哑寄存器；§3.4、GC-05） | R3S1 §19.3.2.4（PDF p390）、§15.1（PDF p159） |
| 矢量 | `vstart`/`vxsat`/`vxrm`/`vcsr` | 0x008/0x009/0x00A/0x00F | U-RW | `vxrm[1:0]`∈{RNU,RNE,RDN,ROD}；`vstart` 每条矢量指令后清零 | R3S1 §19.3.3（PDF p390–p391） |
| 矢量 | `vl`/`vtype`/`vlenb` | 0xC20/0xC21/0xC22 | U-RO | `vtype`：VILL/VMA/VTA/VSEW/VLMUL；VSEW 非法值→矢量指令非法指令异常；`vlenb`=16 | R3S1 §19.3.3 表 19.2/19.3（PDF p391–p392） |

### 2.4 厂商扩展 CSR（表 4.6–4.8，PDF p66–p68）

| 模式 | 组 | CSR 范围（示例） | 地址 | 出处 |
|---|---|---|---|---|
| M | 处理器控制和状态扩展 | `mxstatus`、`mhcr`、`mcor`、`mccr2`、`mcer2`、`mhint`、`mrmr`、`mrvbr`、`mcer`、`mcounterwen`、`mhpmevent0/2` | 0x7C0–0x7C9、0x7E0–0x7E1 | R3S1 表 4.6（PDF p66） |
| M | 扩展寄存器组 2 | `mhpmcr`、`mhpmsr`、`mhpmer`、`msmpr`、`mzoneid`、`mllcpid`、`mllwp`、`msbepa`、`msbepa2` | 0x7F0–0x7F7、0x7FB–0x7FC | R3S1 表 4.6（PDF p66–p67） |
| M | Cache 访问扩展 | `mcins`、`mcindex`、`mcdata0/1`、`meicr`、`meicr2`、`mbeaddr`、`mcper` | 0x7D2–0x7D9 | R3S1 表 4.6（PDF p67） |
| M | 型号/调试扩展 | `mcpuid`、`mapbaddr`、`mapbaddr2`、`mhaltcause`、`mdbginfo`、`mpcfifo`、`mdbginfo2` | 0xFC0–0xFC3、0xFE0–0xFE3 | R3S1 表 4.6（PDF p67） |
| S | 扩展 | `sxstatus`、`shcr`、`scer2`、`scer`、`shint`、`shint2`、`scountinhibit`、`shpmcr`、`shpmsr`、`shpmer`、`sllcpid`、`sllwp`、`sbeaddr`、`ssbepa`、`ssbepa2`、`scycle`、`sinstret`、`shpmcounter3…18`（表 4.7 标到 31，编码却只到 0x5FF，与 §15.1 不自洽，见 U-12） | 0x5C0–0x5CD、0x5D0–0x5D2、0x5E0/0x5E2、0x5F3… | R3S1 表 4.7（PDF p67–p68） |
| U | 扩展浮点 | `fxcr` | 0x800 | R3S1 表 4.8（PDF p68）；位域：R3S1 图 19.50 / R2S1 §18.6.1.1 |

`mxstatus`（0x7C0，M-RW）关键位域（R3S1 §19.4.1.1，PDF p393–p395）：

| 字段 | 语义 | 出处 |
|---|---|---|
| `OFINT` | cycle/instret 事件溢出中断使能 | PDF p393 |
| `SPCE` | S 态可配置 L2 Cache partition | PDF p393 |
| `PMDU`/`PMDS`/`PMDM` | 分别禁止 U/S/M 态性能计数（0=允许） | PDF p393 |
| `PMP4K` | PMP 粒度控制；本核固定 4K，**该位无效** | PDF p393 |
| `MM` | 非对齐访问使能；默认 1，且仅 weak order（SO=0）区域支持 | PDF p393 |
| `UCME` | U 态可执行扩展 cache 指令（0→非法指令异常） | PDF p393–p394 |
| `CLINTEE`/`INSDE`/`CUSTISAEE`/`ZKTE`/`COPINSTEE`/`PM` | CLINT S 扩展、指令使能、厂商 ISA 扩展、ZKTE、协处理器指令、PM 域 | PDF p394–p395 |
| **`ZKTE`（bit23，2026-11-14 定案）** | **只读恒 1**（手册 p394「OpenPifV3 中固定为 1」）：软件写 0 无效，读值恒 1。复位读值 `mxstatus = 0xC080_8000`（PM=11 | ZKTE | MM）。**2026-11-14 起 RTL（`openpif_csr.sv`）与 ISS（`models/iss/internal/cpu/csr_defs.go`）一致**，11 个用例的 golden 同批重生成（见 `plan/done/zkte_golden_regen.md`） | PDF p394；`spec/ip/mxstatus_bitmap.md` |
| **`COPINSTEE`（bit24）/ `INSDE`（bit19）** | `COPINSTEE`：协处理器指令集使能，与 `CUSTISAEE`(22) **互斥**（同置 1 保持原值＝WARL，不抛异常），复位 0；`INSDE`：1 = 关闭 I-cache miss 的 D-cache snoop，复位 0 | PDF p394、p10660；`spec/ip/mxstatus_bitmap.md` |

注：字段名可用，**位号仅存在于图 19.28 位图**（PDF p393），见 §3.5 U-1。

**`CLINTEE` 的现状（2026-11-13 as-built）**：位号仍未定，`openpif_core` 在
`USE_RTL_PIC=1` 内部例化 `openpif_pic_top` 时把 `i_clint_ee` **恒接 1**
（`rtl/core/openpif_core.sv` 的 `g_pic` 块）。因此：

- 所有**已验证**的中断路径都不依赖该位 —— `m3_pic_core` 只断言 M 态
  `MTIP`/`MEIP`（以及 PLIC 的 claim/complete）；`CLINTEE` 只门控 CLINT 的
  **S 态**输出 `SSIP`/`STIMECMP`（`o_irq_ss`/`o_irq_st`）。
- 一旦位号确定（或某个用例要验 `mxstatus.CLINTEE=0` 的门控），MUST 回到
  `g_pic` 的例化处把 `1'b1` 换成 CSR 输出，并补一条 S 态负向用例；
  在那之前，「S 计时器/软中断可被 `CLINTEE=0` 屏蔽」这条手册语义**未被 RTL 覆盖**。

## 3 访问权限、trap 行为、WARL 与缺口

### 3.1 通用规则

| 情形 | 行为 | 出处 |
|---|---|---|
| M-RO CSR（`mvendorid`/`marchid`/`mimpid`/`mhartid`/`mconfigptr`）：非 M 访问，或 M 态写 | **非法指令异常** | R3S1 §19.1.1（PDF p365–p366） |
| M-RW CSR：非 M 模式访问（读或写） | **非法指令异常** | R3S1 §19.1.2.1（PDF p366）等各条 |
| S CSR（`sstatus`/`stvec`/`satp` 等）：U 模式访问 | **非法指令异常** | R3S1 §19.2.1.1（PDF p383）、§19.2.4.1（PDF p387） |
| PMP 控制寄存器（`pmpcfg*`/`pmpaddr*`） | **只能 M 模式访问**，其他模式访问产生非法指令异常 | R3S1 §6.4.2（PDF p84） |
| `misa` 写 | 不产生任何效果，**不报异常** | R3S1 §19.1.2.2（PDF p368） |
| `mrmr`（R1S4 起删除） | 读为零、写无效，**不触发异常** | R3S1 §4.6.2 注（PDF p67）、§19.4.1.7（PDF p403） |
| `sie`/`sip` 写 | 逐位由对应 `mideleg` 位决定是否可写 | R3S1 §19.2.1.2（PDF p384）、§19.2.3.4（PDF p386） |
| `mip.MSIP` | 只读；软件通过写 CLINT 的 MSIP 触发，查询 `mip.MSIP` | R3S1 §19.1.3.5（PDF p372–p373） |
| `stimecmp` 读写 | 需 `menvcfg.STCE=1` 且 `mcounteren.TM=1`，否则**非法指令异常** | R3S1 §19.2.6.1（PDF p387） |
| `mcounteren` 对应位=0 时 S 访问 `cycle`/`time`/`instret`/`hpmcounter_n` | **非法指令异常**（CY/TM/IR/HPM_n 逐位控制） | R3S1 §15.3.1 表 15.1（PDF p160） |
| **访问地址上不存在（未实现）的 CSR**：读或写 | **非法指令异常**（`mcause=2`，`mtval` = 指令编码） | **手册未覆盖** → 按 `../design/assumptions.md#A-217` 补齐（依据 RISC-V Unprivileged §Zicsr；R3S1 §19 各条只规定**已实现** CSR 的特权/只读约束） |

> **as-built 记录（2026-11-13，W-CSR-EXT-6 / boot panic 候选根因）**：`rtl/core/openpif_csr.sv` 的 `o_csr_access_illegal`
> 原先**只覆盖**上表的特权/只读写/TVM/计数器门控/触发器五类，**没有「地址未实现」这一项** ⇒ 未实现地址读回 0 且不陷入
> （`verification/testcases/directed/m3_csr_ext` 实测；ISS 一直是按规范投递 illegal，RTL 才是分叉方）。
> 修正（commit `0418ab89`，rebase 前的 `424c0c8f`；已 rebase 到 main）：未实现地址读写均投递 `mcause=2` 且 `mtval`=指令编码，
> 合法地址（含 `0x7c0`/`0x7c4`/`0x7A0`/`0xB03`/`0x3B0`/`0x14D` 等）不误判；boot 侧效果仅是让 OpenSBI 的 `mstateen0`
> 探测拿到预期陷阱（uart 的 ISA 扩展行少了 `smaia,smstateen`），**与内核 panic 无关**（跑满 200 M 拍仍在 `vpanic`，见
> `plan/boot_parallel_ckpt.md` §12.8 勘误）。
> **配套同步已完成**：① `verification/testcases/directed/m3_csr_ext` 删除 W-CSR-EXT-6 waiver 并增补 C.4（`csrr 0x7FF` → cause 2）；
> ② `verification/testcases/directed/m3_csr_cov` 期望无需改动（其地址均在实现集内），两个用例均 PASS + `signature: MATCH`；
> ③ 本文件 §2.1/§2.3/§3.4/§3.5/§3.6 与 `../design/assumptions.md`（A-30/A-63/A-98/A-157/A-163/A-203/A-209）、
> `../design/mas_*.md`、`../../plan/manual_gap_audit/part-A.md` 的「读 0/写忽略/不抛异常」口径已改写为
> 「**地址不在实现集 → 非法指令（A-217）**；地址在实现集内而未建模的位/功能仍是哑寄存器（A-30，读 0/读回写入值、写忽略、不陷入）」。

> **「实现集」的定义（`f_csr_impl()` 为准，`rtl/core/openpif_csr.sv`）**：`f_csr_impl()` 显式列出的标准/厂商扩展地址，
> 加上按表项数展开的 `pmpcfg0/2/…`（`PMP_ENTRIES/8` 个字）与 `pmpaddr0…PMP_ENTRIES-1`；三类外部 claim 一并放行——
> PMU 域（`0x320`/`0x323–0x33F`/`0x5C8–0x5CB`/`0x5E0–0x5FF`/`0x7C9`/`0x7E0–0x7E1`/`0x7F0–0x7F2`/`0xDA0`/`0x14D`/
> `0xB03–0xB1F`/`0xC03–0xC1F`，见 `wiring_req/pmu.md` §2.2）、ECC 域（`0x5C2/0x5C3/0x7C4/0x7C8/0x7D6/0x7D7/0x7FB/0x7FC`）、
> 触发器组（`0x7A0–0x7A5/0x7A8/0x5A8`）。**不在该并集内的地址 → 读写都非法**；`0x5C6`/`0x5C7`（`shint`/`shint2`）
> 在实现集内（全宽存储），**不陷入**；默认 `PMP_ENTRIES=16` 时 `pmpcfg0x3A4…0x3AE` 与 `pmpaddr0x3C0…0x3EF` 在实现集外，
> **读写都报 cause 2**（`-DOPENPIF_PMP_64` 时这些地址全部合法）。

### 3.2 由 `mstatus` 触发的访问限制

| 位 | 置 1 时的效果 | 出处 |
|---|---|---|
| `TVM` | S 态读写 `satp` 或执行 `sfence` → 非法指令异常 | R3S1 §19.1.2.1（PDF p367–p368） |
| `TW` | S 态执行 `wfi` → 非法指令异常 | R3S1 §19.1.2.1（PDF p368） |
| `TSR` | S 态执行 `sret` → 非法指令异常 | R3S1 §19.1.2.1（PDF p368） |
| `FS`=00 | 访问浮点寄存器相关操作产生异常；`FS` 为 dirty 判定依据（00 关闭/01 initial/10 clean/11 dirty） | R3S1 §19.1.2.1（PDF p367） |
| `VS`=00 | 访问矢量寄存器相关操作产生异常（未配置矢量单元时恒 0） | R3S1 §19.1.2.1（PDF p368） |
| `SD` | = 浮点/矢量/扩展单元 dirty 状态总和 | R3S1 §19.1.2.1（PDF p368） |

- `mstatus` 复位值：手册仅明示 `SPP` reset 为 1、`MPP` reset 为 `2'b11`（另 `mtvec.BASE` reset 为 0，与 `mstatus` 无关）；其余位复位值 UNKNOWN（见 §3.5 U-6）。
- `MPP` 合法编码为 00/01/11（10 未定义）；`mret` 依据 `MPP` 返回对应特权（R3S1 §19.1.2.1，PDF p367）。

### 3.3 WARL 与一次性锁定

| 对象 | 规则 | 出处 |
|---|---|---|
| `pmpcfg` 的 L/O(A)/X/W/R | 图上逐位标注 `(WARL)` | R3S1 §6.4.2.1 图 6.6（PDF p84） |
| `pmpcfg.A` | 00=OFF、01=TOR、10=NA4（**不支持**）、11=NAPOT（≥4KB） | R3S1 表 6.7（PDF p85） |
| `pmpaddr` | 存 `address[PA-1:2]`（WARL）；as-built **PA_W=40 ⇒ 38 bit**（RTL `openpif_params_pkg::PMP_ADDR_W`、ISS `pmpaddrMask`、RTL `openpif_pmp` 的 `AW` 三处同一口径，写 -1 读回 `0x3F_FFFF_FFFF`）；`bit[8:0]` 不用于鉴权（NAPOT 的 bit9 参与编码，A-46）；最小粒度 4KB | R3S1 §6.4.2.2 图 6.7（PDF p87） |
| `pmpcfg.L`=1 | 表项锁定，不可修改；TOR 模式下前一项 `pmpaddr` 亦不可改；锁定后所有模式均按 R/W/X 判定 | R3S1 表 6.7（PDF p85） |
| `mseccfg.RLB` | =1 时允许编辑已锁定的 `pmpcfg.L`；=0 且存在 `L=1` 项时 `RLB` 自身被锁定，只能硬复位 | R3S1 §19.1.4.2（PDF p375） |
| `mseccfg.MMWP` | 置 1 后永久锁定（仅硬复位可清）；M 态也按 PMP 表访问，表外访问被拒 | R3S1 §19.1.4.2（PDF p375） |
| `mseccfg.MML` | 置 1 后永久锁定；改变 PMP 权限解释模型（表 19.1，16 种 L/R/W/X 组合） | R3S1 §19.1.4.2 表 19.1（PDF p375–p376） |
| `mxstatus.PMP4K` | 本核固定 4K 粒度，不受该位影响（写入无效果） | R3S1 §19.4.1.1（PDF p393） |
| `misa` | 固定值，写无效 | R3S1 §19.1.2.2（PDF p368） |
| `mepc`/`sepc` | 16 bit 对齐，最低位恒 0 | R3S1 §19.1.3.2（PDF p372）、§19.2.3.2（PDF p386） |
| `vtype.VSEW` | 只允许 000/001/010/011；其他值执行矢量指令产生非法指令异常 | R3S1 §19.3.3.6 表 19.2（PDF p392） |

- MML=1 时 PMP 语义要点：`L=0,R=0,W=0,X=1` → M 态不可访问、S/U 仅为 execute-only；`L=0,R=1,W=1` 类为 shared 区域（M 可写、S/U 只读）；`L=1` 全部锁定至硬复位（`mseccfg.RLB=1` 例外）（R3S1 表 19.1，PDF p375–p376）。
- PMP 最终权限 = PMP 与 PTE 权限取「最小值」（R3S1 §6.5 场景 2，PDF p87）。

### 3.4 ISS / RTL 建模约束（由上述规格直接导出）

- CSR 访问需在**退休边界**生效，非法访问抛非法指令异常并写 `mcause`/`mtval`、PC 落 `mepc`（R3S1 §5.1，PDF p71）。
- `mepc` 必须屏蔽 bit0；`mtvec.MODE=01` 时中断入口 = `BASE + 4 × cause`（R3S1 §19.1.2.6，PDF p371）。
- **`fxcr`（0x800，U-RW）as-built（2026-11-13）**：`bit31 = BP16`（1 = 16 bit
  浮点按 bfloat16 解释，接 FPU 的 `i_fmt_bf16`）、`bit[26:24] = RM`（**fcsr.frm 的
  映射：读视图 + 写穿**——厂商宏 `FPURMCH/FPURMCF` 用 `slli x11,x11,24` 写这三位，
  动态舍入 `rm=111(DYN)` 据此取 frm）、`bit[4:0] = NX/UF/OF/DZ/NV`（FCSR 对应位的
  映射，**读视图 + 写穿到 `fcsr.fflags`**：厂商 `FPUEXCHK` 用 `csrrc x0, fxcr, 0x7f`
  清标志）、`bit5 = FE = |fflags`（派生）、`bit6 = BF16`（保留存储，语义未使用）；
  复位 0。位号依据：厂商用例 `ct_fpu_smoke.s:6`（用例集）
  的 `FPUBP16SET 1` → `csrw 0x800, 0x8000_0000`（bit31）与
  `fp_macro_inst.h:857`（用例集）的 `FPURMCH`（bit[26:24]）。**图 19.50
  的 OCR 单元格把 `RM` 画在 `[31:30]`、`BF16` 画在 bit6，与厂商用例冲突，以用例为准**；
  `fcsr` 仍是 flags/frm 的唯一权威存储，FXCR 不另存一份（写穿实现见
  `rtl/core/openpif_csr.sv` 的 `CSR_FXCR` 读写分支）。
- `misa` 复位值为常量 `0x8000_0000_00b4_112d`（R3S1 §19.1.2.2，PDF p368 的手册值 `…112f` 仅差 bit1，按决策 1-02 清 0），解码见 §3.5 U-7。
- `mstatus` 的 `XS` 恒 0、`UXL`/`SXL` 恒 2，写这些位必须被忽略（R3S1 §19.1.2.1，PDF p368）。
- PMU 的 **as-built（2026-11-13）**：RTL/ISS 只有 `mcycle`/`minstret`/`mcounteren`/`scounteren`/`time`（及 U 态 `cycle`/`instret`）有真实计数行为；`mhpmcounter3…18`/`mhpmevent3…18`/`mcountinhibit`/`hpmcounter3…18`/`scountovf`/`stimecmp`/`mhpmcr`/`shpmcr` 的**地址由 `openpif_pmu` claim 应答**（读 0 或读回写入值、写无效果、**不陷入**）——它们属实现集，不是 A-217 的「未实现地址」。**in-scope 目标**是 3…18 共 16 个（§15.1 p159：19–31 不存在），该目标是排期项而非已实现能力——缺口与判据见 `../../plan/gap_closure.md` GC-05，`mcounteren[31:19]` 回读定值见 U-12。
- 未在本文列出的厂商扩展 CSR（Cache/ECC/PMU/分区）分两类，**不得混用**：
  1. **地址在实现集内**（`f_csr_impl()` 显式列出，或由 PMU/ECC/触发器 claim）而未建模的**位/功能** → 哑寄存器：读 0 或读回写入值、写忽略未知位、**不陷入**（A-30）。
  2. **地址不在实现集内**（如 `0x7CA`、`0x7E2`、默认配置下的 `0x3A4…0x3AE`/`0x3C0…0x3EF`）→ 读写都投递**非法指令异常**（`mcause=2`、`mtval`=指令编码，A-217；见 §3.1）。
  逐项地址见 [`../design/iss_matrix_csr.md`](../design/iss_matrix_csr.md) §3.2（ISS 侧的哑寄存器建模口径仅描述第 1 类）。

### 3.5 UNKNOWN 清单

| ID | 缺口 | 现状/影响 | 取证 |
|---|---|---|---|
| U-1 | **2026-11-14 关闭**：`mxstatus` 位号已由图 19.28 逐格还原（`spec/ip/mxstatus_bitmap.md`）——`COPINSTEE=24`/`ZKTE=23`/`CUSTISAEE=22`/`INSDE=19`/`CLINTEE=17`/`UCME=16`/`MM=15`/`PM=[31:30]`，RTL 已按此建模。残留：`MAEE(21)` 本核不建模 | —— | R3S1 §19.4.1.1（PDF p393） |
| U-2 | `mstatus`/`mie`/`mip`/`mideleg` 全字段位号仅见于各自位图（图 19.1/19.2/19.3/19.6） | 位号需按 RISC-V 规范补齐 | R3S1 §19.1.2（PDF p366–p374） |
| U-3 | 未实现 CSR 地址（非法编号）的访问行为（读值、是否抛异常）手册未规定 | **已由 `../design/assumptions.md#A-217` 处置**：读写都投递非法指令（`mcause=2`）；本条保留为「手册缺口」记录，不再有开放实现问题 | R3S1 §4.6（PDF p62–p68）无总则 |
| U-4 | `stval`（0x143）、`shint`（0x5C6）、`shint2`（0x5C7）仅在表 4.4/4.7 列出，附录 C 无条目 | 位域/复位值未知 | R3S1 表 4.4（PDF p65）、表 4.7（PDF p68） |
| U-5 | `scountovf` 条目仅转引官方规范，未给位定义 | S 态计数器溢出中断查询无法精确建模 | R3S1 §19.2.1.5（PDF p384–p385） |
| U-6 | `mstatus`/`sstatus` 除 MPP/SPP 外的复位值未逐位给出；`mtvec.MODE` 取 10/11 的行为未定义 | 复位后 CSR 初值需按规范推定 | R3S1 §19.1.2.1（PDF p366–p368） |
| U-7 | **2026-11-17 定案（决策 1-02）**：`misa` 复位值解码为 I/M/A/C/D/F/S/U/V/X；**B(bit1) 已清 0**——本实现无 Zba/Zbb/Zbs 译码（`openpif_dec.sv` 零命中），保留即"声明支持但指令非法"。D(bit3) 与 A-17 的冲突已由 A-17b 消解（D 已实现并有用例）。残留：手册复位值 `…112f` 与本实现 `…112d` 差 bit1，属**有意偏离**（A-226） | 与手册复位值不再逐位一致，须在 ACT 报告「未实现及理由」与 `scope.md §2.1` 声明 | R3S1 §19.1.2.2（PDF p368）；`assumptions.md#A-17b`、`#A-226` |
| U-8 | `scounteren` 未授权 U 访问计数器时的异常类型手册未明写（S 侧已由表 15.1 明确为非法指令异常） | ISS 需选定 U 侧 trap 类型 | R3S1 §19.2.1.4（PDF p384）、§15.3.1 表 15.1（PDF p160） |
| U-9 | 图 4.1 寄存器视图为纯位图（PDF p60），图中除 GPR/FPR/VR/CSR 外的视图不可文本抽取 | 仅按正文建模 GPR/FPR/VR/CSR | R3S1 §4.2 图 4.1（PDF p59–p60） |
| U-10 | `mcause` 中 `Exception Code` 的精确位宽边界由位图 OCR 得出（bit63 为 Interrupt） | ISS 内部按 MXLEN-1 位处理即可，回读屏蔽需定值 | R3S1 §19.1.3.3 图 19.5（PDF p372） |
| U-11 | `menvcfg.CBZE` 的位号只能从图 19.7 位图读出（标 7），正文未直述 | 与 `senvcfg.CBZE=7` 一致（INFERENCE） | R3S1 §19.1.4.1 图 19.7（PDF p374） |
| U-12 | PMU 计数器编号 19–31：§15.1 明确 **19–31 不存在**，但表 4.3/4.4/4.5/4.7 仍列到 31、`mcounteren[31:3]` 仍定义 HPM_19…HPM_31，且 `shpmcounter` 编码只到 0x5FF（容不下 3…18 的 16 个编号） | 19–31 地址的访问行为（由 `openpif_pmu` claim 应答：读 0/写忽略、不陷入）与 `mcounteren` 高 13 位回读值需定值 | R3S1 §15.1（PDF p159）、表 15.1（PDF p160）、表 4.3（PDF p63–p64）、表 4.7（PDF p68） |

### 3.6 建议新增假设（交 `spec/design/assumptions.md` 收录，本文不改该文件）

| 建议 ID | 假设内容 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| A-29（建议） | 位图缺失位号的标准 CSR（`mstatus`/`mie`/`mip`/`mideleg`）按 RISC-V Priv 1.10 标准位分配建模；`medeleg` 仅低 16 位有效 | R3S1 图 19.1/19.2/19.3/19.6 为位图（PDF p366–p374）；RISC-V Priv 1.10 规范原文（外部参考语料，） | CSR 模型、异常/中断路径 | 与手册位图逐位人工核对；定向用例覆盖各中断位 |
| A-30（建议） | **实现集内**地址的未建模位/功能按哑寄存器（读 0 或读回写入值、写忽略未知位、不陷入）；**地址不在实现集**→ 非法指令（见 A-217） | 手册无总则（U-3）；与 `iss_matrix_csr.md` §3.2 一致 | CSR 译码默认分支 | 哑地址读写用例：实现集内地址无 `mcause=2`（`wt_csr_unimpl` 的合法地址段）、实现集外地址必 `mcause=2`（同用例 0x3FF/0x7FF/0xFFF 段） |
| A-31（建议） | `mxstatus` 位号在图 19.28 转录完成前由本地转录脚本（）人工核准，结论写入 `spec/design/`；在此之前扩展开关位不建模，`COPINSTEE` 默认按 0（协处理器指令非法） | R3S1 §19.4.1.1（PDF p393）；`spec/ip/coprocessor_interface.md` | 协处理器指令使能、Cache/CLINT 扩展开关 | 位图转录比对；协处理器定向用例 |
| A-32（建议） | `misa` 作为只读常量实现手册复位值（含 D 位）；`misa` 是信息性字段而非使能依据。**2026-11-13 更新**：D 已实现（A-17b），原「D 指令译码仍按 A-17 判非法」作废；V 位仍属声明超前（`spec/design/assumptions.md#A-156`） | R3S1 §19.1.2.2（PDF p368） | 译码、`misa` CSR | `misa` 回读断言 + D 指令正向（`m2_fp_d`）/ V 指令非法（GC-01 前） |
| A-33（建议） | U 态计数器授权违规按非法指令异常处理（S 侧已由表 15.1 明确，U 侧未明写；沿用 Priv 规范语义） | R3S1 §15.3.1 表 15.1（PDF p160）、§19.2.1.4（PDF p384）（U-8） | `cycle`/`time`/`instret`/`hpmcounter` 的 U 态访问路径 | U 态访问未授权计数器的定向用例 |

## 4 缺口补齐波次（2026-11-13，as-built）

> 与 `spec/design/assumptions.md#A-198`…`#A-208` 配套；本节只记**软件可见行为**。

| 组 | CSR | as-built |
|---|---|---|
| V 扩展 | `vstart(008)/vxsat(009)/vxrm(00A)/vcsr(00F)/vl(C20)/vtype(C21)/vlenb(C22)` | 前 4 个可读写（`vcsr[2:1]=vxrm`、`[0]=vxsat`）；`vl/vtype/vlenb` 只读且**不受 [9:8] 特权编码限制**（U 可读）；`vtype` 的 `vill` 固定在 **bit63**，`vstart` 低 7 位有效（VLEN=128），`vlenb=16`。`vsetvl` 族写 `vl/vtype`、每条矢量指令完成写 `vstart=0`（load fault 时写故障元素号）。`mstatus.VS` 在矢量退休置 Dirty；**VS=Off 不门控**矢量指令（A-202） |
| 平台 ID | `mvendorid(F11)=0x5B7`、`marchid(F12)=mimpid(F13)=mconfigptr(F15)=mcpuid(FC0)=mapbaddr(FC1)=mapbaddr2(FC3)=0`、`mrvbr(7C7)=RESET_PC[39:0]`、`mrmr(7C6)` 读 0/写忽略 | 只读（`mrvbr`/`mcpuid` 等 M-RO）；`mhartid` 保持「非 M 访问 → cause 2」 |
| 调试扩展 | `mhaltcause(FE0)`（RO，最近一次进调试原因）、`mdbginfo(FE1)/mpcfifo(FE2)/mdbginfo2(FE3)` 读 0 | 触发器组 `tselect(7A0)/tdata1-3(7A1-3)/tinfo(7A4)/tcontrol(7A5)/mcontext(7A8)/scontext(5A8)` 由 `openpif_trigger` 应答；`tinfo` 写 → cause 2 |
| MXSTATUS | 位号 A-198（`MM` 由图 19.28/18.27 双图定案 = bit15）；`PM[31:30]` 只读派生（当前特权级）、`CLINTEE=17`（CLINT S 中断门控，接到 PIC）、`UCME=16`（U 态 cache 指令）、`SPCE=9`、`OFINT=8`、`PMDU/PMDS/PMDM=10/11/13`（权威在 `mhpmcr`，读时合成） | 复位值 `0x0000_8000`（只置 MM=bit15；`0x638000` 的其余位仍为 A-198 的 open 项）；`SXSTATUS` 是 mxstatus 映射（只 MM 可写） |
| MCPER | `MCPER(7D9).SPER=bit0`（推定），复位 1 | S 态 cache 维护指令权限：`SPER=0` → cause 2；M 态不受限，U 态由 `UCME` 决定。权限范围按 A-169 取**全部 cache 类指令**（表 3.9 的 18 条 + `l2cache.*` 3 条 = RTL `openpif_xt_is_cache` 的 21 条），RTL 与 ISS 逐条同口径（判据：`openpif_core.sv` 的 `ex_xt_illegal` / `exec_cust_ext.go` 的 `execThCacheOp`；用例 `verification/testcases/directed/m3_csr_ext2` §B） |
| MHINT | `MHINT(7C5)` 实现 DPLD(2)/AMR(3)/AMR2(5)/IPLD(8)/D_DIS([14:13])/ECC(19) 位号；复位 0 | `IPLD` → `l1i_cfg_ipld`；`DPLD/D_DIS/AMR` → `openpif_l1d_pf`/`openpif_l1d_amr`；其余位读 0 |
| 扩展存储面 | `MCOR/MCCR2/MCINS/MCINDEX/MCDATA0-1/MZONEID/MLLCPID/MLLWP/SHINT/SHINT2/SENVCFG` 等 | 地址全部在实现集内 ⇒ 不陷入；**可写位不都是全宽**（WARL 掩码，RTL 与 ISS 同口径，A-203）：`MCOR` = W1S 粘滞（写 1 置位、写 0 不清）；`MCCR2` = `0x1_CE71_0001`（L2EN/TPRF/DLAT/TLAT/IPRF/PAE，RFE/ECCEN/TSETUP/DSETUP 为硬件只读镜像）；`MCPER` = bit0；`MZONEID` = [43:0]；`MLLCPID` = [2:0]；`MEICR/MEICR2` = `0xE000_0003`（RAMID[31:29]/FATAL_INJ/INJ_EN）；`MSBEPA/MSBEPA2` = PA_W=40 位；`MCER/MCER2` = 软件只「写 0 清除」、不存储写入值；`MCINS/MCINDEX/MCDATA0-1/MBEADDR/MHINT/MLLWP` 全 64 位存储。功能位（预取/路预测/AMR/ECC 上报/分区生效）待原厂位图（A-203）。判据用例：`verification/testcases/directed/m3_csr_ext2` §A |
| PMU 域 | `mcountinhibit/mcounterwen/mhpmcr/mhpmsr/mhpmer/mhpmevent*/mhpmcounter*/scountovf/stimecmp` | 由 `openpif_pmu` 应答（CSR 侧 `i_pmu_claim` 委派）；`mcycle/minstret` 仍在 csr，PMU 出递增门控；`mip.LCOFIP` 由 PMU 溢出脉冲置位；`STCE=1` 时 `stimecmp` 是 STIP 源 |
| ECC 域 | `MCER/SCER/MCER2/SCER2/MEICR/MEICR2/MSBEPA/MSBEPA2` | 由 `openpif_ecc_report` 应答；`mip.MCIP(16)` 由 L1 fatal ECC 驱动（不可写）；`SCER/SCER2` 写 → cause 2（csr 就地判，A-207） |
| 实现集外地址 | 例：`0x7CA`、`0x7E2`、`0x3A4…0x3AE`（默认 16 项）、`0x3C0…0x3EF`（默认 16 项）、`0x3FF`、`0x7FF`、`0xFFF` | **读写都投递非法指令异常**（`mcause=2`、`mtval`=指令编码，A-217）。判据 = `!f_csr_impl(addr) && !PMU claim && !ECC claim && !trig_sel`；调试抽象访问同口径（`o_dbg_csr_err`） |
| S 视图 | `SLLCPID(5CC)/SLLWP(5CD)` 需 `MXSTATUS.SPCE=1`（否则 cause 2）；`SHCR/SCER/SCER2` 只读映射；`SSBEPA/SSBEPA2/SBEADDR` 暂读 0（A-206 的遗留） | — |

