// openpif_st_fwd_pipe.sv — `STFWD-BANK` 方案 B：两级流水口径（**时序探针**）
//
// 定位
//   本文件**不参与功能交付**，只回答一个问题："把 `openpif_st_fwd` 切成两拍，
//   每拍的块级 worst 是多少、代价多少 flop"。它把方案 A（bank 化 one-hot 归约）
//   的同一套分类/归约/数据通路**原地切成两级**：
//     S1 = 逐项分类（窗口/区间/覆盖/年龄键）
//     S2 = 两级 one-hot 归约 + hit 判定 + 64 b 数据 mux/桶移/掩码
//   S1→S2 之间必须打拍的量：年龄键（96×16 共享 + 3×96 选择位）、SQ 数据总线
//   （96×64）、以及 load 上下文（off/nb/nc/nofwd/en）。
//
// 为什么不能直接替换 `openpif_st_fwd`
//   现有接口是**零拍**（E1 末给出结果供 E2 用）。两级流水要求 load 在 E1 多停
//   一拍（`E1` 寄存器保持 + `fwd_vld` 握手），也就是 `openpif_lsu.sv` 的发射级
//   要做 stall；这会直接抬高每次 store→load 转发的 load-to-use 延迟。本 wave
//   只测时序与面积（B 行），集成与 i10 代价不在本 wave（见报告 §方案 B）。
//
// @spec-ref spec/design/microarch/memory.md §7

// 本文件故意放三个模块（cls/sel/顶层探针），文件名只与顶层一致 ⇒ 关掉 DECLFILENAME。
/* verilator lint_off DECLFILENAME */

module openpif_stf_cls
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
(
    input  logic [PA_W-1:0]          ld_pa_i,
    input  logic [3:0]               ld_nbytes_i,
    input  logic [SEQ_W-1:0]         ld_seq_i,
    input  logic                     ld_nc_i,
    input  logic                     ld_valid_i,
    input  logic [SQ_ENTRIES-1:0]            sq_valid_i,
    input  logic [SQ_ENTRIES-1:0][PA_W-1:0]  sq_pa_i,
    input  logic [SQ_ENTRIES-1:0][4:0]       sq_nbytes_i,
    input  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] sq_seq_i,
    input  logic [SQ_ENTRIES-1:0]            sq_nc_i,
    input  logic [SQ_ENTRIES-1:0]            sq_sc_i,
    input  logic [SQ_ENTRIES-1:0]            sq_pair_i,
    input  logic [SQ_ENTRIES-1:0]            sq_amo_pend_i,
    output logic [SQ_ENTRIES-1:0][SEQ_W-1:0]      age_o,
    output logic [SQ_ENTRIES-1:0]                 ov_o,
    output logic [SQ_ENTRIES-1:0]                 cv_o,
    output logic                                  ld_en
);

  localparam int WIN_NUM_W = PA_W - 4;
  localparam logic [WIN_NUM_W-1:0] WIN_INC = 1;
  localparam int POS_W = 7;
  localparam logic [SEQ_W-1:0] AGE_NIL = '1;

  logic [POS_W-1:0]      ld_base, ld_end;
  logic [SQ_ENTRIES-1:0] hi_win, lo_win, cand, overlap, covered;

  assign ld_en   = ld_valid_i && (ld_nbytes_i != 4'd0);
  assign ld_base = POS_W'(32) + POS_W'(ld_pa_i[3:0]);
  assign ld_end  = ld_base + POS_W'(ld_nbytes_i);

  for (genvar i = 0; i < SQ_ENTRIES; i++) begin : g_ent
    logic [POS_W-1:0] st_base, st_end;
    logic [SEQ_W-1:0] age;
    logic             older;

    assign hi_win[i] = (sq_pa_i[i][PA_W-1:4] == (ld_pa_i[PA_W-1:4] + WIN_INC));
    assign lo_win[i] = (sq_pa_i[i][PA_W-1:4] == (ld_pa_i[PA_W-1:4] - WIN_INC));
    assign st_base   = POS_W'(32) + POS_W'(sq_pa_i[i][3:0]) +
                       (hi_win[i] ? POS_W'(16) : POS_W'(0)) -
                       (lo_win[i] ? POS_W'(16) : POS_W'(0));
    assign st_end    = st_base + POS_W'(sq_nbytes_i[i]);

    assign age   = ld_seq_i - sq_seq_i[i];
    assign older = (age != '0) && !age[SEQ_W-1];

    assign cand[i] = ld_en && sq_valid_i[i] && (sq_nc_i[i] == ld_nc_i) && older &&
                     ((sq_pa_i[i][PA_W-1:4] == ld_pa_i[PA_W-1:4]) || hi_win[i] || lo_win[i]);
    assign overlap[i] = cand[i] && (sq_nbytes_i[i] != 5'd0) &&
                        (st_base < ld_end) && (ld_base < st_end);
    assign covered[i] = cand[i] && !ld_nc_i && !sq_sc_i[i] && !lo_win[i] &&
                        !sq_pair_i[i] && !sq_amo_pend_i[i] &&
                        (st_base <= ld_base) && (st_end >= ld_end);

    // 只寄存 raw age + 两个选择位（3 份 tdist 在 S2 用一层 mux 派生），
    // 寄存器数从 3×96×16+3×96 降到 96×16+2×96。
    assign age_o[i] = age;
    assign ov_o[i]  = overlap[i];
    assign cv_o[i]  = covered[i];
  end

endmodule


module openpif_stf_sel
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
(
    input  logic [SQ_ENTRIES-1:0][SEQ_W-1:0]      age_i,
    input  logic [SQ_ENTRIES-1:0]                 ov_i,
    input  logic [SQ_ENTRIES-1:0]                 cv_i,
    input  logic                                  ld_en,
    input  logic [3:0]               ld_off_i,
    input  logic [3:0]               ld_nbytes_i,
    input  logic                     ld_nc_i,
    input  logic                     ld_no_fwd_i,
    input  logic [SQ_ENTRIES-1:0][63:0]     sq_data_i,
    input  logic [SQ_ENTRIES-1:0][2:0]      off3_i,
    output logic                     fwd_hit_o,
    output logic [63:0]              fwd_data_o,
    output logic [SQ_W-1:0]          fwd_idx_o,
    output logic                     replay_o,
    output logic [SQ_W-1:0]          replay_wait_idx_o
);

  localparam int AGE_W  = SEQ_W + SQ_W + 1;
  localparam logic [SEQ_W-1:0] AGE_NIL = '1;
  localparam int GRP  = 6;
  localparam int NGRP = SQ_ENTRIES / GRP;

  logic [2:0][SQ_ENTRIES-1:0][SEQ_W-1:0] tdist;
  logic [2:0][SQ_ENTRIES-1:0]            tpref;
  logic [2:0][NGRP-1:0][AGE_W-1:0] gkey;
  logic [2:0][AGE_W-1:0]           root_key;

  logic [SEQ_W-1:0] yc_d, yo_d, ro_d;
  logic [SQ_W-1:0]  yc_idx, yo_idx, ro_idx;
  logic             yo_cov, hit_vld, blk_vld, rpl_vld, yc_vld;
  logic [SQ_W-1:0]  hit_idx, blk_idx, rpl_idx;
  logic [63:0] hit_data;
  logic [2:0]  fwd_sh_b;
  logic [63:0] fwd_sh;
  logic [7:0]  fwd_ones;
  logic [63:0] fwd_mask;

  // S2 内部派生 {age, pref}（一级 mux，与归约同拍）
  for (genvar i = 0; i < SQ_ENTRIES; i++) begin : g_der
    assign tdist[0][i] = cv_i[i] ? age_i[i] : AGE_NIL;
    assign tdist[1][i] = ov_i[i] ? age_i[i] : AGE_NIL;
    assign tdist[2][i] = (ov_i[i] && !cv_i[i]) ? ~age_i[i] : AGE_NIL;
    assign tpref[0][i] = 1'b0;
    assign tpref[1][i] = ~cv_i[i];
    assign tpref[2][i] = 1'b0;
  end

  for (genvar t = 0; t < 3; t++) begin : g_t1
    for (genvar g = 0; g < NGRP; g++) begin : g_bank
      logic [GRP-1:0][AGE_W-1:0]  key;
      logic [GRP-1:0][GRP-1:0]    lt;
      logic [GRP-1:0]             win;
      logic [GRP-1:0][AGE_W-1:0]  mkey;
      logic [AGE_W-1:0]           acc;

      for (genvar i = 0; i < GRP; i++) begin : g_key
        assign key[i] = {tdist[t][g*GRP+i], tpref[t][g*GRP+i], SQ_W'(g*GRP+i)};
      end
      for (genvar i = 0; i < GRP; i++) begin : g_win
        for (genvar j = 0; j < GRP; j++) begin : g_cmp
          assign lt[i][j] = (i == j) ? 1'b1 : (key[i] < key[j]);
        end
        assign win[i]  = &lt[i];
        assign mkey[i] = {AGE_W{win[i]}} & key[i];
      end
      always_comb begin
        acc = '0;
        for (int q = 0; q < GRP; q++) acc |= mkey[q];
      end
      assign gkey[t][g] = acc;
    end
  end

  for (genvar t = 0; t < 3; t++) begin : g_t2
    logic [NGRP-1:0][NGRP-1:0]  lt;
    logic [NGRP-1:0]            win;
    logic [NGRP-1:0][AGE_W-1:0] mkey;
    logic [AGE_W-1:0]           acc;

    for (genvar g = 0; g < NGRP; g++) begin : g_win
      for (genvar m = 0; m < NGRP; m++) begin : g_cmp
        assign lt[g][m] = (g == m) ? 1'b1 : (gkey[t][g] < gkey[t][m]);
      end
      assign win[g]  = &lt[g];
      assign mkey[g] = {AGE_W{win[g]}} & gkey[t][g];
    end
    always_comb begin
      acc = '0;
      for (int q = 0; q < NGRP; q++) acc |= mkey[q];
    end
    assign root_key[t] = acc;
  end

  assign yo_d   = root_key[1][SQ_W + 1 +: SEQ_W];
  assign yo_idx = root_key[1][0 +: SQ_W];
  assign yo_cov = !root_key[1][SQ_W];
  assign yc_d   = root_key[0][SQ_W + 1 +: SEQ_W];
  assign yc_idx = root_key[0][0 +: SQ_W];
  assign ro_d   = root_key[2][SQ_W + 1 +: SEQ_W];
  assign ro_idx = root_key[2][0 +: SQ_W];

  assign hit_vld = (yo_d != AGE_NIL) && yo_cov;
  assign yc_vld  = (yc_d != AGE_NIL);
  assign blk_vld = yc_vld && !yo_cov;
  assign rpl_vld = (ro_d != AGE_NIL);
  assign hit_idx = yo_idx;
  assign blk_idx = yo_idx;
  assign rpl_idx = ro_idx;

  assign hit_data = sq_data_i[hit_idx];
  assign fwd_sh_b = ld_off_i[2:0] - off3_i[hit_idx];
  assign fwd_sh   = hit_data >> {fwd_sh_b, 3'b000};
  assign fwd_ones = 8'((8'd1 << ld_nbytes_i) - 8'd1);
  assign fwd_mask = {{8{fwd_ones[7]}}, {8{fwd_ones[6]}}, {8{fwd_ones[5]}}, {8{fwd_ones[4]}},
                     {8{fwd_ones[3]}}, {8{fwd_ones[2]}}, {8{fwd_ones[1]}}, {8{fwd_ones[0]}}};

  assign fwd_hit_o  = hit_vld && !ld_no_fwd_i;
  assign fwd_idx_o  = hit_vld ? hit_idx : '0;
  assign fwd_data_o = hit_vld ? (fwd_sh & fwd_mask) : 64'd0;
  assign replay_o   = ld_en &&
                      (ld_nc_i ? rpl_vld
                               : (ld_no_fwd_i ? (yc_vld || rpl_vld)
                                              : (!hit_vld && (blk_vld || rpl_vld))));
  assign replay_wait_idx_o = ld_no_fwd_i ? (yc_vld ? yc_idx : rpl_idx)
                                         : (blk_vld ? blk_idx
                                                    : (rpl_vld ? rpl_idx : '0));

endmodule


// 两级流水的时序探针顶层：S1 分类 -> 打拍 -> S2 归约/数据通路。
// 输出相对输入晚 1 拍（**必须**由 LSU 在 E1 多停一拍才能功能等价）。
module openpif_st_fwd_pipe
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
(
    input  logic                     clk_i,
    input  logic                     rst_ni,
    input  logic                     ld_valid_i,
    input  logic [PA_W-1:0]          ld_pa_i,
    input  logic [3:0]               ld_nbytes_i,
    input  logic [SEQ_W-1:0]         ld_seq_i,
    input  logic                     ld_nc_i,
    input  logic                     ld_no_fwd_i,
    input  logic [SQ_ENTRIES-1:0]            sq_valid_i,
    input  logic [SQ_ENTRIES-1:0][PA_W-1:0]  sq_pa_i,
    input  logic [SQ_ENTRIES-1:0][63:0]      sq_data_i,
    input  logic [SQ_ENTRIES-1:0][4:0]       sq_nbytes_i,
    input  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] sq_seq_i,
    input  logic [SQ_ENTRIES-1:0]            sq_nc_i,
    input  logic [SQ_ENTRIES-1:0]            sq_sc_i,
    input  logic [SQ_ENTRIES-1:0]            sq_pair_i,
    input  logic [SQ_ENTRIES-1:0]            sq_amo_pend_i,
    output logic                     fwd_hit_o,
    output logic [63:0]              fwd_data_o,
    output logic [SQ_W-1:0]          fwd_idx_o,
    output logic                     replay_o,
    output logic [SQ_W-1:0]          replay_wait_idx_o
);

  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] c_age;
  logic [SQ_ENTRIES-1:0]            c_ov, c_cv;
  logic                             c_en;

  openpif_stf_cls u_cls (
    .ld_pa_i, .ld_nbytes_i, .ld_seq_i, .ld_nc_i, .ld_valid_i,
    .sq_valid_i, .sq_pa_i, .sq_nbytes_i, .sq_seq_i, .sq_nc_i, .sq_sc_i,
    .sq_pair_i, .sq_amo_pend_i,
    .age_o(c_age), .ov_o(c_ov), .cv_o(c_cv), .ld_en(c_en)
  );

  // S1->S2 流水寄存器：年龄键（共享 96×16 + 3×96 选择位）、SQ 数据总线、load 上下文
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] q_age;
  logic [SQ_ENTRIES-1:0]            q_ov, q_cv;
  logic [SQ_ENTRIES-1:0][63:0]      q_data;
  // hit 项只用到 offset 的低 3 bit ⇒ 只寄存 96×3（不是整条 PA 总线）
  logic [SQ_ENTRIES-1:0][2:0]       q_off3;
  logic [SQ_ENTRIES-1:0][2:0]       off3_w;
  for (genvar i = 0; i < SQ_ENTRIES; i++) begin : g_off3
    assign off3_w[i] = sq_pa_i[i][2:0];
  end
  logic                                  q_en, q_nc, q_no_fwd;
  logic [3:0]                            q_off, q_nb;

  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      q_age    <= '0;
      q_ov     <= '0;
      q_cv     <= '0;
      q_data   <= '0;
      q_off3   <= '0;
      q_en     <= 1'b0;
      q_nc     <= 1'b0;
      q_no_fwd <= 1'b0;
      q_off    <= '0;
      q_nb     <= '0;
    end else begin
      q_age    <= c_age;
      q_ov     <= c_ov;
      q_cv     <= c_cv;
      q_data   <= sq_data_i;
      q_off3   <= off3_w;
      q_en     <= c_en;
      q_nc     <= ld_nc_i;
      q_no_fwd <= ld_no_fwd_i;
      q_off    <= ld_pa_i[3:0];
      q_nb     <= ld_nbytes_i;
    end
  end

  openpif_stf_sel u_sel (
    .age_i(q_age), .ov_i(q_ov), .cv_i(q_cv), .ld_en(q_en),
    .ld_off_i(q_off), .ld_nbytes_i(q_nb), .ld_nc_i(q_nc), .ld_no_fwd_i(q_no_fwd),
    .sq_data_i(q_data), .off3_i(q_off3),
    .fwd_hit_o, .fwd_data_o, .fwd_idx_o, .replay_o, .replay_wait_idx_o
  );

endmodule
