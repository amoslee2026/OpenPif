// tb_vreg.sv — 向量寄存器堆 + busy 记分板自检 TB（Verilator --binary）
//
// 判据（全部独立期望，不取 DUT 输出）：
//   A1 32 个寄存器各写唯一图案，4 个读口任意地址组合逐位相等；
//   A2 字节掩码：只改选中字节，其余字节保持（vta/vma=undisturbed 的存储面）；
//   A3 写一个寄存器不影响其它寄存器（独立抽屉）；
//   A4 4 个读口同拍不同址互不串台；
//   B1..B5 busy：置位/清除/多清/flush 无 keep（全清）/flush 带 keep（只留 keep）。
//   --negative：把 B5 的期望翻成「flush 后 keep 位也必须清 0」⇒ RTL 正确时必然 FAIL，
//               证明该判据不是恒真。
//
// 运行：bash verification/tb/unit/vector/run.sh            （含本 TB）
//       bash verification/tb/unit/vector/run.sh --negative
`timescale 1ns/1ps

module tb_vreg;

  import openpif_params_pkg::*;

  localparam int N = VEC_VREG;   // 32

  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  // ---- vregfile ----
  logic [4-1:0][4:0]    rd_addr;
  logic [4-1:0][VLEN-1:0] rd_data;
  logic                 wr_en;
  logic [4:0]           wr_addr;
  logic [VLEN-1:0]      wr_data;
  logic [VLEN/8-1:0]    wr_mask;

  openpif_vregfile dut_vrf (
      .clk(clk),
      .i_rd_addr(rd_addr), .o_rd_data(rd_data),
      .i_wr_en(wr_en), .i_wr_addr(wr_addr), .i_wr_data(wr_data), .i_wr_mask(wr_mask));

  // ---- scoreboard ----
  logic            sb_set_vld, sb_clr_vld, sb_flush, sb_keep_vld;
  logic [4:0]      sb_set_idx, sb_keep_idx;
  logic [N-1:0]    sb_clr_mask, sb_busy;
  // S2：组置位/存活掩码口（本 TB 用单 idx 口，掩码口恒 0）
  logic [N-1:0]    sb_set_mask, sb_keep_mask;

  openpif_vreg_scoreboard dut_sb (
      .clk(clk), .rst_n(rst_n),
      .i_set_vld(sb_set_vld), .i_set_idx(sb_set_idx),
      .i_set_mask(sb_set_mask),
      .i_clr_vld(sb_clr_vld), .i_clr_mask(sb_clr_mask),
      .i_flush(sb_flush), .i_keep_vld(sb_keep_vld), .i_keep_idx(sb_keep_idx),
      .i_keep_mask(sb_keep_mask),
      .o_busy(sb_busy));

  int n_pass = 0, n_fail = 0;
  bit neg_mode = 1'b0;

  task automatic chk(input bit cond, input string msg);
    if (cond) n_pass++;
    else begin n_fail++; $display("FAIL %0t: %s", $time, msg); end
  endtask

  // 期望图案：寄存器 v 的第 b 字节 = (v*17 + b*7) & 0xFF
  function automatic logic [VLEN-1:0] pat(input int v);
    logic [VLEN-1:0] r;
    for (int b = 0; b < VLEN/8; b++) r[b*8 +: 8] = 8'((v*17 + b*7) & 8'hFF);
    return r;
  endfunction

  task automatic vw(input logic [4:0] a, input logic [VLEN-1:0] d, input logic [VLEN/8-1:0] m);
    @(negedge clk);
    wr_en = 1'b1; wr_addr = a; wr_data = d; wr_mask = m;
    @(negedge clk);
    wr_en = 1'b0;
  endtask

  int v, b;
  logic [VLEN-1:0] exp_d;

  initial begin
    if ($test$plusargs("negative")) neg_mode = 1'b1;

    rd_addr = '0; wr_en = 0; wr_addr = '0; wr_data = '0; wr_mask = '0;
    sb_set_vld = 0; sb_set_idx = '0; sb_clr_vld = 0; sb_clr_mask = '0;
    sb_flush = 0; sb_keep_vld = 0; sb_keep_idx = '0;

    repeat (2) @(negedge clk);
    rst_n = 1'b1;

    // ---- A1/A3：写满 32 个寄存器并全读回 -------------------------------
    for (v = 0; v < N; v++) vw(5'(v), pat(v), '1);
    for (v = 0; v < N; v++) begin
      rd_addr[0] = 5'(v);
      rd_addr[1] = 5'((v + 7) % N);
      rd_addr[2] = 5'((v + 13) % N);
      rd_addr[3] = 5'((v + 29) % N);
      #1;
      chk(rd_data[0] === pat(v),                   $sformatf("A1 v%0d 端口0 读回", v));
      chk(rd_data[1] === pat((v + 7) % N),         $sformatf("A4 v%0d 端口1 独立", v));
      chk(rd_data[2] === pat((v + 13) % N),        $sformatf("A4 v%0d 端口2 独立", v));
      chk(rd_data[3] === pat((v + 29) % N),        $sformatf("A4 v%0d 端口3 独立", v));
    end

    // ---- A2：字节掩码 ---------------------------------------------------
    vw(5'd0, pat(0), '1);
    vw(5'd0, {VLEN{1'b0}}, 16'b1000_0000_0010_0001);   // 只写字节 0/5/15
    rd_addr[0] = 5'd0;
    #1;
    exp_d = pat(0);
    exp_d[7:0]    = 8'h00;
    exp_d[47:40]  = 8'h00;
    exp_d[127:120]= 8'h00;
    chk(rd_data[0] === exp_d, "A2 字节掩码只改选中字节");
    // 其它寄存器不受影响
    rd_addr[1] = 5'd1;
    #1;
    chk(rd_data[1] === pat(1), "A3 写 v0 不影响 v1");

    // ---- B1：置位/清除 ---------------------------------------------------
    @(negedge clk);
    sb_set_vld = 1'b1; sb_set_idx = 5'd5;
    @(negedge clk);
    sb_set_vld = 1'b0;
    chk(sb_busy[5] === 1'b1 && sb_busy[4] === 1'b0, "B1 set v5 → busy[5]=1");
    @(negedge clk);
    sb_clr_vld = 1'b1; sb_clr_mask = (32'd1 << 5);
    @(negedge clk);
    sb_clr_vld = 1'b0; sb_clr_mask = '0;
    chk(sb_busy[5] === 1'b0, "B1 clr v5 → busy[5]=0");

    // ---- B2：多置位 + 单清 ------------------------------------------------
    @(negedge clk); sb_set_vld = 1'b1; sb_set_idx = 5'd1;
    @(negedge clk); sb_set_idx = 5'd2;
    @(negedge clk); sb_set_idx = 5'd3;
    @(negedge clk); sb_set_vld = 1'b0;
    chk(sb_busy[3:1] === 3'b111, "B2 三条在飞 → busy[3:1] 全 1");
    @(negedge clk); sb_clr_vld = 1'b1; sb_clr_mask = (32'd1 << 2);
    @(negedge clk); sb_clr_vld = 1'b0; sb_clr_mask = '0;
    chk(sb_busy[3:1] === 3'b101, "B2 只清 v2 → busy[3:1]=101");

    // ---- B4：flush 无 keep → 全清 ----------------------------------------
    @(negedge clk);
    sb_flush = 1'b1;
    @(negedge clk);
    sb_flush = 1'b0;
    chk(sb_busy === '0, "B4 flush 无 keep → busy 全 0");

    // ---- B5：flush 带 keep → 只留 keep ------------------------------------
    @(negedge clk); sb_set_vld = 1'b1; sb_set_idx = 5'd7;
    @(negedge clk); sb_set_idx = 5'd9;
    @(negedge clk); sb_set_vld = 1'b0;
    @(negedge clk);
    sb_flush = 1'b1; sb_keep_vld = 1'b1; sb_keep_idx = 5'd9;
    @(negedge clk);
    sb_flush = 1'b0; sb_keep_vld = 1'b0;
    if (!neg_mode)
      chk(sb_busy === (32'd1 << 9), "B5 flush 带 keep → 只剩 busy[9]");
    else
      chk(sb_busy !== (32'd1 << 9), "B5(neg) flush 后 keep 必须也清 0（预期 FAIL）");

    // ---- 汇总 -------------------------------------------------------------
    if (neg_mode) begin
      if (n_fail >= 1)
        $display("TB vreg (negative): PASS %0d, FAIL %0d -> negative self-check OK", n_pass, n_fail);
      else
        $display("TB vreg (negative): PASS %0d, FAIL %0d -> 判据恒真", n_pass, n_fail);
      if (n_fail >= 1) $finish; else $fatal(1, "negative self-check failed");
    end else begin
      // 与 tb_vec_ctrl 同款汇总（verification/tb/unit/vector/run.sh 按 ^RESULT: PASS 判绿）
      $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
      if (n_fail == 0) begin
        $display("RESULT: PASS");
        $finish;
      end else begin
        $display("RESULT: FAIL");
        $fatal(1, "tb_vreg FAILED");
      end
    end
  end

endmodule
