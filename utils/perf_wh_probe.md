---
title: "`+wh` 宽度/停顿探针使用说明"
type: narrative
purpose: research
audience: both
direction: output
status: draft
version: "1.0.0"
created: "2026-11-24"
updated: "2026-11-24"
tags: [performance, probe, verilator, sim-only]
section_meta: []
related_docs:
  - "../reports/experiment/openpif-width-study-20261124.md"
---

# `+wh` 宽度/停顿探针使用说明（SIM-only，可复用）

## 快速导航

| 我需要… | 章节 |
|---|---|
| 找到开关与落点、跑起来 | §1 |
| 查探针读了哪些信号 | §2 |
| 查无发射拍怎么分桶 | §3 |
| 证明探针不改行为 | §4 |
| 避免口径坑 | §5 |
| 对照基线数字 | §6 |
| 抄 A/B 用例、跨 worktree 只读跑法 | §7 |

用途：一次仿真同时拿到**每拍 dispatch / issue / retire 条数**、ROB 与 IQ 占用、
"无发射拍"的互斥归因，以及**端口压力/容量满**的拍数。用于任何一次性能改动前后的
停顿分解（2026-11-24 宽度研究就是用它得出 `IPC 1.426` 的构成）。

- 探针 patch：`reports/experiment/patches/20261124-wh-probe.patch`（179 行，只改 `verification/tb/`）
- 实测基线：`reports/experiment/openpif-width-study-20261124.md` §2

## 1 落点与开关

| 项 | 值 |
|---|---|
| 文件 | `verification/tb/core/tb_openpif_core.sv`（唯一改动文件） |
| 开关 | plusarg **`+wh`**（不带则所有计数器恒 0，零开销） |
| 适用 DUT | 仅真核 wrapper（`--dut-src verification/tb/core/openpif_core_dut_rtl.sv`，即 `QY_REAL_DUT`），因为要读 `u_dut.u_core.*` 层次 |
| 位置 | 三处：①`ifdef QY_REAL_DUT` 内、`dd_ret_mask` 的 `always_comb` 之前（声明 + 就绪统计 + `always_ff`）；②`do_report()` 里 `[pmu] evt_raw` 之后（打印）；③`initial` 里 `wd_off` 之后（`wh_en = $test$plusargs("wh")`） |

```bash
# 不带探针（出分用）
bash utils/run_coremark.sh --dut rtl --iters 10 --no-trace
# 带探针（分析用；run_coremark 不转发 plusarg，故走 run_core_rtl）
RTLFILES=$( { find rtl -name '*_pkg.sv'|sort; find rtl -name '*.sv' ! -name '*_pkg.sv'|sort; } | tr '\n' ' ' )
bash utils/run_core_rtl.sh --elf /tmp/newtest/coremark-hp10/coremark.elf --max-cycles 6000000 \
  --mem-latency 1 --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTLFILES" \
  --jobs 48 --tohost-expect 11 --threads 8 --log-dir logs/perf/width/i10probe \
  --min-retired 10000 --no-trace --plusarg +wh
rg '^\[wh\]' logs/perf/width/i10probe/sim.log
```

## 2 探针清单（全部只读层次信号，不驱动 DUT）

| 量 | 信号 | 说明 |
|---|---|---|
| 每拍 dispatch 条数 | `u_core.ren_acc_num` | rename 实际接收条数（0..6） |
| 每拍 issue 条数 | `u_core.issue_valid[7:0]` | 真实 grant（`redirect` 拍已被 issue_top 挡住） |
| 每拍 retire 条数 | `u_core.ret_valid[5:0]` | 提交 lane |
| ROB 占用 | `u_core.rob_count` | 9 b，窗口 = `ROB_INFLIGHT_MAX` |
| IQ 占用 | `48+16+64+40+96 − Σ iq_free` | `iq_free[3:0]` + `iq_mem_free` |
| 就绪项数 | 各分区 `valid_q[i] && rdy0_q[i] && rdy1_q[i] && rdy2_q[i]` 求和 | 与 IQ 选择逻辑同源 |
| 端口压力 | 同上按分区求和后比读口数（ALU>3 / MD>1 / BR>1 / FP>1 / MEM>2） | **加发射口的收益上界** |
| 容量满 | 各分区 `free == 0` 的拍数 | 扩容量的收益上界 |
| ROB 窗口阻塞 | `rob_count > ROB_INFLIGHT_MAX−6` | |
| 连续段长度 | 无发射段 / `lduse` 位的**连续段长度直方图**（1..8、≥9，含段数与均值） | 回答"每次依赖停几拍"；`len1` 与 `len4/5` 双峰可区分"单拍气泡"与"load 延迟等待" |
| 无发射拍归因 | 见 §3 | |

分区深度从 `openpif_issue_pkg` **import**（`IQ_ALU_N`/`IQ_MULDIV_N`/`IQ_BR_N`/`IQ_FP_N`/`IQ_MEM_N`），
改分区深度时循环自动跟随，**不要写字面量**。

## 3 无发射拍的四分（互斥，优先级从上到下）

1. `robempty`：`rob_count == 0` ⇒ 全机无活（重填/冷启动）。
2. `iqempty_robne`：五分区全空但 ROB 非空 ⇒ 全在飞（等写回）。
3. `dep`：有项但**无一条就绪** ⇒ 依赖链；同时读 PMU bit53（`lduse`）细分。
4. `struct`：**有就绪项却拿不到 grant** ⇒ 端口/串行资源/写回竞争（宽度唯一真正能拿的一块）。

另有 `issue_no_retire`（发了没退）与 `retire_no_issue`（退了没发）两拍类，与上面不冲突。

## 4 非侵入性自证（每次改探针都要重做一次）

1. 带 `+wh` 跑 i10，`[pmu] cycles/retired` 必须与**不带探针**的官方值**逐拍相同**
   （2026-11-24：`cycles=2098051 retired=2992052`，与权威基线一致）。
2. 交叉校验：`robempty + iqempty_robne` 必须等于 `[pmu] iq_empty`
   （2026-11-24：`262901 + 88931 = 351832` ✔）。
3. 只允许 `$display` + 只读层次引用；**任何赋值给 `u_dut.*` 都会破坏证据**。

## 5 口径提醒

- `[pmu] backend_stall`（0x28）= `|issue_empty`，只覆盖 **ALU/FP/MEM** 三分区"非空但无 grant"，
  **不是**无发射拍的划分（可大于无发射拍数）。引用停顿分解请用 `[wh]` 四分。
- `free_o` 把本拍离队的槽算作可用 ⇒ 由它反推的 IQ 占用**略偏低**（≤8 槽）。比较方案时同口径即可。
- 就绪位是**寄存器快照**：唤醒（写回）当拍不体现，故 `dep/struct` 的边界与 IQ 当拍选择差一拍。
- IQ 分区深度受 `rtl/issue/openpif_issue_mem.sv` 的 `DEPTH → SRAM 宏` 表约束，
  改深度必须同步重生成宏（否则会像 `wt/wq` 一样死锁）；探针本身不受影响。

## 6 基线参考值（HEAD `127db2390`，fingerprint `47cafc8b…`）

```text
i10: [wh] cycles=2098051 disp_sum=4211163 issue_sum=3545934 retire_sum=2992052
          rates_milli disp=2007 issue=1690 retire=1426 | rob_avg_milli=16772 iq_occ_avg_milli=7081
          hist_disp   1052770 126167 180192 142768 80927 118762 396465
          hist_issue  655559 417863 390593 305676 240534 64676 17709 5441 0
          hist_retire 872158 581576 175448 169780 101224 41846 156019
          noissue=655559 split robempty=262901 iqempty_robne=88931 dep=182332(dep_lduse=179979) struct=121395
          issue_no_retire=436864 retire_no_issue=220265 disp_sat_full=396465
          port_press rdy_alu_gt3=174008 rdy_md_gt1=352 rdy_br_gt1=200647 rdy_fp_gt1=0 rdy_mem_gt2=199682
          full alu=0 md=0 br=0 fp=0 mem=0 | rob_window_blk=12
i1 : cycles=233754 disp/issue/retire = 1.888 / 1.625 / 1.357，rob_max=99、iq_occ_max=56
```

## 7 已跑过的 A/B 用例（E2 前递，2026-11-24）

`LoadUse2` 的 E2 前递（load-use 3→2）用本探针做的前后分解，可直接套同一张表：

| 量 | A（基线） | B（E2） | Δ |
|---|---|---|---|
| cycles / retired | 2,098,051 / 2,992,052 | 1,980,360 / 2,992,052 | **−117,691（−5.61%）** |
| dispatch / issue / retire 每拍 | 2.007 / 1.690 / 1.426 | 2.112 / 1.801 / 1.511 | — |
| robempty | 262,901（12.53%） | 260,501（13.15%） | −2,400 |
| iqempty_robne | 88,931（4.24%） | 93,012（4.70%） | +4,081 |
| dep（其中 lduse） | 182,332（179,979） | 150,691（147,548） | **−31,641（−32,431）** |
| struct（有就绪项无 grant） | 121,395（5.79%） | 106,296（5.37%） | −15,099 |
| issue_no_retire | 436,864 | 419,121 | −17,743 |
| `[pmu] lduse` 拍 | 1,274,657（60.75%） | 1,148,838（58.01%） | −125,819 |
| `[pmu] fetch_stall`（IBUF 反压） | 146,940 | 67,170 | **−79,770（−54%）** |
| 校验 | `262901+88931=351832` = `iq_empty` ✔ | `260501+93012=353513` = `iq_empty` ✔ | 两态 `crc_ok`、探针 cycles 与不带探针逐拍相同 ✔ |

结论：−117,691 里 **88.7% 来自"零退休拍"减少**（872,158→767,827），11.3% 来自退休密度提升
（2.440→2.468 条/退休拍）；发射口压力未恶化成新瓶颈（ALU +1,449、BR +8,128、MEM −17,002 拍，均 <1%）。

附带的连续段证据：零发射段 312,245→284,005 段（均值 2.10→2.15）；`len=2` 段 31,311→**15,283（−51%）**、
`len=1` 192,590→180,301，而 `len=4/5`（load 延迟形状）44,473+33,170 → 45,635+32,117 **基本未动（391,543 拍）**。
⇒ E2 吃掉的是"末端多等一拍"和单拍气泡；剩下的 4–5 拍堆是 **L1D 命中延迟本身**，下一档要么再降一级
（L1D C 级之前给数据），要么提高 MLP，**不是加宽**。

### 7.1 跨 worktree 只读 A/B（推荐做法，勿改别人的树）

探针只改 `verification/tb/`，所以**不要**去别人（RTL 作者）的 worktree 里打 patch——在他自己的 harness 里
用**我的树**编译别人的 rtl：

```bash
# 1) 在只含探针的树里跑；RTL 用 --rtl-extra 指向对方的 rtl（绝对路径）
cd <我的工作树>      # verification/tb/ 有 +wh，rtl/ 是 main 的干净副本
PEER=${OPENPIF_HOME:-<repo>}/wt/<对方的树>/rtl        # 必须先拿到 "rtl frozen @<sha>"
RTLFILES=$( { find "$PEER" -name '*_pkg.sv' | sort; find "$PEER" -name '*.sv' ! -name '*_pkg.sv' | sort; } | tr '\n' ' ' )
bash utils/run_core_rtl.sh --elf /tmp/newtest/coremark-hp10/coremark.elf --max-cycles 6000000 \
  --mem-latency 1 --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTLFILES" \
  --jobs 48 --tohost-expect 11 --threads 8 --log-dir logs/perf/wh-ab/B \
  --min-retired 10000 --no-trace --plusarg +wh
```

坑（都踩过）：

1. **JSON 里的 `rtl_fingerprint` 不能跨树比较**：`utils/rtl_fingerprint.sh` 把**文件路径串**也算进哈希，
   同一份 rtl 放在 `wt/x/rtl` 与 `<repo>/rtl` 下值不同（本例 A：JSON `f7926d26…` vs 权威 `47cafc8b…`，
   内容逐字节相同；B：`fac8f22b…` vs 裸跑 `a66fbab2…`）。**判"同一份 rtl"只用 `cycles/retired/CRC`，
   不要用 fp 字符串**；要给指纹就带上 `RTL_DIR=<绝对路径> bash utils/rtl_fingerprint.sh` 并注明口径。
2. **RTL 作者说"冻结"前不要编译**：`find "$PEER"` 的清单在命令开始时取定，若中途被改会编进混合源码
   （表现是拍数离谱、断言/CRC 先炸）。等 `rtl frozen @<sha>` 再拉。
3. **构建缓存必然 miss**：`run_core_rtl` 的构建指纹同样含路径 ⇒ 每次换 rtl 目录都会全量重编（~2–3 min），
   属正常，不是配置错。
4. **别写对方的日志/构建目录**：`--log-dir` 指到自己的树；对方的 `logs/`、`build/`、`obj_dir/` 一律不碰
   （他要拿同一份 i10 出证据）。
5. **非侵入性照旧要证**：探针 cycles 必须等于**对方自己不带探针的 i10 cycles**（本例 A 2,098,051、B 1,980,360），
   再做一次 `robempty+iqempty_robne == [pmu] iq_empty`。

## 探针采样纪律（2026-11-25，两次中间态污染结论后固化）

1. **计数器只在 `always_ff @(posedge clk)` 累加**——不得在 `always_comb`/`assign` 里随信号跳变累加。
2. **RTL 内探针/断言必须在时钟沿复算**（或用 `$isunknown` 等幂等判据）；组合块里的断言会把中间态当事实。
3. **不得用“同一 `$time` 多次打印”做统计**：`$time` 相等 ≠ 定态（实测 `dispatch` 的 `always_comb` 同一时刻求值两次：`plan=6` → `plan=1`）。
4. **跨 VCS/Verilator 比较前先对齐**宏与预置：官方 VCS 通道定义 `+define+SIM`（`INIT_ZERO` 生效），Verilator 不定义 ⇒ 两侧存储初值本不等价（`I-188` 已把 56 个 SRAM 实例的 `INIT_ZERO` 置 1）。
5. **归因口径**：`bpu_e1_meta.pred_target` 是 F3 定案值、**不是 F1 预测**；`issue_empty_o` 是“无全就绪项（=依赖）”，不是选择器 stall；`free_o` 把离队槽算空（≤8 槽），故 `struct` 绝对值偏高。
