---
title: "utils/perf_breakdown.sh 设计：把重叠桶去重成互斥归因（只设计，不实现）"
type: reference
purpose: api
audience: llm
direction: output
status: draft
version: "1.0.0"
created: "2026-11-26"
updated: "2026-11-26"
tags: [tooling, perf, attribution, tma, interval, confidence-interval]
related_docs:
  - "perf_timing_flow.md"
  - "../../reports/experiment/perf_methodology.md"
  - "../../plan/ongoing/exploration_perf.md"
  - "../../rtl/core/openpif_perfmon.sv"
section_meta: []
---

# `utils/perf_breakdown.sh` —— 设计方案

> **状态：仅设计**。本文不含也不授权任何实现；`utils/` 当前不得改动。
> 目标：把 `mispredict`（57.5%）、`lduse`（61.8%）、`backend_stall`（22.4%）、`fetch_stall`（5.6%）
> 这四个**互相重叠**的电平计数，转成**一棵互斥树**，每项输出「浪费拍数 / 占比 / 置信区间 / 是否可加」。

## 快速导航

| 我需要… | 去 |
|---|---|
| 它解决什么问题、不解决什么 | §0 |
| 输入日志与降级策略 | §1 |
| 互斥树的数据模型 | §2 |
| 算法（Level-0 校验 → Level-1 仲裁 → 重叠修正 → 区间） | §3 |
| **`[pmu]` 字段 → 算法输入 映射表** | §4 |
| 输出格式与 CLI | §5 |
| 需要新增的 Tier-B 计数器（精确信号） | §6 |
| 自测与验收 | §7 |

---

## 0 问题与非目标

### 0.1 问题

同一份 i10 日志里：`mispredict` 折 10 拍 = 967,580（57.51%）、`lduse`=1,039,313（61.78%）、
`backend_stall`=376,373（22.37%）、`fetch_stall`=94,157（5.60%）`[本仓日志: logs/perf/rtl/latest/run/sim.log:3342-3346]`。
四者相加 147%，但 `cycles` 只有 1,682,351。原因是**它们是对同一批拍的不同属性打标**，不是四块地。

要回答的问题只有一个：**「如果消除 X，能省多少拍，置信区间多少，且不与 Y 的收益重复计算」**。

### 0.2 非目标

- 不做性能预测（不猜改完之后的 cycles）；
- 不做 hotspot 的指令级归因（那是 ISS trace / `+sq` 探针的事）；
- 不重算 PMU 软件计数（`utils/pmu_prof.sh` 已覆盖，本工具只读它的产物做交叉校验）。

---

## 1 输入与降级

### 1.1 必需/可选输入

| 输入 | 来源行 | 必需 | 缺失时 |
|---|---|---|---|
| `[perfmon]` 终值行 | `verification/tb/core/tb_openpif_core.sv:1612-1617` | **必需**（`--strict`） | 只能出"事件率表"，不出拍数树；退出码 3 |
| `[pmu]` + `[pmu-dedup]` + `[cat]` | 默认运行即有 `sim.log:3341-3372` | 必需 | 退出码 2（输入不全） |
| `[wh2]` | `+wh2` | 可选 | Level-1 的 `struct` 细分降级为 `unattributed` |
| `[fe3b]` | `+fe3b` | 可选 | `robempty` 的时间分布降级 |
| `[lu]` | `+lu` | 可选 | load-use 只能用 `[pmu] lduse` 电平台，`e2_*` 缺失 |
| `[perfmon]` 每 100k 拍的窗口行 | `+perfmon` | 可选 | 比例类指标的 Wilson 区间降级为"不提供" |
| `result.json` | `run/result.json` | 可选 | 用 `[pmu] cycles` |

**生成命令**（与方法论 E-0 同一条）：

```bash
bash utils/run_core_rtl.sh --elf testbenchs/coremark-xpack-i10/coremark.elf \
  --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$( { find rtl -name '*_pkg.sv'|sort; \
  find rtl -name '*.sv' ! -name '*_pkg.sv'|sort; } | tr '\n' ' ')" \
  --max-cycles 60000000 --mem-latency 1 --jobs 48 --threads 8 --no-trace \
  --tohost-expect 11 --min-retired 10000 \
  --plusarg +perfmon --plusarg +wh2 --plusarg +fe3 --plusarg +fe3b --plusarg +lu \
  --log-dir logs/perf/rtl/bd-i10
```

### 1.2 降级必须**可见**

任何一项降级都要在输出里留 `degraded=[...]` 并把该节点标 `ci=[null,null]`。
"缺数据但看起来像 0"是本工具最危险的失败模式（与 `SC-1-03` 的"解析失效当结论"同类）。

---

## 2 数据模型：一棵树 + 一张重叠矩阵

```text
cycles ─┬─ issue            (可加)
        ├─ robempty          (可加)
        │   ├─ robempty.misp_window    （重定向后 0-2 拍）
        │   ├─ robempty.fill_window    （3-4 拍，含"派发当拍"）
        │   └─ robempty.other
        ├─ ne                (可加)
        │   ├─ ne.rob_lo (≤3) / ne.rob_hi
        │   └─ ne.unattributed
        ├─ struct            (可加)
        │   ├─ struct.lduse            （依赖：在飞 load）
        │   ├─ struct.dep_other        （依赖：其它长延迟）
        │   ├─ struct.port             （有全就绪项却无 grant）
        │   └─ struct.unattributed
        └─ redir_cyc         (可加)
            ├─ redir_cyc.misp
            └─ redir_cyc.other_src
```

节点属性（每个节点必带）：

| 属性 | 取值 | 语义 |
|---|---|---|
| `level` | 0/1/2 | 树深度；只有**同一父节点的兄弟**可以相加 |
| `additive` | 1/0 | 1 = 可进拍数预算；0 = 独立指标（事件率、slot 口径、交叉校验） |
| `parent` | 节点 id | 上界约束：子树和 ≤ 父节点 |
| `evidence` | 字段名列表 | 每个数字都能指回日志字段 |
| `ci` | `[lo, hi]` | 见 §3.5 |

**重叠矩阵**（不参与求和，只用于解释与审计）：`(misp × lduse)`、`(misp × fetch)`、`(lduse × issue)`、
`(backend_stall × struct)` … 每个格子给"实测交集拍数"或 `n/a`。

---

## 3 算法

### 3.1 Level-0：照抄 TMA 的"每拍恰好一类" + 本仓断言

TMA 的定义是「each pipeline slot is classified into **exactly one** of these four categories」
`[依据: 台账 EP-1｜Yasin, ISPASS 2014；Intel VTune 官方文档]`。本仓的对应物是 `openpif_perfmon` 的
五桶划分与断言 A1/A1b `[本仓: rtl/core/openpif_perfmon.sv:374-382]`。

算法：

```text
read issue, robempty, ne, struct, redir_cyc, cycles
assert issue + robempty + ne + struct + redir_cyc == cycles     # A1
assert iq_empty == robempty + ne                                # A1 的推论
assert robempty_bdry + rob_iq_gap + iq_empty == robempty + ne    # A1b
```

任一等式不成立 ⇒ **不输出树**，输出 `invariant_violation` 与差值（这类失败通常是探针口径漂移，
不是性能问题）。硬件侧已有同样断言，软件侧再断言一次是为了防"日志被截断/字段错位"。

### 3.2 Level-1：单原因仲裁（专利做法 + 显式代价）

硬件"同拍只记一个原因"是专利 `US8635436B2` 的核心：用 next-to-finish indicator 选最老未完成指令，
把该拍的 stall counter **清零并累加到唯一一个** stall reason 上
`[依据: 台账 EP-1｜US8635436B2 权利要求 1；说明书中 "stopping a stall counter … accumulates the current count
in the counter assigned to the at least one stall reason"]`。

本工具在软件侧实现这条规则，仲裁顺序与方法论 §2.4 完全一致（**同一份优先级，两处不能各写一套**）：

```text
for each cycle in nontrivial_set:
    reason =
        redirect                     ? REDIR
      : rob_count == 0               ? ROBEMPTY
      : iq_empty                     ? NE
      : lduse && !iq_empty           ? STRUCT_LDUSE     # lduse ⇒ !iq_empty（见下）
      : ready_noissue                ? STRUCT_PORT
      :                                STRUCT_DEP
```

**关键恒等式（可机检，用来证明 lduse 只在两处出现）**：
`o_evt_lduse` 的判据是「存在 `valid_q[i]` 的项且其源生产者是在飞 load」
`[本仓: rtl/issue/openpif_iq.sv:375-379]`；`valid_q[i]` 存在 ⇒ IQ 非空 ⇒ `iq_empty=0`。
而 `robempty`/`ne` 都要求 `iq_empty`（`ne` 显式要求，`robempty` 由 A1 推论）。
⇒ **`lduse ∩ robempty = lduse ∩ ne = 0`**，`lduse` 只可能落在 `struct`、`redir_cyc` 与 `issue` 三个桶里。
这条恒等式把"61.8% 的 lduse 怎么去重"从 5 选 1 降成 3 选 1，且能直接写成断言。

### 3.3 非可加指标 → 派生量（单独一节，永不进和）

| 指标 | 为什么不可加 | 正确用法 |
|---|---|---|
| `mispredict` 惩罚 | 惩罚拍与 `robempty/ne/struct` 是同一批拍 | 用"每次重定向的恢复窗口"计数（§3.4），与桶**取交集**而不是相加 |
| `lduse` | 电平台（一个拍里 128 个项都可能等 load） | 只在与 `struct`/`issue` 取交集时才有拍数含义 |
| `backend_stall` | `iq_nogrant_i`，是"分区非空无 grant"的**或**，不是无发射拍 `[本仓: rtl/core/openpif_pmu_evt.sv:29]` | 只作趋势指标；拍数含义用 `struct.port` 代替 |
| `fetch_stall` | 与 `struct` 可同拍（前端停拍时后端照样可能缺供） | 只在 `robempty` 内做交集，得到"真·前端导致"份额 |
| `squash_uops` / `retire_groups` | uop/组口径，不是拍 | 除以实测 `issue/cycle` 得到拍等效，标 `additive=0` |

**拍等效的换算必须带区间**：`uops_issued_but_squashed / issue_per_cycle`，其中
`issue_per_cycle` = `issue_cycles` 桶 ÷（有 grant 的拍数）；本仓历史教训是"一刀切 uop/1.690 高估 1.7×"
`[本仓: reports/experiment/openpif-squash-attribution-20261124.md:196-206]`，所以工具默认**不**做这个换算，
只在 `--slots` 模式下用 `squash_uops` 与 `retired` 报 slot 口径。

### 3.4 重叠修正：interval-based，重叠段只记一次

Eyerman 的结论：**互相独立的长延迟 miss 的代价会完全重叠**，多个 miss 的 burst 其惩罚≈单次
`[依据: 台账 EP-2｜Eyerman TOCS 2009 §3.1.4："the penalties overlap completely"；前端 miss 与后端长 miss 的
重叠占总量 ≤1%（多数）、≤5%（少数），见该文 Table I]`。

据此定义"区间"与归属规则：

| 概念 | 定义（本仓字段） |
|---|---|
| redirect 区间 | `[redirect 拍, 首次 dispatch 拍)`，由 `[fe3] R1` 与 `[fe3b]` 直方图构造 |
| fetch 区间 | `fe_stall_code != 0` 的连续段（`ibuf/icache/way` 各自成段） |
| load-use 区间 | `lduse=1` 的连续段（电平信号） |

归属规则（**互斥**，可机检）：

1. 区间**嵌套或部分重叠**时，把重叠拍记给**开始更早**的区间（它必须先解决，后者的代价被隐藏），
   重叠拍数写入 `overlap` 矩阵，**不**再计入后者的和；
2. 完全相同时（同拍开始），按 §3.2 的优先级（`redir` > `robempty` > `ne` > `struct.lduse` > …）；
3. 任何区间在归因后必须有 `attributed ≤ length`，差值进 `unattributed`。

这样 `Σ(buckets) == cycles` 与 `Σ(intervals_attributed) ≤ Σ(interval_lengths)` 两条同时成立 ——
前者是完备性，后者是"没有重复计"。

### 3.5 置信区间（三段式，禁止只给单值）

| 段 | 计算 | 备注 |
|---|---|---|
| `det` | 恒 0 | 同 `rtl_fingerprint` 重跑逐位一致 `[本仓: reports/experiment/openpif-squash-attribution-20261124.md:52]`；出现非 0 直接报 `nondeterministic` |
| `model` | 换算系数区间：`[E×c_lo, E×c_hi]` | `c_lo/c_hi` 来自 per-episode 直方图的 10%/90% 分位（`[fe3]`、`[lu]` 有直方图）；无直方图时用 `[0, 上界]` |
| `workload` | i1 与 i10 同一节点占比之差 > 1.5pp 时，取两者并集 | 阈值来自既有实测（i1/i10 各占比差 <1.5pp）`[本仓: 同上 :附]` |

比例类指标（份额、`cond_dir` 占 CFI 比例）额外给 **Wilson 95% 区间**，输入是每 100k 拍窗口的计数：

```text
p_hat = sum(x_i) / sum(n_i);  ci = wilson(p_hat, sum(n_i), z=1.96)
```

**必须在输出里注明**：窗口来自同一次确定性运行，不是独立样本，Wilson 只用于"形状是否稳定"，
不能解释为"下次运行落在区间的概率"。

---

## 4 `[pmu]` 字段 → 算法输入 映射表（本设计的核心交付）

### 4.1 直接进树的字段（可加）

| 日志字段 | 行 | 进哪个节点 | 备注 |
|---|---|---|---|
| `[perfmon] cycles` | `:1612` | 根 | 与 `[pmu] cycles` 必须相等，否则报错 |
| `[perfmon] issue` | `:1612` | `issue` | `\|issue_valid` |
| `[perfmon] robempty` | `:1612` | `robempty` | |
| `[perfmon] robempty_bdry` / （`rob_iq_gap`） | `openpif_perfmon.sv:124-125` | `robempty.bdry` | A1b 的边界桶，不能并进 robempty 主桶以外 |
| `[perfmon] ne` | `:1612` | `ne` | |
| `[perfmon] struct` | `:1612` | `struct` | |
| `[perfmon] redir_cyc` | `:1612` | `redir_cyc` | |
| `[pmu-dedup] unique: branch/mispredict/redirect` | `:3350` | `redir_cyc.misp` 的事件数 | 实例口径 |
| `[cat] cond_dir/ret_tgt/jal_tgt/jalr_tgt` | `:3359-3363` | `redir_cyc.misp` 的子类 | 四类和 = `[cat] mispredicts` |
| `[pmu] fe_stall_code: ibuf/icache/way/…` | `:3346` | `robempty.fill_window` 的子类 | 和 = `fetch_stall_cycles`（本仓实测自洽 86,735+2,415+5,007=94,157） |

### 4.2 只做交集/校验、不进和的字段（`additive=0`）

| 日志字段 | 行 | 与谁取交集 | 语义 |
|---|---|---|---|
| `[pmu] lduse` | `:3343` | `struct`、`redir_cyc`、`issue` | `lduse ∩ (robempty\|ne) = 0`（§3.2 恒等式） |
| `[pmu] backend_stall_cycles` | `:3343` | `struct` | 上界；定义 ≠ 无发射拍 |
| `[pmu] fetch_stall_cycles` | `:3343` | `robempty` | 前端真导致的无派发拍 |
| `[pmu] iq_empty` | `:3343` | `robempty + ne` | 相等性校验（A1 推论） |
| `[pmu] mispredicts` / `mispred_permille` | `:3342` | — | 与 `unique` 交叉校验；`permille` 分母是**分支** |
| `[pmu] retire_groups 1..6` | `:3347` | — | 组宽分布（只读） |
| `[cat] f3_align pcmis/redirpend` | `:3371` | `robempty`/`frontend` | 转化率 UNKNOWN，只能报"天花板" |
| `[cat] provider T0..T4` | `:3365-3369` | `cond_dir` 子类 | 精度改进的靶点选择 |
| `[wh2] part/split` | `:1767` | `struct` | Level-1 仲裁的输入（需 Tier-B 才能变互斥） |
| `[lu] blk_cycles/e2_cycles/e2_noissue_cycles` | `lu2:§3` | `struct.lduse` | load-use 的机制细分 |
| `[fe3] p50 R1..R5` | `:1754` | `redir_cyc.misp` | 构造 redirect 区间 |
| `[pmu] squash_uops`（`[perfmon]` 同名字段） | `openpif_perfmon.sv:46` | — | slot 口径 `--slots` 用 |

### 4.3 一致性检查清单（工具启动即跑，失败即退出码 1）

| 检查 | 期望 | 失败含义 |
|---|---|---|
| `[perfmon].cycles == [pmu].cycles == result.json.cycles` | 相等 | 日志混了两次运行 |
| `Σ fe_stall_code == fetch_stall_cycles` | 相等 | 计数器口径漂移 |
| `iq_empty == robempty + ne` | 相等 | 分桶漏一类 |
| `unique.mispredict ≤ redirect` | 成立 | 广播口径异常 |
| `Σ[cat] 四类 == [cat].mispredicts` | 相等 | 采样丢失 |
| `mispredicts × 惩罚 ≤ cycles` | 成立（本仓 967,580 ≤ 1,682,351） | 惩罚系数或分母错 |

---

## 5 输出与 CLI

### 5.1 文本表（默认）

```text
$ bash utils/perf_breakdown.sh --sim logs/perf/rtl/latest/run/sim.log
[bd] input=... fingerprint=4f4daca0... cycles=1682351 (a1=ok, lduse_disjoint=ok)
bucket             cycles      pct    ci_low   ci_high  add  evidence
issue              <n>       <n>%     <n>      <n>      1    perfmon.issue
robempty           <n>       ...      ...      ...      1    perfmon.robempty
  robempty.misp_window ...
ne                 ...                                       1
struct             ...                                       1
  struct.lduse     ...                                       1    perfmon.struct, pmu.lduse
  struct.port      ...                                       1    wh2.split
redir_cyc          ...                                       1
  redir_cyc.misp   ...                                       1    perfmon.redir_cyc, dedup.unique
--------------------------------- derived (additive=0) -----------------
bad_spec.slots     ...        ...    ...      ...      0    perfmon.squash_uops, perfmon.retired
lduse.level        ...        ...    ...      ...      0    pmu.lduse
backend_stall      ...                                       0
fetch_stall        ...                                       0
overlap: misp×lduse=<n> misp×fetch=<n> lduse×issue=<n>
degraded: [wh2, fe3b]
```

### 5.2 JSON（`--json`）

```json
{
  "meta": {"sim": "...", "cycles": 1682351, "fingerprint": "4f4daca0…",
           "invariants": {"a1": true, "lduse_disjoint": true, "fe_stall_sum": true},
           "degraded": ["fe3b"]},
  "buckets": [
    {"id": "struct.lduse", "parent": "struct", "cycles": 123456, "pct": 0.0734,
     "ci": [118000, 129000], "ci_kind": "model", "additive": 1,
     "evidence": ["perfmon.struct", "perfmon.struct_lduse"]}
  ],
  "overlap": [{"a": "redir_cyc.misp", "b": "struct.lduse", "cycles": 4321}],
  "derived": [{"id": "bad_spec.slots", "slots": 1219111, "cycles_equiv": [0, 721368],
               "additive": 0, "why": "uop/issue_rate 一刀切会高估 ~1.7×"}]
}
```

### 5.3 CLI 与退出码

| 参数 | 语义 |
|---|---|
| `--sim PATH` | 必需 |
| `--result PATH` | 可选，取 `cycles/retired` 做交叉校验 |
| `--json PATH` / `--tsv` | 机器可读输出 |
| `--slots` | 额外输出 slot 口径（`6×cycles` 分母），并标 `additive=0` |
| `--top N` | 只打前 N 个节点（默认全打） |
| `--compare BASE.json` | 与基线逐节点做差，差 > max(1 拍, 0.3%) 才报"变化"，否则 `~`（在确定性噪声内） |
| `--strict` | 缺 `[perfmon]` 或缺任一必需检查 ⇒ 退出码 3/1，**不**出树 |
| `--allow-degraded` | 允许降级出树（仍标 `degraded`） |

| 退出码 | 含义 |
|---|---|
| 0 | 树完整、全部不变量成立 |
| 1 | 不变量失败（日志口径错/混了两次运行） |
| 2 | 输入/用法错误 |
| 3 | 缺 `[perfmon]`（需要重跑带 `+perfmon` 的仿真） |

> 用当前 `logs/perf/rtl/latest/run/sim.log` 做**预期**：该日志没有 `[perfmon]` 行 ⇒ `--strict` 必须退出 3，
> `--allow-degraded` 必须只输出 derived 段并显式 `degraded: [perfmon, wh2, fe3b, lu]`。这是本工具的**第一个验收用例**。

---

## 6 需要新增的 Tier-B 计数器（精确信号）

现有字段只能做"整体交集"，做不出互斥的 Level-1。以下计数器**输入信号都已在 `openpif_perfmon` 端口上**
（`lduse_i`、`iq_occ_i`、`fe_stall_i` 等，`[本仓: rtl/core/openpif_perfmon.sv:71-119]`），因此新增是机械的：

| 计数器 | 判据 | 用途 | 断言 |
|---|---|---|---|
| `struct_lduse_q` | `c_struct && lduse_i` | `struct.lduse` 拍数（唯一来源） | `≤ struct_q` |
| `struct_ready_q` | `c_struct && !lduse_i && (so_alu\|so_mem)`（TB 侧 `ready_noissue_tb`） | `struct.port` 上界 | `≤ struct_q - struct_lduse_q` |
| `redir_cyc_lduse_q` | `c_redir && lduse_i` | `redir_cyc` 内的 load-use 交集 | `≤ redir_cyc_q` |
| `issue_lduse_q` | `c_issue && lduse_i` | "发了一部分、另一些被 load 卡住"的拍 | `≤ issue_cyc_q` |
| `robempty_fill_q` | `c_robempty && fe_stall_i != 0` | 真·前端导致的重填 | `≤ robempty_q` |
| `robempty_postredir_q` | `c_robempty && (cycles - last_redirect_cyc) <= 2` | `robempty.misp_window` | `≤ robempty_q` |
| 恒等式断言 | `struct_lduse_q + struct_ready_q + struct_dep_q == struct_q`（若 `struct_dep_q` 为剩余桶） | 保证 Level-1 完备 | — |

同时必须加：`assert (!(lduse_i && iq_empty_i))`（§3.2 恒等式的硬件版），以及
`assert (struct_lduse_q + struct_dep_q + struct_ready_q == struct_q)`。

> 放置位置与前缀约束：`perfmon` 只读 `core_top` 层端口（本仓已因 VCS 调度顺序踩过坑，
> `[本仓: rtl/core/openpif_perfmon.sv:14-22]`），所以 `so_alu/so_mem` 这类内部信号仍需 TB 侧补 `*_tb`。

---

## 7 自测与验收

### 7.1 五个必须通过的用例

| # | 输入 | 期望 |
|---|---|---|
| T1 | 当前 `sim.log`（无 `[perfmon]`）`--strict` | rc=3，输出提示需要 `+perfmon` |
| T2 | 同上 `--allow-degraded` | rc=0，只有 derived 段，`degraded` 含 `perfmon` |
| T3 | 伪造一份 A1 不成立的日志 | rc=1，报差值（不输出树） |
| T4 | 现有 `[pmu]` 字段自洽性 | `Σ fe_stall_code == fetch_stall_cycles`（94,157）通过 |
| T5 | 手算对齐 | `lduse ≤ cycles`、`mispredict×10 ≤ cycles`、`iq_empty == robempty+ne` 三条全过 |

### 7.2 验收标准（设计完成即成立，实现后逐条核对）

1. `--strict` 出树时，`Σ level-0 == cycles` **精确相等**（不是 ±1%）；
2. 任何 `additive=0` 的指标**永不出现在**求和行里（可用 `--tsv` 做机检：`awk '$5==1'` 求和 == cycles）；
3. `overlap` 矩阵的每个格子 ≤ 两个父节点的较小者；
4. 每个数字都有 `evidence` 字段，且字段名能在日志里 grep 到；
5. 没有一手算法依据的换算（如 uop→拍）默认关闭，开启必须写在 `--slots` 且标 `honest=false`
   （对应方法论 §2.5 的两条禁令）。

### 7.3 与本方法论/flow 的接口

- 方法论 §2.6 的归因表 = 本工具的文本输出；
- 方法论 §3.3 的 10 项实验 ROI 里，凡"可省拍数"来自某个桶，必须由本工具给出该桶的 `ci`，
  否则该实验的区间只能写 `[0, 上界]` 并标 `UNKNOWN`；
- flow 文档 §3 的 D4 代价门读本工具的 `issue` 桶与 `cycles`，不读 `[pmu]` 原始计数。
