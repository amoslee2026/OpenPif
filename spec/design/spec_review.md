---
title: "OpenPif（原 OPENPIF）第一阶段规格基线评审（spec_review）"
type: composite
purpose: spec
status: draft
version: "0.4.2"
created: "2026-11-18"
updated: "2026-11-18"
audience: both
direction: output
tags: [spec-review, consistency, interface, traceability, gate, phase1]
related_docs:
  - requirements.md
  - architecture.md
  - verification_plan.md
  - microarch/interface.md
  - microarch/backend.md
  - ../../rtl/common/openpif_types_pkg.sv
  - ../../plan/goal.tsv
section_meta: []
---

verdict: PASS

> **历史评审报告（2026-11-24 一次基线）**：当时 15 条 SC、S-ELF ≥9.0 口径；后续用户裁决已扩至 19 条 SC、legacy 9.0/SC-1-11 waived、当前性能硬门为 SC-1-17（asm10 ≥7.2），并新增 2.5 GHz signoff 标准（见 `plan/goal.tsv`、`requirements.md` §3.3、`verification_plan.md` §6.4）。本报告仅作历史记录，不再作为当前判据口径。

# OpenPif（原 OPENPIF）第一阶段规格基线复核（spec_review, round 5）

本轮复核 2026-11-18 基线评审（v0.1.0，26 缺陷：3 blocker / 12 major / 11 minor）及其
D-19b/D-11b 两个 follow-up 的最终修复，并检查修复是否引入新的跨文档冲突。本轮增量复核
2026-11-18 新增的厂商工具链兼容要求（`requirements.md` §2.5/R-13/O-06、`SC-1-15`），
不重审 D-01..D-26 的语义。只判定与取证，不修改被评审文件。

- 日期：2026-11-18
- 范围：`spec/design/{requirements,architecture,area_power,verification_plan,model_spec,perf_model}.md`、
  `spec/design/microarch/{interface,frontend,bpu,rename_dispatch,backend,memory,l2_bus,system,fpu_vector}.md`、
  `rtl/common/{openpif_params_pkg,openpif_types_pkg}.sv`、`plan/ongoing/{phase1_microarch_plan.md,goal.tsv}`、`plan/goal.md`
- 方法：逐条重读原缺陷命中的语义位置，再沿消费侧取证；数值以 `openpif_params_pkg.sv` 为唯一来源，
  跨 block 字段以 `interface.md` 为唯一契约；行号为本快照实测。
- 判定口径：blocker/major 全部清零才 PASS；minor 可登记 ledger 后放行。JSON 中的
  blocker/major/minor 记为**仍 OPEN 的条数**。

## 1 三条 blocker 的最终状态

### D-01 — FIXED
`types_pkg.sv:35-49` 使用架构 `mcause` 编码 0/1/2/3/4/5/6/7/8/9/11/12/13/15，`EXC_NONE=31` 仅作哨兵；
`interface.md:129` 为 5 bit。消费侧 `system.md:144`（`mtval` 表）、`memory.md:189-191`（4/5/13、6/7/15、12/1）、
`frontend.md:248-249`（1/12、illegal=2）、`fpu_vector.md:192-193`（13/15）一致。

### D-02 — FIXED
`backend.md:42,56` 与 `params_pkg:32-33` 均为 int 288×64 / fp 160×64；
`interface.md:60-61`、`architecture.md:124-125`、`area_power.md:99-100`、`rename_dispatch.md:74`、
`fpu_vector.md:51` 一致。全库无 192/128 PRF 基线残留（降配敏感度行与变更记录除外）。

### D-03 — FIXED
`wb_pkt_t` 已增 `fflags[4:0]`（`types_pkg.sv:192`，注释「仅 is_fp；随 wb 写入 `rob_entry_t.fflags`」）；
`interface.md:157,161` 已把 `wr_fflags[4:0]` 写回侧带写入契约（整数写回恒 0、FP 写回携带 flags、
`W1` 按序 OR 进 `fcsr.fflags`）；`fpu_vector.md:128` 已改为 `fflags`（`wb_pkt_t.fflags`）进 ROB。
配合已落地的 `fetch_pkt_t` `ftq_id/fault`、`uop_t.ftq_id` 3 bit、`br_mask` 16 bit、
`rob_entry_t` 的 `is_branch/serializing`、`lsq_entry_t` 的 `pc/exc_tval/replay_cnt/nc/merge_of/issued/completed/wb_ack`
与 `committed` 拼写，D-03 的 6 个子项全部关闭。

## 2 缺陷状态表（D-01..D-26、D-19b、D-11b）

| ID | 严重度 | 状态 | 证据（当前快照 file:line） | owner |
|---|---|---|---|---|
| D-01 | blocker | FIXED | `types_pkg.sv:35-49` 架构 cause；`interface.md:129` 5 bit；`system.md:144`、`memory.md:189-191`、`frontend.md:248-249`、`fpu_vector.md:192-193` 一致 | T-SYS/T-EX |
| D-02 | blocker | FIXED | `backend.md:42,56` 与 `params_pkg:32-33` 为 288×64/160×64；`interface.md:60-61`、`architecture.md:124-125`、`area_power.md:99-100`、`rename_dispatch.md:74`、`fpu_vector.md:51` 一致 | T-EX/T-REN |
| D-03 | blocker | FIXED | `types_pkg.sv:192` `wb_pkt_t.fflags`；`interface.md:157,161` `wr_fflags` 侧带；`fpu_vector.md:128` `fflags`；`types_pkg.sv:209-217` fetch 包含 `ftq_id/fault` | T-FE/T-REN/T-EX/T-MEM |
| D-04 | major | FIXED | `requirements.md:199-209` 合计 2.68 / 3.00；逐行和 `0.15+0.13+0.10+0.32+1.00+0.27+0.31+0.40 = 2.68`，上限和 `= 3.00` | ReqSpec |
| D-05 | major | FIXED | `area_power.md:42,46` target 3.00、点估计 2.68；`:138-160` 以 2.973/3.00 = 99.1% 判 PASS，余 0.027；`requirements.md:225-226` 同值 | AreaPower |
| D-06 | major | FIXED | `l2_bus.md:50,61,70` 与 `params_pkg:118` `L2_MSHR=32` 一致；MSHR 索引 5 bit（`l2_bus.md:150`） | T-L2 |
| D-07 | major | FIXED | `l2_bus.md:60` setup 1/1；`:122-130` 默认 L2 hit=10、refill=12；`params_pkg:116-117` 同值；`model_spec.md:131` 10 拍 | T-L2/T-MODEL |
| D-08 | major | FIXED | `verification_plan.md:88` R-PRIV-06 已为 PMU 8 计数器（`mhpmcounter3..10`，11..31 illegal）；`system.md:41,52,76`、`params_pkg:97`、`requirements.md:55,81,262` 一致 | T-SYS/VerifyPlan |
| D-09 | major | FIXED | `model_spec.md:163-165` openpiflike=12 级、OpenPif=13 级；`architecture.md:211-213` 同口径；§3.4 有 2.4% 级数偏置量化 | T-MODEL |
| D-10 | major | FIXED | `verification_plan.md:127` R-PERF-05、`:219` §4.2 门、`:285` §6.2 第 4 条均为三带（≤5% 通过 / 5–15% 校准 / >15% 失效） | VerifyPlan |
| D-11 | major | FIXED | `goal.tsv` 新增 `SC-1-14`，`check_cmd` 判 `logs/rtl_model/latest/compare.json` 的 `within_band==true`；`SC-1-11` 校验 S-ELF score/CRC/SHA256/isa | PERF/Goal |
| D-12 | major | FIXED | `backend.md:94-106` 203 bit，字段和 `1+8+4+6+27+3+9+9+64+39+4+1+10+16+2 = 203`；`:53` 与 `area_power.md:101` 同改 203；`interface.md:132` `br_id = BR_ID_W`(2)，与 `types_pkg.sv:96`、`bpu.md:56`、`frontend.md:67`、`rename_dispatch.md:144`、`backend.md:77` 一致 | T-EX |
| D-13 | major | FIXED | `params_pkg:111` `MISA=0x8000_0000_0014_112f`，bit7/21/23=0；`system.md:85-86` 同值并逐位说明 | T-SYS |
| D-14 | major | FIXED | `l2_bus.md:62,88,155` 主口 `BUS_ID_W=4`/`AxID[3:0]`、DCP slave `DCP_ID_W=5`；`params_pkg:121,127` 同值；`requirements.md:56` 的 4-bit 仅指 ACE-lite 主口 | T-L2/BUS |
| D-15 | minor | FIXED | `frontend.md:118-119` 32 B 内最多 16 条 RVC、`inst_cnt` 0..8 为交付条数；`types_pkg.sv:214` 注释 32B fetch | T-FE |
| D-16 | minor | FIXED | `bpu.md:51,70` 明确 `T0` + `T1..T12` = 13 个阵列，`BPU_TAGE_TABLES=12` 只计 tagged 表 | T-BPU |
| D-17 | minor | FIXED | `phase1_microarch_plan.md:72` 4 个 RAT checkpoint；`params_pkg:42` `RAT_CHECKPOINTS=4` | Planner |
| D-18 | minor | FIXED | `verification_plan.md:136-150` 已列 `SC-1-01..SC-1-15`；`goal.tsv` 15 条、`plan/goal.md` 15 条 | VerifyPlan |
| D-19 | minor | FIXED | `requirements.md:70` 定义第四态 `supported-but-default-off`；`:82` Zc* 归入该态 | ReqSpec |
| D-19b | minor | FIXED | `requirements.md:70,82`、`architecture.md:79-81`、`phase1_microarch_plan.md:41` 均写 Zc* 默认关闭、`misa.C` 不受影响 | ReqSpec/Arch |
| D-20 | minor | FIXED | `requirements.md:299-300` O-04/O-05 均标 RESOLVED 并给 `architecture.md` 锚点；`architecture.md:186,206,263` 为 `N=337,123` | ReqSpec |
| D-21 | minor | FIXED | `architecture.md:10` frontmatter tag 为 `13-stage`；正文 §3 为 13 级 | Arch |
| D-22 | minor | FIXED | `phase1_microarch_plan.md:102,120` 指向 `spec/design/perf_model.md`，该文件存在 | Planner |
| D-23 | minor | FIXED | `system.md:85` `misa.B` 条件含 Zbc；`requirements.md:97`、`architecture.md:72-77` 一致 | T-SYS |
| D-24 | minor | FIXED | `frontend.md:302-303` 变更请求 #4 已标已关闭；`architecture.md:118` 为 32 B/cycle | T-FE/T-BPU |
| D-25 | major | FIXED | `requirements.md:148-157` S-ELF 为唯一评分；`model_spec.md:194-218`、`verification_plan.md:197-199`、`goal.tsv` `SC-1-11` 均用 S-ELF；F-ELF 只作校准 | PERF/T-MODEL |
| D-26 | minor | FIXED | `requirements.md:140-146` §3.2 表完整，71.43 µs 行在表内 | ReqSpec |
| D-11b | major | FIXED | `goal.tsv` `SC-1-11` 校验 `.isa` 含 `zba/zbb/zbs` 且 `elf_sha256` 长度 64；`SC-1-14` 已立门 | PERF/Goal |

### 2.1 增量：厂商工具链兼容（2026-11-18）

`requirements.md:123-133` §2.5 新增兼容面，`:287` R-13 定门、`:319` O-06 记录 Zfh/`_Float16`
边界；`goal.tsv:17` 新增 `SC-1-15`，`verification_plan.md:149` 有对应行，`plan/goal.md:23`
判据数为 15。实测 `logs/toolchain/latest/report.json`：`default_rv64imafdc` retired 359,294、
`hp_default_on` retired 317,961，两 case 均 `crc_ok=true`、`traps=0`，`verdict=PASS`；
`python3 utils/goal_check.py --verify` → `rows=16 errors=0`。默认 multilib 的 libc 不含
`th.*`/zfh，`-mcpu=c920v2` 在 M4 前不兼容，XIE `th.*` 不在 M1–M3；这与 §2.2.1 默认档
（F/D/B/Zicond/Zicbo*，不含 Zfh）及 `misa`（V/H=0）不矛盾，Zfh 的补入仍由 O-06 的 `X-NN` 决定。

## 3 本轮 follow-up

| ID | 严重度 | 状态 | 证据（当前快照 file:line） |
|---|---|---|---|
| N-01 | minor | FIXED | `interface.md:138` `vec_ctl` 已为 21 bit，与 `types_pkg.sv:42-50` 的 `vm1+lmul3+sew3+nf3+mop2+vill1+vstart8 = 21` 一致 |
| N-02 | minor | FIXED | `phase1_microarch_plan.md:80` 已为 ROB `256×233 b`，`:99` 已为 core 2.973 / target 3.00 / 功耗 2.94 W（余 0.027 mm²）；`rename_dispatch.md:150`、`area_power.md:98`、`requirements.md:225` 一致 |
| N-03 | minor | FIXED | `params_pkg:87-90` 新增 `parameter bit ENABLE_ZC = 1'b0`，注释说明关闭时 cause 2 且 `misa.C` 不受影响；`interface.md:77` 有同义参数行 |
| N-04 | minor | FIXED | `requirements.md:159-164` 灵敏度已标 F-ELF（`N=337,123`）并重算 6.97/7.12/7.42/7.71/8.31；另给 S-ELF 2.07→7.00 脚注 |
| N-05 | minor | FIXED | `phase1_microarch_plan.md:100` 已为 15 SC；`:127` 已为 `SC-1-01..SC-1-15` |
| N-06 | minor | FIXED | `architecture.md:206` 与 `phase1_microarch_plan.md:48` 均标 `N=337,123` 为 F-ELF/仅校准，评分用 S-ELF `IPC ≥ 2.07` |
| N-07 | minor | FIXED | `requirements.md:123-133` §2.5、`:287` R-13、`:319` O-06；`goal.tsv:17` `SC-1-15` 校验 `.verdict=="PASS"` 且 ≥2 个 case `crc_ok/traps=0/retired>100000`；`verification_plan.md:149` 同证据 `logs/toolchain/latest/report.json`；report 两 case retired 359,294/317,961，均 `crc_ok=true`、`traps=0` |
| N-08 | minor | FIXED | `phase1_microarch_plan.md:127` = `SC-1-01..SC-1-15`；`goal.tsv` 15 行、`verification_plan.md` 15 个唯一 ID、`plan/goal.md` 15 条一致 |

## 4 修复后的交叉一致性抽查

| 检查点 | 结论 |
|---|---|
| `EXC_NONE=31` 消费者 | 无文档把 31 当 `mcause` 写入；`system.md:144` 的 `mtval` 规则只覆盖 0..15 |
| 5-bit cause 宽度 | `types_pkg` 枚举 5 bit、`interface.md:129` 5 bit、`backend.md:297` 变更请求 4→5 bit 一致 |
| PRF 288/160 | `params_pkg`、`architecture.md`、`backend.md`、`area_power.md`、`rename_dispatch.md`、`fpu_vector.md` 全库一致 |
| `MISA` 位图 | `0x8000_0000_0014_112f` = MXL + S/U + I/M/A/F/D/C/B；V/H/X 为 0，与 `system.md:85-86`、`requirements.md:97` 一致 |
| L2 MSHR/setup/latency | `L2_MSHR=32`、setup 1/1、hit 10 / refill 12 在 `params_pkg`、`l2_bus.md`、`model_spec.md` 一致 |
| 15 条 SC | `verification_plan.md` §2.2（15 个唯一 ID）、`goal.tsv`（15）、`plan/goal.md`（15）、`phase1_microarch_plan.md:100,127`（15）全部一致 |
| 评分 ELF | `requirements.md` §3.2.1、`model_spec.md` §4、`verification_plan.md` §4、`goal.tsv` `SC-1-11` 均以 S-ELF 评分、F-ELF 仅校准 |
| 面积链 | ROB 233 b、IQ 203 b、core 2.973 mm²、target 3.00 余 0.027 mm²、TDP 2.94 W，`requirements.md`、`area_power.md`、`logs/design/area_power.json` 一致 |

## 5 统计

- **blocker OPEN：0**
- **major OPEN：0**
- **minor OPEN：0**
- FIXED：26 条基线缺陷 + D-19b + D-11b + N-01..N-08
- `plan/ongoing/ledger_spec.tsv`：36 行全部「已修」，`utils/goal_check.py --ledger` 返回 0
- STALE：0

## 6 残余风险（不改变 PASS）

1. **面积 target 余量仅 0.027 mm²（0.9%）**：`area_power.md` §3 的 core 含 L1 = 2.973，
   target 3.00；cap 4.00 仍有 1.027 mm²。该余量远小于 §1.3 的 ±30% roll-up 带，属预算紧张而非越界，
   已在 `area_power.md:168` 显式记录。
2. **`openpiflike`+F-ELF = 5.3403 校准偏差**：`perf_model.md` §8 已分析，`plan/ongoing/decisions.md`
   3-xx 仍为 OPEN 用户决策。本评审不将其计为缺陷：它是里程碑豁免/口径决策，不是跨文档数值冲突；
   `openpif`+S-ELF 已 7.1017（`SC-1-11` 绿），`SC-1-12` 的 `compare.json` 带门与 7.2±10% 校准门是
   两个独立门（R-PERF-03 / `model_spec.md` §5）。
3. **SC-1-09 证据面**：`plan/ongoing/ledger_spec.tsv` 已落 36 行且全部「已修」；
   `utils/goal_check.py --ledger` 返回 0，无 ledger 时返回 2，空证据不再误判通过。

## 7 放行条件

1. blocker / major 已清零；D-01..D-26、D-19b、D-11b 全部 FIXED。
2. 无 residual minor；`plan/ongoing/ledger_spec.tsv` 36 行全部「已修」，
   `utils/goal_check.py --ledger` 返回 0（无 ledger 时返回 2，空证据不再通过）。
3. `SC-1-12` 的 `jq -e '.verdict=="PASS"'` 返回 0；`SC-1-15` 已由
   `logs/toolchain/latest/report.json` 判 PASS。

结论：**通过（PASS）**。三条 blocker 与全部 major 已关闭；修复未引入新的数值冲突
（PRF 288/160、13 级、`MISA`、L2 MSHR 10/12、S-ELF 评分口径均保持）。厂商工具链兼容
（`SC-1-15`）已以 V2.8.1 两 case 实测 PASS；`phase1_microarch_plan.md:127` 已改为
`SC-1-01..SC-1-15`，无 residual minor，`ledger_spec.tsv` 36 行全部关闭。
