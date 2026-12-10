---
title: "架构/时序探索 flow：块级 flat 预算 → 结构改判定 → 选项树 → 代价模型 → 决策门"
type: narrative
purpose: guide
audience: both
direction: output
status: draft
version: "1.0.0"
created: "2026-11-26"
updated: "2026-11-26"
tags: [timing, flat, dc, pipeline-depth, cost-model, option-tree, decision-gate]
related_docs:
  - "../../spec/design/timing_playbook.md"
  - "../../spec/design/timing_n6.md"
  - "../../plan/ongoing/timing_strategy_ledger.tsv"
  - "../../reports/experiment/perf_methodology.md"
  - "perf_breakdown_design.md"
  - "../../reports/experiment/timing-critical-paths-20261125.md"
section_meta: []
---

# 架构/时序探索 flow

> **配套**：性能侧方法论在 `plan/ongoing/perf_methodology.md`（落盘于 `reports/experiment/perf_methodology.md`）；
> 本文只回答"结构该不该重做、按什么顺序、代价多少、过哪几道门"。
> **引用约定**：`[依据: 台账 EP-n｜一手来源]`、`[本仓: 文件:行]`、`[本仓日志: logs/**]`、`[经验]`（无一手来源）。

## 快速导航

| 我需要… | 去 |
|---|---|
| 0.5 ns / 390 ps / 13 拍 / 墙钟门 | §0 |
| flat 口径与"什么报告不可信" | §1 |
| 12 块 flat 实测预算表 | §2 |
| 585 ps 判定线与 D0–D5 决策门 | §3 |
| 结构改写 vs 局部优化的分界 | §4 |
| 选项树（宽度/BPU/流水深度/存储/FPU/执行/外围） | §5 |
| 代价模型（级数/CPI/面积/验证） | §6 |
| 组合与冲突、已证伪清单 | §7、§8 |

---

## 0 硬指标与它们的来源

| 指标 | 值 | 来源 |
|---|---|---|
| 周期 | **0.5 ns**（2 GHz） | `TS-38/39` `[本仓: plan/ongoing/timing_strategy_ledger.tsv:72-73]` |
| reg2reg 预算 | **390 ps** = 500 − 50(unc) − 20(setup) − 40(clk→Q) | 同一公式在 0.667 ns 下给出 557 ps `[本仓: reports/experiment/timing-critical-paths-20261125.md:§1.2]`；unc 由 `set_clock_uncertainty 0.05` 施加 `[本仓: utils/dc_synth.sh:236]` |
| 每级预算 | **24–28 级/段**（390 ps ÷ 13.4–16.5 ps/级，取 28 作公式分母） | ps/级是本仓 flat 实测值 `[本仓: timing-critical-paths-20261125.md:§1.2]` |
| 结构改判定线 | flat `reg2reg` 或 `io` > **585 ps（1.5×）** ⇒ 重做 | `TS-40` `[本仓: plan/ongoing/timing_strategy_ledger.tsv:74]` |
| 误预测惩罚 | **≤13 拍**（`0.667×10/0.5`） | `TS-42` `[本仓: plan/ongoing/timing_strategy_ledger.tsv:76]`；业界对照：Zen4 常见 **13** 拍 `[依据: 台账 EP-6｜AMD SOG 57647 §2.8]` |
| 墙钟不劣化 | 0.5 ns 下 `cycles ≤ 2,243,135` | `TS-40` `[本仓: ...:74]`；`SC-1-16` `[本仓: plan/goal.tsv:20]` |

> 为什么 390 ps 不是"保守值"：ISCA 2002 的结论是**整数程序最优每级 8 FO4（6 有效 + 2 开销）**，
> 再深最多再赚 2× `[依据: 台账 EP-6｜Hrishikesh et al., ISCA 2002]`。按本仓 N6 单元的实测 ps/级反推，
> 我们的"一级"≈ 业界 2–3 级的工作量 `[经验，基于 ps/级 与 FO4 的粗略换算]`。
> 因此"每块只切 1 级就想过 0.5 ns"在结构上不成立，必须按 §6.1 的级数公式算。

**▶ 本节下一步（3 条）**

1. 用 `exec_top` 做口径校准：0.24 ns ⇒ 应判 D1 通过 → 判据 报告里三样齐全（§1.1）；
2. 对 `rename` 套 §6.1 公式 → 判据 得出"3 段"且与 `RenameDeep` 的实际加级数一致；
3. 把 §0 的六行指标抄进本轮任务卡 → 判据 每行都有 `[本仓: 行]` 或 `[依据]`。

---

## 1 口径：只有 flat 数据能用来做判定

### 1.1 一条命令与三个必须出现的东西

```bash
DEADLINE=0 PERIOD=0.5 IN_DELAY=0.0 OUT_DELAY=0.0 \
bash utils/dc_synth.sh --stage blocks --blocks "rename:openpif_rename_top" \
  --extra-tcl <flat.tcl> --period 0.5
```

`--extra-tcl` 的注入点在 compile 之前（`[本仓: utils/dc_synth.sh:264-267]`，运行期被 rsync 成 `./extra.tcl` `:358-360`），
flat 视图要求该 tcl 在 compile 前 `ungroup -all -flatten`。**判定前必须核对报告里三样**：

| 必须出现 | 含义 | 缺失时 |
|---|---|---|
| `flat=yes` + `Hierarchical Cell Count: 0` | 层次已打通 | 该报告只是 hier 视图，**不得**用于 §3 判定 |
| `BOUNDARY: in=… out=…` 或 `BOUND-SETS from=… to=…` | 边界延迟确实施加了 | 无边界 ⇒ io 路径不受约束，`io` 列不可信 |
| `WARNING: no clock port … timing report will be empty` 不出现 | 有时钟 | 出现则必须用虚拟时钟（§1.2） |

### 1.2 两个"看起来是数字、其实是噪声"的坑

1. **无时钟端口**：`dc.tcl` 只认 `clk_i/clk/sys_clk_i`，找不到就打印
   `WARNING: no clock port … timing report will be empty` 且不建时钟 `[本仓: utils/dc_synth.sh:229-236]`。
   clockless 块（纯组合 wrapper）必须在 flat tcl 里 `create_clock -name vclk -period 0.5` 并 `set_input/output_delay`，
   否则报出来的 levels/arrival 没有时钟含义。
2. **边界有无导致数字不可比**：同一 bpu、同为 `--period 0.5`，无 io 边界得 `33 levels / 0.50 / −0.07`，
   带 40 ps io 边界得 `29 levels / 0.46 / −0.09` —— 差异**只来自边界**，不是 flow 参数
   `[本仓: plan/ongoing/timing_strategy_ledger.tsv:59]`（`TS-30`）。
   ⇒ **每份块级数据必须带边界集合**；跨报告比较前先对齐边界。

### 1.3 hier 与 flat 的差距是"结构性"的，不是测量误差

同一 fpu：hier 块级视图 `191 lv / 3.78 ns` `[本仓: ...:63]`（TS-32），flat 视图 `501 lv / 6.11 ns`
`[本仓: ...:75]`（TS-41）—— **1.6×**。原因是 `compile_ultra -no_autoungroup` 默认保层次
`[本仓: utils/dc_synth.sh:5,326]`，跨层路径在 hier 视图里被边界"剪断"。
⇒ `TS-39` 明确禁止用 "hier 口径 PASS" 结案 `[本仓: ...:73]`。

**▶ 本节下一步（3 条）**

1. 对任一待判块，报告里 grep `flat=yes|Hierarchical Cell Count|BOUND-SETS` → 判据 三者齐全；
2. `rg 'WARNING: no clock port' <run.log>` → 判据 无命中（否则先加虚拟时钟再谈数字）；
3. 同一块分别跑"无边界/40 ps 边界"两档 → 判据 两档 levels 差 ≤5（否则边界设置有误，见 `TS-30` 的 33 vs 29）。

---

## 2 块级 flat 预算表（当前唯一权威数据）

来源：`TS-41` 汇总的 12 行 flat 表（`plan/ongoing/timing_strategy_ledger.tsv:75`；原始表
`reports/experiment/ts39-flat-survey-20261126.md` 由 `FlatSurvey/Blk05` 在飞，尚未落 main）。
判定列按 §3 的 585 ps 线计算，`×` = arrival ÷ 390 ps。

| 块 | levels | arrival (ns) | ×目标 | 判定 | 处置 |
|---|---|---|---|---|---|
| `fpu` | 501 | **6.11** | 15.7× | 重做 | 按单元分段重做（`FpuSpeed`） |
| `rename` | 80 | **1.09** | 2.79× | 重做 | 深流水 4–6 级（`RenameDeep`） |
| `frontend` | 60 | **0.93** | 2.38× | 重做 | align/emit/ibuf 重切（`FrontendRebuild`） |
| `rob` | 56 | **0.82** | 2.10× | 重做 | 归 `RenameDeep` 域 |
| `agu` | — | io **1.11** | 2.85× | 重做 | 38×FA1 纹波 → Kogge-Stone（`AguRebuild`） |
| `mmu` | 43 | **0.56** | 1.44× | 边缘 | 结构评估（`MmuRebuild` 已派） |
| `bpu` | 37 | **0.55** | 1.41× | 边缘 | 待派 |
| `csr` | 21 | 0.44 | 1.13× | 局部 | 允许局部优化 |
| `l2` | 27 | 0.43 | 1.10× | 局部 | 允许局部优化 |
| `exec_top` | 23 | **0.24** | 0.62× | 达标 | 冻结（勿再动） |
| `issue` | — | 无数据 | — | 缺口 | flop 视图挂死（`Blk05`） |
| `lsu` | — | 无数据 | — | 缺口 | blackbox 视图未收敛（`Blk05`） |

**两处口径待统一**（同一块两次读数不同，引用时必须注明来源）：
`frontend` 0.93（TS-41）vs 0.83（`TS-40`）；`exec_top` 23 lv/0.24（TS-41）vs 21 lv/0.39（`TS-40`）。
在统一之前，**同一张表内只用同一来源**。

**▶ 本节下一步（3 条）**

1. 补 `issue` 的 flat 数据（换 flop 视图或提高 `DEADLINE`）→ 判据 出现 `Hierarchical Cell Count: 0`；
2. 补 `lsu` 的 flat 数据（blackbox 收敛后重跑）→ 判据 同上；
3. 对 12 行逐行核 `arrival÷390` 与"判定"列 → 判据 重做/边缘/局部/达标的边界值与 §3 的 585 完全一致。

---

## 3 决策门（每道门都必须能机检）

| 门 | 条件 | 动作 | 依据 |
|---|---|---|---|
| **D0 口径门** | 报告含 `flat=yes`、`Hierarchical Cell Count: 0`、边界行；有时钟 | 缺一项 ⇒ 数据作废，重跑 | §1.1；`TS-39` |
| **D1 达标门** | `reg2reg ≤ 390 ps` **且** `io ≤ 390 ps` | 通过 ⇒ 冻结该块（改动需重跑本门） | `TS-38` 验收口径 |
| **D2 局部优化门** | `390 < arrival ≤ 585 ps`（≤1.5×） | 允许最多 **2 次**局部优化（改编码/换单元/重定时）；第 2 次失败即升 D3 | `TS-40` + `ST4`（同路径第 2 次修补失败必须结构方案） |
| **D3 结构重做门** | `arrival > 585 ps`（>1.5×） | **必须**结构重做（切级 / 分段运算 / 换算法），禁止靠调 `compile` 选项 | `TS-40` |
| **D4 代价门** | 加级后：i10 `cycles × 0.5 ns ≤ 1.682 ms/10iter`（即 `cycles ≤ 2,243,135`）且误预测惩罚 `≤13` 拍 | 任一不满足 ⇒ 该加级方案否决（或必须同时降 CPI） | `TS-40/42`；墙钟表 `[本仓: ...:66]` |
| **D5 验证门** | 参考 TB 19 的 PASS 集合不变 + 该域 unit 全绿 + `rtl_lint` 无新增 + `vcs_compile` `Error-=0` | 任一红 ⇒ 不合入（红不靠回退消，向前修） | `AGENTS.md` `ST11`；当前基线 `PASS=19` `[本仓日志: logs/vendor_tb/latest/summary.md:12]` |

**门的严格顺序**：D0 → D3/D2（决定施工方式）→ D1（是否收敛）→ D5（功能）→ D4（代价）。
顺序不能颠倒：先用 D4 算代价再施工，等于拿不准的拍数做决策。

**▶ 本节下一步（3 条）**

1. 用 `csr`（0.44 ns）验证 D2 档：连续两次局部优化后仍未进 390 ps ⇒ 判据 自动升 D3；
2. 用 `fpu`（6.11 ns）验证 D3 档：判据 走的是"结构重做"而不是"加 effort"；
3. 预算一次 `rename` 加 3 级的代价：`cycles' = 1,682,351×(1+2×5.88%)` → 判据 `×0.5 ns ≤ 1.682 ms`（D4 通过/否决）。

---

## 4 结构改写 vs 局部优化（分界线与判断顺序）

1. 先看 **arrival/390**：>1.5 直接 D3，不进"试试调参"。
2. 1.0–1.5 之间：看**路径族是否集中**。若单一族占 TNS >50%，做局部结构改写（不是全局重排）；
   若分散，优先查 SDC/边界（§1.2 的坑）。
3. 任何块若 **levels > 2×预算（>56）**，即使 arrival 侥幸达标也要做结构评估 —— 因为
   ps/级 是统计量，下一版 P&R 或换 VT 就会翻出来 `[经验]`。
4. 同一路径**第 2 次**修补失败 ⇒ 强制结构方案，并同时给一个补丁方案做竞速（`ST2/ST4`）。
5. 结构方案必须给出：切几级（§6.1）、CPI 代价（§6.2）、面积变化（§6.3）、验证面（§6.4）。

**▶ 本节下一步（3 条）**

1. 对 `frontend` 复核第 3 条：60 lv > 2×28=56 → 判据 即使 arrival 侥幸达标也进结构评估；
2. 对 `mmu`（1.44×）执行第 2 条：统计'timing.rpt' 前 20 条的路径族占比 → 判据 单族 >50% 才做局部结构改写；
3. 任一新方案先填 4 个数（§9）再开工 → 判据 任务卡上没有"先试再说"。

---

## 5 选项树（每条支路：性能杠杆 / 时序杠杆 / 面积 / 验证面 / kill 判据）

> 记号：性能杠杆 = 对 i10 `cycles` 的实测或上界；时序杠杆 = 需要的级数或结构改动；
> 面积 = 本仓已有块级数；验证面 = 必跑套件；kill = 什么时候停止该支路。

### 5.1 宽度（`CORE_WIDTH` / `RETIRE_W` / `ISSUE_PORTS`）

| 项 | 内容 |
|---|---|
| 支路 A 6→8 | 性能上限 **39,005 拍（1.86%）** `[本仓: openpif-width-study-20261124.md:§3.3]`；`RETIRE_W=CORE_WIDTH` 联动 `[本仓: rtl/common/openpif_params_pkg.sv:26-29]`；`LANE_W/FREE_W`、`RAT_INT_RD_PORTS=32+2W` 全要改 `[本仓: ...:45-56,75-76]` |
| 支路 B 只加发射口 | **否决**：`ISSUE_PORTS=8` 是按类型分口（3 ALU + 1 ALU/BR + 1 MD + 1 FPU + 2 AGU），"真全就绪未发"仅 11,415 拍 `[本仓: openpif-perf-wave3-20261125.md:31]`，且砍 AGU 会打死双 lane 访存 `[本仓: ...:76 口径修正]` |
| 时序杠杆 | 8-wide 让 rename/dispatch 的 age/alloc 网络变宽 → `TS-14` 的 issue select 面积 2.2× 已提示宽度代价 `[本仓: ...:15]` |
| 验证面 | 全量 19 + legacy 80 + ACT 246 + 全 unit（`C3`） |
| kill | 若 `cond_dir` 与 `lduse` 两项合计仍 >60%，宽度收益永远 ≤2%，不做 `[经验 + 本仓实测]` |
| 依据 | 宽度到 8 之后窗口足够大即可跑满：`[依据: 台账 EP-4｜Eyerman HiPEAC 2008]`；业界 2 GHz+ 主流是 4–6 wide（N1 4-wide decode / Zen4 4 decoder + 9 macro-op op cache / 6-wide 取指-译码-换名）`[依据: 台账 EP-3/EP-4｜ARM N1 WP；AMD 57647；6 宽档公开讲演]` |

### 5.2 BPU 精度

| 项 | 内容 |
|---|---|
| 性能杠杆 | `cond_dir` 123‰ → 100‰：**22.6k–58.7k 拍（1.3–3.5%）**（见方法论 E-4） |
| 现状 | TAGE 4 表（hist 0/16/32/64）+ T0 4096 + uBTB 512 + FTB 4096 + ITTAGE 256 `[本仓: rtl/bpu/openpif_bpu_pkg.sv:161-231]`；provider T1 承担 66% 分支、132‰，T4 最差 237‰ `[本仓日志: logs/perf/rtl/latest/run/sim.log:3365-3369]` |
| 时序杠杆 | flat 37 lv / 0.55 ns（1.41×）⇒ 边缘：任何加表/加历史都会进 D2/D3 |
| 面积 | TAGE 114.7 Kbit + T0 8 Kbit + ITTAGE 12.3 Kbit ≈ 21–25 KB 级 |
| 验证面 | `verification/tb/unit/bpu` + 参考 TB 19 + i10（`C2`） |
| kill | 若 provider T1 的 132‰ 在三档表项翻倍后不动 ⇒ 是索引/别名问题，换表无效（本仓已有前例：布局变化 12% 差异来自块级索引别名 `[本仓: plan/ongoing/exploration_perf.md:43]`） |
| 依据 | TAGE-SC-L 在 64KB 预算下达 **3.986 MPKI**（CBP-5 train），8KB 达 4.991 MPKI ⇒ 同预算下 SC 层收益 ~20% `[依据: 台账 EP-2｜Seznec JILP CBP-2016]`；但跨负载不能直接搬（我们 MPKI 32.3，CoreMark 分支密度 19.5%） |

### 5.3 流水深度（本文最贵的一支）

| 项 | 内容 |
|---|---|
| 现状 | rename 80 lv/1.09 ns ⇒ 理论 **3 段**（80/28=2.86），但**实测需 4–6 级**才能到 0.39 ns（切点无法均分，见 §6.1 注）；frontend 60 lv/0.93 ⇒ 理论 3 段；rob 56/0.82 ⇒ 2 段 |
| 性能杠杆（负） | rename **+5.88%/级**（实测 RnDepth）`[本仓: ...:66]`；frontend +1 级 **CPI Δ0**（STG 1..4 全 1,682,349）`[本仓: ...:68]`；FP 变慢 +3.0% `[本仓: ...:66]` |
| 时序杠杆 | 到 390 ps：rename 需 4–6 级（+24…+36% CPI）`[本仓: ...:70]`；frontend 纯流水到 2 GHz **不可行**（fill 全拆也只到 ~0.87 ns，还需去掉 ibuf 同拍直通）`[本仓: ...:68]` |
| 墙钟 | CPI +25% ⇒ 1.067×；+35% ⇒ 0.988×（无收益）；+45% ⇒ 0.920×（净亏）`[本仓: ...:66]` |
| 结构替代 | 分段指令窗口（segmented instruction window）：把窗口选择/仲裁拆到多拍，避免窗口整体单拍 `[依据: 台账 EP-4｜Hrishikesh ISCA 2002]` |
| 重定向代价控制 | checkpoint + rollback（ROB checkpoint / Rename Snapshot 专门降低后端重定向代价）`[依据: 台账 EP-6｜6 宽档公开讲演；专利 US9448799B2（ROB checkpoint 重建 rename 表）]`；早重定向：专利 US20250217155A1（early resteering）、US20230004397A1（精确收敛点决定恢复方式） |
| kill | 加级后若 `cycles × 0.5 ns` 不优于 `1,682,351 × 0.667 ns`，该级方案否决（D4）；若误预测惩罚 >13 拍，先做 §5.4 的惩罚削减 |

### 5.4 重定向/恢复路径（惩罚削减，跨"流水深度"与"前端"两支）

| 项 | 内容 |
|---|---|
| 性能杠杆 | 每砍 1 拍 = 96,758 拍（5.75%）；目标 10→8 |
| 结构手段 | ① 重定向在 E1 就广播（而不是等 ROB 截断完成）；② 目标地址并行算出；③ 恢复从"精确收敛点"起取而不是整段重取；④ checkpoint 替代 rename 表重建 |
| 依据 | 专利 US10846097B2（分支/取指流水线恢复装置）、US20250217155A1（early resteering）、US20230004397A1（exact convergence）；论文 `c_fe` 只是惩罚的一段、`c_dr` 常是主项 `[依据: 台账 EP-2｜Eyerman TOCS09 §3.1.2]` |
| 时序杠杆 | 广播源必须单点（`flush_src_o` 同拍只发一个）`[本仓: openpif-squash-attribution-20261124.md:69]`；把广播并入 E1 会拉长 E1 组合路径 ⇒ 需与该块 flat 预算一起核 |
| kill | 若 `[fe3]` 显示 `R1`（重定向→首条进 ibuf）已经是 1 拍，则剩余空间在 `R2/R3`（派发/发射），别在前端继续砍 |

### 5.5 存储（LSU / L1D / MSHR）

| 项 | 内容 |
|---|---|
| 现状 | i10 `l1d_ld_miss=71 / st=44 / replay=59` `[本仓日志: sim.log:3344]` ⇒ 不在关键路径 |
| 唯一有效杠杆 | load-use（`lduse` 61.8% 电平）；E2 早写回已落地 −4.14% `[本仓: openpif-load-use-e2-20261124.md:§0]` |
| 外部对照 | L1D 命中 4 拍是业界常态（N1/A72/Zen4 与 6 宽档均为 4）⇒ 再降需并行 tag+data 阵列 `[依据: 台账 EP-5]` |
| 时序杠杆 | L1D 阵列在块级是 flop 视图；并行读会加 mux 深度（本仓实测 +245 µm² / +10.5% 面积代价、时序不区分 `[本仓: plan/ongoing/exploration_perf.md:36]`） |
| kill | `lduse` 若在归因树里主要落在 `issue` 桶（即"发了别的、等 load 的没有挡住发射"），则缩短延迟无收益 |

### 5.6 FPU

| 项 | 内容 |
|---|---|
| 现状 | flat **501 lv / 6.11 ns（15.7×）** `[本仓: ...:75]`；分族后 100% 在 `u_fma_pipe` `[本仓: ...:63]` |
| 性能杠杆 | **0**（CoreMark 内层循环无 FP；mul 4→35 拍实测 Δ0 `[本仓: ...:69]`） |
| 时序杠杆 | 按算法分段：align / add+normalize / round+pack（3–4 段是业界做法）`[依据: 台账 EP-6｜FPU 单元分段；本仓 timing-critical-paths §3]`；除法核三段实测 0.92/0.66/0.67 ns，都 >390 ps ⇒ 必须每 pass 2 拍 `[本仓: ...:70]` |
| 面积 | 块级 19,215.8 µm² 基线；add 迭代化 −31% 面积 `[本仓: ...:63]`；`DIV_MODE` 1/2 无时序收益或 +23.6% 面积 `[本仓: ...:71]` |
| 验证面 | `verification/tb/unit/fpu`（1,646,377 checks 级）+ 参考 TB 19（含 `ISA_FP`、`didt_wifi_novec`）+ i10（`C3`） |
| kill | 任何 FPU 改动若 i10 与参考 TB 19 无差，只能按"时序交付"记功，不得计入性能预算 |

### 5.7 执行单元（AGU / ALU）

| 项 | 内容 |
|---|---|
| 现状 | `exec_top` 23 lv / 0.24 ns 已达标；`agu` io **1.11 ns（2.85×）** |
| 结构手段 | 38×FA1 纹波 → Kogge-Stone 前缀；ALU 9 级 HA → 3–4 级 `[本仓: ...:72]`（W3） |
| 面积 | `exec_top` 前缀化后面积 −18.2% `[本仓: ...:74]` |
| 验证面 | `verification/tb/unit/exec` 7/7 + 参考 TB 19 + i10 |
| 依据 | 进位选择/前缀加法器是标准结构手段；分段 ALU 与宽加法器的面积-延迟权衡见 `[依据: 台账 EP-6｜ISCA02（segmented 结构）]` |

### 5.8 外围（MMU / CSR / L2）

| 项 | 内容 |
|---|---|
| 现状 | 0.56 / 0.44 / 0.43 ⇒ 边缘或达标 |
| 手段 | 只做局部：`dtlb pend_valid_q → resp_attr_o` 重排（MMU）、表项读口重定时（CSR/L2） |
| kill | 不超过 D2 的两次修补 |

**▶ 本节下一步（3 条）**

1. 在选项树里只保留"§5.3+§5.4 组合"与"§5.2 BPU"两条主攻 → 判据 其余支路都有 kill 理由（写在表里）；
2. 对 §5.3 的 rename 4–6 级做代价预算 → 判据 `+2×5.88%=+11.8%` ⇒ `cycles≈1.88M`，`×0.5=0.94 ms` 优于 1.12 ms（D4 通过）；
3. 对 §5.2 先跑 provider 归因（T4/T2/T0）→ 判据 给出"哪张表加长/加宽"的单变量改动清单（≤1 张表）。

---

## 6 代价模型

### 6.1 级数（时间代价的来源）

级数的判据是 **levels**，不是 ps；换算只有一步：

$$n_{\text{stages}} = \left\lceil \frac{\text{levels}}{28} \right\rceil$$

28 = 每段预算 390 ps ÷ 实测 13.9 ps/级（ps/级实测区间 13.4–16.5，取中值侧略保守）
`[本仓: timing-critical-paths-20261125.md:§1.2]`。

- 例：`rename` 80 lv ⇒ `ceil(80/28)=3` 段（现 1 段 ⇒ 净加 2 级）；
- 例：`fpu` 501 lv ⇒ `ceil(501/28)=18` 段 ⇒ 18 段的 FPU 不可行，只能重做算法（按 §5.6）；
- 结论模板：`该块需 X 段，现 Y 段，净加 X−Y 级`，再进 §6.2 算 CPI。

> **这是下界，不是预算**：切点通常无法均分（长尾路径仍在一段里），实测比公式更贵。
> 本仓 `rename`：公式 3 段，实测 +1/+2 级只到 0.89 ns，**到 0.39 ns 需 4–6 级**
> `[本仓: plan/ongoing/timing_strategy_ledger.tsv:70]`（`TS-36`）。⇒ 决策时取
> `n = max(ceil(levels/28), 实测档位)`，没有实测档位的块先按公式派一个"测量切点收益"的小实验。

### 6.2 CPI 代价（性能账）

$$\Delta \text{cycles} \;=\; \text{cycles}_{\text{base}} \times \sum_i w_i n_i,\qquad
w_{\text{rename}}=5.88\%,\; w_{\text{frontend}}\in[0,3\%],\; w_{\text{exec}}=0$$

- `w_rename` 是本仓 RnDepth 实测（每 +1 级 +5.88%）`[本仓: ...:66]`；
- `w_frontend` = 0 有实测支撑（STG 1..4 全部 1,682,349 拍）`[本仓: ...:68]`，上界 3% 来自旧估计 `[经验]`；
- 误预测惩罚的加级**单独计**：每级 +1 拍 × 96,758（若该级在重定向路径上）。

### 6.3 面积（用已有块级数，不新跑）

| 块 | 基线面积 | 变化来源 |
|---|---|---|
| `frontend` | 98,810 cells / 8,471.3 µm²（STG=1） | +1 级 ⇒ 101,519 / 8,840.3（+2.7% cells，+4.4% µm²）；+2 级 ⇒ 104,944 / 9,113.2 `[本仓: ...:68]` |
| `rename` | 13,978.77 µm² | 深度化后按级数线性估 `[经验]`；参考 `TS-12h` 面积 −0.24% |
| `issue select` | 22,378 → 48,424 cells（2.2×） | 并行 age 比较 + popcount rank `[本仓: ...:15]` |
| `fpu` | 19,215.8 µm² | add 迭代化 −31% `[本仓: ...:63]` |
| `exec_top` | — | 前缀化 −18.2% `[本仓: ...:74]` |
| `div` | 3,384.61 / 3,556.81 / 4,182.56 µm²（mode 0/1/2） | `DIV_MODE` `[本仓: ...:71]` |

**面积不是本轮的约束**：N6 下块级面积都在万 µm² 量级，没有"面积换时序"的硬顶；
但**面积翻倍级**的改动（如 issue select 2.2×）要单独记账，避免多处叠加后顶层布线不可收敛。

### 6.4 验证面（用例数 × 机时，见方法论 §1.1）

| 套件 | 用例 | 机时 | 何时必跑 |
|---|---|---|---|
| 参考 TB 19 | 19（当前全绿） | 2–3 min | 每次改动（D5） |
| legacy | 80（当前 54 通过） | 8–20 min | C2/C3 |
| ACT4 | 246（当前 210 通过） | 10–15 min | C2/C3 |
| 该域 unit | 按域（如 fpu 1.6M checks） | 1–5 min | 每次改动 |
| flat DC 复核 | 1 块 | **4–8 h**（lsu 4 h+ / issue 6–8 h） | 仅 C3，且 `DEADLINE=0` |

> 成本档 C1/C2/C3 的定义与方法论 §3.2 一致，不要另立一套。

**▶ 本节下一步（3 条）**

1. 用 §6.1 算全部重做块的段数 → 判据 得到 `rename 3 / frontend 3 / rob 2 / fpu 18` 并写进选型表；
2. 用 §6.2 汇总本轮所有加级 → 判据 Σ ≤ +22%（留给加级的额度）；
3. 用 §6.3 汇总面积 → 判据 无单块 >2× 基线（issue select 2.2× 已是上限参考）。

---

## 7 组合与冲突（选支路时的相容性）

| 组合 | 相容性 | 原因 |
|---|---|---|
| 流水深度 + 重定向削减（§5.3+§5.4） | **强互补** | 加级会推高惩罚，必须同时把广播提前/收敛点恢复拿回来，否则 D4 直接否决 |
| 流水深度 + BPU 精度（§5.3+§5.2） | 互补 | 少误预测 = 少付加级惩罚 |
| 宽度 + 流水深度 | 冲突 | 加宽拉长 rename/dispatch 网络，可能需要更多级，双重付 CPI |
| FPU 重做 + 任何性能项 | 正交 | FP 不进 CoreMark 内层循环，各算各的账 |
| 存储并行读 + load-use | 互斥 | 并行 tag/data 已经把命中延迟压到 1 拍级，再做 E2 早写回收益被吃掉 |

**组合预算**：所有 CPI 代价相加 ≤ **+33.3%**（对应 `cycles ≤ 2,243,135`）；当前其它改造已占 ~+11%
`[本仓: ...:74]` ⇒ 留给"加级"的额度约 **+22%**。

---

## 8 已证伪（别再花时间；每条都有实测）

| 项 | 结论 | 证据 |
|---|---|---|
| frontend 纯流水到 2 GHz | fill 全拆也只到 ~0.87 ns，还需去 ibuf 同拍直通 | `[本仓: ...:68]` |
| 2-01（frontend+rename 加级）的墙钟收益 | CPI +30–45% ⇒ 0.92–0.99×，**净收益≈0** | `[本仓: ...:70]` |
| FPU 异步岛（2-03） | 官方 18/1、CoreMark +3%（变慢）、+1.25k CDC ⇒ 否决 | `[本仓: ...:70]` |
| `DIV_MODE=1` | 时序 0 收益、面积 +5% | `[本仓: ...:71]` |
| `DIV_MODE=2` | −70 ps / +23.6% 面积，只在追 2 GHz 时考虑 | `[本仓: ...:71]` |
| "换流水化 DW" | 站点 `DW_fp_mac.v` 无 pipeline 参数 ⇒ 不可得 | `[本仓: ...:64]` |
| 扁平整核综合 | ultra 12 h / low 4 h 不可行 ⇒ 分层 signoff + 偏差记录 | `[本仓: ...:65]` |
| 用 multicycle 遮 FPU 违例 | 本设计不存在合法多周期路径（每条仍单周期） | `[本仓: plan/ongoing/exploration_timing.md:27-33]` |

---

## 9 每次探索必须产出的四个数（台账行格式）

写入 `plan/ongoing/timing_strategy_ledger.tsv`（列序：`id / 类别 / 假设 / 预测 / 结论档 / 代价 / 状态 / 实测`）：

```text
level / arrival_ps / stages_added / dCPI_pct
```

- `level`、`arrival_ps` 来自 **flat** 报告（D0 三项齐全）；
- `stages_added` = §6.1 的净加级；
- `dCPI_pct` = §6.2 的 Σ w·n，必须与 i10 实测并列（预测 vs 实测同格，差额写进 `实测` 列）。

缺任一数 ⇒ 该行只是"想法"，不是实验（与 `reports/experiment/ledger.md:19-28` 的"无预测不算实验"同源）。
