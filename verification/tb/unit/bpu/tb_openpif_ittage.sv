// tb_openpif_ittage.sv — ITTAGE 单元 TB：miss→分配、目标改写、多目标（不同 ih 折叠）
`timescale 1ns/1ps
module tb_openpif_ittage;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic i_ibpe, i_f1_valid, o_f3_valid;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] i_f1_pc;
  logic [BPU_ITTAGE_TABLES-1:0][7:0] i_fold;
  logic [BPU_FETCH_BLOCKS-1:0] o_hit;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] o_tbl;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0] o_target;
  logic [1:0] i_upd_valid;
  logic [1:0][VA_W-1:0] i_upd_pc;
  logic [1:0][BPU_ITTAGE_TABLES-1:0][7:0] i_upd_fold;
  logic [1:0][2:0] i_upd_tbl;
  logic [1:0][VA_W-2:0] i_upd_target;
  logic [1:0][1:0] i_upd_ctr;
  logic i_inval, o_busy;

  openpif_ittage dut (
      .clk_i (clk), .rst_n (rst_n), .i_ibpe (i_ibpe),
      .i_f1_valid (i_f1_valid), .i_f1_pc (i_f1_pc), .i_fold (i_fold),
      .o_f3_valid (o_f3_valid), .o_hit (o_hit), .o_tbl (o_tbl), .o_target (o_target),
      .i_upd_valid (i_upd_valid), .i_upd_pc (i_upd_pc), .i_upd_fold (i_upd_fold),
      .i_upd_tbl (i_upd_tbl), .i_upd_target (i_upd_target), .i_upd_ctr (i_upd_ctr),
      .i_inval (i_inval), .o_busy (o_busy)
  );

  localparam logic [VA_W-1:0] PC  = 39'h0000_0000_1240;
  localparam logic [VA_W-1:0] PZ  = 39'h0000_0000_8000_0000;  // I7：旧散列 tag=0 的地址（镜像首地址）
  localparam logic [VA_W-1:0] TA  = 39'h0000_0000_0100;
  localparam logic [VA_W-1:0] TB  = 39'h0000_0000_0200;
  localparam logic [VA_W-1:0] TC  = 39'h0000_0000_0300;

  task automatic predict_pc(input logic [VA_W-1:0] pc, input logic [7:0] fold0);
    @(negedge clk);
    i_f1_pc = '0;
    i_f1_pc[0] = pc;
    i_fold = {BPU_ITTAGE_TABLES{fold0}};
    i_f1_valid = 1'b1;
    @(negedge clk);
    i_f1_valid = 1'b0;
    @(negedge clk);
  endtask

  task automatic predict(input logic [7:0] fold0);
    predict_pc(PC, fold0);
  endtask

  task automatic upd(input int tbl, input logic [VA_W-1:0] tgt, input logic [7:0] fold0);
    @(negedge clk);
    i_upd_valid = 2'b01;
    i_upd_pc[0] = PC;
    i_upd_fold[0] = {4{fold0}};
    i_upd_tbl[0] = tbl[2:0];
    i_upd_target[0] = tgt[VA_W-1:1];
    i_upd_ctr[0] = 2'd0;
    @(negedge clk);
    i_upd_valid = 2'b00;
  endtask

  initial begin
    i_ibpe = 1'b1; i_f1_valid = 1'b0; i_f1_pc = '0; i_fold = '0;
    i_upd_valid = '0; i_upd_pc = '0; i_upd_fold = '0; i_upd_tbl = '0;
    i_upd_target = '0; i_upd_ctr = '0; i_inval = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;

    // --- I1：初态未命中 ---------------------------------------------------
    predict(8'd0);
    chk(o_f3_valid, "I1 f3_valid");
    chk(o_hit[0] == 1'b0, "I1 cold miss");
    chk(o_tbl[0] == 3'd0, "I1 tbl=0 on miss");

    // --- I2：在 T1 分配目标 A ---------------------------------------------
    upd(1, TA, 8'd0);
    predict(8'd0);
    chk(o_hit[0] == 1'b1, "I2 hit after alloc");
    chk(o_tbl[0] == 3'd1, "I2 hit in T1");
    chk(o_target[0] == TA[VA_W-1:1], "I2 target A");

    // --- I3：目标改变 ⇒ 就地改写（清 ctr）---------------------------------
    upd(1, TB, 8'd0);
    predict(8'd0);
    chk(o_target[0] == TB[VA_W-1:1], "I3 target rewritten to B");

    // --- I4：不同 ih 折叠 ⇒ 不同索引/标签，多目标共存 ----------------------
    upd(2, TC, 8'd3);
    predict(8'd3);
    chk(o_hit[0] == 1'b1, "I4 second history hit");
    chk(o_tbl[0] == 3'd2, "I4 hit in T2");
    chk(o_target[0] == TC[VA_W-1:1], "I4 target C under fold=3");
    predict(8'd0);
    chk(o_target[0] == TB[VA_W-1:1], "I4 fold=0 still target B");

    // --- I5：使能关闭 ⇒ 不命中 --------------------------------------------
    i_ibpe = 1'b0;
    predict(8'd0);
    chk(o_hit[0] == 1'b0, "I5 ibpe=0 -> no hit");
    i_ibpe = 1'b1;

    // --- I6：IBP_INV 16 拍扫掠后全部 miss ---------------------------------
    @(negedge clk);
    i_inval = 1'b1;
    @(negedge clk);
    i_inval = 1'b0;
    chk(o_busy == 1'b1, "I6 inval busy");
    repeat (20) @(posedge clk);
    chk(o_busy == 1'b0, "I6 inval done");
    predict(8'd0);
    chk(o_hit[0] == 1'b0, "I6 cleared -> miss");

    // --- I7（I-174）：清零项（tag=target=0）不得被任何 (pc, fold) "命中" ------
    //   旧散列在 pc=0x8000_0000、fold=0（镜像首地址 + 空间接历史）处正好得 tag=0：
    //   未训练的阵列会被命中并读出 target=0 ⇒ F3 改道到地址 0。RTL 判据已改为
    //   "散列值永不为 0"，清零项对任何输入都不可能再匹配。变异守卫：把 pkg 返回值的
    //   `, 1'b1` 改成 `, 1'b0`（等价于旧散列），本段立即红。
    chk(bpu_ittage_tag(PZ[VA_W-1:12], 8'h00) != 8'd0,
        "I7 tag hash never yields 0");
    predict_pc(PZ, 8'h00);
    chk(o_hit[0] == 1'b0, "I7 cold zero-tag pair must miss");
    // 扫一组 (pc, fold)：清零表对任何输入都必须 miss（覆盖索引/标签全空间）
    for (int k = 0; k < 64; k++) begin
      predict_pc(39'h0000_0000_8000_0000 + (VA_W'(k) << 4), 8'(k * 37 + 11));
      chk(o_hit[0] == 1'b0, $sformatf("I7 cold table miss k=%0d", k));
    end

    $display("TB ittage: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_ittage");
    else             $display("FAILED tb_openpif_ittage");
    $finish;
  end

endmodule
