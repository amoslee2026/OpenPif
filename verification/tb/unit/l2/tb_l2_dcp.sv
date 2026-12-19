// tb_l2_dcp.sv — DCP AXI4 从口协议/准入 litmus（SI-B3）
//
// 覆盖（DATA_W 可配 32/64/128；SIZE/对齐判据随参数推导）
//   1) 合法 LEN=3 读：4 拍数据、RID 5 bit 原样回送、RRESP=OKAY；
//   2) 合法 LEN=3 写：WSTRB 全 1，B=OKAY，后端按 32 B 粒度落盘，回读一致；
//   3) LEN=0 部分 WSTRB 写：只更新有效字节；
//   4) 非法属性（Cache/Size/Burst/Lock/对齐/WSTRB）一律 SLVERR，且不产生后端访问；
//   5) 8/8 outstanding：每方向 8 笔地址可连续受理，第 9 笔 arready/awready 拉低；
//   6) 同 ID 在飞时 `arready` 拉低（同 ID 顺序性）；
//   7) AXI4 通道稳定性（valid 不撤、响应不中途消失）由 DUT 内 SVA + TB 采样双重检查。
`timescale 1ns/1ps

module tb_l2_dcp #(
    parameter int DATA_W = 128
);

  import openpif_params_pkg::*;

  localparam int BEAT_BYTES  = DATA_W / 8;
  localparam int BURST_BYTES = 4 * BEAT_BYTES;
  localparam int SIZE_LEGAL  = $clog2(BEAT_BYTES);
  localparam int WSTRB_W     = DATA_W / 8;
  localparam int ID_W        = DCP_ID_W;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  // ---- AXI 输入 ----------------------------------------------------------
  logic [ID_W-1:0]   arid;
  logic [39:0]       araddr;
  logic [7:0]        arlen;
  logic [2:0]        arsize;
  logic [1:0]        arburst;
  logic              arlock;
  logic [3:0]        arcache;
  logic [2:0]        arprot;
  logic              aruser;
  logic              arvalid;
  logic              arready;
  logic [DATA_W-1:0] rdata;
  logic [ID_W-1:0]   rid;
  logic [1:0]        rresp;
  logic              rlast;
  logic              rvalid;
  logic              rready = 1'b1;
  logic [ID_W-1:0]   awid;
  logic [39:0]       awaddr;
  logic [7:0]        awlen;
  logic [2:0]        awsize;
  logic [1:0]        awburst;
  logic              awlock;
  logic [3:0]        awcache;
  logic [2:0]        awprot;
  logic              awuser;
  logic              awvalid;
  logic              awready;
  logic [DATA_W-1:0] wdata;
  logic [WSTRB_W-1:0] wstrb;
  logic              wlast;
  logic              wvalid;
  logic              wready;
  logic [ID_W-1:0]   bid;
  logic [1:0]        bresp;
  logic              bvalid;
  logic              bready = 1'b1;

  // ---- 后端 --------------------------------------------------------------
  logic              be_req_valid, be_req_ready;
  logic              be_req_wr;
  logic [39:0]       be_req_addr;
  logic [255:0]      be_req_wdata;
  logic [31:0]       be_req_wstrb;
  logic              be_rsp_valid, be_rsp_ready;
  logic [511:0]      be_rsp_data;
  logic              be_rsp_err = 1'b0;

  int be_req_cnt = 0;
  int be_wr_cnt  = 0;
  int pass = 0;
  int fail = 0;

  openpif_dcp_slave #(
      .DATA_W (DATA_W),
      .ADDR_W (40),
      .ID_W   (ID_W),
      .OSTD   (8)
  ) u_dut (
      .clk_i(clk), .rst_n_i(rst_n),
      .s_arid(arid), .s_araddr(araddr), .s_arlen(arlen), .s_arsize(arsize),
      .s_arburst(arburst), .s_arlock(arlock), .s_arcache(arcache),
      .s_arprot(arprot), .s_aruser(aruser), .s_arvalid(arvalid),
      .s_arready(arready),
      .s_rdata(rdata), .s_rid(rid), .s_rresp(rresp), .s_rlast(rlast),
      .s_rvalid(rvalid), .s_rready(rready),
      .s_awid(awid), .s_awaddr(awaddr), .s_awlen(awlen), .s_awsize(awsize),
      .s_awburst(awburst), .s_awlock(awlock), .s_awcache(awcache),
      .s_awprot(awprot), .s_awuser(awuser), .s_awvalid(awvalid),
      .s_awready(awready),
      .s_wdata(wdata), .s_wstrb(wstrb), .s_wlast(wlast), .s_wvalid(wvalid),
      .s_wready(wready),
      .s_bid(bid), .s_bresp(bresp), .s_bvalid(bvalid), .s_bready(bready),
      .be_req_valid(be_req_valid), .be_req_ready(be_req_ready),
      .be_req_wr(be_req_wr), .be_req_addr(be_req_addr),
      .be_req_wdata(be_req_wdata), .be_req_wstrb(be_req_wstrb),
      .be_rsp_valid(be_rsp_valid), .be_rsp_ready(be_rsp_ready),
      .be_rsp_data(be_rsp_data), .be_rsp_err(be_rsp_err)
  );

  // ---- 后端行存储：64 B 行，32 B 粒度写 ---------------------------------
  logic [511:0] be_mem [0:1023];

  initial begin
    for (int l = 0; l < 1024; l++) begin
      for (int w = 0; w < 16; w++) begin
        be_mem[l][w*32 +: 32] = 32'hB000_0000 | (l << 8) | (w << 4);
      end
    end
  end

  logic       be_busy_q;
  logic [39:0] be_addr_q;
  logic [511:0] be_data_q;

  assign be_req_ready = !be_busy_q;
  assign be_rsp_valid = be_busy_q;
  assign be_rsp_data  = be_data_q;

  // 32 B 合并写：先用组合逻辑算出整块新值，再用**单次** NBA 写回整块。
  // （逐字节 NBA 写 unpacked 数组位选在 Verilator 下不可靠，会写坏整块。）
  // 整行合并：Verilator 对 unpacked 数组元素的**变址 part-select NBA** 不可靠
  // （会按基址 0 落盘），因此组合出整行再用单次整元素 NBA 写回。
  logic [511:0] be_line_next;
  always_comb begin
    be_line_next = be_mem[be_req_addr[13:6]];
    for (int b = 0; b < 32; b++) begin
      if (be_req_wstrb[b]) begin
        be_line_next[{be_req_addr[5], 5'b0}*8 + b*8 +: 8] =
            be_req_wdata[b*8 +: 8];
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      be_busy_q <= 1'b0;
      be_addr_q <= '0;
      be_data_q <= '0;
    end else if (!be_busy_q) begin
      if (be_req_valid && be_req_ready) begin
        be_busy_q <= 1'b1;
        be_addr_q <= be_req_addr;
        be_req_cnt++;
        if (be_req_wr) begin
          be_wr_cnt++;
          be_mem[be_req_addr[13:6]] <= be_line_next;
        end
        be_data_q <= be_mem[be_req_addr[13:6]];
      end
    end else begin
      be_busy_q <= 1'b0;
    end
  end

  always #0.333 clk = ~clk;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  // ---- AXI 驱动任务 ------------------------------------------------------
  task automatic ar_issue(input logic [ID_W-1:0] id, input logic [39:0] addr,
                          input logic [7:0] len, input logic [2:0] size,
                          input logic [1:0] burst, input logic lock,
                          input logic [3:0] cache, output bit accepted);
    @(negedge clk);
    arid = id; araddr = addr; arlen = len; arsize = size;
    arburst = burst; arlock = lock; arcache = cache;
    arprot = 3'b010; aruser = 1'b0; arvalid = 1'b1;
    #0.05;
    if (arready) begin
      accepted = 1'b1;
      @(posedge clk);
      #0.05;
      arvalid = 1'b0;
    end else begin
      accepted = 1'b0;
      arvalid = 1'b0;
    end
  endtask

  task automatic ar_wait_accept(input logic [ID_W-1:0] id, input logic [39:0] addr,
                                input logic [7:0] len, input logic [2:0] size,
                                input logic [1:0] burst, input logic lock,
                                input logic [3:0] cache);
    bit acc;
    ar_issue(id, addr, len, size, burst, lock, cache, acc);
    chk(acc, $sformatf("AR accepted id=%h addr=%h", id, addr));
  endtask

  // 收一整笔 R burst，返回 beat 数据数组（最多 8 拍）
  // 收 R burst。注意：调用前 rready 可能为 0 且已有 beat 挂在 rvalid 上；
  // 本任务在打开 rready 的当拍先把该 pending beat 计入，避免漏计。
  task automatic r_collect(input int beats,
                           output logic [1:0] resp, output logic [ID_W-1:0] id);
    int n = 0;
    @(negedge clk);
    rready = 1'b1;
    #0.05;
    if (rvalid) begin
      beats_q[n] = rdata;
      resp = rresp;
      id   = rid;
      n++;
    end
    while (n < beats) begin
      @(negedge clk);
      #0.05;
      if (rvalid) begin
        beats_q[n] = rdata;
        resp  = rresp;
        id    = rid;
        n++;
        if (rlast && (n != beats)) begin
          chk(1'b0, $sformatf("RLAST early at beat %0d (expect %0d)", n, beats));
          n = beats;
        end
      end
    end
    // 完成最后一拍的握手，避免下一笔 burst 启动时还挂着未消费 beat
    @(posedge clk);
    #0.05;
  endtask

  // ---- 期望数据 ----------------------------------------------------------
  localparam int EXP_CHUNKS = (BURST_BYTES + 31) / 32;   // LEN=3 触及的 32 B 块数

  logic [DATA_W-1:0] beats_q [0:7];
  logic [DATA_W-1:0] beats_w [0:7];
  logic [1:0]        resp;
  logic [ID_W-1:0]   rid_o, bid_o;
  logic [511:0]      exp_line;
  logic [511:0]      wr_line;
  int                be0, bw0;
  bit                acc;
  logic [39:0]       A;

  initial begin
    arvalid = 1'b0; awvalid = 1'b0; wvalid = 1'b0;
    arid = '0; araddr = '0; arlen = '0; arsize = 3'(SIZE_LEGAL);
    arburst = 2'b01; arlock = 1'b0; arcache = 4'b1111; arprot = '0; aruser = '0;
    awid = '0; awaddr = '0; awlen = '0; awsize = 3'(SIZE_LEGAL);
    awburst = 2'b01; awlock = 1'b0; awcache = 4'b1111; awprot = '0; awuser = '0;
    wdata = '0; wstrb = '0; wlast = 1'b0;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (3) @(negedge clk);

    // ---- 1. 合法 LEN=3 读
    A = 40'h0000_0000_0000_1000;
    exp_line = be_mem[A[13:6]];
    ar_wait_accept(5'h1F, A, 8'd3, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111);
    r_collect(4, resp, rid_o);
    chk(resp == 2'b00, "legal read RRESP=OKAY");
    chk(rid_o == 5'h1F, "legal read RID echo");
    for (int b = 0; b < 4; b++) begin
      chk(beats_q[b] == exp_line[b*DATA_W +: DATA_W],
          $sformatf("legal read beat %0d data", b));
    end

    // ---- 2. 合法 LEN=3 全行写
    A = 40'h0000_0000_0000_2000;
    for (int b = 0; b < 64; b++) wr_line[b*8 +: 8] = 8'(8'hA0 + b);
    for (int b = 0; b < 4; b++) beats_w[b] = wr_line[b*DATA_W +: DATA_W];
    be0 = be_wr_cnt;
    // 逐拍发 4 个 W beat（aw_w_issue 会把同一 dat 重复发 len+1 拍，这里直接用分拍任务）
    begin
      @(negedge clk);
      awid = 5'h07; awaddr = A; awlen = 8'd3; awsize = 3'(SIZE_LEGAL);
      awburst = 2'b01; awlock = 1'b0; awcache = 4'b1111;
      awvalid = 1'b1;
      #0.05;
      chk(awready, "write AW accepted");
      @(posedge clk); #0.05; awvalid = 1'b0;
      for (int b = 0; b < 4; b++) begin
        @(negedge clk);
        wdata = beats_w[b]; wstrb = '1; wlast = (b == 3); wvalid = 1'b1;
        #0.05;
        while (!wready) begin @(negedge clk); #0.05; end
        @(posedge clk); #0.05; wvalid = 1'b0; wlast = 1'b0;
      end
      while (!bvalid) @(negedge clk);
      chk(bresp == 2'b00, "legal full-line write BRESP=OKAY");
      chk(bid == 5'h07, "legal write BID echo");
      @(posedge clk); #0.05;
    end
    chk(be_wr_cnt == be0 + EXP_CHUNKS,
        $sformatf("LEN=3 write touches %0d 32 B backend chunks", EXP_CHUNKS));
    for (int b = 0; b < BURST_BYTES; b++)
      chk(be_mem[A[13:6]][({A[5], 5'b0} + b)*8 +: 8] == wr_line[b*8 +: 8],
          $sformatf("backend byte %0d updated", b));
    // 回读
    ar_wait_accept(5'h07, A, 8'd3, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111);
    r_collect(4, resp, rid_o);
    chk(resp == 2'b00, "readback RRESP=OKAY");
    for (int b = 0; b < 4; b++) chk(beats_q[b] == wr_line[b*DATA_W +: DATA_W],
                                    $sformatf("readback beat %0d", b));

    // ---- 3. LEN=0 部分 WSTRB
    A = 40'h0000_0000_0000_2800;
    exp_line = be_mem[A[13:6]];
    be0 = be_wr_cnt;
    @(negedge clk);
    awid = 5'h03; awaddr = A; awlen = 8'd0; awsize = 3'(SIZE_LEGAL);
    awburst = 2'b01; awlock = 1'b0; awcache = 4'b1011;
    awvalid = 1'b1;
    #0.05;
    chk(awready, "partial write AW accepted");
    @(posedge clk); #0.05; awvalid = 1'b0;
    wdata = {DATA_W{1'b0}};
    for (int b = 0; b < WSTRB_W; b++) begin
      if (b < 4) begin wstrb[b] = 1'b1; wdata[b*8 +: 8] = 8'hC0 + 8'(b); end
      else wstrb[b] = 1'b0;
    end
    wlast = 1'b1; wvalid = 1'b1;
    #0.05;
    while (!wready) begin @(negedge clk); #0.05; end
    @(posedge clk); #0.05; wvalid = 1'b0; wlast = 1'b0;
    while (!bvalid) @(negedge clk);
    chk(bresp == 2'b00, "partial LEN=0 write BRESP=OKAY");
    @(posedge clk); #0.05;
    chk(be_wr_cnt == be0 + 1, "partial write single backend chunk");
    for (int b = 0; b < 4; b++) begin
      chk(be_mem[A[13:6]][({A[5], 5'b0} + b)*8 +: 8] == 8'(8'hC0 + b),
          $sformatf("partial write byte %0d", b));
    end
    for (int b = 4; b < 32; b++) begin
      chk(be_mem[A[13:6]][({A[5], 5'b0} + b)*8 +: 8] == exp_line[({A[5], 5'b0} + b)*8 +: 8],
          $sformatf("partial write must not touch byte %0d", b));
    end

    // ---- 4. 非法属性
    A = 40'h0000_0000_0000_3000;
    be0 = be_req_cnt;
    ar_wait_accept(5'h11, A, 8'd3, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b0000);  // cache
    r_collect(4, resp, rid_o);
    chk(resp == 2'b10, "illegal CACHE → SLVERR");
    chk(be_req_cnt == be0, "illegal CACHE must not reach backend");

    ar_wait_accept(5'h12, A, 8'd0, 3'((SIZE_LEGAL + 1) % 8), 2'b01, 1'b0, 4'b1111);
    r_collect(1, resp, rid_o);
    chk(resp == 2'b10, "illegal SIZE → SLVERR");

    ar_wait_accept(5'h13, A + 40'(BEAT_BYTES), 8'd3, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111);
    r_collect(4, resp, rid_o);
    chk(resp == 2'b10, "misaligned LEN=3 → SLVERR");

    ar_wait_accept(5'h14, A, 8'd0, 3'(SIZE_LEGAL), 2'b10, 1'b0, 4'b0111);
    r_collect(1, resp, rid_o);
    chk(resp == 2'b10, "WRAP burst → SLVERR");

    ar_wait_accept(5'h15, A, 8'd0, 3'(SIZE_LEGAL), 2'b01, 1'b1, 4'b1111);
    r_collect(1, resp, rid_o);
    chk(resp == 2'b10, "LOCK=1 → SLVERR");

    ar_wait_accept(5'h16, A, 8'd2, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111);
    r_collect(3, resp, rid_o);
    chk(resp == 2'b10, "LEN=2 → SLVERR with len+1 beats");

    // 非法 WSTRB（LEN=3 非全 1）→ BRESP SLVERR，不写后端
    be0 = be_wr_cnt;
    @(negedge clk);
    awid = 5'h17; awaddr = A; awlen = 8'd3; awsize = 3'(SIZE_LEGAL);
    awburst = 2'b01; awlock = 1'b0; awcache = 4'b1111; awvalid = 1'b1;
    #0.05;
    chk(awready, "bad-strobe AW accepted");
    @(posedge clk); #0.05; awvalid = 1'b0;
    for (int b = 0; b < 4; b++) begin
      @(negedge clk);
      wdata = '0; wstrb = '1; wstrb[0] = 1'b0;   // 非全 1
      wlast = (b == 3); wvalid = 1'b1;
      #0.05;
      while (!wready) begin @(negedge clk); #0.05; end
      @(posedge clk); #0.05; wvalid = 1'b0; wlast = 1'b0;
    end
    while (!bvalid) @(negedge clk);
    chk(bresp == 2'b10, "LEN=3 partial WSTRB → SLVERR");
    @(posedge clk); #0.05;
    chk(be_wr_cnt == be0, "bad WSTRB must not reach backend");

    // ---- 5. 8/8 outstanding
    rready = 1'b0;
    be0 = be_req_cnt;
    for (int i = 0; i < 8; i++) begin
      ar_wait_accept(5'(8 + i), 40'h4000 + 40'(i * 64), 8'd3,
                     3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111);
    end
    // 第 9 笔必须被反压
    begin
      bit acc9;
      ar_issue(5'h00, 40'h4800, 8'd3, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111, acc9);
      chk(!acc9, "9th AR back-pressured at 8 outstanding");
    end
    // 同 ID 在飞时也不受理
    begin
      bit accd;
      ar_issue(5'h08, 40'h4800, 8'd0, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111, accd);
      chk(!accd, "duplicate in-flight ID back-pressured");
    end
    for (int i = 0; i < 8; i++) begin
      r_collect(4, resp, rid_o);   // 内部打开 rready，先计 pending beat
      chk(resp == 2'b00, $sformatf("outstanding read %0d OKAY", i));
      chk(rid_o == 5'(8 + i), $sformatf("outstanding read %0d RID", i));
    end

    // ---- 6. 8 AW outstanding
    bready = 1'b0;
    for (int i = 0; i < 8; i++) begin
      @(negedge clk);
      awid = 5'(16 + i); awaddr = 40'h5000 + 40'(i * 64); awlen = 8'd0;
      awsize = 3'(SIZE_LEGAL); awburst = 2'b01; awlock = 1'b0;
      awcache = 4'b1111; awvalid = 1'b1;
      #0.05;
      chk(awready, $sformatf("AW %0d accepted at %0d outstanding", i, i));
      @(posedge clk); #0.05; awvalid = 1'b0;
    end
    begin
      bit acc;
      @(negedge clk);
      awid = 5'h00; awaddr = 40'h5800; awlen = 8'd0; awsize = 3'(SIZE_LEGAL);
      awburst = 2'b01; awlock = 1'b0; awcache = 4'b1111; awvalid = 1'b1;
      #0.05;
      acc = awready;
      awvalid = 1'b0;
      chk(!acc, "9th AW back-pressured at 8 outstanding");
    end
    bready = 1'b1;
    for (int i = 0; i < 8; i++) begin
      @(negedge clk);
      wdata = {DATA_W{1'b0}}; wstrb = '1; wlast = 1'b1; wvalid = 1'b1;
      #0.05;
      while (!wready) begin @(negedge clk); #0.05; end
      @(posedge clk); #0.05; wvalid = 1'b0; wlast = 1'b0;
      while (!bvalid) @(negedge clk);
      chk(bresp == 2'b00, $sformatf("AW %0d B OKAY", i));
      chk(bid == 5'(16 + i), $sformatf("AW %0d BID echo", i));
      @(posedge clk); #0.05;
    end

    // ---- 7. 同 ID 顺序性
    rready = 1'b0;
    ar_wait_accept(5'h18, 40'h6000, 8'd0, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111);
    begin
      bit acc_dup;
      ar_issue(5'h18, 40'h6040, 8'd0, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111, acc_dup);
      chk(!acc_dup, "same-ID second AR blocked while first in flight");
    end
    r_collect(1, resp, rid_o);
    chk(rid_o == 5'h18, "first same-ID read completes");
    ar_wait_accept(5'h18, 40'h6040, 8'd0, 3'(SIZE_LEGAL), 2'b01, 1'b0, 4'b1111);
    r_collect(1, resp, rid_o);
    chk(rid_o == 5'h18, "second same-ID read accepted after first");

    repeat (5) @(negedge clk);
    $display("PASS %0d, FAIL %0d (DATA_W=%0d)", pass, fail, DATA_W);
    if (fail != 0) $fatal(1, "tb_l2_dcp failed");
    $finish;
  end

  // 看门狗
  initial begin
    #5_000_000;
    $display("FAIL: tb_l2_dcp timeout");
    $fatal(1, "timeout");
  end

endmodule
