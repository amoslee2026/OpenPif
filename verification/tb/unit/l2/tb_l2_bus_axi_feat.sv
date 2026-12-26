// tb_l2_bus_axi_feat.sv — SI-B1 AXI 特性协议 TB（非默认档）
//
// 配置：ID_W=8、WRAP4_EN=1、OUT_REG=1、LP_CHAN_EN=1（默认档由 tb_l2_bus 覆盖）。
// 覆盖
//   1) 8-bit AxID 全宽透传（AR/AW/R/B）；
//   2) WRAP4 透传：4 拍读 burst 的 ARBURST=10；单拍仍 INCR；写恒 INCR；
//   3) AR/AW 出栈寄存器：受理拍引脚 valid=0，下一拍 valid=1 且 payload 稳定；
//   4) 8/8 outstanding：8 个不同 ID 受理后第 9 个 ready=0；响应释放后恢复；
//   5) 低功耗通道：在飞时 csysreq=1 → csysack=0；排空同拍 ack=1、cactive=0。
`timescale 1ns/1ps

module tb_l2_bus_axi_feat;

  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;

  localparam int ID_W = 8;
  localparam int NID  = 1 << ID_W;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  logic          rd_valid, rd_ready;
  logic [39:0]   rd_addr;
  logic [ID_W-1:0] rd_id;
  logic [7:0]    rd_len;
  logic [1:0]    rd_burst;
  logic [3:0]    rd_snoop;
  logic          wr_valid, wr_ready;
  logic [39:0]   wr_addr;
  logic [ID_W-1:0] wr_id;
  logic [7:0]    wr_len;
  logic [3:0]    wr_snoop;
  logic          w_valid, w_ready;
  logic [127:0]  w_data;
  logic [15:0]   w_strb;
  logic          w_last;
  logic          r_valid, r_ready;
  logic [127:0]  r_data;
  logic [3:0]    r_resp;
  logic          r_last;
  logic [ID_W-1:0] r_id;
  logic          b_valid, b_ready;
  logic [1:0]    b_resp;
  logic [ID_W-1:0] b_id;
  logic          sync_req, sync_ack;
  logic          csysreq, csysack, cactive;
  logic          idle, w_open;

  logic [ID_W-1:0] m_arid;
  logic [39:0]   m_araddr;
  logic [7:0]    m_arlen;
  logic [2:0]    m_arsize;
  logic [1:0]    m_arburst;
  logic          m_arlock;
  logic [3:0]    m_arcache;
  logic [2:0]    m_arprot;
  logic [1:0]    m_ardomain;
  logic [3:0]    m_arsnoop;
  logic          m_arvalid, m_arready;
  logic          rd_lock = 1'b0, wr_lock = 1'b0;   // I-170：NC 原子独占锁
  logic [ID_W-1:0] m_rid;
  logic [127:0]  m_rdata;
  logic [3:0]    m_rresp;
  logic          m_rlast, m_rvalid, m_rready;
  logic [ID_W-1:0] m_awid;
  logic [39:0]   m_awaddr;
  logic [7:0]    m_awlen;
  logic [2:0]    m_awsize;
  logic [1:0]    m_awburst;
  logic          m_awlock;
  logic [3:0]    m_awcache;
  logic [2:0]    m_awprot;
  logic [1:0]    m_awdomain;
  logic [3:0]    m_awsnoop;
  logic          m_awvalid, m_awready;
  logic [127:0]  m_wdata;
  logic [15:0]   m_wstrb;
  logic          m_wlast, m_wvalid, m_wready;
  logic [ID_W-1:0] m_bid;
  logic [1:0]    m_bresp;
  logic          m_bvalid, m_bready;

  int pass = 0, fail = 0;

  openpif_bus_axi_master #(
      .BUS_TYPE   (BUS_BUSTYPE_ACE_LITE),
      .ID_W       (ID_W),
      .WRAP4_EN   (1'b1),
      .OUT_REG    (1'b1),
      .LP_CHAN_EN (1'b1)
  ) u_dut (
      .clk_i(clk), .rst_n_i(rst_n),
      .rd_valid_i(rd_valid), .rd_ready_o(rd_ready), .rd_addr_i(rd_addr),
      .rd_id_i(rd_id), .rd_len_i(rd_len), .rd_burst_i(rd_burst),
      .rd_snoop_i(rd_snoop), .rd_lock_i(rd_lock),
      .wr_valid_i(wr_valid), .wr_ready_o(wr_ready), .wr_addr_i(wr_addr),
      .wr_id_i(wr_id), .wr_len_i(wr_len), .wr_snoop_i(wr_snoop),
      .wr_lock_i(wr_lock),
      .w_valid_i(w_valid), .w_ready_o(w_ready), .w_data_i(w_data),
      .w_strb_i(w_strb), .w_last_i(w_last),
      .r_valid_o(r_valid), .r_ready_i(r_ready), .r_data_o(r_data),
      .r_resp_o(r_resp), .r_last_o(r_last), .r_id_o(r_id),
      .b_valid_o(b_valid), .b_ready_i(b_ready), .b_resp_o(b_resp),
      .b_id_o(b_id),
      .m_arid(m_arid), .m_araddr(m_araddr), .m_arlen(m_arlen),
      .m_arsize(m_arsize), .m_arburst(m_arburst), .m_arlock(m_arlock),
      .m_arcache(m_arcache), .m_arprot(m_arprot), .m_ardomain(m_ardomain),
      .m_arsnoop(m_arsnoop), .m_arvalid(m_arvalid), .m_arready(m_arready),
      .m_rid(m_rid), .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast),
      .m_rvalid(m_rvalid), .m_rready(m_rready),
      .m_awid(m_awid), .m_awaddr(m_awaddr), .m_awlen(m_awlen),
      .m_awsize(m_awsize), .m_awburst(m_awburst), .m_awlock(m_awlock),
      .m_awcache(m_awcache), .m_awprot(m_awprot), .m_awdomain(m_awdomain),
      .m_awsnoop(m_awsnoop), .m_awvalid(m_awvalid), .m_awready(m_awready),
      .m_wdata(m_wdata), .m_wstrb(m_wstrb), .m_wlast(m_wlast),
      .m_wvalid(m_wvalid), .m_wready(m_wready),
      .m_bid(m_bid), .m_bresp(m_bresp), .m_bvalid(m_bvalid),
      .m_bready(m_bready),
      .sync_req_i(sync_req), .sync_ack_o(sync_ack),
      .csysreq_i(csysreq), .csysack_o(csysack), .cactive_o(cactive),
      .idle_o(idle), .w_open_o(w_open)
  );

  always #0.333 clk = ~clk;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin fail++; $display("FAIL: %s", msg); end
  endtask

  // 发一笔读，返回是否在 guard 内被受理；同时检查 OUT_REG 时序。
  task automatic rd_push(input logic [ID_W-1:0] id, input logic [39:0] addr,
                         input logic [7:0] len, input logic [1:0] burst,
                         input bit expect_accept, output bit accepted);
    int guard = 0;
    @(negedge clk);
    rd_valid = 1'b1; rd_addr = addr; rd_id = id; rd_len = len;
    rd_burst = burst; rd_snoop = 4'b0;
    #0.05;
    while (!rd_ready && guard < 40) begin
      @(negedge clk); #0.05; guard++;
    end
    accepted = rd_ready;
    if (rd_ready) begin
      // 出栈寄存器：受理这一拍引脚必须还没抬起
      chk(m_arvalid === 1'b0, "OUT_REG: pin valid low on acceptance cycle");
      @(posedge clk); #0.05;
      rd_valid = 1'b0;
      chk(m_arvalid === 1'b1, "OUT_REG: pin valid high next cycle");
      chk(m_arid === id && m_araddr === addr && m_arlen === len,
          "OUT_REG: payload stable on pin");
      chk(m_arburst === ((len == 8'd3) ? 2'b10 : 2'b01),
          $sformatf("ARBURST=%b for len=%0d", m_arburst, len));
      // m_arready=1，下拍引脚握手
      @(posedge clk); #0.05;
    end else begin
      rd_valid = 1'b0;
    end
  endtask

  task automatic send_r(input logic [ID_W-1:0] id, input int beats,
                        input logic [3:0] resp);
    for (int b = 0; b < beats; b++) begin
      @(negedge clk);
      m_rvalid = 1'b1; m_rid = id; m_rdata = 128'h0;
      m_rresp = resp; m_rlast = (b == beats - 1);
      #0.05;
      while (!m_rready) begin @(negedge clk); #0.05; end
      @(posedge clk); #0.05;
    end
    m_rvalid = 1'b0;
  endtask

  task automatic send_b(input logic [ID_W-1:0] id, input logic [1:0] resp);
    @(negedge clk);
    m_bvalid = 1'b1; m_bid = id; m_bresp = resp;
    #0.05;
    while (!m_bready) begin @(negedge clk); #0.05; end
    @(posedge clk); #0.05;
    m_bvalid = 1'b0;
  endtask

  bit acc;
  int n_ok;

  initial begin
    rd_valid = 0; wr_valid = 0; w_valid = 0;
    rd_addr = '0; rd_id = '0; rd_len = '0; rd_burst = '0; rd_snoop = '0;
    wr_addr = '0; wr_id = '0; wr_len = '0; wr_snoop = '0;
    w_data = '0; w_strb = '0; w_last = 0;
    r_ready = 1'b1; b_ready = 1'b1;
    m_arready = 1'b1; m_awready = 1'b1; m_wready = 1'b1;
    m_rvalid = 0; m_bvalid = 0; m_rid = '0; m_bid = '0;
    m_rdata = '0; m_rresp = 4'b0; m_rlast = 0; m_bresp = 2'b0;
    sync_req = 0; csysreq = 0;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // ---- 1. 8-bit ID + WRAP4 -------------------------------------------
    rd_push(8'hAB, 40'h1000, 8'd3, 2'b10, 1'b1, acc);
    chk(acc, "AR accepted (ID=8'hAB, WRAP4)");
    send_r(8'hAB, 4, 4'b0);
    @(negedge clk);

    // 单拍读仍 INCR
    rd_push(8'hAC, 40'h1040, 8'd0, 2'b10, 1'b1, acc);
    chk(acc, "single-beat AR accepted");
    send_r(8'hAC, 1, 4'b0);
    @(negedge clk);

    // ---- 2. 8/8 outstanding + LP ---------------------------------------
    csysreq = 1'b1;
    for (int i = 0; i < 8; i++) begin
      rd_push(8'(8 + i), 40'h2000 + 40'(i * 64), 8'd3, 2'b10, 1'b1, acc);
      chk(acc, $sformatf("outstanding AR %0d accepted", i));
      if (i == 0) begin
        #0.05;
        chk(csysack === 1'b0, "csysack low while outstanding with csysreq");
        chk(cactive === 1'b1, "cactive high while outstanding");
      end
    end
    // 第 9 笔：等寄存器空后 ready 必须为 0（8 笔在飞）
    n_ok = 0;
    fork
      begin
        @(negedge clk);
        rd_valid = 1'b1; rd_addr = 40'h2400; rd_id = 8'h55; rd_len = 8'd3;
        rd_burst = 2'b10; rd_snoop = 4'b0;
        #0.05;
        for (int t = 0; t < 10; t++) begin
          if (rd_ready) n_ok++;
          @(negedge clk); #0.05;
        end
        rd_valid = 1'b0;
      end
    join
    chk(n_ok == 0, "9th AR back-pressured at 8 outstanding");
    // 释放一笔 → 重新可受理
    send_r(8'h08, 4, 4'b0);
    rd_push(8'h55, 40'h2400, 8'd3, 2'b10, 1'b1, acc);
    chk(acc, "AR accepted after one outstanding released");
    // 排空其余
    for (int i = 1; i < 8; i++) send_r(8'(8 + i), 4, 4'b0);
    send_r(8'h55, 4, 4'b0);
    repeat (4) @(negedge clk);
    chk(idle === 1'b1, "bus idle after drain");
    chk(csysack === 1'b1, "csysack asserts same cycle as idle");
    chk(cactive === 1'b0, "cactive inverse of idle");
    csysreq = 1'b0;
    #0.05;
    chk(csysack === 1'b1, "csysack=1 when csysreq=0");

    // ---- 3. AW 出栈寄存器 + 写 INCR ------------------------------------
    @(negedge clk);
    wr_valid = 1'b1; wr_addr = 40'h3000; wr_id = 8'h7E; wr_len = 8'd0;
    wr_snoop = 4'b0;
    #0.05;
    while (!wr_ready) begin @(negedge clk); #0.05; end
    chk(m_awvalid === 1'b0, "OUT_REG: AW valid low on acceptance cycle");
    @(posedge clk); #0.05;
    wr_valid = 1'b0;
    chk(m_awvalid === 1'b1, "OUT_REG: AW valid high next cycle");
    chk(m_awid === 8'h7E && m_awaddr === 40'h3000, "AW payload stable");
    chk(m_awburst === 2'b01, "AW burst always INCR");
    @(posedge clk); #0.05;   // AW 引脚握手
    // W 通道
    w_data = 128'h1234; w_strb = 16'hFFFF; w_last = 1'b1; w_valid = 1'b1;
    #0.05;
    while (!w_ready) begin @(negedge clk); #0.05; end
    @(posedge clk); #0.05;
    w_valid = 1'b0; w_last = 1'b0;
    send_b(8'h7E, 2'b00);
    repeat (3) @(negedge clk);

    // ---- 4. sync drain 与寄存器协同 -------------------------------------
    rd_push(8'h99, 40'h4000, 8'd0, 2'b01, 1'b1, acc);
    chk(acc, "sync test AR accepted");
    @(negedge clk);
    sync_req = 1'b1;
    // 在飞期间新 AR 不受理
    rd_push(8'h9A, 40'h4040, 8'd0, 2'b01, 1'b0, acc);
    chk(!acc, "no new AR while sync drain active");
    send_r(8'h99, 1, 4'b0);
    begin
      bit ack_seen = 1'b0;
      for (int t = 0; t < 12; t++) begin
        @(negedge clk);
        if (sync_ack) ack_seen = 1'b1;
      end
      chk(ack_seen, "sync ack after drain");
    end
    sync_req = 1'b0;
    @(negedge clk);

    // ---- 5. OUT_REG 档的 lock 出栈暂存（SI-B1 × I-170）------------------
    //   受理拍 rd_lock=1；随后把输入撤回 0 并压住引脚（m_arready=0）若干拍，
    //   出栈寄存器必须持续发 ARLOCK=1（若直接透传活输入会变 0）。
    m_arready = 1'b0;
    rd_lock = 1'b1;
    rd_valid = 1'b1; rd_addr = 40'h5000; rd_id = 8'h11; rd_len = 8'd0;
    rd_burst = 2'b01; rd_snoop = 4'b0;
    #0.05;
    chk(rd_ready === 1'b1, "lock: AR accepted");
    @(posedge clk); #0.05;                   // 出栈寄存器装载
    rd_valid = 1'b0;
    rd_lock = 1'b0;                          // 输入在引脚握手前撤回
    repeat (2) @(negedge clk); #0.05;        // 引脚被 m_arready=0 压住
    chk(m_arvalid === 1'b1, "lock: pin valid while stalled");
    chk(m_arlock === 1'b1, "lock: staged ARLOCK stays 1 after input drops");
    chk(m_awlock === 1'b0, "lock: AWLOCK unaffected");
    m_arready = 1'b1;
    @(posedge clk); #0.05;                   // 引脚握手
    send_r(8'h11, 1, 4'b0);
    repeat (2) @(negedge clk);
    chk(idle === 1'b1, "lock: bus idle after lock AR drained");

    $display("PASS %0d, FAIL %0d", pass, fail);
    if (fail != 0) $fatal(1, "tb_l2_bus_axi_feat failed");
    $finish;
  end

  initial begin
    #2_000_000;
    $display("FAIL: tb_l2_bus_axi_feat timeout");
    $fatal(1, "timeout");
  end

endmodule
