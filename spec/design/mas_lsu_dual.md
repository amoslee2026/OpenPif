---
title: OpenPif（原 OPENPIF）LSU 双 lane 微架构（G2：两笔在飞）
type: composite
purpose: mas
status: pending
version: 0.2.0
created: 2026-11-14
audience: both
direction: output
tags: [design, mas, lsu, gc28, dual-issue, cam, l1d]
related_docs:
  - gc28_refs/lsu_dual_issue.md
  - mas_memory.md
  - mas_backend.md
  - mas_cluster.md
  - ../plan/gc28_perf_plan.md
  - ../plan/gc28_port_order.md
section_meta: []
---

# OpenPif（原 OPENPIF）LSU 双 lane 微架构（G2：两笔在飞）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

| 想查什么 | 直接跳 |
|---|---|
| 为什么这么做、要做到什么程度 | §1 目标与非目标 |
| 什么模块、几个 lane、谁先谁后 | §2 结构 |
| 端口怎么冻结（改哪个文件） | §3 接口冻结 |
| 每 lane 有哪些新字段 | §4 状态与字段 |
| 两笔什么时候能并发、什么时候必须挡 | §5 冲突判决 |
| 三条不能破的规矩 | §6 不变量（硬约束） |
| `l1d_req_id` 为什么必须接 | §7 L1D/MMU 接线 |
| VU 访存怎么和 2 lane 共存 | §7.4 |
| 怎么关掉回退 | §8 参数与回退 |
| 怎么验、怎么证明用例有判别力 | §10 验证计划 |
| 已知风险 | §11 风险与不做的事 |

GC-28 子项 **G2「LSU 双发射 / 两笔访存在飞」** 的实现规格。基线 = main `openpif_lsu_m3.sv`（755 行，单 FSM 单笔在飞）。
本文件只展开 LSU 内部结构与 MEM 级第二笔发射条件，**不改** L1D 端口宽度、不改三条已验不变量（§6）。

## 0 取证与约定

- 结构结论见 `gc28_refs/lsu_dual_issue.md`（按结构条目组织），本文件只引用**条目名**（`§结构-…`），不复制内容。
- 术语：lane（一条独立访存流水实例）、CAM（冲突检测表）、clean 影子（clean 行级串行化影子项）、`written`（store 写已落 L1D 阵列）。
- 本文件所有「现有/`as-built`」都指 main 的 `rtl/core/openpif_lsu_m3.sv`；行号随 main 推进可能漂移，改代码前以信号名为准。
- 工程取舍写 `MAS-A-LSU-nn`（§12），需登记进 `spec/design/assumptions.md`（本文件不直接改那个文件）。
- **本波不改 `rtl/cache/openpif_l1d.sv`**（依据 `lsu_dual_issue.md §结构-G2-L1D不动`）：L1D 的 `pd_id[5:0]` / `resp_id` 已能区分多笔在飞，LSU 只需把 `req_id` 接上（§7.1）。L1D 增加 `p1` 受理槽属 G4。

## 1 目标与非目标

### 1.1 目标（可验判据）

| # | 判据 | 怎么验 |
|---|---|---|
| 1 | `LSU_LANES=2` 时 **两笔独立访存同时在飞**（`mem_inflight==2` 有真实拍数，不是瞬时） | 结构探针：`mem_inflight[1:0]` 计数 ≥2 的累计拍数 > 阈值（用例 `m2_lsu_2inflight`） |
| 2 | 两笔完成顺序**不要求**与发射顺序一致，但**退休必须按序** | `o_done` 两路合并后按 `seq` 发；scoreboard 比对签名 |
| 3 | 三条不变量（§6）逐条保持，**改回旧判据必红** | 判别力自检：临时把 `clean_pend` 行级串行化关掉，`m4_amo_coh`/`m5_cmo_mp` 必须出现两次 `o_ciu_st_vld` |
| 4 | `LSU_LANES=1` 时**逐拍等价** as-built | 回归周期数逐例不变（`m1_store_mix` 94449 等） |

### 1.2 非目标

- 不引入 SQ/WMB/LFB 三层结构（`lsu_dual_issue.md §结构-刻意差异`）：store 仍自己写 L1D，靠 `written` 位做顺序串行。
- 不做 store→load 字节前递（顺序核下等 `written` 即可，代价约 +3~5 拍）；后续若做 `stbuf` 再升级。
- 不做 discard/重放：本核 MEM 级无重放路径，改为**受理前挡**（§5.3）。
- 不改 L1D 的 cacheop 全局阻塞（`openpif_l1d.sv:1124` 的 `pipe_block`）：G2 接受「clean 是串行尾巴」。

## 2 结构

```mermaid
graph TD
  CORE[openpif_core MEM 级<br/>slot0/slot1] --> ARB[openpif_lsu_arb<br/>受理 + seq 分配 + o_done 归并]
  ARB --> L0[openpif_lsu_lane #0<br/>LS_* FSM]
  ARB --> L1[openpif_lsu_lane #1<br/>LS_* FSM]
  L0 --> CAM[openpif_lsu_cam<br/>2 lane + 1 clean + 1 rsv 影子]
  L1 --> CAM
  CAM -.冲突判决.-> ARB
  CAM -.冲突判决.-> L0
  CAM -.冲突判决.-> L1
  L0 --> RB[openpif_lsu_rspbuf<br/>同拍双响 skid]
  L1 --> RB
  L0 --> L1D[openpif_l1d<br/>p0 受理 · resp_id 回]
  L1 --> L1D
  L0 --> DTLB[dtlb lane0]
  L1 --> DTLB
```

- **lane0 恒为更老的笔**（`seq=0`），lane1 `seq=1`；`seq` 只在两笔都在飞时有效，且**决定退休顺序**。
- `arb` 是**唯一受理口**：core 的 `i_req` 进 `arb`，`lane_free` 且 CAM 放行才受理。
- 两 lane **共用一个 DTLB 请求口**（现有 `dtlb_req_vld` 单口）：lane1 的翻译请求必须排到 lane0 之后，**同拍只发一路**（`arb` 保证）。
- `rspbuf` 只在**两 lane 同拍都有 L1D 响应**时才需要（每 lane 1 组 `{vld,rdata,err,id}`），否则组合直通，不增加延迟。

### 2.1 规模

| 模块 | 行数估计 | 说明 |
|---|---|---|
| `openpif_lsu_lane.sv` | ~600 | 由现有 `openpif_lsu_m3.sv` **原样参数化搬入**（`st_q` + `spl_st` + AMO 相位 + clean 尾巴），语义零改动 |
| `openpif_lsu_arb.sv` | ~180 | 受理、`seq` 分配、`mem_inflight`、`o_done/o_exc/o_rdata` 归并、L1D/DTLB 发请求顺序化 |
| `openpif_lsu_cam.sv` | ~220 | 4 项影子（2 lane + clean + rsv），字节/行双粒度判决 |
| `openpif_lsu_rspbuf.sv` | ~70 | 可选（先做，因为两 lane 同拍完成的概率不低） |
| `openpif_lsu_m3.sv` | 变薄 | 保留为 top 壳（端口不变，内部例化 arb + 2 lane） |

**顶层端口除新增 `l1d_resp_id[5:0]` 外一个不动**：`openpif_core.sv:4892` 的例化连线只改两处——把 `:4220` 的 `lsu_l1d_req_id` 从恒 `6'd0` 改成 `{5'b0, lane_id}`，把 `:4226` 悬空的 `lsu_l1d_resp_id` 接进 LSU（§7.1）。

## 3 接口冻结

### 3.1 `openpif_lsu_lane`

| 方向 | 信号 | 宽度 | 说明 |
|---|---|---|---|
| i | `clk` / `rst_n` | 1 | — |
| i | `lane_id` | 1 | 固定常量 |
| i | `start_vld` / `start_rdy` | 1 | 来自 `arb`；受理即为一笔新事务 |
| i | `start_we` / `start_size` / `start_va` / `start_wdata` / `start_amo_op` / `start_split` / `start_rsv_clr` | — | 沿用现有 `i_*` 语义 |
| i | `start_seq` | 1 | 0 = 更老 |
| o | `busy` | 1 | 本 lane 非 IDLE（`arb` 用它算 `mem_inflight` 与 `lane_free`） |
| o | `dtlb_req_vld` / `dtlb_req_va` / `dtlb_req_acc` | 同现 | 单口共享，`arb` 侧选通 |
| i | `dtlb_resp_*` | 同现 | — |
| o | `l1d_req_*` | 同现 + `l1d_req_id[5:0]` | `id = {5'b0, lane_id}`（§7.1；宽度以 `openpif_l1d.sv:110` 的 6 bit 为准） |
| i | `l1d_resp_*` / `l1d_resp_id` | 同现 + 6 | lane 只接受 `resp_id == 自己` 的响应 |
| o | `cacheop_*` | 同现 | clean 尾巴，单口共享 |
| o | `done` / `rdata` / `exc` / `exc_cause` / `misaligned` | 同现 | 单 lane 的原始结果（未经 `seq` 归并） |
| o | `spl_st_*` 观测 | — | 保留现有 `o_idle` |

### 3.2 `openpif_lsu_arb`

| 方向 | 信号 | 宽度 | 说明 |
|---|---|---|---|
| i | `i_req` / `i_we` / `i_size` / `i_va` / `i_wdata` / `i_amo_op` / `i_split` / `i_rsv_clr` | — | 与现有顶层端口同名同义 |
| i | `i_rsv_clr_ext` / `i_amo_seq_en` / `i_amo_gnt` | 1 | 同上 |
| o | `o_amo_req_vld` / `o_amo_req_pa` / `o_amo_req_cach` / `o_amo_abort` | — | AMO 令牌由 `arb` 统一提出（**AMO 期间强制 `mem_inflight<=1`**） |
| o | `o_rsv_set_vld` / `o_rsv_pa` / `o_rsv_size` | — | 透传 lane 的 LR 建保留 |
| o | `o_done` / `o_rdata` / `o_exc` / `o_exc_cause` / `o_misaligned` | 同现 | **按 `seq` 归并**：`seq=0` 的 lane 未 `done` 前，`seq=1` 的结果压住 |
| o | `o_idle` | 1 | `!lane0.busy && !lane1.busy`（纯观测） |
| o | `mem_inflight[1:0]` | 2 | 结构探针（纯观测，可综合 `/* verilator public_flat_rd */` 或用 `$display` 断言） |

### 3.3 顶层 `openpif_lsu_m3`

端口表**与 main 完全一致**，唯一新增：`input logic [5:0] l1d_resp_id`（L1D 侧已有 `lsu_l1d_resp_id[5:0]`，见 §7.1）。

## 4 每 lane 状态与字段

### 4.1 FSM

沿用现有 `lsu_state_e`（`openpif_lsu_m3.sv:229-240`）：`LS_IDLE / LS_TLB / LS_L1D / LS_RESP / LS_ERR / LS_CLEAN / LS_SCFAIL / LS_AMO_ACQ`，
`lsu_spl_state_e`（`:241-250`）：`SPL_IDLE / SPL_TLB / SPL_L1D / SPL_RESP / SPL_ERR / SPL_DONE`。**不改状态机**，只是每 lane 一份。

新增的两个停顿条件（不引入新状态，靠现有状态内的 `blocked` 门控）：

```systemverilog
lane_can_issue = (st_q inside {LS_TLB, LS_L1D, LS_CLEAN}) ? !cam_block_me : 1'b1;
```

`CAM` 在**发 dtlb / 发 l1d / 发 cacheop 前三处**都要被查询，因为老项可能在任一时刻落盘满足条件。

### 4.2 每 lane 新增寄存器

| 字段 | 宽度 | 来源 | 用途 |
|---|---|---|---|
| `seq_q` | 1 | `arb` | 退休序 |
| `wstrb_q` | 8 | 新增 | 现有 `l1d_req_wstrb` 是 **32 bit 宽度掩码**（16 B 口径），CAM 与 clean 需要 **8 B 字节掩码** |
| `nc_q` / `so_q` | 1 / 1 | PMA 锁存 | 现有 `pma_nc_main` 是组合量，必须锁存（它是保守的，但组合态会在 TLB 响应后变化） |
| `st_data_q` | 64 | 新增 | store 数据锁存（同址回读判定与后笔 load 的等待依据） |
| `written_q` | 1 | 新增 | 本笔写已落阵列；**顺序核的跨 lane 串行化就靠它** |
| `clean_line_q` | `PA_W-6` | 新增 | 待 clean 行基址，`LS_CLEAN` 期间有效 |
| `clean_done_q` | 1 | 扩 `clean_sent_q` | clean 已收 `l1d_cacheop_done` |
| `done_hold_q` | 1 | 新增 | 结果已算出但更老 lane 未 `o_done` |
| `blocked_by_q` | 3 | 新增 | bit0 更老 lane / bit1 同行 `clean_pend` / bit2 AMO 独占（调试用，可直接从 CAM 组合得出） |
| `rsv_hit_q` | 1 | 新增 | 本笔写落在保留区间（**跨 lane 合并**，§6.3） |

### 4.3 CAM 项字段

| 字段 | 宽度 | 说明 |
|---|---|---|
| `vld` | 1 | — |
| `seq` | 1 | 只有 `seq` 更小（更老）的项才能挡本笔 |
| `key_byte` | `PA_W-3` | `PA[PA_W-1:3]`，8 B 粒度：同址回读/前递判定 |
| `key_line` | `PA_W-6` | `PA[PA_W-1:6]`，行粒度：clean 串行化与 A-154 事件去重 |
| `be` | 8 | 字节掩码 |
| `is_store` / `is_load` | 1 / 1 | 决定冲突方向（load-load 永不串行） |
| `is_amo` / `is_sc` | 1 / 1 | RMW 强制独占 |
| `written` | 1 | store 写已落阵列 |
| `clean_pend` | 1 | 该行有未完成 clean |
| `attr_nc` | 1 | NC/SO：**不参与**字节消歧，直接串行（§5.2） |

**项数**：4（lane0 / lane1 / clean 影子 / rsv 影子）。rsv 影子只是把 `rsv_vld_q/rsv_lo64/rsv_hi64` 搬进 CAM 便于统一比较，不新增状态。

## 5 冲突判决与串行化

### 5.1 时机（两个采样点）

1. **受理点**（`arb` 里，`i_req && lane_free`）：挡住字节相交且老 store `written=0` 的新请求 ⇒ 新请求看到 `o_ready=0`，**不被丢弃**（这是本核「受理前挡」的关键，见 `lsu_dual_issue.md §结构-G2受理前挡`）。
2. **发射点**（lane 内 `LS_L1D`/`LS_CLEAN` 之前）：再判一次——老项可能这一拍刚落盘，此时应放行。

两处必须用**同一个组合函数** `cam_block(cand)`，避免判据漂移。

### 5.2 判决表

| 老项 \ 新项 | 新 = load | 新 = store |
|---|---|---|
| 老 = load（未完成） | 允许并发 | 允许并发 |
| 老 = store（`written=0`，字节相交） | **挡** | **挡** |
| 老 = store（`written=1`，字节相交） | 允许（阵列已可见） | 允许；**同行则按下一行判** |
| 任一 `clean_pend` 且**同行** | 允许（读阵列已正确） | **挡** |
| 老 = `is_amo`/`is_sc` | **挡** | **挡** |
| 任一侧 `attr_nc` | **挡** | **挡** |

`attr_nc` 全挡的理由：本仓 `openpif_l1d.sv:1119-1121` 的响应口每拍只有一笔，bypass 队列 4 项且**无排序保证**（`lsu_dual_issue.md §结构-NC顺序`）；NC/SO 的强序语义靠串行兑现，不靠 ID 有序。

### 5.3 与 as-built 语义的差异（必须写进 commit message）

- as-built：`i_req` 在忙期**被丢弃**（文件头 caution 7）。G2 后：**只有在 `lane_free=0` 时**才「看到 ready=0」，不再有「脉冲被静默吞掉」路径。
- `o_idle` 语义不变（纯观测），**不得**用于任何控制条件（沿用 `o_drained`/`o_idle` 分离的教训，`gc28_port_order.md §2.2`）。

## 6 三条不变量的保持（硬约束）

### 6.1 ① store 后单行 clean

- clean 仍是每 lane 的**串行尾巴**（`LS_RESP → LS_CLEAN → done`），判据不变（`store_clean_need`，`openpif_lsu_m3.sv:448-449`）。
- `clean_pend` 影子：发 `cacheop_vld` 到 `cacheop_done` 之间，**同一行**（`PA[PA_W-1:6]`）的后笔 store MUST 不得发 L1D 请求。
- 理由：`openpif_l1d` 的 clean 是整行写回；其后若同址快照乱序，内存终值不可定（`mas_memory.md §5.9` L2-U-07 前科）。
- **不做** per-store clean 的批处理/合并：会改「store 后存储器可见」的观测契约。

### 6.2 ② A-154 末拍广播（`o_ciu_st_vld` 单拍）

- 广播仍由 clean 完成触发，判据不变。
- 新增约束：**同一 cacheable 行在同一 AMO 令牌窗口内不得出现两次 clean**。两次 `o_ciu_st_vld` 会灌满 CIU 深度 4 的 store 队列并可能让 AMO 尾判据提前匹配（`mas_cluster.md:469-471` 的幽灵波实测）。

### 6.3 ③ A-218 AMO 尾判据

- AMO/LR/SC 期间 `mem_inflight` **强制 = 1**：受理 AMO 时若 peer lane 忙，等；`LS_AMO_ACQ` 期间两 lane 都不得持有在飞 L1D 事务（沿用「等待者不持在飞」）。
- **保留集比较必须跨 lane**：现有 `rsv_overlap` 只看本 lane（`openpif_lsu_m3.sv:428-434`）。两 lane 下改为
  `rsv_clear = rsv_overlap(lane0) \|\| rsv_overlap(lane1)`，否则 peer lane 的 store 不会让保留失效 → SC 误成功。

## 7 L1D / MMU 接口与接线

### 7.1 `l1d_req_id` 必须接（**当前没接**）

- 现状（VERIFIED）：`openpif_core.sv:4220` 把 `lsu_l1d_req_id` **恒接 `6'd0`**，`:4226` 的 `lsu_l1d_resp_id` **悬空未接**——单 outstanding 时不需要 id。
- 两笔在飞后，命中路径 1~3 拍、缺失路径经 PD 后可乱序返回 ⇒ **没有 id 就无法归位**。
- 取值：`l1d_req_id = {5'b0, lane_id}`（6 bit，与 `openpif_l1d.sv:110` 同宽）；`openpif_l1d` 的 `pd_id[5:0]`/`bp_id`（`:1601`/`:1621`）与 `resp_id`（`:1182`）已实现，改动只在 core 的连线 + lane 内的 `resp_id` 比较。
- **SQ 侧不动**（SQ 只有一笔在飞）。

### 7.2 DTLB 单口共享

`dtlb_req_vld` 单口，`arb` 保证 `lane0` 优先；`lane1` 的翻译请求在本 lane `LS_TLB` 且 `lane0` 不在 `LS_TLB` 时才发。`i_mmu_rdy` 语义不变。

### 7.3 cacheop 单口共享

`l1d_cacheop_vld` 单口：两 lane 同时 `LS_CLEAN` 时按 `seq` 串行（`lane1` 等 `lane0` 的 clean done）。**这是 G2 的性能上限**，G4 再谈与 demand 并行。

### 7.4 VU 访存引擎与 2 lane 的关系（**必须显式定义，否则 G2 会照抄旧条件**）

现状（VERIFIED，`openpif_core.sv:2506`）：

```systemverilog
assign vu_mem_req_rdy = (vme_st_q == VME_IDLE) && !mem_need_mem && !mem_busy;
```

这条判据隐含「标量 MEM 同时最多 1 笔在飞」。G2 变 2 笔后，若原样照抄，语义会变成「**两 lane 全空才放 VU beat**」——那不是错误，但会让 VU 访存被两条 lane 一起拖住，实测上比今天更慢（今天的等效条件是「1 条 lane 空」）。因此本 MAS 直接定死规则：

| 问题 | 决定 | 理由 |
|---|---|---|
| VU beat 走哪条 lane | **作为 `arb` 的第三个请求源**（`vu_req_*`），由 `arb` 分配：优先 lane0（更老），lane0 忙则 lane1 | VU 的 `vme_st` 引擎本来就是「按 `bytes/off` 分段发 beat」，每 beat 是一次独立 LSU 事务；固定绑定单条 lane 会让「lane0 被标量占用」时 VU 白等 |
| 同一 VU 指令的多个 beat | **必须复用同一 lane 且保持同一 `seq`**（受理第一个 beat 时分配，最后一个 beat `done` 后释放） | beat 属同一架构事务的连续部分；beat 之间换 lane 会让 `done_hold`/退休归并错位 |
| VU beat 在飞时是否受理新标量请求 | **不受理**（`vu_block_new_scalar = vec_mem_busy_q`） | 保证与 as-built 相同的程序序：VU 指令之后才进入 MEM 的标量访存仍然排在它后面。收益来自「VU beat 与**已发射**的另一 lane 访存重叠」，不是「VU 与后续指令重叠」 |
| VU beat 与另一 lane 的冲突 | 走**同一张 CAM 判决表**（§5.2） | VU 的 load/store 语义与标量一致；同址由 `written` 位串行化 |
| AMO/LR/SC | VU 不产生 AMO，`attr_nc` 规则照用（VU 访问设备段时串行） | — |

验收判据（必须可测，不靠感觉）：

- **V1 不退化**：`m5_rvv` 及向量访存用例在 `LSU_LANES=2` 下的周期数 **≤** `LSU_LANES=1` 的周期数（允许相等；变大即判回归，说明 VU 被两 lane 拖慢）；
- **V2 重叠生效**：构造「VU 多 beat store + 前一条标量 load（非别名）」，断言 `mem_inflight` 出现 `==2` 且 VU beat 未等待；
- **V3 顺序正确**：VU store 之后的标量 load 同址必须读到 VU 写入的值（`vec_store_fault_*` 与 `written` 位共同保证），且 VU 之后的标量请求**不得**在 `vec_mem_busy_q=0` 之前被受理（断言）。

## 8 参数与回退

```systemverilog
// rtl/common/openpif_params_pkg.sv
localparam int LSU_LANES = 2;   // 1 = 完全回退 as-built 单笔在飞
```

`LSU_LANES=1` 时：

- `arb` 只例化 lane0，`start_rdy` 恒按 lane0 `busy` 给；
- CAM 退化为 2 项（lane0 + clean），判决表其余行不可能命中；
- 顶层端口与 `o_idle`/`o_done` 时序与 as-built **逐拍相同**（判据：回归周期数逐例不变）。

## 9 MEM 级第二笔发射条件（`openpif_core.sv`）

| 条件 | 说明 |
|---|---|
| `slot1` 是 load 或 store，且 `slot0` 已进入 `LS_TLB`/`LS_L1D`/`LS_RESP`（**不在 `LS_IDLE`**） | 流水线不冲突 |
| `slot0` 不是 AMO/LR/SC | §6.3 |
| `slot1` 的地址不依赖 `slot0` 的结果 | 由 RAT/scoreboard 保证（`mas_backend.md`） |
| `slot1` 不触发异常导致的 `slot0` 作废 | 异常按 `seq` 归并（`arb`） |

退休仍是**按序**：`slot1` 的 `o_done` 在 `slot0` 未完成时**不向 ROB 报**（`done_hold_q`）。

## 10 验证计划

### 10.1 结构探针（断言，仿真期常开）

| ID | 断言 | 判别力 |
|---|---|---|
| S1 | `mem_inflight` 在用例中出现 `==2` 且累计拍数 > 200 | 关掉 G2（`LSU_LANES=1`）必红 |
| S2 | 同一 cacheable 行在 AMO 令牌窗口内 `o_ciu_st_vld` 出现次数 ≤ 1 | 去掉 `clean_pend` 行串行化必红 |
| S3 | `l1d_resp_vld` 的 `resp_id` 必须匹配某 lane 的在飞 `id`；否则报错 | 拔掉 `req_id` 接线必红 |
| S4 | `LS_AMO_ACQ` 期间两 lane 的在飞 L1D 事务数 = 0 | 关闭 AMO 独占必红 |
| S5 | `rsv_clear` 在 peer lane 写命中保留区间时置位 | 只用本 lane 判据（as-built）必红 |

### 10.2 行为用例

| 用例 | 目的 | 通过判据 |
|---|---|---|
| `m2_lsu_2inflight` | 两笔非别名 load 同时在飞 | S1 命中 + 签名正确 |
| `m2_lsu_alias_store_load` | 同址 store→load | load 读到新值；S1 允许为 1（被 CAM 挡住）但不得错值 |
| `m2_lsu_clean_line_serial` | 同行两次 store（跨 clean 窗口） | S2 命中；内存终值正确 |
| `m3_amo_cross_lane_rsv` | lane0 写保留区间、lane1 持 LR 保留 | SC 失败（`scause` 正确）；S5 命中 |
| `m3_exc_two_lane` | lane1 页错误、lane0 正常 | 异常按序提交，`tval` 正确 |
| 全量回归 | 无回归 | 72/72 PASS；`LSU_LANES=1` 周期数逐例不变 |

### 10.3 判别力自检（必做）

每条不变量都要做一次「**故意改坏 → 必须红**」：

1. 关 `clean_pend` 行串行化 → `m4_amo_coh`/`m5_cmo_mp` 出现两次 `o_ciu_st_vld`；
2. 把 `rsv_clear` 改回只看本 lane → `m3_amo_cross_lane_rsv` 的 SC 误成功；
3. 拔 `l1d_req_id` → S3 报错且用例 fail（不是静默错值）。

## 11 风险与不做的事

| 风险 | 影响 | 缓解 |
|---|---|---|
| 两 lane 同拍完成概率高但响应口每拍 1 笔 | 组合路径上加 skid，可能多 1 拍 | `rspbuf` 先做；G2 验收不要求零延迟 |
| `clean` 阻塞整口（`pipe_block`） | 两 lane 在 clean 期间全停 | 接受（clean 是串行尾巴）；G4 再并行 |
| CAM 组合路径在 `LS_L1D` 前插入判决 | 可能压时序 | 判决只依赖已锁存字段（`pa_q/wstrb_q/nc_q`），不依赖 TLB 响应 |
| VU 访存被两 lane 拖慢 | 向量访存吞吐退化 | §7.4：`vu_block_new_scalar` + V1 判据（周期数 ≤ `LSU_LANES=1`） |
| `LSU_LANES=2` 改变 store 可见时序 | 潜在的一致性问题（已在 §6 逐条固定） | 三条不变量的判别力自检 |

## 12 假设登记（待并入 `spec/design/assumptions.md`）

| 编号 | 假设 | 依据 | 影响 | 验证 |
|---|---|---|---|---|
| MAS-A-LSU-01 | 顺序核下 store→load 同址不做前递，等 `written` 即可 | 本核 MEM 无重放路径 | 同址 store→load 串行 +3~5 拍 | `m2_lsu_alias_store_load` 签名正确 |
| MAS-A-LSU-02 | `l1d_req_id` 用 `{5'b0, lane_id}`（6 bit）足够，不需要重编 id | 2 lane + SQ 单笔 = 3 个来源，6 bit 有余 | 无 | S3 断言 |
| MAS-A-LSU-03 | NC/SO 一律串行（不按 ID 有序） | `openpif_l1d` bypass 队列无排序保证 | NC 吞吐不提升 | `m3_smmio`/`m3_pic_core` 不回归 |
| MAS-A-LSU-04 | 每 lane 一份完整 FSM（不是共享 FSM + 2 槽） | `lsu_dual_issue.md §结构-G2改造-LSU` M1：语义零改动的搬移 | 面积 +1 份 | lint/综合面积对比 |

## 13 引用索引

- `spec/design/gc28_refs/lsu_dual_issue.md` `§结构-在飞跟踪`（容量算式）、`§结构-消歧八情形`（判决表）、`§结构-年龄向量`、`§结构-G2改造-LSU`~`§结构-store两笔在飞`（改造建议）
- `rtl/core/openpif_lsu_m3.sv:229-250`（FSM）、`:311-370`（TLB/L1D 请求）、`:417-470`（clean 与 `o_done`）、`:426-434`（`rsv_overlap`）
- `rtl/core/openpif_core.sv:2506`（VU beat 受理判据）、`:2535`（beat 受理点）
- `rtl/cache/openpif_l1d.sv:110/117`（`lsu_l1d_req_id`/`resp_id` 6 bit）、`:447-460`（`pd_id`）、`:1119-1124`（响应口 / `pipe_block`）、`:1152`（`p0` 受理）、`:1182`（`resp_id`）
- `spec/design/mas_cluster.md:469-471`（A-154 幽灵波）、`spec/design/mas_memory.md §5.9`（L2-U-07）
- `plan/gc28_port_order.md §2.2`（`o_drained`/`o_idle` 分离）
- `rtl/core/openpif_core.sv:4220/4226`（`lsu_l1d_req_id` 恒 0、`resp_id` 悬空——G2 要改的就是这两行）

## 14 需求表（REQ）

编号 = `REQ-` + 族前缀 `LSU` + block 短名 `LSU3`（取 `openpif_lsu_m3`）+ 两位序号。**一条 REQ =
一条可独立验证的能力断言**；`验收点` 指向 §15 的 AC 表（`AC-LSU-*`，族前缀独立于
`mas_memory.md` 的 `AC-MEM-*` 与 backend 的 `AC-IU-*`）。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| REQ-LSU-LSU3-01 | 两笔在飞：`LSU_LANES=2` 时两笔独立访存可**同时在飞**（`mem_inflight[1:0]==2` 在用例中有真实拍数，不是瞬时脉冲）；lane0 恒为更老的笔（`seq=0`）、lane1 为 `seq=1`，`seq` 只在两笔都在飞时有效；两笔的完成顺序不要求与发射顺序一致 | LSU | AC-LSU-01 |
| REQ-LSU-LSU3-02 | 退休归并：`arb` 把两 lane 的 `o_done/o_rdata/o_exc/o_exc_cause/o_misaligned` 按 `seq` 归并——`seq=0` 未 `done` 前 `seq=1` 的结果被压住（`done_hold_q`）；`o_idle = !lane0.busy && !lane1.busy` 且是**纯观测**端口，不得参与任何控制条件 | LSU | AC-LSU-02 |
| REQ-LSU-LSU3-03 | 受理契约：`arb` 是唯一受理口，只有 `lane_free && CAM 放行` 才受理；`lane_free=0` 时上游看到 `o_ready=0`（请求**不被丢弃**、可重发），**不存在** as-built 的「忙期脉冲被静默吞掉」路径；受理后按 `seq` 分配新事务 | LSU | AC-LSU-03 |
| REQ-LSU-LSU3-04 | CAM 冲突判决：4 项影子（2 lane + clean + rsv），判决表——老 load/新任意=并发；老 store 且 `written=0` 且字节相交=挡；老 store `written=1` 字节相交=放行（同行按 clean 行判）；任一 `clean_pend` 且同行 → 新 store 挡、新 load 放行；老 `is_amo`/`is_sc`=挡；任一侧 `attr_nc`=挡；load-load 永不串行。受理点与发射点 MUST 调用**同一个组合函数** `cam_block(cand)`，判决只依赖已锁存字段（`pa_q/wstrb_q/nc_q`） | LSU | AC-LSU-04 |
| REQ-LSU-LSU3-05 | 不变量① store 后单行 clean：clean 仍是每 lane 的串行尾巴（`LS_RESP → LS_CLEAN → done`），判据不变；`clean_pend` 影子期间（`cacheop_vld` 到 `cacheop_done`）**同一行**（`PA[PA_W-1:6]`）的后笔 store MUST 不发 L1D 请求；不做 per-store clean 的批处理/合并（保持「store 后存储器可见」的观测契约） | LSU | AC-LSU-05 |
| REQ-LSU-LSU3-06 | 不变量② A-154 末拍广播：广播仍由 clean 完成触发且为**单拍**，判据不变；同一 cacheable 行在同一 AMO 令牌窗口内 MUST 不出现两次 clean（即至多 1 次 `o_ciu_st_vld`），避免灌满 CIU 深度 4 的 store 队列或让 AMO 尾判据提前匹配 | LSU | AC-LSU-06 |
| REQ-LSU-LSU3-07 | 不变量③ AMO 尾判据：AMO/LR/SC 期间 `mem_inflight` **强制 = 1**（受理 AMO 时 peer lane 忙则等，`LS_AMO_ACQ` 期间两 lane 都不得持有在飞 L1D 事务）；保留集比较 MUST 跨 lane（`rsv_clear = rsv_overlap(lane0) \|\| rsv_overlap(lane1)`），禁止只按本 lane 判定 | LSU | AC-LSU-07 |
| REQ-LSU-LSU3-08 | 响应归位：`l1d_req_id = {5'b0, lane_id}`（6 bit，与 `openpif_l1d` 同宽），每 lane 只接受 `l1d_resp_id == 自己` 的响应；两 lane 同拍都有响应时经 `rspbuf`（每 lane 一组 `{vld,rdata,err,id}`）承接，无双响应时组合直通不增加延迟；`l1d_resp_id` 恒未接（悬空）时必须由断言报错而不是静默错值 | LSU | AC-LSU-08 |
| REQ-LSU-LSU3-09 | 共享端口顺序：`dtlb_req_vld` 单口——lane0 优先，lane1 仅在本 lane `LS_TLB` 且 lane0 不在 `LS_TLB` 时发（同拍只发一路）；`l1d_cacheop_vld` 单口——两 lane 同时 `LS_CLEAN` 时按 `seq` 串行（lane1 等 lane0 clean done）；AMO 令牌由 `arb` 统一提出（`o_amo_req_vld/pa/cach/abort`） | LSU | AC-LSU-09 |
| REQ-LSU-LSU3-10 | VU 访存共存：VU beat 作为 `arb` 的第三请求源（优先 lane0，忙则 lane1）；同一 VU 指令的多个 beat MUST 复用同一 lane 且保持同一 `seq`（首 beat 分配、末 beat done 后释放）；VU beat 在飞时不受理新标量请求（`vu_block_new_scalar = vec_mem_busy_q`）；VU beat 与另一 lane 的冲突走同一张 CAM 判决表；VU 不产生 AMO、`attr_nc` 规则照用 | LSU | AC-LSU-10 |
| REQ-LSU-LSU3-11 | 回退等价：`LSU_LANES=1` 时只例化 lane0、`start_rdy` 按 lane0 `busy` 给、CAM 退化为 2 项（lane0 + clean），顶层端口与 `o_idle`/`o_done` 时序与 as-built（单 FSM 单笔在飞）**逐拍相同**（回归周期数逐例不变） | LSU | AC-LSU-11 |
| REQ-LSU-LSU3-12 | 结构探针与判别力：S1–S5 五条断言在仿真期常开（`==2` 拍数阈值、同行 clean 唯一、`resp_id` 匹配、`LS_AMO_ACQ` 期间零在飞、跨 lane `rsv_clear`）；每条不变量 MUST 有「故意改坏 → 必红」的负向自检记录（关 `clean_pend` 串行化 / `rsv_clear` 只看本 lane / 拔 `l1d_req_id`） | LSU | AC-LSU-12 |

## 15 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| AC-LSU-01 | 两笔在飞 | 用例 `m2_lsu_2inflight` 中 `mem_inflight==2` 的累计拍数 > 200；两笔非别名访问的签名正确；`LSU_LANES=2` 下该拍数条件不成立即 FAIL（`LSU_LANES=1` 时结构性不可达） | MAS §1.1（判据 1）、§10.1 S1；`lsu_dual_issue.md §结构-在飞跟踪` |
| AC-LSU-02 | 退休归并 | 构造 lane1 先完成后 lane0 完成的场景：`o_done` 只在 lane0 完成后按 `seq` 依次出现、数据/异常不串；`o_idle` 从不被任何控制逻辑引用（代码 + lint 双查） | MAS §3.2、§9；`gc28_port_order.md §2.2` |
| AC-LSU-03 | 受理契约 | `lane_free=0` 时持续拉高 `i_req`，受理后该请求**完整执行**（不丢、不半执行）；忙期不再出现「脉冲被吞 → 永远等不到 `o_done`」；`lane_free` 恢复后下一拍受理 | MAS §5.3、§3.2；`lsu_dual_issue.md §结构-G2受理前挡` |
| AC-LSU-04 | CAM 判决 | 判决表 6 行逐行构造（含 `written` 0/1、同行/异行、`attr_nc`、AMO/SC）；受理点与发射点对同一候选给出相同结论（同一函数）；关掉任一挡条件必出现错值或乱序写 | MAS §5.1、§5.2、§4.3；`lsu_dual_issue.md §结构-消歧八情形` |
| AC-LSU-05 | clean 行串行 | 用例 `m2_lsu_clean_line_serial`（同行两次 store 跨 clean 窗口）：clean 未完成时同行的后笔 store 无 L1D 请求（探针断言），内存终值正确；关掉 `clean_pend` 串行化后 `m4_amo_coh`/`m5_cmo_mp` 出现两次 `o_ciu_st_vld` | MAS §6.1；`mas_memory.md §5.9`（L2-U-07 前科） |
| AC-LSU-06 | 广播唯一性 | S2 断言：同一 cacheable 行在同一 AMO 令牌窗口内 `o_ciu_st_vld` 次数 ≤1；`m2_lsu_clean_line_serial` 与 `m5_cmo_mp` 均满足；去掉行串行化即 FAIL | MAS §6.2、§10.1 S2；`mas_cluster.md:469-471` |
| AC-LSU-07 | AMO 独占与跨 lane 保留 | S4：`LS_AMO_ACQ` 期间两 lane 在飞 L1D 事务数 = 0；S5：lane0 写保留区间时 lane1 的 `rsv_clear` 置位；`m3_amo_cross_lane_rsv` 中 SC 失败且 `scause` 正确；改回本 lane 判据后 SC 误成功（必红） | MAS §6.3、§10.1 S4/S5、§10.3 第 2 条；A-218 |
| AC-LSU-08 | 响应归位 | S3：`l1d_resp_vld` 的 `resp_id` 必须匹配某 lane 在飞 `id`，否则报错；两 lane 同拍响应时各自数据正确（`rspbuf` 生效）；拔掉 `req_id` 接线后 S3 报错且用例 fail（不是静默错值） | MAS §7.1、§3.1、§10.1 S3；A-110（`pd_id`/`resp_id` 已实现） |
| AC-LSU-09 | 共享端口顺序 | DTLB 单口同拍只出现一路请求且 lane0 优先；两 lane 同处 `LS_CLEAN` 时 cacheop 按 `seq` 串行、`cacheop_done` 各收一次；`o_amo_req_vld` 在 `LS_AMO_ACQ` 到 `o_done` 期间保持、异常时同拍 `o_amo_abort` | MAS §3.2、§7.2、§7.3；`mas_memory.md §2.7`（令牌契约） |
| AC-LSU-10 | VU 共存 | V1：`m5_rvv` 及向量访存用例在 `LSU_LANES=2` 下周期数 ≤ `LSU_LANES=1`（变大即判回归）；V2：「VU 多 beat store + 前一条非别名标量 load」出现 `mem_inflight==2` 且 VU beat 未等待；V3：VU store 之后的标量 load 同址读到新值，且 VU 之后的标量请求在 `vec_mem_busy_q=0` 之前不被受理 | MAS §7.4；`lsu_dual_issue.md §结构-刻意差异` |
| AC-LSU-11 | 单 lane 回退 | `LSU_LANES=1` 时回归周期数逐例与 as-built 相同（如 `m1_store_mix` 94449）；顶层端口列表无增删（除 `l1d_resp_id` 外）；CAM 退化为 2 项且判决表其余行不可命中 | MAS §8、§1.1（判据 4）、§3.3 |
| AC-LSU-12 | 探针与判别力 | S1–S5 在 `ASSERT_EN` 仿真配置下全开且在一次全量回归中零误报；三条负向自检（关 clean 串行 / `rsv_clear` 只看本 lane / 拔 `l1d_req_id`）各自使对应用例或断言变红，记录进 `gc28_perf_plan.md` 的证据表 | MAS §10.1、§10.3；`lsu_dual_issue.md §结构-G2改造-LSU` |

### 未决（不进 REQ）

| 项 | 出处 | 为什么不能成为需求 |
|---|---|---|
| store→load 字节前递（`stbuf`） | §1.2；MAS-A-LSU-01 | 明确列为非目标：本核 MEM 级无重放路径，同址靠 `written` 串行；未实现的能力不能写成需求，只能作为后续升级项 |
| discard/重放路径 | §1.2；MAS-A-LSU-04 | 同上，G2 采用「受理前挡」而非重放；重放语义没有实现面，无法验收 |
| 每 lane 一份完整 FSM 的面积代价 | §2.1、§12；MAS-A-LSU-04 | 面积是**实现成本**而非功能能力；需求只断言「`LSU_LANES=1` 逐拍等价」与「两笔在飞」两件可观测的事 |
| `l1d_req_id` 的扩位（>6 bit）与多源重编码 | §7.1；MAS-A-LSU-02 | 当前 2 lane + SQ 单笔 = 3 个来源，6 bit 有余；扩位属容量假设，手册与 L1D 端口都未要求，换实现不影响可验行为 |
| NC/SO 的按 ID 有序返回（而非一律串行） | §5.2；MAS-A-LSU-03 | `openpif_l1d` 的 bypass 队列无排序保证，架构上未承诺；这是实现取舍，写成需求会限制后续 L1D 改造 |
| clean 与 demand 并行（G4） | §7.3、§11 | 明确推迟到 G4；G2 的性能上限（`pipe_block` 期间两 lane 全停）是已接受的现状，不是需求 |
| VU beat 与后续标量指令重叠 | §7.4 | 与 as-built 程序序相反（`vec_mem_busy_q` 期间挡新标量）；收益只来自「VU beat 与另一 lane 已发射访存重叠」，写成需求会改变架构可见顺序 |
| 两笔同拍完成的零延迟（无 `rspbuf` skid） | §11 | 组合路径代价未评估；G2 验收明确「不要求零延迟」，故只断言双响应被正确承接 |
