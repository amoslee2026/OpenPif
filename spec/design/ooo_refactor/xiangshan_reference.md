---
title: "XiangShan（昆明湖 V2R2）微架构参数取证表 — 6 宽 OoO 重构设计参考"
type: composite
purpose: architecture
status: draft
version: 0.1.0
created: "2026-11-18"
audience: llm
direction: output
tags: [reference, xiangshan, kunminghu, ooo, parameters, w9]
section_meta: []
related_docs:
  - ../../../plan/ongoing/w9_ooo_refactor.md
  - ../../../plan/ongoing/perf_12stage_to7p0.md
---

## 快速导航

| 我需要… | 章节 |
|---|---|
| 知道每个数字对应哪个版本/commit | §0 |
| 取指宽度、L1I、预取 | §1 |
| TAGE/SC/ITTAGE/RAS/BTB 容量 | §2 |
| 6 宽译码、换名、checkpoint 数 | §3 |
| 派发宽度、20 个 IQ 的深度与分类 | §4 |
| ALU/BRU/DIV/FPU/MEM 清单、分支解析 | §5 |
| PRF 项数、ROB、提交宽度 | §6 |
| L1D、MSHR、hit-under-miss | §7 |
| 13 级流水与 16 拍惩罚 | §8 |
| 哪些数字在来源之间互相矛盾 / 哪些查不到 | §9 |
| 本仓最终采纳的 6 宽参数 | §10 |

# XiangShan（昆明湖 V2R2）微架构参数取证表

本文件是 W9.0a 的交付物：为 `openpif_core_ooo`（6 宽 OoO）提供**可核对**的外部设计参考。
只记录结构与参数，**不含任何 XiangShan RTL 代码片段**，也不作为逐字移植的依据（WBS C3）。

## 0 取证口径

### 0.1 版本快照（所有数字只对下表快照成立）

| 标签 | 对象 | 快照 | 说明 |
|---|---|---|---|
| **XS-DOC** | 香山设计文档（昆明湖 V2R2） | `https://docs.xiangshan.cc/projects/design/zh-cn/latest/`；每页页眉标注「版本：V2R2 / 日期：2025-01-03 / commit：7d889d887f665295eec9cdb987e037e008f875a6」 | 正文来源。`xiangshan-doc.readthedocs.io` 首页现已改为门户页并链接到 `docs.xiangshan.cc`（2026-11-18 实测），两处同源；南湖文档在 `/zh-cn/nanhu/` |
| **XS-RTL** | XiangShan RTL @ 同一 commit | `https://github.com/OpenXiangShan/XiangShan/blob/7d889d887f665295eec9cdb987e037e008f875a6/…` | `Parameters.scala` / `top/Configs.scala` / `frontend/icache/ICache.scala`，是「默认值」的第一手来源 |
| **XS-HC24** | Hot Chips 2024 演讲（团队自述产品化参数） | `https://hc2024.hotchips.org/assets/program/conference/day2/29_HC2024.ChineseAcademy.XiangShan.Kaifan.final.pdf`，PDF 页 8/9/10/11/13 | 用于补齐文档未写的级数/惩罚/带宽；个别参数与 V2R2 RTL 有漂移（见 §9） |
| **XS-RTL-V3** | 上游 `kunminghu-v3` 分支（2026-11-17） | `9df386608e590e9d2e1e80d10ed5710de21f9d08`，`src/main/scala/xiangshan/Parameters.scala` | 仅用于说明「上游已越过 6 宽」（Decode/Rename=8），**不作为本仓目标** |
| **QY** | 本仓 | `rtl/common/openpif_params_pkg.sv`、`rtl/core/pkg/openpif_core_defs_pkg.sv`、`plan/ongoing/perf_12stage_to7p0.md` §2 | 现状基线 |

### 0.2 置信标记

- **VERIFIED**：在标注的 URL / 文件行**直接读到**该数字或该句。
- **INFERRED**：由两处以上一手信息推出，正文写出推法（不写推法即不标此级）。
- **UNKNOWN**：查过但一手来源未给出；另列于 §9.2，并附「已查来源清单」。

### 0.3 为什么以 V2R2 为准而不是 `kunminghu-v3`

`kunminghu-v3` 的默认值已经是 `DecodeWidth=8 / RenameWidth=8 / MaxUopSize=8`
（XS-RTL-V3 `Parameters.scala#L81-L86`）。本仓目标是 **6 宽**（WBS §0 的宽度账），
且 6 宽形态有完整文档 + 与文档同 commit 的 RTL 默认值，可逐条核对；8 宽形态只有代码、
无对应设计文档，取它会把目标直接抬成 8 宽，与 WBS §2 矛盾。故 **主表一律用 V2R2**，
V3 只在 §9.1 作为「漂移证据」出现。

---

## 1 取指（Frontend / IFU / L1I）

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| 预测块大小 | 每预测块 ≤ **32 B**，最多 **16 条**指令 | XS-DOC IFU「接受 FTQ 取指令请求」 | 每次 **16 B** 块（`rtl/core/openpif_core.sv:13` 头注：L1I 取 16B 块） | 2× | 32 B block（2 块/拍） | VERIFIED |
| 每拍取指块数 | V2R2：**1 块/拍**（mainPipe 单请求）；**V3：2-(pre)fetch/拍**（一拍可收含 2 个取指块的请求） | XS-DOC ICache「2-prefetch 请求的限制」前一段（明确写「V3 的 ICache 支持接收 2-(pre)fetch 请求」）；XS-DOC ICache 流水描述 | 单块请求 + `IF_IDLE/TLB/L1I/RESP` FSM，块环路 ~4 拍（`perf_12stage_to7p0.md` §2「L1I」行、§3） | 取指带宽 1 块/4 拍 vs 2 块/拍 | **2×32 B/拍**（WBS §2） | V2R2/V3 两条均 VERIFIED；「V2R2 是 1 块/拍」由 mainPipe 单请求推得 = INFERRED |
| RVC（压缩指令）处理 | 前端**预译码后展开为 32 bit**：F3 用 **16 个扩展器**并行扩展 16 条；预测块最多 16 条 | XS-DOC IFU「生成指令码和指令码扩展」 | 译码侧展开：`qy_uop_t.insn` 为 32 bit 展开码、`len=2/4`（`openpif_core_defs_pkg.sv:2108-2110`） | 位置不同（前端 vs 译码） | 前端展开，**2 条 16-bit 合 1 slot**（WBS §2） | VERIFIED |
| L1I 容量/路数/行 | **64 KB / 4 路 / 64 B 行 / 256 set** | XS-RTL `frontend/icache/ICache.scala#L44-L62`（`nSets=256, nWays=4, blockBytes=64`）；XS-DOC ICache「参数列表」同值；XS-HC24 p8「64KB 4-way ICache」 | **32 KB / 2 路 / 64 B / 256 set**（`openpif_params_pkg.sv:144,153,154`） | 容量 2×、路数 2× | **32 KB / 4 路**（WBS §2；容量保持 32 KB 以控面积） | VERIFIED |
| L1I MSHR | **4 fetch MSHR + 10 prefetch MSHR**（共 14，用途分离） | XS-DOC ICache「参数列表」：`NumFetchMshr=4`、`NumPrefetchMshr=10` | **4**（`openpif_params_pkg.sv:422 IFU_MSHR=4`；`rtl/cache/openpif_l1i.sv:15`） | 在飞行数 4 vs 14 | **8**（WBS §2；折中：demand 4 + 预取 4） | VERIFIED |
| WayLookup / 取指流水 | `WayLookupSize=32`；prefetchPipe 与 mainPipe 解耦，meta→data 串行读 | XS-DOC ICache「参数列表」+「从流水上看…」段 | 单 FSM 串行：TLB→L1I→RESP | 无 way 预测/无预取解耦 | 3 级取指流水 + way lookup（WBS §2） | VERIFIED |
| 取指级数与命名 | **FTQ + IF1/IF2/IF3**（另有 F0 发请求），RVC 在 IF2 扩展，IF3 做 BP 纠错并送 IBuffer | XS-HC24 p13「4-Stage Instruction Fetching」；XS-DOC IFU F0–F3+WB | 4 态 FSM（见上） | 无级间重叠 | F0–F2 三级（与 12 级方案 S1–S3 对齐） | 级数 VERIFIED；与 S1–S3 的映射 = INFERRED |
| 指令预取 | **Fetch-directed instruction prefetch**（BPU 驱动，写 FTQ 队列） | XS-HC24 p8；XS-DOC IFU/FTQ | 无前端定向预取（仅 `PREFETCH_CH=8` 参数，`openpif_params_pkg.sv:449`） | 缺机制 | fetch-directed（WBS §2「预取」未单列，按本行细化） | VERIFIED |
| 软件 `prefetch.i` | 每拍至多接收/处理 **1 条**，多余丢弃；优先级高于硬件预取 | XS-DOC ICache「prefetch.i」段 | 无（L1I 无软件预取口） | — | 不实现（CoreMark 不用） | VERIFIED |
| 循环缓冲 / loop buffer | `EnableLoop: Boolean = true`（默认开） | XS-RTL `Parameters.scala#L87` | **32 B** 循环加速缓存（`openpif_params_pkg.sv:318`） | 容量口径不同 | 保留 32 B（WBS §2「loop buffer/µop cache」只作可选） | 开关 VERIFIED；**容量 UNKNOWN**（见 §9.2） |
| µop cache | **无公开的 µop cache**（前端只有 FTQ + IBuffer 48 项；`EnableLoop` 的 loop buffer 是独立结构） | XS-RTL `Parameters.scala#L147 (IBufSize=48)`、`#L157 (FtqSize=64)`、`#L87`；XS-DOC 前端目录（无 µop cache 页）；XS-HC24 p8–p13 | 无（`LOOP_BUF_BYTES=32` 仅 loop buffer） | — | **不实现 µop cache**（WBS 只列为可选） | 结构清单 VERIFIED（IBuf/FTQ 数字）；「XiangShan 无 µop cache」= INFERRED（文档目录无该结构，非官方否定声明） |

---

## 2 BPU（分支预测）

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| 预测级数 / 带宽 | **3 级**：BP1=uBTB、BP2=BTB&TAGE、BP3=ITTAGE&SC&RAS；**2 次预测/拍** | XS-HC24 p13；XS-DOC BPU「子模块列表」（S1 组 / S3 组） | 组首单次查询（`perf_12stage_to7p0.md` §2「BPU」行） | 1 次/拍、仅组首 | **每拍 2 组 + 组内逐条**（WBS §2） | VERIFIED |
| uBTB（µBTB） | **256 项** | XS-RTL `Parameters.scala#L98 (UbtbSize=256)`；XS-HC24 p8「256-entry µBTB」 | 无独立 uBTB（`openpif_params_pkg.sv` 无 uBTB 参数；L0BTB 仅 CSR 位） | 缺 L0 级 | **512**（WBS §2；比参考大一档，成本低） | VERIFIED（两处一致）；XS-DOC ubtb 页写 `NumEntries=32`，见 §9 |
| 主 BTB（mBTB/FTB） | **2048 项 / 4 路** | XS-RTL `Parameters.scala#L99-L100 (FtbSize=2048, FtbWays=4)`；XS-HC24 p8「2K-entry BTB」 | **1024 项 / 2 路**（`openpif_params_pkg.sv:302-303`） | 2× 容量、2× 相联 | **2048**（WBS §2） | VERIFIED；XS-DOC mbtb 页 8192 条目见 §9 |
| TAGE 方向预测 | **4 张表 × 4096 set**，tag 8 bit，历史长 **8/13/32/119**（合计 16K 项） | XS-RTL `Parameters.scala#L106-L110`；XS-HC24 p8「16K TAGE-SC direction predictor」 | **无 TAGE**；BHT 64 Kb BI-MODE（1024×64 + 128×16，`openpif_params_pkg.sv:309-313`） | 结构代差 | **4–6 表 + SC**（WBS §2） | VERIFIED |
| SC（统计校正器） | **4 张表 × 512 行**，6 bit 计数器，历史长 **0/4/10/16** | XS-RTL `Parameters.scala#L119-L122` | 无 | — | 随 TAGE 引入 | VERIFIED |
| ITTAGE（间接跳转） | **5 张表**：256/256/512/512/512 set，tag 9 bit，历史长 **4/8/13/16/32**（合计 2K 项） | XS-RTL `Parameters.scala#L112-L117`；XS-HC24 p8「2K ITTAGE」 | IBP 256×23（`openpif_params_pkg.sv:315-316`），结构不同（非 TAGE 形态） | 精度代差 | **ITTAGE-lite**（WBS §2） | VERIFIED |
| RAS | 体系结构 **16** 层 + 推测 **32** 层 | XS-RTL `Parameters.scala#L102-L103 (RasSize=16, RasSpecSize=32)` | **12** 层（`openpif_params_pkg.sv:317`） | 12 vs 16+32 | **32**（WBS §2） | 两个 deploy 值 VERIFIED；与 HC「48-entry」的关系 = INFERRED（16+32=48，见 §9） |
| 分支历史长度 | `HistoryLength = max(表历史) + numBr×FtqSize + 9 = 119 + 2×64 + 9 = 256` | XS-RTL `Parameters.scala#L394`（`numBr=2` @L123，`FtqSize=64` @L157） | 无全局历史寄存器（BHT 只用 PC/组信息） | 缺 TAGE 索引历史 | ≥256 bit（TAGE 4 表时） | VERIFIED（算术复核 119+128+9=256） |
| FTQ 深度 | **64** 项 | XS-RTL `Parameters.scala#L157` | 取指组队列深度未单列（组队列在 core 内） | — | 32–64（≥2 块/拍 × 16 拍） | VERIFIED |
| 方向误预测率（dir_bad） | 未公开数字（HC/文档只给 16 拍惩罚） | 已查 XS-HC24 p13、XS-DOC BPU 全页、HPCA25 tutorial 摘要 | 目标 ≤4%（WBS §2），现网未测 | — | **≤4%**（WBS 值，非 XiangShan 实测） | **UNKNOWN**（XiangShan 侧无数字） |
| 取指目标地址宽度 | 目标只存低位（`TargetWidth` 20/22 bit），预测时与取指块高位拼接 | XS-DOC BPU「目标地址修正」段；mBTB 参数 `TargetWidth=20` | 目标为完整 64 bit 比较 | 面积/时序差异 | 存低位 + 进位修正（可选） | VERIFIED（机制）/ 本仓不强制 |

---

## 3 译码 / 换名 / checkpoint

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| 译码宽度 | **6 条标量/拍**（实例化 6 个 DecodeUnit）；同拍最多 **1 条向量**指令（向量可拆 >6 uop、跨拍） | XS-DOC decode「支持同一拍内对 6 条标量指令同时进行译码」「译码通过例化 6 个 DecodeUnit」 | **4**（`openpif_core_defs_pkg.sv:2044 DECODE_W=4`） | 4 vs 6 | **6**（WBS §2） | VERIFIED |
| 译码延迟 | 标量 **1 拍**；向量 **2 拍**（复杂译码器前暂存一拍） | XS-HC24 p13「1-cycle decode / 2-cycle vector inst. decode」；XS-DOC decode 同上 | 1 拍 | 一致 | 1 拍 | VERIFIED |
| 压缩指令占位 | 前端已展开为 32 bit，译码只看 32 bit；ROB 允许把最多 **6 个 µop** 压进 **1 个 entry** | XS-HC24 p9「Support compression (up to 6-μop/entry)」；XS-DOC decode `canRobCompress` | 每条指令 1 个 ROB 项（`qy_uop_t` = 1 指令）；展开在译码 | 无 ROB 压缩 | 2×16-bit 合 1 slot；ROB 压缩**可选** | VERIFIED（XS 侧）/ 本仓采纳 = WBS §2 |
| 单指令最大 µop 数 | `MaxUopSize=65` | XS-RTL `Parameters.scala#L154` | 1（向量拆分在 VU 内，不进后端） | — | 1（标量核） | VERIFIED |
| 换名宽度 | **6** | XS-RTL `Parameters.scala#L150 (RenameWidth=6)` | **4**（`DECODE_W=4`；`openpif_rat` 4 宽分配） | 4 vs 6 | **6**（WBS §2） | VERIFIED |
| 换名表端口 | 读 **12 int / 18 fp / 30 vec**；写 **6 / 6 / 6** | XS-DOC rename「RenameTableWrapper 共有 12 个整数寄存器读端口…」（并见「6 个…写端口」段） | RAT 按 4 宽 × 组内程序序；PRF 28 读口 / 9 写口（`rtl/core/openpif_prf.sv:43,68`） | 读口 12 vs 8（2×4） | 12 读（6 宽 × 2 源） | VERIFIED（XS）/ 本仓为 VERIFIED 代码事实 |
| checkpoint（重命名快照） | **4 份**；分布在 RenameTable（4 份 spec_table）、FreeList（4 份 headPtr）、ROB（8 个 robidx/快照）、RAB 等 | XS-RTL `Parameters.scala#L156 (RenameSnapshotNum=4)`；XS-DOC rename「模块内部还有 4 份推测重命名表快照」+「SnapshotGenerator」段；XS-DOC Rob「保存的 robidx… +0…+7，共 8 个」 | **0 快照**：靠 ROB 反向走查回滚（`openpif_rat.sv` 头注「每拍一条 RAT[rd]=old_ptag，由 openpif_rob 反向走查」） | 缺快速恢复 | **6 个 checkpoint**（WBS §2；比参考多 2，为 6 宽冲刷留余量） | VERIFIED |
| Rename Buffer（RAB） | **256** 项，commit/walk **6 项/拍** | XS-RTL `Parameters.scala#L179 (RabSize=256)`、`#L153 (RabCommitWidth=6)`；XS-DOC Rob「RAB 支持每周期至多 commit/walk 6 个 entry」 | 无 RAB；用提交镜像区 MIR（`openpif_rat.sv` 头注、`openpif_prf` MIR_PTAG） | 缺「提交-换名」解耦 | **不引入**（成本高、CoreMark 收益低；以 checkpoint 替代） | VERIFIED |
| Move elimination | 支持（整数） | XS-HC24 p9「Move elimination」；XS-DOC rename「支持整数 Move 指令消除」 | 无 | — | **可选**（不列入 7.0 关键路径） | VERIFIED |
| 指令融合 | 支持（Instruction fusion） | XS-HC24 p9 | 无 | — | 不做（与 6 宽目标无冲突） | VERIFIED |

---

## 4 派发与发射队列

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| 派发宽度 | **6 µop/拍**（rename→IQ；全部派完才拉高 `toRenameAllFire`） | XS-DOC Dispatch「Dispatch 模块在每个时钟周期会将经过 rename 之后的至多 6 个 uop 分派给各个 IQ」 | **4**（`DECODE_W=4`；top 实际仅 `u_iq_alu0`、`u_iq_lsu` 两队列，`OOO=0`，`rtl/core/openpif_core.sv:8567,8615`） | 4 vs 6，且队列未按端口分类 | **6 宽入 IQ**（WBS §2） | VERIFIED |
| IQ 总数与分类 | **20 个 issue block**：int 4、fp 5、vec 3、mem 8；按 ExeUnit 分组，不是单一全局 IQ | XS-RTL `Parameters.scala#L398-L500`（`intSchdParams/fpSchdParams/vfSchdParams/memSchdParams`） | 2 个队列（alu0/lsu），`OOO=1'b0` 严格最老（`openpif_core.sv:8567,8615`） | 2 vs 20 | 按端口类 4–6 个（WBS §2「按端口类分队列」） | VERIFIED（XS 侧） |
| int IQ | **4 × 24 项**，每个 IQ 每拍 **2 入队**（`numEnq=2`），`numComp=16` | XS-RTL `Parameters.scala#L404-L420`（`IssueQueueSize=24` @L181，`IssueQueueCompEntrySize=16` @L182） | 参数包给了分类深度 `IQ_INT=32 / IQ_MUL=12 / IQ_DIV=8 / IQ_BRU=16`（`openpif_core_defs_pkg.sv:2063-2066`），但 top 只用 `IQ_DEPTH=32` ×2 | 深度/分类未落地 | 4 × 32（4 ALU 各一队） | VERIFIED（XS）/ 本仓参数 VERIFIED |
| fp IQ | **5 × 18 项**，2 入队/拍 | XS-RTL `Parameters.scala#L427-L445` | `IQ_FALU=12 / IQ_FMA=12 / IQ_FDIV=8`（未例化） | — | 1 × 16（CoreMark 不用 FP） | VERIFIED |
| vec IQ | **16 / 16 / 10 项**，2 入队/拍 | XS-RTL `Parameters.scala#L452-L468` | `VEC_PIPE_NUM=1`（`openpif_params_pkg.sv:448`） | — | 1 × 16（保持现矢量能力） | VERIFIED |
| mem IQ | **8 × 16 项**，每 IQ **1 入队/拍**（`numEnq=1`）：STA0/1、LDU0/1/2、VLSU0/1、STD0/1 | XS-RTL `Parameters.scala#L474-L499` | `IQ_LSU=12` × 2 lane（`openpif_core_defs_pkg.sv:2070`） | 队列按单元拆分 vs 按 lane | 2 个 mem IQ（ld/st 各一）× 24 | VERIFIED |
| 发射选择 / 唤醒 | 3 级发射：**Issue → RR（读寄存器堆）→ Bypass**；BusyTable + 推测唤醒 + RegCache | XS-HC24 p13「3-Stage Issuing」；XS-DOC Dispatch「BusyTable」段（整数 6 发射需 **12 个读口**，浮点/向量 18 个） | 1 拍读 PRF（`openpif_prf.sv:68` 28 个读口，组合读）；严格最老；无唤醒 | 无乱序选择/唤醒 | 年龄戳 + 依赖位 + 每 lane 独立 ready 选择（WBS §2） | VERIFIED（XS 侧） |
| 派发阻塞语义 | 按顺序阻塞（一条被阻塞，其后同组全部阻塞） | XS-DOC Dispatch | 同（组式放行） | 一致 | 保留 | VERIFIED |

---

## 5 执行单元与分支解析

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| 整数执行单元 | **8 个 ExeUnit**：ALU0/ALU1（Alu+Mul+Bku）、ALU2/ALU3（Alu）、BJU0/BJU1/BJU2（Brh+Jmp）、BJU3（Csr+Fence+Div） | XS-RTL `Parameters.scala#L398-L420`；XS-DOC ExuBlock「intExuBlock 中包含了 8 个 ExeUnit」 | 4 个发射槽：1 主执行 + 3 旁路 ALU（`ISSUE_LANES=4`，`openpif_core.sv:1447`）；分支在 ALU 内比较 | 单 ALU 主流水 vs 4 ALU + 4 BJU | **4 ALU（含分支）+ 1 MUL/DIV**（WBS §2） | VERIFIED |
| ALU / 乘法 | **4 ALU**，其中 **2 个带 3 级乘法器** | XS-HC24 p10；XS-RTL 同上（只有 ALU0/ALU1 挂 `MulCfg`） | 1 个 1 拍 64×64 乘法（`openpif_exu_mul`，`openpif_core.sv:27` 头注） | 乘发带宽 1 vs 2 | 2 个 ALU 带乘法（CoreMark 乘法密度低） | VERIFIED |
| 分支单元 | **3 个 BRU**（BJU0–BJU2）负责分支解析；BJU3 只做 CSR/Fence/Div | XS-HC24 p10「3 BRU for branch resolution」；XS-RTL 同上 | 无独立 BRU，条件分支在 EX 的 ALU 比较 | 无专用 BRU/专用读口 | **专用 BRU + 专用 PRF 读口，ISS+1 出方向**（WBS §2） | VERIFIED |
| 除法器 | **1 个 SRT radix-16** 除法器 | XS-HC24 p10；XS-RTL BJU3 挂 `DivCfg` | 恢复余数法，64 拍 + done，**阻塞 EX**（`openpif_exu_div`，`openpif_core.sv:28` 头注） | 阻塞 vs 计分板 | **1 MUL/DIV 单元 + 计分板（不冻前端）** | VERIFIED（XS）/ 本仓状态 VERIFIED |
| 浮点单元 | **4 个 FPU（FALU+FMAC）+ 2 个 FP Div**；FADD/FMUL 3 拍、FMA 5 拍、SRT-16 div/sqrt | XS-HC24 p10、p13；XS-RTL `Parameters.scala#L427-L445`（FEX0–FEX3 + FEX4/FEX5 各一 Fdiv） | 1 FALU / 1 FMAU / 1 FDSU，**全部阻塞 EX**（头注「FALU 3 / FMAU 4 / FDSU 8+」） | 宽度 4+2 vs 1+1+1 | **1 FALU + 1 FMA + 1 FDIV**（CoreMark 不含 FP，不加宽） | VERIFIED（XS）；注：XS-DOC ExuBlock 正文写「fpExuBlock 5 个 ExeUnit」，与 RTL 的 6 个冲突，见 §9 |
| 向量单元 | **4 VPU + 1 向量除法** | XS-HC24 p10；XS-RTL `Parameters.scala#L452-L468` | 1 条 VU（阻塞） | — | 保持 1 条 | VERIFIED |
| 访存执行单元 | **LDU0/1/2（3 条 load）+ STA0/1（2 条 store 地址）+ STD0/1（2 条 store 数据）**，另有 VLSU0/1 | XS-RTL `Parameters.scala#L474-L499`；XS-DOC LSU「LoadUnit 3 × 8B/16B；StoreUnit 2 × 8B/16B；StoreExeUnit 2」 | **2 条 load 流水**（`LD_PIPE_NUM=2`，`openpif_params_pkg.sv:447`），store 走单通路 | 2 vs 3 load；1 vs 2 store | **2 MEM 口（2 ld + 2 st 能力）**（WBS §2） | VERIFIED |
| 每拍 load/store 数 | **3 load + 2 store** 流水 | XS-HC24 p11；XS-DOC DCache「实现的 Load 流水线有三条，可以并行处理三个 load 请求」 | ≤1 load/拍、1 store/拍（单 outstanding FSM，`perf_12stage_to7p0.md` §2 LSU 行） | 1/1 vs 3/2 | **2 load/拍 + 2 store/拍**（WBS §2） | VERIFIED |
| 分支解析时机 | 在 BJU（整数执行）完成；**误预测惩罚 16 拍** | 惩罚：XS-HC24 p13「16 cycles branch misprediction penalty」；单元：XS-HC24 p10 + RTL BJU 配置 | 条件分支在 EX 拍比较；无 BPU 时顺序取指（`openpif_core.sv:10` 头注「无分支预测」） | 惩罚无法直接比（现核无预测） | **ISS+1 出方向**，惩罚目标 ≤8 拍（WBS §2） | 惩罚 VERIFIED；「解析级 = BJU 执行级」= INFERRED（文档未给精确级号，见 §9.2） |
| L1 命中 load-use 延迟 | **best case 3 拍** | XS-HC24 p13 | 命中响应比请求晚 1 拍（`perf_12stage_to7p0.md` §2「L1D 命中响应滞后 1 拍」） | 本仓更短 | 3 级 L1D 流水后按 3 拍记账 | VERIFIED |
| 多拍单元处理 | 非阻塞：写回按 ptag，div/FPU 结果经写回总线 | XS-DOC ExuBlock/DataPath；XS-HC24 p13 | DIV/FPU/VU 阻塞 EX（`perf_12stage_to7p0.md` §2「多拍单元」行） | 阻塞是第二大停顿源 | 全部改队列/计分板 | XS 侧 INFERRED（文档未单列「非阻塞」原句）/ 本仓 VERIFIED |

---

## 6 物理寄存器堆 / ROB / 提交

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| 整数 PRF | **224 项** | XS-RTL `Parameters.scala#L192-L196 (intPreg.numEntries=224)`；XS-HC24 p9「224-entry Int regfile」 | **96 项**（ptag 1..96；`openpif_ptag_int`，`openpif_core_defs_pkg.sv:2082-2084`） | 96 vs 224 | **192**（WBS §2；CoreMark 窗口需求低于 SPEC，192 足够） | VERIFIED |
| 浮点 PRF | **192 项** | XS-RTL `Parameters.scala#L197-L201`；XS-HC24 p9 | **64 项**（ptag 97..160） | — | 64（不变；CoreMark 不含 FP） | VERIFIED |
| 向量 PRF | **128 项**（另有 V0 22 / Vl 32） | XS-RTL `Parameters.scala#L202-L216`；XS-HC24 p9「128-entry Vec regfile」 | 无（`RC_VEC` 只保留编码域，`openpif_core_defs_pkg.sv:2074-2080`） | — | 保持编码域，不加实体 | VERIFIED |
| PRF 读写口 | RTL 未给固定值（`numRead/numWrite=None`，按发射宽度推导）；重命名表侧 int 12 读 / 6 写 | XS-RTL `Parameters.scala#L192-L196`（`numRead=None`）；XS-DOC rename 端口段 | **28 读 / 9 写**（`openpif_prf.sv:43,68`） | 读口 28 vs 12（本仓更宽） | **14+ 读**（WBS §2；6 宽 × 2 源 + 2 直读） | 本仓 VERIFIED；XS 精确 PRF 口数 **UNKNOWN**（见 §9.2） |
| ROB 深度 | **160 项** | XS-RTL `Parameters.scala#L178 (RobSize=160)`；XS-DOC Rob「项数为 160」；XS-HC24 p9「160 entry ROB」 | **128**（`openpif_core_defs_pkg.sv:2046`） | 128 vs 160 | **192**（WBS §2；比参考大 32，给 6 宽 × 11 拍惩罚留窗口） | VERIFIED |
| 提交宽度 | **8 项/拍**（`CommitWidth=8, RobCommitWidth=8`；Rob 按 8 bank 读、两行 16 项里选一行提交） | XS-RTL `Parameters.scala#L151-L152`；XS-HC24 p9「8-entry retire/cycle」；XS-DOC Rob「Rob支持每周期至多 commit/walk 8 个 entry」 | **3 条/拍**（`RETIRE_MAX=3`，窗 4；`openpif_core_defs_pkg.sv:2048-2056`） | 3 vs 8 | **4–6 宽提交**（WBS §2；提交带宽需 ≥2.66 条/拍） | VERIFIED |
| ROB 入队宽度 | 至多 **6 条/拍**（Dispatch 一次 6 条） | XS-DOC Rob「最多发送 6 条」 | 4（`DECODE_W`） | 4 vs 6 | 6 | VERIFIED |
| 精确异常 | ROB head 判定；异常/中断先 flush 再 redirect | XS-DOC Rob「Rob 异常处理/中断处理」段 | ROB head + 串行动作（`openpif_ser`） | 结构一致 | 保留（head 精确异常） | VERIFIED |
| 重命名与提交解耦 | RAB 256 项桥接「提交」与「换名表更新」 | XS-HC24 p9「256 entry Rename Buffer」 | 无（提交时直接释放 old_ptag + MIR 镜像） | — | 不引入（见 §3） | VERIFIED |

---

## 7 L1D / LSQ / 访存并行

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| L1D 容量/路数/set | **64 KB / 4 路 / 256 set / 每 set 8 bank**（V2R2 RTL+文档）；HC 演讲写 **8 路** | XS-DOC DCache「设计规格」：`64KB，4way…256组，每组8bank`；XS-RTL `top/Configs.scala#L415-L418 (WithNKBL1D(64, ways=4))`；XS-HC24 p11「64KB 8-way VIPT」 | **32 KB / 2 路 / 64 B / 256 set**（`openpif_params_pkg.sv:147-154`，默认 32K 档） | 容量 2×、路数 2× | **32 KB / 4 路**（WBS §2） | 4-way 两处 VERIFIED；8-way 演讲 VERIFIED；冲突见 §9 |
| 数据/标签接口 | 读 **3×128 bit** 流水、写 **1×512 bit**；VIPT，tag+每 bank SEC-DED | XS-DOC DCache「设计规格」 | 单端口、1 请求/拍 | 带宽 3×128 vs 64 | 3 级流水 + 2 load/拍（WBS §2） | VERIFIED |
| L1D MSHR | **16** 项 MissEntry，支持同块合并 | XS-DOC DCache「MissQueue…包含 16 项 Miss Entry」；XS-RTL `Parameters.scala#L345 (nMissEntries=16)` | **8**（`MSHR_NUM=8`，`openpif_params_pkg.sv:421`） | 8 vs 16 | **8–16**（WBS 未定死；按 2 load/拍取 16） | VERIFIED |
| Probe/Release/预取表项 | **8 / 18 / 6** | XS-RTL `Parameters.scala#L346-L348` | 无 probe 队列；WBUF **8**（`WBUF_DEPTH=8`，L444） | 写回缓冲 8 vs 18 | **WBUF 32**（WBS §2） | VERIFIED |
| Store Buffer | **16 × 64 B** | XS-DOC LSU「参数配置」表：`StoreBuffer 16 x 64B` | SQ 16（core pkg `SQ_DEPTH=16`） / 32（params pkg `SQ_DEPTH=32`，两处不一致） | 16 vs 16×64B 结构 | **STQ 32**（WBS §2） | VERIFIED（XS）；本仓两处值 VERIFIED，冲突见 §9 |
| 在飞 load / store | **72 load / 64 store** | XS-HC24 p11；XS-DOC LSU 参数表（LoadQueue 72、StoreQueue 56） | **LQ 32 / SQ 16**（`openpif_params_pkg.sv:445-446`；core `SQ_DEPTH=16`） | 2× 以上差距 | **LDQ 48 / STQ 32**（WBS §2；小于参考，按 CoreMark 足迹） | VERIFIED |
| miss 期命中可服务（hit-under-miss） | **是**：LoadPipe 中 req1 在 s1 判 miss、s2 向 MissQueue 申请 MSHR 并返回 miss 响应；**req2/req3 在其后照常命中并返回数据** | XS-DOC LoadPipe「所示，req1 第一拍…第二拍进行 tag 比较判断 miss；第三拍…lsu_resp_miss 拉高…req2 和 req3 紧接着 req1 发出…第二拍发现命中…第三拍获得 data」 | **否**：LSU 单 outstanding FSM，`o_done` 才完成；L1D 同一时刻只允许 1 笔读事务在飞（`rtl/cache/openpif_l1d.sv:50`；`perf_12stage_to7p0.md` §2 LSU 行） | 缺 hit-under-miss | **是**（WBS §2） | VERIFIED |
| load 流水级 | **4 级**：s0 读 tag/meta → s1 比较 + 读 data → s2 响应/miss → s3 ECC/PLRU | XS-DOC LoadPipe「Stage 0/1/2」+ 时序段 | 命中响应滞后 1 拍（约 2 级） | 2 vs 4 | **3 级**（WBS §2） | VERIFIED |
| 数据预取 | 复合预取：**Stream / Stride / SMS / BOP / Temporal** | XS-HC24 p11「Composite prefetcher」 | stride 预取，8 通道（`PREFETCH_CH=8`，L449；`PREFETCH_STRIDE_MAX=32`） | 无 SMS/BOP | stride + stream（不发散到 SMS/BOP） | VERIFIED |
| way predictor | HC 演讲称有（功耗优化）；V2R2 LSU 参数表写 **Off** | XS-HC24 p11；XS-DOC LSU 参数表「DCache Way Predictor: Off」 | 无 | — | **不采纳**（先保时序与面积） | 冲突，见 §9 |
| L2 | 私有 L2 8 路、最大 1 MB、64+ OT；L3 16 路 16 MB | XS-HC24 p12 | **256 KB / 16 路**（`openpif_params_pkg.sv:182-184`；`L2_OST=1` 默认，可打满 8 路并发） | — | **不改**（WBS：沿用现 L2/AXI 契约） | VERIFIED |

---

## 8 流水线级数与惩罚（汇总）

下图把 §1–§7 的参考值压成一条流水线，便于蓝图对齐（只画结构，不含任何 RTL）：

```mermaid
flowchart LR
  subgraph REF["XiangShan 昆明湖 V2R2（参考）"]
    BP["BP1 uBTB<br/>BP2 BTB+TAGE<br/>BP3 ITTAGE/SC/RAS<br/>2 预测/拍"]
    IF["IF1 I$ access<br/>IF2 RVC expand(<=16)<br/>IF3 BP check<br/>FTQ 64"]
    DE["Decode 6<br/>1 cycle"]
    RN["Rename 6<br/>4 checkpoint<br/>RAB 256"]
    DP["Dispatch 6"]
    IQ["int 4x24 / fp 5x18<br/>vec 16/16/10 / mem 8x16"]
    IS["Issue -> RR -> Bypass<br/>3 stages"]
    EX["4 ALU(2 with mul) / 3 BRU / 1 DIV<br/>3 LDU / 2 STA / 2 STD<br/>4 FPU + 2 FDIV"]
    RO["ROB 160<br/>commit 8/cycle<br/>13 stages, mispredict 16 cyc"]
    BP-->IF-->DE-->RN-->DP-->IQ-->IS-->EX-->RO
  end
```

| 项 | XiangShan 取值 | 出处 | 本仓现状（QY） | 差距 | 本仓建议采纳 | 置信 |
|---|---|---|---|---|---|---|
| 总级数 | **13 级** | XS-HC24 p13「13 stages pipeline」 | 现核为单发射/顺序执行（`openpif_core.sv:5-7` 头注），未做深度化流水；`perf_12stage_to7p0.md` §1 以 **12 级**为目标 | 12 vs 13 | **10–12 级**（WBS 未锁死；「12 级」是时序使能项，不计分） | XS VERIFIED；本仓目标 VERIFIED 于 perf 文档 |
| 前端 | FTQ + IF1/IF2/IF3（4 级取指，含发请求） | XS-HC24 p13 | IF FSM 4 状态 | — | S1–S3（IF1–IF3） | XS VERIFIED / 映射 INFERRED |
| 译码 | 1 级（向量 2 级） | XS-HC24 p13 | 1 级 | 一致 | 1 级 | VERIFIED |
| 发射 | **3 级**：Issue → RR → Bypass | XS-HC24 p13 | 1 拍 RF 读 + 旁路 | 少 2 级 | 3 级（S8–S10） | VERIFIED |
| 分支误预测惩罚 | **16 拍** | XS-HC24 p13 | 无预测（顺序取指），每次分支重定向约 2–3 拍 | 不可直接比 | **≤8 拍**（专用读口 + S8 比较） | VERIFIED |
| 分支解析级 | BJU 执行级（精确级号未公开） | XS-HC24 p10（3 BRU）；文档未标级号 | EX 级比较 | — | ISS+1（WBS §2） | 单元 VERIFIED / 级号 **UNKNOWN**（§9.2） |
| 每拍预测次数 | **2** | XS-HC24 p13 | 1（组首） | 2× | 2 | VERIFIED |
| L1 命中 load-use | **3 拍** | XS-HC24 p13 | ~2 拍 | 本仓更短 | 按 3 拍记账 | VERIFIED |

---

## 9 一手来源之间的漂移、UNKNOWN 与已查来源

### 9.1 已确认的版本/口径漂移（**不要**把其中任一数字当成「XiangShan 的确定值」）

| 项 | 说法 A | 说法 B | 处理 |
|---|---|---|---|
| L1D 相联度 | **4 路**：XS-DOC DCache 设计规格；XS-RTL `Configs.scala#L418 WithNKBL1D(64, ways=4)` | **8 路**：XS-HC24 p11 | 本仓按 **4 路**（与 RTL 默认一致）；演讲值视为早期/可选配置 |
| 主 BTB 项数 | **2048**：XS-RTL `FtbSize=2048`；XS-HC24「2K-entry」 | **8192 条目**：XS-DOC mbtb 参数表 `NumEntries=8192`（`Size(set,way,align,internal)=256*4*2*4`） | 两者计数口径不同（mbtb 按 32B half-align region × internal bank 计）。本仓目标取 **2048**（与 RTL 默认、HC 一致） |
| uBTB 项数 | **256**：XS-RTL `UbtbSize=256`；XS-HC24「256-entry」 | **32**：XS-DOC ubtb 参数表 `NumEntries=32` | 无法用第三处裁决 → uBTB 行标 VERIFIED（A 两处一致），冲突记此处；本仓取 **512**（WBS，独立目标） |
| RAS 深度 | **16 体系结构 + 32 推测**：XS-RTL `RasSize/RasSpecSize` | **48 项**：XS-HC24 p8 | 16+32=48 可对齐，但「48 = 两者之和」是 **INFERRED**，不是原文 |
| Store Queue | **64**：XS-RTL `Parameters.scala#L174 StoreQueueSize=64` | **56**：XS-DOC LSU 参数表 | 文档与 RTL 默认不同；本仓目标 32（WBS），不受影响 |
| Load Queue RAW / Uncache | **64 / 20**：XS-RTL `Parameters.scala#L169,L172` | **32 / 4**：XS-DOC LSU 参数表 | 同上；本仓目标 LDQ 48 独立定 |
| 浮点 ExeUnit 数 | **6**：XS-RTL `Parameters.scala`（FEX0–FEX3 + FEX4/FEX5 两个 Fdiv） | **5**：XS-DOC ExuBlock「fpExuBlock 中包含了 5 个 ExeUnit」 | 本仓不跟随（只 1 FALU/1 FMA/1 FDIV），不构成设计输入 |
| 宽度 | **6 宽**：V2R2 全部文档 + RTL 默认 | **8 宽**：`kunminghu-v3@9df38660` `DecodeWidth=8 / RenameWidth=8 / MaxUopSize=8` | 本仓按 **6 宽**（WBS 契约）；8 宽是上游 2026 年后的新形态，不作为本次目标 |
| L1D way predictor | **有**：XS-HC24 p11 | **Off**：XS-DOC LSU 参数表 | 本仓不实现 |

### 9.2 UNKNOWN 清单（含「查了什么」）

| # | 问题 | 已查来源 | 结论 |
|---|---|---|---|
| U1 | uBTB 到底是 32 还是 256 项 | XS-DOC `frontend/BPU/ubtb` 参数表；XS-RTL `Parameters.scala#L98`；XS-HC24 p8；XS-RTL-V3 同名参数 | 两处 256、一处 32；无第三处可裁决 → **UNKNOWN**（本仓不受影响，取 WBS 512） |
| U2 | 主 BTB 的「项」计数口径（region entry vs branch entry） | XS-DOC mbtb 参数表/索引段；XS-RTL `FtbSize/FtbWays`；HC p8 | 文档 8192 与 RTL 2048 口径不同且文档未给换算 → **UNKNOWN**；设计取 2048 |
| U3 | 分支解析的精确流水级编号 | XS-HC24 p10/p13；XS-DOC ExuBlock/ExuUnit/IntFunctionUnit 全页；XS-DOC Rob/DataPath 页 | 只知「BJU 解析 + 16 拍惩罚」，无级号 → **UNKNOWN**（本仓按 ISS+1 设计） |
| U4 | XiangShan 实测 `dir_bad` / 误预测率 | XS-HC24 全篇；XS-DOC BPU 全页；HPCA25 tutorial 摘要；RISC-V Summit Europe 2025 摘要 | 无公开数字 → **UNKNOWN**；本仓目标 ≤4% 来自 WBS，不是参考值 |
| U5 | 循环缓冲（loop buffer）容量 | XS-RTL `Parameters.scala#L87 EnableLoop=true`；XS-DOC 前端目录（无 loop buffer 页）；HC 演讲 | 只有开关，无容量 → **UNKNOWN** |
| U6 | 整数/浮点 PRF 的精确读口数 | XS-RTL `Parameters.scala#L192-L216`（`numRead=None`）；XS-DOC rename 页（只给重命名表端口） | RTL 让代码自动推导，文档未列 → **UNKNOWN** |
| U7 | Move elimination / 指令融合的具体规则与收益 | XS-HC24 p9；XS-DOC rename「Move Elimination」段 | 只有「支持」结论，无规则/收益数字 → 本仓标「可选，不做」 |

**已查来源清单（U1–U7 均已打开对应页面/文件核对）**：
1. `https://docs.xiangshan.cc/projects/design/zh-cn/latest/` 及子页：`frontend/IFU/`、`frontend/FTQ/`、`frontend/BPU/`、`frontend/BPU/ubtb/`、`frontend/BPU/mbtb/`、`frontend/BPU/tage/`、`frontend/BPU/sc/`、`frontend/BPU/ittage/`、`frontend/BPU/ras/`、`frontend/ICache/`、`frontend/ICache/MissUnit/`、`backend/CtrlBlock/{decode,Rename,Dispatch,Rob}/`、`backend/Schedule_And_Issue/{IssueQueue,Scheduler}/`、`backend/ExuBlock/ExuBlock/`、`backend/FunctionUnit/IntFunctionUnit/`、`memblock/LSU/`、`memblock/LSU/LSQ/`、`memblock/DCache/`、`memblock/DCache/{MissQueue,LoadPipe}/`。
2. `https://xiangshan-doc.readthedocs.io/zh-cn/latest/`（门户页，实测已指向上面站点）。
3. `https://docs.xiangshan.cc/projects/design/zh-cn/nanhu/backend/rename`（南湖：定点 PRF 默认 192、浮点 160，用于对照代际差异）。
4. GitHub @ `7d889d887f665295eec9cdb987e037e008f875a6`：`src/main/scala/xiangshan/Parameters.scala`、`src/main/scala/top/Configs.scala`、`src/main/scala/xiangshan/frontend/icache/ICache.scala`。
5. GitHub @ `9df386608e590e9d2e1e80d10ed5710de21f9d08`（`kunminghu-v3`）：`src/main/scala/xiangshan/Parameters.scala`。
6. `https://hc2024.hotchips.org/assets/program/conference/day2/29_HC2024.ChineseAcademy.XiangShan.Kaifan.final.pdf`（PDF 页 8/9/10/11/13，`pdftotext` 逐页核对）。
7. `https://tutorial.xiangshan.cc/hpca25/slides/20250302-HPCA25-2-Microarchitecture.pdf`（与 HC 同组数字）。
8. `https://riscv-europe.org/summit/2025/media/proceedings/2025-05-13-RISC-V-Summit-Europe-P2.1.06-TANG-abstract.pdf`（Kunminghu V2 摘要，无微观参数）。

> 说明：第 6/7 项只取「团队公开演讲」口径；凡是与 V2R2 RTL/文档冲突处已在 §9.1 显式标出，未用演讲值覆盖 RTL 值。

---

## 10 本仓采纳的 6 宽目标参数表（蓝图与参数包的输入）

本表与 `plan/ongoing/w9_ooo_refactor.md` §2 **逐项一致**，只做细化；凡与 §2 不同处必须回到 WBS 改，不得在本文件单方面改。
「参考值」列给出 XiangShan V2R2 对应项，便于评审时判断「偏离参考多少」。

### 10.1 前端

| 参数 | 采纳值 | 参考值（XS V2R2） | 说明 / 依据 |
|---|---|---|---|
| 取指块 | **32 B/块，2 块/拍**（2×32 B） | 32 B/块，V2R2 1 块/拍、V3 2 块/拍 | 消除现核 4 拍块环路；WBS §2 |
| 取指流水 | 3 级（S1 PC/µTLB → S2 L1I tag/way → S3 data/组装配） | FTQ + IF1–IF3 | 与 `perf_12stage_to7p0.md` §1 的 S1–S3 对齐 |
| L1I | **32 KB / 4 路 / 64 B / 128 set** | 64 KB / 4 路 / 64 B | 容量取 32 KB 控面积；路数与参考一致（32K/(4×64B)=128 set） |
| L1I MSHR | **8**（demand 4 + 预取 4） | 4 demand + 10 prefetch | WBS §2「8 MSHR」 |
| uBTB | **512 项** | 256（RTL/HC） | WBS §2（比参考大一档，弥补无 L2 BTB） |
| BTB | **2048 项**（4 路） | 2048 / 4 路 | WBS §2；与参考一致 |
| 循环缓冲 | 32 B（保留端口，默认关） | 有开关、容量 UNKNOWN | 不作为 7.0 依赖项 |
| 预取 | fetch-directed 指令预取（写 FTQ）+ `prefetch.i` 1 条/拍 | 同 | 参考实现；CoreMark 收益有限，先接通 |

### 10.2 BPU

| 参数 | 采纳值 | 参考值 | 说明 |
|---|---|---|---|
| 方向预测 | **TAGE 4–6 表 + SC** | TAGE 4 表×4096、SC 4 表×512 | WBS §2；起始 4 表（历史 8/13/32/119 量级），按 `dir_bad` 增表 |
| 间接预测 | **ITTAGE-lite**（3 表起步） | ITTAGE 5 表（2K 项） | WBS §2；CoreMark 间接跳转少，先 3 表 |
| RAS | **32 层** | 16 体系 + 32 推测（HC 48） | WBS §2 |
| 预测带宽 | **2 组/拍 + 组内逐条** | 2 次预测/拍 | WBS §2 |
| 精度门 | `dir_bad` **≤4%** | 无公开值 | WBS §2 判据 |

### 10.3 译码 / 换名 / 派发

| 参数 | 采纳值 | 参考值 | 说明 |
|---|---|---|---|
| 译码宽度 | **6 slot/拍**（2×16-bit 合 1 slot） | 6 条标量/拍，前端展开 RVC | WBS §2；展开在前端，译码只见 32 bit |
| 换名宽度 | **6/拍** | 6/拍 | WBS §2 |
| checkpoint | **6 个**（RAT 快照 + FreeList head） | 4 个 | WBS §2；多 2 个覆盖 6 宽冲刷 |
| 派发宽度 | **6/拍**，按端口类入 IQ | 6/拍，20 个 IQ | WBS §2；本仓简化为 4–6 个类队列 |
| ROB / 提交 | **192 项 / 4–6 宽提交** | 160 项 / 8 宽 | WBS §2；提交带宽必须 ≥2.66 条/拍 |

### 10.4 发射 / 执行

| 参数 | 采纳值 | 参考值 | 说明 |
|---|---|---|---|
| ALU | **4 × ALU（含分支比较）** | 4 ALU（2 带 3 级乘法） | WBS C4 禁退：4 ALU 不得下调 |
| MUL/DIV | **1 × MUL/DIV（计分板，不冻前端）** | 2 乘法 + 1 个 SRT-16 除法 | WBS §2；CoreMark 乘法密度低，1 个够 |
| MEM | **2 个 MEM 口（2 ld + 2 st 能力）** | 3 load + 2 store | WBS §2；不追 3 load，控面积 |
| 分支 | **专用 BRU + 专用 PRF 读口，ISS+1 出方向** | 3 BRU，惩罚 16 拍 | WBS §2；目标惩罚 ≤8 拍 |
| FPU/VU | 1 FALU + 1 FMA + 1 FDIV；1 VU | 4 FPU + 2 FDIV；4 VPU + 1 div | 保持现有能力，不加宽 |
| IQ | **按端口类分队列，年龄戳 + 依赖位**，每拍不许空 | 4×24 int、5×18 fp、16/16/10 vec、8×16 mem | WBS §2；本仓取 4–6 个类队列，深度 24–32 |
| PRF | **192 项（int）**，retire-point 写回，**14+ 读口** | 224 int / 192 fp / 128 vec | WBS §2；FP 64 项不变 |

### 10.5 访存 / 提交

| 参数 | 采纳值 | 参考值 | 说明 |
|---|---|---|---|
| LDQ / STQ | **48 / 32** | 72 / 56（文档表）或 72 / 64（RTL） | WBS §2；CoreMark 足迹小 |
| L1D | **32 KB / 4 路 / 64 B / 128 set** | 64 KB / 4 路（HC 8 路） | WBS §2；容量保持 32 KB（32K/(4×64B)=128 set） |
| L1D 流水 | **3 级 + WBUF 32**；miss 期命中可服务 | 4 级；MSHR 16、WBUF 18 | WBS §2；hit-under-miss 是硬要求 |
| 每拍访存 | **2 load/拍**（命中 2–3 拍返回） | 3 load/拍 | WBS §2 |
| 提交 | 4–6 条/拍，ROB head 精确异常 | 8 条/拍 | WBS §2 |
| L2 / 总线 | **沿用现 `openpif_l2` + AXI（不改契约）** | 私有 L2 1 MB + CHI | 本仓 C1 契约；不复用 XiangShan 互联 |

### 10.6 明确**不采纳**的参考项（避免蓝图误抄）

| 参考项 | 不采纳理由 |
|---|---|
| 224 项 int PRF / 160 项 ROB | WBS 锁 192/192；CoreMark 窗口小于 SPEC，192 足够且省面积 |
| 256 项 RAB | 引入「提交-换名」第二套状态，恢复路径复杂；用 6 checkpoint + ROB 走查替代 |
| 8 宽（`kunminghu-v3`） | WBS 契约是 6 宽；8 宽无对应文档，且会把宽度账推到 8 宽成本 |
| 1 MB 私有 L2 / 16 MB L3 / CHI | 本仓 L2/AXI 契约不变（C1） |
| Way predictor | V2R2 文档本身是 Off；先保时序 |
| Move elimination / 指令融合 / ROB 压缩 | 收益依赖工作负载，非 7.0 关键路径；留作收尾可选 |
| 向量（4 VPU）与向量 PRF | 保持现有单 VU 能力，不做 4 宽向量 |

---

## 11 结论（给蓝图/参数包的三句话）

1. **可直接对齐的结构清单**：6 宽译码/换名/派发、4 ALU + 1 div、2–3 load、160–192 ROB、8 宽提交、4 份 checkpoint——参考实现与 WBS §2 的目标处于同一量级；本仓取 192 ROB / 4–6 宽提交 / 6 checkpoint，属于同量级的保守放大。
2. **必须比参考更谨慎的地方**：参考有 4 个 checkpoint 且靠 RAB 256 解耦提交；本仓没有 RAB，**必须**把 checkpoint 数提到 6，并把冲刷恢复（RAT + free list + ROB）作为 W9.2 的验收项，而不是收尾项。
3. **本仓不该复制的地方**：L2/L3/CHI、8 宽、224 项 PRF、72/64 的访存队列、way predictor——这些要么与 C1 契约冲突，要么对 CoreMark 的边际收益低于面积/复杂度成本。
