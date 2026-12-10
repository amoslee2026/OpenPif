---
title: OpenPif（原 OPENPIF）低功耗管理微架构（openpif_lpm / openpif_icg：WFI 停等 + L2 flush 握手 + ICG）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
updated: 2026-11-13
audience: both
direction: output
tags: [design, mas, lpm, wfi, lowpower, icg, clockgating, ch14, m5]
related_docs:
  - architecture.md
  - assumptions.md
  - mas_cluster.md
  - mas_l2.md
  - mas_pic.md
  - ../plan/wiring_req/lpm.md
  - ../plan/manual_gap_audit/part-C.md
  - ../spec/scope.md
section_meta: []
---

# OpenPif（原 OPENPIF）低功耗管理微架构（ch14）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

## 快速导航

| 章节 | 内容 | 谁需要读 |
|---|---|---|
| §1 | 手册逐节映射 | 评审/交付 |
| §2 | 模块划分与连线 | 接线（`wiring_req/lpm.md`） |
| §3 | 每核 WFI 停等 FSM（状态表 + 时序 + 断言） | core 接线、验证 |
| §4 | L2 flush 握手 / `no_op` / 隔离 | cluster 接线、验证 |
| §5 | ICG 真值表、两态可用、插入点清单 | 综合/PD |
| §6 | 编程模型（MRMR/MSMPR/MRVBR） | 软件、CSR |
| §7 | 验收判据 | 回归门禁 |
| §8 | 差异与 UNKNOWN | 评审 |


> 本文是 `rtl/core/openpif_lpm.sv`（`openpif_core_lpm` / `openpif_cluster_lpm` /
> `openpif_lpm_iso_clamp`）与 `rtl/common/openpif_icg.sv`（`openpif_icg` /
> `openpif_icg_behav` / `gated_clk_cell`）的微架构与验收口径。
>
> **先读这段（范围声明）**：本波落地的是**功能层**的低功耗——
> ①每核 WFI 停等与 `core(x)_pad_lpmd_b`；②cluster 下电前的 L2 硬件清空握手
> （`pad_cpu_l2cache_flush_req` / `cpu_pad_l2cache_flush_done`）；③`cpu_pad_no_op`
> 与顶层 clock-gating 许可；④`iso_en` 在 RTL 的可见效果（调试屏蔽 + 输出钳位）；
> ⑤可替换的 ICG 单元。
> **不**落地：UPF 电源域划分与电源开关（UM §14.1）、`pad_core(x)_rvba`/`MRVBR`
> （CSR 线）、DFT 扫描（INT ch10）、门级 UPF 流程。差异见 §8。

---

## 1. 手册映射（逐节 → 实现位置）

| 手册 | 内容 | 本仓实现 | 状态 |
|---|---|---|---|
| UM §14.1 p153 | 6 个 Power Domain | 不在 RTL（UPF 模板在 `vendor_tb/impl/upf`） | 流程侧，未做 |
| UM §14.2 p154 | 四种模式（Normal / 核心 WFI / 单核下电 / cluster 下电） | Normal、核心 WFI 由 `openpif_core_lpm` 实现；两种下电由 SoC 完成，本仓提供握手 | 部分（M5 范围内完成） |
| UM §14.3 p154 | `WFI → lpmd_b=00`；复位/中断/调试唤醒；snoop **临时**唤醒 | `openpif_core_lpm` 六态 FSM（§3） | **已实现** |
| UM §14.4 p154–155 | 单核下电 8+5+7 步 | 软件侧步骤本仓已有（MSMPR/D-Cache CMO/sync.is）；硬件侧输出 `o_dbg_block`（= `pad_tdt_dm_core_unavail`）与 `iso_en` 的 RTL 效果 | 部分（电源开关属 SoC） |
| UM §14.5 p155–156 | Cluster 下电（硬件清空 L2） | `openpif_cluster_lpm` 的 flush FSM（§4） | **已实现** |
| UM §14.6 p156–157 | 简化场景：整体下电 | 同 §14.5，条件退化为「全核 `lpmd_b=00`」 | **已实现**（同一套逻辑） |
| UM §14.7.1 p157 | MRMR 删除、MSMPR 新增、MRVBR 改为每核私有只读 | MRMR 已删（读 0 写无效）；MSMPR.SMPEN 已实现；MRVBR/`rvba` 未实现 | 部分（MRVBR 归 CSR 线，§6.3） |
| UM §14.7.2 p157 | 三组接口信号 | `o_core_lpmd_b` / `o_cpu_no_op` / flush req-done 全部落地 | **已实现** |
| INT §9.1 p74 | 端口表（含时钟域 `SYS AXIM CLK`、初值） | 全部同域（单时钟域），初值符合（`lpmd_b=2'b11`、`no_op=0`、`done=0`） | **已实现** |
| INT §9.2.1 p75 | 单核 clock gating | FSM 的 `o_core_clk_en` + `openpif_icg`（RTL 用冻结前端等效停核，见 §3.5） | **已实现** |
| INT §9.2.2 p75 | 顶层 clock gating | `o_clk_gate_ok = no_op && 全核 lpmd_b==00` | **已实现** |
| INT §9.2.3 p75 | 单核 power gating | `iso_en`/`o_dbg_block`/钳位单元 | **RTL 侧已实现**，电源属 SoC |
| INT §9.2.4 p76 | 顶层 power gating | 同 §14.5 flush + `no_op` | **已实现** |
| INT §9.3 p76–77 | 退出低功耗握手（中断/调试/snoop；全停时只能靠中断/调试） | `i_wake_irq`（原始待决）/`i_wake_dbg`/`i_snoop_req` 三路 | **已实现** |
| INT §2.7 p21–22 | ICG 替换（上升沿、真值表、FPGA 旁路） | `openpif_icg`（§5） | **已实现** |

---

## 2. 模块划分与连线

```text
                    ┌──────────────────── openpif_core_lpm（每 hart 一份）──────────────┐
 o_retire_vld &      │  ST_RUN → ST_DRAIN → ST_ENTER → ST_HOLD ⇄ ST_SNOOP → ST_WAKE →  │
   insn==WFI ───────→│                                      ↑              │          │
 i_core_quiescent ──→│  ← 排空判据                            └── wake_irq/dbg ────────┘
 i_wake_irq/dbg ────→│                                                              │
 i_snoop_req ───────→│ 输出：lpmd_b / clk_en / wfi_active / front_stall / idle       │
                    └──────────────────────────────────────────────────────────────┘
                                        │ lpmd_b / idle / quiescent
                                        ▼
                    ┌──────────────── openpif_cluster_lpm（一份）────────────────────┐
 i_cpu_l2cache_     │   flush FSM：IDLE → ISSUE（全核 flush-all）→ DONE → RELEASE   │
   flush_req ──────→│   超时：FLUSH_TIMEOUT_CYCLES 后上报 o_flush_timeout 并闭合   │
 i_flush_rdy/done ←→│   派生：o_cpu_no_op / o_cpu_clk_gate_ok / o_dbg_block         │
                    └──────────────────────────────────────────────────────────────┘
```

**时钟域**：全部 `SYS AXIM CLK`（= 本仓的 `i_pll_cpu_clk` / `clk`）。`openpif_core_lpm`
MUST 挂在**未门控**时钟上——关掉的时钟自己看不见唤醒源。

---

## 3. `openpif_core_lpm`：每核 WFI 停等

### 3.1 状态表（as-built）

| 状态 | `lpmd_b` | `clk_en` | `front_stall` | `wfi_active` | `idle` | 进入条件 / 说明 |
|---|---|---|---|---|---|---|
| `ST_RUN` | `2'b11` | 1 | 0 | 0 | 0 | Normal |
| `ST_DRAIN` | `2'b11` | 1 | **1** | 0 | 0 | WFI 已退休，等 `i_core_quiescent`（前端已冻结，在途指令照常做完） |
| `ST_ENTER` | `2'b00` | **1** | 1 | 1 | 0 | 排空完成：**先报 WFI 一拍** |
| `ST_HOLD` | `2'b00` | **0** | 1 | 1 | **1** | 关时钟（真停等） |
| `ST_SNOOP` | `2'b00` | **1** | 1 | 1 | 0 | snoop 临时唤醒：时钟开、**不退出 WFI** |
| `ST_WAKE` | `2'b00` | **1** | 1 | 1 | 0 | 时钟已恢复一拍，下一拍才报 Normal |

不变量（仿真断言 A1–A8，`ifndef SYNTHESIS`）：
1. `lpmd_b ∈ {2'b11, 2'b00}`（**没有中间态**，手册 p157）。
2. 只有 `ST_HOLD` 允许 `clk_en=0`。
3. **进入顺序**：关时钟的那个沿，`lpmd_b` 必须已经报了至少一拍 `00`。
4. **退出顺序**：`lpmd_b` 回到 `11` 时，时钟必须是开的且上一拍也开着。
5. 停等期间的唤醒源 MUST NOT 丢（下一拍时钟必须已恢复）。
6. `ST_SNOOP` 期间 `lpmd_b` MUST 保持 `00`。
7. `idle` 只在 `ST_HOLD` 为 1。
8. `front_stall ≡ (state != ST_RUN)`。

### 3.2 进入 / 退出时序

```text
            WFI 退休
               │
clk        ────┼─────────────────────────────────────────────────────────
state      RUN │ DRAIN          ENTER   HOLD ─────────────── WAKE   RUN
lpmd_b     11  │ 11             00      00                  00     11
clk_en      1  │ 1              1       0                   1      1
front_stall 0  │ 1              1       1                   1      0
idle        0  │ 0              0       1                   0      0
                                  ▲       ▲                   ▲
                          报 WFI ─┘  关钟 ─┘      唤醒→先恢复钟 ─┘
```

* **进入**：`i_wfi_commit`（`o_retire_vld && o_retire_insn==32'h1050_0073`）→ DRAIN
  （前端冻结、等在途指令与总线应答清空）→ ENTER（报 `00` 一拍）→ HOLD（关钟）。
* **退出**：`i_wake_irq`（任一中断**原始待决**）或 `i_wake_dbg` → WAKE（先恢复时钟）
  → RUN（报 `11`）。**顺序不可交换**：先开钟再改状态，否则 SoC 会在时钟还没稳定时
  就看到「已退出」。
* **snoop（临时唤醒）**：`ST_HOLD --i_snoop_req--> ST_SNOOP`，时钟打开、`lpmd_b`
  保持 `00`；snoop 撤掉后回 `ST_HOLD`（重新关钟）。手册 §14.3 明确「临时唤醒…
  不会退出 WFI 模式」。
* **待决中断时的 WFI**：`ST_RUN` 里 `i_wfi_commit && wake_exit` → 不停核，WFI 按
  nop 完成（RISC-V 语义 + INT §9.3）。`ST_DRAIN` 里出现唤醒源同理，直接回 RUN。

### 3.3 为什么「原始待决」而不是「已使能的中断」

INT §9.3 p77：*「当处理器的中断使能位为低时，中断信号仅实现唤醒，并不会使该核心
进入中断服务程序，唤醒之后 CORE 继续执行低功耗之后的指令。」*
因此 `i_wake_irq` MUST 是六路 `i_irq_*` 的**或**（不经 `mie`/`mstatus.MIE` 过滤）。
若接成「已使能」版本，`m5_lpm`（全程 `mie=0`）会永久停死。

### 3.4 snoop 与 SMPEN

`i_snoop_req` 必须是**已经过 SMPEN 过滤**的请求：`openpif_coh` 已保证 `MSMPR.SMPEN=0`
的核既不收 snoop 也不收 CMO（`mas_cluster.md` §4.5）。`openpif_core_lpm` 不再判断
SMPEN——两处判断会产生「谁先谁后」的语义歧义。

### 3.5 RTL 的「停核」= 冻结前端（不是逐寄存器门控）

本仓的核是单时钟域、4 千行的扁平实现，没有「整核单时钟」的边界。因此：

* **功能层**：`o_front_stall`（= 状态非 RUN）或进 `front_stall`，冻结取指与 ID/F
  推进；`ex_advance` 不受影响，所以流水能排空。等效于「核不再执行任何指令」。
* **物理层**：`o_core_clk_en` 是给 ICG 的权威使能。真正的时钟门控在综合/PD 阶段
  按 §5.3 的插入点落地（不在本波逐寄存器替换 `posedge clk`）。

代价：仿真里看不到时钟真的停（功耗收益为 0）；换来的是**不碰 4 千行既有逻辑**、
零回归风险。功能正确性（停/醒时序、`lpmd_b` 顺序）完全可验。

---

## 4. `openpif_cluster_lpm`：L2 flush 握手 / `no_op` / 隔离

### 4.1 flush 握手时序（UM §14.5、INT 表 9.1）

```text
SoC:  req   ____╱──────────────────────────────────────────╲______________
OpenPif: done   ______________╱──────────────────────╲______________________
OpenPif: cmo    ____╱╲_每个 hart 各一次 flush-all（sub=3）_________________
                     ▲ rdy 后撤 vld，等 done
state        IDLE  ISSUE ................. DONE   RELEASE IDLE
```

* `req` 上升沿（**电平检测，不重复触发**）→ `ISSUE`：向**全部** hart 的 CMO 口发
  `vld`（`sub=2'b11` flush-all、`pa=0`），每核 `vld & rdy` 后撤 `vld`（写 `issued_q`）。
* 各核的 `i_flush_done` 逐位累加进 `done_seen_q`；`&done_seen_q` → `DONE`，`done=1`。
* `req` 拉低 → `RELEASE`（`done=0`）→ `IDLE`。手册：`req` 拉低后**下一个**时钟周期
  `done` 变低。
* `req` 在 `DONE` 期间保持高：`done` 保持 `1`（SoC 没看够就继续看）。

### 4.2 超时保护（手册没有，本地死锁保护）

* 计数器在 `ISSUE` 累加；到 `FLUSH_TIMEOUT_CYCLES`（默认 1024，cluster 建议 4096）：
  * `o_flush_timeout` 置 1（**粘滞**，`req` 拉低后清除）——MUST 上报 SoC/软件，
    因为此时 L2 可能仍有脏行；
  * `TIMEOUT_FORCE_DONE=1`（默认）：放弃剩余 CMO 并强行闭合 `done` 握手，让下电
    流程能继续（下电本身就会丢数据，死等更糟）；
  * `TIMEOUT_FORCE_DONE=0`：只上报，由 SoC 自己拉低 `req` 退出。
* `force_done` **只在 `ISSUE` 状态有效**：一旦进 `RELEASE`，`done` 必须按手册时序落低
  （早期版本把 `force_done` 做成电平，导致 `req` 拉低后 `done` 多保持一拍——被
  仿真断言 B1 抓到，已修）。

### 4.3 `no_op` 与顶层 clock gating

```text
o_no_op       = (&i_core_idle) && (&i_core_quiescent) && !flush_busy
o_clk_gate_ok = o_no_op && (&{i_core_lpmd_b[h] == 2'b00})
```

* `no_op` 是**电平**、复位初值 0（INT 表 9.1）。
* 为何还要 `!flush_busy`：flush 期间 L2 正在写回/失效，显然不是「空闲」。
* `o_clk_gate_ok` 是 INT §9.2.2 的关 `pll_cpu_clk` 条件；比 `no_op` 多要求
  「全核 `lpmd_b==00`」，因为存在「核已 idle 但还没报 WFI」的一拍窗口。
* 断言：`no_op ⇒ 全核 idle && quiescent`；`clk_gate_ok ⇒ no_op && 全核 lpmd=00`。

### 4.4 隔离（`iso_en`）

* `i_core_iso_en[h] | i_cluster_iso_en → o_iso_en_eff[h]`；
* `o_dbg_block[h] = o_iso_en_eff[h]`（= `pad_tdt_dm_core_unavail[x]`，UM §14.4 系统
  步骤 2 / INT §9.2.3 步骤 1）；
* `o_iso_active = |iso_en`，观测用；
* 输出钳位由 `openpif_lpm_iso_clamp #(.W(n), .CLAMP_VAL(v))` 承担（默认钳 0），
  推荐挂在被下电核的 `dmem_req_*` 与 `retire_*` 上（`wiring_req/lpm.md` §2.5）。

---

## 5. ICG（`openpif_icg`）与时钟门控网络

### 5.1 真值表与拓扑（INT 图 2.12）

```text
      ┌─────────────┐
i_clk ─┤             │
      │ 低相位锁存  ├── en_l ──┐
i_en ─┤ (latch)     │          ├─ AND ── o_clk
      └─────────────┘          │
i_test_en ── OR ──→ en_l       │
                       i_clk ──┘
```

| `i_clk` | `i_en \| i_test_en` | `o_clk` |
|---|---|---|
| 0 | x | 0（latch 透明，跟踪使能） |
| 1 | 0 | 0 |
| 1 | 1 | 1 |

关键：使能在**高相位**变化不会产生毛刺（latch 在高相位不透明）；输出时钟的上升沿
只在使能已稳定为 1 时出现。仿真检查：`o_clk` 不得在 `i_clk=0` 时为 1；`o_clk` 的
上升沿时 `en_l` 必须为 1（抓「被改坏成组合 AND」）。

### 5.2 两态可用（验收要求）

| 编译条件 | 实现 | 用途 |
|---|---|---|
| 默认（仿真） | `openpif_icg_behav`（与单元同一 latch+AND 拓扑）+ `ifndef SYNTHESIS` 协议检查 | RTL 仿真：拓扑与综合**逐门一致**，且能抓毛刺 |
| `+define+SYNTHESIS`（无工艺单元） | 例化 `openpif_icg_cell`（**行为替身单元**：端口/真值表与工艺 ICG 一致，`OPENPIF_RAM_MACRO` 风格） | 综合/门级/LEC 可用；集成时把 filelist 里的 `openpif_icg_cell` 换成工艺单元（RTL 不动） |
| `+define+OPENPIF_ICG_TECH_CELL` | 例化 `OPENPIF_ICG_TECH_CELL u(.CP,.E,.TE(1'b0),.Q)` | 工艺库 ICG（`INST_LIB/gated_clk_cell.v` 的替换点，INT §2.7.1/图 2.13） |
| `+define+OPENPIF_ICG_BYPASS` | `assign o_clk = i_clk` | FPGA / 门级旁路（INT §2.7.3） |

`i_test_en` 与使能**或**后再进单元（不经过工艺单元的 `TE` 引脚），保证两种态的行为
一致（各家的 `TE` 语义不同）。`gated_clk_cell` 是同语义的厂商名兼容壳。

### 5.2.1 商用 lint 的预期命中（1 条，需 waiver）

`openpif_icg_behav` 的 `always_latch`（`rtl/common/openpif_icg.sv`）是**唯一**的
锁存器：这是上升沿 ICG 的定义本身，不是缺陷。商用 lint（vc_static / SpyGlass）
会命中一次 latch 推断规则，签核时 MUST 用**单站点**（`scope=file`）waiver 覆盖，
建议台账条目：

| 字段 | 值 |
|---|---|
| rule | 对应引擎的「推断锁存器」规则（vc_static `InferLatch` / SpyGlass `LATCH`） |
| scope | `file` → `rtl/common/openpif_icg.sv` |
| expected_sites | 1（`openpif_icg_behav` 的 `en_l`） |
| reason | 上升沿 ICG 的正确实现是「低相位锁存使能 + 与时钟」（INT 图 2.12/2.13）。改成组合 AND 会引入使能毛刺；改成上升沿触发器会在高相位改变使能而截断/加宽时钟脉冲。锁存器**只**在 `i_clk=0` 期间透明，输出时钟的上升沿只在使能稳定为 1 时出现。 |
| verification | `verification/tb/unit/run_lpm_unit.sh` 的 I1–I4（含高相位撤使能的毛刺检查）+ `--negative` 的 `inject=glitch_icg`（组合 AND 必须被检出）；Verilator `-Wall` 0 warning。 |

> 本波只交付该单元与单测；台账（`utils/commercial_lint_waivers.json`）的增补
> MUST 在 <EDA_NODE> 两引擎复核时由门禁 owner 完成（台账要求「新增条目同时重跑两引擎」）。

### 5.4 仿真 / 综合等价性判据

**命题**：对合法激励（使能只在**时钟低相位之外可预期地**变化，即由同一时钟域寄存器
驱动、在 `posedge` 之后更新），以下两种实现逐拍等价：

| | 实现 |
|---|---|
| A（综合后形态） | 寄存器挂在 `openpif_icg` 的输出时钟上：`always_ff @(posedge gclk) q <= q + 1` |
| B（仿真等价模型） | 寄存器挂在原时钟上并带使能：`always_ff @(posedge clk) if (en) q <= q + 1` |

**为什么成立**：`openpif_icg` 在**低相位**锁存使能，所以第 *n* 拍 `posedge` 之后变化的
使能，最早作用在第 *n+1* 拍 `posedge` 的门控上；B 在第 *n+1* 拍 `posedge` 采样到的
也是同一个值。两边的「使能生效相位」相同 ⇒ 边沿数与数据完全一致。

**判据（已自动化，`verification/tb/unit/tb_openpif_lpm.sv` 的 EQ1a/EQ1b）**：使能每拍翻转一次，
连续 8 拍逐拍比较 `eq_gated_q == eq_en_q`。任一模型把使能的生效相位搞错（例如把
低相位锁存换成上升沿触发器、或换回组合 AND），EQ1b 立刻分叉。

**推论**：RTL 里对「门控后时钟」下寄存器的任何仿真结果，可以直接当作用
`always_ff @(posedge clk) if (en)` 建模的结果来解释；反之亦然。这也是本仓
「不逐寄存器插入 ICG」在功能上安全的原因。

### 5.3 插入点清单（综合/PD 阶段用，本波不逐寄存器替换）

| 域 | 建议的 ICG 使能 | 说明 |
|---|---|---|
| 每核寄存器阵列（IF/ID/EX/MEM/WB） | `openpif_core_lpm.o_core_clk_en` | `ST_HOLD` 时整核关钟 |
| 每核 L1I/L1D 标签阵列读口 | 同上 | 与核同域（INT p53「L2 与核同频」） |
| L2 数据/标签阵列 | `~(|i_core_lpmd_b) ? 0 : 1`（全核 WFI 时关） | 顶层 clock gating（INT §9.2.2） |
| DM/PIC | `~dm_dmactive` / `~irq_pending` | 与 ch13/ch10 的 clock gating 一起做 |
| 复位后初始化 | `init_busy`（`openpif_l2` 已有） | 只关「必然空闲」的子树 |

**本波不插入**：逐寄存器 ICG 会改动 4 千行；`rtl_lint` 与回归都失去可比性。ICG 的
价值在 PPA，属综合/PD 门禁（`plan/sdc.md` 的 `create_clock_gating_check`）。

---

## 6. 编程模型（ch14 §14.7）

### 6.1 MRMR（机器模式复位寄存器）——已删

`mrmr`（0x7C6）的地址在实现集内 ⇒ 读 0、写无效、**不上报异常**（A-30 哑寄存器口径，已核）。注意 A-217 的「未实现地址 → 非法指令」只作用于实现集**外**地址，不适用于本条。

### 6.2 MSMPR（`0x7F3`）——已实现

`bit[0] = SMPEN`，复位 0；`openpif_csr.sv:904` 已有；`openpif_coh` 据此决定是否广播。
**下电前软件 MUST 清 SMPEN**，上电后开 D-Cache/MMU 之前 MUST 置 1（UM §14.7.1）——
这是软件契约，RTL 不代替。

### 6.3 MRVBR / `pad_core(x)_rvba[39:1]`——未实现（不在本波）

手册要求：每核私有、**MRO**（只读）、初值由引脚 `pad_core(x)_rvba[39:1]` 决定
（`{rvba, 11'b0}`）。当前 `RESET_PC` 是 elaboration 期参数（`openpif_cluster`）。
落地需要：core 顶层加 `i_core_rvba[39:1]` 端口 + CSR 加 MRVBR（只读，复位值来自引脚）
+ cluster 加 `i_core_rvba[N_HART][39:1]`。归 CSR 线（A-C-10），`mas_lpm.md` 只记录语义。

---

## 7. 验收判据（M5-LPM）

| 层 | 判据 | 命令 |
|---|---|---|
| 模块 | 66 项检查全 PASS（L1–L8 停/醒时序、C1–C4 flush/no_op/隔离、I1–I4 ICG、EQ1 等价性） | `bash verification/tb/unit/run_lpm_unit.sh` |
| 检查器有效性 | 3 个故障注入**各自**变红 | `bash verification/tb/unit/run_lpm_unit.sh --negative` |
| 架构 | WFI 停等 + 定时器唤醒 + 3 轮往返，signature MATCH | `bash utils/rtl_sim.sh --case m5_lpm` |
| 零退化 | 既有定向回归逐例 PASS、signature MATCH | `bash utils/regress.sh` |
| 静态 | lint 0 warning / 0 error（新增文件把断言关在 `ifndef SYNTHESIS` 里） | 见 `plan/commercial_lint.md` |

**负向自检的三个注入**（证明检查器不空转）：
1. `+inject=stuck_drain`：`i_core_quiescent` 恒 0 → WFI 永远进不了 `ST_HOLD`（L2b/L2c 红）；
2. `+inject=glitch_icg`：用组合 AND 代替 latch 型 ICG → 高相位撤使能时输出被截断（I3b 红）；
3. `+inject=no_flush_done`：各核 flush done 恒 0 → 只能靠超时闭合（C2 红）。

---

## 8. 差异与 UNKNOWN（诚实清单）

| 项 | 手册 | 本仓 | 影响 |
|---|---|---|---|
| 时钟域 | `SYS AXIM CLK`（与 `axim_clk_en` 分频配合） | 单时钟域，不做分频 | 低功耗分频属 SoC（INT §5.3） |
| 核内时钟门控粒度 | 「关闭核心内部绝大多数寄存器时钟」 | RTL 用冻结前端等效；ICG 只在单元级提供 | 仿真无功耗收益；PPA 属综合/PD |
| 电源域/电源开关 | 6 个 domain | 无 UPF 实例化 | 流程侧，`vendor_tb/impl/upf` 为模板 |
| `pad_tdt_dm_core_unavail` | 由 SoC 置高 | 本仓由 `iso_en` 派生（`o_dbg_block`） | 语义等价；SoC 若自己产生，接 `i_core_iso_en` 即可 |
| flush 超时 | 未定义 | 本地 `FLUSH_TIMEOUT_CYCLES` 保护 + 上报 | 新增行为，MUST 上报，不得静默 |
| `cpu_pad_no_op` 的口径 | 「L2 Cache 无未完成的传输」 | 用「核排空且 CMO 口静默」近似（`lpm_quiescent`） | 保守（偏晚），不会提前报空闲 |
| MRVBR / `rvba` | 每核私有 MRO | 未实现（`RESET_PC` 参数） | 见 §6.3，归 CSR 线 |
| 复位唤醒 | WFI 可被复位唤醒 | 复位直接回 `ST_RUN`（异步置位） | 符合 |
| 全停时只能靠中断/调试唤醒 | INT §9.3 | `i_snoop_req` 在 `ST_HOLD` 也会临时唤醒 | **比手册宽**：单核全停时若收到 snoop 会短暂开钟（无 SMPEN 时顶层不发，实际不可达） |

---

## 9 需求表（REQ）

> 只列**本 MAS 冻结、可独立验证**的能力断言（判据见 §10）。WFI/下电握手的**系统级语义**
> 已由 `mas_backend.md` 的 `REQ-BE-CL-02`（`AC-CL-04`、`AC-CL-06`、`AC-CL-08`）覆盖，
> 本文只补模块级细节（状态机顺序、超时、ICG、钳位），不重复建语义等价条目（见 §10.1）。
> 手册未定义/流程侧内容（UPF、电源开关、`rvba`、核内 ICG 插入）不进本表。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-LPM-CORELPM-01` | 六态 FSM：`RUN→DRAIN→ENTER→HOLD ⇄ SNOOP →WAKE→RUN`；`i_wfi_commit`（退休 `0x1050_0073`）触发一次进入序列 | CORELPM | `AC-LPM-01` |
| `REQ-LPM-CORELPM-02` | 排空：进 `DRAIN` 后 `front_stall=1`（冻结取指与 ID/F），必须等 `i_core_quiescent` 才进 `ENTER`；`ex_advance` 不受影响 | CORELPM | `AC-LPM-02` |
| `REQ-LPM-CORELPM-03` | `lpmd_b` 只取 `2'b11`/`2'b00`（无中间态）；关时钟的那个沿之前 `00` 已报至少 1 拍 | CORELPM | `AC-LPM-03`、`AC-CL-04` |
| `REQ-LPM-CORELPM-04` | 退出顺序：先恢复时钟再报 `11`（`WAKE` 恰 1 拍）；唤醒源不被丢弃 | CORELPM | `AC-LPM-04` |
| `REQ-LPM-CORELPM-05` | 唤醒源为**原始待决**：`i_wake_irq` = 六路 `i_irq_*` 的或（不经 `mie`/`mstatus.MIE`），另加 `i_wake_dbg` | CORELPM | `AC-LPM-05` |
| `REQ-LPM-CORELPM-06` | 待决中断时的 WFI：`RUN`/`DRAIN` 见 `wake_exit` → 不停核，WFI 按 nop 退休 | CORELPM | `AC-LPM-06` |
| `REQ-LPM-CORELPM-07` | snoop 临时唤醒：`HOLD→SNOOP` 开钟且 `lpmd_b` 保持 `00`，snoop 撤销后回 `HOLD`；不改变 WFI 状态 | CORELPM | `AC-LPM-07`、`AC-CL-04` |
| `REQ-LPM-CORELPM-08` | 不变量：`clk_en=0` 只在 `HOLD`；`idle` 只在 `HOLD`；`front_stall ≡ (state != RUN)`；异步复位直接回 `RUN` | CORELPM | `AC-LPM-08` |
| `REQ-LPM-CLULPM-01` | flush 发起：`i_cpu_l2cache_flush_req` 上升沿触发一次（电平检测、不重复触发），向**全部** hart 的 CMO 口发 `vld` + `sub=2'b11` + `pa=0`，`vld&rdy` 后撤 `vld` | CLULPM | `AC-LPM-09`、`AC-CL-06` |
| `REQ-LPM-CLULPM-02` | `done` 的聚合与释放：`&done_seen_q` → `DONE`（`done=1`）；`req` 保持高则 `done` 保持；`req` 拉低后**下一拍** `done` 落低 | CLULPM | `AC-LPM-10`、`AC-CL-06` |
| `REQ-LPM-CLULPM-03` | 超时保护：`ISSUE` 计数到 `FLUSH_TIMEOUT_CYCLES` → `o_flush_timeout` 粘滞（`req` 拉低后清）；`TIMEOUT_FORCE_DONE=1` 时强行闭合 `done`，且 `force_done` 只在 `ISSUE` 状态有效 | CLULPM | `AC-LPM-11` |
| `REQ-LPM-CLULPM-04` | `o_no_op = &i_core_idle && &i_core_quiescent && !flush_busy`（电平、复位 0）；`o_clk_gate_ok = o_no_op && 全核 lpmd_b==2'b00` | CLULPM | `AC-LPM-12`、`AC-CL-08` |
| `REQ-LPM-CLULPM-05` | 隔离：`i_core_iso_en[h] OR i_cluster_iso_en → o_iso_en_eff[h]`；`o_dbg_block[h]=o_iso_en_eff[h]`；`o_iso_active = 任一 iso_en 为 1` | CLULPM | `AC-LPM-13`、`AC-CL-06` |
| `REQ-LPM-ISOCLAMP-01` | `openpif_lpm_iso_clamp #(.W,.CLAMP_VAL)`：`iso_en=1` 时输出钳到 `CLAMP_VAL`（默认 0），否则直通 | ISOCLAMP | `AC-LPM-14` |
| `REQ-LPM-ICG-01` | ICG 真值表：`i_clk=0` → `o_clk=0`；输出高电平仅在 `i_clk=1` 且使能（`i_en OR i_test_en`）为 1 时；使能经低相位锁存，高相位变化不产生毛刺 | ICG | `AC-LPM-15` |
| `REQ-LPM-ICG-02` | 四种编译分支（默认 behav / `SYNTHESIS` / `OPENPIF_ICG_TECH_CELL` / `OPENPIF_ICG_BYPASS`）端口与真值表一致 | ICG | `AC-LPM-16` |
| `REQ-LPM-ICG-03` | 等价性：门控时钟下的寄存器与 `posedge clk && en` 模型逐拍等价（使能每拍翻转，连续 8 拍相等） | ICG | `AC-LPM-17` |

## 10 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-LPM-01` | 六态迁移 | WFI 退休后状态序列为 `RUN→DRAIN→ENTER→HOLD`；唤醒后 `HOLD→WAKE→RUN`；无跳态（Snoop 除外） | UM §14.3 p154；MAS §3.1 |
| `AC-LPM-02` | 排空条件 | `i_core_quiescent=0` 时停在 `DRAIN`（单拍最多前进一级）；置 1 后下一拍进 `ENTER`；`DRAIN` 期间 `front_stall=1` 且 `ex_advance` 不受门控 | MAS §3.1、§3.5 |
| `AC-LPM-03` | `lpmd_b` 编码与顺序 | `lpmd_b` 取样集合 ⊆ {`2'b11`,`2'b00`}；`clk_en` 首次为 0 的沿之前，`lpmd_b=00` 已持续 ≥1 拍 | UM §14.7.2 p157；MAS §3.1（不变量 1、3） |
| `AC-LPM-04` | 退出顺序 | `lpmd_b` 回 `11` 的那一拍 `clk_en=1`，且其前一拍 `clk_en` 也为 1（`WAKE` 恰 1 拍） | UM §14.3 p154；MAS §3.1（不变量 4） |
| `AC-LPM-05` | 原始待决唤醒 | `mie=0`/`mstatus.MIE=0` 时任一 `i_irq_*` 置位即离开 `HOLD`（先开钟）；`i_wake_dbg` 单独有效亦离开 | INT §9.3 p76–p77 |
| `AC-LPM-06` | 待决中断的 WFI | `RUN` 中 `i_wfi_commit` 与唤醒源同拍 → 不进 `DRAIN`（或 `DRAIN` 中直接回 `RUN`），执行流继续，无停核 | INT §9.3 p77；MAS §3.2 |
| `AC-LPM-07` | snoop 临时唤醒 | `HOLD` 中 `i_snoop_req=1` → `clk_en=1` 且 `lpmd_b` 保持 `00`；撤销后回 `HOLD`（`clk_en=0`、`idle=1`） | UM §14.3 p154；MAS §3.2、§3.4 |
| `AC-LPM-08` | 不变量与复位 | 全过程中 `clk_en=0` 仅出现在 `HOLD`；`idle` 仅在 `HOLD` 为 1；`front_stall` 与 `state != RUN` 逐拍相等；复位后 1 拍进 `RUN`（`lpmd_b=11`） | MAS §3.1（不变量 2、7、8） |
| `AC-LPM-09` | flush 发起 | `req` 上升沿后各 hart 的 CMO 口各出现**一次** `vld`（`sub=3`、`pa=0`），`vld&rdy` 后 `vld` 撤销；`req` 保持高不重复发起 | UM §14.5 p155–p156；INT 表 9.1 p74 |
| `AC-LPM-10` | `done` 聚合 | 全部 hart 的 `i_flush_done` 到位后 `done=1`；`req` 保持高时 `done` 保持 1；`req` 拉低后下一拍 `done=0` | UM §14.5 p155–p156 |
| `AC-LPM-11` | 超时保护 | 注入「`flush_done` 恒 0」→ 到 `FLUSH_TIMEOUT_CYCLES` 时 `o_flush_timeout=1`、`done` 由 `force_done` 闭合；进 `RELEASE` 后 `done` 按手册落低（不多保持一拍） | MAS §4.2（手册未定义，本地保护） |
| `AC-LPM-12` | `no_op`/`clk_gate_ok` | 任一 hart `idle=0` 或 `quiescent=0` 或 `flush_busy=1` → `o_no_op=0`；`o_clk_gate_ok` 额外要求全核 `lpmd_b=00`；复位后两者均为 0 | INT §9.2.2 p75；INT 表 9.1 p74 |
| `AC-LPM-13` | 隔离与调试屏蔽 | `i_core_iso_en[h]` 或 `i_cluster_iso_en` 置 1 → `o_iso_en_eff[h]=1`、`o_dbg_block[h]=1`；全 0 时 `o_iso_active=0` | UM §14.4 p154–p155；INT §9.2.3 p75 |
| `AC-LPM-14` | 钳位单元 | `iso_en=1` 时输出恒为 `CLAMP_VAL`（默认 0，逐位）；`iso_en=0` 时输出等于输入 | MAS §4.4（手册出处见该节） |
| `AC-LPM-15` | ICG 真值表 | `i_clk=0` 时 `o_clk` 恒 0（无论使能）；`i_clk=1` 且使能 1 时 `o_clk=1`，否则 0；高相位撤使能不产生额外边沿（毛刺检查 I3b） | INT 图 2.12/2.13；INT §2.7 p21–p22 |
| `AC-LPM-16` | 两态可替换 | 默认（`openpif_icg_behav`）与 `+define+SYNTHESIS`（`openpif_icg_cell`）两分支在同一激励下 `o_clk` 逐拍相同；`OPENPIF_ICG_BYPASS` 分支 `o_clk=i_clk` | INT §2.7.1、§2.7.3 |
| `AC-LPM-17` | 等价性 | 使能每拍翻转，连续 8 拍比较门控后时钟上的寄存器值与 `posedge clk && en` 模型一致（EQ1a/EQ1b） | MAS §5.4 |

### 10.1 未决（不进 REQ）

1. **UPF 电源域与电源开关**（UM §14.1 p153 的 6 个 domain）：属流程侧（模板在 `vendor_tb/impl/upf`），RTL 内无可判定对象，故 `lpmd_b`/`iso_en` 之外没有电源域需求。
2. **`MRVBR`/`pad_core(x)_rvba[39:1]`**（§6.3）：归 CSR 线（A-C-10），当前用 `RESET_PC` elaboration 参数占位；地址语义未落地 ⇒ 无法写出可失败判据，也不改 `AC-CL-05`（上电后从 `rvba` 启动）的归属。
3. **时钟域分频**（手册 `SYS AXIM CLK` 与 `axim_clk_en`）：本仓单时钟域、不做分频，属 SoC（INT §5.3）。
4. **核内 ICG 粒度**（「关闭核心内部绝大多数寄存器时钟」）：本波不逐寄存器插入 ICG（§5.3 末），仿真无功耗收益；PPA 需求属综合/PD 门禁，不是本模块的可判定能力。
5. **`pad_tdt_dm_core_unavail` 的产生方**：本仓由 `iso_en` 派生（`o_dbg_block`，`AC-LPM-13`）；若 SoC 自己产生则接 `i_core_iso_en`，两种接法的极性/时机待集成确认，故不写成「必须由本模块产生」的需求（链到 `AC-CL-10`）。
6. **`cpu_pad_no_op` 的口径**：手册要求「L2 Cache 无未完成的传输」，本仓用「核排空且 CMO 口静默」（`lpm_quiescent`）近似，判据只保证**保守偏晚**（不会提前报空闲），精确口径不进 REQ。
7. **`MSMPR.SMPEN`**（§6.2）：RTL 在 `openpif_csr`（`AC-CL-07` 已覆盖 =0 时不发 snoop）；`openpif_core_lpm` 不重复判断，故本文不建 SMPEN 需求。
8. **`ST_HOLD` 时 snoop 也会临时唤醒**（§8 最后一行，比手册宽）：无 SMPEN 时顶层不发，实际不可达；作为差异记录，不作为需求。
9. **共享（不重复建条目）**：`lpmd_b=00` 与「snoop 后仍在 WFI」（`AC-CL-04`）、`flush_req→flush_done→no_op` 的握手顺序与掉电前钳位（`AC-CL-06`）、`no_op` 在 L2 有未完成传输时为 0（`AC-CL-08`）已由 `mas_backend.md` 的 `REQ-BE-CL-02` 覆盖 —— 本文新增的 LPM 需求只在模块级补细节（状态顺序、超时、ICG、钳位单元），语义等价的部分不新建 REQ。
