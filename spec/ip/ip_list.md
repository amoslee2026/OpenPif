---
title: OpenPif（原 OPENPIF）通用 IP 清单（workplan 1.2）
type: list
purpose: checklist
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: output
tags: [spec, ip, w0]
related_docs:
  - scope.md
  - 变更记录.md
  - ../design/assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）通用 IP 清单（workplan 1.2）

| 我需要 | 章节 |
|---|---|
| 判断某个 IP 该不该我们做 | §1 |
| 逐项 IP：协议、交付范围、生成方式、验证方式 | §2.1 §2.2 §2.3 §2.4 |
| 交给 `ipgen` 生成哪几个、为什么 | §3 |
| 手册没写或自相矛盾的地方 | §4 |

## 1. 判定口径与证据链

### 1.1 交付范围三分类

| 分类 | 定义 | 依据 |
|---|---|---|
| **in-CPU** | OpenPif IP 包自身交付的三个可生成单元：集群 RTL（`OPENPIF_MP_RTL_FACTORY`）、中断控制器 `pic_top`（`OPENPIF_PIC_FACTORY`）、调试逻辑 `tdt_dmi_top`（`RV_DEBUG_FACTORY`）。OpenPif 必须自行实现 | 集成手册 PDF p11 / printed 5（图 2.1 数据文件结构）、PDF p16 / printed 10（三个 FACTORY 各自跑同一配置流程） |
| **SoC-side** | 只在 Smart 参考平台与 Smart_Run 仿真 SoC 内出现的桥、外设、存储器，用于把 OpenPif 集成为可运行系统；不属 OpenPif IP 交付 | 集成手册 PDF p25 / printed 19（表 3.1 仿真平台 MemoryMap）、PDF p25 / printed 19（§3.3 Smart_Run 的 SoC 结构）；集成示例只由 cluster + `tdt_dmi_top` + `pic_top` 组成（PDF p33 / printed 27 §4.2.1） |
| **out-of-scope** | 本基线手册已删除，或两本手册均无描述 | `scope.md` §3；R3S1 PDF p29 / printed 2（§1.2.2 浮点只列半精度/单精度） |

边界补充：Memory 宏与 ICG 是**工艺库替换件**（集成手册 PDF p16–p21 / printed 10–15，§2.6/§2.7），不按通用 IP 计；Memory 清单见并行产物 `spec/ip/sram_list.md`。

### 1.2 生成方式三口径

| 口径 | 含义 |
|---|---|
| `ipgen` 生成 | 用实验工作区中的 `ipgen`（DesignWare Foundation Cores 的可综合 Python 重实现）产出接口一致的可综合 Verilog。该工具当前 71 个组件**全部是算术数据通路**（FP/整型算术、前导零/规格化、超越函数），没有任何总线、寄存器文件或协议类组件（依据该工具的 README「已实现（Wave 1）」表与 `build/catalog.json` 的 71 项名单） |
| 手写 RTL | 按手册寄存器表/信号表编写可综合 RTL；寄存器地址映射类可直接由本地 regmap 生成脚本生成断言 |
| 行为模型 | 只求仿真可跑通，不追求可综合与 PPA；用于 SoC-side 桥与外设 |

### 1.3 验证方式口径

| 手段 | 适用范围 |
|---|---|
| 与 ISS lockstep 对拍 | 指令语义、CSR、异常/中断、cache/TLB 行为（`models/iss/` + 本地 ISS 契约文档，） |
| VCS + 定向用例/回归 | 需覆盖率统计的模块（<EDA_NODE> 站点） |
| Verilator 本地快检 | lint 与快速功能自查，不作签核判据 |
| AMBA VIP | AXI/AHB/APB 桥与接口，`ipgen` 工具内的 `vipgen/svt/amba/{axi,ahb,apb}`（实验工作区，） |
| regmap 断言 | CLINT/PLIC/pic_top 等纯寄存器块，由手册表 10.1/10.2 驱动 |
| Formality LEC + 原厂逐拍对拍 | `ipgen` 生成的算术核（组合核做 LEC，时序核做逐拍） |

### 1.4 页码约定

- `R3S1 pN` = 《厂商 R3S1 用户手册》PDF 第 N 页（印刷页 = N − 27）。
- `集 pN` = 《厂商 R2S1 集成手册》PDF 第 N 页（印刷页 = N − 6）；R3S1 集成手册无公开件，见 `spec/design/assumptions.md#A-16`。

## 2. IP 清单

### 2.1 集群内部（in-CPU）

| ID | 名称 | 协议/接口 | 交付范围 | 生成方式 | 验证方式 | 手册出处 |
|---|---|---|---|---|---|---|
| IP-01 | OpenPif cluster 顶层（1–4 核 + CIU + L2 + BIU 集成） | AXI/ACE master 128b、DCP slave 128b、LLP、APB master→`pic_top`、APB slave←`tdt_dmi_top`、每核 6 路中断、低功耗、DFT、TEE | in-CPU | 手写 RTL（顶层参数化与连线） | top smoke + ISS lockstep + 门级仿真 | R3S1 p28 §1.2.1（p28 / printed 1）、p39 §2.3（p39 / printed 12）；集 p11（图 2.1）、p16 / printed 10 |
| IP-02 | CIU（数据一致性接口单元） | 内部：L1D ↔ L2 ↔ BIU；MESI、2 路监听缓冲、TLB/ICache 无效广播 | in-CPU | 手写 RTL | 多核 litmus（独占/监听/写合并）+ ISS 对拍 | R3S1 p39 §2.3.1（p39 / printed 12） |
| IP-03 | L2 Cache（16 路，256KB–8MB，ECC） | 内部 CIU 接口 + SRAM 宏接口；Tag/Data 访问周期可配 | in-CPU | 手写 RTL；宏由 `sram_list` 提供 | cache 定向用例 + ECC 错误注入（`MEICR2`）+ 替换策略检查 | R3S1 p39 §2.3.2（p39 / printed 12）、p30 表 1.1（p30 / printed 3）、p99 L2 ECC（p99 / printed 72） |
| IP-04 | 主设备接口（BIU） | AXI4 或 ACE，128b，地址 40/48 可配，1:1–1:8 同步分频，INCR/WRAP4 且 LEN=1/4，支持 exclusive，读 outstanding 7n+42 / 写 12n+32 | in-CPU | 手写 RTL（AXI 子集） | AMBA AXI VIP + 协议检查 + ID 编码断言（表 11.2/11.3） | R3S1 p127–p129 §11.1（p127 / printed 100、p129 / printed 102）；集 p57–p60 §6.1/6.2（p57 / printed 51）、p38 表 4.5 |
| IP-05 | DCP 从设备接口 | AXI4 slave，128b，AxID 5 bit，读写各 8 并发，仅 INCR 且 LEN=0/3，CACHE∈{4'b1111,4'b1011,4'b0111}，SIZE=3'b100，无 exclusive | in-CPU（可配） | 手写 RTL | AXI slave VIP + 非法属性返回 SLVERR 断言 + 与 DMA 模型的一致性 litmus | R3S1 p137–p140 §11.2（p137 / printed 110、p140 / printed 113）；集 p41 表 4.6（p41 / printed 35）、p63 §6.3（p63 / printed 57） |
| IP-06 | LLP（低延时外设接口） | AXI4 master，数据 128b，地址 40/48 可配，读 7/核、写 12/核，CPU:LLP = 1:N（N≤8），支持非对齐 | in-CPU（可配） | 手写 RTL | AXI VIP + outstanding 计数断言 + 与主接口 ID 不重叠断言（表 11.15/11.16） | R3S1 p141–p143 §11.3（p141 / printed 114、p142 / printed 115）；集 p65–p68 §6.4（p65 / printed 59）、p67 表 6.10 |
| IP-07 | PMU（性能监测单元） | CSR 面：`mhpmcounter3~18`、`mhpmevent3~31`、`mcountinhibit`、`scountinhibit`、起始/终止触发寄存器；溢出中断 | in-CPU | 手写 RTL | CSR 定向 + 事件计数与 ISS 对拍 + 溢出中断用例 | R3S1 p159 §15.1（p159 / printed 132）、p160–p170 §15.3/§15.5、p369 `LCOFIE`（p369 / printed 342） |
| IP-08 | 集群内调试单元（DM + `tdt_mp_top`） | APB slave（`tdt_dmi_paddr[11:0]`、`psel/penable/pwrite`、`prdata[31:0]`、`pready/pslverr`）；RISC-V Debug 0.13.2；SBA 可选 AXI | in-CPU | 手写 RTL | DMI 序列（abstract command / program buffer）+ 同步与异步调试用例 + SBA 访问 | R3S1 p40 §2.4.3（p40 / printed 13）、p148–p149 §13.1–13.2（p148 / printed 121）、p153 PD_TDT；集 p45 表 4.8（p45 / printed 39） |
| IP-09 | 协处理器接口 | `custom0~3`，scalar/vector/fp 三类源操作数，`valid/ready`，最多 32 个协处理器 | in-CPU（M4） | 手写 RTL | 协处理器 mock + 定向用例，逐条对 `coprocessor_interface.md` | R3S1 p144–p147 第十二章（p144 / printed 117、p147 / printed 120） |

### 2.2 OpenPif IP 包内、集群外（in-CPU，外置）

| ID | 名称 | 协议/接口 | 交付范围 | 生成方式 | 验证方式 | 手册出处 |
|---|---|---|---|---|---|---|
| IP-10 | `pic_top`（外置中断控制器） | APB slave × cluster（每 cluster 32b 地址 + 2b `pprot` 特权）、`pad_pic_plic_int_vld/cfg[i]`、`plic_hartx_{me,se}_int`、`clint_hartx_{ms,mt,ss,st}_int`、`pad_pic_sys_cnt[63:0]`；`pic_clk` = `pll_cpu_clk` 二分频，`clusterx_clk` 与 `pic_clk` 异步 | in-CPU（`OPENPIF_PIC_FACTORY`） | 手写 RTL | regmap 断言（表 10.1/10.2）+ 仲裁/阈值/claim 用例 + 多 cluster 分发用例 | 集第七章 p69–p71（p69 / printed 63、p71 / printed 65）、p51 §5.2（p51 / printed 45）、p50 图 5.1 注解（p50 / printed 44）；R3S1 p31 表 1.1（p31 / printed 4）、p40 §2.4.1 |
| IP-11 | CLINT | 64 位系统计时器 + 每核 `MSIP`/`MTIMECMP`/`STIMECMP`；最多 256 核；仅字对齐访问；寄存器偏移自 0x4000000 起 | in-CPU（`pic_top` 内） | 手写 RTL（寄存器表可代码生成） | regmap 断言 + 软件中断/计时器定向 + 与 ISS 对拍 | R3S1 p113 §10.1.1（p113 / printed 86，表 10.1）、p116 §10.1.2、p117–p118 §10.1.3/10.1.4 |
| IP-12 | PLIC | 最多 1023 中断源、32 级优先级、最多 256 核 × 2 目标；寄存器组 `PLIC_PRIO/IP/IE/CTRL/TH/CLAIM`；L2 ECC 固定为 ID 1 | in-CPU（`pic_top` 内） | 手写 RTL | regmap 断言 + 仲裁/阈值/claim-complete 用例 + 电平/脉冲源用例（`pad_pic_plic_int_cfg`） | R3S1 p119–p126 §10.2（p119 / printed 92、p126 / printed 99）、p100 ECC 中断 ID（p100 / printed 73）；集 p69 表 7.1 |
| IP-13 | `tdt_dmi_top`（JTAG 转 APB 调试桥） | JTAG 5 线（`tclk/tms/tdi/tdo/trst_b`）+ APB master（1–32 端口，`paddr[11:0]`）+ 可选 SYSAPB slave | in-CPU（`RV_DEBUG_FACTORY`） | 手写 RTL | TAP 状态机 + DMI 事务 + 多 cluster 端口路由 + SYSAPB 访问 | 集第八章 p72–p73（p72 / printed 66、p73 / printed 67）、p45 表 4.8；R3S1 p31 表 1.1、p153 PD_TDT（p153 / printed 126） |
| IP-14 | 标量浮点数据通路（FALU/FMAU/FDSU） | FP16/FP32；加/乘/融合乘加/除/开方/比较/格式转换；IEEE-754 舍入与异常标志 | in-CPU | `ipgen` 生成（见 §3） | ipgen 本地 Verilator 对拍 + <EDA_NODE> VCS 与原厂逐拍 + Formality LEC；系统级 FP 指令定向 | R3S1 p38 §2.2.3（p38 / printed 11）、p29 §1.2.2（p29 / printed 2）、p32 表 1.2（p32 / printed 5） |
| IP-15 | 矢量浮点数据通路（VFALU/VFMAU/VFDSU） | VLEN=128；FP16/BF16/FP32；矢量加/乘/融合乘加 | in-CPU | `ipgen` 生成（见 §3） | 同上 + RVV 浮点定向 | R3S1 p38 §2.2.3、p29 §1.2.3、p101 第八章（p101 / printed 74） |
| IP-16 | 整型除法器（基 16 SRT） | 64b 有/无符号除法与取余，`DIV/DIVU/DIVW/DIVUW`，3–20 周期随操作数变化 | in-CPU | `ipgen` 生成（见 §3） | ipgen 对拍 + 指令定向（除零/溢出语义） | R3S1 p38 §2.2.3、p45 表 3.2（p45 / printed 18）、p211 §17.2.1（p211 / printed 184） |
| IP-17 | 矢量整型除法（VDIVU） | 按 SEW 逐 lane 的有/无符号除法 | in-CPU | `ipgen` 生成（见 §3） | RVV 除法定向 + ISS 对拍 | R3S1 p38 §2.2.3（矢量整型单元含 VDIVU） |

### 2.3 SoC 侧参考平台（SoC-side）

| ID | 名称 | 协议/接口 | 交付范围 | 生成方式 | 验证方式 | 手册出处 |
|---|---|---|---|---|---|---|
| IP-18 | AXI2AHB 桥 | 基址 0x1000_0000，大小 0x1000_0000；AXI→AHB | SoC-side | 行为模型 | AXI VIP ↔ AHB VIP 事务对拍 | 集 p25 表 3.1（p25 / printed 19） |
| IP-19 | AHB2APB / APB 桥 | AHB 0x1000_0000–0x1EFF_FFFF 译码到 APB 从空间（PS1–PS7） | SoC-side | 行为模型 | APB VIP + 地址译码断言 | 集 p25 表 3.1 |
| IP-20 | UART | 0x1001_5000（PS1）；异步串行 | SoC-side | 行为模型（格式按本地协议笔记，） | TX/RX 回环 + 打印通道 | 集 p25 表 3.1 |
| IP-21 | GPIO | 0x1001_9000（PS5） | SoC-side | 行为模型 | 读写定向 | 集 p25 表 3.1 |
| IP-22 | TIMER 与 STIME | 0x1001_1000（PS2）、0x1001_8000（PS7） | SoC-side | 行为模型 | 定时中断定向；与 CLINT 计时器区分 | 集 p25 表 3.1；CPU 侧计时器见 R3S1 p113 §10.1（p113 / printed 86） |
| IP-23 | SoC PMU / CLKGEN 控制寄存器 | 0x1001_6000（PS3）、0x1001_7000（PS6） | SoC-side | 行为模型 | 寄存器读写定向；与 IP-07 内核 PMU 区分 | 集 p25 表 3.1 |
| IP-24 | MEM_CTRL | AHB 0x1F00_0000–0x1F01_FFFF | SoC-side | 行为模型 | 访存定向 + 错误响应 | 集 p25 表 3.1 |
| IP-25 | SRAM / ERR_RAM | 0x0000_0000–0x01FF_FFFF（`axi_slave128`）、0x0200_0000–0x0FFF_FFFF（`ERR_RAM`） | SoC-side | 行为模型 + SRAM 宏（清单见 `sram_list`） | 后门 `$readmemh` 装载 + 访问延迟参数检查 | 集 p25 表 3.1；端口/行为见 p16–p19 §2.6（p17 表 2.1、p19 表 2.2） |
| IP-26 | IOPMP | AXI 事务级过滤；可挂主设备侧或目标侧（目标侧需 Master ID）；DCP 口本身无保护 | SoC-side | **as-built**（RTL 5 文件 + 单元 TB 已入 main；SoC 顶层未例化） | 越权访问返回错误 + Zone 隔离用例 | R3S1 p105–p107 §9.3.1（p105 / printed 78、p107 / printed 80） |

### 2.4 out-of-scope

| ID | 名称 | 协议/接口 | 交付范围 | 生成方式 | 验证方式 | 手册出处 |
|---|---|---|---|---|---|---|
| IP-27 | RV64D 双精度浮点通路 | IEEE-754 双精度 | out-of-scope | 不实现 | 不适用；ISA 合规测试显式排除 | `scope.md` §3；R3S1 p29 §1.2.2（只列半精度、单精度，p29 / printed 2） |
| IP-28 | 厂商 ShareBus 描述机制 | R2S1 独有配置文件机制 | out-of-scope | 不实现 | 不适用 | 集 p22 §2.9（p22 / printed 16）；`scope.md` §3 |
| IP-29 | DDR 控制器、PCIe、以太网等 SoC IP | — | out-of-scope | 不实现 | 不适用 | 两手册目录无对应章节（集 p4–p6 目录、R3S1 章节地图） |

## 3. 需要 ipgen 生成的清单

只用 `ipgen` 生成**算术数据通路**：其 71 个 Pif 组件不含总线/协议/寄存器类组件，`pic_top`、CLINT、PLIC、`tdt_dmi_top`、各桥与外设因此**不能**由 ipgen 产出，必须手写或做行为模型。

| 对应 IP | ipgen 组件 | 参数（位宽） | 参数依据（手册节） |
|---|---|---|---|
| IP-14 标量浮点 | `Pif_fp_add`、`Pif_fp_add_dr`、`Pif_fp_mult`、`Pif_fp_mult_dr`、`Pif_fp_madd`、`Pif_fp_madd_dr`、`Pif_fp_div`、`Pif_fp_div_seq`、`Pif_fp_sqrt`、`Pif_piped_fp_sqrt_dr`、`Pif_fp_cmp`、`Pif_fp_fp2fp`、`Pif_fp_fxp2fp`、`Pif_fp_fp2fxp` | FP16：`SIG_WIDTH=10`、`EXP_WIDTH=5`；FP32：`23/8`；`USE_DENORMALS` 与舍入模式按 RISC-V F/Zfh 语义 | R3S1 p38 §2.2.3（FALU 负责加减、比较、转换；FMAU 负责乘与融合乘加；FDSU 负责除与开方，p38 / printed 11）；p29 §1.2.2（半精度、单精度）；p32 表 1.2（Zfh 1.0、Zfa，p32 / printed 5） |
| IP-15 矢量浮点 | `Pif_vect_fp_add`、`Pif_vect_fp_mult`、`Pif_vect_fp_madd` | 每通道 FP16 `10/5`、BF16 `8/8`、FP32 `23/8`；并行通道数 = VLEN/SEW（VLEN=128） | R3S1 p29 §1.2.3（VLEN 128、FP16/BF16/FP32，p29 / printed 2）；p32 表 1.2（bfloat16 v1.0.0-rc1）；p38 §2.2.3（VFALU/VFMAU） |
| IP-16 整型除法器 | `Pif_div_seq`（时序，匹配 3–20 周期可变延迟）、`Pif_div`（组合，供面积对比） | `A_WIDTH=B_WIDTH=64`，有符号与无符号各一实例（`TC_MODE`） | R3S1 p38 §2.2.3（基 16 SRT，周期随操作数变化）；p45 表 3.2（DIV/DIVU 3–20 周期，p45 / printed 18） |
| IP-17 矢量整型除法 | `Pif_div`（每 lane 实例化） | `A_WIDTH=B_WIDTH=SEW`（8/16/32/64） | R3S1 p38 §2.2.3（矢量整型单元含 VDIVU） |

不做的部分（明确边界）：`Pif_tanh`/`sigmoid`/`exp2`/`ln`/`fp_exp`/`fp_ln` 等超越函数核在 OpenPif 指令集里无对应指令（R3S1 第三、八章无此类指令），不实例化；`Pif_pipe_mgr` 只在需要统一流水控制的场景复用。

## 4. UNKNOWN 与手册内部矛盾

| ID | 问题 | 证据 | 处置 |
|---|---|---|---|
| U-01 | CLINT/PLIC 窗口尺寸与「低 27 位映射」矛盾：CLINT 写「占据 64KB」但寄存器偏移已到 0x400f_ffc；PLIC 写「占据 64MB」而同段又写「低 27 位地址映射」 | R3S1 p113 §10.1.1（p113 / printed 86）、p120 §10.2.4（p120 / printed 93）；集 p44 表 4.7 要求 `pad_cpu_apb_base[26:0]` 为零（p44 / printed 38） | 按寄存器**偏移**建模；APB 窗口按 2^27=128MB 分配；64KB/64MB 的措辞记为手册错误，需在 `assumptions.md` 立 A-NN |
| U-02 | LLP 读 outstanding：用户手册 7/核（四核 28），集成手册 8/核（四核 32） | R3S1 p141 §11.3.1（p141 / printed 114）、p142 表 11.14；集 p65 §6.4.1（p65 / printed 59）、p66 表 6.7 | 基线取 R3S1 的 7/核（`A-16` 规则：冲突处以用户手册为准），参数化保留 |
| U-03 | AXI2AHB、AHB2APB 桥只有名字与地址范围，无协议版本、位宽、突发能力 | 集 p25 表 3.1（p25 / printed 19） | 仿真模型按 AXI4 / AHB-Lite / APB4 通用规则实现；细节 UNKNOWN |
| U-04 | UART/GPIO/TIMER/STIME/SoC PMU/CLKGEN/MEM_CTRL 只有基地址，无寄存器定义 | 集 p25 表 3.1 | 行为模型只提供最小可观测寄存器集合；寄存器语义 UNKNOWN |
| U-05 | IOPMP 只有布点描述，无寄存器规格、无规范版本引用 | R3S1 p105–p107 §9.3.1（p105 / printed 78） | **已实现**：寄存器/规则按 RTL 反推口径（`iopmp.md`），RTL+TB 已入 main；SoC 例化为 planned |
| U-06 | `tdt_dmi_top` 的 SYSAPB 地址宽度二选一（`[11:0]` 或 `[17:0]`） | 集 p73 表 8.4（p73 / printed 67） | 按配置参数化；具体宽度 UNKNOWN |
| U-07 | `pic_top` 中断源数量为 64–1024、step 32，而 PLIC 逻辑最多 1023 源 | R3S1 p31 表 1.1（p31 / printed 4）、p119 §10.2（p119 / printed 92） | 取 ≤1023 且 32 对齐；OpenPif 的实际配置值待配置冻结时确定 |
| U-08 | DCP 地址宽度：集成手册表 4.6 只给 40 bit，用户手册给 40/48 可配 | 集 p41 表 4.6（p41 / printed 35）、R3S1 p139 §11.2.6（p139 / printed 112） | 随 PA40/PA48 参数化，默认 40 |

## 5. 浮点单元的第三方 IP 来源（D-17，2026-11-12）

浮点数据通路**不自研**，按使用 DesignWare / IPgen 组件：

| 组件 | 用途 | 位置 / 备注 |
|---|---|---|
| `DW_fp_addsub` / `DW_fp_mult` / `DW_fp_mac` | 加/减、乘、乘加 | 站点侧 DesignWare 安装的 `dw/dw02/lib/dw02/`（Synopsys fc_Y-2026.03-SP2，.pvl 受保护，.mr 映射规则） |
| `DW_fp_div_seq` / `DW_fp_sqrt` | 迭代除法/开方 | 同上；位宽参数 `sig_width`/`exp_width` 区分 half(10/5) 与 single(23/8) |
| `DW_fp_cmp` / `DW_fp_i2flt` / `DW_fp_flt2i` | 比较、整↔浮转换 | 同上 |
| `Pif_div` 等 | IPgen 侧除法/算术组件 | 站点侧 DesignWare IPgen 安装目录下的 `dw_iip_DWC_fc_1.80a`（备选路径） |

约束：
- 仓内只保留 wrapper（流水控制、fflags、装箱）；不手写 FP 算术本体。
- 本地 verilator 仿真用**行为级 blackbox**（端口一致）；正式 VCS/DC 在 <EDA_NODE> 加载 .pvl 库（需 license）。
- 若某组件不支持半精度（Zfh），在 wrapper 里用 single 实例 + 装箱/拆箱实现，并在 MAS 记录。

**参数能力（VERIFIED 2026-11-12，读 `dw/doc/datasheets/*.pdf`）**

| 组件 | `sig_width` | `exp_width` | 半精度可用性 |
|---|---|---|---|
| `DW_fp_addsub` / `DW_fp_mult` / `DW_fp_div` / `DW_fp_sqrt` / `DW_fp_mac` / `DW_fp_cmp` | 2–253 bit | 3–31 bit | **支持**：half = sig 10 / exp 5；single = 23 / 8 |

**本地仿真限制与对策**

- `.pvl` 为受保护 Verilog，**verilator 无法编译**；凡例化 `DW_FP_*` 的 TB 只能在 <EDA_NODE> 的 VCS 上跑。
- 因此 M1/M2 的本地回归需要一个 `rtl/common/openpif_fpu_dw_stub.sv`：与 DW 宏端口一致的 blackbox + 简化行为（加法/乘法按 IEEE-754 单精度近似，除法/开方可返回 `UNKNOWN` 标志），仅用于让非 FP 用例能 elaborate。
- FP 功能正确性判据一律以 <EDA_NODE> VCS + `.pvl` 真实宏为准；ISS（Go 软浮点）作为独立 oracle 与 RTL 对拍。
