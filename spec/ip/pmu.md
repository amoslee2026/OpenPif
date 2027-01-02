---
title: 性能监测单元（PMU）规格（R3S1 第 15 章）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-13
audience: both
direction: both
tags: [spec, pmu, hpm, sscofpmf, sstc, mcountinhibit, ch15]
related_docs:
  - csr.md
  - exceptions.md
  - 变更记录.md
  - ../design/mas_pmu.md
  - ../design/assumptions.md
  - ../../plan/wiring_req/pmu.md
section_meta: []
---

# 性能监测单元（PMU）规格

## 快速导航

| 我需要... | 章节 |
|---|---|
| 查 PMU 覆盖了哪些 CSR、地址与权限 | §2 |
| 查某个寄存器逐位定义与手册页码 | §3.1–§3.11 |
| 查事件号到事件名的对照、以及本 RTL 有源的事件 | §4 |
| 知道「什么条件下计数器 +1」 | §5 |
| 知道溢出标志/中断（cause 13）与 `scountovf` 的关系 | §6 |
| 知道本实现与 ISS 的差异（定向用例的约束） | §8 |
| 查手册没写清、本实现如何取舍 | §9 |
| 用 PMU 做性能瓶颈分析（CoreMark 实测口径） | §7 |
| 看微架构与验证证据 | [`../design/mas_pmu.md`](../design/mas_pmu.md)、`verification/tb/unit/tb_openpif_pmu.sv`、`verification/testcases/directed/m5_pmu`、`verification/testcases/directed/pmu_prof` |

**取证与页码约定**

- 来源：R3S1 用户手册（Rev.11，442 页，）。页码 = **PDF 页序**（印刷页 = PDF 页 − 27）。
- 主取证区间：第 15 章（§15.1–§15.5，PDF p159–p171）；CSR 编号与权限取自表 4.3/4.4/4.5（PDF p63–p66）；S 视图取自 §19.5.1.5–§19.5.1.8（PDF p417）；`mxstatus` 字段取自 §19.1.2.1（PDF p392–395）。
- 标注：VERIFIED = 手册文本直述；INFERENCE = 按规范推导；UNKNOWN = 手册未给（本实现在 §9 给假设编号）。

## 1. 范围与实现状态

`rtl/core/openpif_pmu.sv` 实现手册 ch15 的全部寄存器与计数器行为：

| 项 | 手册 | 实现状态 |
|---|---|---|
| `mcountinhibit`（0x320） | §15.3.2，表 15.2（p161） | 已实现（WARL：bit1 恒 0） |
| `mhpmcr`（0x7F0） | §15.3.3，表 15.3（p161–162） | 已实现（TS/SCE/PMDM/PMDS/PMDU/TME） |
| `mcounterwen`（0x7C9） | §15.3.4，表 15.4（p163） | 已实现（WARL：bit1 恒 0） |
| `scountinhibit`（0x5C8） | §15.3.6，表 15.6（p164）；§19.5.1.5（p417） | 已实现（`mcountinhibit` 的 S 视图，逐位受 `mcounterwen` 门控） |
| `shpmcr`（0x5C9） | §15.3.7（p164–165）；§19.5.1.6（p417） | 已实现（`mhpmcr` 的 S 视图，不含 SCE） |
| `stimecmp`（0x14D） | §15.3.8（p165） | 已实现（复位全 1，`o_stip` 比较输出） |
| `scountovf`（0xDA0） | §15.3.9，表 15.7（p165–166） | 已实现（只读，按 `mcounteren` 逐位门控） |
| `mhpmevent3..31`（0x323–0x33F） | §15.3.10，表 15.8（p166–167） | 已实现（只存 `{63:60}` 与 `{7:0}`） |
| `mhpmevent0`/`mhpmevent2`（0x7E0/0x7E1） | §15.3.11（p168–169） | 已实现（受 `mxstatus.OFINT` 门控） |
| `mhpmcounter3..31`（0xB03–0xB1F） | §15.4，表 15.10（p169） | 已实现（MRW，64 位） |
| `scycle`/`sinstret`/`shpmcounter3..31`（0x5E0/0x5E2/0x5E3–0x5FF） | §15.4，表 15.11（p170） | 已实现（S 视图；写需 `mcounteren`+`mcounterwen`） |
| `hpmcounter3..31`（0xC03–0xC1F） | §15.4，表 15.12（p170–171） | 已实现（U 只读视图，双门控） |
| `mhpmsr`/`mhpmer`（0x7F1/0x7F2，别名 `mhpmep`） | §15.5，表 15.13（p170） | 已实现（Trigger/Stop 与 Start/End 两种模式） |
| `shpmsr`/`shpmer`（0x5CA/0x5CB） | §19.5.1.7/§19.5.1.8（p417）、表 15.13 | 已实现（`mhpmsr`/`mhpmer` 的 S 视图，需 `mhpmcr.SCE`） |
| `mcycle`/`minstret`（0xB00/0xB02） | §15.4，表 15.10 | **存储仍在 `openpif_csr`**；本模块只出递增门控 `o_mcycle_en`/`o_minstret_en` 与读值输入 |
| `mcounteren`/`scounteren`/`menvcfg.STCE`/`mxstatus.OFINT` | §15.3.1/§15.3.5/§15.3.8/§19.1.2.1 | **存储仍在 `openpif_csr`**，本模块只消费 |
| 事件源（表 15.9） | §15.3.10（p167–168） | 32 个事件中的 **26 个**（L1I 2 + L1D 4）在本 RTL 有源，见 §4.2 |

未实现 `hpmcounter19..31` 的「不存在」约束按手册 §15.1（p159）保留：本实现
**有** 3..31 全部 29 个（OpenPifV3 手册表 15.10 至 31，与 §15.1 的「19..31 不存在」
矛盾 → 见 §9 的 A-PMU-1）。

## 2. 寄存器总表

| CSR | 地址 | 权限（表 4.3/4.4/4.5，p63–p66） | 复位 | 归属 |
|---|---|---|---|---|
| `mcountinhibit` | 0x320 | MRW | 0 | openpif_pmu |
| `mhpmevent3..31` | 0x323–0x33F | MRW | 0 | openpif_pmu |
| `mhpmevent0` | 0x7E0 | MRW | 0 | openpif_pmu |
| `mhpmevent2` | 0x7E1 | MRW | 0 | openpif_pmu |
| `mhpmcr` | 0x7F0 | MRW | 0 | openpif_pmu |
| `mhpmsr` | 0x7F1 | MRW | 0 | openpif_pmu |
| `mhpmer`（别名 `mhpmep`） | 0x7F2 | MRW | 0 | openpif_pmu |
| `mcounterwen` | 0x7C9 | MRW | 0 | openpif_pmu |
| `scountinhibit` | 0x5C8 | SRW（受 SCE/MCOUNTERWEN） | 0 | openpif_pmu |
| `shpmcr` | 0x5C9 | SRW（受 SCE） | 0 | openpif_pmu |
| `shpmsr` | 0x5CA | SRW（受 SCE） | 0 | openpif_pmu |
| `shpmer` | 0x5CB | SRW（受 SCE） | 0 | openpif_pmu |
| `scycle` | 0x5E0 | SRW（受 MCOUNTEREN/MCOUNTERWEN） | — | 视图（存储 = `mcycle`） |
| `sinstret` | 0x5E2 | SRW（同上） | — | 视图（存储 = `minstret`） |
| `shpmcounter3..31` | 0x5E3–0x5FF | SRW（同上） | — | 视图（存储 = `mhpmcounter3..31`） |
| `scountovf` | 0xDA0 | SRO | 0 | openpif_pmu（派生） |
| `stimecmp` | 0x14D | SRW（`menvcfg.STCE` & `mcounteren.TM`） | 0xFFFF_FFFF_FFFF_FFFF | openpif_pmu |
| `mhpmcounter3..31` | 0xB03–0xB1F | MRW | 0 | openpif_pmu |
| `hpmcounter3..31` | 0xC03–0xC1F | URO | — | 视图（存储 = `mhpmcounter3..31`） |

**统一编号规律**（本实现的译码依据）：机器计数器 `0xB00 + n`、S 视图
`0x5E0 + n`、U 视图 `0xC00 + n`（n = 0/2/3..31）。

## 3. 逐寄存器位域

### 3.1 `mcountinhibit`（0x320，MRW，复位 0；§15.3.2 表 15.2，p161）

| 位 | 名称 | 语义 |
|---|---|---|
| 31:3 | `MHPM_n` | 1 = `mhpmcounter_n` 禁止计数 |
| 2 | `MIR` | 1 = `minstret` 禁止计数 |
| 1 | — | 保留，**读 0、写忽略**（WARL） |
| 0 | `MCY` | 1 = `mcycle` 禁止计数 |

### 3.2 `mhpmcr`（0x7F0，MRW，复位 0；§15.3.3 表 15.3，p161–162）

| 位 | 名称 | 语义 |
|---|---|---|
| 63 | `TS` | 触发状态。0 = 未处于触发态，1 = 处于触发态。硬件在 Trigger/Stop 模式下置/清；软件可写（手册「不建议手动修改」） |
| 62 | `SCE` | S 态控制使能。0 = S 访问 `shpmcr`/`shpmsr`/`shpmer`/`scountinhibit` 触发非法指令；1 = 允许 |
| 13 | `PMDM` | 1 = 禁止 M 态计数（`mxstatus` 的映射） |
| 11 | `PMDS` | 1 = 禁止 S 态计数（同上） |
| 10 | `PMDU` | 1 = 禁止 U 态计数（同上） |
| 1:0 | `TME` | 2'b00 正常计数；2'b01 Trigger/Stop；2'b10 Start/End；2'b11 保留（**不计数**） |
| 其余 | — | 保留，读 0、写忽略 |

### 3.3 `mcounterwen`（0x7C9，MRW，复位 0；§15.3.4 表 15.4，p163）

| 位 | 名称 | 语义 |
|---|---|---|
| 31:3 | `HPM_n` | S 态可写 `scounter_n`（= `mhpmcounter_n`）；0 = 写产生非法指令 |
| 2 | `MIR` | S 态可写指令计数器 |
| 1 | — | 保留，读 0、写忽略 |
| 0 | `MCY` | S 态可写周期计数器 |

**注意（VERIFIED，p163 正文）**：M 态给 S 写权限必须 **`mcounteren` 与
`mcounterwen` 同一位都为 1**；只有 `mcounterwen` 为 1 时仍然没有写权限。
本实现按此联合门控（`scnt_wr_err`）。

### 3.4 `scountinhibit`（0x5C8，SRW；§15.3.6 表 15.6，p164；§19.5.1.5，p417）

**是 `mcountinhibit` 的同一份存储**（§19.5.1.5 直述「scountinhibit 寄存器为
mcountinhibit 寄存器的映射」）：

| 访问者 | 读 | 写 |
|---|---|---|
| M | 全量 | 全量 |
| S（`mhpmcr.SCE=0`） | **非法指令** | **非法指令** |
| S（`SCE=1`） | `mcountinhibit & mcounterwen`（未授权位读 **0**） | `wdata & mcounterwen`（未授权位**保持原值**，不报异常） |

### 3.5 `shpmcr`（0x5C9，SRW；§15.3.7，p164–165；§19.5.1.6，p417）

`mhpmcr` 的 S 视图，**不含 `SCE`**：读回 `{TS, PMDM, PMDS, PMDU, TME}`（bit62 恒 0）；
写只改这些位，不影响 `SCE`。S 访问需 `SCE=1`，否则非法指令。

### 3.6 `stimecmp`（0x14D，SRW；§15.3.8，p165）

- 复位值 64'hFFFF_FFFF_FFFF_FFFF（VERIFIED）。
- `menvcfg.STCE=0` 时访问 → 非法指令，且**即使 `time > stimecmp` 也不产生
  stimer 中断**（VERIFIED）。
- `STCE=1` 时是 `stip` 的产生源头；`STCE=0` 时用 memory-map 的 stimecmp。
- 本实现额外按 `mcounteren.TM=1` 门控 **S/U** 访问（表 15.1，p160 的 TM 位覆盖
  「time/stimecmp」）；M 态不受 `mcounteren` 约束（它只约束低级特权）。
- 比较输出 `o_stip = STCE && (mtime >= stimecmp)`（INFERENCE：比较为
  「大于等于」，复位全 1 时不触发）。

### 3.7 `scountovf`（0xDA0，SRO；§15.3.9 表 15.7，p165–166）

| 位 | 名称 | 语义 |
|---|---|---|
| 31:3 | `HPM_n` | `shpmcounter_n`（= `mhpmcounter_n`）的 OF 位映射 |
| 2 | `IR` | `sinstret` 的 OF |
| 1 | — | 保留，读 0 |
| 0 | `CY` | `scycle` 的 OF |

两条硬规则（VERIFIED）：
1. 「各比特位为各事件选择器 [63] OF bit 的只读映射」→ `scountovf[n] = mhpmevent_n[63]`；
2. 「当 `mcounteren[i]=1` 时，`scountovf` 在 M 和 S 态可正常读，否则读值为 0」
   → **逐位**与 `mcounteren[n]` 相与。

`0xDA0` 的 `[9:8]=2'b01`（S 级），故 U 态访问按通用特权规则非法。

### 3.8 `mhpmevent3..31`（0x323–0x33F，MRW，复位 0；§15.3.10 表 15.8，p166–167）

| 位 | 名称 | 语义 |
|---|---|---|
| 63 | `OF` | 溢出标志：写 0 后「溢出时置 1 并产生中断」；写 1 后「溢出时值不变、不产生中断」（继续 wrap 计数），直至软件重写 |
| 62 | `MINH` | 1 = 禁止 M 态该计数器计数 |
| 61 | `SINH` | 1 = 禁止 S 态该计数器计数 |
| 60 | `UINH` | 1 = 禁止 U 态该计数器计数 |
| 59:8 | — | sscofpmf 保留，读 0、写忽略 |
| 7:0 | `Event Number` | 0 = 不使能（不计数）；非 0 = 按表 15.9 的事件号计数 |

### 3.9 `mhpmevent0`/`mhpmevent2`（0x7E0/0x7E1；§15.3.11，p168–169）

- 分别配置 `cycle` 与 `instret` 的**权限**；位域同表 15.8 的 `{OF,MINH,SINH,UINH}`，
  事件号固定（软件写事件号无效，读 0）。
- `mxstatus.OFINT=0`：读 **0**、写**无效**；且 `cycle`/`instret` 不能产生溢出中断。
- `mxstatus.OFINT=1`：可读写；`MINH/SINH/UINH=1` 分别禁止 M/S/U 态的该计数器计数。

### 3.10 `mhpmcounter3..31`（0xB03–0xB1F，MRW，复位 0；§15.4 表 15.10，p169）

64 位可读写（软件写清 0 是官方推荐流程，§15.2.1 p159–160）。计数条件见 §5。

### 3.11 触发寄存器（§15.5，p170–171）

| CSR | 地址 | 权限 | 别名/映射 |
|---|---|---|---|
| `mhpmsr` | 0x7F1 | MRW | 起始触发 PC |
| `mhpmer` | 0x7F2 | MRW | 终止触发 PC（§15.3.3 正文写作 `mhpmep`，表 15.13 写作 `mhpmer`） |
| `shpmsr` | 0x5CA | SRW（需 SCE） | `mhpmsr` 的 S 视图 |
| `shpmer` | 0x5CB | SRW（需 SCE） | `mhpmer` 的 S 视图 |

- **Trigger/Stop（TME=2'b01）**：退休 PC 命中 `mhpmsr` → `TS=1`，开始计数；
  命中 `mhpmer` → `TS=0`，停止计数。
- **Start/End（TME=2'b10）**：退休 PC 落在 `[mhpmsr, mhpmer]` **闭区间**内才计数。
- 两者都命中（`mhpmsr == mhpmer`）时**停止优先**。

## 4. 事件表与事件源

### 4.1 事件号（表 15.9，p167–168）

| 索引 | 事件 | 本 RTL 有源 |
|---|---|---|
| 0x1 | L1 ICache Access | ✅ `l1i_pmu_access` |
| 0x2 | L1 ICache Miss | ✅ `l1i_pmu_miss` |
| 0x3 | I-UTLB Miss | ✅ `mmu_pmu_utlb_i_miss` |
| 0x4 | D-UTLB Miss | ✅ `mmu_pmu_utlb_d_miss` |
| 0x5 | JTLB Miss | ✅ `mmu_pmu_jtlb_miss` |
| 0x6 | 条件分支预测错误 | ✅ `bpu_resolve` 误预测（`pred_en` 门控，默认档恒 0） |
| 0x7 | 条件分支 | ✅ `wb_valid_q && wb_pmu_cls_q[0]` |
| 0x8 | 间接跳转预测错误 | ✅ 同 `0x06`（`pred_en` 门控） |
| 0x9 | 间接跳转（jalr） | ✅ `wb_valid_q && wb_pmu_cls_q[1]` |
| 0xA | LSU Spec Fail | ❌（无投机失败可观测点） |
| 0xB | Store Instruction | ✅ `wb_valid_q && wb_pmu_cls_q[2]` |
| 0xC | L1 DCache load access | ✅ `l1d_pmu_ld_access` |
| 0xD | L1 DCache load miss | ✅ `l1d_pmu_ld_miss` |
| 0xE | L1 DCache store access | ✅ `l1d_pmu_st_access` |
| 0xF | L1 DCache store miss | ✅ `l1d_pmu_st_miss` |
| 0x10–0x17 | 未定义 | ❌ |
| 0x18 | LSU Other Stall | ✅ `mem_busy` |
| 0x19 | LSU SQ Discard | ⚠️ 恒 0（`openpif_sq` 未在 core 例化，见 §4.3） |
| 0x1A | LSU SQ Data Discard | ⚠️ 恒 0（同上） |
| 0x1B/0x1C | （保留位，表 15.9 未赋名） | ❌ |
| 0x1D | ALU | ✅ `wb_valid_q && wb_pmu_cls_q[7]` |
| 0x1E | LDST | ✅ `wb_valid_q && wb_pmu_cls_q[3]` |
| 0x1F | Vector SIMD | ✅ `wb_valid_q && wb_is_vec_q` |
| 0x20 | CSR | ✅ `wb_valid_q && wb_pmu_cls_q[4]` |
| 0x21 | Sync | ✅ `wb_valid_q && wb_pmu_cls_q[5]` |
| 0x22 | Misaligned load/store | ✅ `ex_valid_q && ex_mem_misaligned` |
| 0x23 | 中断 | ✅ `intr_take` |
| 0x24 | （MIE 关断电平，本 RTL 定义的可用信号） | ✅ `mstatus.MIE == 0` 每拍电平 |
| 0x25 | Environment Call | ✅ `wb_valid_q && wb_pmu_cls_q[6]` |
| 0x26 | LongJump | ❌（无对应微架构事件） |
| 0x27 | Stalled Cycles Frontend | ✅ `front_stall` |
| 0x28 | Stalled Cycles Backend | ✅ `ex_hold` |
| 0x29 | Sync Stall | ✅ `flush_hold` |
| 0x2A | Floating Point | ✅ `wb_valid_q && wb_is_fp_q` |
| ≥0x2B | 未定义 | ❌ |

统计口径（VERIFIED，`rtl/core/openpif_core.sv:3836-3965`）：**28 个事件有源**（含 `0x06/0x08` 的 `pred_en` 门控项），
2 个（`0x19/0x1A`）恒 0（待 SQ 接入），其余为未定义或无对应微架构事件。

**注入接口**：`i_evt_pulse[63:0]`，`bit[n]` = 事件号 n 本拍发生一次。
事件号 ≥ 总线宽度（如 0x40）时**不计数**。事件号 0 恒不计数。

### 4.2 接线（core `openpif_core.sv`）

汇聚点在 `rtl/core/openpif_core.sv:3836-3891` 的 `always_comb`：`pmu_evt_pulse[6:0 位索引] = 事件源脉冲`。
接新事件源**无需**改 `openpif_pmu.sv`，只改该 `always_comb`。

### 4.3 未接事件与理由

| 事件 | 状态 | 理由 / 前置条件 |
|---|---|---|
| `0x06` 条件分支预测错误 | 已接（`pred_en` 门控） | `openpif_bpu` 已在 `openpif_core_ifu_l1i` 例化（`PRED_EN` 默认 0 ⇒ 默认档计数器恒 0）；开启后由 `bpu_resolve` 驱动 |
| `0x08` 间接跳转预测错误 | 已接（`pred_en` 门控） | 同上 |
| `0x26` LongJump | 未接 | 无对应微架构事件（BPU 已接，但 LongJump 语义未定） |
| `0x19/0x1A` SQ discard | 恒 0（待接入） | `openpif_sq` 尚未在 core 例化；SQ 本体已出 `o_pmu_discard[_data]`，W7 后端 track 接到 `pmu_evt_pulse` 后即有效 |
| `0x0A` LSU Spec Fail | 未接 | 当前 LSU 无投机失败可观测点（顺序执行语义下不发生） |

### 4.4 OpenPif（原 OPENPIF）集成（`openpif_core_top`）的事件源与扩展事件号

`openpif_core_top` 把事件汇聚收在一个纯编码模块 `rtl/core/openpif_pmu_evt.sv`
（事件号常量在 `rtl/core/openpif_pmu_evt_pkg.sv`），输出的 64 位向量同时喂
`openpif_csr.i_evt_pulse` 并从芯片边界 `o_pmu_evt_pulse[63:0]` 引出（TB/波形可
直接累计，不需要 ELF 编程 `mhpmevent`）。`mcountinhibit[3+i]`、`mhpmevent_n` 的
事件号选择/`MINH/SINH/UINH`、溢出与 OF 语义全部仍在 `openpif_csr` 内实现。

| 事件号 | 名称 | 来源（本 RTL 有源） |
|---|---|---|
| `0x02` | L1 ICache Miss | `l1i_req_valid`（demand 行请求，每次 miss 一个脉冲） |
| `0x03` | I-UTLB Miss | 前端 stall 码 3 的**上升沿**（每次 miss 一个脉冲） |
| `0x06/0x07` | 条件分支预测错 / 条件分支 | `openpif_bpu_top.o_pmu_evt`（E1+1 训练样本） |
| `0x08/0x09` | 间接预测错 / 间接分支 | 同上 |
| `0x0D` | L1 DCache load miss | `openpif_lsu.evt_ld_miss_o` |
| `0x0F` | L1 DCache store miss | `openpif_lsu.evt_st_miss_o` |
| `0x12` | LSU Other Stall | `lsu_blk` 或 `lsu_evt_mshr_full`（保守阻塞 / MSHR 满） |
| `0x1B` | IFU 分支目标预测错 | `bpu.o_pmu_evt[27]`。**口径（I-187 实测 2026-11-25）**：本事件按"重定向拍的目标不符"统计，**包含"方向判错、实际 taken"的条件分支**（它们没有可比的预测目标）⇒ **不可与 `0x06`（条件方向错）相加**；独立的目标类只有 **ret / jal / jalr**（CoreMark i10 实测 ≈2.2% 拍）。另：`bpu_e1_meta[].pred_target` 存的是 **F3 定案目标**，不是 F1 的 uBTB 目标（实测 100% 样本两者不等）⇒ **任何用 `pred_target` 单值做的"F1 目标对错"归因都是统计假象**（详见 `reports/experiment/openpif-target-mispred-20261124.md` §2.5）。 |
| `0x1C` | IFU 预测 taken 的分支数 | `bpu.o_pmu_evt[28]` |
| `0x22` | Misaligned load/store | `exec_agu_misaligned` |
| `0x26` | LongJump | `bpu.o_pmu_evt[38]` |
| `0x27` | Stalled Cycles Frontend | `pmu_fe_stall != 0`（取指流水停拍） |
| `0x28` | Stalled Cycles Backend | `|issue_empty`（分区非空但本拍无 grant） |
| `0x2B..0x32` | **扩展**：FE stall 码 1..8 的停拍数 | `pmu_fe_stall == code`（码定义见 frontend.md §10） |
| `0x33` | **扩展**：IQ Empty | 五个分区空闲槽数 = 深度（真的没有可发项） |
| `0x34` | **扩展**：LSU Replay | `openpif_lsu.evt_replay_o`（M1 重放脉冲） |
| `0x35` | **扩展**：Load-use stall | IQ 中存在"源的生产者是在飞 load 且未就绪"的项（`src_ld` 由 rename 的生产者类型位图给出；FP 源不计） |
| `0x36` | **扩展**：Redirect Events | `exec_redirect_valid`（所有 flush 广播：SRC_MISP + trap/CSR/sfence/xret，逐事件一拍） |
| `0x37` | **扩展**：Mispredict Redirect | `fc_ren_br_mispredict`（仅 `SRC_MISP`，架构口径的误预测数，供与模型对拍） |
| `0x38` | **扩展**：FE I-cache miss 拍 | `pmu_fe_evt_valid && id==1` |
| `0x39` | **扩展**：FE ITLB miss 拍 | `pmu_fe_evt_valid && id==2` |
| `0x3A` | **扩展**：FE way mispredict 拍 | `pmu_fe_evt_valid && id==3` |
| `0x3B` | **扩展**：FE loop hit 拍 | `pmu_fe_evt_valid && id==4` |
| `0x3C` | **扩展**：FE RVC stitch | `pmu_fe_evt_valid && id==5` |
| `0x3D` | **扩展**：FE page cross | `pmu_fe_evt_valid && id==6` |
| `0x3E` | **扩展**：FE redirect | `pmu_fe_evt_valid && id==9` |

未列的位恒 0（软件选到也只读 0，不会误计数）。表 15.9 中 `≥0x2B` 未定义，
上述扩展不会与架构事件号冲突。推荐的多计数器用法（8 个 mhpmcounter3..10，只能从下表选 8 项）：

```text
mhpmevent3 = 0x07 (条件分支)      mhpmevent4 = 0x06 (条件分支预测错)
mhpmevent5 = 0x27 (前端停顿拍)    mhpmevent6 = 0x33 (IQ 空)
mhpmevent7 = 0x35 (load-use)      mhpmevent8 = 0x0D (L1D load miss)
mhpmevent9 = 0x36 (全部重定向)    mhpmevent10 = 0x37 (仅 MISP；与 0x34 二选一)
```

## 5. 计数条件

计数器 n（n = 0 → `mcycle`、2 → `minstret`、3..31 → `mhpmcounter_n`）**本拍加一**
当且仅当：

```text
evt_hit(n)                  // 事件号 ≠ 0 且事件号 < 总线宽度 且 i_evt_pulse[事件号] = 1
&& !mcountinhibit[n]        // 表 15.2
&& !PMD<当前模式>           // mhpmcr.PMDM/PMDS/PMDU（表 15.3）
&& trig_active              // TME=00 恒 1；01 看 TS；10 看 PC 区间；11 恒 0
&& !MINH/SINH/UINH<当前模式> // mhpmevent_n[62]/[61]/[60]（表 15.8）
```

`mcycle` 的「事件」是「每拍」，`minstret` 的「事件」是「退休一次」（`i_retire`）；
它们存储不在本模块，`o_mcycle_en`/`o_minstret_en` 表达上式除事件外全部条件。
`mhpmevent0/2` 的 `MINH/SINH/UINH` 只在 `mxstatus.OFINT=1` 时生效（§15.3.11）。

## 6. 溢出与中断

- 计数器回绕（全 1 → 0）的那一拍：若对应 `mhpmevent_n[63]`（OF）为 0 →
  置 OF=1，并输出 **单拍** `o_lcofi`；OF 已为 1 → 不置位、不输出脉冲，
  计数器继续 wrap（VERIFIED，表 15.8）。
- 软件写 OF=1 → 该计数器之后的溢出不产生中断；写 OF=0 → 重新布防。
- `o_lcofi` 由 csr 侧 OR 进 `mip.LCOFIP`（bit13），cause 13、M/S 可委托；
  清除顺序：先清 OF（`csrw mhpmevent_n`），再清 `mip`。
- `cycle`/`instret` 的溢出**只在 `mxstatus.OFINT=1`** 时置 OF 并产生中断
  （§19.1.2.1，p393；§15.3.11）。
- `scountovf` 是 OF 位的只读映射（§3.7），不做「读清」。

## 7. PMU 用于性能瓶颈分析（CoreMark 实测口径）

本节把 PMU 当**测量仪器**用（不是功能验证）：在真核上跑 CoreMark，用
`mhpmcounter3..10` 把"时间花在哪"分类，并与 TB 已有的 `+wh2 +fe3 +lu` 探针
**同轮交叉验证**——两者都是微架构观测，必须能互相解释。

### 7.1 方法

| 项 | 做法 |
|---|---|
| 负载 | CoreMark `ITERS=10`，与评分 S-ELF 同源、同 flags、同工具链（厂商 V2.8.1）。用 `models/model_v2/cmd/coremark/build_coremark.sh` 同参重编可得 sha256 `50f3828b…`，与 `testdata/coremark-hp10.elf` 一致 |
| 程序 | `verification/testcases/directed/pmu_prof`：`crt0` 只比 golden 多一条 `jal ra, pmu_arm`；`pmu_arm()` 编程 `mhpmevent3..10`、清 `mcountinhibit`、记录生效拍，三个快照钩子用 `--wrap=start_time/stop_time/portable_fini`——CoreMark 源码/端口不动，函数地址与 golden 只差 4 B |
| 快照 | `pre`（CoreMark 计时窗口前）/`stop`（窗口后）/`fin`（tohost 前）；每项 `mcycle, minstret, mhpmcounter3..10`，落 `0x8000_1800` |
| 落盘 | 该地址在 sysmap 段 0 的 4 KB **IO/uncached 页**（`rtl/mmu/openpif_sysmap.sv`）：Device 写直达 AXI，harness `+dump` 才能从 RAM 读回（cacheable DRAM 的写停在 L1D，dump 看不到） |
| 一键 | `bash utils/pmu_prof.sh`：构建 → 真核 Verilator（同轮 `+wh2 +fe3 +lu`）→ `pmu.csv`（事件/计数/每千指令/每拍，两套窗口）+ `pmu_xcheck.csv`（逐项判定） |
| 前导盲区 | 程序在 PMU 生效拍把 `mcycle` 落到 `0x8000_19A0`：`t_prog` = 复位→事件选择生效的拍数，用作交叉验证的"漏计上界"（期间前端取指/停顿的事件 PMU 必然看不到） |

### 7.2 事件选择（8 个事件 = `mhpmcounter3..10`）

| 计数器 | 事件号 | 名称 | 口径（RTL 源） | 回答的问题 |
|---|---|---|---|---|
| `mhpmcounter3` | 0x02 | L1 ICache Miss | `l1i_miss`（demand 行请求脉冲） | 前端是否被取指填行拖住 |
| `mhpmcounter4` | 0x0D | L1 DCache load miss | `l1d_evt_miss` | 数据侧 miss 频度（是否值得上预取/扩 MSHR） |
| `mhpmcounter5` | 0x33 | IQ Empty | 五分区全空且本拍无 grant | 后端"真没活干"的拍数 |
| `mhpmcounter6` | 0x35 | Load-use stall | IQ 有项、源生产者是在飞 load 且未就绪 | 依赖链/前递时延是否成瓶颈 |
| `mhpmcounter7` | 0x27 | Stalled Cycles Frontend | `fe_stall != 0` | 取指停拍总量（配合 0x2B..0x32 分码） |
| `mhpmcounter8` | 0x28 | Stalled Cycles Backend | `\|issue_empty`（分区非空且本拍无 grant） | 发射被结构/依赖挡住 |
| `mhpmcounter9` | 0x06 | 条件分支预测错 | `bpu_evt[6]` | 方向/目标预测质量 |
| `mhpmcounter10` | 0x37 | Mispredict redirect | `fc_ren_br_mispredict`（仅 `SRC_MISP`） | 架构口径误预测次数 |

顺序即编程顺序：`0x02` 排第一，把最容易被"复位→生效"盲区影响的取指事件损失压到最小。

### 7.3 与 TB 探针的对应关系

TB 的 `[pmu]` 行本身就是"同一事件总线的旁路计数"（`pmu_cnt[i]`），
`[pmu-dedup]`/`[wh2]`/`[lu]` 则是独立观测。判据不是"百分比相等"，而是：

> PMU 事件窗口 = `[t_prog, fin]` ⊆ TB 窗口 = `[0, tohost 冻结]`。每个事件每拍
> 至多 1 个脉冲 ⇒ **TB−PMU 必须 ≤ `t_prog + (result.cycles − fin.mcycle) + 4`**；
> PMU 反超 TB（> +2）或缺口超预算即「不一致」= 真缺陷（事件接错/探针口径错）。

| PMU | TB 探针 | 关系 |
|---|---|---|
| 0x37 | `[pmu-dedup] e1_bcast`（与 `e1_redirect` 同值） | 同一信号，应相等（只差窗口） |
| 0x06 | `[pmu] cond_mispred`（`pmu_cnt[6]`） | 同一事件号 |
| 0x27 | `[pmu] fetch_stall_cycles`（`pmu_cnt[39]`） | 同一事件号 |
| 0x28 | `[pmu] backend_stall_cycles`（`pmu_cnt[40]`） | 同一事件号 |
| 0x33 | `[pmu] iq_empty`；独立分解 `[wh2] robempty + ne` | 无 grant 拍 = ROB 空 + ROB 非空且 IQ 空（已实测逐值吻合） |
| 0x35 | `[pmu] lduse`；`[lu] blk_cycles` | 同一事件；`[lu]` 只扫 ALU 分区，PMU 扫五分区（实测本负载相等） |
| 0x0D | `[pmu] l1d_ld_miss`；`[lu] m1 miss` | 同一事件号；与 M1 分类口径**语义不同**（见 §7.5） |
| 0x02 | `[pmu] l1i_miss`（`pmu_cnt[2]`） | 同一事件号 |

结论按三类打印：**一致**（同事件、缺口 ≤ 预算）/ **语义不同**（定义不同，
必须写差异原因）/ **不一致**（判缺陷，脚本退出码 1）。实测数字以
`logs/perf/pmu/<ts>/pmu_xcheck.csv` 为准（每次运行都重新测 `t_prog` 与尾声）。

### 7.4 实测（CoreMark i10，RTL 指纹 `44c35fa3…`）

`utils/pmu_prof.sh` 一次运行（`logs/perf/pmu/20261125T104016Z/`）：`status=pass`、
`tohost=11`、`crc=0xfcaf`、`retired=2,992,295`、`cycles=1,758,662`、IPC 1.701。
下表是 **CoreMark 计时窗口**（`stop-pre`，`cm_instr=2,971,116`、`cm_cycles=1,734,882`）：

| 事件 | count | per-1k-instr | per-cycle | 读法 |
|---|---|---|---|---|
| 0x35 load-use | 1,104,693 | 371.8 | 0.637 | **主瓶颈**：64% 的拍有 IQ 项被在飞 load 卡住 |
| 0x28 BE stall | 518,914 | 174.7 | 0.299 | 30% 拍发射被挡（与 0x35 高度重叠，是其下游表现） |
| 0x33 IQ empty | 176,709 | 59.5 | 0.102 | 10% 拍后端确实无活干（前端供给/依赖断流） |
| 0x37 misp redirect | 91,057 | 30.6 | 0.052 | 5.2% 拍；每千指令 ~31 次架构误预测 |
| 0x06 cond mispred | 69,085 | 23.3 | 0.040 | 条件分支占误预测 ~81%（其余为 jalr/ret 目标） |
| 0x27 FE stall | 46,338 | 15.6 | 0.027 | 前端停 2.7% 拍（取指不是主因） |
| 0x02 L1I miss | 396 | 0.13 | 0.00023 | 16 KB 级代码的取指行 miss 很少 |
| 0x0D L1D ld miss | 6 | 0.002 | 0.000003 | 2 KB 工作集 < L1D，数据侧几乎全命中 |

结论：对该负载，**load→use 时延/前递/唤醒**比误预测和 cache 更值得优化；L1D miss
只有个位数，扩 MSHR/预取在本负载上收益≈0。这也解释了 `[wh2]` 里 `ne`（IQ 空且
ROB 非空）远小于 `struct` 的分布。

> 拍数与同树 golden ELF 的 1,771,111 差 −0.70%（指令流/`retired` 一致：2,992,295 vs
> 2,992,052）。`_start` 多一条 `jal`（+4 B，PC 索引整体偏移）+ 数据段 +0x2c0 会改变
> BPU/TAGE 别名，属**探针自身扰动**；更大偏差（−3.4%）只来自链接顺序，见 §7.5。
> 瓶颈排序与交叉验证都在同一运行内完成，不受影响。

### 7.5 已知限制

- **只有 8 个计数器**（`mhpmcounter3..10`）：要换事件只改 `pmu_hooks.c:pmu_arm()`
  里 8 对 `li/csrw` 的立即数；想看更多事件就分多次运行（同一负载、同窗口）。
- **计数条件**：`mcountinhibit[0]`(CY)/`[2]`(IR)/`[3+i]`(MHPMi) 逐位停；
  `mhpmevent_n[62:60]` = `MINH/SINH/UINH` 按特权级抑制（本程序 M 态、保持 0）；
  `mhpmevent_n[7:0]==0` 即该计数器关闭；同一事件号可被多个计数器同时选中。
- **溢出**：64-bit 回绕那一拍置 `OF`（`mhpmevent_n[63]`）并产生 `lcofi`（cause 13）；
  软件写 `OF=1` 后不再报。本程序不制造溢出——溢出面由 `verification/tb/unit/tb_openpif_pmu.sv`
  与 `verification/testcases/directed/m5_pmu` 覆盖。
- **调试冻结**：`i_pmu_stop = dcsr.stopcount && debug_mode`，调试 halt 时全部计数器停。
- **窗口边界**：PMU 从 `mhpmevent` 生效拍开始计（复位→生效的取指/停顿事件按定义
  计不到，上界 = `t_prog`）；`fin` 与 TB 冻结点差约 35 条落盘 store + tohost。
  整轮（`fin`）含 CoreMark 报告打印，**瓶颈分析看 `cm_window`**（`stop-pre`，
  与 CoreMark 自己的 `g_start_cycle..g_stop_cycle` 同窗口）。
- **探针自身的侵入性**：`0x8000_1800` 落在 `core_matrix` 函数体上（Device 页），
  快照只在 `portable_fini`（报告打印后、tohost 前）写一次；此时矩阵函数不会再执行，
  覆盖安全。写 Device 页是 `+dump` 能读回快照的必要条件。
- **布局敏感性（A/B 实测，`rtl` 不变）**：同一 CoreMark/同 flags/同 RTL，只改链接顺序或前导：
  G(golden)=1,771,111 拍（misp 89,338）；P(本工具旧链接顺序+PMU 前导)=1,710,228（−3.4%，
  misp 78,518）；N(P 的布局、`pmu_arm` 换成**等长同条数** 21 条 no-op)=**1,710,228，逐拍与 P 相同**；
  P2(与 golden 相同 `.o` 顺序 + PMU 前导)=1,758,662（−0.7%）。
  ⇒ −3.4% 来自 `core_bench_state` 等函数被重排（0x8000_2ee2→0x8000_268e）后 BPU/TAGE 别名变化，
  是**布局假象**，不能记作负载/PMU 收益；`verification/testcases/directed/pmu_prof/build.sh` 已固定与 golden
  相同的 `.o` 链接顺序（残留 −0.7% 来自 `_start` 多 4 B 的 PC 索引偏移与数据段 +0x2c0）。
- **口径不是"每指令"**：事件是微架构拍/脉冲；归一用同窗口 `minstret` 与 `mcycle`，
  per-1000-instr 只适合同窗口横向比较，不要跨负载直接比。

## 8. 与 ISS 的差异（定向用例的硬约束）

ISS 侧（`models/iss/internal/cpu/csr_defs.go`）把 PMU 控制面登记为**哑寄存器**：

| CSR | ISS 行为 |
|---|---|
| `mcountinhibit` | 可写，掩码 `0xFFFF_FFFD`（bit1 恒 0）；**不建模禁止递增** |
| `mhpmevent3..31` | 可写，**全 64 位回读**（无掩码） |
| `mhpmevent0/2`、`mhpmcr`、`mhpmsr`、`mhpmer`、`mcounterwen` | 哑寄存器：写什么读什么，永不报非法 |
| `scountinhibit`、`shpmcr`、`shpmsr`、`shpmer` | 同上（0x5C0–0x5CD 哑区） |
| `scountovf` | RO，**读 0** |
| `mhpmcounter3..31` | 可写全 64 位，**不自增** |

因此 `verification/testcases/directed/m5_pmu` 的 signature **只取两边语义一致的观测点**：

1. 只写**定义位**（`mcountinhibit` 写全 1 → 读 `0xFFFF_FFFD`；
   `mhpmevent` 只写 `{63:60}` 与 `{7:0}`；`mhpmcr` 只写 TS/SCE/PMD*/TME）；
2. 不制造真实溢出（ISS 不置 OF），溢出面由单元 TB 覆盖；
3. 不写 `mxstatus.OFINT`（ISS 不建模该位 → 会与 RTL 的 `mhpmevent0/2` 门控分歧）；
4. 不访问 `shpmcounter3..31`（ISS 只登记 0x5F3–0x5FF 的子集）；
5. **不访问** S 视图（`0x5C8–0x5CB`、`0x5E0–0x5FF`）：ISS 侧是哑寄存器，
   既不建模 `SCE` 门控也不建模 `mcounterwen` 逐位授权，且 `0x5C8` 与 `0x320`
   是两份独立存储 → 任何 S 观测都必然分歧。该面由单元 TB 的 T7/T8 覆盖。

## 9. 假设与手册缺陷

| 编号 | 结论 | 依据/理由 |
|---|---|---|
| **A-PMU-1** | 实现 `mhpmcounter3..31` **全部 29 个** | §15.1（p159）说「19..31 并不存在」，但表 15.10（p169）列到 31、表 4.3 也列到 `0xB1F`；两说矛盾时取**更完整**的寄存器表（与 ISS 登记 3..31 一致） |
| **A-PMU-2** | `mcounterwen.MCY/MIR`（bit0/bit2）实现为存储 + 逐位门控 `scountinhibit`，但 `scycle`/`sinstret` 的写转发由 csr 落地；本模块不复述 `mcycle`/`minstret` 存储 | 存储归属见 `plan/wiring_req/pmu.md` §0 |
| **A-PMU-3** | `shpmcr` 用 64 位视图（TS 在 bit63） | §15.3.7 的「S32 时只映射 TS 到 BIT[31]」针对 32 位访问（RV32）；本核 `MXL=2`（RV64），不存在 S32 视图 |
| **A-PMU-4** | `mxstatus.OFINT = bit8`、`SPCE = bit9`，`PMDM/PMDS/PMDU = 13/11/10` | 图 19.28 为位图（A-31）；按 `bitfield_ocr.md#图-19.28` 的字段顺序（…PMDM, RES, PMDS, PMDU, SPCE, OFINT）与表 15.3 的 mhpmcr 位号（13/11/10）交叉推定 |
| **A-PMU-5** | `shpmcounter3..31 = 0x5E3..0x5FF`（= `0x5E0 + n`） | 表 4.7（p66）写 `shpmcounter3 = 0x5F3`，与表 15.11（p170）的 `0x5E3` 冲突；取与 `scycle=0x5E0`/`sinstret=0x5E2`/**U 视图 `0xC00+n`/M 视图 `0xB00+n` 同构**的 15.11 |
| **A-PMU-6** | `scountinhibit` 未授权位的写**保持原值** | §19.5.1.5「写无效」按「该位不变」解释（不是「写 0」）；单元 TB T7 覆盖 |
| **A-PMU-7** | `stimecmp` 比较为 `mtime >= stimecmp`；S/U 访问另需 `mcounteren.TM`（M 态豁免） | §15.3.8 未给比较符；`>=` 与 Sstc 规范一致。TM 门控依据表 15.1（p160）的 TM 位描述，`mcounteren` 只约束低级特权 |
| **A-PMU-8** | `cycle`/`instret` 的溢出用「加一前的值 == 全 1」判定 | 存储不在本模块；`i_mcycle`/`i_minstret` 在加一拍的旧值即回绕前值 |
| **A-PMU-9** | 表 15.9 中无源事件恒 0 | 本 RTL 没有 I/D-UTLB、JTLB、分支预测、RF 发射、各类指令计数器等部件（见 §4.1） |

## 10. 验证证据

| 证据 | 内容 |
|---|---|
| `verification/tb/unit/tb_openpif_pmu.sv` + `verification/tb/unit/run_pmu_unit.sh` | 10 组正/负向检查（复位/claim/WARL/计数/溢出/触发/cycle-instret 门控/S 视图/计数器视图/stimecmp/同拍写优先）；`RESULT PASS` |
| 负向自检 | 删除 `mcountinhibit` 门控 → T3 出 3 个 FAIL；删除 SCE 门控 → T7 出 5 个 FAIL；把 `scountinhibit` 未授权写改成「写 0」→ T7 出 2 个 FAIL |
| `verification/testcases/directed/m5_pmu` | 定向用例（16 槽位 + 3 个自校验累加器，golden = ISS）：Verilator `RESULT PASS 1564` + signature `MATCH` |
| VCS（<EDA_NODE>，模块单 top） | `vcs -full64 -sverilog -timescale=1ns/1ps -top tb_openpif_pmu` → **exit 0**；`simv_pmu` 输出 `RESULT PASS` |
| `utils/rtl_lint.sh` | 全仓 lint：新模块 0 warning / 0 error（汇总行 `errors=0`，剩余 84 warning 均为既有包/模块） |
