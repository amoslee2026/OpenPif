// tb_openpif_tage_pc_rw.sv — PredTagePC（TAGE_PC）读写同源回归（I-69）
//
// 背景（I-65 → I-69）
//   `PredTagePC` 把"分支的块内半字号 off = pc[3:1]"混进 TAGE/T0 的索引与标签，
//   让同一 16 B 块里不同半字的分支各占一项。旧实现读侧用 F1 的**预测** off
//   （uBTB 命中项存的 off，miss 时 0）、写侧用**实测** pc[3:1]：两者不等时
//   "读 A 项、写 B 项"，已学项被反复打回（I-65）。
//   修法：训练写口 `i_upd_off` 改由预测侧带回（`bpu_meta_t.off` = F3 快照里的
//   F1 读 off）。本 TB 在 `openpif_tage` 这一级锁住该语义：
//
//   C1a 同块内两条不同偏移的分支各自成项（off=2 / off=6 互不污染）
//   C1b **同源**：预测 off=0（uBTB miss 场景）后，用 meta.off=0 训练，
//       再以 off=0 读回同一项（2 = taken）；该块 off=2 的项保持冷（0）。
//       ⇒ 若训练侧改回实测 pc[3:1]=2，本用例必然变红（变异守卫）。
//   C2  跨块同 set 别名：两个**不同块**的索引只因 off 混入才撞到同一 set
//       （bank_idx 0x20^2 == 0x21^3）：T0 项互不污染，且 tagged 项的 tag 让
//       它们在同一个 set 里也能各自命中 / 互不命中。
`timescale 1ns/1ps
module tb_openpif_tage_pc_rw;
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

  logic                                  i_bpe = 1'b1;
  logic                                  i_f1_valid = 1'b0;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] i_f1_pc = '0;
  logic [BPU_FETCH_BLOCKS-1:0][2:0]      i_f1_off = '0;
  logic [BPU_TAGE_TABLES-1:0][9:0]       i_fold = '0;
  logic [1:0]                            i_upd_valid = '0;
  logic [1:0][VA_W-1:0]                  i_upd_pc = '0;
  logic [1:0][2:0]                       i_upd_off = '0;
  logic [1:0][BPU_TAGE_TABLES-1:0][9:0]  i_upd_fold = '0;
  logic [1:0]                            i_upd_taken = '0;
  logic [1:0][2:0]                       i_upd_provider = '0;
  logic [1:0][2:0]                       i_upd_alt = '0;
  logic [1:0][2:0]                       i_upd_prov_ctr = '0;
  logic [1:0]                            i_upd_prov_u = '0;
  logic [1:0][2:0]                       i_upd_alt_ctr = '0;
  logic [1:0][1:0]                       i_upd_t0_ctr = '0;
  logic [1:0][2:0]                       i_upd_alloc_tbl = '0;
  logic                                  i_bht_inv = 1'b0;

  logic                                  o_f3_valid, o_busy;
  logic [BPU_FETCH_BLOCKS-1:0]           o_f3_dir;
  logic [BPU_FETCH_BLOCKS-1:0][2:0]      o_f3_provider, o_f3_alt;
  logic [BPU_FETCH_BLOCKS-1:0][1:0]      o_f3_conf, o_f3_t0_ctr;
  logic [BPU_FETCH_BLOCKS-1:0][2:0]      o_f3_prov_ctr, o_f3_alt_ctr;
  logic [BPU_FETCH_BLOCKS-1:0]           o_f3_prov_u;

  // 被测配置 = 打开 TAGE_PC 后的系统取值（PER_PC 由 bpu_top 透传 TAGE_PC_EN）
  openpif_tage #(.PER_PC(1'b1), .T0_ALWAYS(1'b1), .TAGE_FULL(1'b1)) dut (
      .clk_i (clk), .rst_n (rst_n), .i_bpe (i_bpe),
      .i_f1_valid (i_f1_valid), .i_f1_pc (i_f1_pc), .i_f1_off (i_f1_off),
      .i_fold (i_fold),
      .o_f3_valid (o_f3_valid), .o_f3_dir (o_f3_dir),
      .o_f3_provider (o_f3_provider), .o_f3_alt (o_f3_alt),
      .o_f3_conf (o_f3_conf), .o_f3_prov_ctr (o_f3_prov_ctr),
      .o_f3_prov_u (o_f3_prov_u), .o_f3_alt_ctr (o_f3_alt_ctr),
      .o_f3_t0_ctr (o_f3_t0_ctr),
      .i_upd_valid (i_upd_valid), .i_upd_pc (i_upd_pc), .i_upd_off (i_upd_off),
      .i_upd_fold (i_upd_fold), .i_upd_taken (i_upd_taken),
      .i_upd_provider (i_upd_provider), .i_upd_alt (i_upd_alt),
      .i_upd_prov_ctr (i_upd_prov_ctr), .i_upd_prov_u (i_upd_prov_u),
      .i_upd_alt_ctr (i_upd_alt_ctr), .i_upd_t0_ctr (i_upd_t0_ctr),
      .i_upd_alloc_tbl (i_upd_alloc_tbl), .i_bht_inv (i_bht_inv),
      .o_busy (o_busy)
  );

  // 一次预测：块 0 给 blkpc，off 给该块的预测半字号（其他块留 0）
  task automatic predict(input logic [VA_W-1:0] blkpc, input logic [2:0] off);
    @(negedge clk);
    i_f1_valid = 1'b1;
    i_f1_pc    = '0;
    i_f1_pc[0] = blkpc;
    i_f1_off   = '0;
    i_f1_off[0]= off;
    i_fold     = '0;
    @(negedge clk);
    i_f1_valid = 1'b0;
    @(negedge clk);          // 两个 posedge 之后 o_f3_* 有效（TAGE 的 F2→F3 两级）
  endtask

  // 一次训练：lane0，off_train = 预测侧带回的 off（meta.off），provider=0（T0）
  task automatic train(input logic [VA_W-1:0] brpc, input logic [2:0] off_train,
                       input logic taken, input logic [1:0] t0_ctr,
                       input logic [2:0] alloc_tbl);
    @(negedge clk);
    i_upd_valid       = 2'b01;
    i_upd_pc          = '0;
    i_upd_pc[0]       = brpc;
    i_upd_off         = '0;
    i_upd_off[0]      = off_train;
    i_upd_fold        = '0;
    i_upd_taken       = {1'b0, taken};
    i_upd_provider    = '0;              // 0 = T0 基表
    i_upd_alt         = '0;
    i_upd_prov_ctr    = '0;
    i_upd_prov_u      = '0;
    i_upd_alt_ctr     = '0;
    i_upd_t0_ctr      = {2'd0, t0_ctr};
    i_upd_alloc_tbl   = {3'd0, alloc_tbl};
    @(posedge clk);
    @(negedge clk);
    i_upd_valid = 2'b00;
  endtask

  // 便捷读取（块 0）
  logic [1:0] t0;
  logic       dir;
  logic [2:0] prov;
  task automatic snap();
    t0   = o_f3_t0_ctr[0];
    dir  = o_f3_dir[0];
    prov = o_f3_provider[0];
  endtask

  initial begin
    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // -----------------------------------------------------------------------
    // C1a：同一 16 B 块（0x1040）内两条分支，off=2 与 off=6 各占一项
    //   T0 索引 = pc[13:4] ^ off：0x104^2 = 0x106、0x104^6 = 0x102
    // -----------------------------------------------------------------------
    predict(39'h0000_0000_1040, 3'd2);
    snap();
    chk(t0 == 2'd0, "C1a 冷态：off=2 的 T0 项 = 0");

    train(39'h0000_0000_1044, 3'd2, 1'b1, 2'd0, 3'd0);
    train(39'h0000_0000_1044, 3'd2, 1'b1, 2'd1, 3'd0);
    predict(39'h0000_0000_1040, 3'd2);
    snap();
    chk(t0 == 2'd2, "C1a off=2 训练两次后读回 2");
    chk(dir == 1'b1, "C1a off=2 判 taken");

    predict(39'h0000_0000_1040, 3'd6);
    snap();
    chk(t0 == 2'd0, "C1a 同块 off=6 是另一项（未被 off=2 污染）");
    chk(dir == 1'b0, "C1a 同块 off=6 判 not-taken");

    // -----------------------------------------------------------------------
    // C1b：同源 —— 预测 off 与分支实测 off 不同时，训练必须写回"读的那一项"
    //   块 0x1080，分支实测 pc[3:1]=2，但预测侧 off=0（模拟 uBTB miss）。
    // -----------------------------------------------------------------------
    predict(39'h0000_0000_1080, 3'd0);
    snap();
    chk(t0 == 2'd0, "C1b 冷态：off=0 的项 = 0");

    // meta.off = 0（预测侧带回），而不是实测 2 —— 这正是 I-69 的修法
    train(39'h0000_0000_1084, 3'd0, 1'b1, 2'd0, 3'd0);
    train(39'h0000_0000_1084, 3'd0, 1'b1, 2'd1, 3'd0);
    predict(39'h0000_0000_1080, 3'd0);
    snap();
    chk(t0 == 2'd2, "C1b 读/写同源：off=0 读回训练项（=2）");
    chk(dir == 1'b1, "C1b 同源项判 taken");

    predict(39'h0000_0000_1080, 3'd2);
    snap();
    chk(t0 == 2'd0, "C1b 实测 off=2 的项没被写（训练未偷用 pc[3:1]）");

    // -----------------------------------------------------------------------
    // C2：跨块同 set 别名。块 A=0x800（bank_idx 0x20，off 2）、块 B=0x840
    //     （bank_idx 0x21，off 3）⇒ 混入 off 后 T1 索引同为 0x22、bank 同为 0。
    // -----------------------------------------------------------------------
    chk(bpu_tage_idx_pc(9'h020, 10'd0, 3'd2, 1'b1) ==
        bpu_tage_idx_pc(9'h021, 10'd0, 3'd3, 1'b1),
        "C2 两块在 PER_PC=1 下确实同 set");
    chk(bpu_tage_idx_pc(9'h020, 10'd0, 3'd2, 1'b0) !=
        bpu_tage_idx_pc(9'h021, 10'd0, 3'd3, 1'b0),
        "C2 该同 set 只由 off 混入造成（PER_PC=0 时不同）");
    chk(bpu_t0_idx_pc(39'h0000_0000_0800, 3'd2, 1'b1) !=
        bpu_t0_idx_pc(39'h0000_0000_0840, 3'd3, 1'b1),
        "C2 两个不同块的 T0 索引不同（跨块不共用基表项）");

    // A：taken 两次（T0 → 2）；B：not-taken（保持 0）
    train(39'h0000_0000_0804, 3'd2, 1'b1, 2'd0, 3'd0);
    train(39'h0000_0000_0804, 3'd2, 1'b1, 2'd1, 3'd0);
    train(39'h0000_0000_0846, 3'd3, 1'b0, 2'd0, 3'd0);
    predict(39'h0000_0000_0800, 3'd2);
    snap();
    chk(t0 == 2'd2 && dir == 1'b1, "C2 A（off=2）读回 taken，未被 B 污染");
    predict(39'h0000_0000_0840, 3'd3);
    snap();
    chk(t0 == 2'd0 && dir == 1'b0, "C2 B（off=3）读回 not-taken，未被 A 污染");

    // A 分配 T1（provider=T0 判错 + alloc_tbl=1）：写入同 set 的 tag=A
    train(39'h0000_0000_0804, 3'd2, 1'b1, 2'd0, 3'd1);
    predict(39'h0000_0000_0800, 3'd2);
    snap();
    chk(prov == 3'd1, "C2 A 命中 T1（同 set 里属于自己 tag 的项）");
    predict(39'h0000_0000_0840, 3'd3);
    snap();
    chk(prov == 3'd0, "C2 B 不命中 A 的 T1 项（tag 隔离，别名不互相污染）");

    $display("TB tage_pc_rw: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_tage_pc_rw");
    else             $display("FAILED tb_openpif_tage_pc_rw");
    $finish;
  end

  initial begin
    #100000;
    $display("FAIL watchdog");
    errors++;
    $display("TB tage_pc_rw: checks=%0d errors=%0d", checks, errors);
    $display("FAILED tb_openpif_tage_pc_rw");
    $finish;
  end
endmodule
