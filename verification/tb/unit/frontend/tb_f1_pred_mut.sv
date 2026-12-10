// tb_f1_pred_mut.sv — 定向证明：f1_pred_sel 的时钟化断言仍能抓真违例
//   MUTANT=1 关闭"分支 PC 不得早于 F1 PC"的筛选 ⇒ pred_pc < f1_pc 且 valid
//   ⇒ posedge 采样必须报 $error（进程非 0 退出）。
//   MUTANT=0 同一激励被筛掉 ⇒ 无预测、无断言。
`timescale 1ns/1ps
module tb_f1_pred_mut;
  import openpif_params_pkg::*;
  logic clk = 0;
  always #1 clk = ~clk;
  logic f1_valid = 1;
  logic [VA_W-1:0] f1_pc = 39'h8000_0020;   // 行内偏移 0x20
  logic [3:0] taken = 4'b0001;
  logic [3:0][2:0] off = '0;                // 块 0 的行内偏移 0 ⇒ br_pc = 0x8000_0000（落后）
  logic [3:0][VA_W-1:0] target = '0;
  logic [3:0] rvc = '0;
  logic pv, pt, prv;
  logic [VA_W-1:0] ppc, ptgt;
  logic [1:0] pblk;

  openpif_f1_pred_sel #(.MUTANT(1'b1)) u_mut (
      .clk_i(clk), .f1_valid_i(f1_valid), .f1_pc_i(f1_pc),
      .taken_i(taken), .off_i(off), .target_i(target), .rvc_i(rvc),
      .pred_valid_o(pv), .pred_taken_o(pt), .pred_pc_o(ppc),
      .pred_target_o(ptgt), .pred_blk_o(pblk), .pred_rvc_o(prv));

  initial begin
    repeat (3) @(posedge clk);
    $display("MUTANT pred_valid=%0b pred_pc=%h f1_pc=%h", pv, ppc, f1_pc);
    if (!pv || ppc >= f1_pc) begin
      $display("FAIL: mutant did not produce a violating prediction");
      $finish;
    end
    $display("MUTANT produced violation as expected (assert should have fired)");
    $finish;
  end
endmodule
