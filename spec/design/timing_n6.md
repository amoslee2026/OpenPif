---
title: "N6 预布局时序评估（block 级 DC）"
type: narrative
purpose: research
audience: both
direction: output
status: draft
version: "1.1.0"
created: "2026-11-18"
updated: "2026-11-18"
tags: [timing, n6, tsmc, dc, synthesis, pre-layout]
section_meta: []
related_docs:
  - "architecture.md"
  - "area_power.md"
  - "../../plan/ongoing/phase3_rtl_plan.md"
---

## 快速导航

| 想找 | 去 |
|---|---|
| 方法与环境 | §1 |
| 结果表 | §2 |
| 结论与结构性动作 | §3 |
| 复现 | §4 |

# N6 预布局时序评估（block 级 DC）

## 1 方法与边界

- 工艺/库：TSMC N6 8-track base SVT，`tcbn06_bwph240l8p57cpd_base_svt_100a/0F45001_20201215`，`tt_0p75v_25c_typical_ccs`（`tcbn06_bwph240l8p57cpd_base_svttt_0p75v_25c_typical_ccs.db`，1 267 个库单元，单位 ns/pF）；ULVT 交叉验证同族（`tcbn06_bwph240l8p57cpd_base_ulvttt_0p75v_25c_typical_ccs.db`）。
- 工具：<EDA_NODE> `dc_shell U-2022.12-SP3`；流程 `analyze -format sverilog → elaborate → link`，ideal wire、零 I/O 延迟、15 ps 输入转换、5 fF 输出负载，`compile_ultra -no_autoungroup [-retime]`。
- **约束扫描**：`create_clock` 分别取 0.50 / 0.45 / 0.40 ns；表中数值取 `report_timing` 的 **data arrival time**（不是 `period − slack`，避免 slack≈0 时同义反复）。`-retime` 与不带 `-retime` 各跑一遍。
- **derate**：`derated = arrival × 1.25 + 0.05 × period`（1.25 覆盖 ideal wireload 与布局后增长；25 ps 覆盖 0.75 V 下 OCV/skew，取 tightest-met 约束的 period）。
- **范围**：不含任何 SRAM/宏（每份 area report 均为 `Number of macros/black boxes: 0`；`prf_bank` 18 432 = 288×64 个 flop、`tage_pred` 39 369、`rename_alloc` 4 633、`issue_select` 384）。PRF/预测器/RAT/freelist 用 flop 阵列实现，只度量其下游组合逻辑；L1/L2/PRF/TAGE 宏访问时间 **未计入**，须由 memory compiler / `.lib` 补齐。
- 结论是 **pre-layout，不是 signoff**；ideal wire 的乐观量由 1.25× derate 近似抵偿。

## 2 结果（constraint sweep，SVT 8-track，derated）

`arrival@500/450/400` = dc_shell 在该约束下最差路径的 data arrival；`raw` = tightest-met 的 arrival；`derated` = raw×1.25 + 0.05×period。

| Block | arrival@500 | arrival@450 | arrival@400 | met | raw (ps) | derated (ps) | derated fmax | cells | area (µm²) | 关键路径 |
|---|---|---|---|---|---|---|---|---|---|---|
| `alu64` | 490 | 430 | 380 | ✅/✅/✅ | **380** | 495 | **2.02 GHz** | 2 511 | 152 | `b_i[1] → y_o_reg[0]/D`（22 级：加法→移位→比较→6:1 mux） |
| `prf_bank` | 480 | 440（retime 430） | 400（retime 390） | ✅/✅/✅ | **400** | 520 | **1.92 GHz** | 360 674 | 27 379 | `waddr_i[27] → mem_reg[86][11]/D`（13 级，8 写口地址译码→flop D） |
| `rename_alloc`（FIFO freelist） | 500 | 430 | 400（retime 380） | ✅/✅/✅ | **400** | 520 | **1.92 GHz** | 45 015 | 3 840 | `head_reg[0]/CP → alloc_tag_o[15]`（head 指针→256:1 读→分配 tag） |
| `tage_pred` | 480 | 430 | 390 ❌（−10 ps） | ✅/✅/❌ | **430** | 560 | **1.78 GHz** | 153 471 | 17 226 | `pc_i[2] → pred_tgt_o_reg[28]/D`（27 级：哈希→tag 读/比较→provider→39-bit target mux） |
| `issue_select`（rank） | 480 | 450 ✅（余 0.1 ps） | 450 ❌（−47 ps） | ✅/✅/❌ | **450** | 585 | **1.71 GHz** | 48 424 | 3 601 | `age_reg[23][3]/CP → age_reg[3][1]/D`（并行 age 比较阵 + 6 级 popcount rank） |

retime 变化：`prf_bank` 400→390 ps、`tage_pred` 390→370 ps（因此 400 ps 约束下由 FAIL 转 PASS，derated 482.5 ps → **2.07 GHz**）、`rename_alloc` 400→380 ps（derated 495 ps → **2.02 GHz**）；`alu64` 与 `issue_select` 不变（`issue_select` 在 500 ps 档反而 480→500）。即 retime 对 mux/阵列类逻辑有 10–20 ps 收益，对比较器/popcount 树无效。

**已作废的首轮实现（保留作结构代价对照，不作为频率上限）**：

| Block（v1，superseded） | arrival@500 | cells | area (µm²) | 原因 |
|---|---|---|---|---|
| `issue_select` v1：3 棵 64 项 age tournament 串联 + AGU 2 级链 | 1 577 ❌ | 22 378 | 1 723 | 每端口串行仲裁，非架构必然 |
| `rename_alloc` v1：256-bit free vector 的 6-deep FFS 弹出 | 1 544 ❌ | 26 856 | 2 557 | FFS 链，非架构必然 |

结构代价：`issue_select` 2.2× 面积（22 378→48 424 cells）换来 1 577→450 ps（3.5×）；`rename_alloc` 1.7× 面积（26 856→45 015 cells）换来 1 544→400 ps（3.9×）。

**ULVT 交叉验证（重写后的 block，noretime）**：`alu64` 490/440/380 ps、2 436 cells/150 µm²（延时不变，面积 −3%）；`rename_alloc` 480/440/390 ps、44 833 cells/3 828 µm²（噪声内不变）；`issue_select` 490/450/**380 ps**（400 ps 约束下 PASS）、41 252 cells/3 156 µm²——同一约束下 SVT 需 56 969 cells/4 768 µm² 且只能到 450 ps。即 ULVT 对深逻辑块约 −15% 延时、−27% 面积，对已近满足的块只省面积。

## 3 结论与结构性动作

### 3.1 最终裁决

| 目标 | 结论 |
|---|---|
| **2.0 GHz（500 ps raw）** | 五个规范实现 block **全部 raw 满足**（`issue_select` 余 0 ps、其余 10–120 ps）；即 2 GHz 在 pre-layout 下可行 |
| **2.0 GHz（derated）** | 1.71–2.02 GHz：`alu64` 2.02、`prf_bank`/`rename_alloc` 1.92、`tage_pred` 1.78（retime 2.07）、`issue_select` 1.71（ULVT ~2.0+） |
| **legacy 1.5 GHz 名义（667 ps，历史档）** | 全部 PASS 且余量充足：最差 derated arrival 585 ps（`issue_select`），余 82 ps |

**结论句**：在 0.50 ns 约束下五个规范实现 block 全部满足（2 GHz 可行），derate 后落在 1.71–2.02 GHz；legacy 1.5 GHz 名义（667 ps，历史档）所有 block 都有余量（最差 585 ps），2.0 GHz 上行时 `issue_select` 是唯一的结构性瓶颈（SVT 1.71 GHz，换 ULVT 可到 ~2.0+）。

1. **2.0 GHz 不再被判为不可达**：首轮「1.55 GHz 上限」是微基准写法造成的（串行 age tournament、FFS 弹出链），重写后 `alu64`/`prf_bank`/`rename_alloc`/`tage_pred` 都能在 0.50 ns 单拍收敛。
2. `issue_select` 用 **单次并行 rank 仲裁**（每项与同类可发射项比 age，6 级 popcount 得 rank，端口取 rank 0..3 / 0 / 0..1）替代三串 tournament：1 577→450 ps，代价 2.2× 面积；SVT 下仍需再收 50 ps 才能在任何约束档都干净 PASS，**ULVT 或把它拆成两拍是 2 GHz 的唯一剩余动作**。
3. `rename_alloc` 用 **FIFO 指针 freelist**（head/tail 计数 + 256 项数组，分配=头部连读 6 项、退休=尾部写入）替代 6-deep FFS：1 544→400 ps，代价 1.7× 面积；12 路 RAT 读 + 6 路目的写 + 4 checkpoint 均保留。
4. `tage_pred` 的 noretime 在 0.40 ns 差 10 ps、retime 通过（370 ps）：说明其深度已贴近边界，2 GHz 上行时应保留 retime 或把 provider/alt 选择切一拍。
5. `prf_bank` 的瓶颈是 **8 写口地址译码 → flop D**（13 级），不是读 mux 树；真实宏下这条路径会消失，PRF 的面积/时序应按 memory compiler 重新评估（当前 27 379 µm² 是 flop 阵列的悲观值）。
6. 频率口径（2026-12-03 用户裁定）：目标 **2.5 GHz / 400 ps**（`required_D ≈ 328.5 ps`），本文 1.5 GHz / 667 ps 结论整体转为历史档，2.5 GHz 差量与拆级计划见 `plan/ongoing/timing_2p5g.md`；legacy 1.5 GHz 现有结构直接可用；`2.0 GHz`（里程碑）需（a）`issue_select` 换 ULVT 或切两拍，（b）`tage_pred` 保留 retime / 切一拍，（c）其余三块无动作，且仍无签核保证。

## 4 复现

```bash
bash utils/n6_timing.sh                       # 5 block × 2 mode × 3 约束档（N6_PERIOD="500 450 400"）
N6_PERIOD="500" N6_MODES=noretime bash utils/n6_timing.sh issue_select
N6_DB=<ulvt .db> N6_RDIR=n6_timing_ulvt bash utils/n6_timing.sh alu64 issue_select rename_alloc
bash utils/n6_timing.sh --collect-only        # 由远端产物重建 JSON/汇总表
```

- 脚本支持约束列表（`N6_PERIOD`）、模式（`N6_MODES`）、并行度（`N6_JOBS`）、库切换（`N6_DB`/`N6_RDIR`）、长任务 `N6_DETACH=1` 以及只汇总 `--collect-only`；退出码 3 = dc_shell 缺失或任一 (block,mode,period) 无结果。
- 产物：`logs/timing/latest/<block>_<mode>_p<period>.{json,kv,timing.rpt,area.rpt,qor.rpt,units.rpt}` + `log_*.txt`；ULVT 结果另存 `*_ulvt.json`。
- 远程工作目录 `<EDA_NODE>:~/n6_timing/{src,work,out}`（SVT）与 `<EDA_NODE>:~/n6_timing_ulvt/...`（ULVT），均可丢弃；`/pdk` 未修改。库/角/单位/derate 假设打印在每份报告首行。
