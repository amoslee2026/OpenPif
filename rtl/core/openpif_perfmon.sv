// openpif_perfmon.sv — 集中式性能监控（**SIM-only，不入综合**）
//
// 职责
//   把原先散落在 TB 里、各自 `$display` 的多份观测探针（`+wh2` 停顿分解、`+fe3`
//   前端分段、`+lu` load-use、`+fe_probe` 取指直方图、PMU 事件向量）收成**一份**
//   RTL 计数器集：一次运行一行机器可读摘要（`[perfmon] k=v ...`），并配一组
//   一致性断言，专门抓"分类漏计/重复计"。
//
// 启用方式
//   `+perfmon`          每 100k 拍打一行 `[perfmon]`（终值由 TB 在 `do_report`
//                       里按层次读本模块计数器后打印，见 verification/tb/core/tb_openpif_core.sv）。
//   断言                 常开（不受 plusarg 控制）——只花仿真时间，不进网表。
//   计数器               常开（不受 plusarg 控制）；plusarg 关闭时**零打印**。
//
// 为什么本模块**只**读 core_top 层的信号（重要，别"优化"成层次引用）
//   `ibuf 占用` / `ready_noissue` / `fwd` 三个量需要 fetch_top / IQ / LSU 的**内部**
//   信号。第一版用 `always_comb` 逐元素层次引用（`u_issue_top.u_iq.u_alu.valid_q[i]`
//   …），Verilator 下 全量例全过，但 **VCS** 下 coremark/ISA_AMO/hello_world 三例会
//   失败在 `rtl/frontend/openpif_f1_pred_sel.sv` 的 SIM 断言上：任何"DUT 内跨模块
//   引用"（逐元素读、整矢量归约、`bind` 观测器、甚至只读绑到分区模块的局部信号）
//   都会改变 VCS 的全局调度顺序，把该文件里**既有的**跨 always_comb 断言竞态暴露
//   出来。逐项实验（7 个变体）见 spec/design/microarch/perfmon.md §4.5。
//   结论：本模块**不碰** DUT 内部信号——那三个量由 TB（`+wh2` 的 `so_alu/so_mem`、
//   `+lu` 的 `m1 fwd`、TB 自己的 ibuf 累加）在同一行 `[perfmon]` 里以 `*_tb` 字段
//   补齐；等 frontend owner 把 `f1_pred_sel` 的断言搬进 driver 的 `always_comb` 后，
//   这三处可以按 §4.5 的表格恢复成 RTL 计数器。
//
// 计数口径（与 TB 探针逐条等价，改一边必须改另一边）
//   | 本模块            | 判据（同拍）                                                | TB 等价项 |
//   |-------------------|-------------------------------------------------------------|-----------|
//   | `issue_cyc_q`     | `\|issue_valid`（本拍真的发出去了；redirect 拍为 0）          | `+wh2` 的 `noissue` 补集（redirect 拍差 92,494 拍，见 §4.3） |
//   | `robempty_q`      | `!issue && rob_count==0`                                     | `w2_robempty` |
//   | `ne_q`            | `!issue && rob_count!=0 && o_iq_empty_o`                     | `w2_ne` |
//   | `struct_q`        | `!issue && rob_count!=0 && !iq_empty && !redirect`           | `w2_struct` |
//   | `redir_cyc_q`     | `!issue && rob_count!=0 && !iq_empty &&  redirect`           | `w2_st_redir + (redirect 拍且 grant_masked≠0)` |
//   | `redirect_tot_q`  | `redirect`（= 广播 flush，不分桶）                            | `pmu_cnt[54]` |
//   | `misp_cond_q`     | `bpu_pmu_evt[6]`（0x06 条件分支方向/目标不符，E1 解析口径）    | `pmu_cnt[6]` |
//   | `misp_ind_q`      | `bpu_pmu_evt[8]`（0x08）                                      | `pmu_cnt[8]` |
//   | `misp_jal/ret_q`  | 广播 SRC_MISP 拍 + 上一拍 E1 分支类别（jal / jalr&&is_ret）    | `[pmu-dedup]` 的实例分类 |
//   | `squash_uops_q`   | 每次 flush 被作废的 ROB 项数（比 flush_tag 年轻）              | 无现存等价项（新增观测） |
//   | `noid_redir_q`    | `exec_redirect_valid && fe_fetch_stall`（fetch_top 的输出端口）| `+fe3` 的 `noid@redir`（f1_hold；本处是它的超集） |
//   | `l1d_ld_miss_q`   | `lsu_evt_ld_miss`                                            | `pmu_cnt[13]` |
//   | `lduse_q`         | `issue_top.o_evt_lduse_o`                                     | `pmu_cnt[53]` |
//   | `iq_occ_sum_q`    | Σ(分区深度 − `free_o`)，`busy = valid & ~fire_mask` 口径      | 新增观测 |
//
//   TB 侧补齐（同一行、`*_tb` 后缀）：`ready_noissue_tb`（`+wh2` 的
//   `so_alu+so_mem`）、`fwd_tb`（`+lu` 的 `m1 fwd`）、`ibuf_occ_milli_tb`（TB 自己
//   累加 `ibuf_entries`）。原因见上"为什么本模块只读 core_top 层信号"。
//
// 时钟 / 复位
//   单时钟。**同步复位**（`always_ff @(posedge clk_i)` + `if (!rst_n)`）：与全树
//   其余 SIM-only 观测块一致，且不会引入 `SYNCASYNCNET` 类告警。
//
// 关键不变量（断言，见文件末）
//   A1 分类完备：issue + robempty + ne + struct + redir_cyc == cycles（逐拍累加）；
//      且 `iq_empty == robempty + ne`（ROB 空 ⇒ IQ 必空，故两者互不重叠）。
//   A2 误预测与重定向的关系：广播侧四类之和 == SRC_MISP 广播数；且 ≤ 广播总数；
//      `misp_cond >= misp_cond_redir`（BPU 的 E1 计数是广播侧计数的上界）。
//   A3 squash 只在 flush 拍增长：门控计数与不加门控的累计恒等（门控从不吞合法
//      计数），且单拍作废数 <= 当拍 ROB 占用。
//   A4 noid 只在重定向拍增长：`noid_redir <= e1_redir_tot`（每拍至多一次）。
//
// @spec-ref spec/design/microarch/perfmon.md（计数器口径、交叉验证与 VCS 侧实验）
// @spec-ref spec/design/microarch/frontend.md §10/§11（stall 码与 FE 事件流）
// @spec-ref spec/design/microarch/backend.md §10（发射/停顿口径）

`ifndef SYNTHESIS

module openpif_perfmon
  import openpif_params_pkg::*;
(
    input  logic                 clk_i,
    input  logic                 rst_n,

    // ---- 发射/停顿分类（与 TB `+wh2` 同源同拍）-----------------------------
    input  logic                 issue_grant_i,    // |issue_valid（本拍真的发出去了）
    input  logic                 rob_empty_i,      // rob_count == 0
    input  logic                 iq_empty_i,       // u_issue_top.o_iq_empty_o
    input  logic                 redirect_i,       // 广播 flush（fc_issue_redirect_valid）
    input  logic                 flush_valid_i,    // fc_flush_valid（同事件、独立抽头，供 A3）
    input  logic                 redirect_misp_i,  // fc_ren_br_mispredict（仅 SRC_MISP）
    input  logic                 e1_redirect_i,    // exec_redirect_valid（E1 mispredict 脉冲）

    // ---- ROB 快照（squash 统计用）-----------------------------------------
    input  logic [ROB_W-1:0]     rob_head_i,       // rob_head_ext[7:0]
    input  logic [8:0]           rob_count_i,      // 在飞项数（0..ROB_ENTRIES=256）
    input  logic [ROB_W-1:0]     flush_tag_i,      // 本次 flush 的边界 tag

    // ---- 退休 --------------------------------------------------------------
    input  logic [NUM_W-1:0]     retired_num_i,    // 本拍提交条数

    // ---- 误预测分类 --------------------------------------------------------
    input  logic                 e1_misp_i,        // exec_br_misp[0]
    input  logic [1:0]           e1_cls_i,         // 0=cond 1=jal 2=jalr 3=ret
    input  logic                 e1_ind_noevt_i,   // 本拍 E1 间接误预测**不可能**置 0x08（见 A2f）
    input  logic                 e1_evt_squash_i,  // 与 E1 样本同拍的 bpu_trap_flush（见 A2g）
    input  logic                 bpu_cond_misp_i,  // bpu_pmu_evt[6]
    input  logic                 bpu_ind_misp_i,   // bpu_pmu_evt[8]

    // ---- IQ 占用 / 前端 ----------------------------------------------------
    input  logic [9:0]           iq_occ_i,         // 五分区占用项数之和（0..264）
    input  logic [3:0]           fe_stall_i,       // pmu_fe_stall（frontend.md §10 码 1..8）
    input  logic [5:0]           disp_valid_i,     // 派发有效 lane 掩码
    // `fe_fetch_stall_o`（fetch_top 的输出端口）= pipe_stall | loop_hit&~wr |
    // f1_hold | loop_wait；是 `+fe3` 的 `noid@redir`（f1_hold）的超集。
    input  logic                 fe_stall_fetch_i,

    // ---- 访存 --------------------------------------------------------------
    input  logic                 l1i_miss_i,       // l1i_req_valid（PMU 0x02 同源）
    input  logic                 l1d_ld_miss_i,    // lsu_evt_ld_miss（PMU 0x0D）
    input  logic                 l1d_st_miss_i,    // lsu_evt_st_miss（PMU 0x0F）
    input  logic                 replay_i,         // lsu_evt_replay（PMU 0x34）
    input  logic                 lduse_i           // issue_top.o_evt_lduse_o（PMU 0x35）
);

  // =========================================================================
  // 计数器（64 位，常开）
  // =========================================================================
  logic [63:0] cycles_q;
  logic [63:0] retired_q;
  // 分类
  logic [63:0] issue_cyc_q, robempty_q, ne_q, struct_q, redir_cyc_q;
  logic [63:0] redirect_tot_q, e1_redir_tot_q, iq_empty_cyc_q;
  logic [63:0] robempty_bdry_q;      // A1b 的同拍发射边界拍数（见 c_robempty_bdry）
  logic [63:0] rob_iq_gap_q;         // A1b 的"ROB 空/IQ 未清"桶（见 c_rob_iq_gap）
  // 误预测
  logic [63:0] misp_cond_q, misp_ind_q, misp_jal_q, misp_ret_q;
  logic [63:0] misp_cond_redir_q, misp_ind_redir_q, misp_other_q;
  logic [63:0] misp_redir_cnt_q;
  logic [63:0] misp_ind_noevt_q;     // 结构上不可能置 0x08 的间接误预测样本（见 A2f）
  logic        e1_ind_evt_exp_q;     // 上一拍 E1 样本"必须有 0x08"（见 A2g）
  logic        e1_evt_squash_q;      // 上一拍的 bpu_trap_flush（BPU 合法丢弃口）
  logic [63:0] squash_uops_q, squash_uops_ung_q;
  // 前端
  logic [63:0] fe_stall_hist_q [8];
  logic [63:0] disp_events_q;
  logic [63:0] disp_gap_hist_q [9];      // 0..7 拍，8 = >=8
  logic [63:0] noid_redir_q;
  logic [63:0] last_disp_cyc_q;
  logic        disp_seen_q;
  // 访存
  logic [63:0] l1i_miss_q, l1d_ld_miss_q, l1d_st_miss_q;
  logic [63:0] replay_q, lduse_q;
  // IQ 占用
  logic [63:0] iq_occ_sum_q;

  // 打印开关（plusarg 只控制打印，不控制计数/断言）
  bit          pm_en;
  initial pm_en = $test$plusargs("perfmon");

  // =========================================================================
  // 分类脉冲：与 TB `+wh2` 逐条件同构（独立写，不写成 case ⇒ A1 才有意义）
  // =========================================================================
  logic c_issue, c_robempty, c_ne, c_struct, c_redir;
  always_comb begin
    c_issue    = issue_grant_i;
    c_robempty = !issue_grant_i &&  rob_empty_i;
    c_ne       = !issue_grant_i && !rob_empty_i &&  iq_empty_i;
    c_struct   = !issue_grant_i && !rob_empty_i && !iq_empty_i && !redirect_i;
    c_redir    = !issue_grant_i && !rob_empty_i && !iq_empty_i &&  redirect_i;
  end

  // ---- A1b 的"同拍发射边界"（同一拍两种口径，不是漏计）-------------------
  // 三个抽头的口径差（本模块全部取同一时钟沿的组合视图，不做跨拍对齐）：
  //   `issue_grant_i` = `|issue_valid`  = `|grant_masked & !redirect`（redirect 后）
  //   `iq_empty_i`    = `iq_empty_raw & (grant_masked == '0)`（issue_top 的 PMU 口径，
  //                     它用 **grant_masked** 做门控）
  //   `rob_empty_i`   = `rob_count == 0`
  // 于是一类**合法**拍存在：`redirect & rob_count==0 & grant_masked!=0`
  //   ⇒ iq_empty=0（被 grant 门控掉），而 robempty=1（`|issue_valid`=0）。
  // 语义：本拍 ROB 已空（没有可退休项），IQ 的发射选择器仍给出候选 grant，但被
  // 重定向门控掉 ⇒ 实际没有发射。这就是"同拍发射 + ROB 空"的边界（trap/fence.i
  // 密集负载每轮都会撞上），必须**并入** A1b 的等式，而不是放宽容差。
  logic c_robempty_bdry;
  always_comb begin
    c_robempty_bdry = !issue_grant_i && rob_empty_i && !iq_empty_i && redirect_i;
  end
  // `rob_empty ∧ !iq_empty ∧ 无 grant ∧ 无广播` 这一拍在 A1b 里必须**单独成桶**：
  //   ROB 侧与 IQ 侧的 flush 不同拍（见 A1e 注释）⇒ 该组合既不是 robempty（IQ 不空）
  //   也不是 bdry（没有广播），必须显式计入等式，A1b 才继续等价于"每拍恰好一个桶"。
  logic c_rob_iq_gap;
  always_comb begin
    c_rob_iq_gap = !issue_grant_i && rob_empty_i && !iq_empty_i && !redirect_i;
  end
  // A1e 的窗口判据：上面那一拍**连续**出现 A1E_WIN 拍、且窗口内没有任何 flush 广播
  // 才报（任何广播都会把 streak 清 0）。为什么需要窗口而不是逐拍报：
  //   ROB 侧：retire 的 W1 源（trap/中断/xret/CSR/sfence/fence.i/调试）在**提交拍**
  //           就经 rename 的 `flush_valid` 直接全清 ROB ⇒ rob_count 同拍归 0；
  //   IQ 侧：同一个 flush 要等 flush_ctrl 的**广播寄存器**（+1 拍）、广播槽被占时还要
  //           再进 1 项 pending（+2 拍）才到 `issue_flush_valid`，IQ 的 valid_q 到沿上
  //           才清 ⇒ 中间 1~2 拍 `ROB 空 / IQ 仍有被杀项 / 无广播` 是**合法瞬态**。
  // 真缺陷（IQ 里有不属于任何 ROB 项的孤立 uop）不会自己消失：它会一直占着 IQ 槽，
  // 直到下一次广播 flush 才被清掉 ⇒ 用"连续 A1E_WIN 拍无广播"与合法瞬态严格区分。
  // A1E_WIN 必须 > 上述最坏广播延迟（2 拍）；取 8 拍留出余量。
  localparam int A1E_WIN = 8;
  logic [3:0]  orphan_streak_q;
  always_ff @(posedge clk_i) begin
    if (!rst_n)                            orphan_streak_q <= 4'd0;
    else if (c_rob_iq_gap)                 orphan_streak_q <= orphan_streak_q + 4'd1;
    else                                   orphan_streak_q <= 4'd0;
  end
  logic c_iq_orphan;
  always_comb c_iq_orphan = c_rob_iq_gap && (orphan_streak_q >= 4'(A1E_WIN - 1));

  // ---- squash 计数：本次 flush 作废的 ROB 项数（比 flush_tag 年轻的项）----
  // flush_ctrl I-2：kind=01 时 tag 是分支 tag、kind=10 时是"最后一条已提交项的
  // tag"，下游一律用"比 tag 年轻"比较 ⇒ 保 tag 本身、清它的后继。
  localparam int ROB_CNT_W = $clog2(ROB_ENTRIES + 1);
  logic [ROB_CNT_W-1:0] sq_killed;
  always_comb begin
    automatic logic [ROB_W-1:0] d;
    automatic logic [ROB_CNT_W-1:0] cnt;
    d   = flush_tag_i - rob_head_i;                  // 8 位回绕
    cnt = rob_count_i;
    if (ROB_CNT_W'(d) < cnt) sq_killed = cnt - ROB_CNT_W'(d) - ROB_CNT_W'(1);
    else                     sq_killed = cnt;        // tag 不在窗口内（stale）⇒ 保守全清
  end
  logic sq_pulse;
  assign sq_pulse = flush_valid_i && (sq_killed != '0);

  // ---- 误预测类别：E1 拍寄存一级，与 1 拍后的广播对齐 ---------------------
  logic       e1_cls_v_q;
  logic [1:0] e1_cls_q;
  logic       c_misp_cond_redir, c_misp_ind_redir, c_misp_jal, c_misp_ret, c_misp_other;
  always_comb begin
    c_misp_cond_redir = redirect_misp_i && e1_cls_v_q && (e1_cls_q == 2'd0);
    c_misp_ind_redir  = redirect_misp_i && e1_cls_v_q && (e1_cls_q == 2'd2);
    c_misp_jal        = redirect_misp_i && e1_cls_v_q && (e1_cls_q == 2'd1);
    c_misp_ret        = redirect_misp_i && e1_cls_v_q && (e1_cls_q == 2'd3);
    c_misp_other      = redirect_misp_i && !e1_cls_v_q;   // 无 E1 类别可归属
  end

  // ---- noid：E1 mispredict 拍 && fetch 流水停顿（fetch_top 输出端口）-------
  logic c_noid;
  always_comb c_noid = e1_redirect_i && fe_stall_fetch_i;

  // ---- disp_gap：相邻两次派发之间的间隔 --------------------------------
  logic [63:0] disp_gap_c;
  logic        disp_now;
  always_comb begin
    disp_now   = (disp_valid_i != 6'd0);
    disp_gap_c = disp_seen_q ? (cycles_q - last_disp_cyc_q) : 64'd8;  // 首次派发记 >7
  end

  // =========================================================================
  // 主累加（单拍、无分支副作用；不改动任何 DUT 状态）
  // =========================================================================
  always_ff @(posedge clk_i) begin
    if (!rst_n) begin
      cycles_q <= '0; retired_q <= '0;
      issue_cyc_q <= '0; robempty_q <= '0; ne_q <= '0; struct_q <= '0; redir_cyc_q <= '0;
      redirect_tot_q <= '0; e1_redir_tot_q <= '0; iq_empty_cyc_q <= '0;
      robempty_bdry_q <= '0; rob_iq_gap_q <= '0;
      misp_cond_q <= '0; misp_ind_q <= '0; misp_jal_q <= '0; misp_ret_q <= '0;
      misp_cond_redir_q <= '0; misp_ind_redir_q <= '0; misp_other_q <= '0;
      misp_redir_cnt_q <= '0; misp_ind_noevt_q <= '0;
      e1_ind_evt_exp_q <= 1'b0; e1_evt_squash_q <= 1'b0;
      squash_uops_q <= '0; squash_uops_ung_q <= '0;
      disp_events_q <= '0; noid_redir_q <= '0;
      last_disp_cyc_q <= '0; disp_seen_q <= 1'b0;
      l1i_miss_q <= '0; l1d_ld_miss_q <= '0; l1d_st_miss_q <= '0;
      replay_q <= '0; lduse_q <= '0;
      iq_occ_sum_q <= '0;
      e1_cls_v_q <= 1'b0; e1_cls_q <= 2'd0;
      for (int k = 0; k < 8; k++) fe_stall_hist_q[k] <= '0;
      for (int k = 0; k < 9; k++) disp_gap_hist_q[k] <= '0;
    end else begin
      cycles_q    <= cycles_q + 64'd1;
      retired_q   <= retired_q + 64'(retired_num_i);

      if (c_issue)    issue_cyc_q  <= issue_cyc_q  + 64'd1;
      if (c_robempty) robempty_q   <= robempty_q   + 64'd1;
      if (c_ne)       ne_q         <= ne_q         + 64'd1;
      if (c_struct)   struct_q     <= struct_q     + 64'd1;
      if (c_redir)    redir_cyc_q  <= redir_cyc_q  + 64'd1;

      if (redirect_i)     redirect_tot_q <= redirect_tot_q + 64'd1;
      if (c_robempty_bdry) robempty_bdry_q <= robempty_bdry_q + 64'd1;
      if (c_rob_iq_gap)    rob_iq_gap_q    <= rob_iq_gap_q    + 64'd1;
      if (e1_redirect_i)  e1_redir_tot_q <= e1_redir_tot_q + 64'd1;
      if (iq_empty_i)     iq_empty_cyc_q <= iq_empty_cyc_q + 64'd1;

      // ---- 误预测（BPU 口径 + 广播类别口径）------------------------------
      if (bpu_cond_misp_i) misp_cond_q <= misp_cond_q + 64'd1;
      if (bpu_ind_misp_i)  misp_ind_q  <= misp_ind_q  + 64'd1;
      // PMU 0x08 的口径是 `(jalr|ret)` **且目标不符**（spec/design/microarch/bpu.md
      // 表 15.9 注 + bpu_top 的 `evt_ind_mispred = upd_target_diff_q`）。有一类间接
      // 误预测**结构上**不会置 0x08：预测 not-taken 时 `dec_lane` 把 pred_target
      // 清成 0，于是"目标恰好是 0（`jalr x0, 0(...)`）"的分支目标比对相等 ⇒ 无事件，
      // 但它确实广播了 SRC_MISP ⇒ 广播侧必然比事件多这一笔（见 A2f）。
      if (e1_ind_noevt_i)
        misp_ind_noevt_q <= misp_ind_noevt_q + 64'd1;
      // A2g 的期望位：本拍 E1 是"目标不符的间接误预测" ⇒ 下一拍 BPU 必须给 0x08。
      e1_ind_evt_exp_q <= e1_misp_i && (e1_cls_i == 2'd2 || e1_cls_i == 2'd3) &&
                          !e1_ind_noevt_i;
      e1_evt_squash_q  <= e1_evt_squash_i;
      if (redirect_misp_i) misp_redir_cnt_q <= misp_redir_cnt_q + 64'd1;
      if (c_misp_cond_redir) misp_cond_redir_q <= misp_cond_redir_q + 64'd1;
      if (c_misp_ind_redir)  misp_ind_redir_q  <= misp_ind_redir_q  + 64'd1;
      if (c_misp_jal)        misp_jal_q        <= misp_jal_q        + 64'd1;
      if (c_misp_ret)        misp_ret_q        <= misp_ret_q        + 64'd1;
      if (c_misp_other)      misp_other_q      <= misp_other_q      + 64'd1;

      // E1 类别登记（与广播的 1 拍延迟对齐；无 misp 的拍清 valid）
      e1_cls_v_q <= e1_misp_i;
      if (e1_misp_i) e1_cls_q <= e1_cls_i;

      // ---- squash：门控版（只在 redirect 拍累加）与不加门控版必须恒等 ----
      if (sq_pulse) squash_uops_ung_q <= squash_uops_ung_q + 64'(sq_killed);
      if (sq_pulse && redirect_i) squash_uops_q <= squash_uops_q + 64'(sq_killed);

      // ---- 前端 -----------------------------------------------------------
      for (int k = 0; k < 8; k++)
        if (fe_stall_i == 4'(k + 1)) fe_stall_hist_q[k] <= fe_stall_hist_q[k] + 64'd1;
      // 码 9..15 归入最后一桶（当前前端只用 1..8，越界也要可见）
      if ((fe_stall_i > 4'd8)) fe_stall_hist_q[7] <= fe_stall_hist_q[7] + 64'd1;

      if (disp_now) begin
        disp_events_q <= disp_events_q + 64'd1;
        if (disp_gap_c >= 64'd8) disp_gap_hist_q[8] <= disp_gap_hist_q[8] + 64'd1;
        else                     disp_gap_hist_q[disp_gap_c[3:0]] <= disp_gap_hist_q[disp_gap_c[3:0]] + 64'd1;
        last_disp_cyc_q <= cycles_q;
        disp_seen_q     <= 1'b1;
      end

      if (c_noid) noid_redir_q <= noid_redir_q + 64'd1;

      // ---- 访存 -----------------------------------------------------------
      if (l1i_miss_i)    l1i_miss_q    <= l1i_miss_q    + 64'd1;
      if (l1d_ld_miss_i) l1d_ld_miss_q <= l1d_ld_miss_q + 64'd1;
      if (l1d_st_miss_i) l1d_st_miss_q <= l1d_st_miss_q + 64'd1;
      if (replay_i)      replay_q <= replay_q + 64'd1;
      if (lduse_i)       lduse_q   <= lduse_q   + 64'd1;

      iq_occ_sum_q <= iq_occ_sum_q + 64'(iq_occ_i);
    end
  end

  // =========================================================================
  // 周期性摘要（`+perfmon` 打开时每 100k 拍一行；关闭时零打印）
  //   键值全为十进制，`k=v` 单空格分隔，便于 `grep '^\[perfmon\]' | tr ' ' '\n'` 解析。
  //   **格式串必须是单个字面量**：Verilator 5.054 不支持 `$display({"...","..."})`
  //   这种字符串拼接（实测会打印出乱值/被丢弃），所以一行写到底。
  //   三个 `*_tb` 字段只在 TB 的终值行里出现（RTL 拿不到，见文件头）。
  // =========================================================================
  always_ff @(posedge clk_i) begin
    if (!rst_n) ;
    else if (pm_en && (cycles_q != 64'd0) && ((cycles_q % 64'd100000) == 64'd0)) begin
      $display("[perfmon] cycles=%0d retired=%0d ipc_x1000=%0d issue=%0d robempty=%0d robempty_bdry=%0d ne=%0d struct=%0d redir_cyc=%0d redirect=%0d e1_redirect=%0d iq_empty=%0d misp_cond=%0d misp_ind=%0d misp_ind_noevt=%0d misp_jal=%0d misp_ret=%0d misp_other=%0d misp_redir=%0d squash_uops=%0d noid_redir=%0d disp=%0d iq_occ_milli=%0d l1i_miss=%0d l1d_ld_miss=%0d l1d_st_miss=%0d replay=%0d lduse=%0d fe_stall=%0d/%0d/%0d/%0d/%0d/%0d/%0d/%0d disp_gap=%0d/%0d/%0d/%0d/%0d/%0d/%0d/%0d/%0d",
               cycles_q, retired_q,
               (cycles_q == 64'd0) ? 64'd0 : (retired_q * 64'd1000) / cycles_q,
               issue_cyc_q, robempty_q, robempty_bdry_q, ne_q, struct_q,
               redir_cyc_q, redirect_tot_q, e1_redir_tot_q, iq_empty_cyc_q,
               misp_cond_q, misp_ind_q, misp_ind_noevt_q, misp_jal_q, misp_ret_q, misp_other_q,
               misp_redir_cnt_q, squash_uops_q, noid_redir_q,
               disp_events_q,
               (cycles_q == 64'd0) ? 64'd0 : (iq_occ_sum_q * 64'd1000) / cycles_q,
               l1i_miss_q, l1d_ld_miss_q, l1d_st_miss_q, replay_q, lduse_q,
               fe_stall_hist_q[0], fe_stall_hist_q[1], fe_stall_hist_q[2], fe_stall_hist_q[3],
               fe_stall_hist_q[4], fe_stall_hist_q[5], fe_stall_hist_q[6], fe_stall_hist_q[7],
               disp_gap_hist_q[0], disp_gap_hist_q[1], disp_gap_hist_q[2], disp_gap_hist_q[3],
               disp_gap_hist_q[4], disp_gap_hist_q[5], disp_gap_hist_q[6], disp_gap_hist_q[7],
               disp_gap_hist_q[8]);
    end
  end

  // =========================================================================
  // 一致性断言（时钟沿；常开）
  // =========================================================================
  // A1 分类完备：四个"零发射桶" + issue = 全部拍。写成**累加量的等式**，
  //   任何一个桶的判据写出了重叠/空洞，第一次偏就炸。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      assert (issue_cyc_q + robempty_q + ne_q + struct_q + redir_cyc_q == cycles_q)
        else $error("[perfmon A1] cycle classification is not exhaustive: issue=%0d robempty=%0d ne=%0d struct=%0d redir=%0d sum vs cycles=%0d",
                    issue_cyc_q, robempty_q, ne_q, struct_q, redir_cyc_q, cycles_q);
      // 每个"零发射"拍必须恰好落进一个桶：`iq_empty` 拍（robempty/ne）+ 发射边界拍
      // （bdry：redirect 拍 ROB 已空而 IQ 有被 grant 门控的候选）+ "ROB 已空、IQ 未清"
      // 拍（gap，flush 两侧不同拍，见 c_rob_iq_gap）。三者互不重叠、并集完备。
      assert (iq_empty_cyc_q + robempty_bdry_q + rob_iq_gap_q == robempty_q + ne_q)
        else $error("[perfmon A1b] iq_empty=%0d + bdry=%0d + gap=%0d != robempty+ne=%0d (分桶漏一类或重叠)",
                    iq_empty_cyc_q, robempty_bdry_q, rob_iq_gap_q, robempty_q + ne_q);
      // 真缺陷探测：连续 A1E_WIN 拍（窗口内无任何 flush 广播）仍是"ROB 空、IQ 非空、无 grant"
      // ⇒ IQ 里有不属于任何 ROB 项的孤立 uop（合法瞬态最长 2 拍，见 c_rob_iq_gap）。
      assert (!c_iq_orphan)
        else $error("[perfmon A1e] ROB empty (rob_count=0) but iq_empty=0 for %0d consecutive cycles with no flush: IQ holds a uop that is not in the ROB (pipeline bug)",
                    A1E_WIN);
      // 重定向桶是所有广播的子集（robempty/ne 拍上的广播不进本桶）
      assert (redir_cyc_q <= redirect_tot_q)
        else $error("[perfmon A1d] redir bucket=%0d > all broadcasts=%0d",
                    redir_cyc_q, redirect_tot_q);
    end
  end

  // A2 误预测 vs 重定向
  //   a) **广播侧**四类之和 == SRC_MISP 广播数（类别解码完备、且不重复计）；
  //   b) 广播侧四类之和 <= 广播总数（题面要求的"misp 类之和 ≤ redirect 总数"）；
  //      注意此处必须用广播侧的条件/间接计数：`misp_cond/misp_ind` 取的是 BPU 的
  //      E1 解析事件（与 PMU 0x06/0x08 同源），比广播早 1 拍，所以**任一时刻**都可能
  //      比广播口径多出"在飞的 mispredict"（i10 实测 401 拍处 6 vs 5，差的正是刚
  //      解析、下一拍才广播的那一笔）；若广播槽被 W1 源抢占还会再多。
  //      稳态终值两者相等（i10：misp_cond == misp_cond_redir == 75380，
  //      misp_ind == misp_ret + misp_ind_redir == 13958）⇒ 题面那条不等式只对
  //      广播侧成立，见 perfmon.md §4.3。
  //   c) SRC_MISP 广播拍恒能归到 E1 登记过的类别（否则类别寄存器与广播相位错开）；
  //   d) BPU 的 E1 事件数是广播侧同类计数的上界（含在飞/被丢弃的 mispredict）。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      assert (misp_cond_redir_q + misp_ind_redir_q + misp_jal_q + misp_ret_q +
              misp_other_q == misp_redir_cnt_q)
        else $error("[perfmon A2a] broadcast mispredict classes=%0d != SRC_MISP broadcasts=%0d",
                    misp_cond_redir_q + misp_ind_redir_q + misp_jal_q + misp_ret_q +
                    misp_other_q, misp_redir_cnt_q);
      assert (misp_cond_redir_q + misp_ind_redir_q + misp_jal_q + misp_ret_q <=
              redirect_tot_q)
        else $error("[perfmon A2b] mispredict classes=%0d > redirect total=%0d",
                    misp_cond_redir_q + misp_ind_redir_q + misp_jal_q + misp_ret_q,
                    redirect_tot_q);
      assert (misp_other_q == 64'd0)
        else $error("[perfmon A2c] %0d SRC_MISP broadcasts have no E1 class (class reg misaligned)",
                    misp_other_q);
      assert (misp_redir_cnt_q <= redirect_tot_q)
        else $error("[perfmon A2d] misp redirects=%0d > redirect total=%0d",
                    misp_redir_cnt_q, redirect_tot_q);
      assert (misp_cond_q >= misp_cond_redir_q)
        else $error("[perfmon A2e] BPU cond-misp events=%0d < broadcast-side cond misp=%0d",
                    misp_cond_q, misp_cond_redir_q);
      assert (misp_ind_q + misp_ind_noevt_q >= misp_ind_redir_q)
        else $error("[perfmon A2f] BPU ind-misp events=%0d + no-event samples=%0d < broadcast-side ind misp=%0d",
                    misp_ind_q, misp_ind_noevt_q, misp_ind_redir_q);
      // A2g 逐样本对账（比上面的累计式更强）：E1 的"目标不符"间接误预测样本，BPU 必须
      // 在**下一拍**给出 0x08；唯一合法例外是与该样本**同拍**的 `bpu_trap_flush`
      // （xret/trap/中断广播，BPU 故意丢弃该样本，见 flush_ctrl @agent-caution）。
      // 判据与 `bpu_top` 的 `upd_vld_q & upd_target_diff_q` 逐位同源 ⇒ 事件丢失/串线必响。
      assert (!e1_ind_evt_exp_q || bpu_ind_misp_i || e1_evt_squash_q)
        else $error("[perfmon A2g] E1 ind target-mispredict sample produced no PMU 0x08 event (evt dropped at E1+1)");
    end
  end

  // A3 squash 只在 flush 拍增长：
  //   b) 非 flush 拍不得产生作废脉冲（flush 抽头与 redirect 抽头必须同拍）；
  //   c) 门控累加与不加门控累加恒等 ⇒ 门控没有吞掉任何合法计数（不漏计）。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      assert (!sq_pulse || redirect_i)
        else $error("[perfmon A3b] squash pulse outside a redirect cycle (flush_valid=%b redirect=%b)",
                    flush_valid_i, redirect_i);
      assert (squash_uops_q == squash_uops_ung_q)
        else $error("[perfmon A3c] gated squash=%0d != ungated=%0d (redirect 门控吞掉了合法 flush)",
                    squash_uops_q, squash_uops_ung_q);
    end
  end
  // A3a 作废数必须在 [0, rob_count] 内（回绕/stale 处理算错会越界）
  always_ff @(posedge clk_i) begin
    if (rst_n && sq_pulse) begin
      assert (ROB_CNT_W'(sq_killed) <= ROB_CNT_W'(rob_count_i))
        else $error("[perfmon A3a] squash count %0d exceeds ROB occupancy %0d",
                    sq_killed, rob_count_i);
    end
  end

  // A4 noid 只在重定向拍增长：每拍至多一次 ⇒ 累计不得超过 E1 重定向拍数
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      assert (noid_redir_q <= e1_redir_tot_q)
        else $error("[perfmon A4] noid@redir=%0d > E1 redirect cycles=%0d (非重定向拍计入了)",
                    noid_redir_q, e1_redir_tot_q);
    end
  end

endmodule

`endif  // SYNTHESIS
