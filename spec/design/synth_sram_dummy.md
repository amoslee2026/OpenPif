---
title: "综合 SRAM 方案：dummy SRAM（N6 无 SRAM compiler）"
type: spec
purpose: design
audience: both
direction: output
status: approved
version: "0.1.0"
created: "2026-11-24"
updated: "2026-11-24"
tags: [synth, sram, n6, dc]
section_meta: []
---

# 综合 SRAM 方案：dummy SRAM（N6 无 SRAM compiler）

## 决策（2026-11-24，）

TSMC N6 在本项目可用环境里**没有 SRAM compiler**，因此综合不引入真实 SRAM macro 的 `.lib/.db`，统一用 **dummy SRAM**：
`utils/synth/openpif_sram_model_stub.sv`（`(* blackbox *)` 端口桩，端口/参数与 `rtl/mem/openpif_sram_bb.sv` 完全一致）替代行为阵列
`rtl/mem/openpif_sram_model.sv`。文件表由 `python3 utils/synth/gen_filelist.py` 生成；**综合一律使用 `--sram-view blackbox`**（默认）：
每个阵列整体成为 `(* blackbox *)` dummy 宏，不展开内部 mux/parity/存储逻辑。
`--sram-view flop` 仅保留给「存储器内部时序/行为」的专项验证，不用于 signoff 综合。

## 这个口径能证明什么

- RTL **可综合性**：`openpif_core_top` / `openpif_cluster` 0 error 出网表（`SC-1-10` 的判据）。
- **逻辑侧** 面积/单元数、门级结构、关键路径（不含穿过 SRAM 的路径）。
- 卡死/悬空：黑盒端口在 elaborate 与 `check_design` 期暴露（`LINT-55` 会点名每个黑盒实例）。

## 这个口径不能证明

- **宏面积与时序**：dummy SRAM 无 `.db`，穿过 SRAM 的路径在 DC 里表现为零延迟/未约束 —— 相关 WNS **不可作为 signoff 依据**。
- 宏级功耗与 EM/IR。
- 因此 `dc_qor.json` 的 `wns` 只代表“纯逻辑路径”，SRAM 宏时序待真实 macro 库（`/pdk/vippdk` 提供或有 compiler 时）再补一轮。

## 复跑

```bash
DC_BACKEND=stock bash utils/dc_synth.sh --stage link               # 覆盖 SRAM 黑盒的 elaborate 快检
DC_BACKEND=stock EFFORT=medium RUN_TAG=latest bash utils/dc_synth.sh --stage compile
# 可选：逐阵列整体黑盒（I-71，省 109 flop / 3,195 cells，收益有限）
python3 utils/synth/gen_filelist.py --sram-view blackbox --out /tmp/f.f
```

## 关联

- 阵列清单与宏数据：`rtl/mem/sram_inventory.json`（面积/时序单列，不进逻辑面积）。
- 记录：`plan/ongoing/ledger_review.tsv`（I-44 文件表、I-71 黑盒视图）、`spec/design/timing_budget.json`（`period_ps=667`，SRAM 条目 `logic-only: N6 has no SRAM compiler…`）。
