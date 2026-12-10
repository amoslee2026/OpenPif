---
title: 6 宽 OoO 参数基线（采纳值 / 依据 / 不采纳项）
type: composite
purpose: architecture
status: draft
version: 0.1.0
created: "2026-11-18"
audience: llm
direction: output
tags: [baseline, ooo, parameters, w9]
section_meta: []
related_docs:
  - architecture.md
---

## 快速导航

| 我需要… | 章节 |
|---|---|
| 确认某参数取多少、为什么 | §10.1–§10.5 |
| 知道哪些档位被明确排除 | §10.6 |

# 6 宽 OoO 参数基线

本文件是 `openpif_core_ooo`（6 宽 OoO）参数取值的**单一基线表**：每行给「采纳值 + 说明/依据」。
采纳值来自 WBS §2 的宽度账（`plan/ongoing/w9_ooo_refactor.md`）与本仓时序/面积推导
（`perf_12stage_to7p0.md`）；本表只做细化，**不引入新参数**，与 WBS §2 不一致处必须回到 WBS 改。

数值一律带「依据」列：或指向 WBS 章节，或指向本仓实测/推导。凡推导链条不完整的行，标注
`INFERRED`；无依据的数字不得写入本表，也不得写入 `architecture.md`。

---

## 10 采纳基线（6 宽档）

`architecture.md` §9 的参数表最后一列指向本节；两处必须是**同一组数字**，本节为准。

### 10.1 前端

| 参数 | 采纳值 | 说明 / 依据 |
|---|---|---|
| 取指块 | **32 B/块，2 块/拍**（2×32 B） | 消除现核 4 拍块环路；WBS §2 |
| 取指流水 | 3 级（S1 PC/µTLB → S2 L1I tag/way → S3 data/组装配） | 与 `perf_12stage_to7p0.md` §1 的 S1–S3 对齐 |
| L1I | **32 KB / 4 路 / 64 B / 128 set** | 容量取 32 KB 控面积；32K/(4×64B)=128 set |
| L1I MSHR | **8**（demand 4 + 预取 4） | WBS §2「8 MSHR」 |
| uBTB | **512 项** | WBS §2（大幅扩容以弥补无 L2 BTB） |
| BTB | **2048 项**（4 路） | WBS §2 |
| 循环缓冲 | 32 B（保留端口，默认关） | 不作为 7.0 依赖项 |
| 预取 | fetch-directed 指令预取（写 FTQ）+ `prefetch.i` 1 条/拍 | CoreMark 收益有限，先接通 |

### 10.2 BPU

| 参数 | 采纳值 | 说明 |
|---|---|---|
| 方向预测 | **TAGE 4–6 表 + SC** | WBS §2；起始 4 表（历史 8/13/32/119 量级），按 `dir_bad` 增表 |
| 间接预测 | **ITTAGE-lite**（3 表起步） | WBS §2；CoreMark 间接跳转少，先 3 表 |
| RAS | **32 层** | WBS §2 |
| 预测带宽 | **2 组/拍 + 组内逐条** | WBS §2 |
| 精度门 | `dir_bad` **≤4%** | WBS §2 判据 |

### 10.3 译码 / 换名 / 派发

| 参数 | 采纳值 | 说明 |
|---|---|---|
| 译码宽度 | **6 slot/拍**（2×16-bit 合 1 slot） | WBS §2；RVC 展开在前端，译码只见 32 bit |
| 换名宽度 | **6/拍** | WBS §2 |
| checkpoint | **6 个**（RAT 快照 + FreeList head） | WBS §2；6 个覆盖 6 宽冲刷 |
| 派发宽度 | **6/拍**，按端口类入 IQ | WBS §2；本仓简化为 4–6 个类队列 |
| ROB / 提交 | **192 项 / 4–6 宽提交** | WBS §2；提交带宽必须 ≥2.66 条/拍 |

### 10.4 发射 / 执行

| 参数 | 采纳值 | 说明 |
|---|---|---|
| ALU | **4 × ALU（含分支比较）** | WBS C4 禁退：4 ALU 不得下调 |
| MUL/DIV | **1 × MUL/DIV（计分板，不冻前端）** | WBS §2；CoreMark 乘法密度低，1 个够 |
| MEM | **2 个 MEM 口（2 ld + 2 st 能力）** | WBS §2；不追更高 load 带宽，控面积 |
| 分支 | **专用 BRU + 专用 PRF 读口，ISS+1 出方向** | WBS §2；目标惩罚 ≤8 拍 |
| FPU/VU | 1 FALU + 1 FMA + 1 FDIV；1 VU | 保持现有能力，不加宽 |
| IQ | **按端口类分队列，年龄戳 + 依赖位**，每拍不许空 | WBS §2；本仓取 4–6 个类队列，深度 24–32 |
| PRF | **192 项（int）**，retire-point 写回，**14+ 读口** | WBS §2；FP 64 项不变 |

### 10.5 访存 / 提交

| 参数 | 采纳值 | 说明 |
|---|---|---|
| LDQ / STQ | **48 / 32** | WBS §2；CoreMark 足迹小 |
| L1D | **32 KB / 4 路 / 64 B / 128 set** | WBS §2；容量保持 32 KB（32K/(4×64B)=128 set） |
| L1D 流水 | **3 级 + WBUF 32**；miss 期命中可服务 | WBS §2；hit-under-miss 是硬要求 |
| 每拍访存 | **2 load/拍**（命中 2–3 拍返回） | WBS §2 |
| 提交 | 4–6 条/拍，ROB head 精确异常 | WBS §2 |
| L2 / 总线 | **沿用现 `openpif_l2` + AXI（不改契约）** | 本仓 C1 契约 |

### 10.6 明确不采纳的档位（避免蓝图误抄）

| 档位 | 不采纳理由 |
|---|---|
| 224 项 int PRF / 160 项 ROB | WBS 锁 192/192；CoreMark 窗口小于 SPEC，192 足够且省面积 |
| 256 项 RAB | 引入「提交-换名」第二套状态，恢复路径复杂；用 6 checkpoint + ROB 走查替代 |
| 8 宽（8 slot 译码/换名） | WBS 契约是 6 宽；8 宽无对应推导，且会把宽度账推到 8 宽成本 |
| 1 MB 私有 L2 / 16 MB L3 / 一致互联协议 | 本仓 L2/AXI 契约不变（C1） |
| Way predictor | 时序优先，先不开 |
| Move elimination / 指令融合 / ROB 压缩 | 收益依赖工作负载，非 7.0 关键路径；留作收尾可选 |
| 4 路向量执行与向量 PRF | 保持现有单 VU 能力，不做 4 宽向量 |

---

## 11 结论（给蓝图/参数包的三句话）

1. **可直接落地的主干**：6 宽译码/换名/派发、4 ALU + 1 div、2 条 load/拍、192 ROB、4–6 宽提交、6 份 checkpoint——与本仓 WBS §2 的目标同量级。
2. **必须谨慎的地方**：没有 RAB 就没有「提交-换名」解耦，**必须**把 checkpoint 数提到 6，并把冲刷恢复（RAT + free list + ROB）作为 W9.2 的验收项，而不是收尾项。
3. **不该照搬的地方**：更大的 L2/L3 与一致互联、8 宽、224 项 PRF、更大的访存队列、way predictor——这些要么与 C1 契约冲突，要么对 CoreMark 的边际收益低于面积/复杂度成本。
