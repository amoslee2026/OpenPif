---
title: "`+fe3` 重定向 refill 链路探针（SIM-only，可复用）"
type: narrative
purpose: research
audience: both
direction: output
status: draft
version: "1.0.0"
created: "2026-11-25"
updated: "2026-11-25"
tags: [performance, probe, redirect, refill, verilator, sim-only]
section_meta: []
related_docs:
  - "../reports/experiment/openpif-refill-chain-20261125.md"
---

# `+fe3`：重定向 → refill 链路探针

## 1 用途与开关

只读层次引用，统计 `exec_redirect_valid`（所有 flush 广播）到"目标组进 ibuf / 首条 dispatch"的分段拍数
与分布。**不带 `+fe3` 时所有计数器恒 0**（无额外 `$display`、无赋值给 DUT）。

| 项 | 值 |
|---|---|
| 文件 | `verification/tb/core/tb_openpif_core.sv`（唯一改动） |
| 开关 | plusarg **`+fe3`** |
| 适用 DUT | 真核 wrapper（`--dut-src verification/tb/core/openpif_core_dut_rtl.sv`） |
| 补丁 | `reports/experiment/patches/20261125-fe3-probe.patch`（131 行，只改 `verification/tb/`） |

```bash
RTLFILES=$( { find rtl -name '*_pkg.sv'|sort; find rtl -name '*.sv' ! -name '*_pkg.sv'|sort; } | tr '\n' ' ' )
bash utils/run_core_rtl.sh --elf /tmp/newtest/coremark-hp10/coremark.elf --max-cycles 60000000 \
  --mem-latency 1 --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTLFILES" \
  --jobs 16 --log-dir logs/perf/fe3/i10 --tohost-expect 11 --min-retired 10000 --no-trace \
  --plusarg +fe3
rg '^\[fe3\]' logs/perf/fe3/i10/sim.log
```

## 2 输出与口径

```text
[fe3] n=<重定向次数> timeout=<>64 拍未完成>
      mean: R1=x.xx R2=x.xx R3=x.xx ibuf=x.xx disp=x.xx (milli)
[fe3] p50: R1 R2 R3 ibuf disp | win-cycles: f1_hold= f3_pend= f2stall= noid@redir= redir_pend=
      | flushall= hold_fa= hold_misp= nordy=
[fe3] hist R1 / ibuf / disp = 0,1,...,15,16+
```

| 量 | 定义 | 名义值 |
|---|---|---|
| **R1** | redirect → `fetch_top.f1_valid` | 1（pcgen 寄存器本身） |
| **R2** | F1 → `fe_f3_valid` | 1~2（L1I tag/data + 对齐） |
| **R3** | F3 → `fetch_top.ibuf_wr_valid` | 1（FTQ id + ibuf 落位） |
| **ibuf** | redirect → 首条 uop 写进 ibuf | p50 **3** |
| **disp** | redirect → 首次 `issue_top.disp_valid_i` | p50 **4** |
| **noid@redir** | 重定向**当拍**吃 `pc_gen.f1_hold_o` 的次数（FTQ 无 id） | 应 →0 |
| **hold_misp / hold_fa** | 上述按 `ftq.flush_all_i` 拆分（fa = trap/fence） | — |
| **redir_pend** | 窗口内 `pc_gen.redir_pend_q` 拍数（目标挂起重呈现） | — |
| **f3_pend** | 窗口内 `fetch_pipe.f3_redir_pend_q` 拍数 | — |
| **f2stall** | 窗口内 `f1_valid && !fe_f2_valid_o` 拍数 | — |

## 3 基线（权威树 `31fd749c1`，i10 **1,903,038**）

```text
[fe3] n=91252 timeout=2 | mean: R1=1.00 R2=1.30 R3=1.62 ibuf=3.93 disp=4.93
[fe3] p50: R1=1 R2=1 R3=2 ibuf=3 disp=4 | f1_hold=107673 f3_pend=58618 f2stall=133307
      noid@redir=35841 redir_pend=75932 | flushall=0 hold_fa=0 hold_misp=35841 nordy=35841
[fe3] hist ibuf = 0,0,0,46778,27812,7984,2852,3237,383,578,825,166,263,199,35,16+:140   (p90=5, p99≈8)
[fe3] hist disp = 0,0,0,0,46778,27812,7984,2852,3237,383,578,825,166,263,199,16+:175   (p90=6)
```

- 非侵入自证：带 `+fe3` 的 i10 = **1,903,038**，与不带逐拍相同（同一 ELF/配置）。
- **`noid@redir = 35,841 / 91,252 = 39.3%`**：执行级重定向当拍 FTQ 满（`alloc_ready_o=0`），
  `flush_all_i` 全程 0 ⇒ 与 trap/fence 无关，是"exec redirect 未同拍通知 FTQ 回收 id"。
- 这是 ② 的目标量：**保守 35.8k 拍（1.88%）**，乐观至 ~4.7%。

## 4 A/B 时看什么

| 指标 | 基线 | 期望 |
|---|---|---|
| `noid@redir` | 35,841 | **≈0** |
| `redir_pend` 窗口拍 | 75,932 | 显著下降 |
| `ibuf` 均值 / p50 | 3.93 / 3 | ≈3.0 / 3 |
| `disp` 均值 / p50 | 4.93 / 4 | ≈3.9 / 4 |
| i10 cycles | 1,903,038 | **≤**（≥1% 才值得合） |
| `robempty` / `qe`（`+wh2`） | 见 struct 报告 | 应随 refill 变短而下降 |
