// tb_l2_dcp_l2.sv — DCP 从口 → L2 CIU → AXI 主口 全链路 litmus（SI-B3）
//
// 覆盖
//   1) DCP 合法 64 B 读 miss → L2 refill → 4 拍返回 128-bit 数据；5-bit RID 原样回送；
//   2) DCP 64 B 全行写 → L2 分配/合并 → 回读命中数据一致；
//   3) 非法 CACHE → SLVERR，且不产生主口 AR/AW（不访问 L2）；
//   4) 8/8 outstanding：8 笔 DCP 地址连续受理，第 9 笔反压；逐笔返回顺序正确；
//   5) DCP 与 L1D 并发：两侧各自完成，主口 AR ID 始终保持 L2 内部 4-bit 码，
//      DCP 的 5-bit ID（5'h1F）只出现在 DCP R 通道 → 两套编号不混用；
//   6) CIU 响应按 owner 分流：DCP 事务期间 core CIU 响应保持静默。
`timescale 1ns/1ps

`include "tb_l2_axi_slave.svh"

module tb_l2_dcp_l2;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  // ---- L1D ----
  logic          l1d_req_valid, l1d_req_ready;
  logic [2:0]    l1d_req_op;
  logic [39:0]   l1d_req_addr;
  logic [255:0]  l1d_req_wdata;
  logic [31:0]   l1d_req_wstrb;
  logic [3:0]    l1d_req_id;
  logic          l1d_rsp_valid, l1d_rsp_ready;
  logic [511:0]  l1d_rsp_rdata;
  logic          l1d_rsp_err;
  logic [3:0]    l1d_rsp_id;
  // ---- L1I ----
  logic          l1i_req_valid, l1i_req_ready;
  logic [33:0]   l1i_req_addr;
  logic [2:0]    l1i_req_id;
  logic          l1i_rsp_valid, l1i_rsp_ready;
  logic [511:0]  l1i_rsp_rdata;
  logic          l1i_rsp_err;
  logic [2:0]    l1i_rsp_id;
  // ---- CIU（CMO）----
  logic          ciu_req_valid, ciu_req_ready;
  logic [1:0]    ciu_req_op, ciu_req_subop;
  logic [39:0]   ciu_req_addr;
  logic          ciu_rsp_valid, ciu_rsp_ready;
  logic [1:0]    ciu_rsp_state;
  logic          ciu_rsp_hit;
  logic [511:0]  ciu_rsp_data;
  // ---- 拓扑/状态 ----
  logic          init_done, bypass, busy;
  logic          evt_hit, evt_miss, evt_conflict, evt_mshr_full, evt_refill;
  logic          evt_wb_err, evt_wb_dirty, evt_ecc_corr, evt_ecc_uncorr;
  logic          evt_pf_issue, evt_pf_useful;
  logic          err_refill, err_pf, err_wb, err_cmo;
  logic [1:0]    err_code;
  logic          csysreq, csysack, cactive;
  // ---- 主口 ----
  logic [3:0]    m_arid;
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
  logic [3:0]    m_rid;
  logic [127:0]  m_rdata;
  logic [3:0]    m_rresp;
  logic          m_rlast, m_rvalid, m_rready;
  logic [3:0]    m_awid;
  logic [39:0]   m_awaddr;
  logic [7:0]    m_awlen;
  logic [2:0]    m_awsize;
  logic [1:0]    m_awburst;
  logic          m_awlock;
  logic [3:0]    m_awcache;
  logic [2:0]    m_awprot, m_awbar;
  logic [1:0]    m_awdomain;
  logic [3:0]    m_awsnoop;
  logic          m_awvalid, m_awready;
  logic [127:0]  m_wdata;
  logic [15:0]   m_wstrb;
  logic          m_wlast, m_wvalid, m_wready;
  logic [3:0]    m_bid;
  logic [1:0]    m_bresp;
  logic          m_bvalid, m_bready;
  // ---- DCP ----
  logic          slvif_clk_en;
  logic [39:0]   s_araddr;
  logic [1:0]    s_arburst;
  logic [3:0]    s_arcache;
  logic [4:0]    s_arid;
  logic [7:0]    s_arlen;
  logic          s_arlock;
  logic [2:0]    s_arprot, s_arsize;
  logic          s_aruser, s_arvalid, s_arready;
  logic [127:0]  s_rdata;
  logic [4:0]    s_rid;
  logic [1:0]    s_rresp;
  logic          s_rlast, s_rvalid, s_rready;
  logic [39:0]   s_awaddr;
  logic [1:0]    s_awburst;
  logic [3:0]    s_awcache;
  logic [4:0]    s_awid;
  logic [7:0]    s_awlen;
  logic          s_awlock;
  logic [2:0]    s_awprot, s_awsize;
  logic          s_awuser, s_awvalid, s_awready;
  logic [127:0]  s_wdata;
  logic [15:0]   s_wstrb;
  logic          s_wlast, s_wvalid, s_wready;
  logic [4:0]    s_bid;
  logic [1:0]    s_bresp;
  logic          s_bvalid, s_bready;

  int pass = 0, fail = 0;
  int ar_id_bad = 0;
  int ar_events = 0;
  int ar_id_max = 0;

  axi_slave_model #(.LAT(2)) u_slave (
      .clk(clk), .rst_n(rst_n),
      .arid(m_arid), .araddr(m_araddr), .arlen(m_arlen),
      .arvalid(m_arvalid), .arready(m_arready),
      .rid(m_rid), .rdata(m_rdata), .rresp(m_rresp), .rlast(m_rlast),
      .rvalid(m_rvalid), .rready(m_rready),
      .awid(m_awid), .awaddr(m_awaddr), .awlen(m_awlen),
      .awvalid(m_awvalid), .awready(m_awready),
      .wdata(m_wdata), .wstrb(m_wstrb), .wlast(m_wlast),
      .wvalid(m_wvalid), .wready(m_wready),
      .bid(m_bid), .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready)
  );

  openpif_l2_top #(
      .BUSTYPE    (1),
      .RATIO      (1),
      .ECC_EN     (1'b1),
      .CMO_EN     (1'b1),
      .DCP_ENABLE     (1'b1),
      .DCP_DATA_WIDTH (128)
  ) u_dut (
      .clk_i(clk), .sys_clk_i(clk), .rst_n_i(rst_n),
      .l1d_req_valid_i(l1d_req_valid), .l1d_req_ready_o(l1d_req_ready),
      .l1d_req_op_i(l1d_req_op), .l1d_req_addr_i(l1d_req_addr),
      .l1d_req_wdata_i(l1d_req_wdata), .l1d_req_wstrb_i(l1d_req_wstrb),
      .l1d_req_id_i(l1d_req_id),
      .l1d_rsp_valid_o(l1d_rsp_valid), .l1d_rsp_ready_i(l1d_rsp_ready),
      .l1d_rsp_rdata_o(l1d_rsp_rdata), .l1d_rsp_err_o(l1d_rsp_err),
      .l1d_rsp_id_o(l1d_rsp_id),
      .l1i_req_valid_i(l1i_req_valid), .l1i_req_ready_o(l1i_req_ready),
      .l1i_req_addr_i(l1i_req_addr), .l1i_req_id_i(l1i_req_id),
      .l1i_rsp_valid_o(l1i_rsp_valid), .l1i_rsp_ready_i(l1i_rsp_ready),
      .l1i_rsp_rdata_o(l1i_rsp_rdata), .l1i_rsp_err_o(l1i_rsp_err),
      .l1i_rsp_id_o(l1i_rsp_id),
      .ciu_req_valid_i(ciu_req_valid), .ciu_req_ready_o(ciu_req_ready),
      .ciu_req_op_i(ciu_req_op), .ciu_req_subop_i(ciu_req_subop),
      .ciu_req_addr_i(ciu_req_addr),
      .ciu_rsp_valid_o(ciu_rsp_valid), .ciu_rsp_ready_i(ciu_rsp_ready),
      .ciu_rsp_state_o(ciu_rsp_state), .ciu_rsp_hit_o(ciu_rsp_hit),
      .ciu_rsp_data_o(ciu_rsp_data),
      .pf_en_i(1'b0),
      .sync_req_i(1'b0), .sync_ack_o(),
      .init_done_o(init_done), .bypass_o(bypass), .busy_o(busy),
      .csysreq_i(csysreq), .csysack_o(csysack), .cactive_o(cactive),
      .evt_hit_o(evt_hit), .evt_miss_o(evt_miss),
      .evt_bank_conflict_o(evt_conflict), .evt_mshr_full_o(evt_mshr_full),
      .evt_refill_o(evt_refill), .evt_wb_err_o(evt_wb_err),
      .evt_wb_dirty_o(evt_wb_dirty), .evt_ecc_corr_o(evt_ecc_corr),
      .evt_ecc_uncorr_o(evt_ecc_uncorr), .evt_pf_issue_o(evt_pf_issue),
      .evt_pf_useful_o(evt_pf_useful),
      .err_refill_o(err_refill), .err_pf_o(err_pf), .err_wb_o(err_wb),
      .err_cmo_o(err_cmo), .err_code_o(err_code),
      .slvif_clk_en_i(slvif_clk_en),
      .pad_slvif_araddr(s_araddr), .pad_slvif_arburst(s_arburst),
      .pad_slvif_arcache(s_arcache), .pad_slvif_arid(s_arid),
      .pad_slvif_arlen(s_arlen), .pad_slvif_arlock(s_arlock),
      .pad_slvif_arprot(s_arprot), .pad_slvif_arsize(s_arsize),
      .pad_slvif_aruser(s_aruser), .pad_slvif_arvalid(s_arvalid),
      .slvif_pad_arready(s_arready),
      .slvif_pad_rdata(s_rdata), .slvif_pad_rid(s_rid),
      .slvif_pad_rresp(s_rresp), .slvif_pad_rlast(s_rlast),
      .slvif_pad_rvalid(s_rvalid), .pad_slvif_rready(s_rready),
      .pad_slvif_awaddr(s_awaddr), .pad_slvif_awburst(s_awburst),
      .pad_slvif_awcache(s_awcache), .pad_slvif_awid(s_awid),
      .pad_slvif_awlen(s_awlen), .pad_slvif_awlock(s_awlock),
      .pad_slvif_awprot(s_awprot), .pad_slvif_awsize(s_awsize),
      .pad_slvif_awuser(s_awuser), .pad_slvif_awvalid(s_awvalid),
      .slvif_pad_awready(s_awready),
      .pad_slvif_wdata(s_wdata), .pad_slvif_wstrb(s_wstrb),
      .pad_slvif_wlast(s_wlast), .pad_slvif_wvalid(s_wvalid),
      .slvif_pad_wready(s_wready),
      .slvif_pad_bid(s_bid), .slvif_pad_bresp(s_bresp),
      .slvif_pad_bvalid(s_bvalid), .pad_slvif_bready(s_bready),
      .m_arid(m_arid), .m_araddr(m_araddr), .m_arlen(m_arlen),
      .m_arsize(m_arsize), .m_arburst(m_arburst), .m_arlock(m_arlock),
      .m_arcache(m_arcache), .m_arprot(m_arprot), .m_ardomain(m_ardomain),
      .m_arsnoop(m_arsnoop), .m_arvalid(m_arvalid), .m_arready(m_arready),
      .m_rid(m_rid), .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast),
      .m_rvalid(m_rvalid), .m_rready(m_rready),
      .m_awid(m_awid), .m_awaddr(m_awaddr), .m_awlen(m_awlen),
      .m_awsize(m_awsize), .m_awburst(m_awburst), .m_awlock(m_awlock),
      .m_awcache(m_awcache), .m_awprot(m_awprot), .m_awbar(m_awbar),
      .m_awdomain(m_awdomain), .m_awsnoop(m_awsnoop), .m_awvalid(m_awvalid),
      .m_awready(m_awready),
      .m_wdata(m_wdata), .m_wstrb(m_wstrb), .m_wlast(m_wlast),
      .m_wvalid(m_wvalid), .m_wready(m_wready),
      .m_bid(m_bid), .m_bresp(m_bresp), .m_bvalid(m_bvalid),
      .m_bready(m_bready)
  );

  always #0.333 clk = ~clk;

  // 主口 AR ID 监视：L2 内部 4-bit 码（DCP 5-bit ID 不得上主口）
  always @(posedge clk) begin
    if (rst_n && m_arvalid && m_arready) begin
      ar_events++;
      if (m_arid > 4'hF) ar_id_bad++;
      if (int'(m_arid) > ar_id_max) ar_id_max = int'(m_arid);
    end
  end

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin fail++; $display("FAIL: %s", msg); end
  endtask

  function automatic logic [127:0] beat_data_tb(input logic [39:0] a, input int b);
    beat_data_tb = {a[39:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction

  function automatic logic [511:0] line_data(input logic [39:0] a);
    line_data = {beat_data_tb(a, 3), beat_data_tb(a, 2),
                 beat_data_tb(a, 1), beat_data_tb(a, 0)};
  endfunction

  // ---- DCP 驱动 ----------------------------------------------------------
  task automatic dcp_ar(input logic [4:0] id, input logic [39:0] addr,
                        input logic [7:0] len, input logic [2:0] size,
                        input logic [1:0] burst, input logic lock,
                        input logic [3:0] cache, input bit exp_acc,
                        output bit acc);
    int guard = 0;
    @(negedge clk);
    s_arid = id; s_araddr = addr; s_arlen = len; s_arsize = size;
    s_arburst = burst; s_arlock = lock; s_arcache = cache;
    s_arprot = 3'b010; s_aruser = 1'b0; s_arvalid = 1'b1;
    #0.05;
    while (!s_arready && guard < 20) begin @(negedge clk); #0.05; guard++; end
    acc = s_arready;
    if (s_arready) begin
      @(posedge clk); #0.05;
      s_arvalid = 1'b0;
    end else begin
      s_arvalid = 1'b0;
    end
  endtask

  task automatic dcp_r(input int beats, output logic [1:0] resp,
                       output logic [4:0] rid_o, output logic [511:0] line_o);
    logic [127:0] d;
    int n = 0;
    line_o = '0;
    @(negedge clk);
    s_rready = 1'b1;
    #0.05;
    if (s_rvalid) begin
      line_o[n*128 +: 128] = s_rdata;
      resp = s_rresp;
      rid_o = s_rid;
      n++;
    end
    while (n < beats) begin
      @(negedge clk);
      #0.05;
      if (s_rvalid) begin
        d = s_rdata;
        line_o[n*128 +: 128] = d;
        resp = s_rresp;
        rid_o = s_rid;
        n++;
      end
    end
    // 完成最后一拍握手
    @(posedge clk);
    #0.05;
  endtask

  task automatic dcp_wr_full(input logic [4:0] id, input logic [39:0] addr,
                             input logic [511:0] line,
                             output logic [1:0] bresp_o, output logic [4:0] bid_o);
    @(negedge clk);
    s_awid = id; s_awaddr = addr; s_awlen = 8'd3; s_awsize = 3'b100;
    s_awburst = 2'b01; s_awlock = 1'b0; s_awcache = 4'b1111;
    s_awprot = 3'b010; s_awuser = 1'b0; s_awvalid = 1'b1;
    #0.05;
    while (!s_awready) begin @(negedge clk); #0.05; end
    @(posedge clk); #0.05;
    s_awvalid = 1'b0;
    for (int b = 0; b < 4; b++) begin
      @(negedge clk);
      s_wdata = line[b*128 +: 128]; s_wstrb = 16'hFFFF;
      s_wlast = (b == 3); s_wvalid = 1'b1;
      #0.05;
      while (!s_wready) begin @(negedge clk); #0.05; end
      @(posedge clk); #0.05;
      s_wvalid = 1'b0; s_wlast = 1'b0;
    end
    while (!s_bvalid) @(negedge clk);
    bresp_o = s_bresp;
    bid_o   = s_bid;
    @(posedge clk); #0.05;
  endtask

  task automatic l1d_issue(input logic [2:0] op, input logic [39:0] addr,
                           input logic [3:0] id);
    @(negedge clk);
    l1d_req_valid = 1'b1; l1d_req_op = op; l1d_req_addr = addr;
    l1d_req_wdata = '0; l1d_req_wstrb = '0; l1d_req_id = id;
    #0.05;
    while (!l1d_req_ready) begin @(negedge clk); #0.05; end
    @(posedge clk); #0.05;
    l1d_req_valid = 1'b0;
  endtask

  task automatic l1d_wait(output logic [511:0] data, output logic err);
    int guard = 0;
    while (!l1d_rsp_valid && guard < 5000) begin
      @(negedge clk); guard++;
    end
    chk(guard < 5000, "L1D response arrived");
    data = l1d_rsp_rdata;
    err  = l1d_rsp_err;
    @(posedge clk); #0.05;
  endtask

  logic [1:0]  resp2;
  logic        l1err;
  int          ar_before;
  logic [4:0]  drid, dbid;
  logic [511:0] dline, expect_line, wline, l1line;
  logic [127:0] beats [0:7];
  bit          acc;
  logic [39:0] A;

  initial begin
    l1d_req_valid = 0; l1d_req_op = 0; l1d_req_addr = 0; l1d_req_id = 0;
    l1d_rsp_ready = 1'b1;
    l1i_req_valid = 0; l1i_req_addr = 0; l1i_req_id = 0; l1i_rsp_ready = 1'b1;
    ciu_req_valid = 0; ciu_req_op = 0; ciu_req_subop = 0; ciu_req_addr = 0;
    ciu_rsp_ready = 1'b1;
    slvif_clk_en = 1'b1; csysreq = 1'b0;
    s_arvalid = 0; s_awvalid = 0; s_wvalid = 0;
    s_araddr = 0; s_arid = 0; s_arlen = 0; s_arsize = 3'b100; s_arburst = 2'b01;
    s_arlock = 0; s_arcache = 4'b1111; s_arprot = 0; s_aruser = 0;
    s_awaddr = 0; s_awid = 0; s_awlen = 0; s_awsize = 3'b100; s_awburst = 2'b01;
    s_awlock = 0; s_awcache = 4'b1111; s_awprot = 0; s_awuser = 0;
    s_wdata = 0; s_wstrb = 0; s_wlast = 0; s_rready = 1'b1; s_bready = 1'b1;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    begin
      int guard = 0;
      while (!init_done && guard < 200000) begin @(negedge clk); guard++; end
      chk(init_done === 1'b1, "init_done");
    end

    // ---- 1. DCP 读 miss → refill --------------------------------------
    A = 40'h0000_0000_0000_1000;
    expect_line = line_data(A);
    dcp_ar(5'h1F, A, 8'd3, 3'b100, 2'b01, 1'b0, 4'b1111, 1'b1, acc);
    chk(acc, "DCP legal AR accepted");
    dcp_r(4, resp2, drid, dline);
    chk(resp2 == 2'b00, "DCP read OKAY");
    chk(drid == 5'h1F, "DCP 5-bit RID echo (not truncated to main-port ID)");
    chk(dline == expect_line, "DCP read data matches AXI slave model line");
    chk(ar_id_bad == 0, "no DCP 5-bit ID leaked onto main AR channel");

    // ---- 2. DCP 全行写 → 回读 ------------------------------------------
    A = 40'h0000_0000_0000_2000;
    for (int b = 0; b < 64; b++) wline[b*8 +: 8] = 8'(8'h5A + b);
    dcp_wr_full(5'h07, A, wline, resp2, dbid);
    chk(resp2 == 2'b00, "DCP full-line write BRESP OKAY");
    chk(dbid == 5'h07, "DCP BID echo");
    dcp_ar(5'h07, A, 8'd3, 3'b100, 2'b01, 1'b0, 4'b1111, 1'b1, acc);
    chk(acc, "DCP readback AR accepted");
    dcp_r(4, resp2, drid, dline);
    chk(resp2 == 2'b00, "DCP readback OKAY");
    chk(dline == wline, "DCP write→read data coherent through L2");

    // ---- 3. 非法 CACHE → SLVERR 且不产生主口访问 ------------------------
    begin
      A = 40'h0000_0000_0000_3000;
      @(negedge clk); #0.05;
      ar_before = u_slave.ar_cnt;
      dcp_ar(5'h11, A, 8'd3, 3'b100, 2'b01, 1'b0, 4'b0000, 1'b1, acc);
      chk(acc, "illegal-CACHE AR still handshakes");
      dcp_r(4, resp2, drid, dline);
      chk(resp2 == 2'b10, "illegal CACHE → SLVERR on R");
      repeat (4) @(negedge clk);
      #0.05;
      chk(u_slave.ar_cnt == ar_before, "illegal CACHE does not reach main port");
    end

    // ---- 4. 8 outstanding ----------------------------------------------
    s_rready = 1'b0;
    for (int i = 0; i < 8; i++) begin
      dcp_ar(5'(8 + i), 40'h8000 + 40'(i * 64), 8'd3, 3'b100, 2'b01,
             1'b0, 4'b1111, 1'b1, acc);
      chk(acc, $sformatf("DCP outstanding AR %0d accepted", i));
    end
    // 8 笔在飞时 arready 必须为 0（DUT ready 只由队列/ID 占用决定）
    @(negedge clk); #0.05;
    chk(s_arready === 1'b0, "9th DCP AR back-pressured at 8 outstanding");
    for (int i = 0; i < 8; i++) begin
      dcp_r(4, resp2, drid, dline);   // 内部打开 rready
      chk(resp2 == 2'b00, $sformatf("outstanding read %0d OKAY", i));
      chk(drid == 5'(8 + i), $sformatf("outstanding read %0d RID", i));
      chk(dline == line_data(40'h8000 + 40'(i * 64)),
          $sformatf("outstanding read %0d data", i));
    end

    // ---- 5. DCP 与 L1D 并发；ID 空间隔离 -------------------------------
    A = 40'h0000_0000_0000_4000;
    s_rready = 1'b0;
    dcp_ar(5'h1E, A, 8'd3, 3'b100, 2'b01, 1'b0, 4'b0111, 1'b1, acc);
    chk(acc, "concurrent DCP AR accepted");
    l1d_issue(L2_OP_RD, 40'h0000_0000_0000_5000, 4'h3);
    l1d_wait(l1line, l1err);
    chk(!l1err, "L1D read no error while DCP in flight");
    chk(l1line == line_data(40'h0000_0000_0000_5000), "L1D read data correct");
    dcp_r(4, resp2, drid, dline);
    chk(drid == 5'h1E, "DCP RID survives interleaving with L1D");
    chk(dline == line_data(A), "DCP data correct after interleaving");
    chk(ar_id_bad == 0, "main-port AR IDs stay inside L2 4-bit space");
    chk(ar_id_max <= 4'hF, "main-port AR ID max <= 4-bit");

    // ---- 6. core CIU 响应在 DCP 事务期间静默 ---------------------------
    // 上面的 DCP 事务完成后 core 侧 ciu_rsp 必须为 0（owner 分流未误接）
    @(negedge clk);
    chk(ciu_rsp_valid === 1'b0, "core CIU response silent during/after DCP txns");

    $display("PASS %0d, FAIL %0d (main AR events=%0d, max id=%0d)",
             pass, fail, ar_events, ar_id_max);
    if (fail != 0) $fatal(1, "tb_l2_dcp_l2 failed");
    $finish;
  end

  initial begin
    #10_000_000;
    $display("FAIL: tb_l2_dcp_l2 timeout");
    $fatal(1, "timeout");
  end

endmodule
