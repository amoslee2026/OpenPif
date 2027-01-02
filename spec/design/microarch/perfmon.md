---
title: "集中式性能监控 openpif_perfmon（SIM-only）"
type: composite
purpose: spec
status: draft
version: "1.0.0"
created: "2026-11-25"
audience: both
direction: output
tags: [perf, monitor, sim-only, assertion, microarch]
related_docs:
  - frontend.md
  - backend.md
  - rename_dispatch.md
  - memory.md
  - ../architecture.md
section_meta: []
---

# 集中式性能监控 `openpif_perfmon`

**快速导航**

| 意图 | 章节 |
|---|---|
| 只想知道怎么打开、看哪一行 | §1.1 开启方式 |
| 查某个计数器到底算什么 | §2 计数器口径 |
| 断言为什么有的用 `<=`/`>=` 而不是 `==` | §3.1 |
| 与 `+wh2/+fe3/+lu/[pmu]` 的逐项差值 | §4.3 交叉验证 |
| 读数字时要注意的口径陷阱 | §4.2 已知口径差 / 局限 |

把原先散在 TB 里各打各的观测量（`+wh2` 停顿分解、`+fe3`/`+fe3b` 前端 refill 分段、
`+lu` load-use、`+fe_probe` 取指直方图、PMU 事件向量）收成**一份 RTL 内的计数器集**：
一次运行一行机器可读摘要 + 一组专门抓"分类漏计/重复计"的常开断言。

RTL：`rtl/core/openpif_perfmon.sv`（新）+ `rtl/core/openpif_core_top.sv` 末端的
`ifndef SYNTHESIS` 实例化块。TB 终值打印：`verification/tb/core/tb_openpif_core.sv::do_report`。

## 1 定位与不变量

1. **SIM-only，不入综合**。模块体整体在 `ifndef SYNTHESIS` 内，`core_top` 只在
   `ifndef SYNTHESIS` 块里实例化它；DC 读入时这一段整段消失 ⇒ 网表与本改动前逐位
   相同。`rtl/core/openpif_perfmon.sv` 会出现在 `gen_filelist.py` 的文件表里，但
   `SYNTHESIS` 下它是空模块且无实例，不参与 elaboration。

   ```bash
   # 机检证据（本树实测）：SYNTHESIS 视图下模块只剩 module/endmodule，core_top 无实例
   verilator -E -DSYNTHESIS rtl/core/openpif_perfmon.sv | rg -c 'always_ff|assert \('   # → 0
   verilator -E -DSYNTHESIS rtl/core/openpif_core_top.sv | rg -c 'u_perfmon'            # → 0
   verilator -E            rtl/core/openpif_core_top.sv | rg -c 'u_perfmon'            # → 1（正对照）
   ```
2. **不新增可综合端口，也不做任何跨模块层次引用**。`core_top` 没有任何新端口；
   `perfmon` 的输入全部来自 **core_top 层可见**的信号。需要 DUT 内部信号的三个量
   （`ibuf 占用` / `ready_noissue` / `fwd`）由 **TB** 以 `*_tb` 字段补进同一行
   `[perfmon]`；`noid_redir` 改用 fetch_top 的**输出端口** `fe_fetch_stall_o`（是
   `f1_hold` 的超集）。原因见 §4.5：任何跨模块引用都会扰动 VCS 的全局调度顺序，
   把 `rtl/frontend/openpif_f1_pred_sel.sv` 里既有的断言竞态暴露出来。
3. **不驱动 DUT**。`perfmon` 没有输出端口，全部 `always_ff`/`always_comb` 只读输入。
4. **计数器与断言常开，打印受 plusarg 控制**。计数常开是为了让断言在任何一次运行
   （含参考 TB 全量例）都为真/为假的判据可查；`+perfmon` 关闭时**零打印**。
5. **复位**：同步低有效（`always_ff @(posedge clk_i)` + `if (!rst_n)`），不会引入
   `SYNCASYNCNET` 类告警。

### 1.1 开启方式

```bash
# Verilator 真核（一次运行同时给出 [perfmon] 与 [wh2]/[fe3]/[fe3b]/[lu]/[pmu]）
RTL_FILES=$( { find rtl -name '*_pkg.sv' | sort; find rtl -name '*.sv' ! -name '*_pkg.sv' | sort; } | tr '\n' ' ' )
bash utils/run_core_rtl.sh --elf /tmp/newtest/coremark-hp10/coremark.elf \
  --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTL_FILES" \
  --tohost-expect 11 --no-trace --threads 8 \
  --plusarg +perfmon --plusarg +wh2 --plusarg +fe3 --plusarg +fe3b --plusarg +lu
```

`+perfmon` 打开后**每 100k 拍**打一行周期摘要，`$finish` 前由 TB 打一行终值
（`tag=final`）。两行字段顺序完全一致：

```text
[perfmon] cycles=… retired=… ipc_x1000=… issue=… robempty=… ne=… struct=…
          ready_noissue=… redir_cyc=… redirect=… e1_redirect=… iq_empty=…
          misp_cond=… misp_ind=… misp_jal=… misp_ret=… misp_other=…
          misp_redir=… (终值另含 misp_cond_redir=/misp_ind_redir=) squash_uops=… noid_redir=…
          disp=… ibuf_occ_milli=… iq_occ_milli=… l1i_miss=… l1d_ld_miss=…
          l1d_st_miss=… fwd=… replay=… lduse=… fe_stall=a/b/c/d/e/f/g/h
          disp_gap=a/b/c/d/e/f/g/h/i [tag=final]
```

（实际是一整行、单空格分隔，`k=v` 便于 `grep '^\[perfmon\]' | tr ' ' '\n'` 解析；
上面分行只是为了排版可读。）

## 2 计数器口径

全部 64 位、复位清零。"同拍"指同一次 `posedge clk_i`（`rst_n` 为高）。

| 计数器 | 判据 | 与 TB/PMU 的对齐关系 |
|---|---|---|
| `cycles` | 每拍 +1 | `[pmu] cycles`（TB 的 `cycle_q`）同值 |
| `retired` | `+ retire_commit_num` | `[pmu] retired` 同值 |
| `issue` | `\|issue_valid`（= `grant_masked & !redirect`，本拍真发出去了） | `+wh2` 的 `noissue` 补集；**redirect 拍口径不同**（见 §4.3 的精确换算式） |
| `robempty` | `!issue && rob_count==0` | `w2_robempty` |
| `ne` | `!issue && rob_count!=0 && o_iq_empty_o` | `w2_ne` |
| `struct` | `!issue && rob_count!=0 && !iq_empty && !redirect` | `w2_struct` |
| `redir_cyc` | `!issue && rob_count!=0 && !iq_empty && redirect` | `w2_st_redir + (redirect 拍且 grant_masked≠0)` |
| `redirect` | 广播 flush（`fc_issue_redirect_valid`）每拍一次 | `pmu_cnt[54]`（0x36）同值 |
| `e1_redirect` | `exec_redirect_valid`（E1 mispredict 脉冲） | `[pmu-dedup] e1_redirect` |
| `iq_empty` | `o_iq_empty_o` 每拍一次 | `pmu_cnt[51]`（0x33）同值 |
| `ready_noissue_tb` | **TB 侧**（RTL 拿不到，见 §4.5）：`struct && (ALU 有全就绪项 \|\| MEM 有全就绪项)` | `w2_so_alu \| w2_so_mem`（i10 实测 = 11415） |
| `misp_cond` | `bpu_pmu_evt[6]`（0x06，E1 解析口径） | `pmu_cnt[6]` 同值 |
| `misp_ind` | `bpu_pmu_evt[8]`（0x08） | `pmu_cnt[8]` 同值 |
| `misp_jal` / `misp_ret` | SRC_MISP 广播拍 + **上一拍** E1 登记的类别（`BR_JAL` / `BR_JALR && is_ret`） | `[pmu-dedup] retired` 行的实例分类同口径 |
| `misp_cond_redir` / `misp_ind_redir` / `misp_other` | 同上，条件的/间接的/无类别可归属的 SRC_MISP 广播 | 用于 A2 的一致性检查 |
| `misp_redir` | SRC_MISP 广播拍数（`fc_ren_br_mispredict`） | `[pmu-dedup] bcast_misp` |
| `squash_uops` | 每次 flush 被作废的 **ROB 项数**：`rob_count − (flush_tag − rob_head) − 1`（tag 不在窗口内时按全清计） | 新增观测（原先没有等价值） |
| `noid_redir` | `exec_redirect_valid && fe_fetch_stall_o`（fetch_top 的**输出端口**） | `+fe3` 的 `noid@redir`（`f1_hold`）；本处是它的超集（`pipe_stall\|loop\|f1_hold\|loop_wait`） |
| `disp` | 派发有效（`back_disp_valid != 0`）的拍数 | `+fe3` 的 `disp` 分段样本数不同（那是"每次重定向后的首个派发"） |
| `disp_gap[0..7]` / `[8]` | 相邻两次派发的间隔拍数直方图（8 = ≥8；首次派发记 8） | 新增 |
| `ibuf_occ_milli_tb` | **TB 侧**：每拍 `+ u_fetch_top.ibuf_entries` | 新增（`+fe3` 只给每次 refill 的分段） |
| `fwd_tb` | **TB 侧**：M1 整数 load + store 转发命中（按 lane 求和，与 `+lu` 同判据） | `+lu` 的 `m1 fwd`（i10 实测 = 40521） |
| `iq_occ_sum` | 每拍 `+ Σ(分区深度 − free_o)`，即 `busy = valid & ~fire_mask` 口径 | 新增 |
| `fe_stall[0..7]` | `pmu_fe_stall` 码 1..8 的拍数直方图（码 9..15 归入末桶） | `[pmu] fe_stall_code`（0x2B..0x32 各位之和） |
| `l1i_miss` | `l1i_req_valid` | `pmu_cnt[2]`（0x02）同值 |
| `l1d_ld_miss` / `l1d_st_miss` | `lsu_evt_{ld,st}_miss` | `pmu_cnt[13]` / `pmu_cnt[15]` 同值 |
| `fwd` | 每 M1 lane：`m1_vld && !slot_dead_m1 && is_load && !is_fp && !amo_rd && m1_wb && fwd_hit_m1` | `+lu` 的 `m1 fwd`（同判据） |
| `replay` | `lsu_evt_replay` | `pmu_cnt[52]`（0x34）同值 |
| `lduse` | `issue_top.o_evt_lduse_o` | `pmu_cnt[53]`（0x35）同值 |

三个派生量（打印用）：`ipc_x1000 = retired*1000/cycles`、
`ibuf_occ_milli = ibuf_occ_sum*1000/cycles`、`iq_occ_milli = iq_occ_sum*1000/cycles`。

## 3 一致性断言（常开，时钟沿）

`ifndef SYNTHESIS` 内，外部无 plusarg 开关。判据全部写成**累加量之间的关系**，
所以任何一次"某个桶的判据写出了重叠/空洞"都会在第一次偏离时炸。

| 断言 | 表达式 | 抓什么 |
|---|---|---|
| **A1** 分类完备 | `issue + robempty + ne + struct + redir_cyc == cycles` | 停顿分桶漏一类或两类重叠（重复计） |
| **A1b** IQ 空与分类一致 | `iq_empty + robempty_bdry + rob_iq_gap == robempty + ne` | 三个一等项：`iq_empty` 拍、`bdry`（redirect 拍上"ROB 已空 + 候选 grant 被 `grant_masked` 门控"的同拍边界）、`gap`（"ROB 已空、IQ 未清"，见 A1e）。三者互不重叠、并集完备 ⇒ 少一类或重叠都会炸 |
| **A1e** 孤立 uop 探测 | 连续 `A1E_WIN(=8)` 拍 `ROB 空 && IQ 非空 && 无候选 grant && 无 flush 广播` | IQ 里出现不属于任何 ROB 项的 uop（真流水线 bug）。**合法瞬态只有 1~2 拍**：flush 在 ROB 侧与 IQ 侧不同拍（见 §3.2），窗口把两者严格分开 |
| **A1d** 桶与广播的关系 | `redir_cyc <= redirect` | 重定向桶超过广播总数（重复计）；robempty/ne 拍上的广播不进本桶 |
| **A2a** 类别完备（广播侧） | `misp_cond_redir + misp_ind_redir + misp_jal + misp_ret + misp_other == misp_redir` | 类别解码漏一类 / 同一广播被记两次 |
| **A2b** 误预测 ≤ 重定向（广播侧） | `misp_cond_redir + misp_ind_redir + misp_jal + misp_ret <= redirect` | 误预测类别被重复计（同时按 BPU 事件与广播各记一次就会超） |
| **A2c** 类别对齐 | `misp_other == 0` | SRC_MISP 广播找不到上一拍 E1 类别（类别寄存器与广播相位错开） |
| **A2d** | `misp_redir <= redirect` | SRC_MISP 广播数超集 |
| **A2e** BPU 上界（条件） | `misp_cond >= misp_cond_redir` | `0x06` 事件计数小于广播侧条件误预测 ⇒ 两处口径串线 |
| **A2f** BPU 对账（间接，累计） | `misp_ind + misp_ind_noevt >= misp_ind_redir` | `0x08` 是**目标不符**口径，结构上无事件的间接样本（`pred_taken=0` 且目标为 0）由 `misp_ind_noevt` 补齐；仍不等 ⇒ 广播侧多计 |
| **A2g** BPU 对账（间接，逐样本） | `!(E1 目标不符间接误预测) \| 0x08 事件 \| 同拍 bpu_trap_flush` | 事件**丢失/串线**：该样本下一拍必须出现 `bpu_pmu_evt[8]`；唯一合法例外是 `upd_vld_q` 的 `trap_flush` 屏蔽口（xret/trap/中断广播同拍） |
| **A3a** 作废数有界 | flush 拍 `squash ≤ rob_count` | squash 的回绕/stale 处理算错 |
| **A3b** 只在重定向拍 | `!(flush_valid && squash>0) \| redirect` | flush 抽头与 redirect 抽头不同拍（拿 level 信号当脉冲） |
| **A3c** 门控不漏计 | `squash_uops（redirect 门控）== squash_uops_ung（不门控）` | 门控吞掉了合法 flush（漏计） |
| **A4** noid 有条件 | `noid_redir <= e1_redirect` | 把 `f1_hold_o` 的**电平**当脉冲用（每拍都加）——noid 会迅速超过重定向拍数 |

### 3.1 为什么有两条不是 `==`

* **A2a 用 `<=`**：`redirect` 含 trap/中断/xret/CSR 强制重取/fence.i，只有 **SRC_MISP**
  子集能归到四类误预测；等式不可能成立。
* **A2b 的求和必须用广播侧条件/间接计数**：`misp_cond`/`misp_ind` 是 **BPU 的 E1 解析
  事件**（与 PMU 0x06/0x08 同源、也是软件读到的架构口径），比广播早 **1 拍**，所以
  任一时刻都可能比广播口径多出"在飞的 mispredict"——i10 在 401 拍处实测 `6 vs 5`，
  差的正是刚解析、下一拍才广播的那一笔（本次首版断言按题面写成
  `misp_cond+misp_ind+misp_jal+misp_ret <= redirect` 就在这里炸掉）。终值两者相等
  （§4.3：`misp_cond == misp_cond_redir == 75380`、`misp_ind == misp_ret+misp_ind_redir
  == 13958`），但任一时刻的不等式只对广播侧成立。
* **A1d 用 `<=`**：`redir_cyc` 是"有重定向且本拍零发射"的桶，而 `redirect` 统计**所有**
  广播拍（含 robempty/ne 拍上的广播，以及 `+wh2` 口径里因 `grant_masked≠0` 被算进
  `issue` 的拍）⇒ 只能是不等式。
* **A2e 用 `>=`**：`0x06` 覆盖条件分支的**全部**误预测（方向错 ∥ 目标错），而广播可能
  被 W1 源抢占丢弃（`flush_ctrl` I-4）⇒ 事件数只可能多于广播侧。
* **A2f 必须给两侧"同一批事件"对账**：`0x08` 的口径是 `(jalr|ret)` **且目标不符**
  （`bpu.md` 表 15.9 + `bpu_top::evt_ind_mispred = upd_target_diff_q`）；而有一类间接
  误预测**结构上**不置事件——预测 not-taken 时 `dec_lane` 把 `pred_target` 清 0，于是
  目标恰为 `0` 的分支（`jalr x0,0(...)`）目标比对"相等"⇒ 无事件，但它确实广播
  `SRC_MISP` 并被归到 ind 类。累计式判据是
  `misp_ind + misp_ind_noevt >= misp_ind_redir`，其中 `misp_ind_noevt` 的谓词与
  `bpu_top` 的 `upd_target_diff_q` 逐位同源（`core_top` 用
  `ebr_pred_target[0][VA_W-1:1] == exec_br_target[0][VA_W-1:1]` 生成）。
* **A2g 是上式的逐样本强化**：累计式的松弛项（`misp_ind_noevt`）在"方向错样本很多"的
  负载里会掩盖事件丢失，所以再加一条逐拍恒等式——`bpu_top` 的
  `evt_ind_mispred = upd_vld_q & upd_target_diff_q`，而
  `upd_vld_q = i_e1_br_valid & {2{~i_trap_flush}}`、`upd_target_diff_q` 的
  `pred_target` 就取自 `issue_uop[3].pred_target[VA_W-1:1]`（`core_top` 无条件赋值）
  ⇒ 除同拍 `bpu_trap_flush` 外，事件必须严格 1 拍后出现。

### 3.2 flush 在 ROB 侧与 IQ 侧不同拍（A1b/A1e 的成立前提）

同一个 flush 到两边的**时刻不同**：

* **ROB 侧**：retire 的 W1 源（trap/中断/xret/CSR/sfence/fence.i/调试）在**提交拍**就经
  `openpif_rename_top::flush_valid`（`br_resolve_valid_i&&br_mispredict_i ||
  flush_ext_valid_i || exc_commit_o`）直接截断 ROB ⇒ `rob_count` 同拍归 0。
* **IQ 侧**：同一个 flush 走 `flush_ctrl` 的**广播寄存器**（+1 拍），广播槽被占时还要
  进 1 项 pending（再 +1 拍）才到 `issue_flush_valid`，`openpif_iq` 的 `valid_q` 到**沿上**
  才按 `younger(rt_q, flush_tag)` 清。

⇒ 中间 1~2 拍存在**合法**的 `ROB 空 / IQ 仍有被杀项 / 无广播`（实测 `PMP_S_cfg_XWR-00`
@9572 与 @23232：`rob_count=0`、`iq_occ=1`、`redirect=0`，下一拍广播到达后 `iq_occ=0`，
用例继续跑到 `tohost=1`）。A1e 因此按"连续 8 拍且窗口内无任何广播"判定：真缺陷（IQ 里
的孤立 uop）不会自己消失，它会一直占槽直到下一次广播 flush，窗口足够分辨。

## 4 用法、解读与口径差

### 4.1 用法与解读

* **停顿四桶**（`robempty/ne/struct/redir_cyc`）与 `issue` 构成"每拍一个桶"的完备划分。
  `robempty+ne` 是"没活可发"（真前端供给不足），`struct` 是"有活但本拍没 grant"
  （端口/依赖/顺序约束），`redir_cyc` 是重定向拍。`ready_noissue` 是 `struct` 里最
  值得看的一档：**分区里有全就绪项却没有 grant**（被 store-order/taken 挡）。
* **误预测**：`misp_cond/misp_ind` 是架构口径（同 PMU 0x06/0x08），`misp_jal/misp_ret`
  是本实现补的类别（PMU 表 15.9 里没有对应事件号）。`redirect − misp_*` 的差额是
  trap/CSR/fence.i 与"目标类"误预测。
* **前端**：`fe_stall` 直方图直接对 `frontend.md §10` 的 stall 码；`disp_gap` 看派发
  连续性（0/1 为主 = 每拍都有派发），`ibuf_occ_milli`/`iq_occ_milli` 看队列厚度。
* **访存**：`l1d_ld_miss` 是行 miss 事件（同 PMU 0x0D），`fwd` 是 M1 store 转发命中
  的 load 槽数，`lduse` 是"源被在飞 load 卡住"的拍数。
* 与 PMU（`mcycle/mhpmcounter*`）的分工：PMU 是**软件可见的架构计数器**（要在
  程序里读），`perfmon` 是**仿真侧的一次性摘要**（不需要改被跑的二进制）。

### 4.2 已知口径差 / 局限

1. `perfmon` 的 `redir_cyc` 与 `+wh2` 的 `w2_st_redir` 同源同判据；`+fe3b`/`+fe3` 用的是
   **E1 mispredict 脉冲**（`exec_redirect_valid`）而不是广播，所以它们的"重定向后"
   统计与本模块的 `redirect`（广播）相差那些"被丢弃的 mispredict"与 trap 类重定向。
   `noid_redir` 刻意选了 E1 脉冲（与 `+fe3 noid@redir` 逐次可比）。
2. **类别别名**：误预测类别在 E1 拍登记、1 拍后与广播对齐。若两个 E1 mispredict
   背靠背（第二拍的广播被丢弃），第二拍会覆盖第一拍的类别寄存器 ⇒ 单类归属可能
   偏移一次，但 `redirect`/`misp_redir` 总数不受影响（每拍至多计一次）。
3. `squash_uops` 只数 **ROB 项**（已重命名的 uop），不含仍在 ibuf/FTQ 里、尚未
   重命名的指令字节。它的用途是"重定向代价"的相对比较，不是精确的取指浪费字节数。
4. `iq_occ_sum` 用 `free_o`（"本拍离队的槽算可用"）反推，故是**发射后残余** occupancy，
   不含同一拍 issue 掉的项；与 `openpif_iq::busy = valid & ~fire_mask` 同口径。
5. `disp_gap` 首次派发记入 `>=8` 桶（未知前驱）。
6. `fwd` 与 `+lu` 的 `m1 fwd` **判据相同**，但 `+lu` 用 `for (l…) lu_m1_fwd <= lu_m1_fwd + 1`
   累加，两 lane 同拍命中时 NBA last-wins 只记一笔（i10 少记 4714 次）；本模块按
   `fwd_inc = lane0 + lane1` 一次累加，因此 `perfmon.fwd = lu.fwd + 双 lane 同拍拍数`。

### 4.3 交叉验证（CoreMark i10，`+perfmon +wh2 +fe3 +fe3b +lu` 同轮）

```bash
RTL_FILES=$( { find rtl -name '*_pkg.sv' | sort; find rtl -name '*.sv' ! -name '*_pkg.sv' | sort; } | tr '\n' ' ' )
bash utils/run_core_rtl.sh --elf /tmp/newtest/coremark-hp10/coremark.elf --max-cycles 40000000 \
  --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTL_FILES" \
  --tohost-expect 11 --no-trace --threads 8 --log-dir logs/rtl_core/perfmon/i10 \
  --plusarg +perfmon --plusarg +wh2 --plusarg +fe3 --plusarg +fe3b --plusarg +lu
```

结果 `status=pass`、`cycles=1771111`、`retired=2992052`（与冻结基线逐位相同，
`logs/rtl_core/perfmon/i10/result.json`）；`[perfmon]` 终值行的 `tb_cycles=1771111
tb_retired=2992052` 与之一致。

| 项 | `[perfmon]` | 参照探针 | 差值 | 说明 |
|---|---|---|---|---|
| `robempty` | 126200 | `[wh2] robempty=126200` | **0** | 同判据 |
| `ne` | 59515 | `[wh2] ne=59515` | **0** | 同判据 |
| `struct` | 147651 | `[wh2] struct=147651` | **0** | 同判据 |
| `redir_cyc` | 90018 | `[wh2] redir_cyc=3438` | +86580 | **口径差**：`+wh2` 的 `issue` 用 `\|grant_masked`（redirect 门控**前**），本模块用 `\|issue_valid` ⇒ 那 86580 个"重定向拍但本拍有候选 grant"的拍在 `+wh2` 记 `issue`、在本模块记 `redir_cyc` |
| `issue` | 1347734 | `cycles − noissue = 1434307` | −86573 | 与上一行成对：`Δissue + Δredir_cyc = +7` = 收尾尾拍 |
| `redirect` | 95932 | `[pmu] redirects=95931` | +1 | 收尾尾拍 |
| `iq_empty` | 185715 | `[pmu] iq_empty=185714` | +1 | 收尾尾拍 |
| `misp_cond` | 75380 | `[pmu] cond_mispred=75380`（0x06） | **0** | 同一事件源 |
| `misp_ind` | 13958 | `[pmu] ind_mispred=13958`（0x08） | **0** | 同一事件源 |
| `misp_redir` | 95932 | `[pmu-dedup] bcast_misp=95931` | +1 | 收尾尾拍 |
| `noid_redir` | 4514 | `[fe3] noid@redir=1546` | +2968 | **口径差**：本模块用 fetch_top 的**输出端口** `fe_fetch_stall_o`（= `pipe_stall\|loop_hit\|f1_hold\|loop_wait`）——它是 `f1_hold` 的超集（见 §4.5：读 `f1_hold` 需要跨模块引用） |
| `l1i_miss` | 986 | `[pmu] l1i_miss=986` | **0** | `pmu_cnt[2]` |
| `l1d_ld_miss` | 71 | `[pmu] l1d_ld_miss=71` | **0** | `pmu_cnt[13]` |
| `l1d_st_miss` | 44 | `[pmu] l1d_st_miss=44` | **0** | `pmu_cnt[15]` |
| `replay` | 53 | `[pmu] lsu_replay=53` | **0** | `pmu_cnt[52]` |
| `lduse` | 1125558 | `[pmu] lduse=1125558` | **0** | `pmu_cnt[53]` |
| `ready_noissue_tb` | 11415 | `[wh2] split: mem 全就绪=11415`（alu=0） | **0** | TB 侧同判据（RTL 拿不到，见 §4.5） |
| `fwd_tb` | 40521 | `[lu] m1 fwd=40521` | **0** | TB 侧同判据 |
| `ibuf_occ_milli_tb` | 10002 | —（新增观测） | n/a | 平均 ibuf 占用 10.0 项 |
| `iq_occ_milli` | 7199 | —（新增观测） | n/a | 平均 IQ 占用 7.2 项 / 264 槽 |
| `squash_uops` | 955137 | —（新增观测） | n/a | 平均 9.95 项 / 次重定向 |
| `disp` | 1050720 | —（新增观测） | n/a | `+fe3` 的 `disp` 是"每次 refill 的首个派发"分段，口径不同 |
| `fe_stall` 之和 | 60716 | `[pmu] fe_stall_code` 之和 = 60714 | +2 | 收尾尾拍 |
| `cycles` | 1771118 | `[pmu] cycles=1771111` / `tb_cycles` | +7 | 收尾尾拍 |
| `retired` | 2992055 | `[pmu] retired=2992052` / `tb_retired` | +3 | 收尾尾拍 |

**"收尾尾拍"（+7/+3/+1/+2）的口径说明**：`[perfmon]` 的计数器**不受 TB 的
`fin_q` 门控**——TB 在检测到 `tohost` 后停止累加 `cycle_q`/`retired_q` 并进入
`do_report`，而 RTL 里的 `always_ff` 继续按拍计数。两者相差 **7 拍**（其中又退休了
**3** 条指令、发生 **1** 次重定向、**2** 拍前端 stall）。终值行尾附
`tb_cycles=`/`tb_retired=` 让这个差值自解释；i10 的判据值仍以 `result.json`/`[core]`
行的 `1771111` 为准（未变）。

两条 bp 类别闭合关系（同轮实测，用于证明类别解码没漏没重）：

* `misp_cond(75380) == misp_cond_redir(75380)` ⇒ 条件分支的 E1 事件与广播一一对应；
* `misp_ind(13958) == misp_ret(13905) + misp_ind_redir(53)` ⇒ 0x08 的
  "jalr|ret" 与广播侧 `ret`/`jalr` 分类之和精确相等，且 `misp_other=0`（A2c 成立）。

### 4.4 自检证据（本树实测，2026-11-25）

| 项 | 结果 | 证据 |
|---|---|---|
| CoreMark i10（`+perfmon` 开） | `cycles=1771111 retired=2992052 tohost=11` **PASS**（与冻结基线逐位相同） | `logs/rtl_core/perfmon/i10/{result.json,sim.log}` |
| i10 全程断言 | A1/A1b/A1d/A1e/A2a–A2f/A3a/A3b/A3c/A4 **0 命中**（i10 上 `robempty_bdry=0`） | `logs/rtl_core/pmfix/i10/sim.log` |
| `phase_stress --grid --channel official --fencei 1 --smc 1 --lat 1,2,4 --idle 0,3,7 --k 1,2` | **18/18 PASS**（断言常开；修复前 `idle=7`/`k=2` 的格子在 A1b 上 `$stop`） | `logs/phase_stress/20261125T201004Z/{matrix.md,matrix.tsv}` |
| 变异①（A1）：`c_ne` 去掉 `!rob_empty_i`（robempty 拍被重复计） | `[perfmon A1] ... robempty=1 ne=1 sum vs cycles=1`，第 1 拍 `$stop` | 证明 A1 非死代码 |
| 变异②（A2）：`c_misp_jal` 把条件分支也算成 jal（重复计） | `[perfmon A2a] broadcast mispredict classes=3 != SRC_MISP broadcasts=2` | 证明 A2a 非死代码 |
| 变异③（A3）：门控累加写成 `+2×sq_killed` | `[perfmon A3c] gated squash=10 != ungated=5` | 证明 A3c 非死代码 |
| 变异④（A4）：`noid_redir` 每拍都加（去掉 redirect 门控） | `[perfmon A4] noid@redir=1 > E1 redirect cycles=0` | 证明 A4 非死代码 |
| `+perfmon` 关闭 | 300k 拍跑下来 **0 行** `[perfmon]`（断言照常不命中） | `--max-cycles 300000` 无 plusarg 重跑 |
| 参考 TB 全量例（本机 Verilator，断言全开） | **19 PASS / 0 FAIL / 0 BLOCKED** | `logs/vendor_tb/latest/summary.md` |
| `verification/tb/unit/core` | 7 个 TB / 600 项 **ALL PASS** | `verification/tb/unit/core/run.sh` |
| 整树 Verilator `-Wall` | **12 warning / 0 UNOPTFLAT**（perfmon 零告警，与基线同） | `logs/lint/perfmon/lint-PerfMonitor.log` |
| 不入网表 | `SYNTHESIS` 视图：模块只剩 `module/endmodule`、`core_top` 无 `u_perfmon`；正对照有 | §1 的三条 `verilator -E` 命令 |

块级 `frontend:openpif_fetch_top` 的 DC 结果**必然不变**：本任务没有改动 `rtl/frontend/**`
（`git diff 5ceace1be -- rtl/frontend` 为空），且 `perfmon` 不在该块的层次里。基线读数见
`logs/synth/blocks-report.md`（`WNS=-3.170`、mapped cells `104806`）；本轮**未重跑**该块
作业——`utils/dc_synth.sh` 的远端工作区 `~/pd/designs/openpif_synth/src` 是共享的，
重跑会与在飞的全核 compile 抢同一份 `src/`（`rsync -a --delete`）。

### 4.5 VCS 侧的"扰动"实验：为什么用 bind 观测器（重要）

第一次实现把 `ibuf_occupancy`/`ready_noissue`/`fwd`/`noid` 用 `always_comb` **逐元素层次引用**
（`u_issue_top.u_iq.u_alu.valid_q[i]` …）取进 `perfmon`。Verilator 下 全量例全过，但 **VCS** 下
coremark / ISA_AMO / hello_world 三例失败在 `rtl/frontend/openpif_f1_pred_sel.sv:106/108` 的
SIM 断言（"branch PC behind/outside the fetch group"）。逐项实验（每次都从冻结 RTL
`5ceace1be` 起、只加一处改动、VCS 跑同样 3 例）：

| 变体 | 结果 |
|---|---|
| frozen RTL，不加任何东西 | 3/3 PASS |
| + perfmon v1（`always_comb` 逐元素层次读 IQ/LSU/fetch_top 内部信号） | **0/3**（3 例都报 `f1_pred_sel` 断言） |
| + 一个无关的 dummy 观测模块（只 flop 私有计数器，无层次引用） | 3/3 PASS |
| + perfmon，把所有层次读替换成常量 0 | 3/3 PASS |
| + perfmon，只去掉 IQ 数组的逐元素读（保留 ibuf/noid/fwd/grant 的层次读） | **0/3** |
| + perfmon，层次读改成连续赋值 + 整矢量归约 | **0/3** |
| + `bind` 观测器绑到 fetch_top（core_top 只读它的 64 位计数器） | 3/3 PASS |
| + 3 个 `bind` 观测器（fe + 绑在 IQ 上读 `u_alu.valid_q` 的 iq + lsu） | **0/3**（读子实例内部仍是跨模块引用） |
| + 4 个 `bind` 观测器（fe/issue/iqpart/lsu，全部读宿主**自己的**局部信号 + 组合 1 bit 出口） | **0/3** |
| 同上但只暴露**寄存器**（去掉组合 1 bit 出口），LSU 不读 struct 字段 | **0/3** |
| **最终版**：RTL 只读 core_top 层信号 + fetch_top 输出端口（零跨模块引用） | 3/3 PASS（本树参考 TB 全量例见 §4.4） |

**结论**：触发条件是「DUT 内某模块对另一个模块**内部信号**的跨模块引用」，它会改变 VCS 的
全局调度顺序，从而把 `openpif_f1_pred_sel.sv` 里**既有的**竞态暴露出来：
该文件的 SIM 断言写在**独立的** `always_comb` 里，读的是上一 delta 的 `pred_pc_o` 与本 delta
的 `f1_pc_i`；两者只要跨一次 delta 就被判成不一致（`br_pc = line_pc + b*16 + off*2`
在不含 X 时数学上不可能跨 64 B 行）。这与 perfmon 的功能无关（frozen RTL 与 dummy 模块
分别复现/不触发），本质是 RTL 侧 SIM 检查的缺陷。

**处置**：(a) perfmon **完全不碰** DUT 内部信号（最终实现），参考 TB 全量例 VCS 恢复通过；
三个需要内部信号的量改由 TB 以 `*_tb` 字段补齐（`ready_noissue_tb` / `fwd_tb` /
`ibuf_occ_milli_tb`），`noid_redir` 改用 fetch_top 已有的输出端口 `fe_fetch_stall_o`；
(b) 该竞态留给 **frontend owner**：把 `f1_pred_sel.sv` 的 SIM 断言搬进驱动
`pred_pc_o` 的同一 `always_comb`（或用 `f1_pc_i/off_i/taken_i` 重算判据）。修好之后，
上述三个量可以按本节的实验结论恢复成 RTL 计数器（`bind` 观测器形式已验证不再
触发那三个用例之外的回归时可用——本次实测仍触发，故未采用）。

### 4.6 A1b 的同拍发射边界（2026-11-25，phase_stress 复验）

`phase_stress --grid --channel official --fencei 1 --smc 1`（trap/fence.i 密集 tight-loop）
在 `idle=7` / `k=2` 的格子上命中 `[perfmon A1b] iq_empty=1200 != robempty+ne=1201`（差 1）。

**结论：口径偏斜，不是流水线缺陷。** 三个抽头在同一时钟沿取样，但"有没有 grant"的
口径不同：

| 抽头 | 表达式 | 用到的 grant |
|---|---|---|
| `issue_grant_i` | `\|issue_valid` | `grant_masked & !redirect`（**redirect 后**） |
| `iq_empty_i` | issue_top 的 PMU 输出 | `iq_empty_raw & (grant_masked == 0)`（**redirect 前**） |
| `rob_empty_i` | `rob_count == 0` | — |

于是 `redirect ∧ rob_count==0 ∧ grant_masked≠0` 这一拍：`iq_empty=0`（被 grant 门控掉），
而 `robempty=1`（`|issue_valid`=0）⇒ 每个这样的拍 A1b 差 1。语义上它是
**"ROB 已空（无可退休）+ IQ 选择器仍给出候选 grant（被重定向门控掉）"** 的同拍边界，
trap/fence.i 每轮都会撞上。

**修法（不放宽容差）**：把该边界作为一等项并入等式——
`iq_empty + robempty_bdry == robempty + ne`，其中
`robempty_bdry = !issue_grant_i && rob_empty_i && !iq_empty_i && redirect_i`；
并新增 **A1e** 作真缺陷探测：`!issue_grant_i && rob_empty_i && !iq_empty_i && !redirect_i`
⇒ "IQ 里有孤立 uop（不在 ROB）"，只报不改。两式逐拍互补，覆盖 (grant, rob_empty,
iq_empty, redirect) 的全部组合，所以 A1b 现在**按构造成立**，而真缺陷仍有独立断言。

复验：该格 `RESULT ibuf_race PASS`；`phase_stress --grid --channel official --fencei 1
--smc 1 --lat 1,2,4 --idle 0,3,7 --k 1,2` **18/18 PASS**（断言常开、无一命中）。
