// tb_openpif_freelist.sv — FIFO freelist 单元 TB：分配/释放/耗尽/checkpoint 回滚/重建
//
// 采样约定：在 negedge 驱动输入并 #0.1 采组合输出（此刻仍是本拍更新前的状态），
// 再等到下一个 negedge 就是「经过一个 posedge 后」的状态。所有检查都显式对应其中之一。
`timescale 1ns/1ps
module tb_openpif_freelist;
  import openpif_params_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [CORE_WIDTH-1:0]              alloc_en, free_en;
  logic [CORE_WIDTH-1:0][8:0]         alloc_preg, free_preg;
  logic [8:0]              count;
  logic                    empty;
  logic [9:0]              head, tail;
  logic                    restore_en, rebuild_en, rebuild_busy, init_busy;
  logic [9:0]              restore_head;
  logic [287:0]            rebuild_free;

  openpif_freelist #(.DEPTH(288), .COUNT0(256)) dut (
      .clk_i (clk), .rst_n (rst_n),
      .alloc_en_i (alloc_en), .alloc_preg_o (alloc_preg),
      .free_en_i (free_en), .free_preg_i (free_preg),
      .count_o (count), .empty_o (empty), .head_o (head), .tail_o (tail),
      .restore_en_i (restore_en), .restore_head_i (restore_head),
      .rebuild_en_i (rebuild_en), .rebuild_free_i (rebuild_free),
      .rebuild_busy_o (rebuild_busy), .init_busy_o (init_busy)
  );

  task automatic clear_inputs();
    alloc_en = '0; free_en = '0; restore_en = 1'b0; rebuild_en = 1'b0; free_preg = '0;
    @(negedge clk);
  endtask

  int i;

  initial begin
    clear_inputs();
    restore_head = 10'd0; rebuild_free = '0;

    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
    chk(init_busy === 1'b1, "init busy after reset release");
    wait (init_busy === 1'b0);
    @(negedge clk);
    #0.1;

    // ---- 初始空闲集 {32..287} ----------------------------------------
    chk(count === 9'd256, "initial count = 256");
    chk(empty === 1'b0, "not empty at reset");
    chk(head === 10'd0 && tail === 10'd256, "initial head/tail 0/256");
    chk(alloc_preg[0] === 9'd32 && alloc_preg[5] === 9'd37, "head ids 32..37");

    alloc_en = 6'b111111;
    @(negedge clk); #0.1;
    chk(alloc_preg[0] === 9'd38, "next head after 6 pops");
    chk(count === 9'd250, "count after 6 alloc");
    chk(head === 10'd6, "head advanced by 6");
    alloc_en = '0;

    // ---- 释放后按 FIFO 顺序回到尾部 ----------------------------------
    @(negedge clk); free_en = 6'b000011; free_preg[0] = 9'd200; free_preg[1] = 9'd201;
    @(negedge clk); #0.1;
    chk(count === 9'd252, "count after 2 free");
    // T-D（I-598）：tail 用上一拍释放数的信用 ⇒ 释放晚一拍入 FIFO，tail 本拍不动
    free_en = '0;
    chk(tail === 10'd256, "tail holds one cycle (credit)");
    @(negedge clk); #0.1;
    chk(tail === 10'd258, "tail advanced by 2 (next cycle)");
    alloc_en = 6'b000001;
    @(negedge clk); #0.1;
    chk(count === 9'd251 && head === 10'd7, "allocation keeps FIFO head order");
    alloc_en = '0;

    // ---- 耗尽 --------------------------------------------------------
    i = 0;
    while (count > 9'd0) begin
      @(negedge clk); alloc_en = 6'b111111; #0.1;
      chk(alloc_preg[0] !== 9'bx, "alloc output defined while draining");
      @(negedge clk);
      i++;
      if (i > 200) begin chk(1'b0, "drain loop bounded"); break; end
    end
    alloc_en = '0;
    @(negedge clk); #0.1;
    chk(count === 9'd0, "freelist drained to 0");
    chk(empty === 1'b1, "empty asserted");

    // ---- 空表释放后可继续分配 ---------------------------------------
    @(negedge clk); free_en = 6'b000001; free_preg[0] = 9'd77;
    @(negedge clk); #0.1;
    chk(count === 9'd1, "one free refills");
    free_en = '0;
    alloc_en = 6'b000001;
    begin : hold_head
      automatic logic [9:0] h0 = head;
      @(negedge clk); #0.1;
      // T-D：刚释放的条目要到下一拍才写进阵列；本拍弹出被钳到已写入数（count_q=0）
      chk(count === 9'd1 && head === h0, "alloc blocked until free lands");
    end
    @(negedge clk); #0.1;
    chk(count === 9'd0, "single alloc after free");
    alloc_en = '0;

    // ---- 重建：free = ~0..31 -----------------------------------------
    @(negedge clk);
    rebuild_free = '1;
    rebuild_free[31:0] = '0;
    rebuild_en = 1'b1;
    @(negedge clk); #0.1;
    rebuild_en = 1'b0;
    chk(rebuild_busy === 1'b1, "rebuild busy");
    wait (rebuild_busy === 1'b0);
    @(negedge clk); #0.1;
    chk(count === 9'd256, "rebuild restores 256 free");
    chk(alloc_preg[0] === 9'd32 && alloc_preg[5] === 9'd37, "rebuild ids ascending from 32");

    // ---- checkpoint head 回滚：保留已发生的 free ---------------------
    alloc_en = 6'b111111;
    @(negedge clk); #0.1;
    chk(head === 10'd6 && count === 9'd250, "state before snapshot");
    alloc_en = '0;
    restore_head = head;                       // 快照 head = 6
    @(negedge clk); free_en = 6'b000011; free_preg[0] = 9'd60; free_preg[1] = 9'd61;
    @(negedge clk); #0.1;
    free_en = '0;
    chk(count === 9'd252, "count after 2 free (post-snapshot)");
    alloc_en = 6'b000011;
    @(negedge clk); #0.1;
    chk(count === 9'd250 && head === 10'd8, "2 pops after snapshot");
    alloc_en = '0;
    @(negedge clk); restore_en = 1'b1;
    @(negedge clk); #0.1;
    restore_en = 1'b0;
    chk(head === 10'd6, "head rolled back to snapshot");
    chk(count === 9'd252, "count = tail - head_snap (frees kept, pops returned)");
    chk(alloc_preg[0] === 9'd38 && alloc_preg[1] === 9'd39, "rolled back ids at head");
    alloc_en = 6'b000011;
    #0.1;
    chk(alloc_preg[0] === 9'd38 && alloc_preg[1] === 9'd39, "rolled back ids reallocated");
    @(negedge clk); #0.1;
    chk(count === 9'd250 && head === 10'd8, "count/head after re-allocation");
    alloc_en = '0;

    @(negedge clk);
    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS");
    else             $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #400000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
