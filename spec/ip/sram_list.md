---
title: OpenPif（原 OPENPIF）SRAM 清单
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, sram, memory, cache, ecc, workplan-1.1]
related_docs:
  - scope.md
  - ../design/assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）SRAM 清单

> 本件是 workplan 1.1（「整理所需要的 SRAM 列表，逐个生成 SRAM 功能模型并验证」）的规格输入：
> 逐条列出 OpenPif 实现所需的存储阵列、组织方式、校验与复位需求，并给出建模/验证计划。
> 清单、`RAMID` 映射、UNKNOWN 与建模计划必须逐行互相引用（一个 `SRAM-NN` 同时出现在三处），
> 因此按 doc-format-guard §6.1 的替代方案处理：合并为 3 个内容章节，不拆子目录。

## 快速导航

| 我需要... | 章节 |
|---|---|
| 知道 SRAM 宏的端口、时序、位写使能、时钟与 DFT 约束 | §1.1 |
| 查 W0 采用的配置取值 | §1.2 |
| 查某个阵列的深度×位宽、端口、校验方式、出处页码 | §2.1 |
| 核对容量与 set/way/宏深度的推导是否自洽 | §2.2 |
| 查某个校验错误对应哪个 RAM（`RAMID`）、怎么注入 | §3.1 |
| 知道哪些阵列用行为模型、自检什么、哪些要真宏 | §3.2–§3.5 |
| 知道 RTL/TB/Sharebus 侧怎么接 | §3.6 |
| 查手册没写、需要假设的地方 | §3.7 |

**取证与页码约定**

- 用户手册 = R3S1（442 页）：`R3S1 §x.y · PDF pNN / printed PP`。printed = PDF − 27。
- 集成手册 = R2S1（82 页，R3S1 无公开件，见 A-16）：`IM-R2S1 §x.y · PDF pNN / printed PP`。printed = PDF − 6。
- 标注 **（推导）** 的数值由手册给出的结构参数算术得出，算式写在同行；**UNKNOWN** 项集中列在 §3.7，不在表内臆造数值。
- 手册未覆盖的取舍记入 `spec/design/assumptions.md`（本文件需要新增 A-19/A-20，见 §3.7 末尾）。

## 1. 宏接口契约与配置基线

### 1.1 宏接口契约

以下契约取证自 R2S1 集成手册（R3S1 集成手册无公开件，A-16）。

| 项 | 内容 | 出处 |
|---|---|---|
| 宏类型 | 全部存储阵列是**单口同步 SRAM（spsram）**，文件名形如 `ct_*_spsram_AAAxBBB`，A=深度、B=位宽 | IM-R2S1 §2.6.1 · PDF p16 / printed 10 |
| 端口 | `A`（地址）、`D`（写数据）、`WEN*`（低有效位写使能）、`CEN*`（低有效片选）、`CLK`、`Q`（读数据）；**无复位端** | IM-R2S1 §2.6.3 表 2.1 · PDF p17 / printed 11 |
| 位写使能 | 要求支持位写使能（per-bit，`WEN*` 与数据位一一对应）；`_nobw` 后缀的宏为无位写使能 | IM-R2S1 §2.6.2 · PDF p16 / printed 10；表 2.2 命名后缀 · PDF p19 / printed 13 |
| 读时序 | 上升沿采样读请求，**下一周期**数据出现在 `Q`（1 cycle latency） | IM-R2S1 §2.6.4 图 2.8 · PDF p18 / printed 12 |
| 例外时序 | 部分宏要求**新读请求到来前 `Q` 保持不变** | IM-R2S1 §2.6.4 表 2.2（BHT、IBP_PRO、BTB、ICACHE）· PDF p19 / printed 13 |
| 拼接 | 工艺库无所需规格时用更小规格拼接（示例 2×1024×32 → 2048×32） | IM-R2S1 §2.6.5 · PDF p19–p20 / printed 13–14 |
| 时钟 | RAM 时钟来自 `gated_clk_cell`（正沿 ICG）；L2 RAM 在 latency ≥ 2 时用**2 分频时钟** | IM-R2S1 §2.7 · PDF p21 / printed 15；§5.4.2 · PDF p47 / printed 41；R3S1 §7.4.4 · PDF p94 / printed 67 |
| 替换验证 | 替换后用 Smart 平台 `mem_icg_test` 自检，再以 LEC + SoC 级验证确认 | IM-R2S1 §2.8 · PDF p22 / printed 16 |
| 逻辑↔物理映射 | Sharebus 五组：`ifu`、`lsu`、`mmu`、`l2data`、`l2tag`；`*.csv` 给出 physical memory ↔ logical memory 映射与例化路径 | IM-R2S1 §2.9 · PDF p22 / printed 16 |
| 宏自定义配置 | `pad_core[x]_mem_cfg_in[12:0]`（核内 memory wrapper）、`pad_cpu_mem_cfg_in[12:0]`（Cache SRAM wrapper），每 bit 含义由替换者自定义 | IM-R2S1 §4.12 表 4.13 · PDF p49 / printed 43 |
| DFT | RTL **不含 MBIST 逻辑**，由 SoC 用 EDA 工具插入；`pad_yy_dft_ram_hold` 在 shift 时拉低 RAM 片选，`pad_yy_dft_mcp_hold` 在 capture 时关掉 multicycle RAM（L2 RAM）分频时钟 | IM-R2S1 第十章 · PDF p78 / printed 72；§4.10 表 4.11 · PDF p46–p48 / printed 40–42 |
| 低功耗 | 单核/Cluster 可下电；`pad_cpu_l2cache_init_disable` 支持「cluster 掉电但 L2 RAM 不掉电」场景 | R3S1 §14.1 · PDF p153 / printed 126；IM-R2S1 §4.3 · PDF p37 / printed 31 |

**建模约束（推导）**：既然 sram 端口表只有 `A/D/WEN*/CEN*/CLK/Q`，所有阵列的「复位值」只能由架构清空路径获得（硬件 invalidate、`MCOR.BHT_INV`/`BTB_INV`），行为模型**不得**给 SRAM 加复位；未初始化读返回 X（与门级一致）。

### 1.2 配置矩阵

下表列出可配置项与 OPENPIF W0 的取值选择；W0 取值是可收敛的建模基线，不改变手册的可配置性。

| 参数 | 可选值 | OPENPIF W0 取值 | 出处 |
|---|---|---|---|
| L1 ICache / DCache 容量 | 32K / 64K | 32K | R3S1 表 1.1 · PDF p30 / printed 3 |
| L1 校验 | 无 / 有（I: Parity，D: ECC） | 有 | 同上；§7.7 · PDF p98 / printed 71 |
| L2 容量 | 256K / 512K / 1M / 2M / 4M / 8M | 256K | R3S1 表 1.1 · PDF p30 / printed 3 |
| L2 ECC | 无 / 有 | 有 | 同上 |
| L2 RAM setup / latency | TAG setup 0/1、TAG latency 1–5、DATA setup 0/1、DATA latency 1–8 | setup=0、latency=1（单周期） | R3S1 §7.4.4 表 7.2 · PDF p94 / printed 67 |
| BTB 表项 | 1024 / 2048 | 1024 | R3S1 表 1.1 · PDF p30 / printed 3 |
| 核心数 | 1 / 2 / 3 / 4 | 1（W0 单核起步） | R3S1 表 1.1 · PDF p30 / printed 3 |
| 写掩码 | 位写使能（per-bit） | 开（`_nobw` 宏除外） | IM-R2S1 §2.6.2 · PDF p16 / printed 10 |

## 2. SRAM 清单

### 2.1 清单表

端口一律为单口 1RW（spsram）；「多访问/周期」由**分 bank**（多片）实现，不是多端口宏。

| ID | 名称 | 所属 block | 深度×位宽 | 端口 | ECC / Parity | 复位需求 | 出处 |
|---|---|---|---|---|---|---|---|
| SRAM-01 | L1 I-Cache TAG RAM | IFU / L1 I-Cache | 256×59（32K 无校验）、256×61（32K Parity）、512×59（64K 无校验）、512×61（64K Parity） | 单口，**需 Q 保持** | Parity，tag 粒度 28 bit（每路 1 bit；59→61 即 2 路各 +1，推导） | 无复位端；复位后硬件 invalidate | IM-R2S1 §2.6.4 表 2.2 · PDF p19 / printed 13；R3S1 §7.2.1 · PDF p88 / printed 61；§7.7.1 · PDF p98 / printed 71；§7.6 · PDF p96 / printed 69 |
| SRAM-02 | L1 I-Cache DATA RAM | IFU / L1 I-Cache | 1024×32`_nobw`、1024×33`_nobw`（32K）、2048×32`_split_nobw`、2048×33`_nobw`（64K）；片数 8（推导：32K÷4K=8，64K÷8K=8） | 单口，**需 Q 保持**，无位写使能（`_nobw`） | Parity，data 粒度 32 bit（32→33） | 同上 | IM-R2S1 表 2.2 · PDF p19 / printed 13；R3S1 §7.2.1 · PDF p88 / printed 61；§7.7.1 · PDF p98 / printed 71 |
| SRAM-03 | L1 D-Cache TAG RAM | LSU / L1 D-Cache | 每组 256（32K）/512（64K）set × 2 way（推导：2 路 × 64B 行）；**宏深度/位宽 UNKNOWN**；位宽下界 36（29+7，推导） | 单口（表 2.2 未列，即无 Q 保持要求） | ECC，粒度 29 bit + 7 bit 校验 | 无复位端；复位后硬件 invalidate | R3S1 §7.3.1 · PDF p91 / printed 64；§7.7.2 表 7.7 · PDF p99 / printed 72；§3.2.4 cache 指令（32K→`rs1[13:6]`，64K→`rs1[14:6]`）· PDF p319 / printed 292 |
| SRAM-04 | L1 D-Cache DATA RAM | LSU / L1 D-Cache | 行 64B；**W0 实现 waySplit=8**：每 way 1 片 **512 项 × 128 bit 数据 + 28 bit ECC**（项址 `{set[6:0], word[1:0]}`，合计 8×512×156 = 638,976 bit，与旧几何 4096×156 **等位**）；**读口去 way**（一次读出整组 8 way，way mux 在 `openpif_l1d`），写口 16 B + way 译码只写 1 片。厂商：宏深度/位宽 UNKNOWN，每条目每 32 bit 数据配 7 bit ECC | 读 2 + 写 1（模型口径：每口读出 8 way = 1024 bit 数据 + 224 bit 校验；**宏口径**：8 片单口 1RW 宏 + 读口复制/外围 mux，待宏替换/PD 阶段落实，见 §3.3） | ECC，粒度 32 bit + 7 bit 校验 | 同上 | R3S1 §7.3.1 · PDF p91 / printed 64；§7.7.2 表 7.7 · PDF p99 / printed 72；实现见 `rtl/mem/tmpl/wrap_l1d_data.sv.tpl` + `rtl/mem/sram_inventory.json`（L1D_DATA 行） |
| SRAM-05 | L2 TAG RAM ×2（Tag bank0/bank1，按 `PA[6]` 分块） | L2 Cache（cluster 级，4 核共享） | 深度 UNKNOWN；位宽 = 校验粒度 23/24/25/26/27 + 7（推导 30–34） | 单口 ×2 bank（并行处理 2 个访问） | ECC，7 bit | 无复位端；复位后自动 invalidate（可由 `pad_cpu_l2cache_init_disable` 禁止） | R3S1 §7.4.1 · PDF p91 / printed 64；§7.4.3 · PDF p93 / printed 66；§7.7.3 表 7.8 · PDF p99 / printed 72；IM-R2S1 §4.3 · PDF p37 / printed 31 |
| SRAM-06 | L2 DATA RAM（Data bank0/bank1 × 4 micro-block，每 micro-block 128 bit） | L2 Cache | 深度 UNKNOWN；位宽 128（+16 ECC，按 64 bit 粒度 ×8 推导） | 单口 ×2 bank，每 bank 4 micro-block 并行 | ECC，粒度 64 bit + 8 bit 校验 | 同上 | R3S1 §7.4.3 · PDF p93 / printed 66；§7.7.3 表 7.8 · PDF p99 / printed 72 |
| SRAM-07 | L2 DIRTY RAM | L2 Cache | 深度 UNKNOWN；校验粒度 8 bit（fifo 除外）+ 5 bit ECC | 单口 | ECC，5 bit | 同上 | R3S1 §7.7.3 表 7.8 · PDF p99 / printed 72 |
| SRAM-08 | L2 SNOOP FILTER RAM（core0） | L2 Cache / 一致性 | UNKNOWN | 单口 | ECC（`MCER2.RAMID=3`） | 同上 | R3S1 §19.4.1.5 · PDF p400 / printed 373 |
| SRAM-09 | L2 SNOOP FILTER RAM（core1） | 同上 | UNKNOWN | 单口 | ECC（`RAMID=4`） | 同上 | 同上 |
| SRAM-10 | L2 SNOOP FILTER RAM（core2） | 同上 | UNKNOWN | 单口 | ECC（`RAMID=5`） | 同上 | 同上 |
| SRAM-11 | L2 SNOOP FILTER RAM（core3） | 同上 | UNKNOWN | 单口 | ECC（`RAMID=6`） | 同上 | 同上 |
| SRAM-12 | I-uTLB | MMU | 16 表项，全相联，混合 4K/2M/1G 页；位宽 UNKNOWN（CAM 比较，是否 SRAM 见 §3.7 U-05） | 命中当拍返回 | Parity，1 bit | 复位后硬件无效化（无需软件初始化） | R3S1 §6.2.2 · PDF p79 / printed 52；§6.3 · PDF p83 / printed 56 |
| SRAM-13 | D-uTLB | MMU | 16 表项，全相联，混合 4K/2M/1G 页；位宽 UNKNOWN | 命中当拍返回 | Parity，1 bit | 同上 | R3S1 §6.2.2 · PDF p79 / printed 52；§6.3 · PDF p83 / printed 56 |
| SRAM-14 | jTLB TAG RAM | MMU | 4 路组相联；表项数 UNKNOWN；位宽 UNKNOWN | 单口 | Parity，1 bit | 复位后硬件无效化 | R3S1 §6.2.2 · PDF p79 / printed 52；§6.3 · PDF p83 / printed 56；§19.4.1.9 · PDF p405 / printed 378 |
| SRAM-15 | jTLB DATA RAM | MMU | 同 SRAM-14（物理地址 + 权限属性） | 单口 | Parity，1 bit | 同上 | 同上 |
| SRAM-16 | BHT（分支历史表） | BPU / IFU | 1024×64 与 128×16 两片；合计 64Kb，BI-MODE（预测器 + 选择器） | 单口 ×2，**需 Q 保持** | 无 | 无复位端；`MCOR.BHT_INV` 清空 | R3S1 §7.2.4 · PDF p89 / printed 62；IM-R2S1 表 2.2 · PDF p19 / printed 13；`MCOR` · PDF p397 / printed 370 |
| SRAM-17 | BTB（分支跳转目标预测器） | BPU / IFU | 1024 表项：512×44 + 512×22；2048 表项：1024×44 + 1024×22（2 路组相联，推导：1024/2=512 set） | 单口 ×2，**需 Q 保持** | 无 | 无复位端；`MCOR.BTB_INV` 清空 | R3S1 §7.2.5 · PDF p89 / printed 62；表 1.1（1024/2048 可配）· PDF p30 / printed 3；IM-R2S1 表 2.2 · PDF p19 / printed 13；`MCOR` · PDF p397 / printed 370 |
| SRAM-18 | IBP_PRO（间接分支预测器） | BPU / IFU | 256×23`_nobw` | 单口，**需 Q 保持**，无位写使能 | 无 | 无复位端（UM 未给清空手段，见 §3.7 U-13） | R3S1 §7.2.6 · PDF p89–p90 / printed 62–63；IM-R2S1 表 2.2 · PDF p19 / printed 13 |
| SRAM-19 | RAS（返回地址预测器） | IFU | 12 层嵌套；存储介质 UNKNOWN（推断 flop，未出现在表 2.2） | — | 无 | `MHCR.RS` 使能 | R3S1 §7.2.7 · PDF p90 / printed 63；`MHCR.RS` · PDF p395 / printed 368 |
| SRAM-20 | 循环加速缓存器（Loop buffer） | IFU | 32B；介质 UNKNOWN（推断 flop/寄存器堆） | — | 无 | `MHINT.LPE` 使能 | R3S1 §7.2.3 · PDF p89 / printed 62；`MHINT.LPE` · PDF p402 / printed 375 |

### 2.2 容量推导核对

下表用 §2.1 的结构参数反算宏深度与容量，用于校验抄录的页码与数值是否自洽；算式均标「推导」。

| 阵列 | 配置 | 结构推导 | 与手册数值对照 |
|---|---|---|---|
| L1 I-Cache | 32K / 64K | 2 way × 64B 行 → 256 / 512 set；tag 宏深度 = set 数 | tag 256/512、data 1024/2048 与 IM 表 2.2 一致 |
| L1 I-Cache data | 32K / 64K | 1024×32 = 4KB，×8 片 = 32KB；2048×33 = 8KB，×8 片 ≈ 64KB | 与 IM 表 2.2 宏规格一致 |
| L1 D-Cache | 32K / 64K | set 数 256 / 512（由 cache 指令 `rs1[w:6]` 的 w=13/14 反推） | R3S1 PDF p319 / printed 292 |
| L1 D-Cache data（W0，waySplit=8） | 64K | 128 set × 8 way × 4 个 16 B word = 4096 个 16 B 字；按 way 切片后 = 每 way 512 项 × 128 bit，聚合 8×512×156 bit = 638,976 bit（含 ECC），与"4096 项 × 156 bit"**等位** | 宏深度/位宽手册未给（UNKNOWN）；本实现取 waySplit=8，理由是让数据读与 tag 读**同拍**发出（见 `memory.md` §5.3） |
| L2 | 256K…8M | 16 way × 64B 行 → set 数 = 容量/1KB = 256…8192 | 容量范围见 R3S1 表 1.1 · PDF p30 / printed 3 |

**SRAM-04 waySplit=8 的代价口径（2026-11 实测）**：整组 8 way 并行读 + `openpif_l1d` 侧 8:1 way mux，
`lsu:openpif_l1d` block 综合（`DC_BACKEND=stock BLK_MODE=compile`，PERIOD=0.667 ns，N6）面积
**2325.45 → 2570.66 µm²（+245.2 µm² = +10.5%）**、cell 23,359 → 27,095；2 拍档（`L1D_FASTHIT=1`）
再回到 2566.85 µm² / 26,454 cell（−3.8 µm²，即快口本身几乎不额外占面积）。
**该视图的局限**：SRAM 阵列在此 block 流程里按 `sram view: flop` 展开，**不是带时序的宏**，
所以"每读口 1024 bit 数据 + 224 bit 校验"带来的 sense-amp / 读总线 / 能耗代价**不在上述数字里**，
WNS 也不区分（各版本的最差路径都是 dirty 扫描 / victim 指针，slack 全 MET 0.00）。真实读口 ×8
代价必须用带宏的 PD 口径（`sram view` 的宏变体或 Innovus/TSMC 宏时序）复核 —— 这是 SRAM-04
落到 spsram 单口宏时必须先做的一步（8 片宏 + 读口复制）。

## 3. 校验、生成与验证

### 3.1 校验与 `RAMID` 映射

| 校验单元 | 错误上报 `RAMID` | 注入 `RAMID`（MEICR/MEICR2） | 纠错能力 | 出处 |
|---|---|---|---|---|
| L1 ICACHE TAG RAM | 0 | 0 | 1 bit 可检测、不可纠正；不报中断 | R3S1 §19.4.1.9 · PDF p405 / printed 378；§19.4.3.4 · PDF p413 / printed 386；表 7.6 · PDF p98 / printed 71 |
| L1 ICACHE DATA RAM | 1 | 1 | 同上 | 同上 |
| L1 DCACHE TAG RAM | 2 | 2 | 1 bit 可纠；2 bit 可检测 → 中断 16 | 同上；§7.7.2 · PDF p99 / printed 72 |
| L1 DCACHE DATA RAM | 3 | 3 | 同上 | 同上 |
| jTLB TAG RAM | 4 | 4 | 1 bit 可检测；出错行无效化并按 miss 处理（重填） | 同上；§6.3 · PDF p83 / printed 56 |
| jTLB DATA RAM | 5 | 5 | 同上 | 同上 |
| L2 TAG RAM | 0（`MCER2`） | 0（`MEICR2`） | 1 bit 可纠；2 bit 可检测 → PLIC 中断 ID 1 | R3S1 §19.4.1.5 · PDF p400 / printed 373；§19.4.3.5 · PDF p414 / printed 387；§7.7.3 · PDF p99–p100 / printed 72–73 |
| L2 DATA RAM | 1 | 1 | 同上 | 同上 |
| L2 DIRTY RAM | 2 | 2 | 同上 | 同上 |
| L2 SNOOP FILTER（core0–3） | 3 / 4 / 5 / 6 | **不可注入** | ECC（能力未在表格层面细分） | R3S1 §19.4.1.5 · PDF p400 / printed 373 |

使能与清除路径：`MHINT[19]` 使能 L1 校验（R3S1 §7.7.1 · PDF p98 / printed 71）；`MCCR2[1]` 使能 L2 ECC（§7.7.3 · PDF p99 / printed 72）；错误记录 `MCER/SCER`（L1、jTLB）、`MCER2/SCER2`（L2），含 `ERR_VLD`/`ECC_FATAL`/`FIX_CNT`/`RAMID`/`ERR_WAY`/`ERR_INDEX`，只能由机器模式写 0 清除。

### 3.2 行为级模型

W0 主线为 §2.1 的全部 20 项建立行为级模型。

| 模型 | 参数化 | 行为要求 | 覆盖对象 |
|---|---|---|---|
| `openpif_sram_beh` | `DEPTH`、`WIDTH`、`BIT_WEN`（0/1）、`Q_HOLD`（0/1）、`LATENCY`（1/2） | 单口 1RW；`CEN*` 低有效片选；`WEN*` 位写使能；1 cycle 读延迟；`Q_HOLD=1` 时新读请求前保持 `Q`；无复位；未初始化读返回 `X`；可选 `$readmemh` 预载 | SRAM-01～SRAM-18（宏级） |
| `openpif_sram_ecc` wrapper | `DATA_W`、`GRAIN`、`ECC_W`（SECDED） | 写：按粒度编码存校验位；读：1 bit 纠正并置 `fix_cnt`，2 bit 置 `fatal` 并输出原始数据；旁路模式（校验关闭）位宽不变 | SRAM-03～SRAM-11 |
| `openpif_sram_parity` wrapper | `GRAIN`、每路 1 bit | 写：奇偶编码；读：1 bit 检测 → 标记，数据按手册策略处理（I-cache 无效该行并重取；jTLB 判 miss 重填） | SRAM-01、SRAM-02、SRAM-12～SRAM-15 |
| `openpif_ram_cfg_in` | 13 bit 透传 | 按 IM-R2S1 §4.12 透传到 wrapper 端口，行为模型忽略其值 | 全部宏 |

**ECC 注入**：模型 wrapper 提供 `inj_en`、`inj_fatal`（1bit/2bit 选择）、`inj_ram_id` 三个端口，由 `MEICR`（RAMID 0–5）/`MEICR2`（RAMID 0–2）驱动，保证寄存器行为可被定向用例命中；`RAMID=3..6`（snoop filter）按 `MCER2` 记录路径直接置位模型内部错误标志（无注入寄存器，见 §3.1）。

**寄存器级阵列**：SRAM-19（RAS，12 层）、SRAM-20（32B loop buffer）用触发器阵列实现，不建 SRAM 模型；若后续 MAS 证明 uTLB 为寄存器堆（§3.7 U-05），SRAM-12/13 同样改为寄存器堆。

### 3.3 模型自检

每类宏一份独立 TB；用例设计参照集成手册 `mem_icg_test` 的替换自检思路（IM-R2S1 §2.8）。

1. 写后读、读后写、同地址读写冲突、`CEN*`=1 时 `Q` 不变。
2. 位写使能：任意 bit 掩码写，其余位不变；`_nobw` 宏整字写。
3. `Q_HOLD` 时序：连续读时 `Q` 在下一读请求被接受前保持不变（对照 IM 图 2.9）。
4. `LATENCY=2`（L2 大容量配置）下 2 分频时钟采样正确（对照 IM §5.4.2 的 `MEM0_CLK/MEM1_CLK` 生成时钟）。
5. 未初始化读返回 X；`$readmemh` 预载后可读。

### 3.4 ECC 与 Parity 专项验证

- 逐 RAMID 注入 1 bit（须纠正、`FIX_CNT` 递增、无中断）与 2 bit（须置 `ECC_FATAL`/`ERR_FATAL`、`ERR_WAY`/`ERR_INDEX` 正确、中断 16 或 PLIC ID 1 上报）。
- I-cache Parity 出错后的重取路径；jTLB Parity 出错后判 miss + 页表重填。
- 校验关闭（`MHINT[19]=0`、`MCCR2[1]=0`）时错误不报、数据直通。

### 3.5 需要真宏的阵列

以下阵列在 PD 阶段（<EDA_NODE> / N6）必须换成工艺库真宏。

| 阵列 | 理由 | 备注 |
|---|---|---|
| SRAM-01/02、SRAM-03/04 | L1 I/D tag/data 是面积与时序主项，决定 L1 访问周期 | 32K/64K 两套宏需各出一版 |
| SRAM-05/06/07 | L2 tag/data/dirty 容量大且需 multicycle，需 `set_multicycle_path` 约束与 2 分频时钟 | 按 set 数尺寸化；宏不够大时按 IM-R2S1 §2.6.5 拼接 |
| SRAM-08～11 | snoop filter 与 L2 同域、带 ECC | 深度待 §3.7 U-11 澄清 |
| SRAM-16/17/18 | BHT/BTB/IBP 位宽特殊（44/22/23/nobw），需 vendor 定制 | 需满足 Q 保持例外时序 |
| MBIST/DFT | RTL 不含 MBIST，需在宏替换后由 EDA 插入；`pad_yy_dft_ram_hold`、`pad_yy_dft_mcp_hold`、`pad_yy_mbist_*` 必须接通 | IM-R2S1 第十章 · PDF p78 / printed 72 |

### 3.6 RTL、TB 与 Sharebus 接口

- RTL：每个阵列一个 wrapper（`*_sram_wrap`），端口固定为 §1.1 的 6 个信号 + 可选 `mem_cfg_in[12:0]`；RTL 关键块标注 `@spec-ref: spec/ip/sram_list.md#SRAM-NN`。
- Sharebus：按 `ifu/lsu/mmu/l2data/l2tag` 五组组织 logical memory，为后续 MBIST/Sharebus 描述文件预留映射（IM-R2S1 §2.9）。
- TB：SRAM 模型与 wrapper 放 `verification/tb/models/`，ECC 编码器与模型分离，便于替换为门级宏后复用。

### 3.7 UNKNOWN 清单

| 编号 | 未覆盖项 | 现状证据 | W0 处理 |
|---|---|---|---|
| U-01 | L1 D-Cache tag/data 宏的深度×位宽与片数 | IM-R2S1 表 2.2 只列需 Q 保持的宏，D-Cache 不在列 | 按 set 数 × 2 way 建模，位宽取 29+7 / 32+7 |
| U-02 | L2 tag/data/dirty 宏的深度、bank 深度、与 set/way 的映射 | 手册只给 16 way、64B 行、按 `PA[6]` 分 2 bank、4×128 bit micro-block | 建模按结构推导；宏尺寸记 UNKNOWN |
| U-03 | L2 tag 校验粒度 23/24/25/26/27 与 6 种容量的对应 | 表 7.8 只给取值集合 | 建模用参数化 grain，测试矩阵覆盖 5 个取值 |
| U-04 | jTLB 表项数、tag/data 位宽 | 只给「4 路组相联」，MCINDEX 可索引 jTLB/iuTLB/duTLB | 表项数取参数，W0 建议 64 并在 MAS 记录 |
| U-05 | I-uTLB/D-uTLB（16 表项全相联）用 SRAM 还是寄存器堆/CAM | 文档只描述组织与命中时序 | 先用寄存器堆建模，PD 前复核 |
| U-06 | RAS（12 层）、循环加速器（32B）、指令暂存器、预取缓冲的介质与深度 | 文档只描述功能与层数/字节数 | 一律触发器阵列 |
| U-07 | 全芯片 SRAM 实例总数 | 宏由配置生成器按 `AAAxBBB` 命名产生，手册未给清单 | 以本表 20 项 + 推导片数为准，替换时按实际生成补齐 |
| U-08 | `mem_cfg_in[12:0]` 每个 bit 的定义 | 明确声明由替换者自定义 | 行为模型忽略 |
| U-09 | SRAM 是否需要低功耗/retention 引脚 | 端口表只含 6 个信号；但集成手册提到「L2 RAM 不掉电」场景 | 模型不加；PD 时与 vendor 宏一起决策 |
| U-10 | `_split` 后缀（`2048x32_split_nobw`）的确切含义 | 只出现在 64K I-Cache data 宏 | 建模按 2048×32 处理，替换时向 vendor 确认 |
| U-11 | snoop filter RAM 的深度/宽度 | 只出现在 `MCER2.RAMID` 列表 | 深度取参数，建模先用 64×… 占位并在 MAS 记录 |
| U-12 | 位写使能粒度：手册写「位写使能」，是否支持按字节掩码 | IM-R2S1 §2.6.2 与表 2.1 均为 per-bit 表述 | 模型支持 per-bit；若 vendor 只给 byte 掩码，需适配层 |
| U-13 | IBP_PRO 的清空手段（无对应 `*_INV` 位） | `MCOR` 只有 `BHT_INV`/`BTB_INV` | 建模为复位后 X，按 miss 处理 |

新增假设（待 `spec/design/assumptions.md` 续编）：**A-19** = SRAM 全部为无复位端单口宏、初始化靠硬件 invalidate（依据 IM-R2S1 表 2.1 + R3S1 §7.6）；**A-20** = 未覆盖的阵列尺寸按 §2.1 推导建模并在 MAS 记录（依据 U-01～U-13）。
