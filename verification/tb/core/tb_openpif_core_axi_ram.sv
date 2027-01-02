// tb_openpif_core_axi_ram.sv — AXI4 从端内存模型的定向单元 TB
//
// 覆盖（真核接上以后最先踩到的路径）：
//   1) 单拍 16B 读 + AR→首拍 R 的注入延迟（latency = 0/1/3，差值必须精确）；
//   2) 4 拍 INCR 突发读（ARLEN=3、ARSIZE=4）的地址推进与 RLAST；
//   3) 窄传输读（ARSIZE=2，4 字节）的 lane 位置（地址对应的字节通道）；
//   4) 带 WSTRB 的写：只改被选中的字节，回读校验；
//   5) tohost 写监视：8 字节合并值 + 末拍后一拍的 `tohost_we` 脉冲；
//   6) UART 写监视（0x1000_0000，单字节）；
//   7) DRAM 之外访问的 `err_o` 脉冲。
//
// 直接运行:
//   [cmd] --binary --timing -Wno-fatal --top-module tb_openpif_core_axi_ram \
//       -Mdir /tmp/axiram_tb verification/tb/core/tb_openpif_core_axi_ram.sv \
//       verification/tb/core/openpif_core_axi_ram.sv && /tmp/axiram_tb/Vtb_openpif_core_axi_ram
// 期望输出: "TB tb_openpif_core_axi_ram: PASS n, FAIL 0"
`timescale 1ns/1ps
module tb_openpif_core_axi_ram;

  localparam int unsigned MEM_BYTES = 64 * 1024;
  localparam logic [63:0] BASE   = 64'h0000_0000_8000_0000;
  localparam logic [63:0] TOHOST = 64'h0000_0000_8000_1000;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [15:0]  latency = 16'd1;
  logic [63:0]  tohost_addr = TOHOST;

  logic [3:0]   arid = '0;
  logic [63:0]  araddr = '0;
  logic [7:0]   arlen = '0;
  logic [2:0]   arsize = '0;
  logic [1:0]   arburst = '0;
  logic         arvalid = 1'b0;
  logic         arready;
  logic [3:0]   rid;
  logic [127:0] rdata;
  logic [1:0]   rresp;
  logic         rlast;
  logic         rvalid;
  logic         rready = 1'b0;

  logic [3:0]   awid = '0;
  logic [63:0]  awaddr = '0;
  logic [7:0]   awlen = '0;
  logic [2:0]   awsize = '0;
  logic [1:0]   awburst = '0;
  logic         awvalid = 1'b0;
  logic         awready;
  logic [127:0] wdata = '0;
  logic [15:0]  wstrb = '0;
  logic         wlast = 1'b0;
  logic         wvalid = 1'b0;
  logic         wready;
  logic [3:0]   bid;
  logic [1:0]   bresp;
  logic         bvalid;
  logic         bready = 1'b0;

  logic         tohost_we;
  logic [63:0]  tohost_data;
  logic         uart_we;
  logic [7:0]   uart_data;
  logic         err_o;

  logic         pre_we = 1'b0;
  logic [63:0]  pre_addr = '0;
  logic [63:0]  pre_data = '0;
  logic [31:0]  peek_idx = '0;
  logic [63:0]  peek_data;

  openpif_core_axi_ram #(
      .BASE     (BASE),
      .MEM_BYTES(MEM_BYTES)
  ) dut (
      .clk_i         (clk),
      .rst_n         (rst_n),
      .latency_i     (latency),
      .tohost_addr_i (tohost_addr),
      .s_arid        (arid),
      .s_araddr      (araddr),
      .s_arlen       (arlen),
      .s_arsize      (arsize),
      .s_arburst     (arburst),
      .s_arvalid     (arvalid),
      .s_arready     (arready),
      .s_rid         (rid),
      .s_rdata       (rdata),
      .s_rresp       (rresp),
      .s_rlast       (rlast),
      .s_rvalid      (rvalid),
      .s_rready      (rready),
      .s_awid        (awid),
      .s_awaddr      (awaddr),
      .s_awlen       (awlen),
      .s_awsize      (awsize),
      .s_awburst     (awburst),
      .s_awvalid     (awvalid),
      .s_awready     (awready),
      .s_wdata       (wdata),
      .s_wstrb       (wstrb),
      .s_wlast       (wlast),
      .s_wvalid      (wvalid),
      .s_wready      (wready),
      .s_bid         (bid),
      .s_bresp       (bresp),
      .s_bvalid      (bvalid),
      .s_bready      (bready),
      .tohost_we     (tohost_we),
      .tohost_data   (tohost_data),
      .uart_we       (uart_we),
      .uart_data     (uart_data),
      .err_o         (err_o),
      .pre_we        (pre_we),
      .pre_addr      (pre_addr),
      .pre_data      (pre_data),
      .peek_idx      (peek_idx),
      .peek_data     (peek_data)
  );

  // ---------------------------------------------------------------------------
  // 事务级辅助
  // ---------------------------------------------------------------------------
  longint unsigned cyc = 0;      // posedge 计数
  always_ff @(posedge clk) if (rst_n) cyc <= cyc + 1;

  task automatic preload(input logic [63:0] a, input logic [63:0] d);
    @(negedge clk);
    pre_we <= 1'b1; pre_addr <= a; pre_data <= d;
    @(negedge clk);
    pre_we <= 1'b0;
  endtask

  // 单拍 16B 读；返回数据与「AR 握手 → 首拍 R」的边沿差（= latency + 1）
  logic [127:0] rd_data;
  int           rd_diff;
  task automatic bus_read(input logic [63:0] a, input logic [2:0] size);
    longint unsigned c0;
    rd_data = 128'd0;
    rd_diff = -1;
    @(negedge clk);
    araddr <= a; arlen <= 8'd0; arsize <= size; arburst <= 2'b01; arvalid <= 1'b1;
    @(posedge clk);
    while (!arready) @(posedge clk);
    c0 = cyc;                                   // 本拍 AR 已握手
    @(negedge clk);
    arvalid <= 1'b0;
    rready  <= 1'b1;
    @(posedge clk);
    while (!rvalid) @(posedge clk);
    rd_diff = int'(cyc - c0);
    rd_data = rdata;
    @(negedge clk);
    rready <= 1'b0;
  endtask

  // 多拍 INCR 突发读（每拍 16B）
  logic [127:0] burst_data [0:7];
  int           burst_n;
  task automatic bus_burst_read(input logic [63:0] a, input logic [7:0] len);
    burst_n = 0;
    @(negedge clk);
    araddr <= a; arlen <= len; arsize <= 3'd4; arburst <= 2'b01; arvalid <= 1'b1;
    @(posedge clk);
    while (!arready) @(posedge clk);
    @(negedge clk);
    arvalid <= 1'b0;
    rready  <= 1'b1;
    for (int i = 0; i <= int'(len); i++) begin
      @(posedge clk);
      while (!rvalid) @(posedge clk);
      burst_data[i] = rdata;
      burst_n = i + 1;
      if (rlast && i != int'(len)) chk(1'b0, "RLAST 提前");
      @(negedge clk);
    end
    @(negedge clk);
    rready <= 1'b0;
  endtask

  // 单拍写（AW + W 同拍发起，等两个通道都握手）
  task automatic bus_write(input logic [63:0] a, input logic [127:0] d, input logic [15:0] s);
    bit aw_done, w_done;
    aw_done = 1'b0; w_done = 1'b0;
    @(negedge clk);
    awaddr <= a; awlen <= 8'd0; awsize <= 3'd4; awburst <= 2'b01; awvalid <= 1'b1;
    wdata <= d; wstrb <= s; wlast <= 1'b1; wvalid <= 1'b1;
    while (!(aw_done && w_done)) begin
      @(posedge clk);
      if (awvalid && awready) aw_done = 1'b1;
      if (wvalid && wready)  w_done  = 1'b1;
    end
    @(negedge clk);
    awvalid <= 1'b0; wvalid <= 1'b0;
    bready <= 1'b1;
    @(posedge clk);
    while (!bvalid) @(posedge clk);
    @(negedge clk);
    bready <= 1'b0;
  endtask

  // ---------------------------------------------------------------------------
  // 测试序列
  // ---------------------------------------------------------------------------
  logic [63:0] expect_word [0:15];
  int          th_pulse;
  int          hits;            // MMIO 脉冲计数（各用例前清零）

  initial begin
    // tohost_we 脉冲计数（在专用块里统计会被 #0 竞争影响，这里用轮询任务）
    th_pulse = 0;

    // ---- 预装 16 个字 ------------------------------------------------------
    for (int i = 0; i < 16; i++) begin
      expect_word[i] = 64'h1111_2222_3333_0000 + 64'(i);
      preload(BASE + 64'(8 * i), expect_word[i]);
    end
    for (int i = 0; i < 8; i++) preload(BASE + 64'h40 + 64'(8 * i), 64'h2222_0000_0000_0000 + 64'(i));

    @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // ---- 1) 延迟语义 ------------------------------------------------------
    latency = 16'd0;
    bus_read(BASE, 3'd4);
    chk(rd_data == {expect_word[1], expect_word[0]}, "latency0 读数据");
    chk(rd_diff == 1, "latency0 AR→R 边沿差=1");

    latency = 16'd1;
    bus_read(BASE, 3'd4);
    chk(rd_data == {expect_word[1], expect_word[0]}, "latency1 读数据");
    chk(rd_diff == 2, "latency1 AR→R 边沿差=2");

    latency = 16'd3;
    bus_read(BASE, 3'd4);
    chk(rd_diff == 4, "latency3 AR→R 边沿差=4");

    // ---- 2) 4 拍 INCR 突发 ------------------------------------------------
    latency = 16'd1;
    bus_burst_read(BASE + 64'h40, 8'd3);
    chk(burst_n == 4, "突发读拍数=4");
    for (int i = 0; i < 4; i++) begin
      logic [63:0] lo, hi;
      lo = 64'h2222_0000_0000_0000 + 64'(2 * i);
      hi = 64'h2222_0000_0000_0000 + 64'(2 * i + 1);
      chk(burst_data[i] == {hi, lo}, $sformatf("突发第 %0d 拍数据", i));
    end

    // ---- 3) 窄传输读（ARSIZE=2，地址 0x..008 → lane 8..11）----------------
    bus_read(BASE + 64'h8, 3'd2);
    chk(rd_data[95:64] == expect_word[1][31:0], "窄传输 lane 位置");

    // ---- 4) WSTRB 写 + 回读 ----------------------------------------------
    bus_write(BASE + 64'h100, {64'h0, 64'hdead_beef_cafe_babe}, 16'h00FF);
    bus_read(BASE + 64'h100, 3'd4);
    chk(rd_data[63:0] == 64'hdead_beef_cafe_babe, "写数据落盘");
    chk(rd_data[127:64] == 64'h0, "未选字节未被改写");

    // ---- 5) tohost 写监视 -------------------------------------------------
    // tohost 脉冲在 WLAST 的下一拍；先把 B 等完，再轮询 tohost_we
    fork
      bus_write(TOHOST, {64'h0, 64'h1122_3344_5566_7788}, 16'h00FF);
      begin
        th_pulse = 0;
        repeat (40) begin
          @(posedge clk);
          if (tohost_we) begin
            th_pulse++;
            chk(tohost_data == 64'h1122_3344_5566_7788, "tohost 合并值");
          end
        end
      end
    join
    chk(th_pulse == 1, "tohost_we 恰好一个脉冲");

    // ---- 6) UART 写 -------------------------------------------------------
    fork
      bus_write(64'h0000_0000_1000_0000, {120'h0, 8'h41}, 16'h0001);
      begin
        hits = 0;
        repeat (20) begin
          @(posedge clk);
          if (uart_we) begin
            hits++;
            chk(uart_data == 8'h41, "UART 数据");
          end
        end
        chk(hits == 1, "uart_we 恰好一个脉冲");
      end
    join

    // ---- 7) 越界访问 err_o ------------------------------------------------
    fork
      bus_read(64'h0000_0000_9000_0000, 3'd4);
      begin
        hits = 0;
        repeat (12) begin
          @(posedge clk);
          if (err_o) hits++;
        end
        chk(hits >= 1, "越界读 err_o 脉冲");
      end
    join

    // ---- 8) 窥视口与预装一致 ---------------------------------------------
    peek_idx = 32'd0;
    #1;
    chk(peek_data == expect_word[0], "peek 口读回预装字");

    #20;
    $display("TB tb_openpif_core_axi_ram: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(0, "axi_ram TB failed");
    $finish;
  end

endmodule
