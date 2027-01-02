---
title: "时序分析与优化策略（N6 预布局→收敛）"
type: narrative
purpose: guide
audience: both
direction: output
status: draft
version: "0.1.0"
created: "2026-11-25"
tags: [timing, dc, critical-path, closure, n6]
section_meta: []
related_docs:
  - "timing_n6.md"
  - "architecture.md"
  - "microarch/frontend.md"
---

# 时序分析与优化策略

> 目标周期 **0.400 ns**（2.5 GHz，2026-12-03 用户裁定；`required_D ≈ 328.5 ps`）、`set_clock_uncertainty 0.05`。
> legacy 1.5 GHz / 0.667 ns 档口径保留在下文「目标频率」一节（标注历史）。本文件给“怎么找、怎么判、怎么改”的固定套路，
> 结论落到 `plan/ongoing/synth_timing_facts.md` 的 T-NN 条目。

## 1 分析顺序（先分层，再下钻）

1. **WNS/TNS + 路径分组**：`report_timing -max_paths 200 -nworst 5 -path_type full_clock_expanded`，按 path group（`**clock**` / `**async**` / 各 `set_path_group`）统计 TNS 占比——**只优化贡献 TNS 最大的 2–3 组**。
2. **每条路径三段归因**（必须先分清再动手）：
   - **逻辑深度**（`report_timing` 的 levels + `report_net_fanout`）：数门级/单元级数；
   - **驱动/扇出**（`report_net_fanout -nosplit`）：大扇出信号（`valid/ready/grant/kill`）常是元凶；
   - **结构**（mux 树 / 比较器 / 加法器 / 优先级编码 / 表索引哈希）。
3. **量化“本拍预算”**：N6 @0.75V 的 FO4 约 **~25 ps**；文献（Hrishikesh 2002）给的最优每级深度 **6–8 FO4**，高性能核常见 **12–20 FO4**。0.667 ns 减去 clk-q + setup + uncertainty（≈0.12 ns）后约 **0.55 ns ⇒ 20–22 FO4**。**levels 超过 ~25–30 基本必违例**，属于“结构没拆开”而不是“综合没调好”。
4. **区分真实瓶颈与口径假象**：`compile -map_effort medium` 达标即停（WNS=0 不代表有裕量）；`ZeroWireload/ideal wire` 不含布线；SRAM 为 dummy 黑盒（不含宏时序）。三类都要在报告里标注。

## 2 优化手段（按代价从低到高）

| 层级 | 手段 | 适用 | 风险 |
|---|---|---|---|
| 约束/流程 | `compile_ultra -retime`、`set_path_group`、`set_max_fanout`、`set_dont_touch` 保护已达标子模块、`compile_ultra -incremental` 二次收敛 | mux/阵列类逻辑（retime 实测 +10–20 ps 收益）；比较器/popcount 无效 | 低；retime 会移动寄存器、需等价性检查（Formality） |
| 综合属性 | `set_ungroup false` + 边界优化关闭、`size_cell`/`balance_buffer`、`set_optimize_registers true` | 边界膨胀、扇出过大 | 低 |
| RTL 扇出 | 寄存器复制（`*_q` 拆成 `*_q[a/b]`）、`(* keep *)`、按 bank 拆 valid/ready 广播 | `valid/kill/grant` 大扇出 | 低，需断言保证等价 |
| RTL 结构 | 拆 mux/比较树（两级选择）、预计算索引/前缀、把“表读+选择”拆到两级流水 | 主要违例家族 | 中，需重跑功能回归 |
| 架构 | 增级（align 拆级、BPU 表更新打拍、L2 miss→WB 拆级、FPU 流水化） | levels 远超预算 | 高，改 CPI |

**取舍原则**：先做“不改变 CPI 的”手段（约束/属性/扇出/等价结构重写），只有当 levels 仍 >30 才动增级；增级前先给“同样结构、打一拍”的代价估算（CPI 影响 ≤0.5% 才做）。

## 3 本项目已知违例家族（2026-11-24 块级）

| 家族 | 代表路径 | levels/结构 | 首选动作 |
|---|---|---|---|
| 前端对齐→F4 | `stitch_pc_q → f4_entry_q[inst]`（−3.17 ns；T-07 后 −2.96） | 对齐扫描 + 跨组拼接 | 结构（两遍分解已做）；下一步按 `I-189` 拆级 |
| BPU 表更新 | `suq.ent_q[seq] → dbg_ubtb_q`（−2.81） | 训练/更新通路 | 更新通路打拍（不影响预测拍） |
| L2 miss→WB | `tag_bank.states_o → wb.ent_addr_q`（−2.76） | 状态机 + 地址选择 | 拆级 / 预计算 victim 地址 |
| rename→FTQ seen | `lq_rsv_q → ftq_seen_q`（−1.63） | 保留项比较 + 位图 | 位图更新打拍或分 bank |
| FPU | `s1_reg → s2_reg[fflags]`（−16.5） | 单级 Pif 加法 | 必须流水化（2–3 级） |

> **2026-11-25 复核**：家族划分、TNS 占比、逐族 A/B/C 提案与此表的修正值见
> `reports/experiment/timing-critical-paths-20261125.md`。三条与此表不同的实测结论：
> ① frontend 交付态是 **−2.82 ns**（非 −3.17），且 **41.6% 的 TNS 落在 `ibuf/ptgt_q_reg`**，
> 与 `f4_entry_q` 同属 `fe_align` 一个锥；② `fpu` 的 1036 级里约 1000 级来自生成核的
> **串行移位环**（`fp_add.py:112,134`），不是加法器深度；③ `rename` 的主锥是
> `dispatch.sv:176-196` 的**串行 first-fit 索引分配**，另有独立锥 `rob/head_q → csr_wdata_q`。

## 4 复现与记录

- 全核：`DC_BACKEND=stock EFFORT=full MEM=32000 RUN_TAG=timing bash utils/dc_synth.sh --stage compile`（长作业；`RUN_TAG` 必须唯一，避免共享 `WORK` 库）。
- 块级：`DC_BACKEND=stock BLK_MODE=compile bash utils/dc_synth.sh --stage blocks --blocks "frontend:openpif_fetch_top bpu:openpif_bpu_top l2:openpif_l2_top rename:openpif_rename_top"`。
- 每条结论记 `synth_timing_facts.md` 的 **T-NN**：`改动 | 前后 WNS/area | 依据路径 | 是否保留`；负结果也记（避免重复尝试）。
- 判据：**逻辑侧** WNS 收敛到 ≥0 才有意义谈频率；宏时序/SRAM 可用性不给前，任何 fmax 只能写“逻辑侧上限”。

## 5 并发纪律（2026-11-25 事故后固化）

- **块级 DC 一律 `N=4`**（`-n 4`），不要用默认 8；
- **全局提交锁**：所有 DC 提交必须包在同一个 flock 里，机器上同时只有一个 DC 在跑：
  ```bash
  flock /tmp/openpif_dc.lock -c 'DC_BACKEND=stock BLK_MODE=compile RUN_TAG=<uniq> N=4 bash utils/dc_synth.sh --stage blocks --blocks "<dir>:<top>"'
  ```
- 每轮只跑 **before/after 两档**，不要每改一行就重投；中途验证用 `verification/tb/unit` + `utils/loop_check.sh`（秒级）。
- 远端 `src/` 与 `run/` 目录由 `RUN_TAG` 隔离；**同名 RUN_TAG 会共享 `WORK` 设计库并把 `run.log` 截断**（2026-11-25 `473521`/`473532` 事故）。

- **禁止 `bkill` 不属于自己的作业**：LSF 同账号不区分属主，`bkill <别人的 id>` 会直接杀掉同伴的 1h+ 长作业（2026-11-25 事故：`473929` ultra 跑到 Mapping Optimizations 1h42m 被 peer 杀掉，无产物）。只允许 `bkill <你自己提交的 job id>`；需要腾 slot 时先等，或只用 `N=4` 的小作业。

### 作业归属（唯一判据 = 作业名）

<EDA_NODE> 上所有作业都是同一账号，LSF 的 owner 无法区分 subagent。因此**作业名必须带提交者**：

```bash
AGENT_TAG=TaSuq RUN_TAG=ta-suq N=4 \
  flock /tmp/openpif_dc.lock -c 'DC_BACKEND=stock BLK_MODE=compile RUN_TAG=ta-suq N=4 AGENT_TAG=TaSuq \
  bash utils/dc_synth.sh --stage blocks --blocks "bpu:openpif_bpu_top"'
```

- `dc_synth.sh` 生成作业名 **`openpif_<AGENT_TAG>_<label>`**（如 `openpif_TaSuq_blk_bpu`）；未设 `AGENT_TAG` 时用 `noagent`（便于立刻发现漏设）；
- `bjobs -o "jobid job_name stat"` 第一屏即可判归属；**不再使用 owner.txt**（多余）；
- 登记表 `logs/synth/dc_jobs.tsv` 仅用于“批量核对/查历史”，不是判据；
- 清理只允许 `bash utils/dc_jobs.sh kill-mine <AGENT_TAG>`（核对登记表归属）或手写自己的 job id。

### 已知陷阱（实测 2026-11-25）

1. **块级 `compile_ultra -incremental` 会产出“退化网表”**：`levels 193→25`、`WNS 伪 0.00`、面积 −17%。下游必须先 `read_ddc` 复核（`report_timing` 与 `report_area` 复读），否则会拿假达标数据下结论。台账 `TS-02` = `tried-fail`。
2. **`Pif_piped_fp_add` 不存在**：DW 的 FP add 只有单级组合档（`ARCH=1`），流水化只能在 ipgen 模板里消串行环 + 自己分段；不要指望“换 piped 宏”。
3. **CDC 对 l2 TNS 贡献 ≈0**：`set_clock_groups` 的价值是**正确性**（不把异步路径当同步），不是 QoR；`TS-19` 记 keep 但收益按 0。
4. **综合旋钮的总收益上限很低**：本设计实测最大单项 +49 ps（`tage_pred` 放开 ungroup）；其余 retime/path_group/dont_touch/incremental 均为 0 或负。**时序收敛只能靠 RTL 结构**。

### 目标频率（2026-12-03 用户裁定）

- **目标 2.5 GHz（N6）⇒ 0.4 ns**，`required_D ≈ 328.5 ps`（400 − 50 uncertainty − 21.5 库 setup）；reg2reg 门与结构重做线见 `plan/ongoing/timing_2p5g.md`。
- 0.667 ns（1.5 GHz）与 0.5 ns（2 GHz）均为历史/里程碑档：legacy 1.5 GHz 档预算 `uncertainty 50 + 余量 30` ⇒ 可用 420 ps、`in/out` 各 30 ps ⇒ reg2reg 360 ps、按实测 12–20 ps/level ⇒ 单段 ≤18–30 levels。
- 任何结构改动都要给 **0.400 / 0.5 两个 period** 的 DC 结果；合入门看 0.400，**2 GHz-ready** 另计。

### 块级 DC 口径统一（2026-11-26，必须遵守）

一次 `dc_synth.sh` 运行里 `IN_DELAY` / `OUT_DELAY` **只能有一组值**，且必须在 **compile 之前**设（脚本已内建：环境变量 `IN_DELAY=0.04 OUT_DELAY=0.04` 等，默认 0）。

- **禁止**在 `--extra-tcl` 末尾追加 `set_input_delay/set_output_delay`：`report_area` 之后 `current_design` 状态已变，会产出 levels 7 / slack +0.54 / area 0 的**假报告**（2026-11-26 实测）。
- 各档口径（period / uncertainty / in / out ⇒ reg2reg）：
  | 档 | period | uncertainty | in+out | reg2reg |
  |---|---|---|---|---|
  | legacy 0.667 ns（1.5 GHz 档） | 667 ps | 50 ps | 40+40 | 537 ps |
  | **0.5 ns（2 GHz 里程碑）** | 500 ps | 50 ps | **30+30** | **390 ps** |
  | 0.5 ns（严格，余量 30 ps） | 500 ps | 50 ps | 30+30 | **360 ps** |

  > 2.5 GHz 目标档（0.400 ns，`required_D ≈ 328.5 ps`）的口径与判据见 `plan/ongoing/timing_2p5g.md`；上表 0.667/0.5 两行为历史/里程碑档。
- 产出：`report/qor.rpt`（该 run 的约束下）+ `report/qor_boundary.rpt` / `timing_boundary.rpt`（仅当 in/out > 0）。
- **跨块可比性要求**：一旦口径变更，`l2 / bpu / frontend / fpu / rename / div / lsu` **必须用同一口径重跑一遍**，否则 WNS 不可比、2 GHz 归属判断失效。重基线作为独立任务（`TS-24`）。
