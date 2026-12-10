// tb_sfence.sv — openpif_sfence 单元 TB
//
// 覆盖
//   - TVM=1 时 S 态 sfence.vma 非法且不产生 flush；U 态恒非法；M 态与 TVM=0 的 S 合法；
//   - sfence 请求保持到 ack、ack 后 req 撤销并产生 o_done；busy 期间 o_ready=0；
//   - va/asid 透传与 flush_all（va=0 且 asid=0）；
//   - fence.i 独立握手，可与 sfence 并行未完成；
//   - busy 时新的 sfence 被忽略（串行化由上层保证）。
//
// 判据：TB sfence: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_sfence;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic        i_sfence_exec = 1'b0;
  logic [VA_W-1:0] i_sfence_va = '0;
  logic [15:0] i_sfence_asid = 16'd0;
  logic [1:0]  i_prv = PRV_M;
  logic        i_tvm = 1'b0;
  logic        o_sfence_illegal;
  logic        o_flush_req;
  logic [VA_W-1:0] o_flush_va;
  logic [15:0] o_flush_asid;
  logic        o_flush_all;
  logic        i_flush_ack = 1'b0;
  logic        i_fence_i_exec = 1'b0;
  logic        o_fence_i_req;
  logic        i_fence_i_ack = 1'b0;
  logic        o_ready, o_done;

  openpif_sfence dut (
      .clk(clk), .rst_n(rst_n),
      .i_sfence_exec(i_sfence_exec), .i_sfence_va(i_sfence_va),
      .i_sfence_asid(i_sfence_asid), .i_prv(i_prv), .i_tvm(i_tvm),
      .o_sfence_illegal(o_sfence_illegal),
      .o_flush_req(o_flush_req), .o_flush_va(o_flush_va),
      .o_flush_asid(o_flush_asid), .o_flush_all(o_flush_all),
      .i_flush_ack(i_flush_ack),
      .i_fence_i_exec(i_fence_i_exec), .o_fence_i_req(o_fence_i_req),
      .i_fence_i_ack(i_fence_i_ack),
      .o_ready(o_ready), .o_done(o_done)
  );

  logic last_sf_ill;
  // 单拍 sfence 发起；组合非法脉冲在任务内采样
  task automatic sfence_once(input logic [1:0] prv, input logic tvm,
                             input logic [VA_W-1:0] va, input logic [15:0] asid);
    i_prv = prv; i_tvm = tvm; i_sfence_va = va; i_sfence_asid = asid;
    @(negedge clk); i_sfence_exec = 1'b1; #1;
    last_sf_ill = o_sfence_illegal;
    @(posedge clk); #1;
    @(negedge clk); i_sfence_exec = 1'b0; #1;
  endtask

  initial begin
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;
    repeat (2) @(posedge clk);

    chk(o_ready && !o_flush_req && !o_fence_i_req, "reset idle");

    // ---- TVM 与特权检查 ------------------------------------------
    sfence_once(PRV_S, 1'b1, 40'h1000, 16'h1);
    chk(last_sf_ill, "TVM+ S sfence illegal");
    chk(!o_flush_req, "illegal sfence no flush request");
    chk(o_ready, "illegal sfence leaves idle");

    sfence_once(PRV_U, 1'b0, 40'h1000, 16'h1);
    chk(last_sf_ill, "U sfence illegal");
    chk(!o_flush_req, "U sfence no request");

    // ---- M 态合法 sfence：req 保持到 ack -------------------------
    sfence_once(PRV_M, 1'b0, 40'h8000_2000, 16'h0042);
    chk(!last_sf_ill, "M sfence legal");
    chk(o_flush_req && !o_ready, "flush req asserted / busy");
    chk(o_flush_va == 40'h8000_2000, "flush va passthrough");
    chk(o_flush_asid == 16'h0042, "flush asid passthrough");
    chk(!o_flush_all, "not flush-all with va/asid");
    repeat (2) @(posedge clk); #1;
    chk(o_flush_req, "req held until ack");
    @(negedge clk); i_flush_ack = 1'b1;
    @(posedge clk); #1;
    @(negedge clk); i_flush_ack = 1'b0; #1;
    chk(!o_flush_req && o_ready, "req cleared after ack");
    chk(o_done, "done pulse after ack");
    @(posedge clk); #1;
    chk(!o_done, "done is single cycle");

    // ---- flush_all 语义 ------------------------------------------
    sfence_once(PRV_M, 1'b0, 40'd0, 16'd0);
    chk(o_flush_req && o_flush_all, "va=0/asid=0 -> flush all");
    @(negedge clk); i_flush_ack = 1'b1; @(posedge clk);
    @(negedge clk); i_flush_ack = 1'b0; #1;

    // ---- S 态 TVM=0 合法 -----------------------------------------
    sfence_once(PRV_S, 1'b0, 40'h4000, 16'h0007);
    chk(!last_sf_ill && o_flush_req, "S sfence legal when TVM=0");
    @(negedge clk); i_flush_ack = 1'b1; @(posedge clk);
    @(negedge clk); i_flush_ack = 1'b0; #1;

    // ---- fence.i 握手 --------------------------------------------
    @(negedge clk); i_fence_i_exec = 1'b1; #1;
    @(posedge clk); #1;
    @(negedge clk); i_fence_i_exec = 1'b0; #1;
    chk(o_fence_i_req && !o_ready, "fence.i req asserted");
    repeat (2) @(posedge clk); #1;
    chk(o_fence_i_req, "fence.i req held until ack");
    @(negedge clk); i_fence_i_ack = 1'b1; @(posedge clk);
    @(negedge clk); i_fence_i_ack = 1'b0; #1;
    chk(!o_fence_i_req && o_ready, "fence.i acked");
    chk(o_done, "fence.i done pulse");
    @(posedge clk); #1;

    // ---- 并发：sfence 与 fence.i 独立 -----------------------------
    sfence_once(PRV_M, 1'b0, 40'h9000, 16'h0001);
    @(negedge clk); i_fence_i_exec = 1'b1; #1;
    @(posedge clk); #1;
    @(negedge clk); i_fence_i_exec = 1'b0; #1;
    chk(o_flush_req && o_fence_i_req, "sfence and fence.i outstanding together");
    @(negedge clk); i_flush_ack = 1'b1; i_fence_i_ack = 1'b1;
    @(posedge clk);
    @(negedge clk); i_flush_ack = 1'b0; i_fence_i_ack = 1'b0; #1;
    chk(!o_flush_req && !o_fence_i_req && o_ready, "both completed");

    // ---- busy 时新 sfence 被忽略 ----------------------------------
    sfence_once(PRV_M, 1'b0, 40'hA000, 16'h0002);
    sfence_once(PRV_M, 1'b0, 40'hB000, 16'h0003);
    chk(o_flush_va == 40'hA000, "first request wins, second ignored");
    @(negedge clk); i_flush_ack = 1'b1; @(posedge clk);
    @(negedge clk); i_flush_ack = 1'b0; #1;
    chk(!o_flush_req, "drained after ack");

    repeat (2) @(posedge clk);
    $display("TB sfence: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_sfence failures");
    $finish;
  end

endmodule
