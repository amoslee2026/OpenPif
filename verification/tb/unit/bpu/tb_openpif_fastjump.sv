// tb_openpif_fastjump.sv — 快速跳转对 TB：组内成对、跨组、回边循环、替换与无效化
`timescale 1ns/1ps
module tb_openpif_fastjump;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic i_en;
  logic [BPU_FETCH_BLOCKS-1:0] i_f1_valid;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-5:0] i_f1_blk_pc;
  logic [BPU_FETCH_BLOCKS-1:0] o_hit;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] o_off;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0] o_target;
  logic [1:0] o_pair_vld;
  logic [1:0][VA_W-2:0] o_pair_target;
  logic [1:0] i_wr_valid;
  logic [1:0][VA_W-1:0] i_wr_pc;
  logic [1:0][2:0] i_wr_off;
  logic [1:0][VA_W-2:0] i_wr_target;
  logic i_inval;

  openpif_fastjump dut (
      .clk_i (clk), .rst_n (rst_n), .i_en (i_en),
      .i_f1_valid (i_f1_valid), .i_f1_blk_pc (i_f1_blk_pc),
      .o_hit (o_hit), .o_off (o_off), .o_target (o_target),
      .o_pair_vld (o_pair_vld), .o_pair_target (o_pair_target),
      .i_wr_valid (i_wr_valid), .i_wr_pc (i_wr_pc), .i_wr_off (i_wr_off),
      .i_wr_target (i_wr_target), .i_inval (i_inval)
  );

  localparam logic [VA_W-1:0] PA = 39'h0000_0000_1000;   // 组内第 0 块
  localparam logic [VA_W-1:0] PB = 39'h0000_0000_1010;   // 同组第 1 块
  localparam logic [VA_W-1:0] PC = 39'h0000_0000_2010;   // 跨组第 1 块
  localparam logic [VA_W-1:0] PD = 39'h0000_0000_3000;   // 回边循环头
  localparam logic [VA_W-1:0] TP = 39'h0000_0000_1100;
  localparam logic [VA_W-1:0] TQ = 39'h0000_0000_1210;
  localparam logic [VA_W-1:0] TR = 39'h0000_0000_2200;
  localparam logic [VA_W-1:0] TD = 39'h0000_0000_0f00;   // 小于 PD：回边

  task automatic wr(input int slot, input logic [VA_W-1:0] pc,
                    input logic [VA_W-1:0] tgt, input logic [2:0] off);
    @(negedge clk);
    i_wr_valid[slot] = 1'b1;
    i_wr_pc[slot]    = pc;
    i_wr_off[slot]   = off;
    i_wr_target[slot] = tgt[VA_W-1:1];
  endtask

  task automatic rd(input logic [VA_W-1:0] b0, input logic [VA_W-1:0] b1);
    i_f1_valid = '0;
    i_f1_blk_pc = '0;
    i_f1_valid[0] = 1'b1;  i_f1_blk_pc[0] = b0[VA_W-1:4];
    i_f1_valid[1] = 1'b1;  i_f1_blk_pc[1] = b1[VA_W-1:4];
    #0.2;
  endtask

  initial begin
    i_en = 1'b1; i_f1_valid = '0; i_f1_blk_pc = '0;
    i_wr_valid = '0; i_wr_pc = '0; i_wr_off = '0; i_wr_target = '0; i_inval = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;

    // --- F1：组内跳转对（同组两块，两条跳转）------------------------------
    wr(0, PA, TP, 3'd2);
    wr(1, PB, TQ, 3'd3);
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);
    rd(PA, PB);
    chk(o_hit[0] && o_hit[1], "F1 in-group pair both hit");
    chk(o_off[0] == 3'd2 && o_off[1] == 3'd3, "F1 pair slot offsets");
    chk(o_target[0] == TP[VA_W-1:1] && o_target[1] == TQ[VA_W-1:1], "F1 pair targets");
    chk(o_pair_vld == 2'b11, "F1 pair output valid x2");
    chk(o_pair_target[0] == TP[VA_W-1:1], "F1 first pair target");
    chk(o_pair_target[1] == TQ[VA_W-1:1], "F1 second pair target");

    // --- F2：跨组（第 2 条跳转在下一个 64 B 组）---------------------------
    wr(0, PC, TR, 3'd1);
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);
    rd(PC, '0);
    chk(o_hit[0] == 1'b1, "F2 cross-group entry hit");
    chk(o_target[0] == TR[VA_W-1:1], "F2 cross-group target");

    // --- F3：回边循环（target < pc）---------------------------------------
    wr(0, PD, TD, 3'd0);
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);
    rd(PD, '0);
    chk(o_hit[0] == 1'b1, "F3 backward loop hit");
    chk(o_target[0] == TD[VA_W-1:1], "F3 backward target exact");

    // --- F4：4 项满后按轮转替换最早项 -------------------------------------
    for (int i = 0; i < 3; i++) begin
      wr(0, 39'h0000_0000_4000 + VA_W'(i << 4), 39'h0000_0000_5000 + VA_W'(i << 4), 3'd1);
      @(negedge clk);
      i_wr_valid = '0;
      @(negedge clk);
    end
    rd(PA, '0);
    chk(o_hit[0] == 1'b0, "F4 oldest entry evicted");
    rd(39'h0000_0000_4000, '0);
    chk(o_hit[0] == 1'b1, "F4 newest entry present");

    // --- F5：使能关闭 ------------------------------------------------------
    i_en = 1'b0;
    rd(PD, '0);
    chk(o_hit[0] == 1'b0, "F5 disabled -> no hit");
    i_en = 1'b1;

    // --- F6：无效化 --------------------------------------------------------
    @(negedge clk);
    i_inval = 1'b1;
    @(negedge clk);
    i_inval = 1'b0;
    repeat (3) @(negedge clk);      // 4 项分 2 拍清空（无复位阵列）
    rd(39'h0000_0000_4000, '0);
    chk(o_hit[0] == 1'b0, "F6 invalidated -> no hit");
    chk(o_pair_vld == 2'b00, "F6 no pair after inval");

    $display("TB fastjump: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_fastjump");
    else             $display("FAILED tb_openpif_fastjump");
    $finish;
  end

endmodule
