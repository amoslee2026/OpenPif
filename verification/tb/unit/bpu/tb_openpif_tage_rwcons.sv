// tb_openpif_tage_rwcons.sv — TAGE 读/写项一致性（I-65）
//
// 缺陷（I-65，实测 selftest_loop 140→13 的根因）：
//   `PredTagePC`（`PER_PC=1`）把"F1 读时的块内半字号"混进索引/标签。F1 的半字号来自
//   uBTB/快速跳转命中（miss 时为 0），而训练写回用的是**分支真实** `pc[3:1]`：
//       read : idx = pc[13:4] ^ off_pred     （uBTB miss ⇒ off_pred = 0）
//       write: idx = pc[13:4] ^ pc[3:1]      （分支真实 off）
//   两者在 uBTB miss 的组上不是同一项 ⇒ 读到的永远是冷项（not-taken），训练写进
//   另一项；叠上"F3 override ⇒ 删 uBTB 项 ⇒ 下次必然 miss"的环，同一分支每轮换项，
//   fold 逐轮漂移、provider 在 T0/T4 间交替、`prov_ctr` 反复被打回 1，永不复位。
//
// 本 TB 用 T0 基表（索引对 off 的依赖与 tagged 表同一函数族）最小复现：
//   1) 分支在块 1（块基址 0x…10，分支 0x…18、off=4）；
//   2) 以 `i_f1_off[1]=0` 读（模拟 uBTB miss）→ 冷项 not-taken；
//   3) 以真实 pc（off=4）训练 taken 两次 → 该分支的"真实 off 项"计数到 2；
//   4) 再以 off=0 读：PER_PC=0 ⇒ taken（读写同项，学习生效）；
//                     PER_PC=1 ⇒ 仍 not-taken（学习写进了另一项，缺陷特征）。
//   5) 以 off=4 读：PER_PC=1 也 taken —— 说明该特性只在"off 已知"时自洽。
//
// 两个实例：
//   * `u_shipped`：`PER_PC(BPU_V2_TAGE_PC)`（顶层实际取值）⇒ 判据"off=0 读到 taken"。
//     **把 `BPU_V2_TAGE_PC` 改回 1 会让这个实例变红**（mutation 守卫）。
//   * `u_known_bad`：`PER_PC(1)` ⇒ 判据"off=0 仍 not-taken"。它是缺陷的特征化记录：
//     若将来把"读时 off"随快照带回 meta 并让训练写回同一项，这条会变红 —— 那时应
//     同步删除本实例与 `BPU_V2_TAGE_PC=0` 的关闭说明（bpu.md §5.3）。
`timescale 1ns/1ps
module tb_openpif_tage_rwcons;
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

  // 选 0x1040/0x1048：`bpu_tage_tag_pc(pc_hi, fold=0, off, PER_PC)` 非 0（tag=0 会与
  // 复位后全零的 tagged 表"伪命中"，那是 BHT_INV 复位口径的问题，不在本 TB 范围）。
  localparam logic [VA_W-1:0] GRP = 39'h0000_0000_1040;   // 块 0 基址（16 B 对齐）
  localparam logic [VA_W-1:0] BLK1 = 39'h0000_0000_1040;  // 用块 0 做索引
  localparam logic [VA_W-1:0] BRN  = 39'h0000_0000_1048;  // 分支 pc（块内 off=4）

  // ---- 共享激励（两个实例同源）----
  logic                                  i_bpe = 1'b1;
  logic                                  i_f1_valid = 1'b0;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] i_f1_pc = '0;
  logic [BPU_FETCH_BLOCKS-1:0][2:0]      i_f1_off = '0;
  logic [BPU_TAGE_TABLES-1:0][9:0]       i_fold = '0;
  logic [1:0]                            i_upd_valid = '0;
  logic [1:0][VA_W-1:0]                  i_upd_pc = '0;
  // 训练侧 off：本 TB 刻意传**实测** pc[3:1]（u_known_bad 用它复现 I-65 的"不同源"，
  // u_shipped 是 PER_PC=0 不受影响）。同源路径见 tb_openpif_tage_pc_rw。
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

  // shipped 实例
  logic                                s_f3v, s_busy;
  logic [BPU_FETCH_BLOCKS-1:0]         s_dir;
  logic [BPU_FETCH_BLOCKS-1:0][2:0]    s_prov, s_alt, s_pctr, s_actr;
  logic [BPU_FETCH_BLOCKS-1:0][1:0]    s_conf, s_t0;
  logic [BPU_FETCH_BLOCKS-1:0]         s_u;
  // PER_PC=1 实例
  logic                                k_f3v, k_busy;
  logic [BPU_FETCH_BLOCKS-1:0]         k_dir;
  logic [BPU_FETCH_BLOCKS-1:0][2:0]    k_prov, k_alt, k_pctr, k_actr;
  logic [BPU_FETCH_BLOCKS-1:0][1:0]    k_conf, k_t0;
  logic [BPU_FETCH_BLOCKS-1:0]         k_u;

  openpif_tage #(.PER_PC(BPU_V2_TAGE_PC),
                 .T0_ALWAYS(BPU_V2_T0_ALWAYS),
                 .TAGE_FULL(BPU_V2_TAGE_FULL)) u_shipped (
      .clk_i (clk), .rst_n (rst_n), .i_bpe (i_bpe),
      .i_f1_valid (i_f1_valid), .i_f1_pc (i_f1_pc), .i_f1_off (i_f1_off),
      .i_fold (i_fold),
      .o_f3_valid (s_f3v), .o_f3_dir (s_dir), .o_f3_provider (s_prov),
      .o_f3_alt (s_alt), .o_f3_conf (s_conf), .o_f3_prov_ctr (s_pctr),
      .o_f3_prov_u (s_u), .o_f3_alt_ctr (s_actr), .o_f3_t0_ctr (s_t0),
      .i_upd_valid (i_upd_valid), .i_upd_pc (i_upd_pc), .i_upd_off (i_upd_off), .i_upd_fold (i_upd_fold),
      .i_upd_taken (i_upd_taken), .i_upd_provider (i_upd_provider),
      .i_upd_alt (i_upd_alt), .i_upd_prov_ctr (i_upd_prov_ctr),
      .i_upd_prov_u (i_upd_prov_u), .i_upd_alt_ctr (i_upd_alt_ctr),
      .i_upd_t0_ctr (i_upd_t0_ctr), .i_upd_alloc_tbl (i_upd_alloc_tbl),
      .i_bht_inv (i_bht_inv), .o_busy (s_busy)
  );

  openpif_tage #(.PER_PC(1'b1),
                 .T0_ALWAYS(BPU_V2_T0_ALWAYS),
                 .TAGE_FULL(BPU_V2_TAGE_FULL)) u_known_bad (
      .clk_i (clk), .rst_n (rst_n), .i_bpe (i_bpe),
      .i_f1_valid (i_f1_valid), .i_f1_pc (i_f1_pc), .i_f1_off (i_f1_off),
      .i_fold (i_fold),
      .o_f3_valid (k_f3v), .o_f3_dir (k_dir), .o_f3_provider (k_prov),
      .o_f3_alt (k_alt), .o_f3_conf (k_conf), .o_f3_prov_ctr (k_pctr),
      .o_f3_prov_u (k_u), .o_f3_alt_ctr (k_actr), .o_f3_t0_ctr (k_t0),
      .i_upd_valid (i_upd_valid), .i_upd_pc (i_upd_pc), .i_upd_off (i_upd_off), .i_upd_fold (i_upd_fold),
      .i_upd_taken (i_upd_taken), .i_upd_provider (i_upd_provider),
      .i_upd_alt (i_upd_alt), .i_upd_prov_ctr (i_upd_prov_ctr),
      .i_upd_prov_u (i_upd_prov_u), .i_upd_alt_ctr (i_upd_alt_ctr),
      .i_upd_t0_ctr (i_upd_t0_ctr), .i_upd_alloc_tbl (i_upd_alloc_tbl),
      .i_bht_inv (i_bht_inv), .o_busy (k_busy)
  );

  // F1 索引一个 64 B 组（块 1 有效），off_sel 是"预测时的块内半字号"
  task automatic predict(input logic [2:0] off_sel);
    @(negedge clk);
    i_f1_valid = 1'b1;
    i_f1_pc    = '0;
    i_f1_pc[0] = BLK1;
    i_f1_off   = '0;
    i_f1_off[0]= off_sel;
    @(negedge clk);
    i_f1_valid = 1'b0;
    @(negedge clk);          // 两个 posedge 之后 o_f3_* 有效

  endtask

  // 训练一项：provider=T0（只写 T0 基表，不分配 tagged 项），t0_ctr 为读到的旧值
  task automatic train_t0(input logic [1:0] t0_ctr);
    @(negedge clk);
    i_upd_valid        = 2'b01;
    i_upd_pc[0]        = BRN;
    i_upd_off[0]       = BRN[3:1];    // 实测 off（u_known_bad 的"不同源"复现）
    i_upd_fold[0]      = '0;
    i_upd_taken        = 2'b01;
    i_upd_provider[0]  = 3'd0;
    i_upd_alt[0]       = 3'd0;
    i_upd_prov_ctr[0]  = 3'd0;
    i_upd_prov_u[0]    = 1'b0;
    i_upd_alt_ctr[0]   = 3'd0;
    i_upd_t0_ctr[0]    = t0_ctr;
    i_upd_alloc_tbl[0] = 3'd0;
    @(posedge clk);
    @(negedge clk);
    i_upd_valid = 2'b00;
  endtask

  initial begin
    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ---- 冷态：块 1 的 T0 项 ctr=0 → not-taken ----
    predict(3'd0);
    chk(s_f3v, "S1 shipped f3_valid");
    chk(s_t0[0] == 2'd0, "S1 shipped T0 ctr cold = 0");
    chk(s_dir[0] == 1'b0, "S1 shipped cold predicts not-taken");

    // ---- 训练 taken 两次（旧值 0 → 1，旧值 1 → 2）：写"真实 off"的项 ----
    train_t0(2'd0);
    train_t0(2'd1);

    // ---- 以 off=0（uBTB miss）读：shipped(PER_PC=0) 必须命中训练项 ----
    predict(3'd0);
    chk(s_t0[0] == 2'd2, "S2 shipped T0 ctr = 2 after two taken updates");
    chk(s_dir[0] == 1'b1, "S2 shipped: read with off=0 sees the trained entry (I-65)");
    // 缺陷特征：PER_PC=1 读的是另一个项
    chk(k_t0[0] == 2'd0, "S2 known-bad: PER_PC=1 read(off=0) is a different (cold) entry");

    // ---- 以 off=4（uBTB 命中，off 正确）读：PER_PC=1 也命中训练项 ----
    predict(3'd4);
    chk(k_t0[0] == 2'd2, "S3 known-bad: PER_PC=1 read(off=4) hits the trained entry");
    chk(s_dir[0] == 1'b1, "S3 shipped read(off=4) taken");

    // ---- 关使能：方向强制 0（既有契约不变）----
    i_bpe = 1'b0;
    predict(3'd0);
    chk(s_dir[0] == 1'b0, "S4 bpe=0 forces not-taken");
    i_bpe = 1'b1;

    $display("TB tage_rwcons: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_tage_rwcons");
    else             $display("FAILED tb_openpif_tage_rwcons");
    $finish;
  end

  initial begin
    #100000;
    $display("FAIL watchdog");
    errors++;
    $display("TB tage_rwcons: checks=%0d errors=%0d", checks, errors);
    $display("FAILED tb_openpif_tage_rwcons");
    $finish;
  end
endmodule
