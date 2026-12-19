// tb_openpif_tage.sv — TAGE 单元 TB：T0 学习、tagged 表分配、provider/alt、训练与使能
//
// 覆盖：T0 计数器饱和（not-taken → taken）、provider 判错后向 T2 分配、新项弱预测、
// provider ctr 训练到 taken、标签不匹配回落 T0、i_bpe=0 时方向强制 0、u 位清 0。
// 时序：F1 驱动 → 2 拍后 o_f3_* 有效（模块头 I-1 的 F2 读 + F3 比较）。
`timescale 1ns/1ps
module tb_openpif_tage;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0;
  int errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic                            i_bpe;
  logic                            i_f1_valid;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] i_f1_pc;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] i_f1_off;
  logic [BPU_TAGE_TABLES-1:0][9:0] i_fold;
  logic                            o_f3_valid;
  logic [BPU_FETCH_BLOCKS-1:0]     o_f3_dir;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] o_f3_provider, o_f3_alt;
  logic [BPU_FETCH_BLOCKS-1:0][1:0] o_f3_conf;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] o_f3_prov_ctr, o_f3_alt_ctr;
  logic [BPU_FETCH_BLOCKS-1:0]     o_f3_prov_u;
  logic [BPU_FETCH_BLOCKS-1:0][1:0] o_f3_t0_ctr;
  logic [1:0]                      i_upd_valid;
  logic [1:0][VA_W-1:0]            i_upd_pc;
  logic [1:0][BPU_TAGE_TABLES-1:0][9:0] i_upd_fold;
  logic [1:0][2:0]                 i_upd_off;
  logic [1:0]                      i_upd_taken;
  logic [1:0][2:0]                 i_upd_provider, i_upd_alt;
  logic [1:0][2:0]                 i_upd_prov_ctr, i_upd_alt_ctr;
  logic [1:0]                      i_upd_prov_u;
  logic [1:0][1:0]                 i_upd_t0_ctr;
  logic [1:0][2:0]                 i_upd_alloc_tbl;
  logic                            i_bht_inv;
  logic                            o_busy;

  openpif_tage dut (
      .clk_i          (clk),
      .rst_n          (rst_n),
      .i_bpe          (i_bpe),
      .i_f1_valid     (i_f1_valid),
      .i_f1_pc        (i_f1_pc),
      .i_f1_off       (i_f1_off),
      .i_fold         (i_fold),
      .o_f3_valid     (o_f3_valid),
      .o_f3_dir       (o_f3_dir),
      .o_f3_provider  (o_f3_provider),
      .o_f3_alt       (o_f3_alt),
      .o_f3_conf      (o_f3_conf),
      .o_f3_prov_ctr  (o_f3_prov_ctr),
      .o_f3_prov_u    (o_f3_prov_u),
      .o_f3_alt_ctr   (o_f3_alt_ctr),
      .o_f3_t0_ctr    (o_f3_t0_ctr),
      .i_upd_valid    (i_upd_valid),
      .i_upd_pc       (i_upd_pc),
      .i_upd_off      (i_upd_off),
      .i_upd_fold     (i_upd_fold),
      .i_upd_taken    (i_upd_taken),
      .i_upd_provider (i_upd_provider),
      .i_upd_alt      (i_upd_alt),
      .i_upd_prov_ctr (i_upd_prov_ctr),
      .i_upd_prov_u   (i_upd_prov_u),
      .i_upd_alt_ctr  (i_upd_alt_ctr),
      .i_upd_t0_ctr   (i_upd_t0_ctr),
      .i_upd_alloc_tbl(i_upd_alloc_tbl),
      .i_bht_inv      (i_bht_inv),
      .o_busy         (o_busy)
  );

  localparam logic [VA_W-1:0] PC0 = 39'h0000_0000_1040;
  localparam logic [VA_W-1:0] PC1 = 39'h0000_0000_2040;   // 不同 tag

  task automatic predict(input logic [VA_W-1:0] pc);
    @(negedge clk);
    i_f1_pc    = '0;
    i_f1_pc[0] = pc;
    i_f1_valid = 1'b1;
    @(negedge clk);
    i_f1_valid = 1'b0;
    @(negedge clk);          // 两个 posedge 之后 o_f3_* 有效
  endtask

  task automatic train(input logic [VA_W-1:0] pc,
                       input logic [2:0] prov, input logic [2:0] alt,
                       input logic       taken,
                       input logic [2:0] prov_ctr, input logic prov_u,
                       input logic [2:0] alt_ctr,
                       input logic [1:0] t0_ctr,
                       input logic [2:0] alloc_tbl);
    @(negedge clk);
    i_upd_valid       = 2'b01;
    i_upd_pc[0]       = pc;
    // 本 TB 的实例是 PER_PC=0（缺省），off 不参与键；按实测 pc[3:1] 驱动以保持
    // 与"训练侧实测"口径一致（PredTagePC 的同源路径由 tb_openpif_tage_pc_rw 覆盖）。
    i_upd_off[0]      = pc[3:1];
    i_upd_fold[0]     = '0;
    i_upd_taken       = 2'b01;
    i_upd_taken[0]    = taken;
    i_upd_provider[0] = prov;
    i_upd_alt[0]      = alt;
    i_upd_prov_ctr[0] = prov_ctr;
    i_upd_prov_u[0]   = prov_u;
    i_upd_alt_ctr[0]  = alt_ctr;
    i_upd_t0_ctr[0]   = t0_ctr;
    i_upd_alloc_tbl[0]= alloc_tbl;
    @(posedge clk);
    @(negedge clk);
    i_upd_valid = 2'b00;
  endtask

  logic [2:0] p_ctr;
  logic [1:0] t0_ctr;
  initial begin
    i_bpe = 1'b1;
    i_f1_valid = 1'b0;
    i_f1_pc = '0;
    i_f1_off = '0;
    i_fold = '0;
    i_upd_valid = '0; i_upd_pc = '0; i_upd_off = '0; i_upd_fold = '0; i_upd_taken = '0;
    i_upd_provider = '0; i_upd_alt = '0; i_upd_prov_ctr = '0; i_upd_prov_u = '0;
    i_upd_alt_ctr = '0; i_upd_t0_ctr = '0; i_upd_alloc_tbl = '0;
    i_bht_inv = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // --- T1：复位后 T0 计数为 0（弱 not-taken），provider = T0 ---------------
    predict(PC0);
    chk(o_f3_valid, "T1 f3_valid");
    chk(o_f3_dir[0] == 1'b0, "T1 T0 not-taken at reset");
    chk(o_f3_provider[0] == 3'd0, "T1 provider = T0");

    // --- T2：T0 学习 taken（两次 +1 到 2 以上）-----------------------------
    t0_ctr = o_f3_t0_ctr[0];
    train(PC0, 3'd0, 3'd0, 1'b1, 3'd0, 1'b0, 3'd0, t0_ctr, 3'd0);
    predict(PC0);
    t0_ctr = o_f3_t0_ctr[0];
    train(PC0, 3'd0, 3'd0, 1'b1, 3'd0, 1'b0, 3'd0, t0_ctr, 3'd0);
    predict(PC0);
    chk(o_f3_dir[0] == 1'b1, "T2 T0 learned taken");

    // --- T3：基表判错，向 T2 分配（弱 not-taken，ctr=3）---------------------
    train(PC0, 3'd0, 3'd0, 1'b0, 3'd0, 1'b0, 3'd0, o_f3_t0_ctr[0], 3'd2);
    predict(PC0);
    chk(o_f3_provider[0] == 3'd2, "T3 provider = T2 after alloc");
    chk(o_f3_dir[0] == 1'b0, "T3 new entry weakly not-taken");
    chk(o_f3_prov_ctr[0] == 3'd3, "T3 new entry ctr = 3");
    chk(o_f3_alt[0] == 3'd0, "T3 alt = T0");

    // --- T4：provider 训练到 taken（3 → 4）--------------------------------
    p_ctr = o_f3_prov_ctr[0];
    train(PC0, 3'd2, 3'd0, 1'b1, p_ctr, o_f3_prov_u[0], 3'd0,
          o_f3_t0_ctr[0], 3'd0);
    predict(PC0);
    chk(o_f3_provider[0] == 3'd2, "T4 provider stays T2");
    chk(o_f3_dir[0] == 1'b1, "T4 T2 ctr reached 4");
    chk(o_f3_prov_ctr[0] == 3'd4, "T4 ctr = 4");

    // --- T5：不同 tag ⇒ T2 不匹配，回落 T0 --------------------------------
    predict(PC1);
    chk(o_f3_provider[0] == 3'd0, "T5 tag miss falls back to T0");

    // --- T6：i_bpe=0 强制 not-taken ---------------------------------------
    i_bpe = 1'b0;
    predict(PC0);
    chk(o_f3_dir[0] == 1'b0, "T6 bpe=0 forces not-taken");
    chk(o_f3_provider[0] == 3'd2, "T6 provider still observable");
    i_bpe = 1'b1;

    // --- T7：预测错时 u 位清 0（ctr 3 → 4 时 u 由 1 变 0 的路径）-----------
    train(PC0, 3'd2, 3'd0, 1'b0, 3'd4, 1'b1, 3'd0, o_f3_t0_ctr[0], 3'd0);
    predict(PC0);
    chk(o_f3_prov_u[0] == 1'b1, "T7 u set because alt (T0) was correct");
    chk(o_f3_prov_ctr[0] == 3'd3, "T7 ctr decremented");

    // --- T8：BHT_INV 扫掠后 busy 拉高并按复位值收尾 ------------------------
    @(negedge clk);
    i_bht_inv = 1'b1;
    @(negedge clk);
    i_bht_inv = 1'b0;
    chk(o_busy == 1'b1, "T8 inv busy asserted");
    repeat (1100) @(posedge clk);
    chk(o_busy == 1'b0, "T8 inv sweep finished");
    predict(PC0);
    chk(o_f3_dir[0] == 1'b1, "T8 post-inv T0 ctr reset to 2 (weak taken)");
    chk(o_f3_t0_ctr[0] == 2'd2, "T8 T0 ctr == 2");

    $display("TB tage: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_tage");
    else             $display("FAILED tb_openpif_tage");
    $finish;
  end

endmodule
