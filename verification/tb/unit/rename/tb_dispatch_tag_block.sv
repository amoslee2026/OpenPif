// I-643 定向单测：dispatch 的 tag 复用门（`tag_block_i`）必须截断前缀。
//
// 背景（VERIFIED，par-perf 74,944,953）：
//   `[I98 window] tag=183 preg=176 reallocated with an indistinguishable stale
//    completion in flight`。多拍完成（w5 FIFO / fpld FIFO / ncwb / ncld / M1 lane）
//   在 tag 被复用时可能仍在途；旧代完成与新代同 (tag,preg) 无法区分。
//   修法：core_top 把「仍有在途完成的 tag」位图送进 dispatch，dispatch 在命中
//   lane 处截断前缀 ⇒ 该 tag 不被复用（等旧代完成排空）。
//
// 本用例钉住：
//   ① tag_block=0 时 6 lane 全收（前缀基线，整表不变）；
//   ② 命中 lane k ⇒ 只收 lane<k（每 k 各一条）；
//   ③ 命中多个 lane ⇒ 以最早命中处截断；
//   ④ rob_tag = rob_tail + lane 的对应关系（被挡 lane 的 tag 不得出现在 rob_entry 的有效 lane 上）。
// 变异反证：把 `tag_block_i` 接成常量 0（= 修复回退），②③ 立刻红。
module tb_dispatch_tag_block;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
  import openpif_issue_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  logic [CORE_WIDTH-1:0] dec_valid;
  uop_t [CORE_WIDTH-1:0] dec_uop, ren_uop;
  logic [CORE_WIDTH-1:0][2:0][8:0] ren_old_preg;
  logic [CORE_WIDTH-1:0][2:0] dst_is_fp;
  logic [CORE_WIDTH-1:0][BR_ID_W-1:0] br_id;
  logic [8:0] rob_free; logic [7:0] rob_tail;
  // DUT 的 `rob_tail_plus_i`：每 lane 分配 tag = tail + lane（原先由 DUT 内部算）
  logic [CORE_WIDTH-1:0][7:0] rob_tail_plus;
  always_comb for (int l = 0; l < CORE_WIDTH; l++) rob_tail_plus[l] = rob_tail + 8'(l);
  logic [255:0] tag_block;
  logic [3:0][6:0] iq_free; logic [6:0] iq_mem_free;
  logic [7:0] lq_free, sq_free;
  logic [SQ_ENTRIES-1:0] sq_free_vec, sq_rsv_vec;
  logic [LQ_ENTRIES-1:0] lq_free_vec, lq_rsv_vec;
  logic [CORE_WIDTH-1:0] disp_valid, iq_valid, lsu_load, lsu_store;
  rob_word_t [CORE_WIDTH-1:0] rob_entry;
  uop_t [CORE_WIDTH-1:0] iq_uop;
  logic [CORE_WIDTH-1:0][6:0] sq_idx, lq_idx;
  logic [NUM_W-1:0] plan_num;

  int checks = 0, errors = 0;
  task automatic chk(input bit c, input string m);
    checks = checks + 1;
    if (!c) begin
      errors = errors + 1;
      $display("FAIL: %s", m);
    end
  endtask

  openpif_dispatch #(.R6_REG_CREDIT(1'b1)) dut (
    .clk_i (clk), .rst_n_i (rst_n),
    .dec_valid_i (dec_valid), .dec_uop_i (dec_uop),
    .ren_uop_i (ren_uop), .ren_old_preg_i (ren_old_preg),
    .ren_dst_is_fp_i (dst_is_fp), .ren_br_id_i (br_id),
    .rob_free_i (rob_free), .rob_tail_plus_i (rob_tail_plus),
    .tag_block_i (tag_block),
    .iq_free_i (iq_free), .vec_iq_full_i (1'b0), .iq_mem_free_i (iq_mem_free),
    .lq_free_i (lq_free), .sq_free_i (sq_free),
    .sq_free_vec_i (sq_free_vec), .lq_free_vec_i (lq_free_vec),
    .sq_rsv_vec_i (sq_rsv_vec), .lq_rsv_vec_i (lq_rsv_vec),
    .disp_valid_o (disp_valid), .rob_entry_o (rob_entry),
    .iq_uop_o (iq_uop), .iq_valid_o (iq_valid),
    .lsu_load_o (lsu_load), .lsu_store_o (lsu_store),
    .sq_idx_o (sq_idx), .lq_idx_o (lq_idx), .plan_num_o (plan_num)
`ifdef OPENPIF_CFG_TIMING
    , .sq_fifo_head_i ('0)
`endif
`ifdef QY_LQBIND
    , .lq_lost_o ()
`endif
  );

  int exp_plan;

  task automatic run_case(input logic [255:0] blk, input int exp);
    begin
      tag_block = blk;
      @(posedge clk); #0.1;
      exp_plan = exp;
      chk(int'(plan_num) == exp, $sformatf("tag_block=%h plan=%0d exp=%0d", blk, int'(plan_num), exp));
      for (int l = 0; l < CORE_WIDTH; l++) begin
        chk(disp_valid[l] == (l < exp),
            $sformatf("tag_block=%h lane%0d disp=%b exp=%b", blk, l, disp_valid[l], (l < exp)));
        if (l < exp)
          chk(rob_entry[l].rob_tag == (rob_tail + 8'(l)),
              $sformatf("lane%0d rob_tag=%0d exp=%0d", l, rob_entry[l].rob_tag, int'(rob_tail) + l));
      end
    end
  endtask

  initial begin
    dec_valid = '1;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      dec_uop[l]          = '0;
      dec_uop[l].fu       = FU_ALU;  // ALU 分区
      dec_uop[l].is_branch = 1'b0;
      dec_uop[l].is_load  = 1'b0;
      dec_uop[l].is_store = 1'b0;
      dec_uop[l].is_vec   = 1'b0;
      ren_uop[l]          = dec_uop[l];
      ren_old_preg[l]     = '0;
      dst_is_fp[l]        = '0;
      br_id[l]            = '0;
    end
    rob_free      = 9'h1FF;
    rob_tail      = 8'h40;
    tag_block     = '0;
    iq_free       = '{7'd32, 7'd32, 7'd32, 7'd32};
    iq_mem_free   = 7'd32;
    lq_free       = 8'hFF;
    sq_free       = 8'hFF;
    sq_free_vec   = '1;
    lq_free_vec   = '1;
    sq_rsv_vec    = '0;
    lq_rsv_vec    = '0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ① 基线：无阻塞 ⇒ 全收
    run_case('0, CORE_WIDTH);

    // ② 逐 lane 阻塞：只收 lane<k
    for (int k = 0; k < CORE_WIDTH; k++) begin
      automatic logic [255:0] b = '0;
      b[rob_tail + 8'(k)] = 1'b1;
      run_case(b, k);
    end

    // ③ 多点阻塞取最早命中
    begin
      automatic logic [255:0] b = '0;
      b[rob_tail + 8'd1] = 1'b1;
      b[rob_tail + 8'd4] = 1'b1;
      run_case(b, 1);
    end
    // ④ 非本窗口的 tag 不得影响前缀（tail 之外的位）
    begin
      automatic logic [255:0] b = '0;
      b[8'h10] = 1'b1;
      run_case(b, CORE_WIDTH);
    end

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: ALL PASS");
    else             $display("RESULT: FAIL");
    $finish;
  end
endmodule
