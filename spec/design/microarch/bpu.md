---
title: "OpenPif（原 OPENPIF）分支预测单元（BPU）微架构规格"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [microarch, bpu, tage, ittage, ras, ftb, ubtb, redirect]
related_docs:
  - ../architecture.md
  - interface.md
  - frontend.md
  - ../../ip/pmu.md
section_meta: []
---

# 分支预测单元（BPU）微架构规格

| 我需要… | 章节 |
|---|---|
| 范围、参数与存储预算（可逐项相加核对）、模块与端口 | §1–§3 |
| 64 B/拍（4×16 B 块）下的预测时序 | §4 |
| uBTB / FTB / TAGE（4 表）/ ITTAGE / RAS 微结构与更新 | §5、§6 |
| 分支类型覆盖、组内四块仲裁、E1 恢复 | §7–§9 |
| `mhcr`/`mcor` 使能与无效化、PMU 抽头 | §10、§11 |
| 单元 TB 用例、断言、开放问题 | §12、§13 |

容量对齐 `architecture.md` §4（uBTB 256 / BTB 4096 两路 / TAGE 4 张 tagged 表 + `T0` 基表 = 122,880 b（120.0 Kb）/ ITTAGE 256 / RAS 32）；
取指宽度按 64 B/拍（4×16 B I-cache bank，4 块）执行（「接口变更请求」第 1 条已于 2026-11-18 关闭）；接口字段只引用 `interface.md`，手册页码 = PDF 页序。

## 1 范围

| 项 | 内容 |
|---|---|
| 负责 | 方向/目标预测（每拍 4 块 = 64 B）；F1 零气泡快预测与 F3 精预测；RAS；`br_mask`/`br_id`/`way_pred` 元数据；E1 解析后的训练与恢复；预测器无效化 |
| 不负责 | I-cache 与取指时序（`l1i`，T-FE）；loop buffer 旁路（T-FE）；checkpoint 物理恢复（`rat`，T-REN）；分支执行（`ex_branch`，T-EX）；`mhcr`/`mcor` 存储（T-SYS） |
| 约束 | 64 B/拍 = 4×16 B 块；E1 末重定向、penalty 10 拍；每拍最多 4 条 taken 预测、4 项训练写；依据：手册 §7.2.4–§7.2.8（p89–90）、§19.4.1.2（p395）、§19.4.1.3（p396–397）、表 15.9（p167–168） |

相对 OpenPif 的取舍：方向从 64 Kb BI-MODE 升级为 TAGE（4 张 tagged 表 + `T0` 基表，122,880 b = 120.0 Kb），BTB 从 1024/2048 单槽
扩到 4096 项 2 路双槽 FTB（单块内两条 taken 分支），RAS 从 12 层加深到 32 层。理由：10 拍 penalty 下
mispredict 率每降 1% 收益约 0.10 CPI，容量必须前置到方向预测。表数/历史长度取模型实测最优点
（8/16/32/64 位历史 × 2048 项），统计校正器与 loop predictor 实测中性或更差，已从设计中移除。

## 2 参数与存储预算

### 2.1 参数（`openpif_params_pkg.sv` localparam）

| 参数 | 值 | 参数 | 值 |
|---|---|---|---|
| `BPU_UBTB_ENTRIES` | 256（4 bank × 64，`pc[11:6]` 索引 + `pc[5:4]` bank） | `BPU_TAGE_TABLES` | 4（只计 tagged 表 `T1..T4`；另有 `T0` 基表，合计 5 个阵列） |
| `BPU_FTB_ENTRIES` | 4096（4 bank × 512 组 × 2 路，`pc[14:6]` 索引 + `pc[5:4]` bank，tag `pc[38:15]`） | `BPU_TAGE_ENTRIES` / `_HIST` | 2048 / 8,16,32,64 |
| `BPU_FTB_SLOTS` | 2（每 16 B 块） | `BPU_ITTAGE_TABLES` / `_ENTRIES` | 4 / 64（合计 256） |
| `BPU_FETCH_BLOCKS` | 4（每拍 64 B = 4×16 B 块） | `BPU_RAS_ENTRIES` | 32 |
| `BPU_GHR_BITS` / `BPU_IH_BITS` | 256 / 56 | `BPU_SUQ_ENTRIES` / `BPU_AL_ENTRIES` | 16 / 16 |
| `BPU_CHKPT` / `BPU_BR_ID_W` | 4（= `RAT_CHECKPOINTS`）/ 2 | `BPU_SLOT_W` / `BPU_MASK_W` | 3（块内 `pc[3:1]`）/ 16 |

### 2.2 TAGE 表几何——方向预测合计 122,880 b = 120.0 Kb（与架构 §4 的 120 Kb 一致）

| 表 | 项数 | `H_i` | tag+ctr+u | 位宽 | 存储 |
|---|---|---|---|---|---|
| `T0` | 4096 | 0 | 0+2+0 | 2 | 8,192 |
| `T1` | 2048 | 8 | 10+3+1 | 14 | 28,672 |
| `T2` | 2048 | 16 | 10+3+1 | 14 | 28,672 |
| `T3` | 2048 | 32 | 10+3+1 | 14 | 28,672 |
| `T4` | 2048 | 64 | 10+3+1 | 14 | 28,672 |
| `T1..T4` 小计 | 8,192 | — | — | — | **114,688** |

表数口径：本表枚举 **`T0` + `T1..T4` = 5 个阵列**。`T0` 是 `H_0 = 0`、无 tag 的**基表**（tag+ctr+u = 0+2+0，
仅 2 位计数器），因此**不计入 `BPU_TAGE_TABLES = 4`**——该参数只数 tagged 表 `T1..T4`（4 张），
4 + 1 = 5 与表体枚举自洽。存储核对：`8,192 + 4×28,672 = 8,192 + 114,688 = 122,880 b`，即 120.0 Kb
（§10 的 `BHT_INV` 清的就是这些计数器与 `u` 位）。

统计校正器（`SC`）与 loop predictor（`LP`）**已移除**：模型实测两者对本负载为中性或更差，故不再占存储、
也不再有 `SC` 索引/`LP` 锁定逻辑（旧配置的 `SC` 3,072 b + `LP` 1,472 b = 4,544 b 一并删去）。每张 tagged
表按 fetch 位置拆成 4 个等容量 bank（bank 位 = `pc[5:4]`），2048 项 = 4 bank × 512，故**四块索引同拍读、
总容量不变**；`pc` 索引宽度 11 位拆 bank 后为 bank 内 9 位，10 位标签跨 bank 共用、宽度不变；索引
`idx = bank_idx ⊕ fold(GHR,H_i)`，标签用不相交历史切片 `hash(pc[VA_W-1:12], fold(GHR,H_i))`。表内计数器
3 位（0..7）、`u` 1 位，阈值 `ctr ≥ 4` 判 taken。

### 2.3 目标/间接/RAS/控制存储

| 结构 | 表项字段（位） | 每项 | 项数 | 存储 |
|---|---|---|---|---|
| uBTB | valid1 + tag27(`pc[38:12]`) + target38(`VA[38:1]`) + btype2 + ctr2 + off3 | 73 | 256 | 18,688 |
| FTB/BTB | valid1 + tag24(`pc[38:15]`) + 2×slot{valid1+off3+target38+cond1+btype2} | 115 | 4096 | 471,040 |
| FTB LRU | 每组 1 位（512 组/bank × 4） | 1 | 2048 | 2,048 |
| ITTAGE | 4 表 × 64 项：tag8 + target38 + ctr2 | 48 | 256 | 12,288 |
| RAS | 32×38(`VA[38:1]`) + ptr5 + 4 检查点×5 + ovf2 + 回滚日志 8×(br_id2+idx5+addr38+v1) | — | — | 1,611 |
| 历史 | GHR256 + 检查点 4×256 + TAGE 折叠 4×(10+10) + ih56 + ih 折叠 4×(6+6) + ih 检查点 4×56 | — | — | 1,688 |
| SUQ | seq4 + br_id2 + pc39 + taken1 + target38 + btype3 + provider3 + altptr4 | 94 | 16 | 1,504 |
| AL | seq4 + tbl2 + bank1 + set10 + way1 + valid1 | 19 | 16 | 304 |
| **合计** | | | | **632,051 b = 617.2 Kb = 79,006 B ≈ 77.2 KB** |

核对：18,688 + 471,040 + 2,048 + 122,880 + 12,288 + 1,611 + 1,688 + 1,504 + 304 = 632,051。
SRAM：FTB 471,040 b = 4 bank × 2 way 共 8 个单端口阵列（读口 F1、写口 E1+1）；TAGE 4 张 tagged 表 × 4 bank
各 1R1W（114,688 b，共 16 个阵列）；`T0/ITTAGE/uBTB` 用 flop 阵列（读延迟 0 拍）；
flop 合计 632,051 − 471,040 − 114,688 = 46,323 b。

## 3 模块划分与端口

| 文件（`rtl/bpu/`） | 职责 | 关键端口 |
|---|---|---|
| `openpif_bpu.sv` | 顶层胶合、四块仲裁、PMU 抽头 | §3.1 |
| `openpif_bpu_ubtb.sv` | 4 bank × 64 项快预测表，四读 | `i_rd_blk[3:0]`, `i_rd_idx[3:0][5:0]`, `i_rd_pc_hi[3:0][26:0]`, `o_hit[3:0]/o_target[3:0][38:1]/o_btype[3:0][1:0]/o_ctr[3:0][1:0]/o_off[3:0][2:0]`, `i_wr_*`, `i_del_valid[3:0]/i_del_pc[3:0][38:0]` |
| `openpif_bpu_ftb.sv` | 4 bank × 512 组 × 2 路 × 2 槽 + LRU，四读 | `i_rd_pc[3:0][38:2]`, `o_way_hit[3:0][1:0]`, `o_slot_vld[3:0][1:0]`, `o_slot_off[3:0][2:0]`, `o_slot_target[3:0][38:1]`, `o_slot_cond`, `i_wr_*`, `i_inval_set/i_inval_way` |
| `openpif_bpu_tage.sv` | `T0`+`T1..T4`，四索引判定与训练 | `i_idx[3:0]`, `i_tag_hash[3:0]`, `o_dir[3:0]/o_provider[3:0][2:0]/o_alt[3:0][2:0]/o_conf[3:0][1:0]`, `i_upd_*[3:0]` |
| `openpif_bpu_ittage.sv` | 4 bank × 4 表 × 16 项间接目标 | `i_idx[3:0][3:0][3:0]`, `o_hit[3:0]/o_target[3:0][38:1]/o_tbl[3:0][1:0]`, `i_upd_*`, `i_inval` |
| `openpif_bpu_ras.sv` | 32 层栈 + 检查点 + 回滚日志，每拍 4 动作 | `i_push[3:0]/i_pop[3:0]`, `i_br_id[3:0]`, `o_top[3:0][38:1]`, `o_ovf`, `i_restore_*` |
| `openpif_bpu_hist.sv` | GHR/ih/折叠寄存器/4 检查点/长历史复位，每拍最多移 4 位 | `i_upd_valid[3:0]/i_upd_taken[3:0]/i_upd_pc[3:0]`, `i_restore_*`, `o_idx_pack/o_tag_pack` |
| `openpif_bpu_update.sv` | SUQ、AL、训练与无效化 FSM | `i_resolve_*[3:0]`, `o_train_*[3:0]`, `i_flush`, `o_busy` |

### 3.1 顶层端口（`openpif_bpu`）

| 方向 | 端口 | 宽度 | 说明 |
|---|---|---|---|
| in | `i_f1_pc` / `i_f1_valid` / `i_f1_way_pred` | 39 / 1 / 4×3 | F1 组地址（64 B 对齐；块 A/B/C/D = `pc`、`pc+16`、`pc+32`、`pc+48`）；四块 I-cache 命中路 |
| out | `o_f1_taken` / `o_f1_target` / `o_f1_pred` | 4 / 4×39 / 4 | uBTB 快预测（F1 组合输出、F1 末寄存；下标 0 = 块 A） |
| out | `o_f1_btype` / `o_f1_off` | 4×2 / 4×3 | 块内分支半字偏移，供 F4 打标 |
| in | `i_f2_pc` / `i_f2_valid` | 39 / 1 | F2 组地址（TAGE/FTB bank 读） |
| out | `o_f3_dir` / `o_f3_target` / `o_f3_override` | 4 / 4×39 / 4 | 精预测（F3 比较/选择后定案）；`override[i]` = 第 i 块与 F1 不同 |
| out | `o_f3_br_mask` / `o_f3_br_slots` / `o_f3_way_pred` / `o_f3_ras_action` | 2×16 / 4×2 / 4×3 / 4×2 | 两个 32 B 半区各 16 半字的 taken 掩码（uop 按 `pc[5]` 取）；每块槽数；路预测；RAS 动作 |
| in | `i_e1_br_valid` / `i_e1_br_id` / `i_e1_btype` / `i_e1_call_ret` / `i_e1_pc` / `i_e1_taken` / `i_e1_target` | 2 / 2×2 / 2×3 / 2×2 / 2×39 / 2 / 2×39 | E1 解析（最多 2 条/拍）：分类与实测 taken/target |
| in | `i_restore_valid` / `i_restore_br_id` / `i_trap_flush` / `i_fence_i` / `i_satp_wr` | 1×5 | 重定向与三类 flush |
| in | `i_mhcr_{bpe,btb,ibpe,rs,l0btb}` / `i_mcor_{bht,btb,ibp,l0btb,ras}_inv` | 5 / 5 | 使能电平；单拍有效化脉冲 |
| in | `i_e1_meta[1:0]` | 2×106（`bpu_meta_t`） | E1 训练元数据：`{valid, provider[2:0], alt[2:0], alloc_tbl[2:0], itbl[2:0], prov_ctr[2:0], alt_ctr[2:0], prov_u, t0_ctr[1:0], ittage_ctr[1:0], fold[3:0][9:0], btb_way[1:0], btb_way_vld, pred_taken, pred_target[38:1]}`；16 个 1R1W 阵列无空闲读口，训练必须盲写，故预测时刻的 ctr/u/折叠历史随 meta 带回 |
| in | `i_chk_valid[1:0]` / `i_chk_br_id[1:0][1:0]` | 2 / 2×2 | D2 checkpoint 分配快照（GHR/历史恢复点） |
| out | `o_pmu_evt[63:0]` / `o_dbg[127:0]` | 64 / 128 | 事件号索引脉冲；`o_dbg` 布局：[31:0] GHR[31:0]；[63:32] `{tage_provider[3:0][2:0], tage_alt[3:0][2:0], 8'b0}`；[95:64] `{tage_conf[3:0][1:0], prov_ctr[0], prov_u, t0_ctr[0], ubtb_ctr[3:0][1:0], pad}`；[127:96] `{ih[12:0], ras_unreliable, ras_ovf, ras_ptr, btb_lru_way, fj_pair_vld, i_e1_br_id}` |

除 `i_mhcr_*` 为电平外，`i_*_inv`、`i_restore_valid`、`i_e1_br_valid` 均为单拍脉冲；`o_f1_*` 与
`i_f1_pc` 同拍组合有效；全局 flush 只来自 W1 与 E1（`interface.md` §1）。

### 3.2 实现偏差（RTL 落地记录，2026-11-18）

| 项 | 规格 | 实现 | 理由 / 不变量 |
|---|---|---|---|
| fastjump 无效化 | 单拍清 4 项 | `i_inval` 分 2 拍清（2 项/拍），复位同样走 2 拍扫描 | 阵列由 `rtl/mem` 生成、无复位口；清空期间 `o_pair_vld=0`，不产生陈旧预测（`@spec-invariant`） |
| BTB LRU | 复位/无效化清 LRU | 复位不清；`BTB_INV` 512 拍扫描按同地址写 0 | LRU 与 valid 同拍写入，任何可命中的项其 LRU 已定义；复位清 LRU 会阻塞学习且无功能收益（`openpif_btb.sv` `@spec-invariant`） |
| RAS 回滚日志数据域 | 记录 `{vld,idx,addr}` 并回滚 | 数据域驱动 0，仅回滚 ptr/ovf | 4 个读口被 `o_top` pre-action 语义占满；恢复点以上的槽是写先于读，其数据不可能改变返回目标（`openpif_ras.sv` `@spec-invariant`） |
| **RET 分类缺失**（`I-380`） | §5.5：分类按 `interface.md` 的 `is_call`/`is_ret`；§7：`is_ret = (JALR\|C.JR\|C.JALR) && rs1∈{x1,x5}`，目标取 RAS 弹出、动作 pop；§11：PMU 0x08/0x09 分 `jalr`/`ret` | **历史实现**：`openpif_core_top.br_op_to_btype` 只按 `br_op`（JAL/JALR 两档）映射，未叠加 decode 早已算出的 `is_ret` ⇒ BPU 训练流里 RET 型根本不存在，ret 目标全部落到 ITTAGE。实测（CoreMark i10，`BpuHist @5fed6910f1`）：ret_tgt 14,158 的 hot 样本 14,142 **100% 错**，与 `[pmu] bpu ind_mispred` 14,206 交叉验证；RAS 只 push 不 pop（ovf 饱和）。**2026-11-27 S1**：`br_op_to_btype(op, is_ret, is_call)` 已落 RTL（JAL→`JALCALL`/`JAL`、JALR→`RET`/`JALR`） | 规格要求 ⇒ 是实现 bug，非性能特性。不变量：修好后 E1 报的 btype 在 uBTB（4 码）与 FTB 槽（5 码）里语义自洽，差异只体现在 push 判定 |
| **FTB 槽无 `is_call` 位**（`A-231`） | §7：push 只对 call（`rd∈{x1,x5}`）生效 | FTB 槽 = 2 位 btype + 1 位 cond（45 bit，`rtl/mem` 生成物**不可手改**；+1 bit 使 ×2 路 × 4096 项 = +8,192 b = +1.74%）。采用**零宽度编码**：`(cond=0, btype=2'd0)` 是空闲码点（cond=1 时 btype 无意义），表示 `JAL-call`；uBTB 保持 4 码（JAL-call 按 JAL 记）⇒ F1/软失效口径逐位不变 | 零面积、不动生成物；代价：F3 btype 解码多 1 级 2:1 选择（`ftbtype2bpu`）。残余缺口：`jalr`/`c.jalr` 的 call 无第 5 个码点，仍按 JALR/RET 处理（不 push），本负载静态站点 6 个 |
| E1 分支 lane1 | §9：最多 2 条分支/拍 | `i_e1_btype`/`i_e1_call_ret` 只搬 lane0 | **不是缺陷**：后端契约是单分支端口（`exec_top:335-341`，backend.md §3.1「lane1 永无分支 uop」）⇒ 补 lane1 需先改后端端口，不在本期范围 |

以上偏差均不改变软件可见行为；若后续需要单拍清空或完整回滚，需为对应阵列增加清空/多读端口并重跑 unit TB 与时序预算。

> 2026-11-27 追加三行：前两行是 ret/call 分类的实现偏差（指向 `I-380`/`I-386`、`A-231`），第三行是
> **设计契约**而非偏差（lane1 恒 0，不改）。RAS 的检查点缺口（`i_chk_valid` 恒 0 + `RAS_KEEP_ON_NO_CHK=1`
> ⇒ 错误路径 push/pop 不可撤销）属 rename 侧接口缺失，见 `reports/experiment/ret-ras-20261127.md` §9。

> **2026-11-27 S1 结果**：RET 分类与 call 判定（`JALCALL` 零宽度码点）已实现并实测，i1 上配对
> 从 `push:call = 15.9` 压到 5.0（冷启动段 1.68），但 F3 投机 RAS 无检查点 ⇒ 栈深在 0/32 两端
> 来回撞（i10 的 `cyc@32` 53.6%），ret_tgt 14,158 → 18,697、i10 +0.60% ⇒ **discard**（RTL 已回退，
> 实测与接口契约定案见 `reports/experiment/ret-ras-20261127.md` §9/§10）。

## 4 预测流水与时序（64 B/拍 = 4×16 B 块）

| 拍 | 动作 | 组合预算 | 产出 |
|---|---|---|---|
| `F1` | 组地址 → 四块地址（`pc`+0/16/32/48）；uBTB 四 bank 并行读（flop）+ RAS 四路栈顶读；同时算四组 TAGE（4×4）/ITTAGE（4×4）索引并寄存 | PC mux 4 级 + 8 位异或树 + 29 位比较，四块并行 | `o_f1_*[3:0]`（uBTB 命中零气泡改道） |
| `F2` | FTB 四 bank（SRAM）读、TAGE 16 个 bank、ITTAGE 16 个 bank 同拍出数据 | 索引分发 + 阵列读；不落比较逻辑 | 数据入 `F2` 末寄存器 |
| `F3` | 四块各 4 路 TAGE 比标签、选 provider/alt；四块 ITTAGE；四块 RAS 弹出地址与 FTB 槽比较；四块方向判定 + 目标 mux | 4×(4 路 3 位比较 + 优先级编码 + 39 位 mux) | `o_f3_dir/target[3:0]`、`o_f3_override[3:0]`（F3 末改道，2 拍气泡） |
| `F4` | 预测元数据随指令入 instruction buffer：2×16 半字 `br_mask`、`br_id` 预留、`way_pred` | — | 每半字 3 位标记 |
| `D2` | 译码确认为分支后分配 `br_id`（2 位轮转，4 个检查点在 R1 绑定，每拍最多 2 条） | — | `uop_t.br_id` |
| `E1` | 最多 2 条分支解析，实际 taken/target 送回 | 分支比较器（`interface.md` §6） | 重定向 + SUQ 入队 2 项 |
| `E1+1` | SUQ 出队训练 2 项（A/B bank 各一，无端口冲突） | 更新 FSM 1 拍/2 项 | 表项更新 |

时序等式（与 `architecture.md` §3 的 10 拍一致）：分支周期 `n` 进 F1，则 `F2=n+1`、`F3=n+2`、`F4=n+3`、
`D1=n+4`、`D2=n+5`、`R1=n+6`、`R2=n+7`、`I1=n+8`、`I2=n+9`、`E1=n+10`；重定向在 `n+10` 末生效，
正确路径 `n+11` 重进 F1，故损失取指槽 `n+1..n+10` 共 **10** 个（uBTB 命中 0；FTB/TAGE 命中在 F3 末改道，
即 2 拍气泡）。

唯一性能契约：**条件方向在 F3 定案（四块同拍），F1 只用 uBTB 的 2 位快速计数器**，故 uBTB 命中率决定平均
penalty，目标 CoreMark 热循环 ≥ 70%（平均 penalty ≈ 0.3 拍/组 + mispredict）。

### 4.1 索引流馈送契约（`i_f1_*` / `i_f2_*`）与 F3 定案归属（I-57）

`o_f3_*` / `o_f3_meta` 恒描述"**两拍前 `i_f1` 上的那个组**"（TAGE/ITTAGE 在 `i_f1` 拍算索引并寄存，
BTB 在 `i_f1` 晚 1 拍的 `i_f2` 读，三者 F3 拍汇合；`o_f3_meta.valid=snap_vld_f3_q`、`line=f3_blk_pc_q`
都是 `i_f1_*` 的两级延迟）。因此"`o_f3_*` 是否描述前端 F3 里的组"完全由**馈送**决定，BPU 内部无法修正：

- **契约**：`i_f1_*` 必须指向"下一个要进 F3 的组"——F2 不停顿时是本拍 F1 的组；F2 停顿时
  （`fetch_pipe.f2_hold_o`）必须切到 **F2 里的那个组**（`fe_f2_{valid,pc}`），`i_f2_*` 仍取该流的 1 拍延迟。
  这样"被索引的组在下一拍必进 F2、再下一拍进 F3"，`o_f3_*` 与 F3 组逐拍同源。
  停顿拍没有新的 `ftq_alloc_fire`，快照回填的 id 也要换成该组早已分配的 `fe_f2_ftq_id`（I-56 的 id 链）。
- **前端侧兜底（I-57a，已落地 `rtl/frontend`）**：`openpif_fetch_pipe` 在"快照窗口"（F2 组首个停留拍）
  把该组的定案分支锁进 F2 影子（`f2_pred_*_q`），随组带进 F3（`f3_snap_*_q`），用于 F3 定案。
  窗口 = "上一拍 F2 停住"这一拍（快照恒等于该组的窗口，且只有一拍），每组只消费一次。
- **未闭环（I-57b，core_top 补丁待应用）**：`rtl/core/openpif_core_top.sv` 目前仍把 `i_f1_*` 接在
  F1 流水上（`fe_f2_*` 只作观测），所以 F2 停顿的组在 F3 定案拍上拿不到自己的预测。selftest_loop 实测：
  应用 I-57b 后 `pcmis 550→411`、`ok 341→480`、`meta_upd 683→1152`（`retired/cycles/status` 不变）；
  残余 411 拍**全部**是"F3 停住不动"（`f3_pc_q`/`f3_seq_q` 与上一拍相同）——F3 被 F4/ibuf 反压占住而
  索引流已随 F2 换组，BPU 无停顿输入时结构性不可消，且本组定案已在入组拍锁存，不影响正确性。
  I-57a 单独在本 ELF 上**零差异**（含 taken 分支的组从未在 F2 停顿），见 `frontend.md` §9.1。

> **§5.3.1 索引/标签必须「可复现」（I-65）**
> TAGE 的索引与标签只能用**训练写回时同样可得**的键：`pc[14:6]`（bank 内索引）、`pc_hi` 与 GHR 折叠。`PredTagePC` 额外混入**块内半字号**：预测侧取 F1 的 `i_f1_off`（uBTB/快速跳转命中值，miss 时为 0），训练侧取实测分支 `pc[3:1]`——两者在 uBTB miss 的组上不同，读到的项与写回的项不是同一个，且写回值取自冷项（=0），已学项被反复打回弱 not-taken；再叠上 §5.1 的「F3 override ⇒ 删 uBTB 项」，形成「删项→miss→换项→再误判」的环。
> **当前契约**：`BPU_V2_TAGE_PC=0`。恢复该特性的前提是把**读时的 off** 随 `bpu_blk_meta_t` 带到 E1（`core_top` 从 `bpu_grp_meta_t.blk[b]` 搬一行），使训练写回同一项；不变量由 `tb_openpif_tage_rwcons` 锁住。实测 selftest_loop `mispredict 140→13`、`cycles 1217→712`；CoreMark i1 `cycles 374,588→328,794`（CRC 不变），ITERS=10 `3,435,463→3,001,588`。
>
> **`@spec-invariant`（I-65）**：TAGE 的**训练写回必须与预测读用同一个键**——`pc[14:6]`、`pc_hi`、GHR 折叠、以及（若启用 `PredTagePC`）**预测时那一次的 `off`**。任何只在写侧可得的键（实测 `pc[3:1]`）不得与只在读侧可得的键（F1 预测 off）混用；违反此不变量会让「读冷项、写别项」静默发生，实测代价 12% 级 Cycles。`BPU_V2_TAGE_PC` 默认 0 即该不变量的现行实现；恢复它必须先让 `bpu_blk_meta_t` 携带读时 off（见台账 `I-69`）。
> **`@spec-invariant`（GHR，I-70）**：预测侧插入点必须与检查点快照点**同拍且快照取插入前值**。
> 现行交付（`GHR_SPEC=1`，F3 定案拍插入 + 不回滚）**不满足**本不变量：快照（D2，`i_chk_valid`
> 恒 0 ⇒ 从不分配）与插入点不同拍，回滚无从谈起。两条自洽的做法（实测数据见下）：
> ① 把插入点后移到 D2，同拍写快照（`{GHR,ih}` 取插入前值），重定向恢复 + `PredHistFix`
>   补插实测方向 ⇒ 精确回滚；
> ② 关闭投机插入（`GHR_SPEC=0`），历史只由 E1 实测结果推进，不需要快照。
> 任何把插入提前到 F3 的改法都必须把**预测点那一刻**的 GHR 快照随 `bpu_grp_meta_t`
> 带到 rename（每块 ≥120 bit 量级），否则违反本不变量。

> **§5.3.2 I-70 实测结论（2026-11-24，CoreMark i1，同一 ELF，retired 357,922）**：
> | 配置 | cycles | 误预测 |
> |---|---|---|
> | `GHR_SPEC=1`，F3 插入，无回滚（现行交付） | 329,194 | 14,784 |
> | `GHR_SPEC=1`，F3 插入 + hist/RAS 检查点 | 332,224 | 15,218 |
> | `GHR_SPEC=1`，改 D2 插入 + 精确回滚（方案 ①） | 331,922 | 15,148 |
> | `GHR_SPEC=0`，无快照 | **321,575** | 13,889 |
> | `GHR_SPEC=0` + 快照回滚 | 331,262 | 15,229 |
> 结论：**任何投机插入都比"解析历史"慢**；`rename` 拍快照在解析模式下还会把"分支 rename
> 之后才解析的更老分支"的正确历史一起丢掉。因此 I-70 不作为性能手段交付（接线与快照
> 定时在 `I-70` 台账留证），`bpu_chk_valid` 保持恒 0；`BPU_V2_GHR_SPEC` 默认仍为 1（架构
> 结果两者一致，I-172 修复后 CRC 均为 0xfcaf）。

## 5 各表微结构

### 5.1 uBTB（256 = 4 bank × 64，直接映射）

- bank = `pc[5:4]`，bank 内索引 `pc[11:6]`，标签 `pc[38:12]`；命中输出 `target/btype/off` 与 2 位方向计数，每块只登记该块第一条 taken 分支；四块各用自己的 bank，故每拍 4 次查表、互不争用。
- 写：cond 分支 taken 或无条件/间接分支目标变更时由 SUQ 写，**同 bank 同索引的 F1 读用写旁路前递**（见下条），循环第 2 次迭代即命中。训练写/硬失效**零延迟**（请求当拍决策、当沿落表与槽归属镜像），与打拍前一致。
- 写旁路（2026-12-03 `D-BPU-631a`：**输出级实现**）：触发 = 本拍训练写与本 bank 的读口 **同 (bank, 组) 且写项 tag 命中读 tag**；命中后 F1 输出（`o_hit/o_target/o_btype/o_off/o_rvc`）直接取该写项。选择只用**请求寄存器的位选**（`wr_bank/wr_set`）+ 读侧 tag 比较，载荷直取 `i_wr_target/off/btype/rvc`，故写侧决策锥（槽归属镜像读 → `fn_pick` → 写仲裁）**不再进入读比较**（这正是 0.4 ns 档 `suq/out_q → f2_*` 0.39 ns / 39 级的主因）。优先级 = off 较小者（与 `fn_pick` 的"程序序更早者优先"同结论），并列取本拍写项。软失效的 `conf` 由写口旁路给出（`cw_*_q`，见下条），故"刚训练写的那一项"当拍即按 `2'b11` 判命中；`L0BTB_INV` 扫掠**不**走旁路（后台擦除，命中在下一个时钟沿后消失），`i_l0btb_en=0` 时仍一律不命中。极窄语义差见假设 `A-232`。
- 软状态写（`conf/dir/pend`）：写口**寄存一拍**（唯一流水级）。三者只决定"该项是否还可预测"，活项（`conf=3`、`dir>=2`）的值本来不变 ⇒ 预测侧无可观察差异；目的是把 `请求 → 镜像读 → fn_pick → 软状态写译码`（0.33 族）从块级最差族上摘掉。写侧决策读这三张表时用**待落写前递**（`fn_dir_rd/fn_conf_rd/fn_pend_rd`），保证连续两拍对同一项的训练写不会把 `dir` 读回 0。
- **同拍 dir 递减（I-5b，2026-12-04，`A-233`）**：软状态写口寄存一拍后，**本拍**这次 `dir` 递减对**本拍** F1 判定不可见（基线是"本拍决策、本拍判定"，因为 `dir_rd` 带同拍写旁路）。实测代价 = asm9（`coremark-10.elf`, i10）**+24,142 拍**（1,366,056 → 1,390,198），且与表写延迟无关（`7a5276ca6` 训练写整体打拍的版本与 `eb7ad53fb` 零延迟版**同数** 1,390,198）。修法：读侧只用**已可见信号**重建这次递减的作用——
  - 触发（`dec`）= 本拍有 `i_dir_valid && !i_dir_taken`、与该 bank 读口 **同 (bank, 组)**、且该槽 `valid && off == i_wr_off`（= 写侧 `fn_match` 同结论，表体与镜像同源）；
  - 作用 = `dir(3)→2` 仍判 taken；`dir(2)→1` **本拍**即不再判 taken。
  - 代价：`of`/`valid` 与 `dir_rd` 与 `b_hit` 同族到达，只加一次 3 位比较 + 一次 2 位比较，**不含写侧组合锥**（不引 `fn_pick`/镜像读/写仲裁）。
  - 残余差别（极窄）：另一 tag 同 off 的项、以及同拍训练写抢占该槽这两种情形下读侧的 `dec` 判定可能与写侧不同。
- **不要**给输出级写旁路（`I-5`）补 `dir>=2 / conf!=0` 门控（2026-12-04 实测，`A-233`）：补回后 asm9 1,390,198 → **1,398,691**（更差 8,493）。原因是该旁路只在"训练写与读同址"那一拍生效，被它多判出来的 taken 绝大多数是**正确**预测（刚训练成 taken 的冷项）；抑制它等于让 taken 分支走非零气泡（−10 拍级），比多一次 taken 错预测更贵。基线在该拍也判 taken，差别只在"哪一拍"。
- 逐项失效（I-65B，三档：`BPU_V2_UBTB_DEL_MODE` = off/hard/soft，默认 soft）：F3 定案与 F1 的 uBTB 命中在**方向**上不一致时，对当初命中的那一项（`i_del_valid[b]/i_del_pc[b]`）做失效，不必等 64 拍 `L0BTB_INV` 扫掠，也不会误清同 bank 其它索引的项。
  - `soft`（默认，条件分支）：**只把该项的预测侧使能 `conf` 饱和减 1**（2 bit/项，4×64 个 flop）；`conf==0` 时该项不再参与 F1 taken 预测，但表体的 `valid/tag/target/btype/off/RVC` 与训练写路径**一律不动**，下一次训练写把 `conf` 复位为 `2'b11`（原地复活，不需要重新分配）。语义边界：软失效只改"这条预测还能不能用"，不改任何被预测的内容。
  - `hard`（无条件/间接分支仍走此档；也是 `BPU_V2=0` 的历史行为）：整项写 `valid=0`（target/off 一并清零，等训练写重建）。
  - `off`：不失效（性能上界参考，长跑有幽灵项活锁风险，只用于测量）。
  - 契约：驱动方只在「该块 F1 确实命中本表（命中判定已含 tag 比较）」时才置位，故失效落到当前项上；请求在 BPU 顶层寄存 1 拍后送出（`o_f3_override` 依赖 F1 组合输出，直连会形成组合环）。本拍该 bank 同时有训练写时训练写优先（训练数据更新鲜）。
- `@spec-invariant` **不得用"硬删"处理条件分支的失效**：硬删把零气泡项整项清掉，等于"删项 → F1 miss → 等 E1 解析（约 10 拍）→ 再训练重建"，而 F3 的一次方向误判（TAGE 抖动）就足以触发；实测 CoreMark hp10 ITERS=10 上硬删比不失效多 240,239 拍（3,001,588 vs 2,761,349）。软失效把"一次误判"变成"信任度 -1"，既不丢 target/off，也让后续训练原地复活。
- `@spec-invariant` **无条件/间接分支（JAL/JALR/RET）的 uBTB 项就是控制流本身**：F1 只有这条通路会 taken，若在无 FTB 兜底时把它的预测关掉，取指会径直穿过跳转 ⇒ 实测活锁。故这三类仍走硬失效（项立刻不可用，下一次训练写重建），只有条件分支用软失效。契约：驱动方只在「该块 F1 确实命中本表（命中判定已含 tag 比较）」时才置位，故写 `valid=0` 落到当前项上；该请求在 BPU 顶层寄存 1 拍后送出（`o_f3_override` 依赖 F1 组合输出，直连会形成组合环）。本拍该 bank 同时有训练写时训练写优先（训练数据更新鲜，删除丢了下一拍会再触发）；F3 沉默（无 `override`）时不删除——方向预测错由 TAGE 负责，uBTB 只负责目标/零气泡。
- 别名：bank 内无 LRU，冲突即替换；冲突只丢「零气泡」资格，正确性由 F3 兜底（§12 T9），每位置有效容量降为 1/4（64 项）见 §13 O-6。
- `@spec-assumption` **`A-232`（写旁路输出级实现的窄语义差，2026-12-03）**：训练写与本拍 F1 读**同 (bank, 组) 且 tag 命中**时，输出级旁路无条件让该项参与，但"哪一个槽被写"由写侧 `fn_pick` 决定、读侧不知道。唯一差别出现在：**该训练写同拍覆盖掉本组「另一条 off 更大的唯一候选」**——这一拍输出仍取被覆盖的旧项（旧 off/旧 target），下一拍起与基线逐位一致（表已更新）。边界：
  - 同 off 重训（`l_same`，热循环常态）：新旧同 off ⇒ 输出等价；
  - 新项 off 更小：读侧 `off` 比较让新项胜出 ⇒ 与基线同结论；
  - 只有"新项 off 更大 且 被覆盖项是唯一候选"那一拍会多一次非零气泡预测（F3 兜底，架构结果不变）。
  - **验证**：参考 TB 19（Verilator 逐例 cycles 17/19 与 freeze 完全相同、CoreMark −0.13%）、ACT 229/17 失败集逐条同基线、`verification/tb/unit/bpu` 11/11（含 uBTB 46 检查）、`verification/tb/unit/core tb_openpif_suq`（`-DSIM`）64/64、RAS/SUQ 定向 A/B（150,070 / 309,834 拍 0 分歧）；证据 `reports/experiment/w1bpu-400ps-20261203.md`。
  - 无功能消费者：旁路只影响"这一拍预测谁"，预测错由 F3（§8）与 E1 重定向兜底。
- `@spec-assumption` **`A-233`（软状态晚一拍的读侧补偿，2026-12-04）**：`conf/dir/pend` 写口寄存一拍使"本拍更新对本拍判定不可见"，实测 asm9 **+24,142 拍**（1,366,056→1,390,198，与表写延迟无关）。读侧用 `I-5b` 的 `dec` 重建**本拍 dir 递减**的作用（见上条），只用读口已可见的 `valid/off/dir_rd` + 请求寄存器：asm9 回到 **1,367,147**（收回 23,051，余 +1,091 ≈ 0.08%）。边界：
  - `dir` 递减的**槽归属**用读侧 `off` 比较近似写侧 `fn_match`（表体/镜像同源 ⇒ 同结论；仅"另一 tag 同 off"与"同拍训练写抢占该槽"两个极窄情形可能不同）。
  - **`conf` 软失效的同拍递减不重建**（实测否决）：按写侧逐条对齐实现 `dsoft`+`conf_nz` 后 asm9 = **1,397,379**（比只做 I-5b 差 30,232、比 main 也差 7,181）⇒ 该近似在 `conf` 上不成立（`conf` 还叠加训练写优先级与 H1 滞回两套门控）。余下 +1,091 拍即由此残差与 `dir` 的极窄情形构成，**不再追**（门为 1,388,889，余量 21,742）。
  - 结论：架构结果无关（预测错由 F3 兜底），只影响 F1 零气泡命中率；验收以参考 TB 19 逐例 cycles + asm9 为准，见 `reports/experiment/bpu-dual-20261204.md`。

> **已取代（2026-12-03，`D-BPU-631a`）**：uBTB 不再有 PERF/TIMING 双档 —— 训练写保持零延迟、同拍旁路改在输出级（见上），软状态写寄存一拍。下述 `D-BPU-625a` 的 TIMING 档（训练写整体打拍 + 关闭 I-5 旁路）**已废弃**：实测它会吃掉 CoreMark 12.1%（318,912→357,449 拍），因为它取消了"本拍训练写对本拍 F1 读可见"。以下文字仅作历史记录。

> **交付口径（2026-12-04，SC-1-16）**：uBTB **只有一个结构**（上文的零延迟表写 + 输出级旁路 + 软状态写寄存一拍 + I-5b 同拍 `dir` 递减补偿），不存在 PERF/TIMING 双档 ifdef。`OPENPIF_CFG_TIMING` 宏在仓库里仍存在，但只影响前端深度等**其它模块**（`rtl/frontend/**`、`rtl/core/openpif_suq.sv`、`rtl/bpu/openpif_bpu_top_f3.svh`、`rtl/bpu/openpif_ras.sv`），与本表无关。判定必须**同一构建**满足两项：CoreMark cycles 预算（×0.4 ns = 墙面时间）与 400 ps 块级 WNS。历史上"PERF 档过 CoreMark、TIMING 档过 400 ps"的双配置口径**不作交付依据**（等于两项都红）；若做双配置 A/B，只作对照实验。
>
> ~~**TIMING 档附注（`OPENPIF_CFG_TIMING`，2.5 GHz 交付；登记 `D-BPU-625a`）**：~~
> 本节"当拍可见"的三条计时契约在时序档整体后移一拍：训练写/方向/删除输入先打 1 拍
> （≈216 FF），且**关闭 I-5 同拍写旁路**（读看到上一拍末写入的表值）；H1 滞回 `pend`
> 关闭（软失效每次都扣一档）；未 taken 条件分支的方向计数在匹配打拍后晚 1 拍推进。
> 语义边界不变：写的仍是同一整项、同 off 必落同一槽（I-8），失效仍只改"还能不能预测"
> 而不改被预测内容；代价是训练/失效**晚 1 拍**生效，预测精度略降（CoreMark TIMING
> +0.85% 拍数），架构结果不变。**PERF 档保持本节原文（零拍、含旁路）**。
> 证据：DC `532316`（0.33 / 0 违例）、VCS 参考 TB 19 TIMING 19/0/0、PERF i10 逐位 1,591,936。
- 实测现状（2026-11-24，HEAD `573566c3e`，CoreMark hp10 `2,850,211 拍 / 3.5085 / IPC 1.0498`）：
  唯一误预测 **121,581 / 659,263 分支 = 18.4%**（模型 ≈2.9%，分母按 RTL 分支密度推算，6.3x），其中条件方向错 100,067
  （82.3%）；TAGE provider 误预测率 T0 166‰ / T1 242‰ / T2 191‰ / T3 216‰ / T4 233‰ —— 长历史
  表（T1–T4）并不优于基表，与 §5.3.2「`GHR_SPEC=1` 无检查点回滚」的缺口一致；296,365 条 taken
  中 79,586（26.8%）F1 无预测；`ret_tgt`/`jal_tgt` 热实例目标 **100% 错**（14,485/14,485、6,847/6,847）。
  数据源 `reports/experiment/openpif-perf-20261124.md` §3.1（`[pmu]`/`[cat]` 原样输出）。

### 5.2 FTB/BTB（4096 = 4 bank × 512 组 × 2 路，每块 2 槽）

- bank = `pc[5:4]`，组索引 `pc[14:6]`，标签 `pc[38:15]`，每组 1 位伪 LRU（优先换未命中路）；每项描述所属 16 B 块内至多 2 条 taken 分支，`slot0.off < slot1.off`，槽含 `cond`、`target[38:1]`、`btype`。
- F3 按 `off` 升序扫描该块槽位，第一条 taken 槽决定该块改道点；块内掩码 `(1<<off)-1`（3 位）；两个 32 B 半区各形成 `br_mask[15:0]`（`pc[5]=0` 为半区 0），半区内前块有 taken 时后块的取指与预测被作废，半区 0 有 taken 时半区 1 整段作废（§8）。
- 写入由 SUQ 完成：同块就地改槽、新 `off` 按序插入、第 3 条 taken 丢弃；无项则分配 LRU 路；槽 `target` 携带目标块 I-cache `way_pred`（手册 §7.2.5「维护指令高速缓存路预测信息」），命中时回写。

### 5.3 TAGE（`T0` 基表 + 4 张 tagged 表）

- 判定：标签匹配表中取历史最长者 `provider`，`ctr ≥ 4`（3 位 0..7）判 taken；`provider` 缺失用 `alt`（次长匹配表，否则 `T0`）；四块各自独立判定（每块 4 个 tagged bank）。**无统计校正器、无 loop predictor**——模型实测两者对本负载中性或更差，方向判定只由 TAGE 自身完成，`o_conf` 仅作调试观测，不再参与翻转或锁定。
- 更新（E1+1 拍，按解析序最多 2 项）：`provider.ctr` ±1 饱和；`provider` 错而 `alt` 对则 `provider.u += 1`；`provider` 错且 `u == 0` 时在更长表中选 `u == 0` 项分配（无则随机），新项 `ctr ∈ {3,4}`、`u = 0`；预测错时 `provider.u = 0`；同址读写由写旁路覆盖。
- 历史：4 张表只用 `H_i = {8,16,32,64}`，全部落在 `GHR[63:0]` 内，故**取消长历史清零**——`GHR[255:64]` 不参与任何索引/标签，错误路径污染不影响预测，恢复后只需 1 拍重算 4 组折叠寄存器（`S_HIST`）。

### 5.4 ITTAGE（4 bank × 4 表 × 16 = 256 项）

- 覆盖不进 RAS 的 `JALR/C.JR/C.JALR` 目标；4 张表历史长 `{4,10,24,56}`，表内索引 4 位、标签 8 位、表项含 `target[38:1]` + 2 位计数器；bank = `pc[5:4]`，四块并行读；预测优先级：最长匹配表 → FTB 槽记录的上次目标 → 顺序地址（必错，E1 校正）。
- 投机历史 `ih`（56 位）由解析的间接分支 `hash(target[38:1])` 移位更新，随 `br_id` 快照/恢复，实现手册 §7.2.6「用分支历史离散同一间接分支的多个目标」；命中且目标不同即改写 `target` 并清 `ctr`，未命中在「命中表号 + 1」分配。

### 5.5 RAS（32 层，每拍 4 动作）

- 32×38 位栈 + 5 位指针；`push` 写 `stack[ptr]`、`ptr+1`，`pop` 读 `stack[ptr-1]`、`ptr-1`；同拍四块都命中 call/ret 时按 A→B→C→D 顺序处理（`o_top[i]` 为前 i 块动作后的栈顶），每拍最多 4 次写。
- 分类按 `interface.md` 的 `is_call/is_ret`，与手册表 7.1（`rd/rs1` 链接寄存器规则）一致（§7）；溢出时 `ptr == 32` 的 push 不写、`ovf` 2 位饱和加一，pop 时 `ovf != 0` 只减 `ovf`——嵌套 > 32 返回目标会错（与手册 §7.2.7 一致）但栈不塌陷，返回后自动回正；回滚：4 个检查点各存 `ptr/ovf` 快照，push 覆盖前把 `{br_id,idx,old_addr}` 写 8 项日志，重定向时先恢复快照再逆序回放被撤销项；日志溢出置 `ras_unreliable`，下次重定向清栈从 0 重建（首个 `ret` 必错）。`mhcr.RS=0` 时停 push/pop，`ret` 回落 ITTAGE。

## 6 历史、检查点、SUQ 与 FSM

| 寄存器 | 宽度 | 更新时机 | 恢复源 |
|---|---|---|---|
| `GHR` | 256 | 每条 E1 解析的 cond 分支左移并写入 taken（每拍最多 2 位，A 先 B 后） | 检查点 |
| `ih` | 56 | 每条解析的间接分支左移 `hash(target)[5:0]` | 检查点 |
| TAGE 折叠索引/标签 | 4×(10+10) | 与 GHR 同拍增量异或更新（四块共用同一条 GHR） | 恢复后 GHR 重算（1 拍） |
| 检查点（GHR/ih/ptr/ovf） | 4 组 | `br_id` 在 D2 分配时快照，每拍最多 2 组 | — |

`br_id` 2 位轮转，与 `RAT_CHECKPOINTS=4` 一一对应，W1 退休释放，复用前须旧分支已退休（由 `rename` 的空闲 checkpoint 门控）；`br_id` 分配与 E1 解析均 ≤2 条/拍，故 4 个检查点覆盖约 2 拍的分支窗。

**SUQ（16 项，2 写 2 读）**：E1 解析按解析序入队并记 `seq`（4 位回卷），每拍按 `seq` 最小者出队最多 2 项；乱序解析下年轻分支可能先入队，故 `seq` 才是程序序。重定向（`br_id=B`、`seq=S`）时 `seq > S` 项作废不训练，已训练的目标类写入由 AL 反做，方向计数器不回滚（自愈），`GHR/ih/RAS` 按检查点精确恢复。

> **TIMING 档附注（`D-BPU-625a`）**：SUQ 的三处只是**等价实现**，语义不变——
> ① 空队判据用已寄存的 `live_fast5`（SIM 断言 A7 逐拍证明 `live_fast5 == live_prefix`）；
> ② `head+1/+2` 预计算 + `trained` 选择 mux；③ 呈现载荷预读 `head..head+3`（与
> `ent_q[head+trained]` 逐位等价，SIM 断言 A9 锁住呈现数据）。PERF 档走原式。

**AL（16 项）**：每次向 uBTB/FTB/ITTAGE 分配新项记 `{seq,tbl,bank,set,way}`；重定向时凡 `seq > S` 的项把对应表项 `valid` 清 0，错误路径不留持久目标项；表项在分支退休时移出 AL，AL 满则最老项转为不可撤销。

| FSM 状态 | 条件 | 动作 |
|---|---|---|
| `S_IDLE` | `suq_vld` | 锁存最小 `seq` 的 1~2 项 → `S_TRAIN` |
| `S_TRAIN` | 1 拍 | 并行写四块（A..D 各一 bank）：TAGE（provider/alt/分配）、FTB 槽、uBTB、ITTAGE；AL 追加 → `S_IDLE` |
| `S_REPAIR` | `i_restore_valid` 且 SUQ 非空 | 作废 `seq > S`；按 AL 清目标项 → `S_IDLE` |
| `S_HIST` | 恢复后一拍 | 重算折叠寄存器（`GHR[255:64]` 不参与折叠，无需清零） → `S_IDLE` |
| `S_INVAL` | `i_mcor_*_inv` | 每拍清每 bank 1 组（`BTB_INV` 需 512 拍，四 bank 并行） |

## 7 分支类型覆盖与 RAS 动作

| 指令 | 方向 | 目标 | RAS 动作（手册表 7.1） |
|---|---|---|---|
| `BEQ/BNE/BLT(U)/BGE(U)`、`C.BEQZ/C.BNEZ` | TAGE（4 表）；F1 用 uBTB 快计数器 | FTB 槽 / uBTB | none |
| `JAL`、`C.J` | 恒 taken | FTB/uBTB（未命中由 D1 立即数算出、F2 改道） | `rd ∈ {x1}` → push |
| `JALR`（`rs1 ∉ {x1,x5}`） | 恒 taken | ITTAGE → FTB 历史目标 → 顺序 | none |
| `JALR`（`rs1 ∈ {x1,x5}`） | 恒 taken | RAS 弹出 | pop；`rd ∈ {x1}` 时 push+pop |
| `C.JR`（`rs1 ∈ {x1,x5}`） | 恒 taken | RAS 弹出 | pop |
| `C.JR`（其他 `rs1`） | 恒 taken | ITTAGE | none |
| `C.JALR`（`rs1 == x5`） | 恒 taken | RAS 弹出 | push+pop |
| `C.JALR`（其他 `rs1`） | 恒 taken | ITTAGE | push |

`is_call = (JAL|JALR|C.JALR) && rd == x1`；`is_ret = (JALR|C.JR|C.JALR) && rs1 ∈ {x1,x5}`；两者同真时先 push 后 pop（`jalr x1,0(x1)` trampoline）；RVC 用半字地址，块内槽号 `off = pc[3:1]`，故 C 分支与 32 位分支共用槽位编码。

## 8 组内四块预测的仲裁与边界情形

1. 64 B 组 = 块 A/B/C/D（`pc[5:4]` = 0/1/2/3），共 32 个半字；块内槽号 `pc[3:1]`，组内位置 `pc[5:1]`。
2. BPU 每拍输出四块预测（`o_f1_*[3:0]`、`o_f3_*[3:0]`），**最多 4 条 taken 预测/拍**；组级重定向取最早块：A 有 taken → 用 A 的 target，否则依次看 B、C、D。
3. 前序块有 taken 时其后半字全部作废（该 32 B 半区的 `br_mask` 高位清 0），其预测仅用于训练与统计，不参与重定向；每拍最多 1 个组级重定向 PC。
4. 单块内 2 槽（`BTB_2SLOT=1`）：`slot0` 的 cond 分支运行时 not-taken 才轮到 `slot1`；同块第 3 条 taken 不预测，由 E1 校正（可观测的覆盖缺口）。
   F3 每块只有**一个**方向（TAGE 按 F1 的块内槽号索引），因此方向、`br_mask` 落点、
   `target` 必须取自**同一个槽**：按 `off` 升序取第一条"可采信 taken"的槽——cond 槽
   仅在 `off == f1_off`（TAGE 索引的那条分支）时采信 `tage_dir`，否则视为方向未知、
   不参与截断；无条件槽恒 taken。两条 cond 都判 not-taken、或本块无 FTB 项时 F3
   **不表态**（`o_f3_dir=0`、无掩码）：旧实现在这里回退到 F2 拍的 btype/off（比 F3
   组晚一组的下一组数据）与 F1 的 uBTB 目标，三者不同源，双槽下会产生"目标=0 /
   落点不是分支"的改道，错误路径指令无法被任何已交付分支校验（i1 实测：0x80000000..0xc0
   的非法指令触发 mcause=2，mtvec=0 死循环）。
   **单槽（`BTB_2SLOT=0`）完全沿用旧口径**（只有 `slot0` 时 COND 直接用 `tage_dir`；
   无槽时保留 F2 拍 btype/off + F1 uBTB 目标的回退）：该路径没有"双 cond 槽"，
   实测 i1/hp10 与已交付版本逐位一致（342,195 / 2,982,021）。
   训练写保留"另一槽"前必须校验快照归属（快照的 64 B 组基址 == 分支 pc 的组基址）：
   FTQ 的 meta 通道按 3 位 `ftq_id` 回读，`ftq_id` 复用或该组未回填快照时会读到别的组
   的槽；不校验就会把别的行的分支搬进本项，F3 在非分支地址上截断并改道（i1 实测：
   0x80002c3a 被静默跳过、CRC 行丢失）。
5. uBTB 命中时 F1 即刻给出该块改道（四块可同拍各命中一次），F3 只在其与 F1 不一致时产生 `override`。
6. 边界：`target` 未对齐到半字（非法指令）仍照常预测，异常在 W1 精确提交；`br_id` 恢复不依赖目标合法性。

## 9 E1 解析、重定向与恢复

- 解析点固定 E1（`ex_branch`，4 个 ALU 类端口（`P0`–`P3`）中最多 2 条分支/拍），信息单拍经 `i_e1_*` 入 BPU；恢复顺序遵循 `interface.md` §5：`pcgen` 同拍收重定向并无效化 F1 → `rat` 按 `br_id` 恢复 → `rob` 截断 → BPU 在 E1+1 训练（不争用写口）。
- 三类重定向语义不同：E1 mispredict（penalty 10）、W1 trap/中断（penalty 由 `system.md` 计）、W1 `fence.i`/`satp` 写（前端整体 flush，BPU 只做 §10 定向动作）；方向错与目标错走同一恢复路径，仅 PMU 事件号不同（§11），同拍两条分支都错时按 `seq` 较老者为准；`br_id` 恢复本拍组合完成，而 `GHR/ih/RAS` 恢复在 E1+1 的 `S_HIST` 完成——新路径第一组索引在 F1 用的是 E1 末寄存的**恢复后** `GHR`，二者等价，不引入额外气泡；恢复期间允许 F1 继续预测但冻结 AL/SUQ 新分配。

## 10 使能与无效化

| 位（`mhcr`） | 位号 | 语义 |
|---|---|---|
| `RS` / `BPE` | 4 / 5 | RAS 使能（0 = 不 push/pop，`ret` 走 ITTAGE）/ 方向预测使能（0 = 一律 not-taken） |
| `BTB` / `IBPE` | 6 / 7 | FTB/BTB 目标预测使能（0 = 不做目标预测）/ 间接预测使能（0 = `JALR` 目标退回 FTB 历史值） |
| `L0BTB` | 9 | uBTB 使能；0 = 关 F1 快预测（全部走 F3，平均 +2 拍） |

位号按手册 §19.4.1.2 字段顺序（IE/DE/WA/WB/RS/BPE/BTB/IBPE/WBR/L0BTB/SCK）推断，原图为位图（OCR 缺失），与性能示例 `mhcr = 0x11FF`（低 9 位全 1）一致，见 §13 O-1。

| 事件 | BPU 动作 |
|---|---|
| `mcor.BHT_INV`（p397） | 清 `T0` + `T1..T4` 计数器与 `u` 位（共 122,880 b），1 拍并行 |
| `mcor.BTB_INV` | 清 FTB 全部 `valid`（四 bank 并行，512 拍）+ LRU 复位；uBTB 不清 |
| `mcor.IBP_INV` / `mcor.L0BTB_INV` / `mcor.RAS_INV` | 分别清 ITTAGE 256 项 / uBTB 256 项 / `ptr=0, ovf=0, ras_unreliable=0` |
| `fence.i` | **不要求**清预测器（目标项只是地址，正确性由 E1 校验）；仅 flush 前端并清该组四块的 uBTB 项 |
| `satp` 写 / `sfence.vma`（`rs1=x0`） | 清 uBTB + ITTAGE + RAS + `GHR[255:0]`；FTB/TAGE 计数器保留（仅精度损失） |
| 复位 | 全部 `valid=0`，`T0` 计数器取 2（2 位，弱 taken）、tagged 表计数器取 3（3 位，弱 not-taken，阈值 `ctr ≥ 4`），`ptr=0`，`GHR/ih=0` |

无效化期间 `o_busy=1`：`pcgen` 不采新预测（顺序取指，封锁 `o_f3_override`），`BTB_INV` 最长阻塞 512 拍。

## 11 PMU 抽头

事件号按手册表 15.9（p167–168），接 `i_evt_pulse[63:0]`（`spec/ip/pmu.md` §4.2）：

| 事件 | 名称 | 产生条件 |
|---|---|---|
| `0x06` / `0x07` | 条件分支预测错 / 条件分支 | `i_e1_br_valid[i] && btype==cond`（前者另加方向或目标不符） |
| `0x08` / `0x09` | 间接预测错 / 间接分支 | `i_e1_br_valid[i] && (jalr|ret)`（前者另加目标不符） |
| `0x1B` | IFU 分支目标预测错 | 任一 taken 分支目标与预测不符（含 `jal`/`ret`） |
| `0x1C` | IFU 分支目标指令数 | 被预测为 taken 的分支数（每块 `o_f3_br_slots` 累加） |
| `0x26` | 长跳转 | `abs(target−pc) ≥ 2^20` 且 taken（工程定义，§13 O-2） |

四块同拍命中同一事件时按块序 A→D 各发一个脉冲（后续拍重放，避免丢计）。命中率口径（4 个 32 位饱和计数器经 `o_dbg_*` 输出，
§13）：`uBTB = ubtb_hit/fetch_block`、`FTB = ftb_slot_hit/taken_branch`、`TAGE = (cond - cond_mispred)/cond`、`ITTAGE = (ind -
ind_mispred)/ind`；分子分母均按 E1 解析事件计数（非投机取指），与 `0x06..0x09` 同源，可交叉校验。

## 12 验证钩子

单元 TB `verification/tb/unit/bpu/tb_openpif_bpu.sv`，配 `verification/tb/unit/bpu/bpu_ref_model.py` 逐拍对拍 `o_f1_*`/`o_f3_*`。

| # | 场景 | 输入序列 | 期望结果 |
|---|---|---|---|
| T1 | 定长循环 | `BEQ` 回跳 trip=12，跑 5 次迭代 | 首迭代末 mispredict 1 次；此后 TAGE 长表锁定，`0x06` = 1/迭代，`0x1B` = 0 |
| T2 | 交替模式 `T,N,T,N` | 8 条不同 `BEQ` 依序触发 | 2 轮训练后全对（GHR 低位参与索引），`0x06` 第 2 轮后为 0 |
| T3 | 多目标间接分支 | 同一 `JALR` 在 4 条调用路径下目标 A/B/C/D | `ih` 区分 4 路径，ITTAGE 4 表各锁一目标；`0x08` 前 4 次各 1，之后 0 |
| T4 | RAS 4 层嵌套 | `call×4 → ret×4` | 4 次 `ret` 全命中，`0x1B` = 0，`ptr` 回 0 |
| T5 | RAS 溢出 | 40 层嵌套后逐层返回 | 第 33..40 次 push 只增 `ovf`（`ptr=32`）；前 8 次 `ret` 目标错，此后 32 次全对，末态 `ptr=0` |
| T6 | 块内双 taken | 块 A 含 `C.J@off1`、`BEQ@off3`、`C.J@off5` | 2 槽命中 `off1/off5`；块内掩码 `0x02`/`0x20`；`BEQ@off3` 不预测，E1 校正 1 次 |
| T7 | 组内四块同拍 taken | 块 A `C.J@off2`、块 D `C.J@off6` 同组（B/C 无分支） | 两块各出 1 条预测（四块能力共 4 条/拍）；A 胜出作组重定向；`br_mask[15:0]=0x0004`，B/C/D 作废；`0x1B = 0` |
| T8 | mispredict 恢复 | 强制 E1 方向错，`br_id=2` | 重定向于 `n+10` 末生效、`n+11` 重进 F1；`seq>S` 的 SUQ 项作废、AL 对应目标项 `valid=0`；GHR 回检查点；`0x06 += 1` |
| T9 | 别名压力 | 64 条 `BEQ` 同落 `pc[11:6]` 一 bank 一键 | uBTB 反复替换（命中率 < 20%）但 FTB/TAGE 命中、`0x1B = 0`；平均 penalty ≤ 1 拍/分支 |
| T10 | 无效化 | 依次触发 5 个 `mcor.*_inv` | 对应表 `valid` 全 0；`BTB_INV` 期间 `o_busy` 512 拍；之后首条分支 mispredict 1 次 |

断言（SVA，随 RTL 编译）：① `o_f3_override[i] |-> i_f2_valid`；② 同拍 `o_f3_dir` 四位只允许按 A→D 序
驱动组重定向（A 优先，后者作废）；③ `i_restore_valid |-> ##[1:2] $stable(o_f3_target)`；④ `suq_occ ≤ 16 && al_occ ≤ 16 && ras_ptr ≤ 32`；
⑤ `!i_mhcr_bpe |-> !o_f3_dir`；⑥ 每个 `i_e1_br_valid[i]` 必在 3 拍内产生且仅产生一次训练。覆盖率目标：4 张
tagged 表 provider 全覆盖（另加 `T0` 基表命中路径）、四 bank 同时命中/同时缺失、SUQ/AL 满空与回卷、RAS `ptr` 0/31/32、`br_id` 4 值轮转、`way_pred` 0/7。

## 13 开放问题

| ID | 问题 | 处置 |
|---|---|---|
| O-1 | `mhcr` 位号为位图推断（§10） | M1 用手册 `mhcr=0x11FF` 行为对拍；`csr` owner 为唯一定义方 |
| O-2 | PMU `0x26` LongJump 语义手册未定义 | 暂按 `abs(target−pc) ≥ 1 MB`；对拍后可能改 |
| O-3 | uBTB 直接映射在大代码（>1 KB 热区）下命中率未实测 | M0 用 CoreMark/Dhrystone 实测；若 < 60% 改 bank 内 2 路 32 组（项数仍 256，仅加 LRU/valid 位） |
| O-4 | 最长历史 64 位（`T4`）对服务端负载是否够 | M3 用 SPECint 子集回归；不足则在 `T4` 之上加第 5 张表（历史 128、2048 项 ×14 b，+28,672 b），`GHR` 256 位已留头寸 |
| O-5 | `S_INVAL` 期间 512 拍取指损失 | 观测 `0x27`；若系统软件频繁 `BTB_INV` 再改分 bank 并行清 |
| O-6 | 按 fetch 位置分 4 bank 使每位置有效容量降为 1/4（TAGE 2048→512、FTB 512 组/位置、uBTB 64 项） | 若 CoreMark 实测 TAGE 命中率 < 90%，改真四端口（+3×114,688 b）或每表每拍 4 读的分时方案 |

## 接口变更请求

1. **已关闭（2026-11-18，决策 8 落地）**：取指宽度升级为 **64 B/cycle、4×16 B bank**（`FETCH_W=64`），
   每拍入 buffer **12 条**（`FETCH_INST=12`）；`architecture.md` §3/§4 与 `interface.md` §2 已同步。
   本文件按 64 B/拍 = 4 块预测编写，原「2 bank、2 块、8 条入 buffer」结论作废。
2. `interface.md` §2：新增 `BPU_FETCH_BLOCKS`、`BPU_CHKPT`、`BPU_GHR_BITS` 等 `localparam`（§2.1），不改变既有参数名/位宽。
3. `interface.md` §3：`openpif_bpu` 端口需细化为 §3.1 的四块接口（`o_f1_*[3:0]`、`o_f3_*[3:0]`、`i_restore_*`、`i_mhcr_*`、`i_mcor_*_inv`）；请确认并入 §3 还是以本文件为细化契约。
4. `uop_t.br_id` 的分配点（本文件定在 D2，每拍最多 2 条）：若 `rename_dispatch.md` 定在 R1，则 §6 的检查点快照点后移一级、FTB 槽关联同步改为 R1，二者不可混用。
5. `spec/ip/pmu.md`：uBTB/FTB/TAGE/ITTAGE 命中率需 4 个 32 位饱和计数器，建议经 BPU 调试 CSR（`mcor` 保留区）以 `o_dbg_*` 暴露，不占用 `mhpmevent` 事件号。

### 5.3.3 回滚版检查点实测矩阵（2026-11-25，I-70 终局：not-achieved）

机制已接通（rename `ck_alloc_en/id` → `bpu_top.i_chk_valid`；`i_restore_seq` 改由 exec 重定向 seq 同源；
`hist`/`ras` 的 `CHK_EN` + 三条时钟沿断言 + 定向 H11 变异守卫），但**任何启用组合都慢于基线**：

| 配置 | HIST_CHK | GHR_REN | RAS_CHK | E1_RET | i10 | Δ vs 基线 | `cond_dir` | `ret_tgt` |
|---|---|---|---|---|---|---|---|---|
| 基线 | – | – | – | – | **1,836,547** | — | **74,059** | **13,701** |
| 全关（交付等价） | 0 | 0 | 0 | 0 | 1,846,559 | +0.55% | 76,227 | 14,285 |
| RAS 单独 | 0 | 0 | 1 | 0 | 1,846,559 | +0.55%（逐计数器与全关相同 ⇒ CoreMark 空操作） | 76,227 | 14,285 |
| GHR 单独 | 1 | 0 | 0 | 0 | 1,898,713 | +3.38% | **86,009** | 14,763 |
| RET 分类 | 0 | 0 | 0 | 1 | 1,858,409 | +1.19% | 75,235 | **19,408** |
| RET + GHR@rename | 0 | 1 | 0 | 1 | 1,900,041 | +3.46% | 80,850 | 19,449 |
| 全开 | 1 | 1 | 1 | 1 | 1,897,759 | +3.33% | 80,101 | 19,883 |

- **根因**：快照在 rename 拍捕获、历史却在 E1 拍前进 ⇒ 回滚会抹掉两者之间已解析的分支位；
  把推进点搬到 rename 反而再差 2.3% ⇒ **TAGE 的读/写共享同一份“滞后历史”，滞后本身就是它学到的上下文**。
- RTL 不入主树（默认关的死逻辑 + 未做 block 综合）；patch 归档 `temp/deleted/patches/ghr-rollback-20261125.patch`。
- **后继假设（`I-193`）**：`ret` 13,701/13,701 全错且属 `target_only`，指向**取指侧**——F3 覆盖不回写 uop 的
  `pred_taken/pred_target`；真修法需按 `ftq_id` 在取指侧存 GHR/RAS 检查点（`rtl/frontend` 域）。

**结论修订（同日补入误预测列）**：**所有启用组合的 `cond_dir` 都变差**（74,059 → 76,227/80,101/86,009），
`ret_tgt` 也变差（13,701 → 14,285/19,408/19,883）⇒ **回滚没有降低误预测率，反而升高**；
因此 `I-193`（取指侧检查点）的期望值 ≈ 0（若要它成立，须同时证明取指侧检查点能把 `cond_dir` 真正压下去，
而现有证据只显示"恢复代价 > 精度收益"）。**`I-193` 归档为 not-planned（预期为负）**，不再作为性能选项。
