// tb_openpif_rst_sync.sv — 复位同步器单元 TB（SI-A3）
//
// 覆盖
//   A. 异步断言：复位在时钟沿之间立即生效，不等时钟、无毛刺；
//   B. 同步释放：STAGES=2 / STAGES=3 分别恰在第 2 / 第 3 个上升沿释放；
//   C. 释放过程中重断言：立即回复位并重新计数；
//   D. scan 旁路：scan_mode=1 时输出直通 scan_rst_b（异步、不等时钟）；
//      scan_mode=0 时 scan_rst_b 被忽略；SCAN_BYPASS=0 的实例始终不旁路；
//   E. 高有效极性：断言/释放方向与低有效实例相反，级数语义一致。
`timescale 1ns/1ps

module tb_openpif_rst_sync;

  logic clk = 1'b0;
  always #0.5 clk = ~clk;

  logic rst_n_async;   // 低有效复位源
  logic rst_ah_async;  // 高有效复位源
  logic scan_mode;
  logic scan_rst_b;

  logic o_low2, o_low3, o_low1, o_high2, o_noscan;

  openpif_rst_sync #(.STAGES(1), .ACTIVE_LOW(1'b1), .SCAN_BYPASS(1'b1)) u_low1 (
      .clk_i(clk), .rst_async_i(rst_n_async),
      .scan_mode_i(scan_mode), .scan_rst_b_i(scan_rst_b),
      .rst_sync_o(o_low1)
  );

  openpif_rst_sync #(.STAGES(2), .ACTIVE_LOW(1'b1), .SCAN_BYPASS(1'b1)) u_low2 (
      .clk_i(clk), .rst_async_i(rst_n_async),
      .scan_mode_i(scan_mode), .scan_rst_b_i(scan_rst_b),
      .rst_sync_o(o_low2)
  );

  openpif_rst_sync #(.STAGES(3), .ACTIVE_LOW(1'b1), .SCAN_BYPASS(1'b1)) u_low3 (
      .clk_i(clk), .rst_async_i(rst_n_async),
      .scan_mode_i(scan_mode), .scan_rst_b_i(scan_rst_b),
      .rst_sync_o(o_low3)
  );

  openpif_rst_sync #(.STAGES(2), .ACTIVE_LOW(1'b0), .SCAN_BYPASS(1'b1)) u_high2 (
      .clk_i(clk), .rst_async_i(rst_ah_async),
      .scan_mode_i(scan_mode), .scan_rst_b_i(scan_rst_b),
      .rst_sync_o(o_high2)
  );

  openpif_rst_sync #(.STAGES(2), .ACTIVE_LOW(1'b1), .SCAN_BYPASS(1'b0)) u_noscan (
      .clk_i(clk), .rst_async_i(rst_n_async),
      .scan_mode_i(scan_mode), .scan_rst_b_i(scan_rst_b),
      .rst_sync_o(o_noscan)
  );

  int pass = 0;
  int fail = 0;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  initial begin
    rst_n_async  = 1'b0;
    rst_ah_async = 1'b1;
    scan_mode    = 1'b0;
    scan_rst_b   = 1'b1;

    // ---- A. 异步断言（复位保持期间）-----------------------------------
    repeat (3) @(negedge clk);
    chk(o_low1 === 1'b0, "A: STAGES=1 low output reset after async assert");
    chk(o_low2 === 1'b0, "A: STAGES=2 low output reset after async assert");
    chk(o_low3 === 1'b0, "A: STAGES=3 low output reset after async assert");
    chk(o_high2 === 1'b1, "A: active-high output asserted");
    chk(o_noscan === 1'b0, "A: no-scan instance reset");

    // 时钟沿之间断言（不等时钟立即生效）
    @(negedge clk);
    #0.1;
    rst_n_async  = 1'b0;   // 已是 0，先释放再重断言以观察方向
    rst_ah_async = 1'b1;
    #0.1;
    chk(o_low2 === 1'b0, "A: low stays asserted");

    // ---- B. 同步释放级数 ----------------------------------------------
    // 低有效：释放后第 1 拍仍复位（STAGES=1 除外），第 STAGES 拍释放
    @(negedge clk);
    rst_n_async = 1'b1;
    @(posedge clk); #0.05;
    chk(o_low1 === 1'b1, "B: STAGES=1 releases on first edge");
    chk(o_low2 === 1'b0, "B: STAGES=2 still reset after edge 1");
    chk(o_low3 === 1'b0, "B: STAGES=3 still reset after edge 1");

    @(posedge clk); #0.05;
    chk(o_low2 === 1'b1, "B: STAGES=2 releases on edge 2");
    chk(o_low3 === 1'b0, "B: STAGES=3 still reset after edge 2");

    @(posedge clk); #0.05;
    chk(o_low3 === 1'b1, "B: STAGES=3 releases on edge 3");

    // ---- C. 释放过程中重断言 ------------------------------------------
    @(negedge clk);
    rst_n_async = 1'b0;
    #0.1;
    chk(o_low1 === 1'b0, "C: re-assert drops output without clock");
    chk(o_low2 === 1'b0, "C: re-assert drops output without clock");
    chk(o_low3 === 1'b0, "C: re-assert drops output without clock");

    // 重新释放：级数重新计数
    @(negedge clk);
    rst_n_async = 1'b1;
    @(posedge clk); #0.05;
    chk(o_low2 === 1'b0, "C: release restarts from stage 1");
    @(posedge clk); #0.05;
    chk(o_low2 === 1'b1, "C: restarted release reaches output on edge 2");

    // ---- D. scan 旁路 --------------------------------------------------
    // 先把高有效实例同步释放，才能区分旁路与同步路径
    @(negedge clk);
    rst_ah_async = 1'b0;
    repeat (2) @(posedge clk);
    #0.05;
    chk(o_high2 === 1'b0, "D: active-high released before scan test");

    // scan_mode=1 时输出直通 scan_rst_b（低有效）
    scan_mode  = 1'b1;
    scan_rst_b = 1'b0;
    #0.1;
    chk(o_low2 === 1'b0, "D: scan reset bypass asserts low output asynchronously");
    chk(o_low1 === 1'b0, "D: scan bypass on STAGES=1");
    chk(o_high2 === 1'b1, "D: scan bypass active-high polarity follows inverted pad");
    scan_rst_b = 1'b1;
    #0.1;
    chk(o_low2 === 1'b1, "D: scan reset release passes without clock");
    chk(o_high2 === 1'b0, "D: scan reset release active-high");

    // scan_mode=0 时 scan_rst_b 被忽略
    scan_mode  = 1'b0;
    scan_rst_b = 1'b0;
    #0.1;
    chk(o_low2 === 1'b1, "D: scan_rst_b ignored in functional mode");
    chk(o_noscan === 1'b1, "D: SCAN_BYPASS=0 ignores scan mode");

    // SCAN_BYPASS=0 实例不随扫描复位
    scan_mode  = 1'b1;
    scan_rst_b = 1'b0;
    #0.1;
    chk(o_noscan === 1'b1, "D: SCAN_BYPASS=0 stays synchronized");

    // ---- E. 高有效极性 ------------------------------------------------
    scan_mode    = 1'b0;
    scan_rst_b   = 1'b1;
    rst_n_async  = 1'b0;   // 低有效实例进复位（与高有效实例解耦）
    rst_ah_async = 1'b1;   // 高有效断言
    @(negedge clk);
    #0.1;
    chk(o_high2 === 1'b1, "E: active-high async assert");
    // 释放：两拍后输出 0
    @(negedge clk);
    rst_ah_async = 1'b0;
    @(posedge clk); #0.05;
    chk(o_high2 === 1'b1, "E: active-high still reset after edge 1");
    @(posedge clk); #0.05;
    chk(o_high2 === 1'b0, "E: active-high releases on edge 2");

    // 高有效重断言
    @(negedge clk);
    rst_ah_async = 1'b1;
    #0.1;
    chk(o_high2 === 1'b1, "E: active-high re-assert asynchronous");

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

  initial begin
    #20000;
    $display("TIMEOUT: simulation watchdog");
    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
