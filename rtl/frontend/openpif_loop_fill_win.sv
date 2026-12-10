// openpif_loop_fill_win.sv — loop buffer 填充窗口（一条组合锥，两种实现）
//
// 职责
//   从 ibuf 读口本拍呈现的 CORE_WIDTH 条 lane 里，识别"以某个 taken 目标为锚点、
//   随后按程序序连续"的一段，作为 loop 体的候选；维护窗口态（base/next/len/prev_br）、
//   产出本拍要写进 loopbuf 的 lane 组（pc/inst/len/next_pc/is_branch/cnt/last/base/abort）。
//
// 两种实现（`IMPL`）
//   IMPL=0：原实现，**逐 lane 串行 walk** —— `win_next_nxt`/`win_len_nxt`/`win_prev_br_nxt`
//           在 for 循环里随 lane 传播，每 lane 一次 38 bit 加 + 38 bit 比较 + 控制；
//           DC 实测 98–121 levels，是 2 GHz 档 frontend 的唯一硬限制（−1.16 ns @0.5 ns）。
//           保留它作为**等价性参考**（tb_loop_fill_equiv 并排对拍），不再是交付实现。
//   IMPL=1：前缀化实现（交付）—— "两两连续 + 前缀 AND/计数"：
//           * 相邻 ibuf 条目本就按程序序排列 ⇒ 连续性可以**逐 lane 对前一条**判
//             （`pc[i] == pc[i-1] + len[i-1]`），不需要随 lane 传播的累加 PC；
//           * `term[i]`（本 lane 之前是否已终止）= 前缀 OR，4 轮并行前缀；
//           * `take[i]`（本 lane 是否入体）= 无失败前缀 AND；`cnt` = popcount(take)；
//           * 只有"首个失败 lane"需要区分 close(回边闭合) / abort。
//           深度 O(log CORE_WIDTH) + 一次加法，目标 35–40 levels。
//
// 时钟/复位：纯组合；窗口态寄存器在调用方（fetch_top）。
//
// @spec-ref spec/design/microarch/frontend.md §6（loop buffer 体识别/闭合）
// @spec-invariant 体尾必须是 predicted-taken 分支，且其后的 lane 必须恰好是回边目标
//   （`pc == base`）；否则 abort（宁可不填，也不把内层分支抓成体）。
// @agent-caution `IMPL=0` 分支是等价性参考，**不要删**（改 IMPL=1 时必须用它做对拍）。

module openpif_loop_fill_win
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
#(
    parameter int  IMPL       = 1,     // 0=原串行参考 / 1=前缀化交付实现
    // 变异体钩子（**仅**供等价 TB 自校验：证明比较逻辑能抓错）：把 prevbr 判据丢掉。
    // 综合与正常仿真恒 0（常量折叠后无逻辑）。
    parameter bit  LFW_MUTANT = 1'b0,
    parameter int  CORE_W     = CORE_WIDTH,
    parameter int  LOOP_WR    = LOOP_WR_PORTS
) (
    // ---- ibuf 读口本拍呈现的 lane ----------------------------------------
    input  logic [CORE_W-1:0]              ibuf_rd_valid_i,
    input  logic [CORE_W-1:0][VA_W-1:0]    ibuf_rd_pc_i,
    input  logic [CORE_W-1:0][31:0]        ibuf_rd_inst_i,
    input  logic [CORE_W-1:0][1:0]         ibuf_rd_len_i,
    input  logic [CORE_W-1:0][5:0]         ibuf_rd_pred_i,
    input  logic [CORE_W-1:0]              ibuf_rd_ptaken_i,
    input  logic [CORE_W-1:0]              ibuf_rd_exc_valid_i,
    input  logic                           dec_ready_i,
    input  logic [2:0]                     dec_acc_num_i,   // 0..CORE_WIDTH
    input  logic                           flush_all_i,
    // ---- 窗口态（寄存器在调用方）-----------------------------------------
    input  logic                           fill_win_active_q,
    input  logic [VA_W-1:0]                fill_win_base_q,
    input  logic [VA_W-1:0]                fill_win_next_q,
    input  logic [7:0]                     fill_win_len_q,
    input  logic                           fill_win_prev_br_q,
    input  logic                           fill_cand_valid_q,
    input  logic [VA_W-1:0]                fill_cand_target_q,
    input  logic                           loop_armed_i,
    input  logic                           loop_overflow_i,
    // ---- 窗口态（下拍值）-------------------------------------------------
    output logic                           win_active_nxt,
    output logic                           win_prev_br_nxt,
    output logic [VA_W-1:0]                win_base_nxt,
    output logic [VA_W-1:0]                win_next_nxt,
    output logic [7:0]                     win_len_nxt,
    // ---- 本拍写入 loopbuf 的 lane 组 -------------------------------------
    output logic                           fill_valid_o,
    output logic [LOOP_WR-1:0][VA_W-1:0]   fill_pc_o,
    output logic [LOOP_WR-1:0][31:0]       fill_inst_o,
    output logic [LOOP_WR-1:0][1:0]        fill_len_o,
    output logic [LOOP_WR-1:0][VA_W-1:0]   fill_next_pc_o,
    output logic [LOOP_WR-1:0]             fill_is_branch_o,
    output logic [2:0]                     fill_cnt_o,
    output logic                           fill_last_o,
    output logic [VA_W-1:0]                fill_base_o,
    output logic                           fill_abort_o
);
  // 旧实现的局部名与本模块端口对应（保持原代码逐字不变，便于对拍）
  /* verilator lint_off UNUSEDSIGNAL */
  logic                fill_lane_ok, fill_lane_take, fill_stop;
  /* verilator lint_on UNUSEDSIGNAL */
    // 单条 lane 合法性：预译码位 + opcode 兜住 SYSTEM/MISC-MEM（预译码只有 fence.i 一位）
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic loop_lane_legal(input logic [31:0] inst, input logic [5:0] pred);
    logic [6:0] opc;
    opc = inst[6:0];
    loop_lane_legal = !pred[4] && !pred[1] && !pred[0] &&
                      (opc != 7'h0f) && (opc != 7'h73);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  generate
  if (IMPL == 0) begin : g_serial
  always_comb begin
    // 默认保持
    win_active_nxt  = fill_win_active_q;
    win_base_nxt    = fill_win_base_q;
    win_next_nxt    = fill_win_next_q;
    win_len_nxt     = fill_win_len_q;
    win_prev_br_nxt = fill_win_prev_br_q;

    fill_valid_o     = 1'b0;
    fill_cnt_o       = 3'd0;
    fill_last_o      = 1'b0;
    fill_base_o      = fill_win_base_q;
    fill_abort_o     = 1'b0;
    fill_lane_ok        = 1'b0;
    fill_lane_take      = 1'b0;
    fill_stop           = 1'b0;
    fill_pc_o        = '0;
    fill_inst_o      = '0;
    fill_len_o       = '0;
    fill_next_pc_o   = '0;
    fill_is_branch_o = '0;

    if (flush_all_i) begin
      // 路径被切断：窗口整体丢弃（loopbuf 的 invalidate_i 同拍清体/半填）。
      win_active_nxt  = 1'b0;
      win_len_nxt     = '0;
      win_prev_br_nxt = 1'b0;
    end else begin
      for (int i = 0; i < CORE_WIDTH; i++) begin
        if (fill_stop) break;   // 本拍已 arm/abort：本拍后续 lane 不再入体
        // 只有**真正被 rename 接收**的 lane 才进 loop 体（I-19）：ibuf 只弹出
        // dec_acc_num_i 条，未被接收的条目下拍会重新出现在 lane 0。若这里按整批
        // 采信，loop 体会混入被重复呈现的条目（重复/顺序错乱）。
        fill_lane_ok   = ibuf_rd_valid_i[i] && dec_ready_i &&
                         (i < int'(dec_acc_num_i)) && !ibuf_rd_exc_valid_i[i];
        fill_lane_take = 1'b0;
        if (fill_lane_ok) begin
          if (!win_active_nxt) begin
            // 锚点出现：开窗（armed 时不重填，体已在）
            if (fill_cand_valid_q && !loop_armed_i && !loop_overflow_i &&
                (ibuf_rd_pc_i[i] == fill_cand_target_q)) begin
              win_active_nxt  = 1'b1;
              win_base_nxt    = ibuf_rd_pc_i[i];
              // 起始 lane 必须立即满足"pc == 期望后继"，否则会被连续性检查
              // 当成跳变（窗口刚开就 abort）。
              win_next_nxt    = ibuf_rd_pc_i[i];
              win_len_nxt     = 8'd0;
              win_prev_br_nxt = 1'b0;
              fill_base_o  = ibuf_rd_pc_i[i];
              fill_lane_take  = 1'b1;
            end
          end else begin
            fill_lane_take = 1'b1;
          end

          if (fill_lane_take) begin
            if (ibuf_rd_pc_i[i] != win_next_nxt) begin
              // 跳变：合法的只有"回边闭合"
              if ((ibuf_rd_pc_i[i] == win_base_nxt) && win_prev_br_nxt &&
                  (win_len_nxt != 8'd0)) begin
                // 上一 lane 已写入体尾，本拍只做 arm（cnt=0 的 fill_last）
                fill_valid_o = 1'b1;
                fill_base_o  = win_base_nxt;
                fill_last_o  = 1'b1;
                win_active_nxt  = 1'b0;
                win_len_nxt     = '0;
                win_prev_br_nxt = 1'b0;
                fill_stop       = 1'b1;
              end else begin
                fill_abort_o = 1'b1;
                win_active_nxt  = 1'b0;
                win_len_nxt     = '0;
                win_prev_br_nxt = 1'b0;
                fill_stop       = 1'b1;
              end
            end else if (win_prev_br_nxt) begin
              // 上一条是已预测 taken 的分支却没跳（顺序到达）：体内分支必须立刻
              // 闭合，否则体形错误 —— 宁可不填，也绝不把内层分支抓成体。
              fill_abort_o = 1'b1;
              win_active_nxt  = 1'b0;
              win_len_nxt     = '0;
              win_prev_br_nxt = 1'b0;
              fill_stop       = 1'b1;
            end else if (!loop_lane_legal(ibuf_rd_inst_i[i], ibuf_rd_pred_i[i])) begin
              fill_abort_o = 1'b1;
              win_active_nxt  = 1'b0;
              win_len_nxt     = '0;
              win_prev_br_nxt = 1'b0;
              fill_stop       = 1'b1;
            end else if (win_len_nxt >= 8'd128) begin
              fill_abort_o = 1'b1;          // 体超预留：放弃本次窗口
              win_active_nxt  = 1'b0;
              win_len_nxt     = '0;
              win_prev_br_nxt = 1'b0;
              fill_stop       = 1'b1;
            end else begin
              // 顺序 lane：入体
              fill_valid_o = 1'b1;
              fill_base_o  = win_base_nxt;
              win_next_nxt = ibuf_rd_pc_i[i] +
                             {{(VA_W-3){1'b0}}, fe_len_bytes(ibuf_rd_len_i[i])};
              fill_pc_o[fill_cnt_o]       = ibuf_rd_pc_i[i];
              fill_inst_o[fill_cnt_o]     = ibuf_rd_inst_i[i];
              fill_len_o[fill_cnt_o]      = ibuf_rd_len_i[i];
              // 条目里的"后继 PC"是**体系结构后继**：体尾分支的后继就是回边目标
              // （= 体首）。pc_gen 用这一条线同时完成体内推进与回边闭环。
              // 若下一拍没有出现该回边，窗口在跳变检查里被丢弃，这个乐观值不会被用。
              fill_next_pc_o[fill_cnt_o]  = ibuf_rd_pred_i[i][5] ? win_base_nxt
                                                                    : win_next_nxt;
              fill_is_branch_o[fill_cnt_o]= ibuf_rd_pred_i[i][5];
              fill_cnt_o   = fill_cnt_o + 3'd1;
              win_len_nxt     = win_len_nxt + 8'd1;
              // 分支只允许出现在体尾：它之后必须立刻出现回边（下一 lane 的跳变
              // 检查强制这一点），因此体内不会存在"分支后还有顺序指令"的体。
              // 断链判据只看"**预测 taken** 的分支"（`ibuf_rd_ptaken_i`），不看
              // `is_branch`：body 里允许存在 not-taken 的条件分支（顺序流过），
              // 只有"本该跳却没有跳"才是路径断裂。用 is_branch 时 CoreMark 内层
              // 循环（体内含条件分支）每一轮都判断裂 ⇒ 永远不成体（实测 armed=0）。
              // 闭合判据同样要求体尾是 predicted-taken 分支（下面的回边检查）。
              win_prev_br_nxt = ibuf_rd_ptaken_i[i] && !ibuf_rd_pred_i[i][4];
            end
          end
        end
      end
    end
  end

  end else begin : g_prefix
  // =========================================================================
  // IMPL=1：前缀化实现（交付）
  // =========================================================================
  // lane 可参与（= 本拍真正被 rename 接收的条目；与串行版同一判据）
  logic [CORE_W-1:0] ok;
  always_comb begin
    for (int i = 0; i < CORE_W; i++)
      ok[i] = ibuf_rd_valid_i[i] && dec_ready_i && (i < int'(dec_acc_num_i)) &&
              !ibuf_rd_exc_valid_i[i];
  end

  // 起点：窗口已开 ⇒ 从 lane 0 继续；未开 ⇒ 找锚点（第一个 pc==候选目标 的 ok lane）
  logic       start_v;
  logic [2:0] start_l;
  always_comb begin
    start_v = fill_win_active_q;
    start_l = 3'd0;
    if (!fill_win_active_q) begin
      start_v = 1'b0;
      if (fill_cand_valid_q && !loop_armed_i && !loop_overflow_i) begin
        for (int i = CORE_W-1; i >= 0; i--)
          if (ok[i] && (ibuf_rd_pc_i[i] == fill_cand_target_q)) begin
            start_v = 1'b1;
            start_l = 3'(i);
          end
      end
    end
  end

  logic [CORE_W-1:0] part;        // 本拍参与（起点之后 + ok）
  always_comb begin
    for (int i = 0; i < CORE_W; i++)
      part[i] = ok[i] && (fill_win_active_q || (start_v && (i >= int'(start_l))));
  end

  // 每个 lane 的"前一条参与 lane"（= 最近的低位参与 lane；无则不存在）
  logic [CORE_W-1:0] pex;
  logic [2:0]        pidx [CORE_W];
  always_comb begin
    for (int i = 0; i < CORE_W; i++) begin
      pex[i]  = 1'b0;
      pidx[i] = 3'd0;
      for (int j = i-1; j >= 0; j--)
        if (part[j]) begin
          pex[i]  = 1'b1;
          pidx[i] = 3'(j);
          break;
        end
    end
  end

  logic [VA_W-1:0] base_used;
  assign base_used = fill_win_active_q ? fill_win_base_q : ibuf_rd_pc_i[start_l];

  logic [VA_W-1:0] exp_pc  [CORE_W];
  logic [VA_W-1:0] take_nx [CORE_W];   // 本 lane 入体时的"后继 PC"
  logic            pbr     [CORE_W];   // 前一条是 predicted-taken 分支
  logic            contig  [CORE_W];
  logic            legal   [CORE_W];
  logic [3:0]      take_b4 [CORE_W];   // 本 lane 之前已入体条数（= 参与前缀计数）
  logic [7:0]      len_b4  [CORE_W];
  logic            cnd     [CORE_W];   // 本 lane 会终止窗口

  always_comb begin
    // 参与前缀计数（take 前＝参与数，因为失败之前每条参与 lane 都入体）
    for (int i = 0; i < CORE_W; i++) begin
      take_b4[i] = 4'd0;
      for (int j = 0; j < CORE_W; j++)
        if (part[j] && (j < i)) take_b4[i] = take_b4[i] + 4'd1;
      len_b4[i] = fill_win_active_q ? (fill_win_len_q + {4'd0, take_b4[i]})
                                    : {4'd0, take_b4[i]};
    end
    for (int i = 0; i < CORE_W; i++) begin
      // 相邻 ibuf 条目本就按程序序连续 ⇒ 连续性只需与"前一条参与 lane"比
      exp_pc[i]  = pex[i] ? (ibuf_rd_pc_i[pidx[i]] +
                             {{(VA_W-3){1'b0}}, fe_len_bytes(ibuf_rd_len_i[pidx[i]])})
                          : (fill_win_active_q ? fill_win_next_q
                                               : ibuf_rd_pc_i[start_l]);
      pbr[i]     = (LFW_MUTANT && part[i]) ? 1'b0
                 : pex[i] ? (ibuf_rd_ptaken_i[pidx[i]] && !ibuf_rd_pred_i[pidx[i]][4])
                          : (fill_win_active_q ? fill_win_prev_br_q : 1'b0);
      contig[i]  = (ibuf_rd_pc_i[i] == exp_pc[i]);
      legal[i]   = loop_lane_legal(ibuf_rd_inst_i[i], ibuf_rd_pred_i[i]);
      take_nx[i] = ibuf_rd_pc_i[i] + {{(VA_W-3){1'b0}}, fe_len_bytes(ibuf_rd_len_i[i])};
      cnd[i]     = part[i] && (!contig[i] || pbr[i] || !legal[i] || (len_b4[i] >= 8'd128));
    end
  end

  // 终止前缀 OR（4 轮并行前缀）
  logic [CORE_W-1:0] term;
  always_comb begin
    logic [CORE_W-1:0] inc;
    for (int i = 0; i < CORE_W; i++) inc[i] = cnd[i];
    for (int s = 0; s < 3; s++)
      for (int i = CORE_W-1; i >= (1 << s); i--)
        inc[i] = inc[i] | inc[i - (1 << s)];
    term[0] = 1'b0;
    for (int i = 1; i < CORE_W; i++) term[i] = inc[i-1];
  end

  logic [CORE_W-1:0] take;
  logic [CORE_W-1:0] f1st;     // 首个终止 lane
  logic              close_hit;
  /* verilator lint_off UNUSEDSIGNAL */  // close_l 仅调试/断言用
  logic [2:0]        close_l;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    for (int i = 0; i < CORE_W; i++) begin
      take[i] = part[i] && !cnd[i] && !term[i];
      f1st[i] = cnd[i] && !term[i];
    end
    close_hit = 1'b0;
    close_l   = 3'd0;
    for (int i = 0; i < CORE_W; i++)
      if (f1st[i] && !contig[i] && (ibuf_rd_pc_i[i] == base_used) && pbr[i] &&
          (len_b4[i] != 8'd0)) begin
        close_hit = 1'b1;
        close_l   = 3'(i);
      end
  end

  // 入体 lane 的落槽（slot = 本 lane 之前的 take 数）
  logic [3:0] slot [CORE_W];
  always_comb begin
    for (int i = 0; i < CORE_W; i++) begin
      slot[i] = 4'd0;
      for (int j = 0; j < CORE_W; j++)
        if (take[j] && (j < i)) slot[i] = slot[i] + 4'd1;
    end
  end

  logic [2:0] cnt;
  always_comb begin
    cnt = 3'd0;
    for (int i = 0; i < CORE_W; i++) if (take[i]) cnt = cnt + 3'd1;
  end

  // 最后一个 take lane（决定 win_next_nxt / win_prev_br_nxt）
  /* verilator lint_off UNUSEDSIGNAL */
  logic       last_v;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0] last_l;
  always_comb begin
    last_v = 1'b0;
    last_l = 3'd0;
    for (int i = 0; i < CORE_W; i++)
      if (take[i]) begin last_v = 1'b1; last_l = 3'(i); end
  end

  logic any_take;
  assign any_take = (|take);

  always_comb begin
    // 默认保持
    win_active_nxt  = fill_win_active_q;
    win_base_nxt    = fill_win_base_q;
    win_next_nxt    = fill_win_next_q;
    win_len_nxt     = fill_win_len_q;
    win_prev_br_nxt = fill_win_prev_br_q;
    fill_valid_o    = 1'b0;
    fill_cnt_o      = 3'd0;
    fill_last_o     = 1'b0;
    fill_base_o     = fill_win_base_q;
    fill_abort_o    = 1'b0;
    fill_pc_o        = '0;
    fill_inst_o      = '0;
    fill_len_o       = '0;
    fill_next_pc_o   = '0;
    fill_is_branch_o = '0;

    if (flush_all_i) begin
      // 路径被切断：窗口整体丢弃（调用方的 invalidate 同拍清体）
      win_active_nxt  = 1'b0;
      win_len_nxt     = '0;
      win_prev_br_nxt = 1'b0;
    end else if (start_v) begin
      // ---- 入体 lane（槽位压实）----
      fill_valid_o = any_take;
      fill_cnt_o   = cnt;
      fill_base_o  = (any_take || close_hit) ? base_used : fill_win_base_q;
      for (int i = 0; i < CORE_W; i++)
        if (take[i]) begin
          fill_pc_o[slot[i][2:0]]        = ibuf_rd_pc_i[i];
          fill_inst_o[slot[i][2:0]]      = ibuf_rd_inst_i[i];
          fill_len_o[slot[i][2:0]]       = ibuf_rd_len_i[i];
          fill_is_branch_o[slot[i][2:0]] = ibuf_rd_pred_i[i][5];
          // 体尾分支的后继 = 回边目标（乐观值；下拍若没出现回边，窗口在下面的
          // 跳变检查里被丢弃，不会被用到）
          fill_next_pc_o[slot[i][2:0]]   = ibuf_rd_pred_i[i][5] ? base_used : take_nx[i];
        end
      // ---- 闭合 / abort / 推进 ----
      if (close_hit) begin
        fill_valid_o    = 1'b1;
        fill_last_o     = 1'b1;
        fill_base_o     = base_used;
        win_active_nxt  = 1'b0;
        win_len_nxt     = '0;
        win_prev_br_nxt = 1'b0;
      end else if (any_take) begin
        win_active_nxt  = 1'b1;
        win_base_nxt    = base_used;
        win_next_nxt    = take_nx[last_l];
        win_len_nxt     = (fill_win_active_q ? fill_win_len_q : 8'd0) + {5'd0, cnt};
        win_prev_br_nxt = ibuf_rd_ptaken_i[last_l] && !ibuf_rd_pred_i[last_l][4];
      end else if (start_v && !fill_win_active_q) begin
        // 锚点存在但一条都没入体（例如 legal/连续失败）⇒ 按 abort 处理
        fill_abort_o    = 1'b1;
        win_active_nxt  = 1'b0;
        win_len_nxt     = '0;
        win_prev_br_nxt = 1'b0;
      end
      // 终止（非回边闭合）⇒ abort：窗口态整体清零（与原实现一致）
      if (|f1st && !close_hit) begin
        fill_abort_o    = 1'b1;
        win_active_nxt  = 1'b0;
        win_len_nxt     = '0;
        win_prev_br_nxt = 1'b0;
      end
    end
  end
  end
  endgenerate
endmodule
