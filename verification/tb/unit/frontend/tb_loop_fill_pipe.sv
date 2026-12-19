// tb_loop_fill_pipe.sv — loop 填充窗口「流水化（STG=2/3/4）」vs「单拍前缀化（IMPL=1）」
//                        **闭环逐拍等价** TB（2-01 深度化实验）
//
// 为什么要闭环
//   tb_loop_fill_equiv 把窗口态**外部给定**（每拍由 TB 驱动 wa_q/wb_q/…），那两个实现
//   都是纯组合函数。流水化实现把窗口态搬进了模块内部并按拍递推，唯一有意义的等价判据
//   是：**同一串 lane 批**喂给两边，流水实现给出的写口束与窗口态必须逐位等于单拍实现
//   对同一批 lane 给出的值。本 TB 就这么比（两边各自闭环推进自己的窗口态）：
//     u_ref        IMPL=1 + 外部窗口态寄存器（= fetch_top 单拍版接线，闭环）
//     u_d2/d3/d4   流水实现 STG=2/3/4（自带窗口态，闭环）
//
// 延迟口径（重要，别写错）
//   * 窗口态由 S 级写 ⇒ 三档 STG 的**状态**都只落后参考 1 拍（h_*[0]）。
//   * fill 写口束在 C/D 级 ⇒ 落后参考 **STG-1** 拍（h_*[0..2]）。
//   * 状态比较不需要 flush 屏蔽（kill_s 与参考的清零逐拍对齐）；
//     fill 比较在"捕获后被 flush 作废"的窗口内**必须**屏蔽：参考早已写出，而流水
//     实现按 kill 束丢弃该批——这是**要求的行为**（已作废的 fill 不得写进 loopbuf），
//     由下面的 A1 断言单独守。
//
// 判据
//   FAIL = 任一向量任一场不等（必须 0）；1e6 向量。
//   变异体（STG=2 且丢掉 prevbr 判据）必须被抓到，否则说明比较是空壳。
//   A1（kill 束）：flush 之后的 STG-1 拍内，fill_valid/fill_last/fill_abort 必须全 0
//      ——覆盖「fill 与 flush 同拍 / 隔拍 / 背靠背」三类定向场景。
//
// 覆盖的语义面
//   ① 体长 125..131（128 上限）② prevbr 边界 ③ 单 lane 回卷（回边闭合）
//   ④ 跨 4K ⑤ 组后续块（lane 数不足）⑥ flush 同拍/隔拍/背靠背
//
// 用法：./tb_loop_fill_pipe [+nvec=1000000] [+seed=123]
`timescale 1ns/1ps
module tb_loop_fill_pipe
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
();

  localparam int NW = LOOP_WR_PORTS;

  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  // ---- 激励 --------------------------------------------------------------
  logic [CORE_WIDTH-1:0]           rd_valid;
  logic [CORE_WIDTH-1:0][VA_W-1:0] rd_pc;
  logic [CORE_WIDTH-1:0][31:0]     rd_inst;
  logic [CORE_WIDTH-1:0][1:0]      rd_len;
  logic [CORE_WIDTH-1:0][5:0]      rd_pred;
  logic [CORE_WIDTH-1:0]           rd_ptaken;
  logic [CORE_WIDTH-1:0]           rd_exc;
  logic                            dec_ready;
  logic [3:0]                      dec_acc;
  logic                            flush_all;
  logic                            cand_v, armed, overflow;
  logic [VA_W-1:0]                 cand_t;

  // ---- 比对模型（IMPL=1 + 外部窗口态，与 fetch_top 单拍版接线一致）--------
  logic [VA_W-1:0] r_base_q, r_next_q;
  logic [7:0]      r_len_q;
  logic            r_act_q, r_pbr_q;
  logic            r_act_n, r_pbr_n;
  logic [VA_W-1:0] r_base_n, r_next_n;
  logic [7:0]      r_len_n;
  logic            r_fv, r_fl, r_fa;
  logic [2:0]      r_fc;
  logic [VA_W-1:0] r_fb;
  logic [NW-1:0][VA_W-1:0] r_fpc, r_fnx;
  logic [NW-1:0][31:0]     r_fin;
  logic [NW-1:0][1:0]      r_fln;
  logic [NW-1:0]           r_fib;

  openpif_loop_fill_win #(.IMPL(1)) u_ref (
      .ibuf_rd_valid_i(rd_valid), .ibuf_rd_pc_i(rd_pc), .ibuf_rd_inst_i(rd_inst),
      .ibuf_rd_len_i(rd_len), .ibuf_rd_pred_i(rd_pred), .ibuf_rd_ptaken_i(rd_ptaken),
      .ibuf_rd_exc_valid_i(rd_exc), .dec_ready_i(dec_ready), .dec_acc_num_i(dec_acc[2:0]),
      .flush_all_i(flush_all),
      .fill_win_active_q(r_act_q), .fill_win_base_q(r_base_q), .fill_win_next_q(r_next_q),
      .fill_win_len_q(r_len_q), .fill_win_prev_br_q(r_pbr_q),
      .fill_cand_valid_q(cand_v), .fill_cand_target_q(cand_t),
      .loop_armed_i(armed), .loop_overflow_i(overflow),
      .win_active_nxt(r_act_n), .win_prev_br_nxt(r_pbr_n), .win_base_nxt(r_base_n),
      .win_next_nxt(r_next_n), .win_len_nxt(r_len_n),
      .fill_valid_o(r_fv), .fill_pc_o(r_fpc), .fill_inst_o(r_fin), .fill_len_o(r_fln),
      .fill_next_pc_o(r_fnx), .fill_is_branch_o(r_fib), .fill_cnt_o(r_fc),
      .fill_last_o(r_fl), .fill_base_o(r_fb), .fill_abort_o(r_fa));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_act_q <= 1'b0; r_base_q <= '0; r_next_q <= '0; r_len_q <= '0; r_pbr_q <= 1'b0;
    end else begin
      r_act_q  <= r_act_n;
      r_base_q <= r_base_n;
      r_next_q <= r_next_n;
      r_len_q  <= r_len_n;
      r_pbr_q  <= r_pbr_n;
    end
  end

  // ---- 三个流水实现 + 一个变异体 ----------------------------------------
`define PIPE_DUT(NAME, STGV, MUTV)                                             \
  logic            NAME``_fv, NAME``_fl, NAME``_fa;                             \
  logic [2:0]      NAME``_fc;                                                   \
  logic [VA_W-1:0] NAME``_fb;                                                   \
  logic [NW-1:0][VA_W-1:0] NAME``_fpc, NAME``_fnx;                              \
  logic [NW-1:0][31:0]     NAME``_fin;                                          \
  logic [NW-1:0][1:0]      NAME``_fln;                                          \
  logic [NW-1:0]           NAME``_fib;                                          \
  logic            NAME``_wa, NAME``_wpb;                                       \
  logic [VA_W-1:0] NAME``_wb, NAME``_wn;                                        \
  logic [7:0]      NAME``_wl;                                                   \
  openpif_loop_fill_pipe #(.STG(STGV), .MUTANT(MUTV)) NAME (                    \
      .clk_i(clk), .rst_n_i(rst_n),                                             \
      .ibuf_rd_valid_i(rd_valid), .ibuf_rd_pc_i(rd_pc), .ibuf_rd_inst_i(rd_inst),\
      .ibuf_rd_pc_arr_i(rd_pc), .ibuf_rd_ofs_i(rd_ofs0),                          \
      .ibuf_rd_ofs_vld_i(1'b0),                                                   \
      .ibuf_rd_len_i(rd_len), .ibuf_rd_pred_i(rd_pred),                          \
      .ibuf_rd_ptaken_i(rd_ptaken), .ibuf_rd_exc_valid_i(rd_exc),                \
      .dec_ready_i(dec_ready), .dec_acc_num_i(dec_acc[2:0]),                     \
      .flush_all_i(flush_all),                                                   \
      .cand_valid_i(cand_v), .cand_target_i(cand_t),                             \
      .loop_armed_i(armed), .loop_overflow_i(overflow),                          \
      .fill_valid_o(NAME``_fv), .fill_pc_o(NAME``_fpc), .fill_inst_o(NAME``_fin),\
      .fill_len_o(NAME``_fln), .fill_next_pc_o(NAME``_fnx),                      \
      .fill_is_branch_o(NAME``_fib), .fill_cnt_o(NAME``_fc),                     \
      .fill_last_o(NAME``_fl), .fill_base_o(NAME``_fb), .fill_abort_o(NAME``_fa),\
      .win_active_o(NAME``_wa), .win_base_o(NAME``_wb), .win_next_o(NAME``_wn),  \
      .win_len_o(NAME``_wl), .win_prev_br_o(NAME``_wpb));

  // 零拍锥分解后新增的偏移域输入：本 TB 只测阵列腿（逐位等价于旧式），
  // 故 `ofs_vld=0`、阵列 pc = 被驱动的 pc、偏移接零（直通腿由核级 i10 逐位覆盖）。
  logic [NW-1:0][7:0] rd_ofs0;
  assign rd_ofs0 = '0;

  `PIPE_DUT(u_d2, 2, 1'b0)
  `PIPE_DUT(u_d3, 3, 1'b0)
  `PIPE_DUT(u_d4, 4, 1'b0)
  `PIPE_DUT(u_mut, 2, 1'b1)

  // ---- 参考输出历史（h[0] = 上一拍采到的参考组合输出 / 状态）-------------
  logic [VA_W-1:0] h_base [3];
  logic [VA_W-1:0] h_next [3];
  logic [7:0]      h_len  [3];
  logic            h_act  [3];
  logic            h_pbr  [3];
  logic            h_fv   [3];
  logic            h_fl   [3];
  logic            h_fa   [3];
  logic [2:0]      h_fc   [3];
  logic [VA_W-1:0] h_fb   [3];
  logic [NW-1:0][VA_W-1:0] h_fpc [3];
  logic [NW-1:0][VA_W-1:0] h_fnx [3];
  logic [NW-1:0][31:0]     h_fin [3];
  logic [NW-1:0][1:0]      h_fln [3];
  logic [NW-1:0]           h_fib [3];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int k = 0; k < 3; k++) begin
        h_base[k] <= '0; h_next[k] <= '0; h_len[k] <= '0;
        h_act[k] <= 1'b0; h_pbr[k] <= 1'b0;
        h_fv[k] <= 1'b0; h_fl[k] <= 1'b0; h_fa[k] <= 1'b0; h_fc[k] <= 3'd0; h_fb[k] <= '0;
        h_fpc[k] <= '0; h_fnx[k] <= '0; h_fin[k] <= '0; h_fln[k] <= '0; h_fib[k] <= '0;
      end
    end else begin
      h_base[0] <= r_base_q; h_next[0] <= r_next_q; h_len[0] <= r_len_q;
      h_act[0]  <= r_act_q;  h_pbr[0]  <= r_pbr_q;
      h_fv[0]   <= r_fv; h_fl[0] <= r_fl; h_fa[0] <= r_fa; h_fc[0] <= r_fc; h_fb[0] <= r_fb;
      h_fpc[0]  <= r_fpc; h_fnx[0] <= r_fnx; h_fin[0] <= r_fin;
      h_fln[0]  <= r_fln; h_fib[0] <= r_fib;
      for (int k = 1; k < 3; k++) begin
        h_base[k] <= h_base[k-1]; h_next[k] <= h_next[k-1]; h_len[k] <= h_len[k-1];
        h_act[k]  <= h_act[k-1];  h_pbr[k]  <= h_pbr[k-1];
        h_fv[k]   <= h_fv[k-1]; h_fl[k] <= h_fl[k-1]; h_fa[k] <= h_fa[k-1];
        h_fc[k]   <= h_fc[k-1]; h_fb[k] <= h_fb[k-1];
        h_fpc[k]  <= h_fpc[k-1]; h_fnx[k] <= h_fnx[k-1]; h_fin[k] <= h_fin[k-1];
        h_fln[k]  <= h_fln[k-1]; h_fib[k] <= h_fib[k-1];
      end
    end
  end

  logic [2:0] flush_hist;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) flush_hist <= '0;
    else        flush_hist <= {flush_hist[1:0], flush_all};
  end

  // ---- 计分 --------------------------------------------------------------
  longint unsigned nvec, bad2, bad3, bad4, mut_caught, bad_kill, masked;
  longint unsigned n_win, n_fill, n_close, n_abort, n_ptk;
  int nprint;
  int unsigned seed;
  function automatic int unsigned lfsr(input int unsigned s);
    lfsr = s ^ (s << 13) ^ (s >> 17) ^ (s << 5);
  endfunction

  `define S_ACT(k)  ((k)==0 ? u_d2_wa  : ((k)==1 ? u_d3_wa  : u_d4_wa))
  `define S_BAS(k)  ((k)==0 ? u_d2_wb  : ((k)==1 ? u_d3_wb  : u_d4_wb))
  `define S_NXT(k)  ((k)==0 ? u_d2_wn  : ((k)==1 ? u_d3_wn  : u_d4_wn))
  `define S_LEN(k)  ((k)==0 ? u_d2_wl  : ((k)==1 ? u_d3_wl  : u_d4_wl))
  `define S_PBR(k)  ((k)==0 ? u_d2_wpb : ((k)==1 ? u_d3_wpb : u_d4_wpb))
  `define F_VAL(k)  ((k)==0 ? u_d2_fv  : ((k)==1 ? u_d3_fv  : u_d4_fv))
  `define F_CNT(k)  ((k)==0 ? u_d2_fc  : ((k)==1 ? u_d3_fc  : u_d4_fc))
  `define F_LST(k)  ((k)==0 ? u_d2_fl  : ((k)==1 ? u_d3_fl  : u_d4_fl))
  `define F_BAS(k)  ((k)==0 ? u_d2_fb  : ((k)==1 ? u_d3_fb  : u_d4_fb))
  `define F_ABT(k)  ((k)==0 ? u_d2_fa  : ((k)==1 ? u_d3_fa  : u_d4_fa))
  `define F_PC(k)   ((k)==0 ? u_d2_fpc : ((k)==1 ? u_d3_fpc : u_d4_fpc))
  `define F_IN(k)   ((k)==0 ? u_d2_fin : ((k)==1 ? u_d3_fin : u_d4_fin))
  `define F_LN(k)   ((k)==0 ? u_d2_fln : ((k)==1 ? u_d3_fln : u_d4_fln))
  `define F_NX(k)   ((k)==0 ? u_d2_fnx : ((k)==1 ? u_d3_fnx : u_d4_fnx))
  `define F_IB(k)   ((k)==0 ? u_d2_fib : ((k)==1 ? u_d3_fib : u_d4_fib))

  // k = 0/1/2 (STG=2/3/4)。状态历史 = h[0]；fill 历史 = h[k]
  task automatic cmp(input int k);
    logic   dv;
    logic   msk;
    string  dn;
    begin
      dv  = 1'b0;
      dn  = "";
      // ---- 窗口态：三档都落后 1 拍 ----
      // flush 拍两边在同一批边沿清零（流水侧的 kill_s 含当拍 flush），比"延迟 1 拍"的
      // 参考早一拍 ⇒ flush 当拍/上一拍的窗口态不可比（fill 束另有 A1 断言守）。
      if (!(flush_all | flush_hist[0])) begin
        if (h_act[0]  !== `S_ACT(k)) begin dv=1; if (dn=="") dn="win_active"; end
        if (h_len[0]  !== `S_LEN(k)) begin dv=1; if (dn=="") dn="win_len"; end
        // base/next/prev_br 在**未开窗**时是死值（S 级只在 win_active 时用它们）；
        // flush 之后两边冻结的是不同批的快照，故未开窗时不比。
        if (h_act[0] || `S_ACT(k)) begin
          if (h_base[0] !== `S_BAS(k)) begin dv=1; if (dn=="") dn="win_base"; end
          if (h_next[0] !== `S_NXT(k)) begin dv=1; if (dn=="") dn="win_next"; end
          if (h_pbr[0]  !== `S_PBR(k)) begin dv=1; if (dn=="") dn="win_prev_br"; end
        end
      end
      // ---- fill 写口束：落后 STG-1 拍；flush 在飞行窗口内时按设计丢弃 ⇒ 屏蔽 ----
      // 输出对应的批 = 采样拍往前 k 拍；流水实现在 [批, 采样拍] 内的**任何** flush 都丢它
      // （保守丢弃 = 要求的行为），而比对模型只在"批自己那拍"丢 ⇒ 任何近 4 拍内有 flush
      // 的向量都不比 fill 束（改由 A1 kill 断言守）。窗口态比较**不**屏蔽。
      msk = flush_all | (|flush_hist);
      if (msk) masked = masked + 1;
      else begin
        if (h_fv[k]  !== `F_VAL(k)) begin dv=1; if (dn=="") dn="fill_valid"; end
        if (h_fc[k]  !== `F_CNT(k)) begin dv=1; if (dn=="") dn="fill_cnt"; end
        if (h_fl[k]  !== `F_LST(k)) begin dv=1; if (dn=="") dn="fill_last"; end
        if (h_fb[k]  !== `F_BAS(k)) begin dv=1; if (dn=="") dn="fill_base"; end
        if (h_fa[k]  !== `F_ABT(k)) begin dv=1; if (dn=="") dn="fill_abort"; end
        if (h_fpc[k] !== `F_PC(k))  begin dv=1; if (dn=="") dn="fill_pc"; end
        if (h_fin[k] !== `F_IN(k))  begin dv=1; if (dn=="") dn="fill_inst"; end
        if (h_fln[k] !== `F_LN(k))  begin dv=1; if (dn=="") dn="fill_len"; end
        if (h_fnx[k] !== `F_NX(k))  begin dv=1; if (dn=="") dn="fill_next_pc"; end
        if (h_fib[k] !== `F_IB(k))  begin dv=1; if (dn=="") dn="fill_is_branch"; end
      end
      if (dv) begin
        if (k == 0) bad2 = bad2 + 1;
        else if (k == 1) bad3 = bad3 + 1;
        else bad4 = bad4 + 1;
        if (nprint < 8) begin
          nprint = nprint + 1;
          $display("[LFP] STG=%0d MISMATCH field=%0s @vec=%0d act=%b/%b len=%0d/%0d fv=%b/%b fc=%0d/%0d last=%b/%b abort=%b/%b",
                   k+2, dn, nvec, h_act[0], `S_ACT(k), h_len[0], `S_LEN(k),
                   h_fv[k], `F_VAL(k), h_fc[k], `F_CNT(k), h_fl[k], `F_LST(k),
                   h_fa[k], `F_ABT(k));
          $display("      ref pc0..5=%h %h %h %h %h %h ptaken=%b acc=%0d ready=%b",
                   h_fpc[k][0], h_fpc[k][1], h_fpc[k][2], h_fpc[k][3],
                   h_fpc[k][4], h_fpc[k][5], rd_ptaken, dec_acc, dec_ready);
        end
      end
    end
  endtask

  // ---- 激励步：**跨拍连续的程序流**（窗口态是每批一次的递推，随机无关批驱动不了它）----
  //   模型：一条连续取指流，每拍呈现最多 6 条（pc 严格 = 前一条 pc+len）；
  //   体内走到"回边那条"就给它 ptaken=1 并把后继 lane 的 pc 拽回体首（与真实
  //   pc_gen 对预测 taken 的改道一致）；锚点 = 体首（等价 fetch_top 的 cand 寄存器）。
  //   尾巴（回边）在**未被 rename 接收**的 lane 上时，回卷落到下一批 —— 两种都要覆盖。
  logic [VA_W-1:0] stream_pc;
  logic [VA_W-1:0] loop_base;
  int              body_left;     // 距回边还有多少条（>0 顺序；到 0 那条是回边）
  logic            cand_q;
  logic [VA_W-1:0] cand_tq;

  task automatic step();
    int unsigned r;
    logic [VA_W-1:0] p;
    int   n_pop;
    int   bleft;
    logic [VA_W-1:0] nxt_pc;
    seed = lfsr(seed); r = seed;

    dec_ready = r[13];
    dec_acc   = 4'(r[17:14] % (CORE_WIDTH + 1));
    armed     = r[10];
    overflow  = r[11];
    flush_all = (r[12:11] == 2'b11);
    // 定向相位：fill 与 flush 同拍 / 隔拍 / 背靠背
    if ((nvec % 97) == 0) flush_all = 1'b1;
    if ((nvec % 97) == 1) flush_all = 1'b0;
    if ((nvec % 89) == 0) flush_all = 1'b1;
    if ((nvec % 89) == 1) flush_all = 1'b1;
    // 体长偶尔拉到 120+（128 上限场景）
    if ((nvec % 211) == 0) begin
      loop_base = {24'h0, r[23:8], 6'b000000};
      stream_pc = loop_base;
      body_left = 120 + (r[7:0] % 12);
      cand_q    = 1'b1;
      cand_tq   = loop_base;
    end

    if (flush_all) begin
      // 重定向：新流起点 = 行对齐随机地址（锚点随机在/不在）
      stream_pc = {24'h0, r[23:8], 6'b000000};
      loop_base = stream_pc;
      body_left = 3 + (r[7:0] % 14);
      cand_q    = r[9];
      cand_tq   = r[9] ? loop_base : (stream_pc + {{(VA_W-8){1'b0}}, {1'b0,r[7:0]}});
    end

    n_pop = (dec_ready ? int'(dec_acc) : 0);
    if (n_pop > CORE_WIDTH) n_pop = CORE_WIDTH;

    p     = stream_pc;
    bleft = body_left;
    nxt_pc = p;
    for (int i = 0; i < CORE_WIDTH; i++) begin
      logic [VA_W-1:0] lb;
      logic            taken_here;
      lb = r[i+3] ? 3'd2 : 3'd4;
      taken_here = 1'b0;
      // 只在本批**会被弹出**的 lane 上消费体长；未被接收的 lane 下拍重放
      if (bleft == 1 && i < n_pop) taken_here = 1'b1;
      rd_valid[i] = 1'b1;
      rd_exc[i]   = (i == 1) && r[31];
      rd_pc[i]    = p;
      rd_len[i]   = r[i+3] ? 2'd2 : 2'd0;
      rd_ptaken[i]= taken_here;
      rd_pred[i]  = taken_here ? 6'b100000 : 6'b000000;
      rd_inst[i]  = {25'h0, (r[i+5] ? 7'h0f : (r[i+9] ? 7'h73 : 7'h03))};
      // 非法的 4B opcode 偶发注入（触发 legal 拒绝）
      if (r[i+23]) rd_inst[i] = {25'h0, 7'h03};
      if (i < n_pop) begin
        if (bleft > 1) bleft = bleft - 1;
        else if (bleft == 1) begin
          bleft   = 0;                 // 这条是回边
          nxt_pc  = loop_base;         // 预测 taken：后继 lane 拽回体首
          cand_q  = 1'b1;              // BPU 报 taken ⇒ 锚点 = 目标
          cand_tq = loop_base;
        end
      end
      // 回边之后本批剩余 lane 从体首继续
      if (bleft == 0) p = nxt_pc + (p - p);   // 占位：下面统一用 nxt_pc 推进
      p = (bleft == 0) ? (nxt_pc) : (p + lb);
      if (bleft == 0 && i >= n_pop) begin
        // 未弹出的 lane 也按体首继续（与弹出的那批无关，仅保持形态）
      end
      if (bleft == 0) nxt_pc = nxt_pc + lb;
    end
    // 流推进：消费掉的最后一条的后继
    if (n_pop == 0) begin
      stream_pc = stream_pc;                       // 一条都没收：原地重放
    end else begin
      logic [VA_W-1:0] acc_pc;
      int   cc;
      logic [VA_W-1:0] pp;
      acc_pc = stream_pc;
      cc     = body_left;
      for (int i = 0; i < CORE_WIDTH; i++) begin
        if (i < n_pop) begin
          logic [VA_W-1:0] lb2;
          lb2 = rd_len[i] == 2'd0 ? 3'd4 : 3'd2;
          if (cc == 1) begin
            acc_pc = loop_base;
            cc     = 0;
          end else begin
            acc_pc = acc_pc + lb2;
            if (cc > 1) cc = cc - 1;
          end
        end
      end
      stream_pc = acc_pc;
      body_left = (cc == 0) ? (3 + (r[7:0] % 14)) : cc;   // 回边后重新开始数
    end
    cand_v = cand_q;
    cand_t = cand_tq;
  endtask

  // ---- 主循环 ------------------------------------------------------------
  initial begin
    nvec = 0; bad2 = 0; bad3 = 0; bad4 = 0; mut_caught = 0; bad_kill = 0;
    masked = 0; nprint = 0; seed = 32'h2f01_2026;
    n_win = 0; n_fill = 0; n_close = 0; n_abort = 0; n_ptk = 0;
    dec_ready = 1'b0; dec_acc = 4'd0; flush_all = 1'b0; cand_v = 1'b0; cand_t = '0;
    armed = 1'b0; overflow = 1'b0;
    rd_valid = '0; rd_pc = '0; rd_inst = '0; rd_len = '0; rd_pred = '0;
    rd_ptaken = '0; rd_exc = '0;
    stream_pc = '0; loop_base = '0; body_left = 6; cand_q = 1'b0; cand_tq = '0;
    repeat (4) @(posedge clk);
    rst_n <= 1'b1;
    repeat (2) @(posedge clk);
    begin
      int unsigned nv; nv = 1_000_000;
      void'($value$plusargs("nvec=%d", nv));
      void'($value$plusargs("seed=%d", seed));
      for (int unsigned i = 0; i < nv; i++) begin
        @(negedge clk);
        step();
        @(posedge clk); #1;
        cmp(0);
        cmp(1);
        cmp(2);
        // ---- 变异体（STG=2 丢 prevbr）：必须与参考不同 ----
        if (h_act[0] !== u_mut_wa || h_len[0] !== u_mut_wl || h_fv[0] !== u_mut_fv ||
            h_fc[0] !== u_mut_fc || h_fl[0] !== u_mut_fl || h_fa[0] !== u_mut_fa ||
            h_fb[0] !== u_mut_fb || h_next[0] !== u_mut_wn ||
            h_base[0] !== u_mut_wb || h_pbr[0] !== u_mut_wpb)
          mut_caught = mut_caught + 1;
        // ---- A1 kill 束：flush 之后各档在飞行窗口内都必须沉默 ----
        if (flush_all) begin
          if (u_d2_fv || u_d2_fl || u_d2_fa) bad_kill = bad_kill + 1;
        end
        if (flush_hist[0]) begin
          if (u_d3_fv || u_d3_fl || u_d3_fa) bad_kill = bad_kill + 1;
          if (u_d4_fv || u_d4_fl || u_d4_fa) bad_kill = bad_kill + 1;
        end
        if (flush_hist[1]) begin
          if (u_d4_fv || u_d4_fl || u_d4_fa) bad_kill = bad_kill + 1;
        end
        if (|rd_ptaken) n_ptk = n_ptk + 1;
        if (h_act[0])  n_win  = n_win + 1;
        if (h_fv[0])   n_fill = n_fill + 1;
        if (h_fl[0])   n_close = n_close + 1;
        if (h_fa[0])   n_abort = n_abort + 1;
        nvec = nvec + 1;
      end
    end
    if (bad2 == 0 && bad3 == 0 && bad4 == 0 && bad_kill == 0 && mut_caught != 0)
      $display("PASS %0d, FAIL 0  (mutant_caught=%0d, flush_masked=%0d)", nvec, mut_caught, masked);
    else if (mut_caught == 0) begin
      $display("PASS 0, FAIL 1  (mutant never caught ⇒ TB 空壳)");
      $display("  cov: nvec=%0d win=%0d fill=%0d close=%0d abort=%0d masked=%0d bad=(%0d/%0d/%0d/%0d) ptk=%0d",
               nvec, n_win, n_fill, n_close, n_abort, masked, bad2, bad3, bad4, bad_kill, n_ptk);
    end
    else
      $display("PASS %0d, FAIL %0d (d2=%0d d3=%0d d4=%0d kill=%0d)",
               nvec, bad2 + bad3 + bad4 + bad_kill, bad2, bad3, bad4, bad_kill);
    $finish;
  end

endmodule
