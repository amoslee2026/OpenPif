---
title: "分层综合分区表与块级时序口径（pre-layout block，0.400 ns / 2.5 GHz）"
type: composite
purpose: spec
audience: both
direction: output
status: draft
version: "1.0.0"
created: "2026-12-03"
updated: "2026-12-03"
tags: [dc, synthesis, blocks, timing, partition, n6, 1p5ghz]
section_meta: []
---

# 分层综合分区表与块级时序口径

| 我需要… | 章节 |
|---|---|
| 一句话口径 | §0 |
| 13 个块怎么分、各自 top | §1 |
| 边界怎么约束、哪些没约束 | §2 |
| 提交命令模板 | §3 |
| 产物与 provenance | §4 |
| 怎么复现 | §5 |
| 什么不能用于 | §6 |

## 0 一句话

把 `openpif_core_top` 拆成 13 个可独立 `elaborate` 的块，每块以**自己的 top 为
`current_design`**、在 **0.400 ns（2.5 GHz）** 下跑 `compile_ultra`（667 ps 为历史档）；块间互连
不建模（`IN_DELAY=OUT_DELAY=0`、ideal clock、无 wire delay）。因此本文所有数字是
**pre-layout block 口径**：用于块内 reg2reg 排名与"下一步修谁"，**不是 signoff STA**。正式签核标准见 `requirements.md` §3.3 与 `verification_plan.md` §6.4：0.400 ns SDC（`designs/sdc/openpif_core_signoff_0p4.sdc`，五角 `tt/ss/ss_lv/ff/ff_hv`，setup 主/额外=`ss`/`ss_lv`、hold 主/额外=`ff`/`ff_hv`，uncertainty 见 SDC §4）；block DC 四组 WNS≥0/TNS=0/viol=0 + `valid=true`；top/glue/PT 每角 `summary.tsv` 四组 WNS≥0/TNS=0/viol_endpoints=0 + `PT_EXIT=0` + `PT_SUMMARY hold_viol=0` + `check_timing.rpt` 审查；DC/PT pre-layout 无 SPEF 不作 final signoff，`openpif_sram_*` blackbox 缺真 N6 宏库读侧时序、全角 closure 与绝对 PPA 仍 OPEN。

## 1 分区表

| # | block | RTL 目录 | top | 主要边界 |
|---|---|---|---|---|
| 1 | fetch（frontend） | `rtl/frontend` | `openpif_fetch_top` | `clk_i`；FTQ/BPU 请求与响应、I-cache 端口 |
| 2 | bpu | `rtl/bpu` | `openpif_bpu_top` | `clk_i`；取指块给出的 PC/历史、预测输出 |
| 3 | rename | `rtl/rename` | `openpif_rename_top` | `clk_i`；decode→rename uop、rename→issue/ROB |
| 4 | issue | `rtl/issue` | `openpif_issue_top` | `clk_i`；dispatch 入队、wakeup/select 出队 |
| 5 | rob | `rtl/rename` | `openpif_rob` | `clk_i`；rename 分配、WB 完成、retire |
| 6 | lsu | `rtl/lsu` | `openpif_lsu` | `clk_i`；AGU/LQ/SQ、L1D 与 MMU 端口 |
| 7 | l2 | `rtl/l2` | `openpif_l2_top` | `clk_i` + `clk_sys_i`；core 侧与总线侧 |
| 8 | exec | `rtl/exec` | `openpif_exec_top` | `clk_i`；issue 发射、ALU/MUL/DIV 写回 |
| 9 | mdu | `rtl/exec` | `openpif_mdu_top` | `clk_i`；mul/div 迭代通路 |
| 10 | fpu | `rtl/fpu` | `openpif_fpu_top` | `clk_i`；FP issue/写回（`openpif_fp_add_pipe` 由 FpAddTiming 单独跑） |
| 11 | csr | `rtl/csr` | `openpif_csr` | `clk_i`；trap/中断/CSR 读写 |
| 12 | mmu | `rtl/mmu` | `openpif_mmu_top` | `clk_i`；ITLB/DTLB、PMP、页表 walker |
| 13 | bus | `rtl/bus` | `openpif_bus` | `clk_i` + `clk_sys_i`；core↔AXI、异步 FIFO |

`openpif_vec_alu` 参考项默认不跑（RVV 默认关）；`openpif_fp_add_pipe` 由
FpAddTiming 负责，不重复计入本矩阵。

## 2 边界假设（关键）

### 2.1 约束到什么程度

`utils/dc_synth.sh --stage blocks` 的 `gen_tcl()` 对每个块只做：

| 约束 | 值 | 说明 |
|---|---|---|
| `create_clock` | 首个命中的 `clk_i` / `clk` / `sys_clk_i` 端口，period **0.400 ns**（legacy 0.667） | 其余时钟端口（如 `clk_sys_i`）各自 `create_clock` 同周期 |
| `set_clock_uncertainty` | **0.05 ns**（setup/hold 同值，ideal clock） | 无 jitter/skew/OCV 分解 |
| `set_false_path -from rst_n` | 有则设 | 复位按异步处理 |
| `set_input_delay` / `set_output_delay` | **0**（默认，不传 `IN_DELAY/OUT_DELAY`） | 时钟沿 required = 0.400 − 0.05 = **0.350 ns**；端点 D 再减库 setup ≈ **0.3285 ns** |
| multicycle / path group / max_transition / max_fanout | **不设** | 只有库自带 DRC |

推论：**块边界没有互连延时**，块内 reg2reg 是唯一有意义的比较对象；跨块路径在两侧
各被计一次"整周期"，**不能把两侧 slack 相加**当签核。

### 2.2 端口是不是寄存器边界

- 端口**不预设**为寄存器边界；是否打拍由各块 RTL 自己决定（例如 `decode → rename`
  在 core 顶层没有寄存器，见 `rtl/core/openpif_core_top.sv:1201/1301`）。
- 流程**不对任何块施加 `set_dont_touch`**：边界寄存器可以被 DC 在本块内搬运/合并；
  只对 SRAM 阵列整体黑盒（见 2.3）。跨块握手因而只保证"本块视角"的时序。
- 需要在 signoff 里冻结的边界（如 L2↔bus 的异步 FIFO 两侧）应在后续 `hier`/PT
  阶段显式 `set_dont_touch`；本轮块级矩阵**故意不做**，以免把未验证的边界假设固化。

### 2.3 存储与层次

| 项 | 取值 | 原因 |
|---|---|---|
| `SRAM_VIEW` | `flop`（默认） | 保留 `rtl/mem` wrapper 壳层（壳内 `openpif_sram_model` 由 stub 黑盒）；阵列宏不参与真实时序/面积，宏数单列 |
| `DC_USE_VT` | `1` | SVT+LVT+ULVT，`dont_use` 最慢 SVT D1（X-05 全局配方） |
| `EFFORT` | `full` → `compile_ultra -no_autoungroup` | 保留层次便于定位；不做 retiming/gate_clock/scan |
| 多核 | `DC_MC` 默认 = `N` = **8**（`set_host_options -max_cores 8`），LSF `-n 8` | 13 块统一默认态、同配置可比；`dc_run.sh` 全局 2-job 闸限制并发 |
| backend | `offline`（v2 ELF，`<redacted>`），`DC_LICENSE` 不设 | 离线本体；6 项高级特性虽已满足条件，但块级矩阵不用 |

### 2.4 多时钟块

`l2`、`bus` 同时有 `clk` 与 `clk_sys_i`。流程不写 `set_clock_groups`，所以跨域路径
会被当成同步路径计时，可能人为放大 WNS。报告里这类块的数字只用于**块内同域**
定位；跨域结论必须回到 CDC/signoff。

## 3 命令模板（唯一入口）

```bash
# 块级矩阵：离线 v2、私有根、0.400 ns（2.5 GHz，默认核数 N=8）
AGENT_TAG=TB DC_BACKEND=offline N=8 \
DC_RROOT=${EDA_WORKROOT}/<EDA_PROJ_DIR>/pd/designs/openpif_synth_blk-<tag> \
bash utils/dc_run.sh TB -- bash utils/dc_synth.sh \
  --stage blocks --period 0.400 --sram-view flop \
  --blocks "<dir>:<top> [<dir>:<top> ...]" \
  --out logs/synth/tblk-667-<batch>
```

- `dc_run.sh` 是**全局 2-job 闸门**，不得绕过；每次提交 1–2 个块。
- 每个块一个私有 `DC_RROOT`（不同 tag），避免 `src/` 被并行作业覆盖（I-257）。
- `DC_LICENSE` 不设；`run.sh` 只在非空时写入，launcher 走本地 proxy。
- 基点见 §4：`base_sha` 由 `dc_synth.sh` 写入 `dc_qor.json.provenance` 与 `run.log` 的 `PROVENANCE:` 行。
- `BLK_MODE=compile`（默认）；`link` 只回答"能否独立链接"，不出时序排名。

## 4 产物与 provenance

每个块目录（`logs/synth/tblk-667-<batch>/blk_<dir>_<top>/`）：

| 文件 | 用途 |
|---|---|
| `run.log` | `PROVENANCE:` 行（base / rtl_fp / filelist_sha / rroot / period / effort） |
| `report/timing.rpt` | `-max_paths 20 -nworst 3`；arrival、slack、Startpoint/Endpoint |
| `report/area.rpt` | `Total cell area` / `Number of cells` |
| `report/qor.rpt` | DW 分配与 QoR |
| `netlist/<top>.syn.v` | 映射网表 |
| `../dc_qor.json` | 汇总：`valid`、`wns_ns`、`wns_reg2reg_ns`、`cells`、`area_um2`、`sec12` |

**体检（2026-12-03 加固）**：`dc_qor.json` 只有在
`valid=true && cells>0 && area>0 && !sec12` 时才允许进入排名；`sec12` 只匹配
`Error/Warning/Information:` 行里的 `SEC-12`（不匹配 dc.tcl 注释）。`run.log` 出现
真 `SEC-12` 说明用了 license-gated 特性或不是 v2 ELF（先查 md5），该块标 `invalid`。

## 5 复现步骤

1. 建树：`git worktree add wt/tblk -b t/tblk main`（或最新 main）。
2. 确认 v2：`md5sum ~/edatools/dc/linux64/syn/bin/common_shell_exec` =
   `50308e91de6028260b4ed55ee381f9bb`（启动器可执行性由脚本预检）。
3. 按 §3 模板逐批提交（400 ps 主档；667 ps 历史档显式 `--period 0.667`）。
   已完成块同 ddc 换周期的 STA 探针见 `temp/sta_probe.sh`（`read_ddc` + 0.400/0.667 两档）。
4. 收集：`logs/synth/tblk-667-<batch>/dc_qor.json` + 各 `report/timing.rpt`。
5. 复算排名：按 `wns_ns` 升序；`arrival_ns` 取 worst path 的 `data arrival time`。
6. 回溯施工点：`report/timing.rpt` 的 Startpoint/Endpoint 实例名 → `rtl/**` 的
   `file:line`（实例名即 RTL 层次名）。

## 6 不可用于

- signoff setup/hold（无时钟树、无 OCV、无边界互连）；
- 跨块路径预算（两侧重复计整周期）；
- L2/bus 跨时钟域结论（无 `set_clock_groups`）；
- 400 ps 档：同 ddc 换周期的 slack 只说明**当前 667 映射网表**距 2.5 GHz 的 gap；
  真正 2.5 GHz 面积/时序须 `--period 0.400` 重综合（本文件 §2.3 的 `SRAM_VIEW/DC_MC` 同时适用）；
- SRAM 宏时序/面积（黑盒，单列；真宏 `.db/.lib` 接入前读侧时序不成立，写侧由库 setup 覆盖，见 `requirements.md` §3.3）。
