// tb_st_fwd_pipe_chk.sv — 方案 B 探针的两级流水等价自检（不进 ALL_TB，按需跑）
//   WBS_LOG_ID=x bash verification/tb/unit/lsu/run.sh tb_st_fwd_pipe_chk
// 逐拍随机驱动，比较 `openpif_st_fwd`（零拍）与 `openpif_st_fwd_pipe`（打一拍）
// 在同一拍输入下的输出（pipe 的结果看上一拍输入）。
`timescale 1ns/1ps
module tb_st_fwd_pipe_chk;
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  logic                 ld_valid = 1'b0, ld_nc = 1'b0, ld_no_fwd = 1'b0;
  logic [PA_W-1:0]      ld_pa = '0;
  logic [3:0]           ld_nb = '0;
  logic [SEQ_W-1:0]     ld_seq = '0;
  logic [SQ_ENTRIES-1:0]            v = '0, nc = '0, sc = '0, pair = '0, amo = '0;
  logic [SQ_ENTRIES-1:0][PA_W-1:0]  pa = '0;
  logic [SQ_ENTRIES-1:0][63:0]      data = '0;
  logic [SQ_ENTRIES-1:0][4:0]       nb = '0;
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] seq = '0;

  logic        c_hit, c_rpl, p_hit, p_rpl;
  logic [63:0] c_data, p_data;
  logic [SQ_W-1:0] c_idx, c_wait, p_idx, p_wait;

  openpif_st_fwd u_comb (
    .ld_valid_i(ld_valid), .ld_pa_i(ld_pa), .ld_nbytes_i(ld_nb), .ld_seq_i(ld_seq),
    .ld_nc_i(ld_nc), .ld_no_fwd_i(ld_no_fwd),
    .sq_valid_i(v), .sq_pa_i(pa), .sq_data_i(data), .sq_nbytes_i(nb), .sq_seq_i(seq),
    .sq_nc_i(nc), .sq_sc_i(sc), .sq_pair_i(pair), .sq_amo_pend_i(amo),
    .fwd_hit_o(c_hit), .fwd_data_o(c_data), .fwd_idx_o(c_idx),
    .replay_o(c_rpl), .replay_wait_idx_o(c_wait));

  openpif_st_fwd_pipe u_pipe (
    .clk_i(clk), .rst_ni(rst_n),
    .ld_valid_i(ld_valid), .ld_pa_i(ld_pa), .ld_nbytes_i(ld_nb), .ld_seq_i(ld_seq),
    .ld_nc_i(ld_nc), .ld_no_fwd_i(ld_no_fwd),
    .sq_valid_i(v), .sq_pa_i(pa), .sq_data_i(data), .sq_nbytes_i(nb), .sq_seq_i(seq),
    .sq_nc_i(nc), .sq_sc_i(sc), .sq_pair_i(pair), .sq_amo_pend_i(amo),
    .fwd_hit_o(p_hit), .fwd_data_o(p_data), .fwd_idx_o(p_idx),
    .replay_o(p_rpl), .replay_wait_idx_o(p_wait));

  // 记录上一拍（= pipe 当前输出对应的输入）
  logic        r_hit, r_rpl;
  logic [63:0] r_data;
  logic [SQ_W-1:0] r_idx, r_wait;
  int nv = 0, bad = 0;

  always_ff @(posedge clk iff rst_n) begin
    r_hit  <= c_hit;
    r_data <= c_data;
    r_idx  <= c_idx;
    r_rpl  <= c_rpl;
    r_wait <= c_wait;
    if (p_hit !== r_hit || p_data !== r_data || p_idx !== r_idx ||
        p_rpl !== r_rpl || p_wait !== r_wait) begin
      bad <= bad + 1;
      if (bad < 5) begin
        $display("MISMATCH nv=%0d pipe(hit=%b idx=%0d rpl=%b wait=%0d) want(hit=%b idx=%0d rpl=%b wait=%0d)",
                 nv, p_hit, p_idx, p_rpl, p_wait, r_hit, r_idx, r_rpl, r_wait);
      end
    end
  end

  task automatic rand_vec();
    int unsigned w;
    ld_valid  = 1'($urandom_range(0, 9) > 1);
    ld_pa     = {$urandom, $urandom};
    ld_nb     = 4'($urandom_range(0, 8));
    ld_seq    = SEQ_W'($urandom);
    ld_nc     = 1'($urandom_range(0, 3) == 0);
    ld_no_fwd = 1'($urandom_range(0, 5) == 0);
    for (int i = 0; i < SQ_ENTRIES; i++) begin
      v[i]    = 1'($urandom_range(0, 9) > 3);
      nc[i]   = 1'($urandom_range(0, 3) == 0);
      sc[i]   = 1'($urandom_range(0, 9) == 0);
      pair[i] = 1'($urandom_range(0, 9) == 0);
      amo[i]  = 1'($urandom_range(0, 9) == 0);
      nb[i]   = 5'($urandom_range(0, 8));
      // 地址：一部分贴 load 的窗口（±1 窗）、一部分随机，保证有命中/重叠
      w = $urandom_range(0, 3);
      if (w == 0) pa[i] = {ld_pa[PA_W-1:4], 4'($urandom)} - {{(PA_W-8){1'b0}}, 8'd16};
      else if (w == 1) pa[i] = {ld_pa[PA_W-1:4], 4'($urandom)} + {{(PA_W-8){1'b0}}, 8'd16};
      else if (w == 2) pa[i] = {ld_pa[PA_W-1:4], 4'($urandom)};
      else pa[i] = {$urandom, $urandom};
      // seq 落在 load 的半窗内（含重复，打平局口径）
      seq[i]  = SEQ_W'(ld_seq - SEQ_W'($urandom_range(1, 400))) + (1'($urandom_range(0,9)==0) ? SEQ_W'(0) : SEQ_W'(0));
      data[i] = {$urandom, $urandom};
    end
  endtask

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    for (int k = 0; k < 200000; k++) begin
      @(negedge clk);
      rand_vec();
      nv = k;
      @(posedge clk);
    end
    repeat (2) @(posedge clk);
    $display("pipe-check vectors=%0d mismatches=%0d", nv, bad);
    // run.sh 的统一结果行（一个向量集 = 一个 case）
    $display("PASS %0d, FAIL %0d", (bad == 0) ? 1 : 0, (bad == 0) ? 0 : 1);
    if (bad != 0) $fatal(1, "pipe stage mismatch");
    $finish;
  end

endmodule
