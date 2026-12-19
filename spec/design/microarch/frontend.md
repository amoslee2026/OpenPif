---
title: "OpenPif（原 OPENPIF）前端（frontend）微架构规格"
type: composite
purpose: spec
status: draft
version: "0.2.0"
created: "2026-11-18"
audience: both
direction: output
tags: [frontend, ifu, l1i, itlb, decode, loop-buffer, rvc, pmu]
related_docs:
  - ../architecture.md
  - interface.md
section_meta: []
---

# 前端微架构规格

范围 `F1`–`D2`：PC 生成、L1I/ITLB、对齐拼接、instruction buffer、loop buffer、6-wide 译码。
`F4` 之后经 ibuf 与后端解耦，`D2` 的 `uop_t` 直接进 `R1`。数值全部取自
`openpif_params_pkg.sv` 与 `architecture.md` §3/§4，不新增架构参数。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 前端不变量、OpenPif 依据 | §1 |
| 模块拆分、文件名与端口 | §2 |
| L1I 几何、路预测、parity、alias；ITLB | §3–§4 |
| F4 对齐/拼接、ibuf 记账；loop buffer | §5–§6 |
| D1/D2 译码、立即数、融合、非法指令 | §7 |
| 取指 FSM、重定向时序 | §8 |
| 流水时序与 10 拍惩罚；反压与 stall 分类 | §9–§10 |
| 异常字段、PMU 事件；单元 TB 与断言 | §11–§12 |
| 未决项、接口变更请求 | §13 |

## 1 设计不变量

| ID | 不变量 | 依据 |
|---|---|---|
| `FE-I1` | 取指严格程序序；重定向丢弃全部在飞 fetch group（`F1`–`F4` 只含更年轻指令） | 顺序前端 |
| `FE-I2` | 一条指令占 1 个 ibuf entry；entry ≤48 且 uop 信用 ≤72，先到即反压 | `architecture.md` §3 |
| `FE-I3` | 命中判定只用物理 tag；索引由 VA 生成，别名用 1 bit 覆盖（§3） | VIPT，`L1I_ALIAS_W=1` |
| `FE-I4` | 前端不产生 flush；flush 只来自 `W1`（trap/中断/`fence.i`）与 `E1`（mispredict） | `interface.md` §1 |

取指单元一次最多处理 12 条指令（`FETCH_INST=12`，`architecture.md` §3/§4）；L1I 按 `FETCH_W=64`
组织为 4×16 B bank，每拍 4 bank 并行读 512 bit（64 B），是手册 §7.2.1 的 128 bit/拍 的 4 倍，
也是 OpenPifV3 的 2 bank 组织的加倍。OpenPifV3 的 L1I 是 2-way，本设计按 `architecture.md` §4 用 8-way；
两者均属有意偏离（§13）。

## 2 模块拆分与端口

| 模块 | 文件 | 职责 |
|---|---|---|
| `openpif_frontend_top` | `openpif_frontend_top.sv` | 连线、SVA 挂载、PMU 汇聚 |
| `openpif_pcgen` | `openpif_pcgen.sv` | 6 源 PC mux、FTQ 分配、取指请求 |
| `openpif_ftq` | `openpif_ftq.sv` | 8 entry fetch target queue，`ftq_id` 生命周期 |
| `openpif_fe_ctrl` | `openpif_fe_ctrl.sv` | 取指 FSM、stall 归因、flush 广播 |
| `openpif_l1i` | `openpif_l1i.sv` | 64 B/拍读出（4×16 B bank 组织）、路选择、alias 比较、parity |
| `openpif_l1i_mshr` | `openpif_l1i_mshr.sv` | 8 项 MSHR、非阻塞 miss、next-line 预取 |
| `openpif_l1i_array` | `openpif_l1i_array.sv` | SRAM 宏（128 set × 8 way × 4 bank × 16 B + parity） |
| `openpif_f4_align` | `openpif_f4_align.sv` | 64 B 对齐、RVC/页跨界拼接、预译码 |
| `openpif_ibuf` | `openpif_ibuf.sv` | 48 entry / 72 uop 信用，12 写口 6 读口 |
| `openpif_loopbuf` | `openpif_loopbuf.sv` | 128 uop / 512 B 循环缓冲（读 8 uop/拍）、命中旁路、失效 |
| `openpif_dec_ilen` | `rtl/decode/openpif_dec_ilen.sv` | `D1` 长度译码、6 条边界聚合（`uop_t.len`/`rvc` 的唯一来源） |
| `openpif_dec_lane` | `rtl/decode/openpif_dec_lane.sv` | 单 lane `D2` 译码（RVC 展开由 `D1` 的 `rvc_i` 选择） |
| `openpif_decode` | `rtl/decode/openpif_decode.sv` | `D2` 译码顶层、立即数、非法指令、`uop_t` |

**顶层端口**。`VA_W=39`、`PA_W=40`、`PPN_W=28`、`VPN_W=27`、`BR_ID_W=2`、`L1I_IDX_W=7`、
`L1I_TAG_W=27`、way 3 bit、`ftq_id` 3 bit。握手 `valid/ready`，`valid` 置位后不得回撤。

| 方向 | 信号（宽度） | 说明 |
|---|---|---|
| in | `clk_i`(1) / `rst_n_i`(1) | 单时钟，异步复位同步释放 |
| in | `boot_pc_i`(`VA_W`) | 复位向量引脚（`rvba`，见 `system.md` §10）：复位后 `pcgen` 首条 F1 PC；未接（tie 0）时 `core_top` 用参数 `BOOT_PC_DFLT`（缺省 `RESET_VEC`） |
| in | `fe_redirect_{valid,pc,br_id,way}_i` (1/`VA_W`/2/3) | `E1` mispredict：目标、checkpoint、目标行路预测 |
| in | `trap_redirect_valid_i`(1) / `trap_redirect_pc_i`(`VA_W`) | `W1` trap/`mret`/`sret`/调试 |
| in | `fe_fence_i_flush_i`(1)；`fe_mhint_{lpe,iwpe,ipld}_i` (1×3) | 全清；手册 §7.2.2/§7.2.3/§7.5.1 开关 |
| in | `bpu_pred_{valid,taken,pc,way,br_id}_i` (1/1/`VA_W`/3/2) | `F1` 当拍方向/目标/路预测 |
| in | `itlb_req_ready_i`(1)、`itlb_resp_{valid,ppn,perm,fault,attr}_i` (1/28/3/2/6) | `F2` 翻译返回 |
| in | `l1i_req_ready_i`(1)、`l1i_refill_{valid,last,pa,data}_i` (1/1/`PA_W`/512) | L2 行回填：单拍 512 bit 同时写 4 个 16 B bank |
| in | `dec_ready_i`(1)；`pmu_evt_sel_i`(4) | `R1` 接收 6 uop；PMU 事件选择 |
| out | `fe_fetch_{valid,pc,stall}_o` (1/`VA_W`/1) | 送 BPU 的取指索引流与停拍指示 |
| out | `fe_bpu_redirect_o`(1) / `fe_bpu_redirect_br_id_o`(2)；`itlb_req_valid_o`(1) / `itlb_req_va_o`(`VA_W`) | BPU checkpoint 恢复（`core_top` 接 `bpu_top.i_restore_{valid,br_id}`；`br_id` 只在 `E1` mispredict 有效，trap 类重定向为 0 并改走 `i_trap_flush`）；`F2` 查 ITLB（与 tag 读同拍） |
| out | `l1i_req_valid_o`(1) / `l1i_req_pa_o`(`PA_W`) / `l1i_refill_ready_o`(1)；`fe_fetch_exc_{valid,cause,tval,pc}_o` (1/4/`VA_W`/`VA_W`) | MSHR 行请求；fetch group 异常（§11） |
| out | `fe_cer_{valid,type,way,index}_o` (1/2/3/7) | parity 错误上报 MCER/SCER |
| out | `dec_valid_o`(6) / `dec_uop_o`(6×`uop_t`) | `D2` → `R1` |
| out | `pmu_fe_f2id_o`(4) / `pmu_fe_stall_o`(4) / `pmu_fe_evt_{valid,id}_o` (1/4) | 性能计数 |

内部端口沿用同一命名（`<模块>_<名>_{i,o}`）；`l1i.rd_{valid,va,way_pred,pa}_i` /
`rd_{data(512),hit,way,parity_err}_o` / `refill_{we,set,bank,way,data(128)}_i`，`f3→f4` 的 fetch packet
`{64 B 数据, inst_cnt[3:0], pc, ftq_id, fault}`，以及 `ibuf.wr_ready_o`(1)/`uop_credit_o`(7)、
`loopbuf.hit_o`(1)/`hit_data_o`(8×`uop_t`) 为跨模块关注点，逐端口清单在 RTL 文件头维护。

### 2.1 FTQ 的寄存器化流控与帧定义（`FTQ_FLOW_REG`，I-195）

**为什么需要**。ibuf 写→读直通（`IBUF_BYPASS=1`，与 §9.3 的 F3→ibuf 直写配套）把
"F3 对齐扫描 → 写 ibuf → 直通读口 → 译码 → rename → FTQ 归还"压进同一拍，于是下面这条链成为**组合环**：

```text
ftq.alloc_ready_o → pcgen.f1_hold → bpu_f1_valid → uBTB → bpu_f3_br_mask → f3_sel
→ al_branch_pc → fe_align → ibuf_wr_inst → [直通 mux] → decode → rename
→ ftq_rel_valid → ftq rel_fire → count_eff/head_eff → keep_cnt → alloc_ready_o
```

实测：`IBUF_BYPASS=1` 单独打开时 lint（`-Wall`）12 → **14** 条（+2 `UNOPTFLAT`），
DC 报 loop，`fetch_top` block WNS −2.17 → −3.02 ns ⇒ 不可签核。`FTQ_FLOW_REG=1`
把环在 FTQ 侧切断，两者**成对**使用（`FTQ_FLOW_REG=0 + IBUF_BYPASS=1` 会重现 14/2）。

**寄存器化的判据（alloc 侧只允许看寄存器 + `redir_valid`）**

| 输出 | `FTQ_FLOW_REG=1` 的组合锥 |
|---|---|
| `alloc_ready_o` | `!flush_all_i && ((count_q != 8) \|\| redir_valid_i)` —— 寄存占用 + 本拍重定向 |
| `alloc_id_o` (=`tail_d`) | `redir_act ? kill_from : tail_q`；`kill_from` 只用 `head_q`/`count_q`/`redir_id_i` |
| `full_o` | `!alloc_ready_o` |

`rel_valid_i`/`rel_id_i` 仍**当拍**推进 `head_q`/`count_q`（状态更新不受影响），但它们
不再出现在 `alloc_ready_o`/`alloc_id_o` 的组合锥里。`redir_valid_i` 允许留在锥内：
它的锥（`fe_f3_redirect_ftq_valid` / `ftq_squash_valid`）在 `fetch_pipe`/rename 的寄存器
之后，不在环上（实测仍 0 条 `UNOPTFLAT`），并且它守住 I-184-1「截断当拍必有 id」。

**`redir_valid_i` 这一项不是冗余**（不是"满窗时顺手保留"）：满窗（`count_q == 8`）且本拍
有按 id 截断时，`(count_q != 8)` 为假，**只有** `redir_valid_i` 这一项能让重定向目标组
在本拍拿到 id（I-184-1 / §9.2 的 refill 饥饿）；而 `redir_valid_i ⇒ keep_cnt ≤ 7 < 8`
由构造保证（截断至少带走一组，或 stale 时整窗作废），所以加上它不会让 `alloc_ready_o`
越过容量。去掉它的代价是满窗重定向永远晚 1 拍拿 id —— 实测 `[fe3] noid@redir`
653（有）→ 1,546（无此项的等价形态），总拍数仍在 ±0.05% 内，但 I-184-1 断言会失守。

**帧定义（与 `FTQ_FLOW_REG=0` 的唯一差别）**。`=1` 时作废区间与 `kill_from` 按
**pre-release** 帧计算，并且归还**只在一个角上**顺延（`rel_defer`）：本拍重定向的作废
区间连 head 一起带走时（`rel_delta == 0`：目标就是本拍要归还的 head；或 `rel_delta ≥
count`：stale 保守整窗作废）。这两种情况 head 反正被 kill、归还本无对象可回收 ⇒
**顺延对可见状态零差异**（只是让组合锥不含 `rel_*`）。其余情况归还是**当拍生效**的。

| 场景 | `=0`（post-release 帧） | `=1`（pre-release 帧） |
|---|---|---|
| 重定向与归还同拍、`redir_id == 被释放的 head` | 该 id 已出窗 ⇒ `stale=1`、`kill_cnt=count−1`、锚在 `head+1` | 归还顺延（head 本拍就被 kill）⇒ `stale=0`、`kill_cnt=count`、锚在 `head` |
| 重定向与归还同拍、`redir_id` 更年轻（`0 < delta < count`） | 归还生效 + 作废 `[redir_id, tail)` | **同样生效**（保留组数 = `delta − rel_fire`），作废 `[redir_id, tail)` |
| 重定向与归还同拍、`redir_id` 出窗（stale） | 归还生效 + 整窗作废 | 归还顺延（head 本拍就被 kill）+ 整窗作废 |
| 满窗（8/8）且本拍有归还、无重定向 | 归还腾出的槽当拍可用（同拍复用） | 归还可见晚 1 拍（这一拍本来无空闲 id） |
| 满窗且本拍有重定向 | 同拍复用 | 同拍复用（`redir_valid_i` 在就绪锥里） |

**活性/无滞留约束**：顺延的**唯一**触发条件是"head 本拍就被作废"，所以窗口里不会留下
一个"本可归还却没归还"的组 —— 这条由 RTL 的 SIM 断言
（`ftq: FTQ_FLOW_REG deferred a release but the head was not killed this cycle`）和
`tb_openpif_ftq` 的 T9c（顺延当拍 `keep=0` 且 `kill_cnt==count`）钉住。整窗卡死的活性
仍由 rename 侧的 I-85（满窗 + ROB/IBUF 全空 16 拍）与 I-103（零 uop head 必须归还）兜底。

**不可达性**：表中的"重定向 id == 被释放的 head"在真机上不可达 —— `redir_id` 来自仍有
uop 在 ROB 的分支组，而 `rel_fire` 的前提是该 head 组 uop **全部退休**，两者互斥。该行
只用于钉住帧定义，T9 用例为此分档。

**保持了哪些不变量**：I-2（窗口外归还为空操作）、I-4（`valid` 不依赖 `ready`）、
I-7/I-184-1（截断当拍必有 id）、I-184 记账（`sum(cnt)` ↔ 在飞）全部不变；对外可见的
差别只有上表首行与"满窗无重定向时归还晚 1 拍"。

**代价与证据**（CoreMark，1.5 GHz（历史档）/ N6 分块综合口径；目标 2.5 GHz / 400 ps）：`IBUF_BYPASS=1` 单独
i10 = 1,757,519 是上界；加 `FTQ_FLOW_REG=1` 后 i10 = 1,768,204（+0.61%）；`-Wall`
12 条 / 0 `UNOPTFLAT`；参考 TB 全量例见 `logs/vendor_tb`。

### 2.2 FTQ 账本记账契约变更（2026-12-01，`D-FTQ-184`）

FTQ 每组 `cnt` 的更新语义由**反射钳位游走**改为**净增量 + 钳位**：
```
net      = 本拍派发数 − 本拍退休数
cnt_next = clamp(cnt + net, 0, MAX_GROUPS)
```
**规格全文见 [`ftq.md`](ftq.md)**（旧/新语义、分歧态穷举 1,578/262,144、正确性论证、验证计划）。
本文件仅记要点，不重复规格。

| 项 | 要点 |
|---|---|
| 分歧态 | `M<0 ∧ P6>M ∧ cnt<−M`；最小反例 `cnt=0, d=0b10, r=0b01`（旧 1 / 新 0） |
| 可达性 | 分歧态要求「某前缀退休数 > 已记账在飞数」⇒ 账本已丢过派发；`flush_full`/`kill_mask`/`release`/`idle_clear`/回绕逐一检查后，**可达态旧≡新** |
| 不变量 | `sum(cnt)⇔ROB`、每组恰清零一次、无超退、`keep ⊆ in-flight`、`I-7/I-184-1`（截断当拍必有 id） |
| 验证替换 | 旧 `[ftqchk]` 逐字节行 → **组级参考模型 0 mismatch（`utils/ftq_ledger_model.py`，1M 拍 + 穷举）** + 四不变量逐拍 + **core 级 trace 逐位** + VCS 双档 19/0/0 |
| 不可谈判 | i10 cycles = 1,591,936、crc `0xfcaf`、core trace 逐位 |
| 止损 | core 级逐位过不了 ⇒ 分歧态影响功能 ⇒ 回退保留游走 |
| 收益 | `keep` 0.4113 → 预计 0.30–0.33；配 retire-window 重构使块级 ≤0.33 |

## 3 L1I：几何、路预测、parity、alias

| 项 | 值 | 推导 |
|---|---|---|
| 容量/相联/行 | 64 KB / 8-way / 64 B | `L1I_KB`、`L1I_WAYS`、`BLK_N` |
| set 数 / 索引 | 128 / `VA[12:6]` | `L1I_SETS`、`L1I_IDX_W=7` |
| tag / alias 位 | `PA[39:13]` 27 bit / `VA[12]` 1 bit | `L1I_TAG_W`、`L1I_ALIAS_W=7+6-12` |
| 数据口 / 替换 | 64 B/拍 = 4×16 B bank，单 bank 128 bit，bank=`VA[5:4]`；每组 3 bit 轮转指针 | 手册 §7.2.1（128 bit/拍 的 4 倍，§13） |
| 校验 | tag 每 28 bit、data 每 32 bit 一个 parity | 手册 §7.7.1，p.72 |

**路预测**（手册 §7.2.2，p.61–62）：`fetch_pipe` 内每 set 一张"上次命中路"表
（128 × `{valid, way}`，索引 `VA[12:6]`），F2 的 tag/data **扫描起点**取该表项；
表项无效（或 `WAY_PRED_EN=0`）时退回端口提示 `f1_way_pred_i`
（`fe_redirect_way_i` / `bpu_pred_way_i`，顺序访问默认 0）。
tag 比较仍用单读口从起点开始逐路进行，**覆盖全部 8 路**（3 bit way 自然回绕，
`f2_scan_cnt_q` 饱和到 7 后置 miss），命中即回训表项：正确的预测 1 拍命中，
预测错只是多花若干拍扫描，不 flush、不进 MSHR（扫描推进时计 `FE_WAY_MISPRED`），
全 8 路不中按 miss。VIPT 别名重扫从同一预测路在兄弟 set 重新起步，保证同一物理行
不会出现第二份副本。`fe_mhint_iwpe_i=0`（8 路并读模式）尚未拆出，当前该位在
`fetch_top` 内悬空。**开关 `WAY_PRED_EN` 默认 1**（2026-11-19 打开）。打开后必须同时满足 ROB
「在飞 ≤ 128」不变量（见 backend.md）：rob tag 只有 8 位，超过 128 条在飞时
`$signed(a-b)` 年龄比较失真，会误杀写回或漏冲刷，导致 ROB 头部永不完成。
实测（hp10 + i1，`fe_stream_check` 干净）：hp10 5,129,615 → 2,968,683 拍
（−42%，score ≈ 3.37），ITERS=1 483,414 → 342,819 拍（−29%），CRC/tohost 不变。
> 数据口径（provenance）：这是 **2026-11-19 `feat/v2b-tag` 树**的波次 1 记录（相对量有效）；
> 当前 HEAD（`573566c3e`）hp10 为 `2,850,211 拍 / 3.5085`，见
> `reports/experiment/openpif-perf-20261124.md`。

**VIPT alias（1 bit）**：每路 8 KB > 4 KB 页，`VA[12]` 落在页偏移外。
查找时 `F2` 同时读 `set=VA[12:6]` 与兄弟组 `set^1` 的预测路 tag（tag 用 PA 比较），
`alias_sel = VA[12]^PA[12]` 选数据来源。回填写组由请求 VA 决定，写前探测兄弟组同 PA tag，命中则只更新
数据、不新增副本 ⇒ 同一物理行在 L1I 内最多 1 份。`fence.i` 的失效**不是**按 PA 探测两组，
而是整阵列 tag 清扫（§3.1）：两拍探测只能清掉一条已知 PA 的行，`fence.i` 不知道被改写了哪些行。

**parity 与 refill**：读出错则该 way 置无效、按 miss 重取，`fe_cer_*` 记 `{type,way,index}`（手册 §7.7.1）。
`MSHR_I=8`，2 项保留给 demand，其余供 next-line 预取；预取须与当前行同页且可缓存（手册 §7.5.1）。
> **as-built（2026-12-11，FC-03 / SC-L1IM）**：MSHR 已从 `core_top` 的单笔适配层
> （`l1i_out_v_q` + 单个 `l1i_out_pa_q`）搬进前端 `rtl/frontend/openpif_l1i_mshr.sv`，
> 项数 = `openpif_params_pkg::MSHR_I`（8，L2 的 L1I 通道 id 只有 3 bit ⇒ 上限 8）。
> 请求 id = 项号，L2 原样回显（`l2_l1i_req_id` / `l2_l1i_rsp_id`）；每项在**分配拍**
> 锁存 `{PA[PA_W-1:6], fill_way}`，同 line 合并（一项一线），fill 可乱序回填。
> 失效（fence.i / icache CMO）只清"等前端 fill"的位、**保留在飞事务位**，失效前发出
> 的响应到达时只回收项不写阵列。demand/预取分类与 next-line 预取**尚未实现**
> （预取要另一次 tag 探测口，见 §3 的单读口约束），`fe_mhint_ipld_i` 仍未消费；
> 在飞项目前全部来自 demand。
refill 64 B 行在**单拍**由 512 bit `l1i_refill_data_i` 并行写 4 个 16 B bank（每 bank 128 bit），
同拍写 tag/parity 并更新 `way_pred`。

**64 B/拍读出**：`F3` 每拍读同一 set 的 4 个 bank（512 bit），tag 比较已在 `F2` 完成；
`VA[5:4]` 选择起始 bank，`VA[3:0]` 是 16 B 内起始偏移，`VA[4:0]` 是 64 B 行内字节偏移。
条数口径：64 B 内**最多 32 条 RVC**（64 B / 2 B），而**每拍交付条数由 `FETCH_INST=12` 与 ibuf 的
12 写口封顶**：`inst_cnt[3:0]` ∈ 0..12 量的是本拍写入 ibuf 的条数（不是 group 内含的条数）；
含 13~32 条 RVC 的 group 分 2 拍交付（第二拍 PC 起点 = 已交付字节数），`f4_align` 用 `group_q`
保留后半，`FE_RVC_STITCH` 只在 16 bit 指令真正跨 16 B bank 或 32 B 半区边界时计一次。
miss 是前端本地事件：ibuf 继续供数，排空后 `F1` 才停。

### 3.1 `fence.i` 的 L1I tag 失效清扫（I-61）

tag 宏 `openpif_sram_l1i_tagw` **没有 clear 端口**（`spec/ip/sram_list.md` §2.1，无复位端口），
写口一次只覆盖 `wr_way_i` 指定的**一个** lane（28 bit 写掩码 = `{tag[26:0], valid}`）。
因此 `fence.i` 的失效由 `openpif_l1i_inval` 做成**逐 lane 清扫序列**：

| 项 | 值 |
|---|---|
| 触发 | `fe_fence_i_flush_i` 单拍脉冲（flush_ctrl 的 `fi_pulse_q`，与取指 flush 同源） |
| 动作 | 每拍向 tag 写口发一个 `{tag=0, valid=0}` lane 写，`{way,set}` 从 0 递增到 1023 |
| 写口 | 与 fill **时分复用**；清扫拍写口归清扫，fill 被丢弃（不新增端口、不改宏） |
| 清扫代价 | **1024 拍**（128 set × 8 way，1 lane/拍），`busy` 恰好高 1024 拍 |
| 清扫期间取指 | `f1_ready=0`：F1 停取指、F2–F4 已空、tag/data 读口冻结、`l1i_req` 不发；PMU 记 `stall_code=6` |
| 首组代价 | 清扫结束（+1024）→ 取指组进 F2（+2）→ 必 miss 发请求（+1）→ L2 hit 回填（+10~14）→ 重读+对齐（+4）⇒ fence pulse 后约 **1040~1050 拍** 第一条指令写入 ibuf |

停取指是**正确性要求**而不是省功耗：清扫按 `{way,set}` 顺序推进，还没轮到的 set 里仍是旧行；
若边清边取，取指可能命中尚未清扫的旧行。清扫只清 tag，data 阵列不写 —— tag 无效后旧数据不可达，
下一次 miss 的 refill 会整行覆盖（4 bank 单拍写）。

**fill epoch 闸门**（防止清扫前发出的回填"复活"旧行，3 条）：

1. 清扫开始把 `stale` 置 1。清扫期间前端停取指、不发新请求 ⇒ 之后到达的任何 fill 都属于**清扫前**的请求
   （它的数据是 fence.i 之前从 L2/存储器读的）。
2. `stale=1` 期间丢弃 fill 写（tag 与 data 一起丢），直到前端在清扫结束后真正发出**一笔新的**行请求
   （`l1i_req_fire`）才清 0 —— 那一笔的 fill 数据是 fence 之后读的，可以安全落盘。
3. 依赖 L1I 只有**一个**在飞 fill（core_top 的 `l1i_out_v_q`：`l1i_req_ready = l2_l1i_req_ready && !l1i_out_v_q`）：
   旧 fill 未返回时新请求不可能被接收，所以"新请求已发出"等价于"旧 epoch 的 fill 已经过去"。
   后置窗口（fill 在清扫结束之后、新请求被接收之前到达）同样由 `stale` 覆盖。

不清 `way_pred` 表：它只是 data 读的提示，tag 比较决定命中；陈旧表项最多多一次 data 重放。
背靠背 `fence.i`（第二条脉冲落在清扫期间）不重启序列 —— 正在进行的清扫已覆盖全部 lane。
定向用例：`verification/tb/unit/frontend/tb_fence_inval.sv`（自修改代码 / epoch 两个窗口 / 1024 拍与写地址覆盖 /
set 127 覆盖 / 背靠背 fence.i）。

### 3.2 行类 CMO（`icache.iva` / `icache.ipa`）与地址口径（M8）

I 侧单行维护来自 `th.icache.iva` / `th.icache.ipa`（编码与语义见 `spec/ip/isa.md` §2.10，
RTL 分工见 `spec/ip/cmo.md` §1.2/§2）：

| 环节 | 行为 |
|---|---|
| 序列化点 | 复用 `fence.i`：`exec_pkg::sys_is_fencei` 把 `icache.iall/ialls/ipa/iva` 并入同一条通道 —— SQ 排空 → LSU fence 通道 ack（含 L1D 整表 clean）→ **L1I cacheop** → 退休 |
| 请求 | `ex_sys` 在 ack 拍锁存电平请求（`icmo_req_q`，`core_top` 把 L1I op 钉成 2 = 按 PA 单行），`fetch_top` 的 `l1i_cmo_req_i/l1i_cmo_va_i` 送 `openpif_l1i_inval` |
| L1I 动作 | `openpif_l1i_inval` 读全部 8 路 tag、按 **PA 全比较**、只清命中 way；同拍经 `openpif_l1i_mshr.inval_line_*` 清同 PA 的在飞项 |
| 停取指 | 单行段 `busy` 期间 F1 停取指（`f1_ready=0`），≤ 256 拍（8 路 × 全表 tag 扫描） |
| 地址口径 | 维护引擎的输入必须是 **PA**（tag 阵列存 `PA[39:13]`）：`inval_line_pa_i = l1i_cmo_va_i[PA_W-1:0]` 只在"该值已经是 PA"时成立 |

> **as-built（2026-12-12，review M8）：VA 类 `icache.iva` 在分页下显式不支持。**
> `spec/ip/cmo.md` §2 的「地址」列把 `icache.iva` 与 `dcache.cval1/cva/iva/civa` 列为
> **VA 类**，MUST 先做 VA→PA 翻译再动作（§1.2 的 `openpif_cmo_va` / MMU lane1）。
> 本核**没有**这条通路（该模块不存在，MMU 也没有与 LSU 并行的空闲翻译口）；把 rs1 直接
> 当 PA 用会失效"数值上等于该 VA 的**另一个物理行**"，并顺带清掉 L1I MSHR 里同数值 PA
> 的无关在飞项 —— 静默错，且本核无法从结果上区分。
> 因此 `openpif_ex_sys` 改为：**翻译真的生效时**（`satp.MODE != Bare` 且当前特权 != M；
> M 态的访存/维护不受 satp 约束，与 `core_top.canon_en` 同口径，MPRV 只作用于
> load/store 故不参与）把这 5 条判**非法指令**（cause 2，`mtval` = 编码），并且**不产生
> 任何 cacheop 与屏障请求**（`illegal_c` 撤掉 `fence_req_o`、`drain_ok_c` 直接放行
> `fire_c`）。PA 类（`icache.ipa`、`dcache.cpal1/cpa/ipa/cipa`）与 set/way
> （`csw/isw/cisw`）的 rs1 本来就不是 VA，分页下行为**不变**。
> 代价 = 分页下的 VA 类行 CMO 目前**不可用**（软件只能退回 Bare/M 态执行，或改用 PA 类
> 指令）；收益 = 不再有"清错了物理行还宣称成功"的静默错误。
> 缺陷条目 = `DEF-M8-CMO-VA-PA`（见 `reports/review/m8-cmo-pa-20261212.md`）：补上 CMO
> 的翻译通路（MMU lane1 + 翻译异常以 cause 12/13/15 精确上报、`mtval` = 原 VA）之后，
> 本限制与 `ex_sys` 的两条判据（`cmo_va_class_c`/`cmo_paging_c`）一起删除。
> 定向判据（外置脚本，建议 verification 收编为 `verification/testcases/directed/cmo_paging`）：
> Bare 下 VA 类仍生效（数据判据）；Sv39 下 `cpa/ipa` 合法、`cva` 与 `iva` 恰好各 1 次
> cause 2 且 `mtval` = 编码。Bare 下的行为逐位不变（回归锁 = `cmo_addr` 用例）。

## 4 ITLB

`F2` 同拍发 `itlb_req` 并读 tag；`itlb_resp_valid_i` 当拍返回即送比较，不加拍（手册 §6.2.2：I-uTLB
命中当拍得到 PA 与权限），命中 PA 用于 `F3` 的 data 路选择与 tag 复核。`ITLB_ENTRIES=32`
（`architecture.md` §4），全相联、4K/2M/1G 混存；OpenPifV3 为 16 项（手册 §6.2.2，p.52–53），加深属有意偏离。
miss 时 `F2` 保持请求、`F1` 停，uTLB→jTLB 最快 3 拍（手册 §6.2.2），由 MMU 的 page walker 处理，
计 `FE_ITLB_MISS`。`X=0` 报 page fault，`R=0 && X=1` 合法；PMP 在 MMU 内完成。
fault 随 fetch group 下传，不在前端 flush。

## 5 F4 对齐/拼接与 ibuf

`F3` 交付一条 64 B 行的 4 bank 数据（bank `VA[5:4]` 起 4 个卷绕，起始偏移 `VA[4:0]`），
`F4` 入口是 `{512 bit, inst_cnt[3:0], pc, ftq_id}` 的 fetch packet（`inst_cnt` ∈ 0..12 = `FETCH_INST`，见 §3）。
`f4_align`：

1. 起点对齐：丢弃 `VA[4:0]` 之前的槽；RVC 拼接：16 B bank 内的末条 32 bit 指令（起始 0xE）以及
   跨 16 B/32 B 边界的情形由 `stitch_q` 保存前半 16 bit 与 `{pc,ftq_id,way}`，下一拍合并后写 ibuf，
   计 `FE_RVC_STITCH`。
2. 页跨界：64 B 对齐 fetch 不跨 4 KB 页，但页偏移 0xFFE 的 32 bit 指令跨页。`F1` 拆成两次 fetch
   （0xFC0 组 + 下一页 0x000 组），后半单独过 ITLB；两半 PA 可不连续。任一半 fault 时整条指令报
   fault，`exc_pc/exc_tval` 取指令首地址。
3. 预译码：每 16 bit 槽产出 `{len,is_branch,is_jalr,is_call,is_ret,is_csr,is_fence_i}`，供 loop buffer
   与 BPU 早更新；不展开 uop。
4. **组内预测 taken 的早停（2026-11-24 复核：现状已实现，勿再"优化"）**。截断点 = 分支 PC
   （`f1_branch_pc_i`，2 B 粒度，由 `pc_gen` 从 BPU 块号 + 块内半字号还原），分支指令本身是本组最后
   一条；截断信息随组后半（`grp_bt_q/grp_bpc_q/grp_btgt_q`）一起保留，所以分支落在 12 条上限之后时
   后半仍在分支处收尾（I-17）。F3 精预测的定案分支替换这个截断点，`al_bt`/`al_branch_pc` 三选一：
   组后半携带 / F3 组合定案（`f3_eff_*_c`）/ F3 锁存值（`f3_eff_*_q`）。对齐扫描另有一条兜底：本
   lane 起始 PC 已越过截断点就收尾（`al_bt && al_ipc > al_branch_pc`），**绝不整行交付**。
   ⇒ 结论：性能攻坚里"加组内 taken 早停"是伪需求（现状已早停），再动只会重犯 I-54（同段重复交付 /
   行尾拼接丢失）。

| ibuf 项 | 值 |
|---|---|
| entry | 1 条指令 `{pc,len(2),inst(32),预译码 6,ftq_id(3)}` |
| entry 数 / uop 信用 | 48 / 72（多 uop 指令按 `uop_cnt` 预留） |
| 写口 / 读口 | 12 entry/拍（4 bank × 3 条）/ 6 entry/拍 |
| 反压 | entry 或信用不足时 `wr_ready_o=0` |

`D1` 用最多 12 个半字槽凑满 6 条指令边界，跨 entry 取模在 `openpif_dec_ilen`（`D1`）当拍完成。
多于 12 条 RVC 的极端组由 `group_q` 分 2 拍消化，ibuf 深度按 `48 = 4 拍 × 12` 吸收该突发。

## 6 loop buffer
- 容量 128 uop / 512 B（`LOOP_BUF_UOPS=128`、`LOOP_BUF_BYTES=512`）= 16 个 32 B 块（每块 8 条 32 bit 或 16 条 RVC 指令），写 6 uop/拍（`D1` 旁路）、读 **8 uop/拍**（= 1 个 32 B 块；体扩容不读口扩容，读口固定 8 uop/拍，宽于 `CORE_WIDTH=6` 留余量）；条目存
  `{pc,uop,后继 PC}`，另存体首 PC 与回边目标。填充（全满足）：taken 且向后的分支；目标 ≥ 体首；
  体长 1–128 uop；体内无 CSR 写/`fence.i`/`sfence.vma`/`SYNC`；体内无 JALR；回边唯一。填充在 `D1` 影子进行，不阻塞译码。
- **填充影子消费者的输入级（恒开）**：`openpif_loop_fill_pipe` 的
  lane 输入（`ibuf_rd_valid/pc/pc_arr/ofs/ofs_vld/inst/len/pred/ptaken/exc_valid`）与
  `dec_ready/dec_acc_num` 先在 `fetch_top` 寄存一拍再送 A 级（`fif_*` 寄存器束，780 FF）；
  `flush_all` 当拍置 kill 旗标，迟到的 lane 以 `valid=0` 呈现。**交付流（`fe_dec_*`）不动**，
  故 `fe_stream_check` 的取指/交付契约不变；fill 侧仍按「同一批 lane」推进，只多一拍填充延迟。
  历史上这级曾是 `FE_CFG_FILL_IN_REG`（TIMING 档开 / PERF 档关）的 A/B 门控，2026-12-11 起
  **两档恒开**（localparam 退役）：PERF 档同样 +780 FF、fill 侧晚一拍；PERF i10 逐位不变，
  即 fill 是 D1 已交付 lane 的影子消费者，晚一拍无 CPI 代价。实测：块级 frontend 0.4 ns /
  VT=1 / blackbox **0.56 → 0.48**（53 → 49 级）；TIMING 档参考 TB 19/0/0。
  登记见 `变更记录.md` `D-FE-PIPE-01`。
- 命中旁路：`fetch_pc==entry_pc` 且 `ARMED` 时由 buffer 供 8 uop/拍，关闭 L1I data、ITLB、BTB/TAGE
  访问（手册 §7.2.3 语义）；回边在 buffer 内闭环，不查 BPU、不发 fetch 请求；`pcgen` 中 loop 选择
  优先级高于 BPU 预测。
- 填充锚点（I-07）：BPU 报 taken 时记下**回边目标**（`bpu_pred_target_i`）作为窗口起点候选，
  窗口在 `D1` 出现 `pc == 候选目标` 的 lane 时打开（目标可以落在 64 B 组中部）。同时
  `bpu_pred_pc_i` 必须是 **BPU 还原的分支 PC**（块基址 + `o_f1_off`，`openpif_f1_pred_sel`），
  供 `pcgen`/`fetch_pipe` 做"是否已越过该分支"与组内截断判定；若误用取指组 PC，组内非首块
  分支会被漏掉。窗口按 `pc+len` 逐条抓取，因此**多指令 64 B 组**（含 RVC 混合）与组中部的
  回边目标都能成体；连续性/回边条件见下条。
- 失效（任一）：`fe_fence_i_flush_i`、`trap_redirect_valid_i`、**`fe_sfence_flush_i`（映射变更）**、
  重定向目标落体外、`fe_mhint_lpe_i=0`、调试进入、展开所需信用超预留。退出：PC 离开覆盖范围后
  1 拍气泡回普通取指，不 flush 后端。
  - **映射变更必须在册（安全不变量）**：loop 体是"影子副本"，命中时不查 L1I/ITLB，一旦 VA→PA 映射
    或页权限变了，旧副本就是错的。因此 `sfence.vma`/`satp` 写必须作废体。`fetch_top` 已开
    `fe_sfence_flush_i` 端口并并入 `loop_invalidate`；该端口**不带默认值**（DC `VER-721`：SV 入端口
    默认值不可综合），由 `core_top` 与 4 个 fetch_top 级 TB 显式连接。`openpif_flush_ctrl` 已产出
    `satp_wr`/`mmu_sfence_valid`，但 core_top 尚未把"sfence 完成"送到前端，故当前显式接 `1'b0`
    （`@spec-caution` + TODO）—— 见 §13 开放项。
    接线是**启用 LPE 的硬前置**（现在 `armed=0` 不可达所以无害，一启用就会变成静默错误交付）。
  - E1 mispredict **有意不在册**：它不改变映射，且 loopbuf 有独立的 redirect 口（目标 = 体首则
    `rd_ptr` 归零并保持武装，落体外才 disarm），这是本设计避免"每次循环分支误预测都丢掉已填体"的关键。
- **LPE 是软件使能位，不是复位默认值**。手册（R2S1 §18.4.1.6 / R3S1 §19.4.1.6，p401–402）只定义
  「LPE=0 循环加速关闭 / =1 开启」，**未给复位值**；本仓 `csr.mhint` 复位 0、`loopbuf.lpe_en_i` 直接取
  `mhint[0]`，厂商 `verification/tb/vendor/crt0_hp.s:154-156` 写的 `0x6e30c` 的 bit0 也是 0（注释写 enable LPE，
  实际没开）。⇒ **默认态（LPE=0）loop 命中恒不生效**（实测 `armed=0 / hit=0` 全程）。
  - 使能它需要两件事：① 软件在启动段置位（`csrrs zero, 0x7c5, 1` 一条指令；属软件配置，不是 RTL 偏离）；
    ② **`MHINT_WMASK` 目前不包含 bit0**（`rtl/csr/pkg/openpif_csr_pkg.sv` A-206 as-built：可写位
    19/14:13/8/5/3/2），所以**今天的软件写 LPE 会被掩掉、根本不生效** —— 见 §13。
  - **性能/正确性证据按分栏记录**（2026-11-24 实测）：
    | 栏 | 构造 | 结果 |
    |---|---|---|
    | 默认态（LPE=0） | 现树 | CoreMark i1 301,076 拍、CRC `0xe714` ok |
    | 软件置位态（LPE=1） | 测量构造：`mhint_q` 复位值置 1（等价于软件写成功；WMASK 现状下软件写不进去） | **`fe_chk f1-group` 违规 @cycle 65**（现树）；**冻结基线 `ac93f05e2` 同样不收敛：`max_cycles`、`tohost=0`、retired 20.5M** |
    ⇒ **loop 供数通路自始未工作**（与本次 F3 直写改造无关）：命中后 `pc_gen` 未按体尾回边跳，退化成
    "命中 1 拍 → 顺序多取 2 组 → E1 误预测回体重来"的 3 拍环，永不完成。**使能 LPE 前必须先修通
    这条路径**（属独立 debug 项，不在 F3 直写范围内）。
- **资格判据（2026-11-24 修正）**：体内分支只在"**预测 taken 却顺序到达**"时才算路径断裂
  （`win_prev_br_nxt = ibuf_rd_ptaken[i] && !pred[4]`），不再用 `is_branch`。用 `is_branch` 时体内任何
  not-taken 条件分支都会让窗口 abort，CoreMark 内层循环永远成不了体。修正后实测（CoreMark i1，
  当前树 `71f2fcdac` + 本修正 + 探针，`wt/fe2`；LPE=0 只决定"命中是否生效"，不影响"体能否成形"）：
  窗口打开 10,400 次、**闭合 6,515 次（62.6%）**、abort 2,187 次（21.0%）、写入体 lane 116,302 条
  （`fill_valid` 30,000 拍 ⇒ 均 3.88 lane/拍）；**闭合体均长 6.68 条、最长 87 条**（RVC 混合 ⇒ 均 ~23 B）。
  ⇒ 内层循环确实能成体，体长适中（8 uop/拍读口 1 拍即可吐出整轮迭代）。
  同一树（+探针）CoreMark i1 = **301,076 拍 / CRC `0xe714` ok**。本修正与 `fe_sfence_flush_i`
  在 LPE=0 下是**惰性**改动：同一棵树加/不加本修正均为 325,219 拍（逐拍相同，已验证）。

- **开放项（I-175，2026-11-24）—— 归因更正，勿再踩**：曾把 LPE=1 下的
  `f1pc 0x20 → 0x40 → 0x80 → 0x20` 三拍模式判成"loop 命中后不按体尾回边跳"。逐拍 A/B 证明
  **LPE=0 下模式完全相同**（`armed=0 / hv0=0`）⇒ 那是 CoreMark 启动阶段**后向分支的学习瞬态**
  （BPU 尚未学到该分支），与 loop buffer 无关。真正的 I-175 故障分两层：
  1. **已修**：loop→ibuf 写口的 `ibuf_wr_valid` 误用 `loop_hit_use`（"命中即有效"）而不是握手
     `loop_wr_fire`（含 `!f1_hold`）⇒ `f1_hold` 拍也会被 ibuf 受理而 loop 读指针不前进 ⇒ 同一批
     uop 重复写入、`ftq_id` 无效 ⇒ rename 一条不收（`dec_acc_num=0`）⇒ ibuf 卡在 43/48 ⇒
     `loop_wr_fire` 永假 ⇒ F1 冻在体首（400k 拍 retired 1.35M、`tohost` 不达）。
  2. **未修**：修掉①后仍在 i1 的 cycle 15,406 触发 `fe_chk f1-group`（`exp=0x310 cur=0x340`），
     并且逐拍 trace 显示更根本的**等待环**：`any_redirect=1`（`redpc=0x8000260e`）与 `f1_hold=1`
     **同时长期成立** —— `pc_gen` 的 `any_redirect` 分支要求 `!f1_hold` 才落 PC，而
     `ftq_alloc_valid_o = f1_valid_o & (any_redirect|advance_i) & ~f1_hold_o` ⇒ 不请求 id ⇒ FTQ
     窗口不放 ⇒ 永久。FTQ 窗口放不出来又是因为 ibuf 头部不被 rename 接受。**待查方向**：loop 交付
     的 uop 的 `ftq_id` 与 rename/FTQ 的"组已见"记账是否一致（对照 I-173 的派发信用/空槽覆盖）。
- **`loop_sel` 与推进条件必须同源（已改）**：`pc_gen.loop_sel = loop_hit_i && !any_redirect && advance_i`。
  旧写法只看 `loop_hit_i`，命中序列末拍若 `advance_i` 已掉，`next_pc` 会退回 `seq_pc`（= 下一个
  64 B 组基址，例如体尾 `0x31a` 的 `seq` 是 `0x340` 而不是 `0x31c`），PC 从此丢掉 loop 推进目标。
  配套常开断言（`pc_gen` 尾部）：`loop_hit_i && advance_i ⇒ 下一拍 pc_q == loop_next_pc_i`；
  `loop_hit_i && !(advance_i && !f1_hold_o) ⇒ pc_q 不变`。
- **`fe_stream_check` 的 loop 白名单（范围有限）**：loop 命中组的后继 PC 是缓冲推进/体尾回边目标
  （可向后跳回体首），检查器无法建模 ⇒ 命中拍放行**一次**任意不连续（与既有 `loop_wr_i` 白名单
  同等处理，`allow_any` 上限 2）。**范围仅限"该拍 `f1_loop_hit_i=1` 的组"且只一次**；非命中组仍
  严格按 `prev_pc+bytes` / taken 目标比对，ibuf 写流检查不变 ⇒ 不是把检查器放空。

## 7 译码（D1/D2）
**D1 长度译码**（`openpif_dec_ilen`，`rtl/decode/openpif_dec_ilen.sv`）：6 entry（可跨 2 个 ibuf 行），
`inst[1:0]!=2'b11` 判 RVC，`len∈{2,4}`；输出 6 条 `{pc,len,inst}` 与边界 `pc[i+1]=pc[i]+len[i]`；
只做长度，不做 uop。判定结果 `ilen_o/rvc_o` 是 `uop_t.len`/`uop_t.rvc` 的**唯一来源**（`D2` 的
`openpif_dec_lane` 用 `rvc_i` 选择 RVC 展开）。ibuf/loop buffer 随条目携带的 `len` 只做交叉核对
（`len_err_o`）；取指异常 lane 的 `inst` 不可信，长度取 fetch 侧值。边界判据的合法断点只有三类：
组内预测 taken 的分支截断、跨 `ftq_id` 的组边界、异常 lane。`len_err_o`/`gap_o` 由
`openpif_decode` 的 `+ilenchk` 检查（与 ibuf 的 A1、`core_top` 的 A2 同口径），单元 TB
（`verification/tb/unit/decode`）逐项覆盖判长、脱钩上报与断链判定。

**As-built（FC-08 / SC-ILEN）：`len`/`rvc` 有意不过 IQ。** `D1` 的判定在 `D2` 落进
`uop.len`/`uop.rvc`，但二者**不随 IQ 表项/sideband 传递**：派发之后，任何架构相关的长度
用途都由 IQ 透传的**原始指令字** `inst[1:0]` 派生（`!= 2'b11` ⇔ 2 B，否则 4 B）。这是
by-design 而不是缺口，因为 `uop.inst` 保留取指原文（RVC 不展开成 32 b），长度是它的纯函数；
再传一份只会引入双源分歧——I-30/I-35 的根因正是"漏了派生 ⇒ 一律按 4 B 算"，`c.jalr`
的 ra 写 `pc+4` 会跳过 2 mod 4 的返回点。全部消费者（审计口径）：

| 消费者 | 位置 | 长度来源 |
|---|---|---|
| 分支链接值 / 顺序后继（JAL/JALR、条件分支 fall-through） | `core_top` 的 `ebr_len` → `openpif_exec_top.br_link`/`br_fall` | `issue_uop[3].inst[1:0]`（IQ BR sideband 原始指令字） |
| ROB 串行指令的 arch next-PC（中断 epc、CSR/`fence.i` 强制重取） | `openpif_rob` 的 `epc_ser_pc` | `rdw[].inst[1:0]`（ROB 原文） |
| debug `ebreak` 进入的 `dpc` | `core_top` 的 `dbg_ebreak_next_pc` | `ret_entry[].inst[1:0]` |
| `fence.i` 重取 PC | `openpif_retire` 的 `fence_i_pc_o` | 硬编码 `pc+4`（`fence.i` 无 16 b 编码，长度恒 4） |
| BPU 训练 RVC 位（只影响预测精度） | `core_top` 的 `bpu_e1_rvc` | `issue_uop[3].inst[1:0]` |
| 异常 epc / mtval | trap 入口 | epc = 指令 PC / ROB 推出的 next-PC；mtval = `inst` 原文（与长度无关） |

`core_top` 尾部常开断言 `SC-ILEN (a)–(d)` 钉住这条契约：派发口 `uop.len` 与 `inst[1:0]`
派生一致、发射口 `ebr_len` 与 sideband `inst` 派生一致、退休口 JAL/JALR/`c.jalr` 的 ra
= `pc+2/4`、相邻提交项的程序序 PC 差 = 派生长度。定向用例 `bpu_recovery` 第 5 段用
`c.jalr`（调用点 4 B 对齐、返回点 2 mod 4）同时判 `a4` 与 `ra - 调用点 == 2`。

**D2 uop 生成**：6 条并行，`fu` 按 `interface.md` §4 的 11 类编码；I/S/B/U/J 与 RVC 的 CI/CJ/CB 立即数
统一组合生成写入 `imm[63:0]`，分支偏移符号扩展 64 bit，`pc` 用半字地址。多 uop：AMO（`uop_cnt=2`）、
双精度 store（2）、向量按 `LMUL` 拆分（M4 门控），在 `D2` 完成并占用 ibuf 预留信用。
RVC 先由 `dec_rvc` 展开成规范 32 bit，`dec32(work_inst)` 给出语义；**`uop.is_fp`（LOAD-FP/
STORE-FP 判型）必须取展开后的 `work_inst[6:0]`（07/27），不能用 `inst_i[6:0]`**——`c.fld/c.fsd`
在原文里是 16 bit 编码，按原文判会把它们当整数访存（I-66：c.fld 写 int PRF、c.fsd 从 int PRF
取数据）。`uop.inst` 仍保留 16 bit 原文供 trap 日志/反汇编使用，因此下游（rename 的源域、
IQ 的唤醒域）一律用 `is_fp`/`is_store` 判域，不得再按 `inst[6:0]` 反推。
非法指令（`exc_valid=1, exc_cause=2`）：未知 opcode、保留 `funct3/funct7`、RVC 保留编码、
`misa` 未置位的扩展、非法 `rd` 组合、不存在的 CSR 地址；CSR 权限由 `csr` 在 `W1`
判定。`serializing` 在此标注（`fence`/`fence.i`/`sfence.vma`/`SYNC`/CSR 读）。
其中 **custom-1（opcode `0x2B`，R3S1 §3.2.7 的 CPX0–CPX10 固定空间）是显式保留非法**：
本核未实现任何 CPX 语义（无 `cop_index` 消费者/无协处理器握手），`openpif_decode_pkg`
用 `7'h2b` 显式分支对整空间给 `legal=0`（不落 `default`），`exc_tval` = 原始 32 bit
编码、选择子复位为 `FU_NOP`；`MXSTATUS.CUSTISAEE/COPINSTEE` 门控不放行。未来落地 CPX
须先在 `spec/ip/isa.md` §2.13 增补语义与判据（见 IC-06）。

**宏融合：未实现（不构成 RTL 接口）**。§13 接口变更请求 1（`uop_t` 增 `fused_pc`/`fused_len`）
未批准前不得实现——融合后 ROB 需要两条 PC 才能精确退休与定位异常，缺字段时合并会丢失第二条
指令的异常 PC。因此 RTL 中**没有** `dec_fusion` 字段/模块，`uop_cnt` 也不因融合改写；下表仅为
设计留存（将来批准 §13-1 后按此实现，收益对比用 `FE_FUSION` 类参数门控）：

| 组合 | 约束 |
|---|---|
| `LUI+ADDI`、`AUIPC+ADDI` | 第一条 `rd` 仅被第二条使用 |
| `AUIPC+LD/SD/LW/SW`、`AUIPC+JALR` | 第二条 `rs1` 等于第一条 `rd`；JALR 走 RAS 且 `rd` 链一致 |
| `C.MV+C.JR` | 间接跳转同类合并 |

两条须同拍进 `D2`、相邻、第一条非异常、第二条不产生异常、不跨 RVC 拼接点。将来实现时融合后
`uop_cnt=1`、`inst` 存第一条编码，第二条 PC/长度记入 `fused_pc/fused_len`（新增字段，见 §13-1）。
设计里不使用 `OPENPIF_FE_FUSION` 参数——现状就是「不融合」，开关只在批准 §13-1 后随实现一起引入。

## 8 FSM 与重定向

| 状态 | 含义 | 转移 |
|---|---|---|
| `ST_RUN` | 正常取指，`F1` 每拍发请求 | hit→`ST_RUN`；way 错→`ST_WAY_REPLAY`；miss→`ST_MISS`；ibuf 满→`ST_DRAIN`；redirect→`ST_REDIRECT` |
| `ST_WAY_REPLAY` | 全组比较，重放 `F2` | 命中→`ST_RUN`；不中→`ST_MISS` |
| `ST_MISS` / `ST_REFILL` | 行缺失登记 MSHR / 单拍 512 bit 回填 | refill 首拍→`ST_REFILL`；`last`→`ST_RUN` |
| `ST_DRAIN` | ibuf 满，`F1/F2` 停 | ibuf 可写→`ST_RUN`；redirect→`ST_REDIRECT` |
| `ST_REDIRECT` | 单拍清 FTQ/拼接寄存器并装新 PC | 无条件→`ST_RUN` |
| `ST_IDLE` | 调试 halt / 复位 | `resume`→`ST_RUN` |

重定向时序（`E1` 末产生，`E1/F1` 边界寄存）：

1. 下一拍 `F1`：`pcgen` 选目标；`ftq` 按**重定向组的 id** 作废 `[X, tail)`（`X` = 分支/改道
   所属组，目标组复用 `X` 重新取指；只有 `trap`/`fence.i` 才整窗清空，见 §9.2）；`ibuf`/`stitch`/`f4` 全清；`dec` 输出无效；
   同拍 `fe_bpu_redirect_o` + `fe_bpu_redirect_br_id_o` 送 BPU 恢复 checkpoint
   （`interface.md` §5 顺序）。`br_id` 只在 `E1` mispredict（`fe_redirect_valid_i`）拍
   携带真实 checkpoint；`trap`/中断/`mret`/`sret` 的 trap 重定向**不带**分支
   checkpoint（`br_id=0`），BPU 侧改由 `i_trap_flush` 清历史（`system.md` §10、
   `bpu.md` §7）。
2. `F1`–`I2` 共 10 级重填（`F1`/`F2`/`F3`/`F4`/`D1`/`D2`/`R1`/`R2`/`I1`/`I2`），第一条正确指令在
   重定向拍后第 11 个时钟边界进 `E1`，丢失拍数 = 10 = `MISPREDICT_PENALTY`
   （`architecture.md` §3：前端 4 级 `F1..F4`）。
3. `W1` trap 同构，但由 rename/ROB 负责清后端，前端只全清 + 装新 PC。`fence.i` 有两条并行通路：
   (a) **flush 广播**（`flush_ctrl` 的 `SRC_FENCEI`，kind=10，pc=`fence_pc+4`，I-83）：squash
   已取到/已重命名的年轻指令（含 fence 之后那条被 patch 的指令 —— 它可能在 patch 生效前就被取进
   ibuf/rename），并由 `pc_gen` 从 `fence_pc+4` 重取；
   (b) **单拍副作用脉冲** `fe_fence_i_flush_i`：清 ibuf、loop buffer、FTQ，**并启动 L1I tag 清扫**
   （§3.1，+1024 拍停取指）。同 `ftq_id` 请求丢弃，`l1i_req` 不撤销（L2 侧幂等）。清扫前已发出的
   refill 若在清扫期间或清扫后（新请求被接收前）到达，会被 epoch 闸门**丢弃**，不会把旧行写回
   tag（I-61）。L1D 侧由 LSU 在 `fence_done` 之前把脏行写回并排空，因此 L1I 重填读到的是新指令。
   清扫期间被 flush 采进 F2 的目标组由 §3.1 的 F2 冻结保护（不丢组、不用半个 tag 字判命中）。

## 9 流水时序

| 级 | 组合工作 | 寄存器边界 | 预算 |
|---|---|---|---|
| `F1` | PC 6 选 1、FTQ 分配、uBTB/BTB 索引、TAGE 索引生成 | `fetch_pc_q`、`ftq_id_q`、`way_pred_q` | 500 ps |
| `F2` | ITLB 比较、tag 双组比较、路选择、TAGE bank 读 | `f2_hit_q`、`f2_pa_q`、`f2_tage_q` | 500 ps |
| `F3` | 4×16 B bank data 读（512 bit）、TAGE 比较/选择、预测改道 | `f3_data_q[512]`、`f3_dir_q` | 500 ps |
| `F4` | 64 B 对齐、跨 bank/RVC 拼接、预译码、ibuf 写 | ibuf 写指针、`stitch_q` | 500 ps |
| `D1` | 6 entry 聚合、长度译码、边界 | `d1_inst_q[6]` | 500 ps |
| `D2` | 译码表、立即数、融合、非法检测、`uop_t` | `dec_uop_q[6]` | 500 ps |

| 事件 | 拍数 | 说明 |
|---|---|---|
| L1I hit → ibuf 可写 / `D2` 可见 | 4 / +2 | `F1`→`F2`→`F3`→`F4`（ibuf 空时）；`D1`+`D2`。**直写径 3 拍**（§9.3） |
| mispredict 重填 | 10 | §8，`MISPREDICT_PENALTY` |
| way 预测错重放 | 1 | 不 flush |
| ITLB miss（jTLB 命中） | +3 | 手册 §6.2.2 |
| L1I miss（L2 hit） | +10~14 | `architecture.md` §3 |
| `fence.i` 的 L1I tag 清扫 | +1024，其后首组必 miss | §3.1：1 lane/拍 × 128 set × 8 way；清扫期间 F1 停取指 |
| 页跨界取指 | +1 | 第二半 fetch + 拼接 |

预算登记（I-60）：上表各级已逐模块落在 `spec/design/timing_budget.json`——`openpif_f1_pred_sel`（F1，320 ps / 10 级，随 `openpif_fastjump` 同路径）、`openpif_decode` 与 `openpif_dec_lane`（D1+D2 单拍合并，按 500 ps 覆盖；若 DC 超出则按 §7 拆 `dec_uop_q` 寄存器，不抬预算）。

### 9.1 F3 精预测快照的对齐契约（I-52 / I-57）

`openpif_bpu_top.o_f3_*` 恒描述"**两拍前 `i_f1` 上的那个组**"（`snap_vld_f3_q`=`i_f1_valid` 两级延迟、
`o_f3_meta.line`=`f3_blk_pc_q`）。`fetch_pipe` 的 F3 组是"上一拍 F2 里的组"，所以两边的对应关系只由
**组在 F2 停了几拍**决定：

| F2 停留 | 该组自己的快照落在哪一拍 | 采信路径 |
|---|---|---|
| 0 拍（F1→F2→F3 流式） | F3 定案拍 | 直采（`f3_pred_pc_i` 与 F3 组同行） |
| ≥1 拍（tag 扫描 / ITLB / ICACHE / F4·ibuf 反压） | **F2 里停留的第一拍**（之后快照就换成后继组的读） | 窗口锁存：`f2_pred_lat` → `f2_pred_{sel,pc,tgt}_q` → 随组进 F3（`f3_snap_*_q`） |

窗口锁存的前提是"快照描述的组 = 上一拍留在 F2 的那一组"（`f2_hold_c` 的寄存值），因此不需要 seq/pc
比对；每组只消费一次窗口（`f2_pred_win_q`），换组/改道/flush 即清，避免把后继组的 taken 分支错挂到本组。
定向 TB：`verification/tb/unit/frontend/tb_f3_snap.sv`（S1 反压后仍截断+改道、S2 无分支不错挂、S3 背靠背两次改道；
关掉锁存时 9 条判据全部失败）。

**实测口径（2026-11-20，selftest_loop 200 轮，`+qy_dbg_i25`）**：

| 变体 | f3_align | mispredicts | meta_upd | retired/cycles |
|---|---|---|---|---|
| 修前（无锁存） | `ok=341 pcmis=550` | 140 | 683 | 1007 / 1217 |
| I-57a（窗口锁存，本仓） | `ok=341 pcmis=550`（零差异） | 140 | 683 | 1007 / 1217 |
| I-57a + I-57b（索引流跟随 F2） | `ok=480 pcmis=411` | 140 | 1152 | 1007 / 1217 |

三点必须记住，否则下一轮会误判：

1. **I-57a 在本 ELF 上零差异**：该程序的 taken 分支组（`0x8000_0008`）每次都是流式通过 F2，从未停顿；
   停放的组（`0x8000_0080` / `0xc0`，各 140/136 拍）是无分支的错误路径行。所以 pcmis 不是它造成的，
   也不是它能消除的——它是"分支组真被 F2 卡住"时的防御性修复。
2. **pcmis 的 550 拍本身不直接造成误预测**：本 ELF 的 140 次误预测来自 TAGE 学不会（GHR 预测侧插入
   使索引/标签逐轮漂移，provider 在 T0/T4 之间交替、计数器反复从 0 起），与快照对齐无关，属另一条账。
3. 应用 I-57b（`core_top` 4 处 hunk，见 `temp/i57/core_idxhold.patch`）后 `pcmis` 的构成被拆干净了
   （逐拍探针 `temp/i57/probe_abx.log`）：**411 拍全部是"F3 停住不动"**（`f3_pc_q`/`f3_seq_q` 与上一拍
   完全相同 ⇒ F3 被 F4/ibuf 反压占着，而索引流已经跟着 F2 换到下一组），**F3 入组拍 0 拍不匹配**。
   修前是 `550 = 411（F3 停住）+ 139（入组拍拿不到自己的快照）`，I-57b 正好消掉那 139 拍。残余的 411 拍
   在 BPU 没有停顿输入时结构性不可消（`fetch_pipe` 侧无法让 BPU 的 F3 输出跟随一个更老的组），且此时
   本组定案早已在入组拍锁存（`f3_lat_q`），不影响正确性。

4. **`pcmis` 是观测口径，不是"丢掉的预测"（2026-11-24 复核：改归属只搬计数，方案已整体删除）**。
   CoreMark i1 上把判据从"只认 F2 停顿后窗口的第一拍"换成"`o_f3_*` 组基址 == F2 组基址即认领"
   （任意一拍、更严判据）后：`snaplat` 8,919 次生效，`f3_align` `ok 107,682→107,853`（+171）、
   `pcmis 15,972→16,645`（**变大**，因为被认领的拍仍计入 `pcmis` 的 else-if 分支），
   **误预测 14,353→14,374、`retired/cycles` 329,194→329,442（−0.08%，净负）**。
   ⇒ `pcmis` 计的是"该拍 BPU 的 F3 输出不属于 F3 里的组"，其中绝大多数是 §9.1 第 3 点的
   "F3 停住不动"，本组的定案早已锁存（`f3_lat_q`）或本就无 taken 分支；把它当"丢掉的定案"去修，
   只会换来计数的搬家。**再优化 pcmis 之前先证明 `ok` 增加能带来拍数下降**（本轮证明不了）。

### 9.2 重定向对 FTQ 组的作废边界（I-58）
作废集合恒为 **`[redir_id, tail)`**：`redir_id` 及其后分配的全部年轻组失效，比重定向组更老的组
**计数不动**（含分支所在组的存活前缀）。`openpif_ftq` 直接按 `redir_id_i` 实现，
rename 的组回收账（`ftq_cnt_q` / `ftq_seen_q`）必须与它同边界，否则会提前归还仍在 ibuf 里的组。

rename 侧两个集合**故意不同宽**（I-85）：

| 集合 | 成员 | 理由 |
|---|---|---|
| 计数截断 | 窗口内 `[redir_id, tail)`（定位失败 ⇒ 整窗） | 只有这些组派发过的 uop 全被 ROB 截断；更老的组 `keep >= cnt`，本来就不受影响 |
| `seen` 置位 | 窗口内**所有**未派发组 | 回收活性：`ftq_ready` 要求 `seen`，一个"比重定向组更老、却一条 uop 都没派发过"的组（CoreMark i10：满窗 `head=7`、`seen[7]=0`）若不被置位就永不归还 ⇒ 满窗 ⇒ `alloc_ready=0` ⇒ 取指冻结（retired 卡 1125） |

各重定向来源的边界：

| 重定向来源 | `redir_id` 从哪来 | 作废边界 |
|---|---|---|
| F3 精预测改道（I-52） | `fetch_pipe.f3_redirect_ftq_id_o`（F2 组的 id） | `openpif_ftq` 内部 + `core_top.ftq_kill_mask`，同拍 |
| `E1` mispredict | exec 只给 `br_id`/ROB tag（无 `ftq_id`），rename **本地重建**：`flush_tag` 落在哪个已派发组的 tag 区间里（组首 tag = 该组首个派发 uop 的 tag，取"组首不年轻于 `flush_tag` 的最年轻组"） | `rename_top` 对 `[redir_id, tail)` 置 `seen` 并把计数截到 `flush_tag`（含分支自身）；更老的组不动 |
| `trap` / 中断 / `fence.i` / 串行同步 | — | 整窗清空（`flush_all_i` / `flush_full_fire`） |

三条硬性约束：

1. **只改 FTQ 寄存窗口 `[head, head+count)` 内的组**。重定向当拍 `pc_gen` 为目标组分配的新 id
   （= 旧 `tail`）还不在这份寄存状态里；若把它一起置 `seen`，它一成为 `head` 就会被当作
   "已关闭 + 计数 0" 归还，而它的 uop 还在 ibuf —— 即归还在飞的组（早期实现正是如此）。
2. 重定向组自身的存活计数包含 `flush_tag`（ROB 部分截断保留 `tag <= flush_tag`，见
   `openpif_rob.flush_apply`），故组首恰好等于 `flush_tag` 时仍有 1 条存活。
3. 定位失败（窗口内没有任何组计数非 0，无法确定边界）时退回保守策略：**计数**按整窗截断、
   `seen` 按窗口内全部未派发组置位。窗口外的 id 在任何策略下都不写。
4. **回收活性断言**：满窗 8/8 + ROB 空 + 本拍无译码输入（ibuf 空）连续 16 拍仍无归还脉冲
   （`rename_top` 的 `FTQ_LIVE_N`）⇒ `$error`。这条把"账目泄漏导致取指静默冻结"从跑几百万
   拍后的挂死，压成冒烟阶段 1 秒内的显式报错。

定向 TB：`verification/tb/unit/frontend/tb_ftq_kill.sv`（FTQ 侧：中间 id / 环形回绕 / stale / `flush_all`
四类边界）与 `verification/tb/unit/rename/tb_openpif_rename_top.sv` 的 F5/F6 用例（rename 侧：prefix 计数
不变、作废组按 head 序归还、新分配的在飞组不得被提前归还；F6 = 窗口内幽灵组必须被置 `seen`
并在轮到时归还）。两个方向的变异各自失败：把 `seen` 改回"整窗（含窗口外）"→ F5/F6 共 7 条
判据失败；把 `seen` 收窄成"仅作废集合"（da27efb7e）→ F6 共 6 条判据失败。

### 9.3 F3→ibuf 直写通路（refill 少一拍，2026-11-24）

**问题**：`F1` 发地址 → `F2` tag/ITLB 比较 → `F3` 对齐 → `F4` 寄存器 → **下一拍**写 ibuf，共 4 拍才让
ibuf 拿到重定向/flush 之后的第一个组。核心靠"前端预取深度"掩盖，但重定向后流水是空的，这 4 拍是
纯暴露延迟。CoreMark i1 逐拍探针：`ibuf_empty=35.6%` 拍，其中 **27.7% 是"ibuf 空但已有组在
F2/F3/F4 里飞"** —— 延迟型空泡，不是带宽型（同口径下 `f2id=3.258 条/拍` 远超后端 1.09 的消耗）。

**做法**：`openpif_fetch_pipe` 新增直写通路 —— 当 `F4` 为空、本拍对齐结果自成一组、且 ibuf 有余量时，
把 `w_*`（对齐扫描的组合输出）**直接**打到 ibuf 写口，不经过 `F4` 寄存器：

```text
f4_bypass = F4_BYPASS_EN && !flush_i && !f4_valid_q && f4_load_ok &&
            ibuf_room_any_i && !loop_armed_i && al_valid && !al_fault &&
            (w_cnt != 0) && !w_more && !w_stitch_valid;
al_consume = f4_ld || f4_bypass;   // 记账（组后半/拼接/组完成/F3 清理）两条路共用
```

- `F4_BYPASS_EN` 在 `openpif_fetch_pipe` 里**默认 0**，由唯一真实实例 `openpif_fetch_top` 打开：
  6 个"直接实例化 `fetch_pipe`、判据就是哪一拍出哪个 ibuf 写"的定向 TB 因此保持原拍序。
- 稳态**逐拍不变**：稳态 `F4` 每拍都被直通装载占着（`!f4_valid_q` 不成立），只有重定向/排空后
  才有直写。`ibuf_wr_valid_o = (f4_valid_q || f4_bypass) && !flush_i`，`f4_ld` 必须加 `!f4_bypass`
  —— 否则同一组既直写又装 F4，下一拍再写一次（实测该组交付两次，`fe_stream_check` 在 cyc 1485 报
  `uop-stream` 反向跳）。
- 排除项：fault 组（异常侧带由 `f4_*_q` 出，每组一拍脉冲）、组后半（`w_more`）、行尾拼接
  （`w_stitch_valid`，要写 `stitch_q`）、loop 武装期（`loop_armed`，写口互斥，见下）。

**`rx_ready_any` 上界口径（打破组合环的关键）**：直写让 `ibuf_wr_cnt_i` 组合依赖 F3 对齐扫描的输出，
而 ibuf 的精确 `wr_ready_o` 又依赖 `wr_cnt_i`/`wr_uops`，两者一接上就成环：
`wr_cnt → wr_ready → f3_ready/f4_ld → f1_ready → ftq_alloc_fire → bpu_f1_valid → uBTB → o_f3_* →
f3_sel → 对齐扫描 → wr_cnt`。做法是给 ibuf 加一个**与条数无关**的口：

| 信号 | 定义 | 用途 |
|---|---|---|
| `ibuf.wr_ready_any_o` | `!flush && space >= IBUF_WR_PORTS(12) && credit_free >= 2*IBUF_WR_PORTS(24)` | 直写受理判定（最坏情况上界，必真于精确判据）；loop 写口受理判定 |
| `fetch_pipe.ibuf_rdy_f4` | `F4_BYPASS_EN ? ibuf_room_any_i : ibuf_wr_ready_i` | 替代 `f3_ready`/`f4_ld` 里的"F4 会被收走"项 |
| `fetch_pipe.ibuf_wr_reg_valid_o` | `f4_valid_q && !flush_i`（只含 F4 寄存器） | `fetch_top.loop_wr_fire` 的 pipe 优先项 |

三条不变量（改这里必须先读）：① **精确** `wr_ready_o` 仍只用真实条数算，写口的握手/尾指针与旧实现
完全一致；② 直写拍必然被受理（`space>=12>=cnt`、`credit>=24>=Σuop`），所以两条判据不会打架；
③ `fetch_top.loop_wr_fire` 用寄存器版 `pipe_wr_reg_valid`：直写要求 `!loop_armed_i`，而 loop 写要求
`loop_arm_hit`（⇒ `loop_armed`），二者**永不同拍**成立，故与旧 `!pipe_wr_valid` 逐拍等价；同时剪掉
`pipe_wr_valid → loop_wr_fire → f1_can_accept` 这条回边。

**实测（CoreMark，`wt/fe`，`rtl_fingerprint=7668a4aa…`）**：

| 配置 | i1 拍数 | i10 拍数 | Score/MHz | CRC |
|---|---|---|---|---|
| 冻结基线 `ac93f05e2` | 329,194 | 2,744,549 | 3.6436 | `0xfcaf` |
| 直写 + 上界解耦 | **325,219（−1.21%）** | **2,661,998（−3.01%）** | **3.7566** | `0xfcaf` |

回归：frontend 18 TB 全 PASS、`rtl_lint.sh` 12 warning（与基线逐条相同，无 UNOPTFLAT）、official
`--local` 17/1/0/1（唯一 FAIL 为既有 `didt_wfi_novec`）。
**时序风险（必须由综合侧确认）**：直写把"对齐扫描 + 预译码"延伸到 ibuf 阵列写口 D 端（原终点是 F4
寄存器）。若不收敛，`F4_BYPASS_EN=0` 可一拍回退，其余改动在该开关下逐拍等价于旧实现。

## 10 反压与 stall 分类
反压链：`R1` 不收→`D2` 停→`D1` 停→ibuf 读停→ibuf 满→`F4/F3/F2/F1` 停→`fe_fetch_stall_o=1`。ibuf 受
entry（48）与 uop 信用（72）双重约束，`wr_ready_o` 为两者之与。

**保守化（2026-11-24，§9.3 直写的代价）**：`F3`→`F4` 装载与 `F2`→`F3` 提交用的"F4 里的旧组会被收走"
判据从**精确** `ibuf.wr_ready_o` 换成**与条数无关**的上界 `ibuf.wr_ready_any_o`
（`space >= 12 && credit_free >= 24`），即反压链在 ibuf 只剩 **0..11** 个空位时就提前一拍停 `F4/F3/F2/F1`。
口径上界必真（F4 里的组最多 12 条 / 24 uop），**不会**让不该写的组被受理；代价只是 ibuf 快满时前端多停
一拍。本用例前端有 3× 余量（`ibuf_empty 35.6%` 拍、`IBUF_FULL` 归因约 11% 拍），实测对拍数无影响；
真正的 `wr_ready_o` 仍按真实条数算，写口握手与 `tail` 推进与旧实现逐位一致。

| 码 | 名称 | 触发 |
|---|---|---|
| 0 | `NONE` | 正常推进 |
| 1 | `IBUF_FULL` | entry 或 uop 信用不足 |
| 2 | `ICACHE_MISS` | 当前行 miss 等 refill |
| 3 | `ITLB_MISS` | 翻译未回 |
| 4 | `WAY_REPLAY` | 路预测错，全组比较 |
| 5 | `PAGE_CROSS` | 跨页指令等第二半 |
| 6 | `REDIRECT` | 重定向清空拍 |
| 7 | `DEC_BACKPRESS` | `D2`/`R1` 反压 |
| 8 | `FETCH_FAULT` | fetch group 带 fault，等 `D2` 吸收；9–15 保留 |

## 11 异常与 PMU

| 来源 | 字段 | 值 |
|---|---|---|
| ITLB fault（`F2`） | `exc_{valid,cause,tval}` | 1=取指访问错误，12=取指页错误；`tval`=指令 VA |
| `D2` 非法指令 / 页跨界第二半 fault | `exc_valid=1, exc_cause=2`；`exc_pc`=指令首地址 | `exc_tval`=指令编码；跨界时整条指令一个异常，`tval`=首地址 |

parity 错不产生异常：该 way 置无效、按 miss 重取，经 `fe_cer_*`/MCER 上报。

异常随 `uop_t` 进 `R1`，在 `W1` 按 `interface.md` §5 提交；前端不自行 flush。

| ID | PMU 事件 | 语义 | `evt_pulse` 位（`pmu_evt_pkg`） |
|---|---|---|---|
| 0 / 1 | `FE_F2ID` / `FE_ICACHE_MISS` | 每拍交付 uop 数（4 bit 累加，值域 0..6）/ demand miss 行数 | 0（值口径，`pmu_fe_f2id_o` 单列）/ `0x38` |
| 2 / 3 | `FE_ITLB_MISS` / `FE_WAY_MISPRED` | ITLB miss 次数 / 路预测错且命中其它 way | `0x39` / `0x3A` |
| 4 / 5 | `FE_IBUF_FULL` / `FE_LOOP_HIT` | 反压拍数 / loop buffer 命中拍数 | `0x2B`（stall 码 1 的停拍）/ `0x3B` |
| 6 / 7 | `FE_RVC_STITCH` / `FE_PAGE_CROSS` | 跨 16 B/32 B 边界拼接次数 / 跨页取指次数 | `0x3C` / `0x3D` |
| 8 / 9 | `FE_PARITY_ERR` / `FE_REDIRECT` | parity 错误次数 / 前端重定向次数 | 由 `fe_cer_*` 上报 MCER/SCER（未进 `evt_pulse`）/ `0x3E` |
| 10 / 11 | `FE_DEC_BLOCK` / `FE_FETCH_FAULT` | `DEC_BACKPRESS` 拍数 / 取指异常 group 数 | `0x31`（stall 码 7 的停拍）/ 保留 |

`pmu_fe_evt_{valid,id}_o` 由 `openpif_core_top` 直连 `openpif_pmu_evt`，按上表译成
`evt_pulse` 的扩展位（0x38..0x3E，`openpif_pmu_evt_pkg` 的 `PE_FE_*`；I-06）。
每个 ID 有独立位：0x02/0x03（脉冲口径）与 0x2B..0x32（stall 码拍数）保持原义，
FE 流给的是"取指流水停因编码"的拍数，两者可以同时选来对比（不会互相污染）。

`f2id` 单列前端结构指标，目标 ≥1.5（`architecture.md` §6）。
实测（2026-11-24，HEAD `573566c3e`，CoreMark hp10）：`f2id ≈ 1.06`
（`(retired 2,992,051 + 被 kill 解析 33,877)/2,850,211`，等价于 IPC 1.0498 的倒数上界），
**未达 1.5 目标**；同次运行 `iq_empty=587,205` 拍（20.6%）、`fetch_stall=298,522` 拍（10.5%）。
数据源 `reports/experiment/openpif-perf-20261124.md` §3.2。

## 12 单元 TB 计划（`verification/testcases/unit/frontend/`）
| TB | 场景 | 判据 |
|---|---|---|
| `tb_ibuf_full.sv` | 灌满 48 entry / 72 uop | `wr_ready_o=0` 时无丢包/重复；`stall=1`；恢复后 PC 连续 |
| `tb_rvc_straddle.sv` | 32 bit 指令起始于 0xE / 跨 16 B bank | 拼接正确、`pc/len` 对齐、`FE_RVC_STITCH` 计数 |
| `tb_wide_group.sv` | 24 条 RVC 占满 64 B 组 | 分 2 拍交付、`inst_cnt ≤ 12`、无丢指令 |
| `tb_page_cross.sv` | 0xFFE 处 32 bit 指令 | 两次 ITLB 查、PA 不连续仍正确；第二半 fault 时 `exc_pc/tval` 为首地址 |
| `tb_alias_bit.sv` | VA[12]≠PA[12] 映射 | 兄弟组命中；回填后同 PA 仅 1 份；`fence.i` 两拍失效 |
| `tb_way_mispred.sv` | 强制错误 way_pred | 1 拍重放、无 flush、数据正确、计数（实现并入 `verification/tb/unit/frontend/tb_icache_miss.sv` T2/T6/T7） |
| `tb_icache_miss.sv` | 强制 miss + 512 bit refill；way predictor 回训/回绕 | MSHR 分配/释放；refill 期间 ibuf 继续供数；命中后表项即新起点（重放计数归零）、错误预测回绕仍命中且不发新请求 |
| `tb_fence_inval.sv` | 自修改代码：改 backing store → `fence.i` → 重取；清扫前在飞的旧 fill（两个到达窗口）；背靠背 `fence.i` | 重取必 miss 且返回新内容；旧 fill 被丢弃（不复活旧行）；`busy` 恰 1024 拍、1024 个写脉冲、`{way,set}` 0→1023 全写一次；清扫期间无 ibuf 写/无 F1 接收；set 127 行同样失效 |
| `tb_loopbuf_hit.sv` | 128 uop 循环（占满 512 B 体） | 命中后无 L1I/BPU 访问、回边闭环；`fence.i`/trap 立即失效 |
| `tb_redirect_penalty.sv` | `E1` 注入 mispredict | 计数 10 拍；`ftq` 清空；无陈旧 uop 进 `R1` |
| `tb_f3_snap.sv` | F4/ibuf 反压使含 taken 分支的组在 F2 停留 ≥2 拍（BPU 模型按"F1 索引打两拍"，与 `bpu_top` 同构） | 该组仍按 F3 定案截断 + 改道、分支条目带 ptaken/ptarget；无分支组不错挂后继组的预测；背靠背两次改道目标按程序序（§9.1，I-57） |
| `tb_decode_illegal.sv` | 保留编码 / `misa` 关扩展 / Zcb-Zbb 可选扩展的反例 | `exc_cause=2`、`exc_tval`=指令、CSR 权限不在前端判；可选扩展关闭时按非法指令上报（融合未实现，见 §7） |

关键断言（SVA 随模块顶层交付）：

1. `dec_valid_o` 置位且 `dec_ready_i=0` 期间保持不变；`pmu_fe_f2id_o<=6` 且等于 `dec_valid_o` 的 popcount。
2. ibuf 入水与出水 uop 数之差恒等于当前占用（无泄漏/重复）。
3. `fe_mhint_iwpe_i=1` 时每拍 data 读使能最多 1 个 way、data 读覆盖该 way 全部 4 个 bank；parity 错当拍必 `rd_hit_o=0` 且 `fe_cer_valid_o=1`。
4. `fe_redirect_valid_i` 后一拍 ibuf 占用为 0、`ftq` 无有效项；`itlb_req_valid_o` 在 `itlb_req_ready_i=0` 时不得回撤。

## 13 未决项与接口变更请求
| 未决项 | 状态 | 处置 |
|---|---|---|
| `MHINT.LPE/IWPE/IPLD` 的 CSR 归属 | 待 system 确认 | 前端只收 3 个 1 bit 输入，缺省 0 |
| **`mhint[0]`(LPE) 软件写入不生效**：`MHINT_WMASK`（A-206 as-built）不含 bit0 ⇒ 厂商/我们的启动代码写 `mhint` 都置不起 LPE，loop buffer 架构上不可达 | **待裁决**（2026-11-24） | 两个选项：① 把 bit0 并入 `MHINT_WMASK`（1 行 RTL + 改 A-206 假设），再由启动代码 `csrrs zero,0x7c5,1` 置位；② 承认 LPE 不实现，考虑删除 loopbuf（`armed=0` 的 303 行 + fetch_top 影子填充）。**先看 §6 的实测体形状（5,400 次闭合 / 均长 7.08 条）与 LPE=1 分栏数字再定** |
| **`sfence.vma` 未送到前端**：`fetch_top.fe_sfence_flush_i` 已开（默认 0）、`flush_ctrl` 已产出 `satp_wr`/`mmu_sfence_valid`，但 core_top 无接线；`mmu_sfence_done` 目前只进 unused 观测束 | 接线待 core_top owner | 与 LPE 一起做：不接线而启用 LPE = 映射变更后仍交付旧副本（静默错误） |
| loop buffer 收益（128 uop / 512 B vs OpenPif 的 32 B）；8-way 与 2-way 面积/命中差 | 待实测 / INFERRED | M2 看 `FE_LOOP_HIT`，<2% 则关闭；综合后回填，不改 `architecture.md` |
| parity 注入（`MEICR`）验证；融合收益；页跨界频率 | 未排期 / UNKNOWN | 注入放 M3；融合收益在 §13-1 批准后按 §7 的留存表实现再对比；跨页看 `FE_PAGE_CROSS` |
| 64 B/拍 4 bank SRAM 与 12 写口 ibuf 的时序/面积 | INFERRED 可行 | DC 早期复核 `l1i_array` 与 `ibuf`；不满足则 ibuf 拆 2 段（12 写口 → 2×6） |

接口变更请求（按 `interface.md` §7 流程批准前不实现）：

1. `uop_t` 新增 `fused_pc`(`VA_W`) 与 `fused_len`(1)：融合后 ROB 需两条 PC 才能精确退休与定位异常。
   未批准前前端不实现融合（RTL 中不存在 `dec_fusion` 字段/模块，见 §2、§7）；批准后随实现一起
   引入 `FE_FUSION` 类参数做 A/B。
2. 新增 `fe_cer_{valid,type,way,index}`：`interface.md` §3 的 `csr` 行没有缓存错误通道，
   MCER/SCER 需要 `{type,way,index}`（手册 §7.7.1）。
3. `FTQ_ENTRIES=8`、`ftq_id` 3 bit 显式化（§3 只要求 `pcgen` 输出 `ftq id`）；同时确认
   `rtl/mmu/` 的 ITLB 端口签名为 §2 的 `itlb_req_*`/`itlb_resp_{ppn,perm,fault,attr}`；
   ibuf 语义定为“1 entry = 1 条指令”（与 48 entry / 72 uop 自洽），若 rename 侧按 uop 记账需同步明确。
4. **已关闭（2026-11-18，决策 8 落地）**：取指宽度与入 buffer 条数已定案——`architecture.md` §3/§4 为
   「64 B/cycle（4×16 B bank）」与「12 条/拍入 buffer」，`interface.md` §2 登记 `FETCH_W=64`、
   `FETCH_INST=12`；本文件与 `bpu.md` 均按 64 B/拍（4×16 B 块）编写，原「2×16 B bank、8 条/拍」结论作废。
