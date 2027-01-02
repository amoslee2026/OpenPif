// tb_l2_bus_fifo.sv — 异步 FIFO 单元 TB（gray 指针 + 两级同步）
`timescale 1ns/1ps

module tb_l2_bus_fifo;

  logic clk = 1'b0;
  logic sys_clk = 1'b0;
  logic rst_n = 1'b0;

  logic        wr_valid, full;
  logic [15:0] wr_data;
  logic        empty, rd_ready;
  logic [15:0] rd_data;

  int pass = 0;
  int fail = 0;

  openpif_bus_async_fifo #(.WIDTH(16), .DEPTH(8)) u_fifo (
      .wr_clk_i(clk), .wr_rst_n_i(rst_n),
      .wr_valid_i(wr_valid), .full_o(full), .wr_data_i(wr_data),
      .rd_clk_i(sys_clk), .rd_rst_n_i(rst_n),
      .empty_o(empty), .rd_data_o(rd_data), .rd_ready_i(rd_ready)
  );

  always #0.333 clk = ~clk;
  always #0.666 sys_clk = ~sys_clk;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  initial begin
    wr_valid = 1'b0; wr_data = '0; rd_ready = 1'b0;
    repeat (6) @(negedge clk);
    rst_n = 1'b1;
    repeat (4) @(negedge clk);

    // 1) 写入 8 项 → full
    for (int i = 0; i < 8; i++) begin
      @(negedge clk);
      wr_valid = 1'b1;
      wr_data  = 16'h1000 + 16'(i);
    end
    @(negedge clk);
    wr_valid = 1'b0;
    repeat (4) @(negedge sys_clk);
    chk(full === 1'b1, "full after 8 writes");
    chk(empty === 1'b0, "not empty after writes");

    // 2) 读出 8 项（顺序一致）
    for (int i = 0; i < 8; i++) begin
      rd_ready = 1'b0;
      repeat (3) @(negedge sys_clk);
      chk(empty === 1'b0, $sformatf("data available %0d", i));
      chk(rd_data == (16'h1000 + 16'(i)),
          $sformatf("rd data %0d = %h", i, rd_data));
      rd_ready = 1'b1;
      @(negedge sys_clk);
    end
    rd_ready = 1'b0;
    repeat (4) @(negedge sys_clk);
    chk(empty === 1'b1, "empty after drain");
    repeat (4) @(negedge clk);
    chk(full === 1'b0, "not full after drain");

    // 3) 背压：满时不丢数据
    for (int i = 0; i < 8; i++) begin
      @(negedge clk);
      wr_valid = 1'b1;
      wr_data  = 16'h2000 + 16'(i);
    end
    @(negedge clk);
    chk(full === 1'b1, "full again");
    for (int i = 0; i < 8; i++) begin
      rd_ready = 1'b0;
      repeat (2) @(negedge sys_clk);
      chk(empty === 1'b0, $sformatf("bp available %0d", i));
      chk(rd_data == (16'h2000 + 16'(i)),
          $sformatf("backpressure data %0d", i));
      rd_ready = 1'b1;
      @(negedge sys_clk);
    end
    rd_ready  = 1'b0;
    wr_valid = 1'b0;

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
