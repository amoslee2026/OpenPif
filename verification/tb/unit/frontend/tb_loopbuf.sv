// tb_loopbuf.sv — openpif_loopbuf 定向单元 TB
//
// 覆盖：影子填充 → arm、8 uop/拍读出、回边闭环（hit_last/backedge）、
//       重定向到体首保持命中、F1 second-jump（体内其它目标安全 disarm）、
//       目标落体外/ fence.i / LPE 关闭的失效、填充溢出拒绝 arm、
//       半填体被 fill_abort 丢弃后重新填充不错位、未 arm 时重定向丢弃半填。
`timescale 1ns/1ps

module tb_loopbuf;
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;
  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 端口 ----
  logic fill_valid = 1'b0;
  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] fill_pc = '0;
  logic [LOOP_WR_PORTS-1:0][31:0]     fill_inst = '0;
  logic [LOOP_WR_PORTS-1:0][1:0]      fill_len = '0;
  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] fill_next_pc = '0;
  logic [LOOP_WR_PORTS-1:0]           fill_is_branch = '0;
  logic [2:0]                         fill_cnt = 3'd0;
  logic                               fill_last = 1'b0;
  logic [VA_W-1:0]                    fill_base_pc = '0;
  logic                               fill_abort = 1'b0;

  logic        lpe_en = 1'b1;
  logic        invalidate = 1'b0;
  logic        redirect_valid = 1'b0;
  logic [VA_W-1:0] redirect_pc = '0;
  logic        jump_valid = 1'b0;
  logic [VA_W-1:0] jump_pc = '0;

  logic [VA_W-1:0] fetch_pc = '0;
  logic        rd_advance = 1'b0;

  logic        hit;
  logic [LOOP_RD_PORTS-1:0] hit_valid;
  logic [3:0]  hit_cnt;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] hit_pc;
  logic [LOOP_RD_PORTS-1:0][31:0]     hit_inst;
  logic [LOOP_RD_PORTS-1:0][1:0]      hit_len;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] hit_next_pc;
  logic        hit_last;
  logic [VA_W-1:0] backedge_pc;
  logic        armed;
  logic [7:0]  body_len;
  logic [VA_W-1:0] body_base_pc;
  logic        overflow;

  openpif_loopbuf dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .fill_valid_i (fill_valid), .fill_pc_i (fill_pc), .fill_inst_i (fill_inst),
      .fill_len_i (fill_len), .fill_next_pc_i (fill_next_pc),
      .fill_is_branch_i (fill_is_branch), .fill_cnt_i (fill_cnt),
      .fill_last_i (fill_last), .fill_base_pc_i (fill_base_pc),
      .fill_abort_i (fill_abort),
      .lpe_en_i (lpe_en), .invalidate_i (invalidate),
      .redirect_valid_i (redirect_valid), .redirect_pc_i (redirect_pc),
      .jump_valid_i (jump_valid), .jump_pc_i (jump_pc),
      .fetch_pc_i (fetch_pc), .rd_advance_i (rd_advance),
      .hit_o (hit), .hit_valid_o (hit_valid), .hit_cnt_o (hit_cnt),
      .hit_pc_o (hit_pc), .hit_inst_o (hit_inst), .hit_len_o (hit_len),
      .hit_next_pc_o (hit_next_pc), .hit_last_o (hit_last),
      .backedge_pc_o (backedge_pc), .armed_o (armed), .body_len_o (body_len),
      .body_base_pc_o (body_base_pc), .overflow_o (overflow)
  );

  // 填 n 条 4 字节指令，pc 从 base 起，最后一条是回跳分支
  task automatic fill_body(input int n, input [VA_W-1:0] base, input bit last);
    int sent;
    sent = 0;
    while (sent < n) begin
      int batch;
      batch = (n - sent > LOOP_WR_PORTS) ? LOOP_WR_PORTS : (n - sent);
      fill_valid = 1'b1;
      fill_cnt   = batch[2:0];
      fill_last  = last && (sent + batch == n);
      fill_base_pc = base;
      for (int i = 0; i < LOOP_WR_PORTS; i++) begin
        fill_pc[i]      = base + VA_W'((sent + i) * 4);
        fill_inst[i]    = 32'h0000_0013;
        fill_len[i]     = 2'd0;
        fill_next_pc[i] = base + VA_W'((sent + i) * 4 + 4);
        fill_is_branch[i] = (sent + i == n - 1);
      end
      if (last && sent + batch == n) fill_next_pc[batch-1] = base;   // 回边
      @(negedge clk);
      fill_valid = 1'b0;
      fill_cnt = 3'd0;
      fill_last = 1'b0;
      @(negedge clk);
      sent = sent + batch;
    end
  endtask

  task automatic do_reset();
    rst_n = 1'b0;
    fill_valid = 1'b0; invalidate = 1'b0; redirect_valid = 1'b0; jump_valid = 1'b0;
    lpe_en = 1'b1; rd_advance = 1'b0; fetch_pc = '0; fill_abort = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  initial begin
    do_reset();

    // T1: 复位未 arm
    check(armed === 1'b0, "reset: not armed");
    check(hit === 1'b0, "reset: no hit");

    // T2: 填充 8 条 → arm
    fill_body(8, 39'h1000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "armed after fill_last");
    check(body_len == 8'd8, "body_len = 8 uops");
    check(body_base_pc == 39'h1000, "body base pc");
    check(overflow === 1'b0, "no overflow");

    // T3: 体首命中，8 uop/拍，回边闭环
    fetch_pc = 39'h1000;
    #0.1;
    check(hit === 1'b1, "hit at body head");
    check(hit_cnt == 4'd8, "8 uops per cycle");
    check(hit_valid == 8'hff, "all 8 read ports valid");
    check(hit_pc[0] == 39'h1000 && hit_pc[7] == 39'h101c, "read pcs in order");
    check(hit_next_pc[7] == 39'h1000, "back-edge next pc inside body");
    check(hit_last === 1'b1, "hit_last at body end");
    check(backedge_pc == 39'h1000, "backedge target = body head");

    // T4: 推进后回卷到体首，仍命中
    rd_advance = 1'b1;
    @(negedge clk);
    rd_advance = 1'b0;
    fetch_pc = 39'h1000;
    #0.1;
    check(hit === 1'b1, "hit again after wrap");

    // T5: 重定向到体首保持命中
    redirect_valid = 1'b1; redirect_pc = 39'h1000;
    @(negedge clk);
    redirect_valid = 1'b0;
    #0.1;
    check(armed === 1'b1, "redirect to head keeps buffer armed");
    check(hit === 1'b1, "redirect to head still hits");

    // T6: F1 second-jump —— 体内其它目标：安全 disarm（不送出错位 uop）
    jump_valid = 1'b1; jump_pc = 39'h1008;
    @(negedge clk);
    jump_valid = 1'b0;
    #0.1;
    check(armed === 1'b0, "second-jump to mid-body disarms");
    check(hit === 1'b0, "no hit after mid-body jump");

    // T7: 重新填充后，回边目标（体首）的 F1 跳转保持命中
    fill_body(8, 39'h2000, 1'b1);
    @(negedge clk);
    fetch_pc = 39'h2000;
    jump_valid = 1'b1; jump_pc = 39'h2000;
    #0.1;
    check(hit === 1'b1, "jump to body head keeps hit");
    @(negedge clk);
    jump_valid = 1'b0;
    #0.1;
    check(armed === 1'b1, "armed after head jump");

    // T8: 重定向落体外 → 失效
    redirect_valid = 1'b1; redirect_pc = 39'h8000;
    @(negedge clk);
    redirect_valid = 1'b0;
    check(armed === 1'b0, "redirect outside body disarms");

    // T9: fence.i / invalidate 立即失效
    fill_body(4, 39'h3000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "re-armed before invalidate");
    invalidate = 1'b1;
    #0.1;
    check(hit === 1'b0, "invalidate clears hit combinationally");
    @(negedge clk);
    check(armed === 1'b0, "invalidate disarms at the next edge");
    invalidate = 1'b0;

    // T10: LPE 关闭 → 不命中
    fill_body(4, 39'h4000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "re-armed before LPE off");
    lpe_en = 1'b0;
    #0.1;
    check(hit === 1'b0, "LPE off suppresses hit");
    @(negedge clk);
    check(armed === 1'b0, "LPE off disarms at the next edge");
    lpe_en = 1'b1;
    @(negedge clk);

    // T11: 溢出（>128 项）拒绝 arm
    fill_body(132, 39'h5000, 1'b1);
    @(negedge clk);
    check(armed === 1'b0, "overflowing fill is not armed");
    check(overflow === 1'b1, "overflow reported");

    // T12: 满体 128 项可 arm，读口仍 8 项
    do_reset();
    fill_body(128, 39'h6000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "128-uop body armed");
    check(body_len == 8'd128, "body_len = 128");
    fetch_pc = 39'h6000;
    #0.1;
    check(hit === 1'b1, "hit on full 128-uop body");
    check(hit_cnt == 4'd8, "8 uops/cycle on full body");
    check(hit_last === 1'b0, "not at body end on first read");

    // T13: 半填 + fill_abort → 丢弃半填体，下一次填充从 0 号项开始
    do_reset();
    fill_body(4, 39'h7000, 1'b0);            // 只写 4 条，不闭合
    @(negedge clk);
    check(armed === 1'b0, "partial fill is not armed");
    fill_abort = 1'b1;
    @(negedge clk);
    fill_abort = 1'b0;
    check(armed === 1'b0, "aborted partial fill stays disarmed");
    fill_body(3, 39'h7000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "refill after abort arms");
    check(body_len == 8'd3, "body_len = 3 (abort reset the write pointer)");
    fetch_pc = 39'h7000;
    #0.1;
    check(hit === 1'b1 && hit_pc[0] == 39'h7000 && hit_cnt == 4'd3,
          "refilled body serves its own 3 uops from the head");

    // T14: 未 arm 时重定向 → 丢弃半填（错误路径的指令不得留在体里）
    do_reset();
    fill_body(5, 39'h7400, 1'b0);
    @(negedge clk);
    redirect_valid = 1'b1; redirect_pc = 39'h9000;
    @(negedge clk);
    redirect_valid = 1'b0;
    fill_body(2, 39'h7800, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "fill after a redirect-in-fill arms");
    check(body_len == 8'd2, "redirect dropped the stale partial tail");
    check(body_base_pc == 39'h7800, "body base is the post-redirect fill base");

    $display("TB loopbuf: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_loopbuf failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_loopbuf timeout");
  end
endmodule
