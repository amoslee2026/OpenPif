---
title: "W9 — openpif_core_ooo 设计假设登记（A-OOO）"
type: composite
purpose: spec
status: draft
version: "1.0.0"
created: "2026-11-18"
audience: llm
direction: output
tags: [design, ooo, assumptions, openpif, w9]
related_docs:
  - architecture.md
  - interface.md
  - waves.md
  - ../../../plan/ongoing/w9_ooo_refactor.md
  - ../assumptions.md
section_meta: []
---

## 快速导航

| 我需要... | 章节 |
|---|---|
| 一眼看完所有假设与验证状态 | §1 |
| 查某条假设的依据/影响面/验证方式 | §2 |
| 知道哪几条是**阻塞性**的（不验证不得收片） | §3 |

# 设计假设登记（A-OOO-NN）

本文件登记 W9 新核里**没有手册依据、也没有本仓实测依据**的设计判断。编号 `A-OOO-NN`，与
`spec/design/assumptions.md` 的 `A-NN` 体系**分开**（后者是老核的手册缺口），避免混号。

**登记规则**：每条必须写 ①断言 ②依据（为什么这么判）③影响面（错了会怎样）④验证方式
（哪个切片、哪个探针、什么阈值）。**未登记的假设不得进 RTL。**

---

## 1 一览表

状态列：`open` = 未验证（按登记时点）；`watching` = 有探针在跑但未到阈值；`closed` = 已被实测支持。

| 编号 | 一句话 | 依据类型 | 影响面 | 验证切片 | 状态 |
|---|---|---|---|---|---|
| A-OOO-01 | 「组率 ≥1.9 组/拍」按 **32B 块交付率** 解释 | 算术（11.4 条/拍 > 6 宽不可能） | 验收口径 | W9.1c | open |
| A-OOO-02 | 三个取指遗留参数在新核恒不改变行为 | 契约（只克隆声明） | 兼容性 | W9.0c | open |
| A-OOO-03 | 分支误预测惩罚按 **10 拍** 记账 | 流水级推演 | CPI 预算 B1 | W9.3c | open |
| A-OOO-04 | 12 级内每级 ≤14 FO4 可达 | 结构估算 | 是否需加级 | W9.7 | open |
| A-OOO-05 | PRF_INT=192 + 水位 8 ⇒ 在飞窗口 184 | 守恒算术 | ROB 利用率 | W9.2a | open |
| A-OOO-06 | free list 用 FIFO 环、快照只回卷 `head` | 正确性推演（位图会泄漏） | 回滚正确性 | W9.2a | open |
| A-OOO-07 | CP 池 64 项；VEC 快照 W9.5 前不建 | 面积估算 | 面积/回滚 | W9.2a | open |
| A-OOO-08 | ROB 项 453 bit 可接受；必要时压缩 `rob_pc` | 面积估算 | 面积 | W9.7 | open |
| A-OOO-09 | PRF 写用 `epoch` 门控即可丢弃被冲刷写 | 唯一性推演 | 正确性 | W9.3a | open |
| A-OOO-10 | L1I 双 tag 口换回 12–18% 的 fetch slot | 结构推演（无实测） | 面积/前端吞吐 | W9.1a | open |
| A-OOO-11 | 误预测时对 TAGE 做**投机更新** | 收益推演 | 精度 | W9.6a | open |
| A-OOO-12 | RAS 只回卷 `sp`、不回放内容 | 结构与正确性推演 | 返回地址正确性 | W9.1b | open |
| A-OOO-13 | 6 宽提交必须配 16 项 trace 重放队列 | 契约位宽锁死（2 bit） | 观测正确性 | W9.2b | open |
| A-OOO-14 | CP 快照池落 SRAM（1024 bit 宽 × 64） | 面积/多口需求 | 面积/时序 | W9.2a | open |
| A-OOO-15 | L1D 按 `PA[5]` 分 bank + 同 bank replay ≤3% | 访问模式推演 | load 吞吐 | W9.4b | open |
| A-OOO-16 | `fence`/`sfence.vma`/`satp` 用派发屏障而非 LSQ 后缀冲刷 | 复杂度对比 | 串行点开销 | W9.5a | open |
| A-OOO-17 | CSR 指令在退休点（`is_aged`）执行 | 语义约束（不可投机读） | 串行点/CPI B6 | W9.5a | open |
| A-OOO-18 | CoreMark 下 2 load/拍可被吃满（不长期空转） | 访问模式推演 | B5 预算 | W9.4a | open |
| A-OOO-19 | TAGE-SC（6 表 + SC）能把 `dir_bad` 压到 ≤4% | 文献经验值 | B1 预算 15% | W9.6b | open |
| A-OOO-20 | 各切片的 i10 区间（`waves.md` §2）成立 | 结构推演 | 里程碑预测 | 每片 | open |
| A-OOO-21 | LDQ 48 = 2 load/拍 × L2 延迟 ~24 拍 | 算术 + 现存 `L1D_MSHR` 经验 | 缺失期吞吐 | W9.4a | open |
| A-OOO-22 | store drain 1 条/拍足够（CoreMark store 密度 ~1/8） | 算术 | WBUF 压力 | W9.4b | open |
| A-OOO-23 | FP/VEC 单飞（各 1 项在飞）对 CoreMark 无影响 | 指令占比（≈0） | FP 性能 | W9.5b | open |
| A-OOO-24 | 新增 `rtl/common/openpif_ooo_params_pkg.sv` 不触老核 | 包独立性（无消费者） | 老核可交付 | W9.0c | open |
| A-OOO-25 | 端口机检走文本抽取 + 绑定 lint（本机无 XML） | 实测（Verilator 5.054 无 `--xml-only`） | 契约机检有效性 | W9.0c | open |
| A-OOO-26 | CP 池 64 项在「组均 ≥3 条」时不成为瓶颈 | 算术（192/3=64） | S7 停顿 | W9.2a | open |
| A-OOO-27 | CPI 预算各行（0.057/0.050/0.100/0.050/0.030/0.020/0.069）的分配 | 目标分摊（非实测） | 全盘性能 | 全波 | open |
| A-OOO-28 | GHR 存 FTQ（64 组）不存 ROB，训练按 `fg_id` 回读 | 深度算术（192/3≈55 ≤ 64） | 训练正确性 | W9.6a | open |
| A-OOO-29 | FP PRF 取 96（参考采纳值 64） | ptag 编码余量 | FP 区面积 | W9.7 | open |

---

## 2 逐条

### A-OOO-01 「组率 ≥1.9 组/拍」= 32B 块交付率

- **断言**：`plan/ongoing/w9_ooo_refactor.md` §3 的 W9.1 判据「喂给后端的组率 ≥1.9 组/拍」
  落地为探针 `fe_blk_cnt ≥1.90`（每拍交付 32B 块数），而不是「6 uop 的组数 ≥1.9/拍」。
- **依据**：若「组」指 6 uop 的取指组，1.9 组/拍 ⇒ 11.4 条指令/拍，超过 6 宽译码能力
  （11.4 > 6），在算术上不可能；而 `architecture.md` §0.3 只需 ≥1 组/拍。CoreMark 需要
  3.33 条/拍 ⇒ 0.85 组/拍（组均 3.5 条）。故 1.9 只能是块率。
- **影响面**：W9.1c 的验收口径。若编排者原意是「指令组率」，则该判据需改成 `fe_fg_cnt ≥0.85`
  并把 `fe_blk_cnt` 目标降为 ≥1.9 仍成立（本设计两个探针都报，见 `waves.md` §4.2）。
- **验证**：W9.1c 的 `fe_blk_cnt`/`fe_fg_cnt` 两行进 `summary.tsv`；两个阈值同时满足即两种
  读法都成立。

### A-OOO-02 三个取指遗留参数在新核恒不改变行为

- **断言**：`IF_BLK_BUF_EN`、`L1I_REFILL_DEPTH`、`L1I_DUAL_BEAT` 在新核声明同名同默认值，
  但不接线（新前端恒为流水化多块在飞 + 双拍 refill）。
- **依据**：C1 要求参数表逐条克隆；而这三个参数描述的是老 IFU 的可选优化，新前端把它们变成
  唯一路径。若强行接线，`IF_BLK_BUF_EN=0` 会要求新前端退回「块内不缓冲」——不存在对应结构。
- **影响面**：外部（TB/cluster）传非默认值时行为不变，与老核不同。仅影响「用参数做 A/B」的场景。
- **验证**：W9.0c 的 `utils/ooo_port_check.py` 比对**elaborated 端口集合/方向/位宽**与参数表，不比对行为；
  另加一条 lint 注记（`/* verilator lint_off UNUSEDPARAM */` + `@spec-why` 注释）。

### A-OOO-03 分支误预测惩罚 = 10 拍

- **断言**：从分支在 S9 发射，到正确路径后继指令在 S9 发射，间隔 10 拍。
- **依据**：S9 发射 → S10 取操作数并比较 → 当拍末 redirect → S11 拍 S1 用新 PC 取指 →
  S1..S9 共 9 级 → 后继在 S9 发射。故损失 10 个发射槽。
- **影响面**：CPI 预算 B1（`0.04 × 1/7 × 10 = 0.057`）。若实际是 12 拍，B1 变 0.069（+3% CPI），
  必须从 B7 余量里补。
- **验证**：W9.3c 的 `br_redir_latency` 探针（分支发射拍 → `redir_vld` 拍）必须 ==1；
  再用 `[M1W]` 的分支统计反解实际惩罚（`Σ mispred × 实际空拍`）。

### A-OOO-04 12 级内每级 ≤14 FO4 可达

- **断言**：`architecture.md` §2.1 的级划分在目标工艺下不需再加级（除 §11 列的 S9 例外）。
- **依据**：按每级的操作数（单 SRAM 读、6R6W RAT、24 项优先树）与常见实现经验估算，均落在
  12–14 FO4。
- **影响面**：若某级超预算，只能加级（+1 拍依赖、+1 拍分支惩罚）或拆逻辑。**不影响 CoreMark/MHz
  的分母**（拍数），但会改惩罚。
- **验证**：W9.7 之后在 <EDA_NODE> 跑一次 DC 综合 + `synth_gate.md` 的 WNS 判据（W9 内**不做**，
  只登记）；本机无法验证，标注为 open。

### A-OOO-05 PRF_INT=192 + 水位 8 ⇒ 在飞窗口 184

- **断言**：INT 在飞目的寄存器数最多 `PRF_INT_N − FL_LOW_WMK` = 192 − 8 = **184**（包内现值），
  因此 ROB=192 的实际占用上限是 184（当每条指令都写 INT 目的时）。
- **回退档**：若实测 `fl_low` 造成的停拍偏高或出现「分配 6 条但只剩 5 个」的临界，把水位抬到
  16/32 —— 那是更保守的方向（窗口变小），不是更激进，故回退档数值更大。
- **依据**：RISC-V 每条指令至多 1 个 INT 目的；PRF 必须为每个在飞目的提供唯一物理寄存器
  （否则换名失效）。留 32 个余量给「退休释放滞后于分配」的窗口。
- **影响面**：`rob_full_cnt` 会先被 `fl_low` 挡住。若实测 `rn_stall` 主要由 `fl_low` 贡献，
  应把 `PRF_INT_N` 加到 224 或把水位抬到 16/32（参数表有档）。
- **验证**：W9.2a 的 `rn_stall_cnt` 三原因分解；`fl_low` 占比应 ≤`rob_full` 的一半。

### A-OOO-06 free list 用 FIFO 环、快照只回卷 `head`

- **断言**：物理寄存器自由表用 FIFO 环形（`head` 分配 / `tail` 退休归还），checkpoint 只存
  `head`；回滚时**只回卷 `head`，`tail` 不动**。这样「快照后退休归还的 ptag」不会泄漏、
  被冲刷的分配会重新可用。
- **依据**：老核用位图 + 反向走查。位图快照无法区分「快照后被退休归还的 ptag」，恢复后该
  ptag 永远标记为忙 ⇒ 泄漏；而纯走查在 192 项窗口下最坏 32 拍。FIFO + 只回卷 `head` 同时
  解决两条（既不漏也不重）。
- **影响面**：正确性关键路径。若实现成「`head` 与 `tail` 都回卷」，会漏掉退休归还 ⇒ ptag 泄漏
  ⇒ 最终 `fl_low` 永久停 S7（死锁）。
- **验证**：W9.2a 的 `freelist_err`（守恒断言：`cnt_* + 在飞已分配 ≡ PRF_*_N`）必须恒 0；
  另加一条长跑用例（CoreMark i1）结束时 `cnt_* == PRF_*_N − 32`（架构寄存器占用）自检。

### A-OOO-07 CP 池 64 项；VEC 快照 W9.5 前不建

- **断言**：checkpoint 池深度 64（每取指组 1 项），快照含 INT/FP/VEC 三套 RAT；
  W9.5 之前 `cp_rat_vec` 可由参数关掉（省 288 bit/项）。
- **依据**：ROB 192 / 组均 ≥3 条 ⇒ 最多 64 个组在飞。CP 池满时停 S7（功能正确，只损性能），
  所以深度是性能参数不是正确性参数。
- **与 WBS「6 checkpoint」的对账**：WBS §2 与 `param_baseline.md` §10.3 都写
  「6 个 checkpoint」。6 项只覆盖 6 个取指组（组均 3.5 条 ≈ 21 条），**盖不住 192 项 ROB**：
  更老的冲刷只能走 ROB 反向走查（最坏 32 拍）。因此本设计把 6 当**最低档**（= 纯走查兜底，
  `architecture.md` §4.3 已给代价），目标档取 64（全覆盖、恢复 1 拍）。这是唯一一处「采纳值 >
  WBS 字面值」的参数，理由是可测的：`cp_full_cnt` 与冲刷恢复拍数（`cp_restore_lat`）。
- **影响面**：面积（64×1024 bit ≈ 8 KB SRAM）。若面积吃紧，降到 32（组均 6 条时才满）。
- **验证**：W9.2a 的 `cp_full_cnt ≤1%`；面积在 W9.7 的 synth 报告里核（登记 open）。

### A-OOO-08 ROB 项 453 bit 可接受

- **断言**：ROB 用触发器阵列（需要 6 读 + 6 写 + 4 走查读 + head），453 bit × 192 ≈ 87 kbit。
- **依据**：多口小容量只有 flops 可实现（SRAM 端口数不够）。87 kbit 触发器在 6 宽核的合理量级。
- **影响面**：面积与功耗；若超预算，按 §11 清单把 `rob_pc`(64) 换成 `fg_id`(6)+`slot`(3)，
  省 55 bit/项（≈10.5 kbit）。
- **验证**：W9.7 的 synth 面积报告；i10 不变（±0.5%）作为「只改面积不改行为」的判据。

### A-OOO-09 PRF 写用 `epoch` 门控丢弃被冲刷写

- **断言**：每个写口带 2 bit `epoch`，回滚时 `epoch+1`，不匹配的写直接丢弃。ptag 唯一性 +
  epoch 足以保证被冲刷指令的结果不会污染重新分配的 ptag。
- **依据**：被冲刷 uop 的 ptag 会回到 free list 并被更年轻 uop 重新分配；若旧结果迟到写，
  会覆盖新值。epoch 只需覆盖「结果在途窗口」（S11→写口，≤2 拍），2 bit 足够（同一 ptag 在
  2 拍内被重新分配且其消费者已执行的概率极低，但 epoch 直接排除）。
- **影响面**：正确性（隐蔽型 bug：只在精确冲刷 + 快速重分配时出现）。
- **验证**：W9.3a 的定向 TB（冲刷后让同 ptag 重新分配 + 迟到写）必须无污染；
  `prf_conflict_err == 0`。

### A-OOO-10 L1I 双 tag 口换回 12–18% 的 fetch slot

- **断言**：复制 tag 阵列（2 份）比「同 64B 行双块」多取回 12–18% 的 fetch slot。
- **依据**：taken 分支落到非 64B 对齐目标时，「同行限制」方案只能交付 1 块/拍。CoreMark 的
  状态机与矩阵循环块边界密集。
- **影响面**：面积（128 set × 4 路 × ~30 bit × 2）；若收益不足，退回 `L1I_2BLK_1TAG=1`
  （中间档），`fe_blk_cnt` 目标要相应下调到 ~1.7。
- **验证**：W9.1a 的 A/B 竞速（ST2）：两候选各跑 i10 + `fe_blk_cnt`，差值 <1% 就选省面积的。

### A-OOO-11 误预测时对 TAGE 做投机更新

- **断言**：S10 判定误预测时，用实际方向立即更新 TAGE/SC（不等提交）。
- **依据**：冲刷后紧接同一分支的概率高（短循环）；等提交会多错一次。投机更新的风险是被
  冲刷的更新污染预测器，但方向/目标本身是**已判定的事实**（不是猜测），只有「该分支后来因
  更老异常被冲刷」这一极小概率场景会写错，且下一次训练会纠正。
- **影响面**：`dir_bad`；若污染明显（`bpu_upd_overflow`/精度抖动），关掉投机更新（参数）。
- **验证**：W9.6a 的 `dir_bad` 与 `sc_correct_cnt`；A/B 对比开/关投机更新。

### A-OOO-12 RAS 只回卷 `sp`、不回放内容

- **断言**：RAS 的投机深度 `sp` 随组写进 FTQ（`fg_ras_sp`），冲刷时只把 `sp` 回卷，
  不恢复栈内容。
- **依据**：RAS 内容是**推测性提示**，错了只影响预测（由 BTB/ITTAGE 与执行级修正兜底），
  不影响架构正确性。回放内容需要 32×64 bit × 64 组 = 太大。
- **影响面**：`ras_bad`（返回目标错率）。若 `ras_bad` 超 2%，改为「push/pop 只在提交时做」
  （精度更好但延迟更差）。
- **验证**：W9.6b 的 `ras_bad ≤0.02`；`m3_cov` 的深递归用例。

### A-OOO-13 6 宽提交必须配 16 项 trace 重放队列

- **断言**：内部提交 6 宽，而外部 `o_retire_num[1:0]` 只能表达 0..3、`o_retire_grp_*` 只有
  `RETIRE_W=4` 槽 ⇒ 必须用重放队列把每条退休指令**恰好上报一次**。
- **依据**：契约克隆锁死位宽；截断会丢指令（`[M1W]` 与 ISS 对拍失真）；把提交压到 3 会违反
  退役率 2.66/拍（`architecture.md` §0.3）。
- **影响面**：观测正确性 + 一个 16 项 FIFO 的面积。均值 2.66 < 3 ⇒ 稳态不背压。
- **验证**：W9.2b 的 `trc_in_cnt == trc_out_cnt` + 逐条 PC/insn 序列与老核同序 diff。

### A-OOO-14 CP 快照池落 SRAM（1024 bit 宽 × 64）

- **断言**：995 bit 的快照用 1 写 2 读的 SRAM（`openpif_sram_beh`）实现，不用触发器。
- **依据**：64×995 ≈ 64 kbit 触发器过重；快照只需「建（1 写）/恢复（≤2 读）」。
- **影响面**：面积/时序；SRAM 读延迟 1 拍正好落在「组边界恢复 1 拍」的预算内。
- **验证**：W9.2a 的 `cp_full_cnt`、恢复路径 1 拍（探针 `cp_restore_lat == 1`）。

### A-OOO-15 L1D 按 `PA[5]` 分 bank + 同 bank replay ≤3%

- **断言**：两个 load 同拍访问时，只有落同一 32B bank 才 replay；CoreMark 的顺序访问下
  replay 率 <3%。
- **依据**：数组遍历/链式访问的地址差通常 ≥8B 且跨 bank；真双端口 SRAM 面积翻倍。
- **影响面**：load 吞吐（B5 预算 0.030）；若 replay 率高，改 bank 选择位或加第三 bank。
- **验证**：W9.4a 的 `ldq_replay_cnt ≤3%`；W9.4b 的 `l1d_bank_conflict`。

### A-OOO-16 `fence`/`sfence.vma`/`satp` 用派发屏障

- **断言**：这些 uop 在派发级阻塞更年轻的**访存类** uop，直到它到达 ROB 头并完成；不使用
  「LSQ 按 tag 丢弃全部后缀」的路径。
- **依据**：按 tag 丢弃需要在 LSQ 做全量 CAM + 重放，复杂度与延迟都不对等；这类指令在
  CoreMark 中 <0.1%。
- **影响面**：串行点开销（B6 预算 0.020）。
- **验证**：W9.5a 的 `ser_stall_cnt ≤6%`；`m3_mem`（PTE→sfence→ld）用例 PASS。

### A-OOO-17 CSR 指令在退休点（`is_aged`）执行

- **断言**：CSR uop 在 IQ 里等到「到达 ROB 头且更老全退」才发射，单拍访问 `openpif_csr`，
  写 PRF 后次拍提交。
- **依据**：CSR 读值依赖当前特权态与更老指令的写；投机读需要版本化 CSR 或冲刷重放 ⇒ 等于重写
  `openpif_csr` 语义（违反「不重写语义」）。CSR 指令占比 ≈0.3%，串行化代价可忽略。
- **影响面**：B6 串行点预算；`mepc` 语义（异常在头部，PC 已知）。
- **验证**：W9.5a 的 `ser_stall_cnt`；`m3_csr_cov`/`m2_exc` 全 PASS；`csr_op_cnt` 与老核同用例同值。

### A-OOO-18 CoreMark 下 2 load/拍可被吃满

- **断言**：稳态下两个 MEM 口常常同时有可发射的 load（不会长期单口空转）。
- **依据**：CoreMark 的链表/矩阵循环有连续 load；OoO 窗口 184 条足够跨过依赖边界。
- **影响面**：B5（0.030）与 MEM 口利用率；若吃不满，`iss_lane_cnt_ge3` 会偏低。
- **验证**：W9.4a 的 `ldq_replay_cnt`、`port_mem_busy`（2 口同忙拍占比 ≥25%）。

### A-OOO-19 TAGE-SC（6 表 + SC）能把 `dir_bad` 压到 ≤4%

- **断言**：TAGE-SC 起步 **4 表**（历史 `{8,13,32,119}`，量级见 `param_baseline.md` §10.2），
  未达 `dir_bad ≤4%` 再增到 **6 表**（加 `{4,64}`，本仓自选）+ SC + 128 bit GHR，可在 CoreMark 上
  达到 `dir_bad ≤4%`（旧核 28.6%）。
- **依据**：TAGE 在分支密集的整数负载上的公开经验值（文献量级 3–5%）；本仓无实测。历史长度集合的
  4 个值取自 `param_baseline.md` §10.2 的基线档量级；`{4,64}` 两个扩展值是本仓自选。
- **影响面**：B1 预算（0.057）；未达则 7.0 不可能（0.376 CPI 里 15% 是分支）。
- **验证**：W9.6b 的 `dir_bad ≤0.04` + `tgt_bad ≤0.01`；若只到 5%，把差额记入 B7 并要求
  访存/前端补偿。

### A-OOO-20 各切片的 i10 区间（`waves.md` §2）成立

- **断言**：`waves.md` 给出的每片 i10 区间（12–25M → 9–14M → 6–8M → 3.6–5M → 2.6–3.4M →
  2.4–3.2M → 1.9–2.5M → ≤1.4286M）可达成。
- **依据**：由 CPI 预算（`architecture.md` §0.2）按「每片交付哪几行」分摊 + 老核同类结构的
  实测归因。**全部是 INFERRED**。
- **影响面**：里程碑预测；不影响正确性。
- **验证**：每片实测进 `baselines.tsv`；偏差 >15% 时在该片原地修（不改预算行，只改实现）。

### A-OOO-21 LDQ 48 = 2 load/拍 × L2 延迟 ~24 拍

- **断言**：L2 往返约 12–24 拍，2 load/拍下需要 ~48 项 LDQ 才能不因缺失背压。
- **依据**：`L2_TAG_LAT=1`/`L2_DATA_LAT=1` 但经 CIU→L2→AXI 的实际往返未在本仓实测到拍级；
  取 24 拍为保守值。
- **影响面**：LDQ 面积；若实际往返更短，48 可降到 40/32（参数表有档）。
- **验证**：W9.4b 的 `mshr_full_cnt`、`ldq_full_cnt`；实测 L1D miss 到 refill 的拍数
  （新增探针 `l1d_refill_lat`）。

### A-OOO-22 store drain 1 条/拍足够

- **断言**：WBUF 32 项 + 1 条/拍 drain 不会被 CoreMark 的 store 密度（~1/8）打满。
- **依据**：store 密度 1/8 → 稳态 0.33 store/拍（IPC 2.66）；1/拍余量 3×。
- **影响面**：`wbuf_full_cnt`；若打满，参数 `WBUF_DRAIN=2`（L1D 已有 1 写口，可扩 2）。
- **验证**：W9.4b 的 `wbuf_full_cnt ≤1%`。

### A-OOO-23 FP/VEC 单飞对 CoreMark 无影响

- **断言**：`iq_fp`/`iq_vec` 各只允许 1 项在飞（复用原阻塞式单元），CoreMark 无感。
- **依据**：CoreMark 是整数基准（FP/VEC 指令占比 ≈0）；ISA 完整性仍需保留。
- **影响面**：FP 密集负载性能（不在 W9 指标内）。
- **验证**：W9.5b 的 `i10 <= 1.05 × 上一档`（不得劣化）；`m3_fp_cov` PASS。

### A-OOO-24 新增 `rtl/common/openpif_ooo_params_pkg.sv` 不触老核

- **断言**：新包无任何老核模块 import，因此老核编译/时序/面积不变。
- **依据**：`openpif_params_pkg` 的零依赖约定（该文件头 §「本包不得引用任何 rtl/ 下其它文件」）；
  新包同样只被 `rtl/ooo/**` 引用。
- **影响面**：老核可交付性（DoD 0）。
- **验证**：W9.0c 的 D3（`git status` 空）+ 老核 14 例；`rg 'openpif_ooo_params_pkg' rtl/core rtl/cache`
  必须无命中。

### A-OOO-25 端口机检走文本抽取 + 绑定 lint

- **断言**：本机 Verilator 5.054 **不支持** `--xml-only`/`--xml-output`（实测报
  `%Error: Invalid option`），因此主判据改为「端口三元组逐条 diff（文本）+ 双实例绑定 lint」。
- **依据**：实测（2026-11-18）；机器上也无 slang/verible/sureflow/sv2v 可用。
- **影响面**：契约机检的有效性。文本抽取会漏掉「同宽不同类型」的问题 ⇒ 必须配绑定 lint
  （`interface.md` §4.2 通道 3）。
- **验证**：`utils/ooo_port_check.py --self-test` 负向自检（改 1 bit 必须报错）；每次 gate 都跑
  绑定 lint。

### A-OOO-26 CP 池 64 项在「组均 ≥3 条」时不成为瓶颈

- **断言**：CoreMark 的组均填充 ≥3 条（RVC 混排下 3.2–3.5），故 192/64 = 3 条/组是下限，
  64 项 CP 恰好覆盖 ROB 窗口。
- **依据**：`w9_ooo_refactor.md` §0 的「平均 3.5 条/组」（943k 组 / 3.30M 条）。
- **影响面**：`cp_full_cnt`；若组填充掉到 2.5 条，需要 77 项 CP ⇒ 需扩池或停 S7。
- **验证**：W9.2a 的 `cp_full_cnt ≤1%` + W9.1d 的 `dec_uop_per_fg ≥3.2`（两片联合判据）。

### A-OOO-27 CPI 预算各行的分配

- **断言**：`architecture.md` §0.2 的 7 行预算（0.057/0.050/0.100/0.050/0.030/0.020/0.069）
  是可达的分摊。
- **依据**：目标分摊，**非实测**。总量 0.376 由 1/2.66 反推，各行比例参考老核归因
  （`[CPI]`/`[LSU]`/`[BPU]`）与 12 级推演。
- **影响面**：全盘性能判断；某行超标会让另一行无余量（尤其 B3 依赖链 0.100 与 B7 余量 0.069）。
- **验证**：每波结束时用 `[CPI]`/`[LSU]`/`[BPU]`/`[M1W]` 同跑反解各行实际值，记
  `baselines.tsv`；连续两波某行超标 ⇒ 重分配预算并同步本文。

---

### A-OOO-28 GHR 存在 FTQ、不存 ROB

- **断言**：128 bit 的投机全局历史只存在 FTQ 项（`fg_ghr`，64 项），ROB 项只存 `rob_fg_id`；
  训练时按组号回读 FTQ。
- **依据**：ROB 192 项 × 128 bit = 24.6 kbit 的重复存储；而 FTQ 64 组 ≥ ROB 内最老组跨度
  （192 项 ÷ 组均 3 条 ≈ 55 组），组号回读一定命中。
- **影响面**：若组填充掉到 2.5 条，ROB 内最老组跨 77 组 > FTQ 64 ⇒ 回读失效 ⇒ TAGE 训练拿到
  错的 GHR（精度退化，不是功能错误）。
- **验证**：W9.6a 的 `bpu_upd_stale_cnt`（回读时 FTQ 项已被覆盖的次数）必须为 0；
  联合 W9.1d 的 `dec_uop_per_fg ≥3.2` 一起判。若不为 0，把 FTQ 加深到 96 或恢复 `rob_ghr`。

### A-OOO-29 FP 物理寄存器取 96（基线档为 64）

- **断言**：FP PRF 取 96 项（ptag 192..287），而 `param_baseline.md` §10.4 的基线值是「FP 64 项不变」。
- **依据**：9-bit ptag 有 352 个可用值，INT 192 + FP 96 + VEC 64 = 352 恰好用满；CoreMark 不含 FP，
  两种取值对 i10 等价，但 96 给后续 FP 密集负载留余量，且不改 ptag 编码。
- **影响面**：FP 区面积（32 项 × 64 bit ≈ 2 kbit，可忽略）。若后续要压面积，降到 64 不需要改
  编码（只需把 `PRF_FP_N` 改小并让 FP ptag 上限跟随）。
- **验证**：`m3_fp_cov` PASS；W9.7 面积报告里 FP 区占比 <1%。

## 3 阻塞性假设（不验证不得收片）

| 编号 | 阻塞哪个切片 | 为什么阻塞 |
|---|---|---|
| A-OOO-06 | W9.2a | 回滚机制错了会静默泄漏 ptag → 长跑死锁 |
| A-OOO-09 | W9.3a | 迟到写污染只在精确冲刷时复现，靠回归抓不到 |
| A-OOO-13 | W9.2b | 观测丢指令会让 `[M1W]` 与 ISS 对拍失真，之后所有性能数字不可信 |
| A-OOO-25 | W9.0c | 机检失效 ⇒ 后续所有「端口一致」的结论都是空话 |
| A-OOO-01 | W9.1c | 口径错了会让前端验收虚高/虚低整档 |

其余假设（`open`）按各自切片的探针观察；被实测推翻时，**改实现或改参数档，不改判据**
（W9 §1 C4 禁退），并在本文件把状态改成 `closed`（附实测证据链接）。

## 4 追加（W9.1d 反馈，2026-11-18）

### A-OOO-30 一条指令 = 一条 uop（前端不做拆分）

- **断言**：`uop_t` 无「拆分子项/第二目的」字段，AMO/LR/SC 与厂商 pair 语义不在前端拆成多条 uop，由执行单元按 `uop_op`/`uop_fu` 内部展开。
- **依据**：`interface.md` §2.2 只有单一 uop 结构；waves §2.14 把 AMO 定为 LSQ 单飞。
- **影响面**：dec 输出条数 = 指令条数；rename/IQ 不用处理半条指令；执行单元承担展开成本。
- **验证**：W9.3 的 MD/ALU 单测需覆盖 pair 语义；若发现执行单元内部展开导致发射口长期占用，再提「加字段 + 前端拆分」方案（须改 `interface.md` 并全量重编）。
- **状态**：`decided`（契约已写入 `interface.md` §2.2a）。

### A-OOO-31 iTLB 的 ASID/priv 输入缺口（W9.1c 报）

- **断言**：`openpif_ooo_fetch` 输出 `itlb_req_asid/priv` 但端口表无对应输入，当前用 M 模式常量。
- **影响**：S 模式地址翻译会错；W9.5 接 MMU 时必须从 `openpif_csr` 引 ASID/MODE 到 fetch（或在 `ooo_tlb_shim` 统一注入）。
- **验证**：W9.5 的 `m3_mem`/分页用例；未接前只允许 M 模式跑定向用例。
- **状态**：`open`（top 接线项，归 W9.5）。

### A-OOO-32 新核 CMO / sync 的语义边界（W9.2a 报）

- **断言**：新核 `openpif_ooo_dec` 把 `openpif_xt_is_cmo/is_cache` 一律映射为 `CLS_SER + FT_FENCEI`（`dec.sv:766-773`）⇒ `th.dcache.call/iall/cpa…` **只冲前端**，不含 D 侧 clean/invalidate；`th.sync` 只当 AGED 屏障（语义上够用）。
- **影响**：CoreMark 不触发 CMO，故不影响计分；但任何依赖 `th.dcache.*` 刷 D$ 的软件在新核上行为不完整。
- **验证/收口**：新核接 CMO 通路时（排空 → L1D cacheop → 完成）再升级；在那之前 README 与 `interface.md` MUST 明写「新核 CMO 仅作屏障，不刷 D$」。
- **状态**：`open`（W9.5+ 收口）。

### A-OOO-33 CIU 首笔 CMO 的 PA 取到上一笔（reuse 块既有缺陷）

- **现象（OooMemIf 实测）**：`rtl/ciu/openpif_ciu.sv:286-296` 的 CMO 请求 mux 在「挂起→发出」那拍用的是**上一笔**的 `cmo_pa_q/cmo_sub_q/cmo_own_bank`（复位后为 0），而握手判据用的是 `cmo_pend_pa[6]` ⇒ 复位后首笔 CMO 实际发到 PA 0。
- **影响**：单 hart、m1_boot 无 CMO ⇒ 当前不影响启动；cluster/一致性阶段与任何依赖 `th.dcache.*` 刷 D$ 的软件必须复核。
- **处置**：`rtl/ciu/**` 属 reuse（§1.4 不改），本波只登记；接 CMO 通路（W9.5+）时按需修或改由 mem_if 侧规避。
- **状态**：`open`（登记，未修）。

### A-OOO-34 新核 L1D 受害脏行只写回低 32B（逐出数据丢失）

- **现象（OooDcacheWbFix 实测）**：`rtl/ooo/lsu/openpif_ooo_dcache.sv` 的受害脏行写回只把 `dat_q[255:0]`（64B 行的**低 32B**）放进 wq，行上半 32B 不写回 ⇒ 逐出时丢数据。
- **影响**：任何写满 64B 行再被逐出的场景都会静默丢上半 32B。store-miss 路径有 L2 写分配兜底，逐出没有。
- **处置**：已派同一 owner 按「16B 窗口」口径补修（4 窗口全发 + TB 用例 + 反向注入必红）；修好前不得用新核跑任何会触发逐出的长用例。
- **状态**：`closed`（`328b8ee1`：wq 表项 512 bit 整行快照，一行 4 个 16B 窗口全写回；unit 103 checks）。

### A-OOO-35 新核 L1D 逐出写回用了「即将装入的新行 tag」

- **现象（OooDcacheWbFix 实测，与 A-OOO-34 同路径）**：`wq_push_pa = {inst_tag, inst_idx, 6'b0}` 取的是**正在装入的新行** tag，不是受害行 ⇒ 受害行数据被写到新行地址上，L2 侧静默覆盖第三行。
- **影响**：任何脏行逐出都会写错地址，且不会报错（L2 无 tag 校验）。比 A-OOO-34 更隐蔽。
- **修法**：改为 `{tag_q[victim_way][inst_idx], inst_idx, 6'b0}`；TB 的 L2 存储模型补 `l2mem_tag` 校验（原来只看 `PA[15:6]` 不查 tag，写错地址也能蒙对）。
- **状态**：`closed`（`328b8ee1`）。

### A-OOO-36 重定向分三类，只有「有后端项」的才冲后端（`redir_kind`）

- **起因**：原 top `flush_vld = redir_vld`，把 fetch 丢块修正（`redir_kind=1`）也当后端冲刷 ⇒ 已派发的 6 条被清出 IQ，而 `ext_flush_vld` 恒 0 ⇒ ROB 里 0..5 永不 done（实测 880 拍卡在 `head_q=9`）。
- **编码（`redir_kind`，2 bit）**：

| 值 | 名称 | 来源 | 有后端项 | 冲后端 |
|---|---|---|---|---|
0 | `REDIR_KIND_EXEC` | `alu_redir_vld`（分支/jalr 误预测） | 是（用 `br_upd_*`+`rdr_vec` 保留冲刷点本身） | 是 |
1 | `REDIR_KIND_FE` | `fe_redir_vld`（丢块/对齐后重取） | **否**（被丢块从未进后端） | **否** |
2 | `REDIR_KIND_ROB` | `rob_flush_vld`（trap/xret/走查） | 是 | 是 |

- **约束**：新增 kind 时必须回答「该重定向点在后端是否有对应项」，没有则不得冲后端。

### A-OOO-37 `uop_mem_idx` 承载 LDQ/STQ 槽号，IQ 必须原样保存

- **位宽**：`MEM_IDX_W = max(LDQ_IDX_W, STQ_IDX_W)`（不假设两队列槽号位宽相同）；load 用 LDQ 语义、store 用 STQ 语义，由 `uop_is_store` 分派。
- **为什么记**：IQ 把 uop 拆成字段表存、再由 `cand_iqe` 重组，**任何不在字段表里的 uop 域都会静默归零**——`uop_mem_idx` 于是恒 0，所有 load 抢 LDQ#0、所有 store 挤 STQ#0。
- **同批补齐的字段**：`insn`、`rs1_arch`、`exc_vld`、`exc_cause`。
- **已知仍丢（无消费者，不影响 m1_boot）**：`is_vec`、`uop_bp[1:0]`、`uop_port/slot`、`rd_arch`、`fg_id`、`rsv`。
- **规约**：往 `uop_t` 加字段时，MUST 同步检查 IQ 字段表是否有对应项，或在 pkg 注释写明「无消费者」。

### A-OOO-38 提交侧槽号映射用 rob_idx 索引表（不做槽号→rob 反查）

- **结构**：`mem_kind_q[rob_idx]` / `mem_slot_q[rob_idx]` 两张小表，分配拍按 lane **覆盖写**（无残留项），发射拍写 `uop_mem_idx`；提交拍 lane→rob_idx 查表进 pending 位图，按 LSQ 2 个口逐拍消费。
- **为什么不用槽号→rob 反查**：ROB 的 `cm` 结构没有槽号字段，反查需要额外全表扫描；而 rob_idx 是两端都天然有的键。
- **已登记 spec-gap**：LSQ 无 store-exc 写回口（其头注 gap 4），合成 done 的 store 其地址异常不会被 ROB 记 exc。

### A-OOO-39 新核 store 到达外部存储器：按 PMA 的 NC 旁路（与老核同源）

- **问题**：`openpif_l2` 的 `T_WB` 只做 `S_WBW` 就地合入并置 `MESI_M`（`rtl/l2/openpif_l2.sv:1468,1569,1189`），只有脏行逐出或 CMO clean 才走 `S_WBST→BIU`。小工作集用例（m1_boot）从不逐出 ⇒ store 永不写穿 ⇒ harness 的 tohost 监控（只认 dmem 写）看不到。
- **口径**：新 dcache 对 **PMA 判定为 NC 的地址**（`openpif_params_pkg::openpif_pma_nc_tab` + `SYSMAP_NC_W0`，覆盖 signature/tohost 窗口与 `S_NCR`）走 NC 旁路写穿；**其余地址仍是 write-back**，WBUF/写合并不关、cache 不改 uncached。
- **为什么这样而不是「store 全写穿」**：全写穿会让 CoreMark 的 store 吞吐退化（每次 store 一笔 L2/bus 事务），且与老核语义不一致；NC 窗口本来就是「不该被缓存」的地址。
- **反向注入**：`+nc_off` 关掉旁路（仅仿真）⇒ dcache unit 6 条 NC 断言必红。
- **状态**：`closed`（`60e97f38`，dcache unit 116 checks）。

### A-OOO-40 CP 池容量 63 < ROB 可容纳组数（已知上限，非静默）

- **现象**：checkpoint 池共 64 项，其中 63 为合法 id（`cp id ∈ 0..62`，`6'h3F` 是 `CP_NONE` 哨兵）。单指令组常见 ⇒ 同一时刻在飞组数可超过 63。
- **当前行为**：池满时**不停 S7**（`rn_rdy` 不含 `cp_full`），部分冲刷遇到无快照组时走「只有走查、无快照」路径，靠 `rb_uop.uop_rd_ptag` 打回 ROB 记录值；机检 `probe_rb_nocp_cnt`(rat I1) / `probe_flush_nocp_cnt`(rob) / I3（覆盖存活 cp）会**响亮告警**，不静默。
- **实测分布**：`m1_boot` / `m1_load_ext` / `m1_prefetch` = 0 次；4 个**基线本来就失败**的 smoke 用例仍有告警（`m1_csr_trap` 96、`m2_amo` 111、`m1_store_mix` 14、`m2_bf16` 85）。
- **彻底修法（未做）**：池满停 S7，该 stall 必须经 `rn_rdy` 回到顶层 `ren_ok`；难点是 `rn_rdy` 含 `fl_ready`（依赖本拍 uop）会形成 dec→disp→rat→dec 组合环，需把 `fl_ready` 的哨兵语义下移到 dec/disp（`rtl/ooo/frontend/**`）。
- **状态**：`open`（已知上限，有告警与台账；不影响已过的定向用例）。

### A-OOO-41 FP/矢量执行通路尚未实现（缺口，非范围外）

- **事实**：`smoke14` 中 `m2_fp`、`m2_fp_d`、`m2_nanbox`、`m2_bf16` 均 `FAIL 400000`。当前执行端口只实例化了 4 ALU + 1 MD + 2 MEM，**FPU/FMA/FDIV 与矢量通路尚未实现**。
- **口径修正（2026-11-18）**：这**不是**「设计上不支持」。`spec/design/prd_ooo.md` 明确要求 FP 在范围内：`REQ-OOO-023`（寄存器映射覆盖整数/浮点/向量三类）、`REQ-OOO-030`（FP 发射队列 ≥12）、`REQ-OOO-032`（FP 延迟不劣于复用单元）；W9 契约同样是 1 FALU + 1 FMA + 1 FDIV。因此这 4 例登记为**未实现缺口 + 指派**，不是范围外。
- **实现路径（待派）**：复用老核 `openpif_falu` / `openpif_fmau` / `openpif_fdsu`（`rtl/core/`，只读复用），新核侧新增 FP 发射口、FP PRF 分区与写回通道；注意 `REQ-OOO-023` 要求映射表覆盖三类，需先确认 RAT 的 fp/vec 映射是否已接（当前 `rat` 有 fp/vec 映射，但没有消费者）。
- **优先序**：先打通 M1 级基础面（`m1_rvc`、`m1_csr_trap`、`m1_fencei_basic`、`m1_store_mix`），再做 FP；FP 四例在回归统计中单列 `GAP_NOT_IMPL`，**不混算为 PASS/FAIL**。
- **状态**：`open`（缺口，已指派待做）。

### A-OOO-42 复位映射 ptag 的「初始就绪」走 late_wake，不在 IQ 内按 ptag 值判（备选 B 未实施）

- **问题**：RAT 复位映射 `x1..x31 → ptag 1..31`，这些物理号承载架构复位值，但没有生产者写回 ⇒ 若无「初始就绪」机制，任何读「复位后从未写过」寄存器的指令会永久等唤醒。
- **采用方案 A（现行）**：top 的 `ptag_done_q` 复位值把 int 复位映射段置 1；**取消 free 时清零**（free 后内容仍有效，清零会谎称无效并卡住回卷回来的号）；IQ 依赖 `late_wake` 在入队后 +1 拍把源置就绪。代价：+1 拍（仅首读），实测不死锁、无误唤醒（`init_ready` 用例 PASS 223）。
- **备选方案 B（未实施）**：IQ 增 `ptag_done_i[PTAG_N]` 端口，入队即置就绪。**否决理由**：IQ 内按「ptag ∈ 复位映射」判会在此号被重新分配给新写者后提前放行（读到旧值）；真正的判据只能是 top 的 `ptag_done_q`，而 B 只是把它多扇出 5×512 bit 换 1 拍。
- **禁止**：在 IQ/其他模块内复制「复位映射」这一事实作为就绪判据（第二套语义必然漂移）。
- **机检**：`init_ready` 用例（读 `x31/x30/x29`，`SIG[0]=SIG[1]=0`，`tohost=1`）；反向注入（去掉 `ptag_done_q` 复位圈）⇒ `RESULT FAIL`。
- **状态**：`closed`（方案 A）。

### A-OOO-43 新核 store→load 可见性：写分配 + 64B 行读口背压（W9.8）

- **现象（m1_rvc 实测）**：`sd 0x…38` / `sd 0x…40` 两笔 store 已提交，紧跟的 `c.ld` 读回 0。
- **根因（两条叠加）**：① 可缓存 store 缺失只把 32B chunk 直发 L2、**不在 L1D 安装行** ⇒ 同行年轻 load 必 recmiss 回填，而回填与该写落在**不同 bank 端口**，CIU/L2 不保证跨 bank 的顺序；② 回填装整行，若同行另一半 chunk 还有 pending store，会被回填装成旧值。
- **修法**：store 缺失改为 **L1D 写分配**（申请 MSHR → 回填 → 合入字节；并保留「该 chunk 写穿到 L2」以维持既有可见点语义）；读口在「WBUF/wq 里同 **64B 行**的未落盘写」时背压（`req_rdy=0`）。
- **机检**：`tb_openpif_ooo_dcache` 的 `D14`（含 `D14.2b` 同行不同 chunk 必被背压、`D14.5/6` 回读正确）；反向注入（去掉 `!wb_conf[p]`）⇒ `D14.2/D14.2b` 必红（已实测，checks 118）。
- **代价**：缺失 store 多一次回填（`m1_boot` 887→934、`m1_load_ext` 389→414 拍，`m1_prefetch` 不变）；升级路径 = store→load 前递，见 `architecture.md` §7.5a。
- **状态**：`closed`（正确性），性能为登记在案的权衡。

### A-OOO-44 老核 `openpif_lsu_m3` 的 RV64A（C2-2e 令牌/abort）未实现 —— 台账锁定，不实现

- **范围**：`verification/tb/unit/tb_openpif_amo.sv` 验的是 **`rtl/core/openpif_lsu_m3.sv`**（老核 reuse 件），**不是**新核 `rtl/ooo/lsu/**`；新核 AMO 落地（LSQ 99 checks）与它无关。
- **7 条已知失败 / 5 个编号**（集合已锁定，变化即 `rc=1`）：

| 编号 | 一句话 |
|---|---|
| `T12 翻译异常应有 o_exc` | 翻译失败根本没报异常（`o_exc` 未拉高） |
| `T12 L1D 请求数 2≠0` | 翻译异常之前仍发出 2 笔 L1D 读 |
| `T12 内存不变` | 该笔 AMO 仍改写了内存（`a0a0…5a5a…`） |
| `T15b 令牌获得后 RMW 结果 0≠1` | 持令牌后的完成路没有（`o_amo_req_vld` 全文无赋值） |
| `T15c 内存未更新` | 同上（`0x1234…de00 ≠ 2`） |
| `T16a abort 未拉高` | `o_amo_abort` 未实现 |
| `T16b abort 场景未报异常` | 同上连带 |

- **已销账**：`T16c`（abort cause 7≠5）—— 期望改 7 且加 `if (exc)` 门控；真值等 C2-2e 落地后才有效。
- **两处「假绿」（比红灯危险，必须记账）**：`T15a`（等令牌期间零 L1D 请求因为 `o_amo_req_vld ≡ 0` ⇒ 等待循环零迭代，**根本没测**）；`T12-cause`/`T16c-cause`（`run_txn` 无条件采 `o_exc_cause`，必须 `exc=1` 才有效 ⇒ 单改期望值会把红变成假绿）。
- **登记方式**：`run_amo_legacy_unit.sh` 集合一致时返回 **77（SKIP）** 而非 0 —— `utils/unit_all.sh` 的映射是 `0)PASS 77)SKIP 2)ENV *)FAIL`，返回 0 会让「有 7 条红的 TB」显示成 **PASS**；77 显示 **SKIP**，既不伪装成绿、也不染红 `all_cases_gate` 的 unit 组。少一条/多一条 ⇒ `rc=1`；修好 ⇒ `rc=0` 并提示销账。
- **决策**：**不实现**（与新核交付无关；改老核 LSU 会动摇已绿的 M1–M4 证据，需单独立项）。
- **状态**：`open`（已锁定、已消噪、不实现）。

### A-OOO-45 `wb_epoch` 被硬接 `2'b00` —— 写回代际过滤**当前恒不生效**（假保证）

- **事实**：`rtl/ooo/exec/openpif_ooo_ex_alu.sv` 把 `wb_epoch` 接成常量 `2'b00`，而 `exec/openpif_ooo_prf.sv` 用 `ep_stale`/`wr_ok` 做跨世代过滤 ⇒ **过滤器始终是空转的**。
- **后果**：被冲刷 uop 的**迟到写回**仍会落入 PRF 并置 `ptag_done`；`m1_csr_trap` 的「读到沿前值」只是被 PRF 同拍同址 bypass **掩盖**，代际问题本身未解决。
- **为什么必须记账**：这是「注释/参数说会自动过滤、实现里恒 0」的第三例（前两例：`trap_vector`/`priv` 被 tie 常量、"14 条 PINMISSING 清成 0/0"；`ptag_done` 在 free 时清零 ⇒ 谎称内容无效）。**机制存在 ≠ 机制生效**。
- **接线时 MUST 同时做**：`uop_epoch` 必须进 **`qy_ooo_iq_t` 的字段表**（IQ 把 uop 拆字段存、再重组；未登记字段会被静默归零 —— 与 `uop_mem_idx` 同一类坑，见 A-OOO-37）。不做这一步，epoch 会在 IQ 内变成常量。
- **状态**：`open`（已批准与 PRF bypass 同批实施；修复前不得在任何报告中声称"代际过滤有效"）。

### A-OOO-45 补记：`dec` 的 epoch 行**故意暂缓**（三处计数器未统一）

- **现状**：`rtl/ooo/frontend/openpif_ooo_dec.sv` 里 `uop[i].uop_epoch = 2'b00;` 是**有意**的（注释已写），不是漏改。
- **实测原因**：接上 `g_q.fg_epoch` 后，`prf.sv` 的 `ep_stale = ((ep_q - wr_epoch) & 3) == 1` 会在**同一个共享 epoch 计数器**下把**合法写**也过滤掉 ⇒ 静默丢写。
- **前置条件（接线前必须做）**：统一三处计数器语义 —— fetch 的 `blk_epoch`、ROB 的 `epoch_q`、uop 的 `epoch` 必须**同源**，且只在「冲刷点之后」+1。三者未统一前保持 0（与 `ex_alu`/`ex_md` 旧 tie 一致），避免静默丢写。
- **结论**：`wb_epoch` 通路（pkg 字段、IQ 四段、iss 回填、ex_alu/ex_md 输出）已就位但**源头仍是常量**；「跨世代过滤生效」这件事仍为 `open`。**不得**在任何报告里称其已具备代际保护。

### A-OOO-46 同一 ptag 多世代复用 → 疑似「在飞写者共用物理号」（**已于 2026-11-18 部分撤回**）

> **撤回部分**：`OooRvcFence` 的构造性机检（freelist 空闲集位图 `free_bit_q` + `probe_dup_alloc_cnt`，
> 判据=「把当前并不空闲的号分配出去」）在七例上 **0 触发**，且 `rn_old_ptag` 的组内前递经 RN17
> 证明本就正确 ⇒ **「同号被重复发放 / 环内多份副本」的说法不成立**。`cm_old=167` 与 `rat=171/172/177`
> 的差异是 **restore 回卷后的合法现场**。保留的价值：那套机检本身（新增探针不会再静默）。
> 真正的卡死链路见 A-OOO-47。


- **现象（`m1_store_mix` 实测，`OooMulDiv` 逐拍取证）**：ptag **167** 的曲线
  `c=2497/2513/2529 ALLOC → c=2538 WB → c=2558 FREE`、`c=3036/3053/3099/3112 ALLOC → c=3124 WB → c=3142 FREE`、`c=3591/3607/3621 ALLOC → c=3635 WB → c=3685 FREE`、`c=4186/4202/4218/4234 ALLOC → 之后无 FREE` —— **每轮 3~4 次 alloc 只 1 次 free** ⇒ free ring 里有同号多份副本。
- **FREE 现场**：`cm_old=167` 但此刻 `rat[rd]` 已是 171/172/177 ⇒ **同一号被重复归还**（`rn_old_ptag`/`alloc_old_ptag` 取值有误：组内更老 lane 写过同一架构号时，old 应取那个 lane 的 **old**，不是 RAT 当前值）。
- **后果**：多个在飞写者共用同一物理号 ⇒ 最后一次 alloc 把 `ptag_done` 清 0，而其写者排在被混淆的消费者后面出不来 ⇒ 消费端永久 `cand_vld=0`（`m1_store_mix` 的 `0x800044f8`）；`m1_csr_trap` 里 ptag 32 的 12 次 free 曲线同型 —— **两者是同一 root cause，不是一个问题的两个表现**。
- **机检（必须补，比事后 VCD 便宜）**：freelist 在 alloc 时若该号仍在飞（`flight` 位图/在飞集）⇒ `probe_dup_alloc_cnt++`，非致命日志 `[ooo W9.8 DUP-ALLOC]`（gate 已把 `[ooo W9.8 …]` 前缀接成判据）。
- **状态**：`open`（rename/freelist 域）。

### A-OOO-47 【已关闭 2026-11-18】LSQ「环+空洞」导致分配覆盖在飞项（原假设「跨模块 keep-window 不一致」被证伪）

- **现象（`m1_store_mix`，`OooMulDiv` 逐拍取证，HEAD `21a29963`）**：
  ```
  c=2987 PUSH  消费者 store 入 MEM IQ（rs2=ptag167 未就绪）；生产者 load rdy=110 已就绪
  c=4236 ISSLD port=5 rdpt=167 midx=37     ← ISS 正常授出
  c=4237 LSQ   p=0 isld=1 midx=37          ← LSQ 正常收下
  c=4234 之后该 ptag 再无 WB
  c=5800 LDQ 19 项全部 iss=1/done=1，**无任何 rdpt=167**（槽 37 已不在）⇒ 项被杀且未写回
  ```
  同时它的 ROB 项（head=30）与消费者（rob=31，仍在 MEM IQ）都活着 ⇒ **ROB head 永不 done**。
- **定性**：不是 late-wake 丢唤醒（`alloc_now=1/late_set=0` 的入队拍判据正确）、不是 ptag 副本（A-OOO-46 已撤回）。
  是**「ROB 保留、LSQ 杀掉」的窗口不一致**。
- **头号嫌疑**（`lsu/openpif_ooo_lsq.sv:207`）：
  `flush_kill_seq = !flush_seq_vld || seq_younger(s, flush_seq)` —— `flush_seq_vld=0` 退化成**全杀**。
  top 侧 `flush_seq_vld = rob_flush_keep_vld`（`openpif_core_ooo.sv:2834`）；只要出现一拍
  「`flush_vld=1` 而 `rob_flush_keep_vld=0`」而 ROB 实际保留非空窗口，LSQ 就清空、ROB 留项。
- **第二嫌疑**：`seq_younger` 的半区间假设（`d != 0 && !d[SEQ_W]`）。回卷后若冲刷点与目标项跨越
  半区间，比较结果翻转 ⇒ 保留窗口内的项被判「更年轻」而杀掉。
- **严重度**：死锁类，与具体用例无关；任何「无 seq 的冲刷」都可能复现，比 `m1_store_mix` 单例严重。
- **修复方向**：① `flush_kill_seq` 的 `!flush_seq_vld` 分支改成**保留**（无 seq 信息时宁可不杀，靠
  ROB 侧后续冲刷补齐）——前提是确认 `flush_seq_vld=1` 的路径能覆盖外部/异常冲刷；或 ② top 恒给
  `flush_seq_vld=1` 且 `flush_seq` 对「全杀」给出真正的窗口末项（最老项之前的 seq）。
- **机检（跨模块，放 top 汇总或 IQ）**：flush 拍若 ROB 保留 `rob_idx`，则 IQ/LSQ 不得杀同 `rob_idx`
  ⇒ 逐拍比对，命中 `[ooo W9.8 KEEP]`。
- **状态**：`open`（`lsu/**` = `OooMemAmo`；`OooMulDiv` 可配合出波形）。

**根因（`OooMemAmo`）**：LDQ/STQ 是「环 + 占用数」，冲刷只杀一部分项 ⇒ 环上出现**空洞**；`room = DEPTH - cnt`
说有空位，而 `tail` 可能正指向一个**仍有效**的项 ⇒ 分配分支把它**覆盖**（该 load 已认领、未完成、
没有任何写回）⇒ ROB 项永不 done。这正是 `rob30 / ptag167 / 槽37` 的形态。
**修法**：分配点改为「从 `tail` 起环扫到的第一个无效槽」（`ldq_pick_slot`/`stq_pick_slot`），
`*_alloc_idx` 与写入分支同拍同值；占用数改为**由 vld 位图现算**（LDQ/STQ 皆是），消除增量漂移。
**证据**：`m1_store_mix` 的 `stq_cnt 漂移` 命中 **395 601 → 0**；`[ooo W9.8 LSQ-CNT]` /
`[ooo W9.8 LSQ-LOST]` 在九例 + 两个 unit TB 全 0 命中；`m2_amo` PASS 5404。
**被证伪的三个假设（保留以免重走）**：① LSQ 杀 ROB 保留项（seq 域两端机检 + 严格年轻口径已排除）；
② ptag 重复分配（`DUP-ALLOC` 0 触发）；③ seq 域不同源（`rank==lane` + dec 输出形状机检）。
**遗留**：`m1_store_mix` 仍 TIMEOUT，`LSQ-LOST` 0 命中 ⇒ 归「矩阵扫描/比较看不见」一类（`[ooo W9.8 LSQ-SCAN]` 在查）。

### A-OOO-48 LDQ 表项的 `seq` 是**上一次占用的残留值**（分配没把 seq 写进选中槽）

- **现象（`m1_store_mix`，`OooMemAmo` 的 `[LSQ-DEP]` 探针，非 W9.8）**：
  ```
  [LSQ-DEP] c=4256 kind=LD slot=37 rob=30 seq=ff1 ptag=167 free=0 kill=1 pushq=0
  ```
  ROB head 的 load（`rob30` / `0x800044f8` / `rdpt167`）在 **cycle 4256 被冲刷判杀**，而 ROB 保留它
  （该窗口所有 flush 都是 `br=1,keep=1,keep_idx=107..122`，head=30 在窗内）。
- **为什么 `seq=0xFF1` 是残留而非上游算错**：ROB 深度 192，在飞项的 seq 必在当前计数 ±192 内；
  该拍 `seq_base_q` 在 `0x0xx`（同拍其它 LDQ 项 0x09/0x27/0x31），`0xFF1`=4081 相差 ≈3800 ⇒ 越窗。
- **因果链**：`seq_younger(0xFF1, flush_seq≈0x0A0)`：`d=0xF51`、`d[12]=0` 且 `d≠0` ⇒ 判「更年轻」⇒ 被杀。
- **排除项**：LSQ 内两写点（认领拍 `iss_seq` vs 分配拍 `ldq_seq`）已一致（`[ooo W9.8 LSQ-SEQ]` 三例 0 命中）
  ⇒ 不是认领覆盖；`disp` 侧 `(ldq_alloc_idx[ld_k], ldq_alloc_seq[ld_k])` 同源于同一 lane，配对正确。
- **判据（已派）**：分配拍逐 lane 断言 `ldq_seq[选中槽] == ldq_alloc_seq[k]` ⇒ `[ooo W9.8 LSQ-ASEQ]`。
  命中 ⇒ 分配与写入用了两个索引（或写使能与非同拍）；0 命中 ⇒ 转查 disp 的 `ld_k` 压缩与 `uop_seq` 配对。
- **状态**：`open`（`lsu/**` = `OooMemAmo`）。

### A-OOO-49 【已结案 2026-11-18：**撤回**，非真缺陷】`rd-uninit` 成片是「epoch 过滤器半落地」的产物

- **现象（`m1_store_mix`，当前树，`OooMemAmo` 观测）**：`FAIL 374`，`REASON dmem address out of RAM: 0x0 (we=0)`，
  同 log 内 16 条 `[ooo W9.8 PRF] rd-uninit`（`ptag=32/35/43/33…`，gate `w98_hits=16`）。
- **~~正面意义~~（已作废）**：曾记「PRF 未写项确定性读 0 让故障提前 1000 倍暴露」。**该说法错误**：
  `FAIL 374` 与 16 条 `rd-uninit` 是「`dec.uop_epoch` 打开 + `i_epoch` 接当前世代 + MEM/其余组
  `wb_epoch` 恒 0」这套**半落地接线**的产物，不是被"提前暴露的真 bug"。过滤器恢复 inert
  （`ep_stale≡0`）后该用例回到 `TIMEOUT`，与 `A-OOO-48` 的旧挂点一致。
- **判据价值**：`rd-uninit` 是唯一能直接抓「写者丢失」的探针；**不得为绿放宽**（误判只能修映射号表）。
- **两种候选**：① 写者在飞行中被丢弃（冲刷判杀而 ROB 保留，与 A-OOO-47 同族）；② rename 分配的 ptag 没有对应 uop 落地。
  区分判据：该 ptag 的 `ALLOC` 拍存在而 `wr_vld` 从未出现；再看其 `rob_idx` 的 `vld/done`。
- **状态**：`open`（`exec/**`+写者域 = `OooMulDiv`）。

### A-OOO-48 → 标记 `blocked-by: A-OOO-49`

`m1_store_mix` 现在在 cycle 374 就死在野访问上，`seq=0xFF1` 的现场（`[LSQ-DEP] c=4256`）跑不到。
`LSQ-ASEQ`（分配写落点）与 `LSQ-SEQ`（认领 vs 分配）均 0 命中 ⇒ 分配写落点自洽、LSQ 两个 seq 源一致。
等 A-OOO-49 修好后重测：若 `[LSQ-DEP]` 再出现 `kill=1` 的错杀，按 A-OOO-48 继续（届时嫌疑收敛到 `disp` 的 `ld_k` 压缩 vs `uop_seq`）。

**撤回依据（逐行 `[W6]` 取证 + 我的对照实验被证伪）**：
- `OooMulDiv` 在「过滤器 inert」的树上对 `ptag 32/33/35/36/37/43` 逐行取证：**ALLOC（含 rob_idx）+ ISS 授出 + WR `ok=1/stale=0` 齐全**，且 `rd-uninit=0`、结果为 TIMEOUT ⇒ 无写者丢失。
- 我那次 `/tmp` 对照（`i_epoch` 接 `2'b00` 仍 16 条）**是被污染的对照**：`rsync` 快照时工作树里 `dec` 的 `uop_epoch = g_q.fg_epoch` 正被临时打开（该快照文件第 1089 行确认为 `g_q.fg_epoch`）⇒ `wr_epoch≠0` 而 `i_epoch=0` ⇒ 仍全判 stale。**控制变量必须同时在快照里核对「另一半接线」**，否则实验证明不了任何事。
- 两条现象其实是同一根因：`top.i_epoch` 接当前世代 + `dec.uop_epoch` 打开 + MEM/其余组 `wb_epoch` 恒 0 ⇒ 合法写被当旧世代丢弃。

**保留的价值**：`rd-uninit` 判据本身正确（写入口全覆盖、`wr_lose` 败者不置位、`dup_wr_ok` 兜底），它把一次**接线半落地**暴露成 16 条点名日志。判据不放宽。

### A-OOO-45 结论（三次迭代后的定案）

1. `((ep_q - wr_epoch) & 3) == 1`（差 1 判旧）：部分冲刷下**两代 uop 同时在飞**，旧世代合法写被丢 ⇒ 打红 4 锚点。
2. 全局 `i_epoch` 等式：同样丢一代（实测 `wep=2 / iep=3` 的合法写被判 stale ⇒ ROB 项永不 done）。
3. **定案：per-ptag 分配世代** —— `ep_alloc_q[ptag]` 记该 ptag 本次分配时 uop 自带的 epoch（与写者 `wb_epoch` 同空间），`wb_stale` 只门控**迟到写的危害面**（`ptag_done_q` 置位与 `iq_wake_vld`），不门控 PRF 数据阵列。
   理由：迟到写的真正危害是**提前置就绪/错误唤醒**，而这两处都是 ptag-only；在 PRF 里丢写挡不住它们。
   现状：`ep_alloc_q`/`wb_stale` 已落地（门控两处）；`dec.uop_epoch` 保持 0、`prf.i_epoch` 不接；`uop_epoch` 当前**无功能性消费者**。
