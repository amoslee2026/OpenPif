// openpif_fe_stream_probe.sv — 取指流检查器的**事件转储与调试探针**（纯诊断）
//
// 职责（I-567 拆分：判据留在 `fe_stream_check.sv`，这里只有观测与打印）
//   1. 事件环形缓冲（48 拍）：F1 组接受 / ibuf 写块 / 重定向 / F3 对齐决策 /
//      loop 写 / flush-fence / F1 taken 放弃挂起 stitch —— 违规时整段转储；
//   2. `[i178]` 观测计数：组内"预测 taken 的 lane"之后仍交付了多少 lane；
//   3. `+fe_chk_verbose` / `+fe_chk_wr_from=<cycle>` / `+fe_chk_dbg=<cycle>` 三类排障打印。
//
// 与检查器的关系
//   **零耦合**：本模块从**同一批 DUT 原始信号**独立推导事件（不读检查器内部状态），
//   只额外接一个 `i_dump_req_i` 脉冲（检查器判到违规/守卫触发时请求转储一次）。
//   ⇒ 本模块的任何改动都不可能改变判定（`viol_n`/`guard_n`/`$error` 全在检查器里）。
//   检查器那边对应的输出是 `o_dump_req`（寄存一拍），因此转储会晚一拍打印。
//
// 为什么单列一个文件（I-567）
//   guideline §1 文件规模 ≤600 行的正解是**按职责拆分**：检查器 717 行里约 140 行是
//   "只打印、不判定"的探针代码（事件环 + 三类 plusarg 打印 + i178 观测）。拆出后
//   判据文件回到 600 行以内，且探针可以单独实例化/单独关掉。
//
// @spec-ref spec/design/microarch/frontend.md §5（对齐/拼接/ibuf 记账）
// @agent-caution 本模块**只读** DUT 信号、只 `$display`；不得在此实现任何判定。
module openpif_fe_stream_probe
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // 检查器请求转储（寄存一拍；违规/守卫触发时置位一次）
    input  logic                    i_dump_req_i,

    // ---- F1 组（与检查器同源）--------------------------------------------
    input  logic                    f1_acc_i,
    input  logic [VA_W-1:0]         f1_pc_i,
    input  logic [6:0]              f1_bytes_i,
    input  logic                    f1_bt_i,
    input  logic [VA_W-1:0]         f1_btgt_i,
    input  logic                    f1_loop_hit_i,

    // ---- 对齐扫描产物 -----------------------------------------------------
    input  logic                    al_ld_i,
    input  logic                    al_fault_i,
    input  logic [3:0]              al_cnt_i,
    input  logic [FETCH_INST-1:0][VA_W-1:0] al_lane_pc_i,
    input  logic [FETCH_INST-1:0][1:0]      al_lane_len_i,
    input  logic                    al_bt_i,
    input  logic [VA_W-1:0]         al_bpc_i,
    input  logic                    al_more_i,
    input  logic                    w_stitch_valid_i,
    input  logic [VA_W-1:0]         w_stitch_pc_i,

    // ---- ibuf 写口 --------------------------------------------------------
    input  logic                    wr_valid_i,
    input  logic                    wr_ready_i,
    input  logic [3:0]              wr_cnt_i,
    input  logic [FETCH_INST-1:0][VA_W-1:0] wr_pc_i,
    input  logic [FETCH_INST-1:0][1:0]      wr_len_i,
    input  logic [FETCH_INST-1:0]           wr_ptaken_i,
    input  logic [FETCH_INST-1:0][VA_W-1:0] wr_ptgt_i,
    input  logic [FETCH_INST-1:0][2:0]      wr_ftq_i,
    input  logic                    loop_wr_i,

    // ---- 重定向 / F3 / flush ---------------------------------------------
    input  logic                    e1_valid_i,
    input  logic [VA_W-1:0]         e1_pc_i,
    input  logic                    trap_valid_i,
    input  logic [VA_W-1:0]         trap_pc_i,
    input  logic                    fence_i,
    input  logic                    f3_redir_i,
    input  logic [VA_W-1:0]         f3_redir_pc_i,
    input  logic                    flush_i,
    input  logic                    f3_align_i,
    input  logic [VA_W-1:0]         f3_pc_i,
    input  logic [VA_W-1:0]         f3_sel_pc_i,
    input  logic                    f3_sel_i,
    input  logic                    f3_need_redir_i,
    input  logic                    f3_lat_i
);

  localparam int EVN = 48;      // 事件环形缓冲深度（与拆前一致）

  bit              fe_chk_verbose;
  initial fe_chk_verbose = $test$plusargs("fe_chk_verbose");
  // +fe_chk_wr_from=<cycle>：从该拍起逐束打印 ibuf 写块（默认关闭，排障用）。
  int              fe_chk_wr_from;
  initial begin
    if (!$value$plusargs("fe_chk_wr_from=%d", fe_chk_wr_from)) fe_chk_wr_from = -1;
  end
  // +fe_chk_dbg=<cycle>：从该拍起打印 al_ld 块（判据侧的 credit 事件由检查器自己打印）。
  int              fe_chk_dbg;
  initial begin
    if (!$value$plusargs("fe_chk_dbg=%d", fe_chk_dbg)) fe_chk_dbg = -1;
  end

  // 自己的拍号（与检查器同源复位/同拍递增 ⇒ 数值一致）
  logic [63:0]     cyc;

  // ---- stitch 挂起、F1 组的影子（为 kind 7 与 dump 的上下文）--------------
  bit              st_pend;
  logic [VA_W-1:0] st_pc;
  bit              f1_have;
  logic [VA_W-1:0] f1_pc_q;
  logic [6:0]      f1_bytes_q;
  bit              f1_bt_q;
  logic [VA_W-1:0] f1_btgt_q;

  // ---- 事件环形缓冲 -----------------------------------------------------
  //   kind: 1 = F1 组接受, 2 = ibuf 写块, 3 = 重定向, 4 = F3 对齐决策,
  //         5 = loop 写, 6 = flush / fence, 7 = F1 taken 预测放弃挂起 stitch
  logic [3:0]      ev_kind [EVN];
  logic [63:0]     ev_cyc  [EVN];
  logic [VA_W-1:0] ev_pc0  [EVN];
  logic [VA_W-1:0] ev_pc1  [EVN];
  logic [31:0]     ev_info [EVN];
  int              ev_wr;

  task automatic ev_push(input logic [3:0] kind, input logic [VA_W-1:0] pc0,
                         input logic [VA_W-1:0] pc1, input logic [31:0] info);
    ev_kind[ev_wr] = kind;
    ev_cyc [ev_wr] = cyc;
    ev_pc0 [ev_wr] = pc0;
    ev_pc1 [ev_wr] = pc1;
    ev_info[ev_wr] = info;
    ev_wr = (ev_wr + 1) % EVN;
  endtask

  task automatic ev_dump();
    int i, idx;
    $display("[fe_chk] ---- last %0d events (oldest first) ----", EVN);
    for (i = 0; i < EVN; i++) begin
      idx = (ev_wr + i) % EVN;
      case (ev_kind[idx])
        4'd1: $display("[fe_chk]  c=%0d F1grp pc=%h bytes=%0d bt=%b btgt=%h",
                       ev_cyc[idx], ev_pc0[idx], ev_info[idx][6:0],
                       ev_info[idx][7], ev_pc1[idx]);
        4'd2: $display("[fe_chk]  c=%0d WR    pc0=%h cnt=%0d ftq=%0d",
                       ev_cyc[idx], ev_pc0[idx], ev_info[idx][5:0],
                       ev_info[idx][10:8]);
        4'd3: $display("[fe_chk]  c=%0d RDR   tgt=%h kind=%0d",
                       ev_cyc[idx], ev_pc1[idx], ev_info[idx][3:0]);
        4'd4: $display("[fe_chk]  c=%0d F3    pc=%h selpc=%h sel=%b need=%b lat=%b",
                       ev_cyc[idx], ev_pc0[idx], ev_pc1[idx], ev_info[idx][0],
                       ev_info[idx][1], ev_info[idx][2]);
        4'd5: $display("[fe_chk]  c=%0d LOOPWR", ev_cyc[idx]);
        4'd6: $display("[fe_chk]  c=%0d FLUSH", ev_cyc[idx]);
        4'd7: $display("[fe_chk]  c=%0d ST_DROP st_pc=%h btgt=%h",
                       ev_cyc[idx], ev_pc0[idx], ev_pc1[idx]);
        default: ;
      endcase
    end
    $display("[fe_chk] ---- end events ----");
  endtask

  // ---- I-178 计数：组内"预测 taken 的 lane"之后仍交付了吗？----------------
  // 断言口径：F1 由 uBTB 改道的组必须在 taken 分支所在 lane 处截断，即最后一个
  // 交付 lane 的 pc ≤ 分支 pc。SIM-only 计数 + 前 8 例打印；**不参与任何判定**。
  integer lane_after_taken = 0;
  integer grp_with_taken   = 0;
  always_ff @(posedge clk_i) begin
    if (wr_valid_i && wr_ready_i && (wr_cnt_i != 0)) begin
      for (int i = 0; i < FETCH_INST; i++) begin
        if ((4'(i) < wr_cnt_i) && wr_ptaken_i[i]) begin
          grp_with_taken <= grp_with_taken + 1;
          for (int j = i + 1; j < FETCH_INST; j++) begin
            if (4'(j) < wr_cnt_i) begin
              lane_after_taken <= lane_after_taken + 1;
              if (lane_after_taken < 8)
                $display("[i178] c=%0d lane%0d(branch pc=%h) 之后仍交付 lane%0d pc=%h ptgt=%h (cnt=%0d)",
                         cyc, i, wr_pc_i[i], j, wr_pc_i[j], wr_ptgt_i[i], wr_cnt_i);
            end
          end
        end
      end
    end
  end
  final $display("[i178] groups_with_pred_taken=%0d lanes_after_taken=%0d",
                 grp_with_taken, lane_after_taken);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      cyc        <= '0;
      ev_wr      <= 0;
      st_pend    <= 1'b0;
      st_pc      <= '0;
      f1_have    <= 1'b0;
      f1_pc_q    <= '0;
      f1_bytes_q <= '0;
      f1_bt_q    <= 1'b0;
      f1_btgt_q  <= '0;
    end else begin
      cyc <= cyc + 1;

      // ---- stitch 产生 / 被 F1 taken 预测放弃（与判据侧同条件）----------
      if (w_stitch_valid_i) begin
        st_pend <= 1'b1;
        st_pc   <= w_stitch_pc_i;
      end
      if (!w_stitch_valid_i && st_pend && f1_acc_i && f1_bt_i && !f1_loop_hit_i &&
          (f1_pc_i[VA_W-1:6] != (st_pc[VA_W-1:6] + 1'b1)) &&
          (f1_btgt_i[VA_W-1:6] != (st_pc[VA_W-1:6] + 1'b1))) begin
        st_pend <= 1'b0;
        ev_push(4'd7, st_pc, f1_btgt_i, 32'd0);
      end

      // ---- 重定向 --------------------------------------------------------
      if (e1_valid_i) begin
        ev_push(4'd3, '0, e1_pc_i, 32'd1);
        st_pend <= 1'b0;
      end
      if (trap_valid_i) begin
        ev_push(4'd3, '0, trap_pc_i, 32'd2);
        st_pend <= 1'b0;
      end
      if (f3_redir_i) begin
        ev_push(4'd3, '0, f3_redir_pc_i, 32'd3);
        st_pend <= 1'b0;
      end

      // ---- fence / flush --------------------------------------------------
      if (fence_i) begin
        ev_push(4'd6, '0, '0, 32'd1);
        st_pend <= 1'b0;
      end else if (flush_i && !(e1_valid_i || trap_valid_i)) begin
        ev_push(4'd6, '0, '0, 32'd2);
      end

      // ---- F3 决策（事件；verbose 文本仍由检查器打印，那里有 seltgt/bm）----
      if (f3_align_i)
        ev_push(4'd4, f3_pc_i, f3_sel_pc_i,
                {29'd0, f3_sel_i, f3_need_redir_i, f3_lat_i});

      // ---- 对齐装载（排障打印）-------------------------------------------
      if (al_ld_i && (fe_chk_dbg >= 0) && (int'(cyc) >= fe_chk_dbg)) begin
        $display("[fe_dbg] c=%0d ALLD cnt=%0d more=%b bt=%b bpc=%h f1acc=%b f1pc=%h f1bt=%b f1tgt=%h flap=%0d fault=%b",
                 cyc, al_cnt_i, al_more_i, al_bt_i, al_bpc_i, f1_acc_i, f1_pc_i,
                 f1_bt_i, f1_btgt_i, f3_lat_i, al_fault_i);
        for (int i = 0; i < FETCH_INST; i++)
          if (4'(i) < al_cnt_i)
            $display("[fe_dbg]   lane%0d pc=%h len=%0d", i, al_lane_pc_i[i],
                     fe_len_bytes(al_lane_len_i[i]));
      end

      // ---- loop 旁路写 / ibuf 写块 ----------------------------------------
      if (loop_wr_i) begin
        st_pend <= 1'b0;
        ev_push(4'd5, '0, '0, 32'd0);
      end else if (wr_valid_i && wr_ready_i && (wr_cnt_i != 4'd0)) begin
        ev_push(4'd2, wr_pc_i[0], wr_pc_i[(wr_cnt_i > 4'd1) ? 1 : 0],
                {21'd0, wr_ftq_i[0], 3'd0, wr_cnt_i});
        if ((fe_chk_wr_from >= 0) && (int'(cyc) >= fe_chk_wr_from)) begin
          $write("[fe_chk] c=%0d WRBLK cnt=%0d:", cyc, wr_cnt_i);
          for (int i = 0; i < FETCH_INST; i++)
            if (4'(i) < wr_cnt_i) $write(" %h", wr_pc_i[i]);
          $write("\n");
        end
      end

      // ---- F1 组接受 ------------------------------------------------------
      if (f1_acc_i) begin
        f1_have      <= 1'b1;
        f1_pc_q      <= f1_pc_i;
        f1_bytes_q   <= f1_bytes_i;
        f1_bt_q      <= f1_bt_i;
        f1_btgt_q    <= f1_btgt_i;
        if (fe_chk_dbg >= 0 && int'(cyc) >= fe_chk_dbg)
          $display("[fe_dbg] c=%0d F1ACC pc=%h bytes=%0d bt=%b btgt=%h",
                   cyc, f1_pc_i, f1_bytes_i, f1_bt_i, f1_btgt_i);
        ev_push(4'd1, f1_pc_i, f1_btgt_i,
                {24'd0, f1_bt_i, f1_bytes_i});
      end

      // ---- 检查器请求转储（违规/守卫触发，寄存一拍）-----------------------
      if (i_dump_req_i) ev_dump();
    end
  end

endmodule
