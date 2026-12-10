// tb_openpif_dmi_cdc_10k.sv — DMI 4 相握手跨时钟域：连续 10000 笔无丢帧/无重复（REQ-DBG-05）
//
// 直接驱动 `openpif_dtm_dmi_cdc`（tclk 域发请求、clk 域随机延迟后应答）：
//   · 每笔带唯一序号 tag（低 14 bit = 序号），clk 侧原样回显；tclk 侧逐笔校验
//     data/op 与发送序号一致、恰好一次响应（重复/乱序/丢失都计入 FAIL）；
//   · 前 5000 笔 tclk ≈ 37.4 ns（慢于 10 ns 核时钟），后 5000 笔 tclk = 7.4 ns
//     （快于核时钟），并在请求间插入 0–3 个随机空闲拍以持续移动采样相位；
//   · 最终判据：PASS 10000, FAIL 0。
`timescale 1ns/1ps

module tb_openpif_dmi_cdc_10k;

  import openpif_dm_pkg::*;

  localparam int N_TXN = 10000;

  int pass_cnt = 0;
  int fail_cnt = 0;
  int sent_cnt = 0;
  int tot_fail = 0;

  // tclk 半周期可变：模拟两种比值下的异步相位。
  real tck_half = 18.7;
  logic tclk = 1'b0;
  logic clk  = 1'b0;
  logic trst_n = 1'b0;
  logic rst_n  = 1'b0;

  always begin
    #(tck_half) tclk = ~tclk;
  end
  always #5 clk = ~clk;

  logic        req_vld = 1'b0;
  logic [1:0]  req_op  = 2'b00;
  logic [9:0]  req_addr = 10'd0;
  logic [31:0] req_data = 32'd0;
  logic        busy;
  logic        rsp_vld;
  logic [1:0]  rsp_op;
  logic [31:0] rsp_data;

  logic        c_req_vld;
  logic [1:0]  c_req_op;
  logic [9:0]  c_req_addr;
  logic [31:0] c_req_data;
  logic        c_rsp_vld = 1'b0;
  logic [1:0]  c_rsp_op  = 2'b00;
  logic [31:0] c_rsp_data = 32'd0;

  openpif_dtm_dmi_cdc u_cdc (
      .tclk       (tclk),
      .trst_n     (trst_n),
      .i_req_vld  (req_vld),
      .i_req_op   (req_op),
      .i_req_addr (req_addr),
      .i_req_data (req_data),
      .o_busy     (busy),
      .o_rsp_vld  (rsp_vld),
      .o_rsp_op   (rsp_op),
      .o_rsp_data (rsp_data),
      .clk        (clk),
      .rst_n      (rst_n),
      .o_req_vld  (c_req_vld),
      .o_req_op   (c_req_op),
      .o_req_addr (c_req_addr),
      .o_req_data (c_req_data),
      .i_rsp_vld  (c_rsp_vld),
      .i_rsp_op   (c_rsp_op),
      .i_rsp_data (c_rsp_data)
  );

  // ---- 每笔的期望值（序号编码）------------------------------------------
  function automatic logic [31:0] tag_of(input int i);
    tag_of = 32'hA5A5_0000 | 32'(i);
  endfunction

  function automatic logic [1:0] op_of(input int i);
    op_of = (i % 2) ? DMI_OP_WRITE : DMI_OP_READ;
  endfunction

  // ---- clk 域：随机 0–3 拍延迟后原样回显 ---------------------------------
  logic        pend     = 1'b0;
  logic [1:0]  rsp_dly  = 2'd0;
  logic [1:0]  cap_op   = 2'b00;
  logic [31:0] cap_data = 32'd0;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      c_rsp_vld  <= 1'b0;
      c_rsp_op   <= 2'b00;
      c_rsp_data <= 32'd0;
      pend       <= 1'b0;
      rsp_dly    <= 2'd0;
      cap_op     <= 2'b00;
      cap_data   <= 32'd0;
    end else begin
      c_rsp_vld <= 1'b0;
      if (c_req_vld) begin
        pend     <= 1'b1;
        rsp_dly  <= 2'($urandom_range(0, 3));
        cap_op   <= c_req_op;
        cap_data <= c_req_data;
      end else if (pend) begin
        if (rsp_dly == 2'd0) begin
          c_rsp_vld  <= 1'b1;
          c_rsp_op   <= cap_op;
          c_rsp_data <= cap_data;
          pend       <= 1'b0;
        end else begin
          rsp_dly <= rsp_dly - 2'd1;
        end
      end
    end
  end

  // ---- tclk 域监视：逐笔比对，重复/乱序/数据错都计数 ---------------------
  int exp_idx = 0;

  always_ff @(posedge tclk or negedge trst_n) begin
    if (!trst_n) begin
      exp_idx <= 0;
    end else if (rsp_vld) begin
      if (exp_idx >= sent_cnt) begin
        fail_cnt <= fail_cnt + 1;
        $display("[FAIL] 重复/多余响应 idx=%0d data=%h", exp_idx, rsp_data);
      end else if (rsp_data !== tag_of(exp_idx)) begin
        fail_cnt <= fail_cnt + 1;
        $display("[FAIL] seq=%0d 数据错 exp=%h got=%h", exp_idx, tag_of(exp_idx), rsp_data);
      end else if (rsp_op !== op_of(exp_idx)) begin
        fail_cnt <= fail_cnt + 1;
        $display("[FAIL] seq=%0d op错 exp=%b got=%b", exp_idx, op_of(exp_idx), rsp_op);
      end else begin
        pass_cnt <= pass_cnt + 1;
      end
      exp_idx <= exp_idx + 1;
    end
  end

  // ---- 主流程 ------------------------------------------------------------
  initial begin
    repeat (4) @(negedge tclk);
    rst_n  = 1'b1;
    repeat (3) @(negedge tclk);
    trst_n = 1'b1;
    repeat (3) @(negedge tclk);

    $display("== tb_openpif_dmi_cdc_10k start (N=%0d) ==", N_TXN);

    for (int i = 0; i < N_TXN; i++) begin
      if (i == N_TXN / 2) tck_half = 3.7;   // 后半段 tck 快于核时钟
      repeat ($urandom_range(0, 3)) @(negedge tclk);
      while (busy) @(negedge tclk);
      @(negedge tclk);
      req_vld  = 1'b1;
      req_op   = op_of(i);
      req_addr = 10'(i & 10'h3FF);
      req_data = tag_of(i);
      sent_cnt++;
      @(posedge tclk);
      @(negedge tclk);
      req_vld = 1'b0;
    end

    // 等最后一笔回来
    for (int t = 0; t < 200000 && exp_idx < N_TXN; t++) @(posedge tclk);
    repeat (8) @(posedge tclk);

    tot_fail = fail_cnt;
    if (sent_cnt != N_TXN) begin
      tot_fail++;
      $display("[FAIL] 发送数 %0d != %0d", sent_cnt, N_TXN);
    end
    if (exp_idx != N_TXN) begin
      tot_fail++;
      $display("[FAIL] 响应数 %0d != %0d (丢帧)", exp_idx, N_TXN);
    end

    $display("DMI 4-phase CDC: sent=%0d rsp=%0d pass=%0d fail=%0d",
             sent_cnt, exp_idx, pass_cnt, tot_fail);
    $display("PASS %0d, FAIL %0d", pass_cnt, tot_fail);
    $finish;
  end

  initial begin
    #50000000;
    $display("RESULT tb_openpif_dmi_cdc_10k: FAIL (timeout)");
    $finish;
  end

endmodule
