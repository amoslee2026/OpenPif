---
title: "openpif_core 12 级流水：逐级寄存器/组合/旁路表"
type: narrative
purpose: guide
status: draft
version: "1.0.0"
created: "2026-11-17"
audience: llm
direction: output
section_meta: []
related_docs:
  - ../../plan/ongoing/refac12_12stage.md
  - ../../rtl/core/openpif_core.sv
---

# 12 级流水逐级表（A1 结构拆分产物；A2 按此插级间寄存器）

本表是 **文件 ↔ 级 ↔ 寄存器前缀** 的验收清单，也是 A2（插级间寄存器、让每级独立成拍）的施工图。

## 快速导航

| 章节 | 内容 | 读者 |
|---|---|---|
| §0 | 结构总览、12 个 stage 文件 ↔ 模块映射、逐级职责表 | 全部 |
| §0.1 | **A1 形态**（同拍组合直通）与 **A2 差量**（插入口寄存器） | RTL/验证 |
| §0.2 | **A2 as-built**：逐级入口寄存器实测名单、真实时钟边界盘点、跨级旁路四类 | RTL/评审 |
| §1 | A1 形态与 A2 差量（含 §1.2 as-built 明细） | RTL |
| §2 | 机检映射（C1–C7 的判据与本轮结果） | CI/评审 |
| §3 | 译码规则注释（从 `openpif_core.sv` 移出的说明） | RTL |
| §4 | **未达项与影响**（S5/S8 仍为组合仲裁段、S1–S3 寄存器在子模块、周期记录） | 评审/下一波 |

## 0 结构总览与逐级表

- `rtl/core/openpif_core.sv`（670 行）＝端口表（逐字不变）＋ 12 个 stage 例化（`.*`）
  ＋ `include` 片段：`pipe/openpif_core_decl_*.svh`（顶层信号声明）、`pipe/openpif_core_glue_*.svh`
  （横切块：CSR/BPU/FPU/VU/COP/DM/trigger/L2 配置面/PMU/ECC/观测/DFT/TEE/探针）。
- 12 级实现为**真子模块**（`rtl/core/pipe/openpif_s<N>_<name>.sv`，父级用 `.*` 连接扁平端口）；
  单级超过 600 行时就地拆 `openpif_s<N>_<name>_<func>.sv`。
- 本级自有寄存器统一改名 **`s<N>_<原名>`**（A1 一次性全局重命名，258 个），
  使「某一级的状态」可在文本上一眼识别，也便于 A2 插入级间寄存器。
  无自有寄存器的级（S1/S2/S5/S8）在文件头标 `// @stage-state:`（其中 S5/S8 是**组合仲裁段**：
  入口寄存器分别是 `s4_id_*` 与 IQ 条目寄存器，出口寄存器分别是 `s6_ren_*` 与 `s9_pend_*`/`s9_sx_*`）。
- `openpif_lsu_m3.sv` / `openpif_ifu_grp.sv` 两个非流水文件采用**模块体内 `include` 片段**
  （`openpif_lsu_m3_p{1,2}.svh`、`openpif_ifu_grp_p1.svh`）：它们内部是单一大 FSM，
  端口提升无收益，且 `tb_openpif_ifu_grp` / `tb_openpif_lsu_pma` 有层次引用路径依赖。

### 1.1 逐级表

| 级 | 文件（`rtl/core/pipe/`） | 模块 | 入口寄存器（本级 `s<N>_*`） | 组合逻辑（承载模块） | 出口寄存器 | 允许的跨级旁路（A2 前） |
|---|---|---|---|---|---|---|
| S1 | `openpif_s1_if1.sv` | `openpif_s1_if1` | 无自有（`pc_q`/`if_pc_q` 由 `openpif_ifu_grp` 内 `pc_q` 驱动） | 重定向 PC 选择、`grp_redir_pc`、`if_redirect_pc`（`openpif_ifu_grp` + 本级 `assign`） | `if_pc_q`（子模块内） | S1 读 S3 的 `grp_next_pc`/`grp_f_pc`（组队列出口，A2 改为 S3→S1 重定向寄存器） |
| S2 | `openpif_s2_if2.sv` | `openpif_s2_if2` | 无自有（`if_busy_q` 等由 `u_ifu` 内部寄存器驱动） | 取指请求发出、L1I 请求腿、在飞记账（`openpif_core_ifu_l1i` + `openpif_l1i` 例化） | `fetch_rsp_*`（L1I 响应拍） | S2 读 S3 的 `grp_req_vld/va`（同拍握手）、读 S11 的 `l1i_cacheop_*`（fence/DVM 失效） |
| S3 | `openpif_s3_if3.sv` | `openpif_s3_if3` | `s3_flush_q` | 响应装配（块内偏移/跨块/异常注入）+ 组队列 `gq_*`（`openpif_ifu_grp`） | `s3_flush_q`、`gq_*`（子模块内） | S3 读 S10 的 `flush_younger`/S11 的 `fence_wait`（冲刷/冻结控制，A2 改为单拍控制寄存器） |
| S4 | `openpif_s4_id1.sv` | `openpif_s4_id1` | `s4_f_*_q`、`s4_id_*_q`（25 个：`f_valid_q/f_insn_q/f_pc_q/f_len_q/id_valid_q/id_insn_q/id_len_q/…`） | 主译码（`s4_*_x` 子模块：opcode/funct/imm/源号 + RVC 展开）、逐 lane `openpif_dec`（`s4_*_id` 子模块） | `id_uop`、`d_*`（组合）→ `s5_*` 入口 | S4 读 S11 的 `cmo_xl_q`、S10 的 `ex_*_illegal`（译码查表；A2 后这些应变成常量或 EX 内部） |
| S5 | `openpif_s5_id2.sv` | `openpif_s5_id2` | 无自有（纯组合仲裁；出口载荷 `id_disp_uop` 组合送出） | 类判定（ALU/MEM/BR/FP/DIV/CSR/VEC/COP/XT）、跳转目标、冒险互锁、前端推进（`front_stall`/`id_advance`/`f_take`）、**入队载荷组装**（换名结果 + 形状 + `sq_idx`） | `id_disp_uop`（组合 → S6 入口） | S5 读 S10 的 `ex_*`/S11 的 `mem_*`（rd 冒险互锁，控制回环）、S12 的 `rob_*`/`prf_we` |
| S6 | `openpif_s6_ren.sv` | `openpif_s6_ren` | `s6_ren_vld`、`s6_ren_uop`（2 个；`u_rat` 的 free-list/map 仍在本模块内的子模块） | 4 lane RAT 分配 + free list + ROB 分配统计（`u_rat`，跟着**组队列条目**走、与 ID 指令解耦）+ `s6_ren_*` 入口寄存器 | `ren_uop_a`/`rat_rdy`/`s6_ren_uop` | S6 读 S12 的 `rob_free_*`/`rob_rb_*`（回收）、S10 的 `ex_ptag_q`（回滚）；`disp_stage_rdy` 是相邻级背压（控制） |
| S7 | `openpif_s7_disp.sv` | `openpif_s7_disp` | `s7_disp_vld`、`s7_disp_uop`、`s7_iq_seq_cnt_q`、`s7_ptag_pend_q`（4 个）；**IQ 数组 = S7→S8 边界寄存器**（`u_iq_alu0`/`u_iq_lsu`） | 入 IQ（`u_iq_alu0`/`u_iq_lsu`）+ 年龄戳 + ptag 挂起位（置位在 **ID 推进拍**，见 §1.2） | `s7_ptag_pend_q`（写口）、IQ 数组 | S7 读 S12 的 `prf_we/wptag/wdata`/`s12_wb_*`（**写回广播**）、S6 的 `s6_ren_*`（上一级） |
| S8 | `openpif_s8_iss.sv` | `openpif_s8_iss` | 无自有（纯组合仲裁；入口 = IQ 条目寄存器，出口 = S9 入口寄存器组） | ready 选择 + 唤醒 + EX0/旁路槽裁决（`sx_*` 函数 + `u_iu_sx`）+ 旁路槽写回裁决 | `iq_alu0_pop_n`/`sx_alloc`/`sx_in_uop`/`sx_wb_fire`（组合 → S9 入口） | S8 读 S10 的 `ex_hold`/`ex_*`、S11 的 `mem_busy`/`mem_*`（发射门与顺序点）、S9 的旁路槽寄存器（`s9_sx_*_q`） |
| S9 | `openpif_s9_rf.sv` | `openpif_s9_rf` | `s9_pend_iss_vld`、`s9_pend_iss_uop`、`s9_pend_sx_vld[3]`、`s9_pend_sx_uop[3]`、`s9_sx_vld_q[3]`、`s9_sx_done_q[3]`、`s9_sx_uop_q[3]`、`s9_sx_rs1_q[3]`、`s9_sx_rs2_q[3]`、`s9_sx_res_q[3]`（10 个） | PRF 读口（读地址**全部来自 `s9_pend_*` 寄存器**）+ 同拍写回旁路 + 操作数装箱 + 旁路槽操作数捕获 | `iq_iss_uop`/`iq_iss_rs{1,2,3}`（→S10 入口）、`prf_rdata`、槽寄存器 | S9 读 S12 的 `prf_we/wptag/wdata`（**写回广播，契约允许**） |
| S10 | `openpif_s10_ex.sv` | `openpif_s10_ex` | `s10_ex_*_q` / `s10_ex_vec_*_q` / `s10_cop_*_q`（109 个：`ex_valid_q`/`ex_alu_op_q`/`ex_insn_q`/`ex_rs1_q`/`ex_fp_*_q`…） | ALU/MUL/DIV/分支比较/FP·VEC·COP 发射/例外检测（`s10_*_ex` 子模块） | `ex_result`、`ex_jump_target`、`ex_exc`、`ex_redirect` | S10 读 S11 的 `mem_busy`（`ex_hold`）、读 S12 的 `rob_*`（trap 顺序点） |
| S11 | `openpif_s11_mem.sv` | `openpif_s11_mem` | `s11_mem_*_q`（100 个：`mem_valid_q`/`mem_addr_q`/`mem_wdata_q`/`mem_amo_op_q`/…）+ CMO/DVM 状态 | LSU/L1D/CMO/原子/store queue（`s11_*_mem|lsu|cmo|l1d` 子模块 + `openpif_lsu_m3`/`openpif_l1d`/`openpif_sq`） | `mem_result_q`、`mem_wb_*` | S11 读 S10 的 `ex_*_q`（MEM 入口即 EX 出口，A2 改为 EX/MEM 寄存器） |
| S12 | `openpif_s12_wb.sv` | `openpif_s12_wb` | `s12_wb_*_q`（14 个：`wb_valid_q`/`wb_pc_q`/`wb_rd_q`/`wb_data_q`/…）+ `s12_dl_*_q`（异步 load 槽） | PRF 写（`u_prf`）+ ROB done/退休组（`u_rob`）+ 架构堆 `rf_q`/`fpr_q` | `prf_we`/`prf_wdata`、`rob_ret*`、`o_retire_*` | S12 读 S11 的 `mem_wb_*`（WB 入口即 MEM 出口，A2 改为 MEM/WB 寄存器） |

寄存器改名示例：`ex_valid_q` → `s10_ex_valid_q`，`mem_addr_q` → `s11_mem_addr_q`，
`wb_data_q` → `s12_wb_data_q`（全量映射见 A1 生成脚本的 `rename_map`，共 258 项）。

## 1 A1 形态与 A2 差量

- **A1（本轮）**：级间仍是**同拍组合直通**——`always_ff` 已按语义归属搬到对应 stage 文件，
  `openpif_core.sv` 内**没有**级间 `always_ff`；但 S→S+1 之间没有新增寄存器。
- **A2（下一波）**：在每个箭头处插入 `s<N+1>_*` 入口寄存器组，把「本级组合读下一级输出」
  改为「读上一拍锁存的 `s<N>_*`」；`utils/pipeline_stage_check.py --strict-rev` 是判据
  （当前 W1 模式下报 61 行反向依赖 / 37 个信号，A2 完成后必须为 0）。
- 允许保留的跨级直读只有 `utils/pipeline_stage_check.py` 的 `ALLOWED_BYPASS`
  （顺序点例外/冲刷控制、WB→ID 写回旁路），每条都要在脚本里写明理由。

### 1.2 A2 as-built（本轮实测；`pipeline_stage_check.py` C6/C7 的输出即本表数据源）

**结论先说**：A1 轮把「WB 入口寄存器」切给 S12（`s11_wb_*` → `s12_wb_*`，24 个寄存器）并删掉
163 条拆分搬空的声明；A2 轮把 C6 收成「0 行 PASS」，**并拆掉了两处「同拍合并」**：

- **B（S8/S9）**：新增 S9 入口寄存器组 `s9_pend_iss_*` / `s9_pend_sx_*`，把「发射选择」与
  「PRF 读」分成两拍；旁路槽寄存器从 S8 搬到 S9（`s8_sx_*` → `s9_sx_*`，操作数在 S9 拍按
  ptag 读 PRF 后捕获）。PRF 读口 14..25 的地址**全部来自寄存器**（原先是 IQ 候选的组合直通）。
- **A（S5/S6/S7）**：新增 `s6_ren_*`（换名结果入口）与 `s7_disp_*`（入队信息入口）两级，
  把「ID 判定 / 换名结果寄存 / 入队」拆成三拍；前端握手从「ID 看 IQ 能否收」改成
  「ID 看 S6 能否空（`ren_stage_rdy`）→ S6 看 S7（`disp_stage_rdy`）→ S7 看 IQ（`disp_fire`）」。
  **RAT 侧一行未改**：本核是解耦预换名（`u_rat` 跟着组队列条目走），ID 指令拿到的
  `s4_id_ren_q` 早已换名完毕，因此这两级是「换名结果的寄存器级 + 入队信息寄存器级」，
  不移动 ptag 的分配/可见时刻。唯一必须跟着改的时序点是 **`s7_ptag_pend_q` 的置位时刻**
  （留在 ID 推进拍 —— 挪到入队拍会让紧随其后的直通类指令读到未写回的生产者值，见 §4.1）。

| 级 | 归属（文件 / 子模块） | 入口寄存器 `s<N>_*`（实测名单） | 独立成拍？ |
|---|---|---|---|
| S1 | `openpif_s1_if1.sv`（PC 选择） | 无本级寄存器；真状态 = `openpif_ifu_grp` 的 `pc_q`/`if_pc_q` | 组合级（别名，状态在子模块） |
| S2 | `openpif_s2_if2.sv`（L1I 请求腿） | 无本级寄存器；在飞记账 = `openpif_core_ifu_l1i` 的 FSM 寄存器 | 组合级（别名，状态在子模块） |
| S3 | `openpif_s3_if3.sv`（响应装配） | `s3_flush_q`；组队列 = `openpif_ifu_grp` 的 `gq_*`/`gq_cnt` | 组合级 + 组队列寄存器（S3→S4 边界 = `s4_f_*`） |
| S4 | `openpif_s4_id1*.sv`（主译码） | 25 个 `s4_f_*_q` / `s4_id_*_q` / `s4_ren_stash_q` / `s4_st_*_q` | **真两级**（F 缓冲 + ID 寄存器；S4→S5 边界 = `s4_id_*`） |
| S5 | `openpif_s5_id2.sv`（类判定/互锁/载荷组装） | 无（纯组合仲裁）；出口载荷 = `id_disp_uop` | 组合仲裁段：ID 判定与载荷组装与本级入口寄存器同拍 |
| S6 | `openpif_s6_ren.sv`（REN 入口 + RAT/ROB 分配） | `s6_ren_vld`、`s6_ren_uop` | **真模块**（ID→REN 边界；`s6_ren_uop` 承载 ptag/old_ptag/rob_idx/seq/rd/rd_we/类判定） |
| S7 | `openpif_s7_disp.sv`（入 IQ） | `s7_disp_vld`、`s7_disp_uop`、`s7_iq_seq_cnt_q`、`s7_ptag_pend_q`；**IQ 数组 = S7→S8 边界寄存器** | **真模块**（REN→DISP 边界；DISP 拍只写入队信息 + 年龄戳 + 挂起位） |
| S8 | `openpif_s8_iss*.sv`（发射裁决） | 无（纯组合仲裁；入口 = IQ 条目寄存器） | 组合仲裁段：发射选择与 IQ 出口同拍 |
| S9 | `openpif_s9_rf.sv`（RF 读口 + 槽捕获） | `s9_pend_iss_vld/uop`、`s9_pend_sx_vld[3]/uop[3]`、`s9_sx_{vld,done,uop,rs1,rs2,res}_q[3]` | **真模块**（ISS→RF 边界；读地址来自本级寄存器） |
| S10 | `openpif_s10_ex*.sv`（执行） | 109 个 `s10_ex_*_q` + `s10_vr_q` + `s10_cop_*`（见 `--verbose` 全量） | **真模块**（S9→S10 边界，两种来源：pass-thru / IQ 发射） |
| S11 | `openpif_s11_mem*.sv`（LSU/L1D/CMO） | 74 个 `s11_*`（`s11_mem_*` + `s11_cmo_*`/`s11_sfence_*`/`s11_vec_*`/`s11_vme_*`） | **真模块**（S10→S11 边界） |
| S12 | `openpif_s12_wb.sv`（PRF 写/ROB 退休） | 24 个 `s12_wb_*_q` + 14 个 `s12_dl_*_q` + `s12_rf_q`/`s12_fpr_q` | **真模块**（S11→S12 边界；always_ff 物理位置见 §4.3） |

**真实寄存器边界盘点（A2 后的 as-built）**：
`IFU(pc_q/req)` → `IFU(gq)` → `s4_f_*` → `s4_id_*` → `s6_ren_*` → `s7_disp_*` → `IQ 数组`
→ `s9_pend_iss_*` + `s9_sx_*` → `s10_ex_*` → `s11_mem_*` → `s12_wb_*` → 架构堆。
即 **12 条真实时钟边界**（A2 前 9 条 + `s6_ren_*` + `s7_disp_*` + `s9_pend_iss_*/s9_sx_*`）；
S5（ID2 判定/载荷组装）与 S8（发射仲裁）是「一个时钟周期内的组合段」，不是独立级 ——
它们的入口寄存器分别是 `s4_id_*` 与 IQ 条目寄存器，出口寄存器分别是 `s6_ren_*` 与
`s9_pend_*`/`s9_sx_*`。分支解析延迟因此从「EX 结论 → ID」的 6 拍变成 8 拍。

**跨级旁路（`ALLOWED_BYPASS`，21 个信号 / 59 处命中，全部四类之内；本轮**未增未删**）**：
- `WB` 写回广播（12）：`s12_wb_{valid,rd_we,rd,data,ptag,dst_fpr,seq}_q`、`s12_wb2_{valid,we,rd,data}_q`、`s12_wb_ptag2_q`、`s12_dl_ptag_q`
  —— WB 写口在**时钟沿**落地，S6（写使能/端口）、S7（IQ 唤醒 + 入队源就绪）、S8/S9（唤醒与 RF 同拍读旁路）在本拍取值，属同拍写→读广播。
- `ORD` 顺序点门控（7）：`s10_ex_{valid,seq,rd_we,dst_fpr}_q`、`s11_mem_{valid,seq}_q`、`s12_wb_seq_q`
  —— 只做 must-not-issue 阻塞判定（控制回环），不搬数据。
- `ARF` 架构态（1）：`s12_rf_q`（已提交整数堆）、`s12_fpr_q` —— 状态读取，不是流水级输出。
- `RDR` 冲刷控制（1）：`s10_ex_ptag_q` —— 重定向拍 jal/jalr 的链接值直写 PRF（该条被 `front_flush` 丢弃，不进 WB）。
- **本轮为何没有「拆除条目」**：白名单里从来不含这两条边界上的 uop/操作数/ptag/valid/pc 类信号 ——
  它们在 A2 前是**同一拍内**的组合直通（不满足 C6 的 `M ≥ N+2` 判据，压根不进白名单）。
  证据是两处正向变化：①旁路槽寄存器整组从 S8 文件搬到 S9 文件（`s9_sx_*`），操作数捕获点后移一拍；
  ②PRF 读口 14..25 的地址从「IQ 候选组合输出」变成「`s9_pend_iss_uop`/`s9_pend_sx_uop` 寄存器输出」。
  命中数 61 → 59 是 `iq_issue_ok` 增加注释/续行后 `s10_ex_valid_q` 的两次命中落到续行（扫描器只读
  `assign` 起始行）——**不是**白名单条目变化，特此写明以免误读。

**C6 负向自检（防「对着白名单空转」）**：在 S5 里临时加
`assign neg_probe = |s7_disp_uop;`（= 把 S6→S7 的寄存器级组合旁路回 ID），
`pipeline_stage_check.py` 立刻报 `[FAIL] C6 ... 1 行 / 1 信号` 并 rc=1；
删掉后恢复 PASS。说明该检查器对本轮新增的 `s<N>_` 寄存器是真的会红。
（已知判据边界：C6 只看 `M ≥ N+2`，**相邻级**组合旁路按定义允许，因此 S8→S9 这一条
只能用「寄存器唯一驱动者 + 周期实测变化」证明，见 §4.2。）

## 2 机检映射（`utils/pipeline_stage_check.py`）

| 判据 | 内容 | A1 结果 | A2 as-built（本轮） |
|---|---|---|---|
| C1 | 12 个 stage 文件存在且模块名匹配 | 12/12 | 12/12 |
| C2 | `openpif_core` 内 12 级各恰好 1 实例（include 展开后统计） | 全部 1 | 全部 1 |
| C3 | 每级有 `s<N>_` 寄存器或有 `@stage-state:` 标记 | 258 个寄存器名 / 5 个组合级标记 | **257 / 4**（S1/S2/S5/S8 为组合仲裁段；S6/S7/S9 新增寄存器组见 §1.2） |
| C4 | `rtl/core/openpif_core.sv` ≤ 800 行 | 670 | 670 |
| C5 | `rtl/core/**` 无 > 600 行 `.sv` | 0 违规（最大 `openpif_s4_id1_x.sv` 596） | 0 违规（最大 `openpif_s4_id1_x.sv` = 600，贴线） |
| C6 | 反向依赖扫描（**A2 起默认严格**：rc=0 要求 0 违规；只允许 `ALLOWED_BYPASS`） | 61 行 / 37 信号（WARN） | **0 行 / 0 信号 PASS**；白名单 **21 信号 / 59 处**（WB 写回广播 12 / ORD 顺序点门控 7 / ARF 架构态 1 / RDR 冲刷控制 1），本轮未增未删；负向自检见 §1.2 |
| C7 | 每级入口寄存器 5 类覆盖 + 缺口（可解释的缺口必须打印并计数） | 只报告（缺口 38） | **缺口 17 项，全部可解释（未解释 0）PASS**；逐级打印见 `--verbose` |

## 3 译码规则注释（原 `openpif_core.sv` 主译码块的说明，为满足 600 行上限移至此处）

- RV64I/M/A/F/D/Zicsr/Zifencei 的字段拆分：`opcode=funct3=funct7` 的常规译码在 `s4_id1_x`；
  `d_rd/d_rs1/d_rs2/d_rs3` 取自指令位域，`d_imm` 按 opcode 分派 I/S/B/U/J 五种立即数。
- RVC 展开：`openpif_rvc_expand()` 是唯一真源；非法编码置 `d_rvc_illegal`（mtval 用原始 16 位）。
- 厂商扩展（XTheadMemIdx/IB、MemPair、MemMac、CMO、SYNC）：`d_xt_op` 由 `openpif_xt_*` 判定，
  非法/门控在 EX 级判（`ex_xt_illegal`）。
- 浮点：`d_fp_dec`（`fpu_dec_t`）由 `openpif_fpu_defs_pkg` 的译码函数给出；`d_fp_port` 选 FALU/FMA/FDIV。
- 向量：`openpif_vu_defs_pkg::vu_decode_insn()` 判定编码，`vsetvl` 走 `d_vec_setvl`。
- CMO/fence：`fence`/`fence.i` 只标记 `d_is_fence_i`（DRAIN + IALL 在 MEM 级 CMO FSM 完成）。
- 协处理器（custom0–3）：编码/操作数形状在 ID 定型，合法性与 `COPINSTEE` 门控在 EX 判。

## 4 未达项、踩坑与影响（A2-as-built）

> 口径：**不伪造寄存器**。下面每一条都是「该级为什么没有（或不必要有）独立入口寄存器」、
> 或本轮插级时**必须**跟着改的时序点。机检（C6/C7）对缺口的处理是「白名单（四类）或
> 可解释缺口」，不是靠改判据凑绿。

### 4.1 插 S6/S7 时踩到的两个坑（都是「插寄存器」的通用陷阱）

#### 4.1.a `s7_ptag_pend_q` 的置位拍 MUST 留在 ID 推进拍

- **症状（实测，不是推断）**：第一版把置位时刻跟着挪到「真正入队拍」`disp_fire`，
  `m2_issue` / `m3_mem` 立刻挂死（跑到 1M 拍上限：`q_rob≈97/128`、`q_gq≈7.8/8`、
  `iss_tot` 冻结 —— 死锁）。
- **根因**：置位晚两拍 ⇒ 紧随其后的**直通类**指令（FP/FPU/VEC/COP/厂商/写 FPR，
  `d_pass_thru_eff`，不进队列）在 ID 拍查 `pass_src_pend` 时看到「未挂起」⇒ 直接进 EX，
  从 PRF 读到生产者**尚未写回**的旧值（陈旧基址 / 循环变量）。
- **处置**：置位**留在 ID 推进拍**（`id_advance && !d_pass_thru_eff`，用 `s4_id_ren_q`），
  与 A2 前逐字相同；只是消费者看到「挂起」的时刻更早（更保守，多等一次写回唤醒）。
  置位晚了是数据错，置位早了只是慢 —— 因此不动。
- **通用结论**：插级时凡是「别处会**同拍读**的状态」，都要检查它的可见时刻是否被推迟；
  本核只有 ptag 挂起位属于这一类（RAT 映射表由组队列侧提前写，不在此列）。

#### 4.1.b 被下游背压住的一级 MUST NOT 照抄上游载荷

- **症状（实测）**：第一版 S7 的装载条件写成「上游 S6 里有项就收」（`if (s6_ren_vld)`），
  而 S7 的 `vld` 是「本拍没入队就保持」。当 S7 被 IQ 背压住（`s7_disp_vld && !disp_fire`）
  而 S6 里又刚装进一条**更年轻**的指令时，S7 的载荷被这条更年轻的覆盖、`vld` 却是
  原来那条的 —— 原来那条从此消失在流水里：实测 `m2_issue` 在 cyc=1310 冻死，
  ROB 头 `ptag=0x2c` 的项在 IQ/EX/MEM/WB 都不存在，`pend[0x2c]=1` 永久卡住，
  其后所有消费者与 ROB 退休全停（`q_rob≈42/128`、`iq0_cnt=32` 满、`iss_tot` 冻结）。
- **处置**：装载条件 MUST 用「本级本拍**真的收下**」（`s6_ren_vld && disp_stage_rdy`），
  与 S6 的 `ren_stage_move` 用同一个 `disp_stage_rdy`；S6 侧因为 `front_stall` 已挡住
  「本级满而 ID 又推进」，本来就不会踩到（已核对）。
- **修复后**：`m2_issue` 2519 / `m3_mem` 5488 全绿。

### 4.2 S5 与 S8 仍是**组合仲裁段**（不是缺寄存器，而是不需要）

- S5（ID2 判定 + 载荷组装）的入口寄存器是 `s4_id_*`，出口寄存器是 `s6_ren_*`；
  S8（发射仲裁）的入口寄存器是 IQ 条目寄存器，出口寄存器是 `s9_pend_*`/`s9_sx_*`。
  给它们各自再开一拍，等于在已有寄存器**前后**再加一层同名寄存器，收益为零。
- **C6 判据边界**：C6 只看组合直读 `s<M>_*` 且 `M ≥ N+2`。**相邻级**（S8→S9）的组合旁路
  按定义是允许的（否则任何级间胶合逻辑都会红），所以 S8→S9 这条边界的「真」由两件事证明：
  ①`iq_iss_uop`/`iq_iss_rs*` 的唯一驱动者是 S9 的 `s9_pend_iss_*` 寄存器；
  ②周期实测上升（§4.6）。S5→S6 这条边界则有负向自检保底（§1.2 末段）。

### 4.3 `s12_wb_*`（WB 入口寄存器）的 `always_ff` 物理上仍在 `openpif_s11_mem_s11_2.sv`

装载条件是 MEM 完成拍的组合量（`mem_finish`/`mem_exc_take`/`mem_ret_*`/`wb_*_sel`）。
A2 只做了「寄存器名与语义归属切到 S12」（`s11_wb_*` → `s12_wb_*`，24 个），
没做物理搬迁（需给 S12 加 26 个输入、S11 加 6 个输出，行为不变但改动面大）。

### 4.4 S1/S2/S3 的寄存器实体在子模块内

`openpif_ifu_grp` 的 `pc_q`/`if_pc_q`/`gq_*`、`openpif_core_ifu_l1i` 的在飞寄存器未改名 `s<N>_*`：
`tb_openpif_ifu_grp` 有层次引用路径，改名会破坏 TB；且 S1–S3 的拆分要改 L1I 取指请求/响应腿，
`rtl/cache/**` 不在本轮改动域。故 C7 对这三级的缺口是「子模块持有」，逐条列在
`utils/pipeline_stage_check.py` 的 `STAGE_GAP_REASON`。

### 4.5 顶层 parameter 未下传

`SW_A1_LINK_PRF`/`SW_A2_OOO_ISS`/`SW_B*`/`RETIRE_LEN_*` 等 17 个：A1 拆分后各 stage 用同名
parameter 的默认值，顶层值没通过 `#(.X(X))` 传下去 —— 改顶层参数目前不影响实现。已在
`openpif_core_decl_a.svh` 用 `lint_off UNUSEDPARAM` + `@lint-why` 标注，属**已知债**。

### 4.6 周期变化记录（**判据是「必须真的变」，不是拿基线周期当门限**）

| 用例 | A2 前（9 条边界） | B 落地后 | A+B 落地后 |
|---|---|---|---|
| m1_boot | 1643 | 1738 | 1781 |
| m2_issue | 2151 | 2443 | 2519 |
| m2_exc | 548 | 563 | 617 |
| m3_mem | 5126 | 5368 | 5488 |
| m4_smp_basic | 1544 | 1588 | 1595 |

`[M1W]` 探针（m2_issue，A+B 后最后一窗）：`cyc=2304 f2id=937 wb=462 dec_max=4 dec_gt1=250
dec_tot=1046 iss_max=3 iss_gt1=132 iss_tot=673 ret_max=2 ret_gt1=55 ret_tot=647` ——
宽度**未降**（4 宽译码 / 3 宽发射 / 2 宽退休），且 `dec_gt1`/`iss_gt1` 都远大于 0。
5 例全部 `PASS` + signature `MATCH`；`[ASSERT-PASS-THRU]`/`[ASSERT-IQ-ACCT]`/`[ASSERT-GRP]`
在 5 例里**零命中**。
分支解析延迟从 6 拍变成 8 拍（EX 结论 → ID 前进多两级寄存器），与周期上升方向一致。

### 4.7 lint 余量（全仓 `--path rtl`，errors=0）

UNUSEDSIGNAL **334 → 56**（删掉 163 条「搬空的声明」，其余 ~115 条是 `.*` 扁平接口的
**位段级未用**，按文件加 `lint_off` + `@lint-why`）；UNUSEDPARAM 29→12；PINMISSING 38→0、
PINCONNECTEMPTY 39→4、LATCH 2→0；IMPLICIT 3 / WIDTHEXPAND 8 / UNDRIVEN 13 / WIDTHTRUNC 4
与 base 实测一致（`utils/rtl_lint.sh` 的关键类基线比较是**陈旧基线**，跑 `--path rtl` 会报
这两类的 FAIL，但 `errors=0`；与 A2 前逐字相同，不是本轮引入）。
