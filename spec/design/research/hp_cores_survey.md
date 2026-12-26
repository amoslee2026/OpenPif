---
title: "高性能 RISC-V 核定量调研：为 12 级 / ≥4 发射 / CoreMark/MHz ≥ 7.0 标定"
type: composite
purpose: spec
audience: both
direction: output
status: draft
version: "1.0.0"
created: "2026-11-18"
updated: "2026-11-18"
tags: [survey, microarchitecture, coremark, riscv]
related_docs:
  - ../architecture.md
  - ../../../plan/goal.md
section_meta: []
---

# 高性能 RISC-V 核定量调研

| 我需要… | 章节 |
|---|---|
| 一眼看完 15 行核的宽度/ROB/缓存/频率/CoreMark | §1 |
| 查厂商三款参考实现（910/920/930）的原始数字与手册锚点 | §2 |
| 查香山 Nanhu/KMH（开源可读 RTL）的对照值 | §3 |
| 查 SiFive / Ventana / Tenstorrent / SpacemiT / Andes / Rivos | §4.1–§4.6 |
| 搞清 CoreMark/MHz 的官方定义与 IPC 换算 | §5.1–§5.2 |
| 把 7.0 与 ARM/x86/Apple 的实测谱对齐 | §5.3 |
| 知道 7.0 隐含的 IPC、分支误预测率、L1 行为 | §5.4–§5.6 |
| 知道我们最小可行的宽度/ROB/BPU/缓存配置 | §6 |

## 0. 口径与标记

| 项 | 规则 |
|---|---|
| 证据等级 | `VERIFIED`：我直接读到原文/手册该数字；`INFERRED`：由已证事实推算，给出算式；`UNKNOWN`：公开资料未给出 |
| 源分级 | T1 = 原厂手册/产品对比表 PDF；T2 = 原厂网页/新闻稿；T3 = 同行评审论文；T4 = 第三方测量/分析 |
| 频率 | 区分「工艺 + 目标频率（厂商宣称）」与「硅上实测频率」，两者不混用 |
| CoreMark/MHz | 原厂表格/产品页写明的直接引用；第三方实测按 `score / clock` 换算并标 `INFERRED` + 给出分母；同类数字互相矛盾的写进各节「矛盾」段 |
| 术语 | 保留英文：rename / dispatch / issue / ROB / IQ / PRF / BPU / TAGE / ITTAGE / uBTB / SC / RAS |

本文件所有手册引用均指本仓库 `inputs_docs/`：`R3S1` = 《厂商 OpenPifR3S1 用户手册》（转写 Markdown，页锚 `printed P` 为手册印刷页）。

## 1. 头条表

口径说明：`width` 四段依次为 decode / rename / dispatch(到 IQ) / issue(每周期最多次发射)。厂商未公布者写 `—`。`freq` 为厂商宣称目标频率或已交付芯片实测频率，括注来源类型。

| core | width (dec/ren/disp/issue) | ROB | L1I / L1D / L2 | freq | CoreMark/MHz |
|---|---|---|---|---|---|
| **厂商 A 参考实现** | 3 / 4 / — / 8 | 192 | 32–64KB (assoc —) / 32–64KB / 256KB–8MB, 8-16 way | 2.0–2.5GHz, TSMC 12nm | **6.96**（2025 原厂表）/ 5.1（2019 硅上） |
| **厂商 A OpenPif** (R3S1) | 4 / — / — / 10 execution units | — | 32–64KB 2-way VIPT / 32–64KB 2-way PIPT / 256KB–8MB 16-way PIPT | 2.0GHz（SG2042 硅上）；工艺 UNKNOWN（同族 参考实现 = 12nm，INFERRED） | **7.2**（原厂表） |
| 厂商 A 参考实现 | 6 / — / — / 11-wide issue | —（可压缩） | 64KB 4-way ECC / 64KB / ≤1MB private, DRRIP | 3.4GHz（宣称） | —（SPECint2006 15.2/GHz） |
| XiangShan Nanhu | 6 / 6 / 6 / — | 256 | 64KB 4-way VIPT / 64KB / 1MB non-incl. + 6MB L3 | 2GHz（仿真口径） | — |
| XiangShan KMH | 6 / 6 / 6 / — | 160（可压缩 ≤6 uop/entry）+ 256-entry RAB | 64KB 4-way / 64KB 8-way VIPT / 1MB 8-way + 16MB L3 | 3GHz（仿真口径） | — |
| SiFive P670 | 4 / — / — / 4 | — | 32KB 4-way / 32–64KB 4-way / 64–512KB 4-8 way + L3 256KB–4MB | 5nm, >3.4GHz | —（SPECint2006 >12…13/GHz） |
| SiFive P870 | 6 / 6 / 6 / 13 | **1120** | 64KB / 64KB（4-cycle load-use）/ ≤4MB per 4-core, 16-cycle + 16MB L3 | ~3GHz 以上 | —（SPECint2006 >18/GHz） |
| SiFive X280 | 2（in-order）/ — / — / 2 | N/A | Gen1 32KB 4-way / 32KB 4-way / 私有 256KB + L3 1–4MB | 2.3GHz | — |
| Ventana Veyron V1 | 8 / 8 / 8 / 4 int pipe（+1 mul/div、1 FP） | —（调度窗口 128 entry） | **无 L1I**：512KB IL2 / 64KB VIVT 4-cycle / 512KB DL2 + 48MB L3 | TSMC 5nm, 3.6GHz（目标） | —（SPECint2017 5–6 @3.6GHz） |
| Ventana Veyron V2 | 15 / — / 15 / — | — | 512KB / 128KB / 1MB + 4MB/core L3 | N4 3.2GHz / N3 3.85GHz | —（SPECint2017 7–8.4） |
| Tenstorrent Ascalon | 8 / — / — / 6 ALU + 2 BR + 3 LD/ST | —（D4 配置 160） | —（D4：32KB 8-way）/ —（D4：64KB 4-way）/ 簇内共享 ≤12MB | Samsung SF4X, >2.5GHz | —（SPECint2006 18–22/GHz） |
| SpacemiT X60 (K1) | 2（in-order 双发射）/ 2 / 2 / 2 | N/A | 32KB / 32KB / 512KB per cluster | 1.6GHz（K1 量产）/ 22nm | —（SPECint2006 4.50@1.6GHz） |
| **Andes AX65** | 4 / 4 / 4 / 8 pipe（4 INT + 2 FP + 2 LS） | **128** | 8–64KB 2/4-way / 8–64KB 2/4-way / 128KB–8MB 16-way | 12nm, >2.0GHz | **9.25**（原厂页） |
| Rivos "P1" | — | — | — | — | — |
| *本项目目标（OPENPIF）* | *≥4 / ≥4 / ≥4 / ≥6* | *≥128* | *32–64KB / 32KB / 256KB–1MB* | *12nm, 2.0–2.5GHz* | *≥7.0* |

说明：`—` = 厂商未公布（UNKNOWN），不是"没有"。`Rivos "P1"` 一行全空是因为**公开资料里不存在这个型号**（§4.6），不是漏查。`X280` 的 2-wide 是 in-order 双发射，与大核的"宽度"不是同一量纲，列在同一张表只用于定位档位。

行源（本表所有数字的出处，§ 为本文节号；URL 见各节）：
C910 / OpenPif / C930 → §2.1 / §2.2 / §2.3（含 C 系列对比表 `https://occ-oss-prod.oss-cn-hangzhou.aliyuncs.com/resource//1765437554723/XuanTie+C+Series+Processor+Comparison+Table-20251208.pdf` 与 R3S1 手册）；
Nanhu / KMH → §3（`https://tutorial.xiangshan.cc/hpca25/slides/20250302-HPCA25-2-Microarchitecture.pdf`、`https://docs.xiangshan.cc/projects/design/en/kunminghu-v3/backend/CtrlBlock/`）；
P670 / P870 / X280 → §4.1；V1 / V2 → §4.2；Ascalon → §4.3；X60 → §4.4；AX65 → §4.5；Rivos → §4.6；
"本项目目标"行 = 本文 §6.1 的推导结论（`INFERRED`），非外部数据。


## 2. 厂商 A 家族

### 2.1 参考实现（2019，16 核，12nm）

T3 主源：ISCA 2020 Industry Track 论文《厂商 A-910: A Commercial Multi-Core 12-Stage Pipeline Out-of-Order 64-bit High Performance RISC-V Processor with Vector Extension》，`https://ftp.libre-soc.org/466100a052.pdf`。

| 项 | 值 | 证据 |
|---|---|---|
| 流水线 | 12 级，frontend 7 级（IF…RF），backend ID/IR/IS/RF/EX1–EX4/WB | VERIFIED（论文 §III、Fig.4） |
| 取指 | L1 I$ 单周期最多取 128-bit 指令行（= 最多 8 条压缩指令） | VERIFIED（论文 §III.A） |
| decode / rename / issue | decode 3 条/cycle；rename 最多 4 条；乱序发射引擎每周期最多 issue 8 条 | VERIFIED（论文 §III 开头段） |
| 执行单元 | 2× 单周期 ALU、1× 单周期 BJU、1× 双发射乱序 LSU（load pipe + store pipe）、2× 标量 FPU、2× 向量单元；多周期 ALU 与 DIV 共享 pipe，整数乘法器与 2 个 ALU 共享 pipe | VERIFIED（论文 §III） |
| ROB | 192 条 | VERIFIED（论文 §IV："The ROB can hold up to 192 instructions"） |
| IQ / RS | 论文只描述"乱序发射队列 + 共享指令槽"，未给表项数 | UNKNOWN |
| MMU / 内存模型 | Sv39（39-bit VA）；16 region PMP；L2 MOSEI；16 核共享 L2、硬件维护多核一致性；CLINT/PLIC | VERIFIED（论文 §I、§VI） |
| BPU | 混合预测器（方向+地址+返回地址+间接跳转）+ L0 BTB（16 项，全相联）+ L1 BTB（>1K 项，组相联）+ 间接分支预测器 + 16 项 loop buffer | VERIFIED（论文 §III.B、§III.C） |
| L1I / L1D | 各 32/64KB | VERIFIED（论文 Table I） |
| L2 | 256KB–8MB，8/16-way，16 核共享，inclusive，MOSEI | VERIFIED（论文 Table I、§VI） |
| 数据预取 | 多模式多流预取，预取深度最大 32 cache line | VERIFIED（论文 §V） |
| 频率 | TSMC 12nm FinFET，0.8V 典型 2.0GHz 以上，1.0V boost 2.5GHz；7nm 试验 2.8GHz | VERIFIED（论文 §II 与 Table II） |
| CoreMark/MHz | 5.1（论文，2019/2020 口径）| VERIFIED（论文 Fig./正文 "capable of achieving up to 5.1 CoreMark/MHz"） |
| CoreMark/MHz（后期口径） | 6.96 | VERIFIED（原厂 C 系列对比表 2025-12-08，`https://occ-oss-prod.oss-cn-hangzhou.aliyuncs.com/resource//1765437554723/XuanTie+C+Series+Processor+Comparison+Table-20251208.pdf`） |

矛盾（须记录，不调和）：同一颗核的 CoreMark/MHz 在两个原厂口径下差 36%（5.1 → 6.96）。论文是 2019 年硅上结果、早期工具链；2025 对比表是当前 厂商 A GCC 下的归一化值。**结论：CoreMark/MHz 离开「工具链 + 编译选项 + 内存配置」不可比**，本项目自测必须固定工具链与 flags，并按 EEMBC 报告格式附上编译器版本（见 §5.1）。

### 2.2 OpenPif / OpenPifV3（R3S1 手册，4 核簇 + 共享 L2）

T1 主源：`inputs_docs/user_manual_r3s1/user_manual_r3s1.md`。

| 项 | 值 | 证据（手册锚点） |
|---|---|---|
| 流水线深度 | "9~12 级深流水架构" | VERIFIED，§1.2.2，printed p.2 |
| 流水线深度（原厂对比表） | 12（整数）| VERIFIED，C 系列对比表 |
| 前端 | IFU 一次最多提取 8 条指令并并行处理；含路预测、指令暂存器、loop buffer、直接/间接分支预测 | VERIFIED，§2.2.1，printed p.11 |
| decode | 4 译码，同时检测相关性 | VERIFIED，§1.2.2 / §2.2.2 |
| rename | 基于物理寄存器（PRF）重命名 | VERIFIED，§1.2.2 |
| 发射/执行 | "4 译码 10 执行"，乱序发射、乱序完成、按序退休；非阻塞发射 | VERIFIED，§1.2.2 |
| retire | 每周期并行退休 3 条 | VERIFIED，§2.2.5，printed p.12 |
| ROB | 手册只说"重排序缓冲器 + 物理寄存器堆"，未给表项数 | UNKNOWN |
| BPU | BHT：64Kb，BI-MODE（预测器 + 选择器），每周期预测 1 条条件分支；BTB：1024/2048 项可配，2-way；间接分支预测器：256 项，基于分支历史；RAS：12 层；另有"快速跳转目标预测器"（取指第一级发起跳转，省 ≥1 cycle） | VERIFIED，§1.2.2、§7.2.4–7.2.8，printed p.62–63 |
| L1I | 32/64KB，2-way，64B line，VIPT，128-bit 访问宽度，FIFO 替换，路预测，奇偶校验 | VERIFIED，§7.2.1，printed p.62 |
| L1D | 32/64KB，2-way，64B line，PIPT，读 128-bit/写 256-bit 每访问，写回写分配，FIFO，ECC/parity | VERIFIED，§7.3.1 |
| L2 | 256KB–8MB，16-way，64B line，PIPT，与 L1D 严格 inclusive、与 L1I 非严格 inclusive，64B/访问，FIFO，可编程 RAM 延时，分块流水（PA[6] 分 2 bank，每 bank 4 个 128-bit 微块） | VERIFIED，§7.4.1、§7.4.3，printed p.65–66 |
| L1 命中延时 | 手册未给周期数 | UNKNOWN |
| TLB | I-uTLB 32 项全相联；D-uTLB 17 项全相联；jTLB 4-way，1024/2048 项可配；uTLB 缺失/jTLB 命中最快 3 cycle | VERIFIED，§6.2.2 |
| 一致性 | L1/L2 均 MESI；shareable+cacheable 页硬件维护一致性 | VERIFIED，§7.3.2、§7.4.2 |
| 向量 | RVV，VLEN 128（可选）；4 核 2GHz 下 512 GOPS int8 / 256 GFLOPs FP16 | VERIFIED，§1.2.3 |
| 预取 | L1I 指令预取（硬件动态启动）；L1D 8 通道 stride 预取；L2 预取 | VERIFIED，§1.2.2、§7.5 |
| 频率 | SG2042（64×OpenPif，量产芯片）2.0GHz | VERIFIED（T3/T4），`https://arxiv.org/html/2309.00381v2`（"64-core processor running at 2GHz"） |
| 工艺 | 手册未写；同族 参考实现 为 TSMC 12nm → OpenPif 用 12nm 是 `INFERRED`，不是手册事实 | UNKNOWN / INFERRED |
| CoreMark/MHz | 7.2 | VERIFIED，C 系列对比表（2025-12-08） |
| DMIPS/MHz | 6.2 | VERIFIED，同上 |

**矛盾（重要，直接影响我们的基线选择）**：EPCC 的 SG2042 论文（T3）写 OpenPif 是 **"three decode, four rename/dispatch, eight issue/execute and two load/store execution units"**、RVV **v0.7.1**、64KB L1、1MB L2/4 核；而 厂商 A R3S1 手册写 **4 译码 / 10 执行**、RVV 1.0（VLEN 128）、L2 256KB–8MB 可配。两者不是同一 revision：SG2042 里的核是 **OpenPifv1**（RVV 0.7.1 时代），R3S1 是 **OpenPifV3**。
**采信规则**：本项目的基线是 **R3S1 手册**（`inputs_docs/user_manual_r3s1/`），因此 4 译码 / 10 执行 / RVV 1.0 是我们要照做的目标；SG2042 的 3/8 数字只用于说明"同一 IP 家族跨 revision 会改宽度"，不能拿来当 OpenPif 的规格。

### 2.3 参考实现（2025，RVA23 服务器核）

T2/T4 源：`https://www.xrvm.cn/product/xuantie/C930`（原厂，JS 渲染，仅取到"6 译码宽度、超标量乱序、RVA23"）；`https://cloud.tencent.com/developer/article/2642562`（2025 RISC-V 中国峰会 C930 技术报告转述）。

| 项 | 值 | 证据 |
|---|---|---|
| 流水线 | 16 级乱序，decoupled frontend（分支预测与取指解耦） | T4 转述（峰会报告） |
| decode | 6-wide | VERIFIED（原厂页文案 "6译码宽度"）/ T4 一致 |
| 发射带宽 | "6-wide 流水线带宽、11-wide 发射带宽"；整型/分支 pipe 6 条、向量/浮点 pipe 2 条、访存 pipe 3 条（最多 3-load/2-store）；支持指令融合 | T4 转述 |
| ROB | "可压缩 ROB" + checkpoint 快速重建 + zero-delay move，未给表项数 | UNKNOWN（机制 VERIFIED，容量 UNKNOWN） |
| L1I / L1D | 64KB，4-way，ECC，I-Cache coherence | T4 转述 |
| L2 | ≤1MB private，64B/cycle 带宽，DRRIP 替换 | T4 转述 |
| 向量 | **VLEN 256**（原厂对比表）；峰会口径"最大 512-bit 向量计算"（按数据通路宽度理解，见矛盾）；另有 Matrix 扩展 8 TOPS | VERIFIED（原厂表 VLEN 256）/ T4 |
| 性能 | SPECint2006 > 15.2/GHz；典型场景 3.4GHz 以上 | T4 转述（峰会）|
| 工艺 | 未公布 | UNKNOWN |

矛盾：原厂 C 系列对比表写 参考实现 "Vector Unit: VLEN 256，支持非对齐访问"；峰会转述写"最大支持 512 位矢量计算"。可能是 VLEN 与"向量数据通路宽度"两个口径。**采信：VLEN=256（原厂表），512-bit 指向量 ALU/寄存器组宽度（INFERRED）**。

## 3. XiangShan（开源，可读 RTL）

T3 主源：HPCA'25 tutorial 讲义 `https://tutorial.xiangshan.cc/hpca25/slides/20250302-HPCA25-2-Microarchitecture.pdf`；设计文档 `https://docs.xiangshan.cc/projects/design/en/kunminghu-v3/backend/CtrlBlock/`。

### 3.1 Nanhu（第二代，14nm）

| 项 | 值 | 证据 |
|---|---|---|
| 前端 | decoupled fetch/BPU；uBTB → FTB+TAGE+RAS → ITTAGE+SC 三级 override 预测 | VERIFIED（讲义 "Three-stage overriding prediction"） |
| 宽度 | 6-wide decode / rename / dispatch（Nanhu 设计文档口径；本讲义只显式给出 YQH 与 KMH 的 6-wide，Nanhu 为两者之间的同族前端 → 6 宽属 `INFERRED`+文档口径） | VERIFIED（YQH、KMH）/ INFERRED（Nanhu 本身） |
| ROB | 256-entry；LQ 80、SQ 64 | VERIFIED（讲义 Nanhu μArch Overview） |
| PRF | 192 Int + 192 FP | VERIFIED |
| IQ/RS | 2 个 FU 共 32-entry RS | VERIFIED |
| L1I / L1D | 64KB 4-way VIPT blocking / 64KB | VERIFIED |
| L2 / L3 | 1MB non-inclusive L2；6MB non-inclusive L3（HuanCun） | VERIFIED |
| TLB | ITLB 32 + STLB 2K；DTLB 64-entry DM + 16-entry FA | VERIFIED |
| 频率/性能 | 14nm tape-out；SPECint2006 16.94 @2GHz（simpoint + Gem5，GCC12 -O3） | VERIFIED（讲义 p.37 表） |
| 内存模型 / 一致性 | TileLink 总线；RVWMO（RISC-V 基线）；讲义未给 Nanhu 的 I/D coherence 结论 → UNKNOWN | VERIFIED（TileLink）/ UNKNOWN（I/D coherence） |
| CoreMark/MHz | 公开材料未给 | UNKNOWN |

### 3.2 Kunminghu / KMH（第三代，RVA23 + RVV）

| 项 | 值 | 证据 |
|---|---|---|
| 宽度 | decode 6 / rename 6 / dispatch 6 | VERIFIED（设计文档 Design specifications） |
| commit | 8-entry retire/cycle（ROB commit width） | VERIFIED（讲义与设计文档；文档同时残留两行 8 与 6，取讲义 8） |
| ROB | 160 entry，支持压缩（≤6 μop/entry）；另有 256-entry Rename Buffer（RAB）衔接 commit 与 rename table 更新 | VERIFIED |
| PRF | INT 224 / FP 192 / VEC 128（另有 v0 22、VL 32） | VERIFIED |
| IQ | 4 个 scheduler（int/fp/vec/mem），每类再按 op 分多个 IQ，"each issue queue having an entry size of 2"（分 bank 的 entry 粒度，不是 IQ 总深度） | VERIFIED（字面）/ 总深度 UNKNOWN |
| 执行 | 4 ALU（其中 2 条带 3 级乘法）+ 3 BRU + 1 SRT radix-16 DIV；4 FPU + 2 FP Div；4 VPU + 1 Vec Div；VLEN 128 | VERIFIED（讲义） |
| 访存 | 3 load pipes / 2 store pipes；72 inflight load、64 inflight store；L1D 64KB 8-way VIPT（硬件反别名 + way predictor）；复合预取（stream/stride/SMS/BOP/temporal） | VERIFIED |
| BPU | 256-entry uBTB、2K-entry BTB（可选 L2 BTB）、16K TAGE-SC 方向预测、2K ITTAGE 间接预测、48-entry RAS | VERIFIED |
| L1I | 64KB 4-way，fetch-directed prefetch，48-entry ITLB | VERIFIED |
| L2 / L3 | 私有 8-way ≤1MB，对 D$ inclusive、对 I$ non-inclusive，10-cycle load-use；共享 16-way ≤16MB L3，~30-cycle load-use | VERIFIED |
| 频率/性能 | SPECint2006 44.17 @3GHz、SPECfp 44.52（simpoint + Gem5，GCC12 -O3，Feb 2025 commit 7f475a2） | VERIFIED |
| 内存模型 / 一致性 | **RVWMO**（讲义明确列出）；48-bit VA / 52-bit PA；L2 用 CHI 协议；L1 D$ 与 I$ coherence（讲义 MemBlock 页 "I/D Cache coherence"） | VERIFIED |
| 前代对比 | Nanhu 16.94 @2GHz → KMH 44.17 @3GHz；即同频 +74%（44.17/3 ÷ 16.94/2 = 1.738） | INFERRED（由两行数据算得） |
| CoreMark/MHz | 未公布 | UNKNOWN |

要点（对我们的直接价值）：KMH 用 **6-wide 前端 + 160 项可压缩 ROB（等效 >256 μop 窗口）+ 224 项 INT PRF** 拿到 14.7 SPECint2006/GHz；Nanhu 用 **6-wide + 256 ROB + 192 PRF** 拿到 8.47 SPECint2006/GHz。两者都在 4 ALU 级别，没有 8-wide 执行。

## 4. 商用核（SiFive / Ventana / Tenstorrent / SpacemiT / Andes / Rivos）

（各核数据见 §4.x；本节数字若无特别说明均为厂商标称（T2），不是硅上实测。）

### 4.1 SiFive Performance P670 / P870 / Intelligence X280

| 项 | P670 | P870 | X280 |
|---|---|---|---|
| 年份 / 工艺 | 2022 / 5nm | 2023-10（Hot Chips 35）/ 工艺未公布 | 2021（Gen1）、2025-09（Gen2）/ 未公布 |
| 频率 | >3.4GHz（"4-issue OoO, 5nm"） | "well into the 3 GHz range" | 2.3GHz（TOPS 口径） |
| 流水线 | 未取到原厂原文（二手资料称 13 级 → UNKNOWN/INFERRED） | 短流水、深度未公布 | 8 级，双发射 **in-order** + 解耦 512-bit 向量单元 |
| decode | 4（另一份原厂 brief 写 three-issue，见矛盾） | 6-wide decode / 6-wide dispatch | 2-wide 标量发射 |
| issue | 4/cycle | **13 issue/cycle**（4×ALU + 1×BR + 1×BR/ALU + 3×AGU + 2×FP + 2×向量） | 2 标量口 + 256-bit 向量 ALU |
| ROB | UNKNOWN | **1120 条** | N/A（in-order） |
| PRF | UNKNOWN | INT 228 / FP 240 / VEC 128 | UNKNOWN |
| IQ | UNKNOWN | INT 96 / FP 48 / VEC 32 / LdSt 32 | UNKNOWN（Gen2 LDQ ≤256） |
| BPU | UNKNOWN | 8-table TAGE 共 16K entry + 1K "zero-bubble"/NLP 预测 + 2.5K 间接预测 + 64-entry RAS + 32-entry ITLB | UNKNOWN |
| L1I | 32KB 4-way | 64KB，36B/cycle 取指 | Gen1 32KB 4-way；Gen2 8–64KB 2-way |
| L1D | 32/64KB 4-way | 64KB，4-cycle load-to-use | Gen1 32KB 4-way；Gen2 8–64KB 2/4-way |
| L2 | 64/128/256/512KB，4 或 8-way，私有 | 每 4 核共享 ≤4MB，16-cycle | Gen1 私有 256KB；Gen2 共享 ≤4MB |
| L3 | 非 inclusive，256KB–4MB（多簇 8/16/32MB） | 非 inclusive，示例 16MB | Gen1 1/2/4MB；Gen2 多簇 8/16MB |
| 向量 | RVV 1.0，VLEN=DLEN=128，2×128-bit ALU，LMUL ≤8 | RVV 1.0，VLEN=DLEN=128，2 条向量 pipe | RVV 1.0，VLEN 512 / DLEN 256，VCIX+SSCI |
| 内存/一致性 | RVA22，Sv39/Sv48（brief）或 57-bit（datasheet），ACE4 一致性口 | RVA23，Sv39/Sv48/Sv57，CHI.E，IOMMU/AIA/WorldGuard | RVA22（Gen1）/RVA23（Gen2），48-bit VA，AXI4 |
| 已公布性能 | SPECint2006 >13/GHz（页面）/ >12（datasheet、新闻稿）/ 12.6（FPC22）；**CoreMark 未公布** | SPECint2006 >18/GHz、SPECint2017 >2/GHz；**CoreMark 未公布** | 4.5 TFLOPS BF16 / 9.2 TOPS INT8（16 核 @2.3GHz）；SPEC/CoreMark 未公布 |

源：`https://www.sifive.com/cores/performance-p870-p870a`；`https://hc2023.hotchips.org/assets/program/conference/day1/CPU2/P870%20for%20Hot%20Chips%20-%20FInal.pdf`（ROB 1120、PRF 228/240/128、IQ 96/48/32/32、16K TAGE、2.5K 间接、64 RAS、13 issue/cycle、36B/cycle fetch、64KB I$/D$、4 ALU、2×128-bit 向量 pipe）；`https://chipsandcheese.com/p/hot-chips-2023-sifives-p870-takes-risc-v-further`（L1D 4-cycle、L2 16-cycle、4MB L2、16MB L3、NLP 1024 entry）；`https://vyvoj.hw.cz/files/p600_datasheet.pdf`（P670 4-issue、L1I 32KB 4-way、L1D 32/64KB 4-way、L2 64–512KB 4/8-way、L3 256KB–4MB）；`https://sifive.cdn.prismic.io/sifive/af28zaYofJOwG-yg_SiFivePerformanceProductBriefP670.pdf`（P670 brief：three-issue、2×128-bit ALU、sv39/sv48）；`https://sifive.cdn.prismic.io/sifive/aXknlwIvOtkhCAeF_SiFiveIntelligenceProductBriefX280-Gen2.pdf`（X280 Gen2：8-stage dual-issue in-order、VLEN512/DLEN256、L1I 8–64KB 2-way、L1D 8–64KB 2/4-way、L2 ≤4MB、LDQ ≤256）。

矛盾（保留原样）：
1. P670 宽度：P600 datasheet "4-issue, out-of-order" vs P670 product brief "three-issue out-of-order pipeline"。
2. P670 SPECint2006/GHz：页面 ">13" vs datasheet/新闻稿 ">12" vs FPC22 幻灯片 12.6。
3. P670 虚拟地址：datasheet "up to 57-bit addressing" vs brief "sv39 and sv48"。
4. X280 核数：datasheet 同时写 "up to 4 cores … up to 4 clusters" 与 "with up to 8 cores"。

### 4.2 Ventana Veyron V1 / V2

| 项 | Veyron V1 | Veyron V2 |
|---|---|---|
| 年份 / 工艺 | 2022-12 发布 / TSMC 5nm | 2023-11 / TSMC N4（N3 变体 2025） |
| 频率 | 3.6GHz（目标） | 3.6GHz（2023 宣称）/ 3.2GHz@N4、3.85GHz@N3（2025 自家 deck） |
| 簇规模 | 16 核/簇，最大 128（PR）或 192（HC23 幻灯片）核 | 32 核/簇，最高 192 核 |
| 流水线 | 深度未公布；误预测惩罚 15 cycle（C&C 实测口径）、最快 13 cycle、BPU redirect 3 cycle | 未公布 |
| 宽度 | 64B/cycle 取指，**8-wide decode**（含 16-bit 解压与指令对融合），8-wide dispatch | **15-wide dispatch**（"fifteen wide"） |
| 执行口 | 4 条对称整数 pipe（每条可任选 reg/ld/st/br）+ 1 条共享 int mul/div/clmul/CSR + 1 条标量 FP + 1 条 int↔FP 搬移 | 分类口数未公布（V3 deck：5 int / 3 LS / 3 FP / 5 vec） |
| 调度窗口 | **128 entry（全部 IQ 合计）** | UNKNOWN（V3：200+） |
| ROB | UNKNOWN | UNKNOWN |
| BPU | 单级 **12K-entry BTB** + 多套方向预测器 + 解耦预测/取指 + next-line predictor | "advanced branch prediction"，多项测器，entry 数未公布 |
| L1I / L2 | **无独立 L1I**：512KB IL2 兼任 L1+L2，tag+data 2 cycle，另有 L0 loop buffer | 512KB（口径未细分） |
| L1D / L2D | 64KB **VIVT**，4-cycle load-to-use；512KB DL2（命中 ~11–12 cycle） | 128KB L1D；1MB data L2 |
| L3 | 48MB 共享非 inclusive victim，3MB/core slice | 4MB/core slice，128MB/32 核簇 |
| 向量 | **无**（仅标量 FP） | RVV 1.0，**VLEN 512** |
| 系统 | RV64GC+H+AIA，48-bit VA/52-bit PA，CHI，RAS（poisoning + scrub） | RVA23，CHI 一致性 + UCIe D2D，IOMMU/AIA |
| 已公布性能 | SPECint2017 **5–6** @3.6GHz（rate=1，40W 簇，**pre-silicon 估计**）；CoreMark 未公布 | SPECint2017 **7** @3.2GHz（N4，70W）/ **8.4** @3.85GHz（N3）；CoreMark 未公布 |

源：`https://web.archive.org/web/2023id_/https://www.ventanamicro.com/ventana-introduces-veyron-worlds-first-data-center-class-risc-v-cpu-product-family/`；`https://web.archive.org/web/2024id_/https://www.ventanamicro.com/ventana-introduces-veyron-v2/`；`https://riscv-europe.org/summit/2025/media/proceedings/2025-05-13-RISC-V-Summit-Europe-09h40-BAKTHA-slides.pdf`（V2：N4 3.2GHz=7、N3 3.85GHz=8.4 SPECint2017 rate=1、32 核簇/128MB L3/70W、RVA23）；C&C 对 V1 的实测口径（mis-predict 15 cycle、IL2/DL2 拆分、48MB L3、128-entry 窗口）。

矛盾：V1 最大核数 128（PR）vs 192（HC23）；V1 频率 3.6GHz（Ventana）vs "3GHz"（NextPlatform 引述 V2 发布会）；V2 的 3.6GHz/4nm 是设计目标，N4 实际 3.2GHz。

观察（对我们的价值）：V1 用 **8-wide decode 却只有 128-entry 调度窗口**，并且把 L1I 与 L2 合成 512KB 的 IL2——这是"数据中心吞吐优先、面积换带宽"的另一种取舍。V1 **没有向量单元**，V2 才加 RVV 512-bit。两者都未公布 CoreMark，说明该指标在服务器 IP 营销里不被当卖点。

### 4.3 Tenstorrent Ascalon（8-wide，RVA23）

| 项 | 值 | 证据 |
|---|---|---|
| 年份 / 工艺 | 架构 2023 公开；TT-Ascalon 2025-12-04 可用 / Samsung SF4X | T2 |
| 频率 | >2.5GHz | VERIFIED（新闻稿） |
| 宽度 | **8-wide decode** | VERIFIED（原厂页/演讲） |
| 执行口 | 6 ALU + 2 BR、3 LD/ST（大 load/store queue）、2 FPU（同时充当 2×256-bit 向量单元） | VERIFIED（2023 RISC-V Europe 演讲） |
| ROB | Ascalon X 未公布；4-wide 配置 "Ascalon-D4" = **160** | D4 数字为 T4，X 为 UNKNOWN |
| BPU | TAGE（BDP + BTP）+ RAS + branch state table；NFP **1K×2W**（Ascalon-S 图） | T4 |
| L1I / L1D | X 未公布；D4：32KB 8-way / 64KB 4-way | T4 |
| L2 | 簇内共享、可配，最大 **12MB**（2023 deck） | T4 |
| 向量 | RVV 1.0，双 256-bit（VLEN=256） | VERIFIED |
| 系统 | RVA23，CHI-E 一致性 + AXI5-LITE，AIA，RAS + 侧信道缓解 | VERIFIED（产品简介） |
| 已公布性能 | SPECint2006/GHz：**21**（产品页）/ **>22**（2025-12 新闻稿）/ **>18**（2025-06 datasheet），全部标 "estimated"；SPECint2017 >2.3/GHz、SPECfp2017 >3.6/GHz；**CoreMark 未公布** | VERIFIED（三处口径） |

源：`https://tenstorrent.com/ip/ascalon`；`https://tenstorrent.com/en/newsroom/tenstorrent-announces-availability-of-tt-ascalon`；`https://riscv-europe.org/summit/2023/media/proceedings/plenary/2023-06-08-10h00-Wei-han-LIEN-slides.pdf`；`https://riscv.or.jp/wp-content/uploads/RiscV-tech-talk-Jim-Keller.pdf`；`https://cdn.sanity.io/files/jpb4ed5r/production/96c0572a36ab7211bce86d1943aed9719654910d.pdf`。

矛盾：同一颗核的 SPECint2006/GHz 有 **18 / 21 / 22** 三个值（datasheet / 产品页 / 新闻稿），且都标 "estimated"。⇒ 厂商 SPEC 数字只能当量级，不能当基线。



### 4.4 SpacemiT X60（K1 芯片内，in-order）

| 项 | 值 | 证据 |
|---|---|---|
| 年份 / 工艺 | 2024-08 / 22nm | T4（发布会报道） |
| 频率 | 发布宣称最高 2.0GHz；**K1 量产实际 1.6GHz**（K1 UM 的 PLL 表最高 1600MHz） | VERIFIED（K1 User Manual + 报道） |
| 流水线 / 宽度 | **8 级、in-order、双发射**；decode/dispatch/issue = 2 | VERIFIED（原厂站 JS payload + RT-RK GCC 调度模型） |
| 执行口 | 2 ALU + 2 LSU + 1 向量单元（VX0）（GCC 调度模型口径） | T4 |
| ROB / PRF / IQ | N/A（in-order，无 ROB） | VERIFIED |
| BPU | 无公开数据 | UNKNOWN |
| L1I / L1D | 各 32KB（associativity UNKNOWN） | VERIFIED（K1 UM："Each X60 core has 32KB L1-I cache and 32KB L1-D cache"） |
| L2 | K1：**512KB/簇**；X60 支持 512KB–2MB/簇（第三方写 1MB，原厂写 512KB，见矛盾） | VERIFIED / 矛盾 |
| 向量 | RVV 1.0，**VLEN 256**（256/128-bit 可配），RVA22 | VERIFIED |
| 已公布性能 | SPECint2006 **4.50 @1.6GHz**（实测，geomean）→ **≈2.81/GHz**（`INFERRED` 除法）；CoreMark UNKNOWN；50K DMIPS/8 核 → ≈3.1–3.9 DMIPS/MHz（`INFERRED`） | T4 实测 |

源：`https://cdn-resource.spacemit.com/file/chip/K1/K1_User_Manual_en.pdf`；`https://www.spacemit.com/assets/js/index-DIOT-oba.js`（"8-stage pipeline and an in-order dual-issue microarchitecture"）；`https://blog.cyyself.name/spacemit-x60-k1-specint-2006-benchmark`（SPECint2006 geomean 4.50 @1.6GHz）；`https://www.rt-rk.com/gcc-tuning-for-spacemit-x60-building-an-in-order-dual-issue-scheduler-model-part-i/`。

矛盾：L2 容量 512KB（K1 datasheet/UM）vs 1MB（RT-RK 分析）。以原厂 512KB 为准。

### 4.5 Andes AX65（13 级 / 4-wide decode / ROB 128，**CoreMark 9.25**）

| 项 | 值 | 证据 |
|---|---|---|
| 年份 / 工艺 / 频率 | 2023 发布、2024-01 GA / **12nm** / **>2.0GHz**（7nm 变体 >2.5GHz） | VERIFIED（新闻稿） |
| 流水线 | **13 级乱序** | VERIFIED（"13-stage out-of-order 4 wide superscalar pipeline"） |
| decode / dispatch | **4-wide decode / 4-wide dispatch**（厂商又把"8-wide"用于描述执行，见矛盾） | VERIFIED |
| 执行口 | **8 条独立 pipe：4 INT + 2 FP + 2 LD/ST** | VERIFIED |
| ROB | **128** | VERIFIED（"128 reordering buffers"） |
| BPU | **TAGE-L + RAS + 2-level BTB**（entry 数未公布） | VERIFIED（结构）/ UNKNOWN（容量） |
| L1I / L1D | 各 8–64KB，**2-way 或 4-way**，64B line | VERIFIED |
| L2 | 128KB–8MB，**16-way**，伪随机替换；多核共享最大 8MB | VERIFIED |
| 向量 / ISA | **无向量**；RV64GCBK，RVA22 | VERIFIED |
| 已公布性能 | **CoreMark/MHz 9.25**、DMIPS/MHz 4.9、SPECint2006 **8.25/GHz** | VERIFIED（原厂产品页） |

源：`https://www.andestech.com/en/products-solutions/andescore-processors/riscv-ax65/`；`https://www.andestech.com/en/2024/01/05/andes-announces-general-availability-of-the-new-risc-v-out-of-order-superscalar-multicore-processor-the-andescore-ax65/`。

矛盾：厂商同时使用 "4-wide decode"（产品页/新闻稿）与 "8-wide out-of-order execution"（新闻稿标题句）；后者指 8 条执行 pipe，不是 8 宽 decode。

**这条数据是本调研最重要的单点**：AX65 用 **4-wide decode + ROB 128 + TAGE-L + 64KB L1** 拿到 **CoreMark/MHz 9.25**——远高于我们 7.0 的目标。它证明"4 宽 decode 在 CoreMark 上不是瓶颈；决定 7.0 与 9.0 差别的是 BPU 与 L1/取指的实现质量"。

### 4.6 Rivos

公开资料核查结论：**没有找到任何名为 "P1" 的 Rivos 核心**。Rivos 官方（归档）产品页只列出 "Multi-chiplet SoCs"，技术页明确"细节不公开"；公司 2021 成立，公开路线为 RVA23 + 多 chiplet SoC。因此本文件对该条目 **全部填 UNKNOWN**，不编造数字。

源：Rivos 官方归档页（Products/Technology），RVA23 相关公开陈述。

## 5. CoreMark/MHz 定义与 IPC 换算

### 5.1 EEMBC 官方定义与运行规则（VERIFIED）

源：EEMBC CoreMark 官方仓库 README（`https://github.com/eembc/coremark/blob/main/README.md`，我读取的是 `https://raw.githubusercontent.com/eembc/coremark/main/README.md`）。

| 项 | 官方原文 / 规则 | 含义 |
|---|---|---|
| CoreMark 分数 | "Iterations/Sec : 3864.734300 (Performance value to report)"；EEMBC 维护者口径 "The CoreMark score is the number of iterations per second of the loop"（`https://github.com/eembc/coremark/issues/41`） | **score = 每秒迭代数**，不是时间、不是 CPI |
| CoreMark/MHz | 报告格式 "CoreMark/MHz 1.0 : N / C / P [/ M]"，N 即每秒迭代数；EEMBC 维护者："You just divide that by the clock speed in MHz of the core"；ARM AN350 的算例："calculated as the CoreMark number (478.266287) divided by the processor speed in MHz (168)"（`https://documentation-service.arm.com/static/6331cea74c59b30b51770bca`）⇒ 2.847 | 归一化到 1MHz：`CM/MHz = iters_per_sec / f_MHz = 每 cycle 迭代数 × 10^6`，**没有任何其他官方定义** |
| 最短运行时间 | "Results are only valid for reporting if the benchmark ran for at least 10 secs!"（ARM AN350 复述："must run for at least 10 seconds"） | 太短的 run 不计分（影响 cache/预热口径） |
| 合法性校验 | 必须通过 seed `0,0,0x66` 与 `0x3415,0x3415,0x66`，buffer size = 2000 字节；CRC 必须 MATCH；日志须含 "Correct operation validated" | 数据规模被规则钉死在 2000B |
| 数据规模 | `coremark.h`: `#define TOTAL_DATA_SIZE 2 * 1000`（bytes） | **整份数据工作集 2000B** → 常驻任意 32KB L1D |
| 编译器口径 | 报告必须带 "C"（编译器版本 + flags）；CoreMark/MHz 报告还必须带 "P"（数据/代码分配 + 存储器:核频率比）；"All source files must be compiled with the same flags." | 没有 flags 的 CoreMark/MHz 数字不可比 |
| 允许/禁止 | 允许改 iteration 数、工具链、flags、数据分配方式；**禁止改除 `core_portme*` 之外的源文件**（`make check` 校验 MD5） | 跨核比较必须确认没有被改源 |
| 官方分数库不可直接引用 | EEMBC 在线 score 库是用户上传，实测存在明显无效条目（例如某计算器上报 `"score":"8400000"`，来源 `https://www.eembc.org/coremark/ajax/get_coremark_scores.php`） | **只引用可复现的机房实测或原厂产品文档，不引用在线数据库的裸分数** |

### 5.2 与 IPC 的换算恒等式（含算式）

记 `I` = 一次迭代执行的动态指令数（由编译器/flags 决定），`CPI` = 每指令周期数：

```text
CM/MHz = iters_per_cycle × 1e6
iters_per_cycle = 1 / cycles_per_iteration
⇒ CM/MHz = 1e6 / cycles_per_iteration
⇒ cycles_per_iteration = 1e6 / CM/MHz
IPC = I × iters_per_cycle = I × CM/MHz × 1e-6
⇒ CM/MHz = IPC × 1e6 / I
```

| CM/MHz | cycles/iteration | 等价 IPC（I=255k / 300k / 350k） |
|---|---|---|
| 3.75（Cortex-A55 实测） | 266,667 | 0.96 / 1.13 / 1.31 |
| 5.5（Cortex-A72 实测） | 181,818 | 1.40 / 1.65 / 1.93 |
| **7.0（本项目目标）** | **142,857** | **1.79 / 2.10 / 2.45** |
| 7.6（Cortex-A76 实测） | 131,579 | 1.94 / 2.28 / 2.66 |
| 9.25（Andes AX65 标称） | 108,108 | 2.36 / 2.78 / 3.24 |
| 9.8（Zen4 实测） | 102,041 | 2.50 / 2.94 / 3.43 |
| 10.5（Cortex-X2 实测） | 95,238 | 2.67 / 3.14 / 3.66 |
| 12.25（Apple M4 实测） | 81,633 | 3.12 / 3.68 / 4.29 |

**`I` 的直接证据**（唯一一组在同一 run 里同时公布 CoreMark/MHz 与 IPC 的公开数据）：NaxRiscv（开源 RV64 乱序核，GCC -O3）公布 "Coremark : 5.02 Coremark/Mhz 1.28 IPC"（`https://spinalhdl.github.io/NaxRiscv-Rtd/main/NaxRiscv/performance/index.html`）。代入恒等式：

```text
I = IPC × 1e6 / (CM/MHz) = 1.28 × 1e6 / 5.02 = 254,980 ≈ 255k 条指令/迭代
```

因此**本文件主用 `I = 255k`**（VERIFIED 双数字 + `INFERRED` 除法），并把 300k / 350k 作为上界情景（不同 GCC/flags 下 `I` 可再高 20–35%，届时同样 CM/MHz 对应更高 IPC 要求，是保守方向）。

**关键结论**：`cycles/iteration` 是硬事实（我们自己的 run 直接可测，7.0 就是 142,857），`IPC` 依赖 `I`，`I` 依赖工具链。跨 ISA 比较时 x86 的 `I` 明显更小（CISC 把多条 RISC 操作合成一条），所以 x86 的 CM/MHz 系统性偏高——**跨 ISA 只比量级**。

自洽性检查（`INFERRED`，I=255k）：

| core | 实测 CM/MHz | 反推 IPC = 0.255 × CM/MHz | 该核公开宽度 | 判断 |
|---|---|---|---|---|
| Cortex-A55（2 宽 in-order） | 3.75 | 0.96 | 2-wide | 合理 |
| Cortex-A72（3 宽 OoO） | 5.5–5.7 | 1.40–1.45 | 3-wide | 合理 |
| Cortex-A76（4 宽 decode / 8 宽 issue） | 7.60–7.79 | 1.94–1.99 | 4-wide decode | 合理 |
| Cortex-X2 | 10.46 | 2.67 | 5-wide decode | 合理 |
| Apple M1 Firestorm | 9.74 | 2.48 | 8-wide decode | 合理 |
| **NaxRiscv（自身闭环）** | 5.02 | 1.28（公布值） | superscalar in-order | **闭环一致** |

⇒ 5 个独立核心的反推 IPC 全部落在各自宽度的合理区间，`I = 255k` 得到交叉验证。



### 5.3 校准点：把 7.0 放到 ARM/x86/Apple 的谱上

所有数值都是「同一台机器上 score / clock」的直接除法（`INFERRED` 换算，分子分母均为该源公布值），flags 一并列出。x86 行的 `CoreMark/MHz` 系统性偏高，原因见 §5.2（`I` 更小），**跨 ISA 只比量级，不比小数**。

| core | 平台 / 频率 / flags | CoreMark score | **CoreMark/MHz** | 类型 | 源 |
|---|---|---|---|---|---|
| Apple M4 (Donan-P) | iPad Pro 2024 / 4.52GHz / LLVM 15 -O3 | 55,357 | **12.25** | 第三方实测 | `https://zephray.me/coremark/` |
| Apple M2 Pro (Avalanche) | Mac mini 2023 / 3.5GHz / gcc 11.3 -O2（VM） | 40,075 | **11.45**（M2 的 proxy） | 第三方实测 | 同上 |
| ARM Cortex-X2 | vivo X80 / D9000 / 3.05GHz / gcc 11.3 -O2 | 31,888 | **10.46** | 第三方实测 | 同上 |
| Apple M1 (Firestorm) | MacBook Air 2020 / 3.2GHz / LLVM 12 -O2 | 31,176 | **9.74** | 第三方实测 | 同上 |
| AMD Zen 4 | R9 7950X / 5.35GHz / gcc 11.3 -O2 | 52,544 | **9.82** | 第三方实测 | 同上 |
| ARM Cortex-A78AE | Jetson AGX Orin / 2.2GHz / gcc Ofast | 21,278.10 | **9.67** | 第三方实测 | `https://www.katsuster.net/index.php?arg_act=cmd_show_diary&arg_date=20221223&arg_direction=0&arg_range=14` |
| AMD Zen 3 | R9 5900X / 4.7GHz / gcc 9.4 -O2 | 44,345.90 | **9.44** | 第三方实测 | 同上 |
| **Andes AX65**（4-wide decode / ROB 128 / TAGE-L） | 12nm / >2.0GHz | — | **9.25** | **厂商标称** | `https://www.andestech.com/en/products-solutions/andescore-processors/riscv-ax65/` |
| AMD Zen 2 | R9 3950X / 4.5GHz / gcc 7.5 Ofast | 36,140.22 | **8.03** | 第三方实测 | katsuster 同上 |
| **ARM Cortex-A76** | RK3588 / 2.4GHz / gcc Ofast | 18,228.22 | **7.60** | 第三方实测 | katsuster 同上 |
| **ARM Cortex-A76** | Rock 5B / RK3588 / 2.3GHz / gcc 10.2 -O2 | 17,907 | **7.79** | 第三方实测 | `https://zephray.me/coremark/` |
| **厂商 A OpenPif**（4 译码 / 10 执行 / 12 级） | 工艺 UNKNOWN | — | **7.2** | 厂商标称 | C 系列对比表（§2.2） |
| **厂商 A 参考实现**（3 译码 / 8 发射 / 12 级 / ROB 192） | TSMC 12nm | — | **6.96** / **5.1**（2019 硅上） | 厂商标称 + 论文 | §2.1 |
| ARM Cortex-A73 | A311D / 2.2GHz / gcc Ofast | 12,491.41 | **5.68** | 第三方实测 | katsuster 同上 |
| ARM Cortex-A72 | RK3399 / 1.8GHz / gcc Ofast | 10,218.16 | **5.68** | 第三方实测 | katsuster 同上 |
| ARM Cortex-A72 | RPi 4B / 1.5GHz / gcc 8.3 -O2 | 8,149 | **5.43** | 第三方实测 | zephray 同上 |
| **NaxRiscv**（开源 RV64 乱序） | FPGA / gcc -O3 混合 flags | — | **5.02**（同 run IPC 1.28） | 原作者公布 | `https://spinalhdl.github.io/NaxRiscv-Rtd/main/NaxRiscv/performance/index.html` |
| ARM Cortex-A55 | RK3588 / 1.8GHz / gcc Ofast | 6,745.98 | **3.75** | 第三方实测 | katsuster 同上 |

**矛盾（必须记录，且这正是本节的论点）**：同一颗 Cortex-A76 在不同站点差 20%——katsuster/zephray 给 7.60–7.79，altocumulus 给 **9.12**；Zen3 在 katsuster 是 9.44，在 altocumulus 是 **13.0**。同一站点内 A76 与 Zen3 的**相对**关系一致，说明差异来自 harness/flags/是否绑核/实际 boost 与标称频率的偏差，不来自核本身。⇒ **任何没有 "编译器 + flags + 频率口径" 的 CM/MHz 都不能直接进基线**（EEMBC 报告规则也要求带 C 与 P，见 §5.1）。

把 7.0 放回谱上（比值均为 `INFERRED`，取上表主口径）：

| 对照 | 比值 | 读法 |
|---|---|---|
| 7.0 / Cortex-A55 (3.75) | **1.87×** | 比 2 宽 in-order 小核快 87% |
| 7.0 / Cortex-A72 (5.68) | **1.23×** | A72 是 3 宽 decode；7.0 只比它快 23% |
| **7.0 / Cortex-A76 (7.60–7.79)** | **0.90–0.92** | **7.0 ≈ 一颗 Cortex-A76 的 9 成**——这是最有用的一把尺 |
| 7.0 / Cortex-A78AE (9.67) | **0.72** | — |
| 7.0 / Cortex-X2 (10.46) | **0.67** | — |
| 7.0 / Apple M1 (9.74) | **0.72** | M1 是 8 宽 decode，7.0 是其 7 成 |
| 7.0 / Apple M4 (12.25) | **0.57** | — |
| 7.0 / AMD Zen4 (9.82) | **0.71** | x86 的 `I` 更小，实际微架构差距比这个比值更大 |
| 7.0 / 厂商 A OpenPif (7.2) | **0.97** | 我们的目标就是 OpenPif 档 |
| 7.0 / Andes AX65 (9.25) | **0.76** | 同为 4-wide decode 的 RISC-V 核，AX65 比我们目标高 32% |

**这张表最重要的读法**：7.0 不是"性能怪物档"，而是"**Cortex-A76 的 9 成 / 厂商 OpenPif 的 97% / Andes AX65 的 76%**"。A76 是 2018 年、4 宽 decode / 8 宽 issue 的核；OpenPif 与 AX65 都是 4 宽 decode 的 RISC-V 核。因此 **7.0 的难点不在"要不要 8 宽"，而在 4 宽前端 + 12 级流水 + 现代 BPU + 无阻塞 LSU 是否同时做对**（§5.5–§5.6 给出量化条件）。



### 5.4 7.0 隐含的 IPC（显式算式）

以 `I = 255k`、`CM/MHz = 7.0`：

```text
iterations/cycle = 7.0e-6
IPC = 255,000 × 7.0e-6 = 1.785
CPI = 1 / 1.785 = 0.560 cycle/instruction
```

对照可实现宽度（结构性上限，不含气泡）：

| 机器 | 峰值 IPC（理想） | 7.0 所需 IPC 1.79 占峰值 |
|---|---|---|
| 2-wide 顺序 | 2.0 | 89% → **实际上做不到**（in-order 无任何气泡余量） |
| 4-wide 乱序 | 4.0 | **45%** |
| 6-wide 乱序 | 6.0 | 30% |
| 8-wide 乱序 | 8.0 | 22% |

⇒ **4 宽机器只需跑到峰值的 45%**。这个结论与产品事实一致：OpenPif（4 译码 / 10 执行）7.2、参考实现（3 译码 / 8 发射）6.96、**AX65（4-wide decode / ROB 128）9.25**。若 `I` 取上界 350k，7.0 需要 IPC 2.45 = 4 宽的 61%，仍在已验证范围内（A76 实测 1.94–1.99 是在 4 宽 decode 上；AX65 9.25 对应 IPC 2.36）。
⇒ **硬下限是"4 宽 decode + 真乱序"；2 宽无论多深都不行。**

### 5.5 7.0 隐含的分支误预测率（显式算式）

CoreMark 的分支密度高（`b` = 每指令分支数，`INFERRED`：list/state-machine/matrix 三个 kernel 的循环 + 状态机 dispatch 使 `b ≈ 0.15–0.25`，即每 4–7 条指令一条分支）。给定 `CPI = 0.560`，把它拆成"无分支惩罚的基础 CPI + 分支代价"：

```text
CPI = CPI_base + b × m × P
m = (CPI − CPI_base) / (b × P)
```

其中 `m` = 每分支误预测率、`P` = 误预测惩罚（cycle）。

| 基础 CPI（IPC） | b | P=10 | P=12 | P=15 |
|---|---|---|---|---|
| 0.40（IPC 2.50） | 0.15 | 10.7% | 8.9% | 7.1% |
| 0.40（IPC 2.50） | 0.20 | 8.0% | **6.7%** | 5.3% |
| 0.40（IPC 2.50） | 0.25 | 6.4% | 5.3% | 4.3% |
| 0.45（IPC 2.22） | 0.15 | 7.3% | 6.1% | 4.9% |
| 0.45（IPC 2.22） | 0.20 | 5.5% | **4.6%** | 3.7% |
| 0.45（IPC 2.22） | 0.25 | 4.4% | 3.7% | 2.9% |

结论（`INFERRED`）：**7.0 要求 CoreMark 上每分支误预测率 m ≈ 4.5%–7%，误预测惩罚 P ≈ 10–12 cycle**。这条约束比 IPC 更硬，因为 `m` 由 BPU 结构决定，而 CoreMark 的分支极不友好——同一篇论文给出 CoreMark 上简单 GAg 预测器的**误预测率 23.43%**、换成 LXOR 后仍有 **16.08%**（`https://www.mdpi.com/2079-9268/15/4/64`，in-order RV64 核，IPC 0.77→0.79）。**23.4% → 4.6–6.7% 是 3.5–5 倍的结构性差距，单级 GAg/BIM 不可能跨过去，必须 tournament/TAGE 级 BPU。**

对照 §2/§3/§4 的 BPU 事实：

| 核 | BPU | CoreMark 档位 |
|---|---|---|
| OpenPif | 64Kb BI-MODE BHT + 1–2K 2-way BTB + 256 项间接 + 12 层 RAS + 快速目标预测 | 7.2 |
| 参考实现 | 混合预测器 + L0 BTB 16 项 FA + L1 BTB >1K 项 + 间接预测 + 16 项 loop buffer | 6.96 |
| AX65 | TAGE-L + RAS + 2-level BTB | **9.25** |
| KMH | 16K TAGE-SC + 2K BTB + 2K ITTAGE + 48 RAS + 256 uBTB | CoreMark 未公布；SPECint2006 14.72/GHz |
| P870 | 16K TAGE（8 table）+ 2.5K 间接 + 64 RAS + 1K NLP | CoreMark 未公布；SPECint2006 >18/GHz |

⇒ **6.96（参考实现：3 译码 + 混合预测器 + L1 BTB）→ 9.25（AX65：4 宽 + TAGE-L）的 +33%** 是"宽度 +1 与 BPU 换代"的合力（`INFERRED`：两者工具链/工艺不同，不能把 33% 全部记在 BPU 头上；但 OpenPif 在同代工具链下用 4 译码 + BI-MODE 拿到 7.2，与 AX65 的差距只能由"BPU 代数 + L1 实现质量"解释）。⇒ **BPU 是 7.0 → 9.0 区间唯一值得继续投面积的地方。**

同时，分支吞吐也被钉住：`b × IPC = 0.20 × 1.79 = 0.36` 分支/cycle，即**每 cycle 约 1/3 条分支**；取指侧必须做到「每 cycle 至少 1 条 taken 分支、且 branch 之后同 cycle 继续取」。每取到一条 taken 分支的有效指令数 = `1/b ≈ 5` 条 ⇒ 每周期要能取出 ≥5 条连续指令，**fetch block 宽度 ≥ 6 条指令（32-bit 等价 24B/cycle；OpenPif 是 128-bit=4 条，P870 是 36B=9 条）** 才不成为瓶颈。

### 5.6 7.0 隐含的 L1 行为（显式算式）

CoreMark 的数据工作集被规则钉死在 **2000 字节**（`TOTAL_DATA_SIZE`）；L1D 32KB 下稳态 miss 率只来自 compulsory（冷启动）、栈与页表 walk。把 miss 率 `mr` 与 miss 惩罚 `L` 折进 CPI：

```text
CPI = CPI_base + mr × L
CM/MHz = 1e6 / (I × CPI)
```

`I = 255k`、`CPI_base = 0.40`（即无 miss / 无分支损失时 9.8 CM/MHz 的机器）：

| L1D miss 率 | L=8 | L=12 | L=20 |
|---|---|---|---|
| 0.2% | 9.43 | 9.25 | 8.91 |
| 0.5% | 8.91 | 8.53 | 7.84 |
| 1.0% | 8.17 | **7.54** | 6.54 |
| 2.0% | 7.00 | **6.13** | 4.90 |

（同一算式，`CPI_base = 0.45` 时：1% miss × L=12 → **6.88**；2% × 12 → 5.68）

结论：**约 1%–2% 的 L1D miss 率 × 12 cycle 惩罚就把 7.5 打到 6.1–6.9**。CoreMark 因此不是容量 benchmark：L1D 32KB 足够（2000B 数据 + 约 2KB 栈），**关键是 (a) miss 的 12 cycle 不被无条件串行化 —— 需要非阻塞 LSU + ≥8 outstanding miss；(b) L1I 必须扛住每 5 条指令一次重定向 —— 需要 32–64KB、2-way 以上、VIPT 无别名设计**。

I-cache 侧同理：64B line = 16 条 32-bit 指令，`b = 0.2` 时平均每 line 命中约 3 次重定向；若 L1I 命中延时 = 2 cycle 且 fetch 无重定向缓存（uBTB/UFTB），每次 taken 分支都要付 2–3 cycle 气泡，按每 5 条指令一次计，CPI 立刻 +0.4–0.6 ⇒ 7.0 直接不可达。这就是为什么 §2/§3 的每一个 7 分档以上核心都有"取指级分支预测"（OpenPif 的快速跳转目标预测器、KMH 的 uBTB + FTB、P870 的 NLP）。


## 6. 对我们的含义

### 6.1 最小可行配置（能"有理由"达到 7.0）

| 维度 | 最小可行值 | 依据（哪个已发布核证明了这一点） |
|---|---|---|
| 流水线 | 12 级（整数），frontend 7 级左右；分支解析前移，误预测惩罚 ≤12 cycle | 参考实现 12 级 = 6.96；OpenPif 9~12 级 = 7.2；AX65 13 级 = 9.25 |
| decode | **4 宽（硬下限）**；4 宽即可达标，6 宽只对 SPEC 有意义 | AX65 4-wide decode = 9.25；OpenPif 4 译码 = 7.2；参考实现 3 译码 = 6.96 |
| rename/dispatch | 4/cycle 起；CoreMark 上 4 宽足够，不需要 6/6 | AX65 4-wide dispatch = 9.25；KMH 6/6/6 的收益在 SPEC（14.7/GHz） |
| issue | **≥6 个 issue port**：4 INT（含 1 BRU）+ 2 LD/ST 起；AX65 是 4 INT + 2 FP + 2 LS | AX65 8 pipe = 9.25；参考实现 8 发射 = 6.96；OpenPif 10 执行单元 = 7.2 |
| ROB | **≥96，建议 128**；CoreMark 不需要 256+ | **AX65 ROB 128 = 9.25**；参考实现 ROB 192 = 6.96；OpenPif（未公布）= 7.2 |
| 物理寄存器 | INT ≥128、FP ≥96（4 宽 × ~30 在飞 + 恢复余量） | KMH 224/192、Nanhu 192/192 只对 SPEC 必要；AX65 未公布 |
| BPU | **TAGE 类方向预测（≥4K entry，8–16K 更稳）+ BTB ≥1K（2-way）+ RAS ≥12 + 取指级快速目标/uBTB** | **AX65 TAGE-L = 9.25** vs 参考实现 混合+L1 BTB = 6.96；OpenPif 64Kb BI-MODE = 7.2。这是唯一能解释 6.96→9.25 的变量 |
| L1I | 32KB 起（32–64KB），**2-way 起**（4-way 更稳），64B line，VIPT，2 cycle 命中，取指 ≥16B/cycle | AX65 8–64KB 2/4-way = 9.25；OpenPif 32/64KB 2-way = 7.2 |
| L1D | 32KB，2–4 way，64B line，PIPT，**非阻塞 + ≥8 outstanding miss**，写回写分配 | OpenPif 32/64KB 2-way = 7.2；AX65 8–64KB 2/4-way = 9.25 |
| L2 | 256KB–1MB，8–16 way（CoreMark 上几乎不参与，但 SPEC/Linux 需要） | OpenPif 256KB–8MB 16-way；AX65 128KB–8MB 16-way |
| 预取 | L1I 指令预取 + L1D stride 预取（≥2 流，8 流更好） | OpenPif 8 通道；KMH 复合预取 |
| 向量 | 对 CoreMark **无影响**（7 分档核里 AX65/参考实现 可选、OpenPif 可选） | 不要把向量面积当 CoreMark 预算 |

### 6.2 哪些已发布核证明 7.0 可达

| 证据 | 数字 | 说明 |
|---|---|---|
| **Andes AX65**（12nm，13 级，**4-wide decode**，ROB 128，8 pipe，TAGE-L，L1 8–64KB 2/4-way） | **CoreMark/MHz 9.25**，DMIPS/MHz 4.9，SPECint2006 8.25/GHz | **最强证据**：与我们的目标结构（4 宽 / 12–13 级 / ROB≈128）几乎同构，且比 7.0 高 32% |
| 厂商 A OpenPif（4 译码 / 10 执行 / 3 retire，L1 32–64KB 2-way，BI-MODE 64Kb BHT） | 7.2 CoreMark/MHz，DMIPS/MHz 6.2 | 与目标结构最接近的商用核；靠 4 宽 + 12 级 + BI-MODE + 路预测/loop buffer 达成 |
| 厂商 A 参考实现（12nm，3 译码 / 4 rename / 8 发射 / ROB 192） | 6.96（2025 原厂表）/ 5.1（2020 论文） | 3 宽机器已接近 7；同时是"工具链决定 36% 差异"的反面教材 |
| 厂商 A 参考实现（6-wide / 16 级 / 可压缩 ROB / 11-wide issue） | SPECint2006 15.2/GHz @3.4GHz | 说明过了 7.0 之后投面积买的是 SPEC，不是 CoreMark |
| XiangShan Nanhu（6-wide，ROB 256） | SPECint2006 8.47/GHz | 6 宽 + 256 ROB 的公开开源实现；SPEC 档位高于 7.0 所需 |
| XiangShan KMH（6-wide，160 压缩 ROB + 256 RAB，16K TAGE-SC） | SPECint2006 14.72/GHz | 同上；其 BPU 结构与 AX65 同级 |
| SiFive P870（6-wide，ROB 1120，16K TAGE） | SPECint2006 >18/GHz，SPECint2017 >2/GHz | 大窗口路线（ROB 1120）只对 SPEC 有回报 |

⇒ **结论**：7.0 已被至少 3 颗结构同构的商用核（AX65 9.25 / OpenPif 7.2 / 参考实现 6.96）证明可达；达到 7.0 后仍有 30% 余量的路径是 AX65 那条（4 宽 + ROB 128 + TAGE-L + 64KB L1）。

### 6.3 风险与必须实测的项

| 风险 | 量化 | 处置 |
|---|---|---|
| `I` 口径不明 | `I` 从 255k（NaxRiscv 实测）到 350k（-O2 上界），7.0 对应 IPC 1.79→2.45（+37%） | M1 用本项目 RV64 GCC 编 CoreMark，先对齐 `cycles/iteration` = 142,857，再反解 `I` |
| 编译器 flags 差异重演 参考实现 的 5.1 vs 6.96 | 36% | 固定 toolchain + flags，写进 signoff 证据；禁止换 flags 提分 |
| 分支预测不足 | m 需 ≤4.6%–6.7%（b=0.2，P=12）；简单 GAg 在 CoreMark 上是 23% | 直接上 TAGE 类（≥4K entry）+ 1K 2-way BTB + RAS + 取指级快速目标；不要用 GAg/BIM 单级凑 |
| L1D miss 串行化 | 1–2% miss × 12 cycle ⇒ 7.5 → 6.1–6.9 | 非阻塞 LSU、≥8 outstanding、写合并 |
| 取指带宽 | fetch block ≥6 条/cycle 等价（24B/cycle） | 64B line + 每 cycle 至少 1 taken 分支预测 + uBTB |
| 误预测惩罚 | P 每多 3 cycle，允许的 m 收紧约 20%（表中 P=10→15 的变化） | 分支解析尽量前移；BJU 单周期完成误预测处理（OpenPif 就是"单周期完成分支预测错误处理"） |
| 厂商数字不可比 | 同核跨站点差 20–35%（§5.3 矛盾）；ascalon SPEC 有 18/21/22 三值 | 只用自己的 harness 对比自己；外部数字只做量级参考 |

