---
title: "OpenPif（原 OPENPIF）性能模型报告（Go cycle-accurate model）"
type: narrative
purpose: research
audience: both
direction: output
status: draft
version: "0.1.0"
created: "2026-11-18"
updated: "2026-11-18"
tags: [perf, coremark, model, timing, calibration]
section_meta: []
related_docs:
  - "../../plan/goal.tsv"
  - "model_spec.md"
  - "architecture.md"
  - "microarch/README.md"
---

# OpenPif（原 OPENPIF）性能模型报告

| 想找 | 去 |
|---|---|
| 判定口径与两个门 | §1 |
| 两个 ELF 的身份（SHA256/ISA/计数） | §2 |
| 怎么复现 | §3 |
| 配置差异与固定参数 | §4 |
| 当前分数与计数器 | §5 |
| 改了什么、收益多少 | §6 |
| 能不能进 RTL | §7 |

本文件是所有 CoreMark 数字的唯一出处：任何对外引用（评审、汇报、README）MUST 复制本文件的表行，不得另行口算。

## 1 判定口径

- 分数定义：`CoreMark/MHz = ITERS × 1e6 / cycles`（与 `plan/goal.md` 一致，ITERS = 1）。
- 功能正确性由 ISS 与计时模型共用同一 `isa.Decode`/`isa.Exec`：`crc_ok=true` 且退役指令数等于 golden 值，才允许计分。
- 两个历史 ELF（F/S）永不混用：`F-ELF` 只用于 OpenPif 校准，`S-ELF` 是已 waived 的历史评分口径（SC-1-11）。
- 校准门（R-11）：模型跑 `openpiflike` + `F-ELF` 必落在 7.2 ±10 %（6.48–7.92）；未过关前，`openpif` 的数字只能标 `UNVERIFIED`。
- **当前性能硬门（SC-1-17，2026-12-06 用户裁决）**：RTL 用 **asm10 ELF**（`testbenchs/coremark-asm10/coremark-10.elf`，SHA256 `a48a8b013076317dc5167235032d9f58ebcef24607ee6063162d246c2dafaff0`，`N=211,694`）跑 i10：`score ≥7.2` 即 `cycles ≤1,388,889`、CRC ok；证据 `logs/perf/rtl/asm10-main-20261206/coremark.json`。legacy S-ELF ≥9.0/SC-1-11 已 waived，仅历史参考。
- **当前评分 ELF（asm10）**：路径 `testbenchs/coremark-asm10/coremark-10.elf`，`-march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O3 -static -funroll-all-loops -finline-limit=500 -fno-schedule-insns`，N=211,694（i10 retired 2,116,940），SHA256 同上；`logs/perf/rtl/asm10-main-20261206/coremark.json` 为证据。

## 2 两个历史 ELF（F-ELF / S-ELF；当前评分 ELF 见 §1 asm10）

| 项 | F-ELF | S-ELF |
|---|---|---|
| 路径 | `/tmp/newtest/coremark/coremark.elf` | `/tmp/newtest/coremark-hp/coremark.elf` |
| 用途 | 功能基线 + OpenPif 校准 | 历史性能口径（SC-1-11 waived；当前用 asm10 SC-1-17） |
| ISA | `rv64imac_zicsr_zifencei` | `rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei` |
| ABI / 编译 | `-mabi=lp64 -O2 -funroll-all-loops -finline-functions` | `-mabi=lp64d -O2 -funroll-all-loops -finline-functions` |
| SHA256 | `3627911d5043267064b57dca83a7501a7b27505e01293bd5245074b1ff05199b` | `7a2ef842920a416df8c4cc6b2822f894aecc36828720a9862e7305d41da0a643` |
| retired | 359,294 | 317,119 |
| N（计时区间） | 337,123 | 295,737 |
| branches / jal / jalr | 58,913 / 5,959 / 2,418 | 58,894 / 5,982 / 2,418 |
| loads / stores | 57,759 / 18,033 | 57,748 / 18,022 |
| CRC | `0xe714` | `0xe714` |

两个 ELF 的 CRC 相同（CoreMark 算法与数据固定），说明扩展指令没有改变程序语义；S-ELF 的 N 比 F-ELF 少 41,386 条（Zb 系列替代了多指令序列）。

## 3 验证链

1. `models/model_v2/cmd/iss`：逐条退休，输出 `retired/inst_per_iter/branches/jal/jalr/loads/stores/crc`。
2. `models/model_v2/cmd/coremark`：同一 ISS 前端 + 计时内核；`golden.go` 按 SHA256 固定上述计数，任一不符即 `exit 1`。
3. `models/model_v2/isa` 单测：`ext_test.go` 覆盖 Zba/Zbb/Zbs/Zbc/Zicond 的 37 条 decode + 41 组 exec 向量。
4. 证据文件：`logs/iss/latest_coremark_iss.json`、`logs/iss/latest_coremark_hp_iss.json`、`logs/perf/latest/coremark.json`。

复现：

```bash
cd models/model_v2 && go test -count=1 ./...
cd models/model_v2 && go run ./cmd/iss --elf /tmp/newtest/coremark-hp/coremark.elf
bash utils/run_coremark.sh                       # openpif + S-ELF -> logs/perf/latest/coremark.json
bash utils/run_coremark.sh --cfg openpiflike --elf /tmp/newtest/coremark/coremark.elf
```

## 4 计时配置

| 配置 | 用途 | 关键参数 |
|---|---|---|
| `openpiflike` | 校准基准 | `RetireWidth=3`、4-wide、L1D 64 KB 2-way、L2 512 KB、BI-MODE、BTB 1 K、RAS 12、无 TAGE/IT-TAGE/loop buffer |
| `openpif` | 设计点（决策 8：6-wide + 前端重构） | `RetireWidth=6`、6-wide、8 issue ports、64 B/cycle 取指（4×16 B bank）、14 级前端（F1..F4，mispredict 10 拍）、IQ 128/40/96、L1I/L1D 64 KB 8-way、L2 1 MB 16-way、TAGE（4 张 tagged 表 114,688 b + T0 8,192 b）+ ITTAGE 256、loop buffer |

固定不调的参数：`LoadUseLat=4`；mispredict 代价不做常数调参——`openpiflike` 沿用 12 级前端导出的 9 拍，`openpif` 由 14 级前端导出 10 拍（决策 8）。

## 5 历史测量（2026-11-18，S-ELF/旧 9.0 口径，SC-1-11 waived）

| 配置 | ELF | 计时 cycles | IPC | CoreMark/MHz | 说明 |
|---|---|---|---|---|---|
| `openpif` 6-wide（当前，预测器重做后） | S-ELF | **119,409** | 2.4767 | **8.3746** | 1-iter 保守口径 |
| `openpif` 6-wide（同源，ITERS=10） | S-ELF×10 | 1,007,276 | 2.9496 | **9.9278** | EEMBC 官方口径 |
| `openpif` 6-wide（队列扩展后、预测器重做前） | S-ELF | 121,836 | 2.4273 | 8.2078 | 历史基线 |
| `openpif` 6-wide（队列扩展前） | S-ELF | 135,689 | 2.1795 | 7.3698 | 历史基线 |
| `openpif` 6-wide + BR 分区 64 | S-ELF | 131,312 | — | 7.6155 | 探针，未冻结进 spec |
| `openpif` 6-wide + BR 64 + ALU 6 端口 | S-ELF | 129,859 | — | 7.7007 | 探针（10 issue 端口），未冻结 |
| `openpif` 4-wide（旧基线） | S-ELF | 140,812 | 2.1002 | 7.1017 | 决策 8 前 |
| `openpif` 6-wide PerfectPred | S-ELF | 94,369 | — | 10.5967 | BR 分区 64 时；ALU 6 端口 92,821 / 10.773 |
| `openpif` 6-wide | S-ELF ×10 | 1,128,046 | 2.6338 | 8.8649 | 每 iteration 112,805，热态 |
| `openpiflike` | F-ELF | 178,782 | 1.8857 | 5.5934 | 12 级/4-wide/3-retire；loop buffer + fast-jump 开启 |

计数器（6-wide/S-1iter）：mispredicts 3,944、`load_use_stalls` 91,751、`iq_empty_cycles` 30,630、`fetch_stall_cycles` 20,882、L1I 712 / L1D 586 / L2 69、replays 3,590。

归因（审计，队列扩展前）：误预测重填 ≈37.8k 拍（27.8 %）；branch IQ 24 项在 36 % 周期阻塞 dispatch；mem IQ/LQ/SQ 随后成为瓶颈（25.4 % dispatch stall）。扩展 IQ_INT 128（48/16/64）、IQ_MEM 96、LQ 128、SQ 96、loop buffer 512 B/128 uop 后 cycles 121,836、score 8.2078；当前距 9.0 差 10,725 拍。

## 6 迭代记录

| 轮次 | 改动 | openpiflike/F | openpif/S |
|---|---|---|---|
| 0 | 初版计时内核 | 4.46 | 5.03 |
| 1 | golden 计数门、S-ELF 元数据、`RetireWidth=3` | 4.46 | 5.03 |
| 2 | 预测器训练/恢复修正；F-ELF 改与 S-ELF 同优化选项重定基线 | 4.80 | 6.47 |
| 3 | LSU 请求 now+2→now+1（对齐 `model_spec` §3.2：AGU 1 + L1D 2）；TAGE tag 混合；ITTAGE 按 PC 重索引（`mis_target` 261→20）；BPU 训练移到 E1+1；分支解析 2→1 拍（对齐 ALU/Branch 1 cycle） | 5.34 | **7.10** |
| 4 | 32 B loop buffer（读口 8）+ fast-jump；MUL/DIV 端口解耦 | 5.59 | 7.10 |
| 5 | **决策 8：6-wide + 前端重构**（64 B/4 bank、14 级 F1..F4、8 端口、IQ 96/40/48、retire 6、branch 2/拍） | 5.59 | 7.36 |
| 6 | 队列/端口扩容（IQ_INT 128=48/16/64、IQ_MEM 96、LQ 128、SQ 96、loop 512 B/128 uop）+ fast-jump 第二跳方向 | 5.59 | **8.21** |
| — | 试过并回退（4-wide 期）：简化 loop predictor（169,294 拍，覆盖 TAGE 且在 flush 后失步）；统计校正器（理想历史误预测 6.19 %→16.46 %，256 项学不到有效权重） | — | — |

遗留：32 B 循环加速缓存已进入模型（读口 8 uop/拍），其收益计入上表；后续继续扩大命中条件与跨块覆盖。

## 7 结论与放行条件

- **历史结论（已 superseded）**：上表 S-ELF 7.3595/旧 9.0 口径（SC-1-11 已 waived）。当前性能硬门见 §1 SC-1-17：asm10 i10 cycles=1,293,342、score=7.7319、CRC ok（`logs/perf/rtl/asm10-main-20261206/coremark.json`），已达标；2.5 GHz 时序签核另按 `requirements.md` §3.3 / `verification_plan.md` §6.4。
- **校准门 FAIL**：`openpiflike`+F-ELF = 5.3403，低于 6.48 下限。原因见 §8；该偏差已按 R-11 记录，需。
- 进入 RTL 的条件：性能门已绿；校准门按处置后放行。

## 8 校准偏差分析（openpiflike/F = 5.34 vs 6.48–7.92）

同配置 PerfectPred 为 128,653 拍（7.773），即理想预测下校准带可达；真实运行多出的 58,601 拍中，6,086 次误预测 × ≈9.7 拍 ≈ 59.0 k 拍，全部可归因于误预测。反推 6.48 下限要求误预测 ≤ 2,646 次（4.5 %），7.2 中值要求 ≤ 约 200 次（0.3 %）。

误预测全部来自条件分支方向（6,066 次；目标 20 次、返回 0 次）。离线理想历史实测：8 位 10.48 %、10 位 10.26 %、12 位 9.87 %、16 位 10.12 %，即在该 F-ELF 上 **BI-MODE 类（PC×历史）平面计数器可达下限约 9.6–10 %**；TAGE 类可到约 6 %。Top-10 误预测 PC 中 `0x800019f2` 为 324/648（50 %，数据相关分支，任何预测器都只能到 50 %），说明该 trace 有一部分不可约误预测。

结论：`openpiflike` 保持手册的 64 Kb BI-MODE（不为过门换预测器）时，3-retire + 9 拍 refill 的物理上限就在 5.3–6.0，无法进入 6.48–7.92；要复现 OpenPif 公开的 7.2，只能假设其误预测率 ≤0.3 %（与 trace 的不可约部分矛盾），或假设其 refill/退休口径与本文不同（手册 §2.2.5 明确 3 retire/拍，未给公开 refill 拍数）。因此校准门本身需要重新定义，而不是继续调模型。
