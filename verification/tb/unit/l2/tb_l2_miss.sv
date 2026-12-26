// tb_l2_miss.sv — L2 miss/evict/writeback/ECC-error/MSHR-merge TB
//
// 覆盖
//   1) 冷 miss refill；
//   2) 写命中使行变脏；把同组 16 路全部换出后，脏行触发写回（AW 地址正确 + 4 W beat
//      + B 完成），且写回数据等于合并后的行；
//   3) 总线读错误（SLVERR）→ 响应带 err、不分配行（下次访问仍是 miss）；
//   4) 同址两个在飞请求合并到一个 MSHR（只出 1 笔 AR，两笔响应都正确）。
`timescale 1ns/1ps

`include "tb_l2_axi_slave.svh"

module tb_l2_miss;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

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
  logic          l1i_req_valid, l1i_req_ready;
  logic [33:0]   l1i_req_addr;
  logic [2:0]    l1i_req_id;
  logic          l1i_rsp_valid, l1i_rsp_ready;
  logic [511:0]  l1i_rsp_rdata;
  logic          l1i_rsp_err;
  logic [2:0]    l1i_rsp_id;
  logic          ciu_req_valid, ciu_req_ready;
  logic [1:0]    ciu_req_op;
  logic [1:0]    ciu_req_subop;   // I-595：SELF_CMO 行子操作随请求给出
  logic [39:0]   ciu_req_addr;
  logic          ciu_rsp_valid, ciu_rsp_ready;
  logic [1:0]    ciu_rsp_state;
  logic          ciu_rsp_hit;
  logic [511:0]  ciu_rsp_data;
  logic          init_done, bypass, busy;
  logic          evt_hit, evt_miss, evt_conflict, evt_mshr_full, evt_refill;
  logic          evt_wb_err, evt_wb_dirty, evt_ecc_corr, evt_ecc_uncorr;
  logic          evt_pf_issue, evt_pf_useful;
  logic          err_refill, err_pf, err_wb, err_cmo;
  logic [1:0]    err_code;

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

  int pass = 0;
  int fail = 0;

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

  openpif_l2_top u_dut (
      .clk_i(clk), .sys_clk_i(clk), .rst_n_i(rst_n),
      .init_disable_i(1'b0),
      .l1d_req_valid_i(l1d_req_valid), .l1d_req_ready_o(l1d_req_ready),
      .l1d_req_op_i(l1d_req_op), .l1d_req_addr_i(l1d_req_addr),
      .l1d_req_wdata_i(l1d_req_wdata), .l1d_req_wstrb_i(l1d_req_wstrb),
      .l1d_req_id_i(l1d_req_id),
      .l1d_req_lock_i(1'b0),
      .l1d_rsp_valid_o(l1d_rsp_valid), .l1d_rsp_ready_i(l1d_rsp_ready),
      .l1d_rsp_rdata_o(l1d_rsp_rdata), .l1d_rsp_err_o(l1d_rsp_err),
      .l1d_rsp_id_o(l1d_rsp_id),
      .l1i_req_valid_i(l1i_req_valid), .l1i_req_ready_o(l1i_req_ready),
      .l1i_req_addr_i(l1i_req_addr), .l1i_req_id_i(l1i_req_id),
      .l1i_rsp_valid_o(l1i_rsp_valid), .l1i_rsp_ready_i(l1i_rsp_ready),
      .l1i_rsp_rdata_o(l1i_rsp_rdata), .l1i_rsp_err_o(l1i_rsp_err),
      .l1i_rsp_id_o(l1i_rsp_id),
      .ciu_req_valid_i(ciu_req_valid), .ciu_req_ready_o(ciu_req_ready),
      .ciu_req_op_i(ciu_req_op), .ciu_req_addr_i(ciu_req_addr),
      .ciu_req_subop_i(ciu_req_subop),
      .ciu_rsp_valid_o(ciu_rsp_valid), .ciu_rsp_ready_i(ciu_rsp_ready),
      .ciu_rsp_state_o(ciu_rsp_state), .ciu_rsp_hit_o(ciu_rsp_hit),
      .ciu_rsp_data_o(ciu_rsp_data),
      .pf_en_i(1'b0),
      .sync_req_i(1'b0), .sync_ack_o(),
      .init_done_o(init_done), .bypass_o(bypass), .busy_o(busy),
      .evt_hit_o(evt_hit), .evt_miss_o(evt_miss),
      .evt_bank_conflict_o(evt_conflict), .evt_mshr_full_o(evt_mshr_full),
      .evt_refill_o(evt_refill), .evt_wb_err_o(evt_wb_err),
      .evt_wb_dirty_o(evt_wb_dirty), .evt_ecc_corr_o(evt_ecc_corr),
      .evt_ecc_uncorr_o(evt_ecc_uncorr), .evt_pf_issue_o(evt_pf_issue),
      .evt_pf_useful_o(evt_pf_useful),
      .err_refill_o(err_refill), .err_pf_o(err_pf), .err_wb_o(err_wb),
      .err_cmo_o(err_cmo), .err_code_o(err_code),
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

  // 响应队列：避免两笔在飞时轮询丢掉先到的一笔
  logic [511:0] rq_data[$];
  logic [3:0]   rq_id[$];
  logic         rq_err[$];
  always @(posedge clk) begin
    if (rst_n && l1d_rsp_valid && l1d_rsp_ready) begin
      rq_data.push_back(l1d_rsp_rdata);
      rq_id.push_back(l1d_rsp_id);
      rq_err.push_back(l1d_rsp_err);
    end
  end

  // I 口（bank1 只读端口）响应队列：双端口同拍 miss 用例需要
  logic [511:0] iq_data[$];
  logic [2:0]   iq_id[$];
  always @(posedge clk) begin
    if (rst_n && l1i_rsp_valid && l1i_rsp_ready) begin
      iq_data.push_back(l1i_rsp_rdata);
      iq_id.push_back(l1i_rsp_id);
    end
  end

  int hit_cnt = 0;
  int miss_cnt = 0;
  int err_refill_cnt = 0;
  always @(posedge clk) begin
    if (rst_n && evt_hit) hit_cnt++;
    if (rst_n && evt_miss) miss_cnt++;
    if (rst_n && err_refill) err_refill_cnt++;
  end

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

task automatic l1d_issue(input logic [2:0] op, input logic [39:0] addr,
                         input logic [255:0] wd, input logic [31:0] ws,
                         input logic [3:0] id);
  int guard;
  @(negedge clk);
  l1d_req_valid = 1'b1;
  l1d_req_op    = op;
  l1d_req_addr  = addr;
  l1d_req_wdata = wd;
  l1d_req_wstrb = ws;
  l1d_req_id    = id;
  // 等组合 `ready` 稳定后再采样（否则首次采样可能读到旧值，握手后仍继续等 ready，
  // 同一请求会被重复受理 —— L2 的 ready 在槽位装载后会立即拉低）。
  #0.05;
  guard = 0;
  while (!l1d_req_ready && guard < 2000) begin
    @(negedge clk);
    guard++;
  end
  if (guard >= 2000) begin
    fail++;
    $display("FAIL: request never accepted (op=%0d addr=%h)", op, addr);
    l1d_req_valid = 1'b0;
    disable l1d_issue;
  end
  @(posedge clk);          // accept 拍（第 0 拍）
  #0.05;
  l1d_req_valid = 1'b0;
endtask

  task automatic wait_l1d_rsp(output logic [511:0] data, output logic err,
                              output logic [3:0] id);
    int n;
    n = 0;
    while (!l1d_rsp_valid && n < 500) begin
      @(posedge clk);
      n++;
    end
    data = l1d_rsp_rdata;
    err  = l1d_rsp_err;
    id   = l1d_rsp_id;
    #0.05;
  endtask

  task automatic rd_line(input logic [39:0] a, output logic [511:0] data,
                         output logic err);
    logic [3:0] rid;
    l1d_issue(L2_OP_RD, a, '0, '0, 4'h1);
    wait_l1d_rsp(data, err, rid);
  endtask

  // 两个 CPU 端口同拍发起（各自保持 valid 到自己的 ready 握手），不假设谁先被受理
  task automatic dual_issue(input logic [39:0] da, input logic [3:0] did,
                            input logic [33:0] ia, input logic [2:0] iid);
    bit d_done, i_done;
    int w;
    d_done = 1'b0;
    i_done = 1'b0;
    @(negedge clk);
    l1d_req_op    = L2_OP_RD;
    l1d_req_addr  = da;
    l1d_req_wdata = '0;
    l1d_req_wstrb = '0;
    l1d_req_id    = did;
    l1d_req_valid = 1'b1;
    l1i_req_addr  = ia;
    l1i_req_id    = iid;
    l1i_req_valid = 1'b1;
    #0.05;                       // 组合 ready 稳定后再采样（见 l1d_issue）
    for (w = 0; w < 2000; w++) begin
      if (!d_done && l1d_req_ready) d_done = 1'b1;
      if (!i_done && l1i_req_ready) i_done = 1'b1;
      @(posedge clk);            // 受理拍
      #0.05;
      @(negedge clk);
      if (d_done) l1d_req_valid = 1'b0;
      if (i_done) l1i_req_valid = 1'b0;
      if (d_done && i_done) w = 2000;
    end
    chk(d_done && i_done, "dual issue: both ports accepted");
  endtask

  // 按 ID 取响应：合并/并发会让端口内的响应顺序不定，必须按 id 匹配
  task automatic pop_l1d_id(input logic [3:0] id, input logic [511:0] expd,
                            input string tag);
    bit found;
    int n, i;
    found = 1'b0;
    for (n = 0; (n < 4000) && !found; n++) begin
      for (i = 0; i < rq_id.size(); i++) begin
        if (!found && (rq_id[i] === id)) begin
          chk(rq_data[i] === expd, $sformatf("%s: data", tag));
          chk(!rq_err[i], $sformatf("%s: no error", tag));
          rq_id.delete(i);
          rq_data.delete(i);
          rq_err.delete(i);
          found = 1'b1;
        end
      end
      if (!found) begin
        @(posedge clk);
        #0.05;
      end
    end
    chk(found, $sformatf("%s: response id=%0h", tag, id));
  endtask

  task automatic pop_l1i_id(input logic [2:0] id, input logic [511:0] expd,
                            input string tag);
    bit found;
    int n, i;
    found = 1'b0;
    for (n = 0; (n < 4000) && !found; n++) begin
      for (i = 0; i < iq_id.size(); i++) begin
        if (!found && (iq_id[i] === id)) begin
          chk(iq_data[i] === expd, $sformatf("%s: data", tag));
          iq_id.delete(i);
          iq_data.delete(i);
          found = 1'b1;
        end
      end
      if (!found) begin
        @(posedge clk);
        #0.05;
      end
    end
    chk(found, $sformatf("%s: response id=%0h", tag, id));
  endtask

  function automatic logic [127:0] beat_data_tb(input logic [39:0] a, input int b);
    beat_data_tb = {a[39:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction

  function automatic logic [511:0] line_data(input logic [39:0] a);
    line_data = {beat_data_tb(a, 3), beat_data_tb(a, 2),
                 beat_data_tb(a, 1), beat_data_tb(a, 0)};
  endfunction

  logic [511:0] rd, exp_line, dirty_line;
  logic         rerr;
  logic [39:0]  A, B, C, D;
  int           aw0;

  initial begin
    l1d_req_valid = 1'b0; l1d_req_op = '0; l1d_req_addr = '0;
    l1d_req_wdata = '0; l1d_req_wstrb = '0; l1d_req_id = '0;
    l1d_rsp_ready = 1'b1;
    l1i_req_valid = 1'b0; l1i_req_addr = '0; l1i_req_id = '0; l1i_rsp_ready = 1'b1;
    ciu_req_valid = 1'b0; ciu_req_op = '0; ciu_req_addr = '0;
    ciu_req_subop = '0; ciu_rsp_ready = 1'b1;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;

    begin
      int n;
      n = 0;
      while (!init_done && n < 200000) begin
        @(negedge clk);
        n++;
      end
      chk(init_done === 1'b1, "init_done");
    end

    // ---- 1. 冷 miss ----------------------------------------------------
    A = 40'h0000_0000_0000_1000;
    rd_line(A, rd, rerr);
    chk(!rerr, "cold miss no error");
    chk(rd === line_data(A), "cold miss data");

    // ---- 2. 写命中置脏（覆盖低 32 B）----------------------------------
    begin
      logic [255:0] wd;
      logic [31:0]  ws;
      logic [3:0]   rid_w;
      for (int i = 0; i < 32; i++) wd[i*8+:8] = 8'hA0 + 8'(i);
      ws = 32'hFFFF_FFFF;
      l1d_issue(L2_OP_WR, A, wd, ws, 4'h0);
      wait_l1d_rsp(rd, rerr, rid_w);
      chk(!rerr, "write hit no error");
      dirty_line = line_data(A);
      dirty_line[255:0] = wd;
    end

    // ---- 3. 同组 16 路换出 → 脏行写回 ---------------------------------
    aw0 = u_slave.aw_cnt;
    for (int i = 1; i <= 17; i++) begin
      // 同 set/bank（PA[15:6] 相同），tag 递增
      B = A + (40'(i) << 16);
      rd_line(B, rd, rerr);
      chk(!rerr, $sformatf("fill line %0d no error", i));
      chk(rd === line_data(B), $sformatf("fill line %0d data", i));
    end
    repeat (40) @(negedge clk);
    chk(u_slave.aw_cnt >= aw0 + 1, $sformatf("writeback issued (aw %0d->%0d)",
                                             aw0, u_slave.aw_cnt));
    // B-20：写回 AW 地址必须是 victim 行的完整地址（tag + set + bank），
    // 不是触发替换的 miss 地址。
    chk(u_slave.aw_addr_log[aw0] == A,
        $sformatf("writeback AW addr == victim %h (got %h)",
                  A, u_slave.aw_addr_log[aw0]));
    chk(u_slave.beat_err_cnt == 0, "writeback beats ordered (no interleave)");
    chk(u_slave.wr_line_cnt >= 1, "writeback W beats seen");
    chk(u_slave.wr_mem[A[13:6]] == dirty_line[511:0],
        "writeback data equals merged line");
    chk(u_slave.wr_mem[A[13:6]][39:0] == dirty_line[39:0], "writeback low bytes");
    chk(evt_wb_dirty === 1'b1 || u_slave.aw_cnt > aw0, "wb dirty event or AW");

    // ---- 4. 总线读错误 → 响应 err 且不分配行 ---------------------------
    C = 40'h0000_0000_0020_0000;
    u_slave.err_addr_q = C;
    rd_line(C, rd, rerr);
    chk(rerr === 1'b1, "SLVERR read reports error");
    chk(err_refill_cnt >= 1, "err_refill pulse");
    chk(err_code == 2'd1, $sformatf("err_code=SLVERR (%0d)", err_code));
    u_slave.err_addr_q = 40'hdead_0000;
    rd_line(C, rd, rerr);
    chk(!rerr, "second read after clearing error succeeds");
    chk(rd === line_data(C), "retry returns bus data");

    // ---- 5. 背靠背同址两笔：都在飞期间合并/命中，只出 1 笔 AR ----------
    D = 40'h0000_0000_0030_0000;
    begin
      int ar0;
      logic [511:0] d1, d2;
      logic [3:0]   id1, id2;
      logic         e1, e2;
      int           base;
      ar0 = u_slave.ar_cnt;
      base = rq_data.size();
      l1d_issue(L2_OP_RD, D, '0, '0, 4'h1);
      l1d_issue(L2_OP_RD, D, '0, '0, 4'h2);   // bank 忙则等，命中后同样 1 笔 AR
      while (rq_data.size() < base + 2) @(posedge clk);
      d1 = rq_data[base];   e1 = rq_err[base];   id1 = rq_id[base];
      d2 = rq_data[base+1]; e2 = rq_err[base+1]; id2 = rq_id[base+1];
      chk(!e1 && (d1 === line_data(D)), "back-to-back read 1 data");
      chk(!e2 && (d2 === line_data(D)), "back-to-back read 2 data");
      chk(u_slave.ar_cnt == ar0 + 1,
          $sformatf("same-line pair issues 1 AR (%0d)", u_slave.ar_cnt - ar0));
      chk((id1 != id2), "two distinct responses");
    end


    // ---- 6. 两个 bank 并发 MSHR：两笔 miss 同时在飞 --------------------
    begin
      logic [39:0]  p0, p1;
      logic [511:0] d0, d1;
      logic [3:0]   i0, i1;
      logic         e0, e1;
      int           ar_before, r_before, base;
      p0 = 40'h0000_0000_0004_0000;             // bank bit 0
      p1 = 40'h0000_0000_0004_0040;             // bank bit 1，不同行
      ar_before = u_slave.ar_cnt;
      r_before  = u_slave.r_cnt;
      // 两笔连续发起（异 bank，各自进入自己的 bank 槽）
      l1d_issue(L2_OP_RD, p0, '0, '0, 4'h6);
      l1d_issue(L2_OP_RD, p1, '0, '0, 4'h7);
      // 两笔 AR 都必须在任何 R beat 之前发出（= 两个 MSHR 同时在飞）
      begin
        int w;
        w = 0;
        while ((u_slave.ar_cnt < ar_before + 2) && w < 60) begin
          @(negedge clk);
          w++;
        end
      end
      chk(u_slave.ar_cnt == ar_before + 2,
          $sformatf("both banks issue AR (%0d)", u_slave.ar_cnt - ar_before));
      chk(u_slave.r_cnt == r_before,
          $sformatf("two MSHRs in flight before any R beat (%0d)",
                    u_slave.r_cnt - r_before));
      base = rq_data.size();
      while (rq_data.size() < base + 2) @(posedge clk);
      d0 = rq_data[base];     e0 = rq_err[base];     i0 = rq_id[base];
      d1 = rq_data[base + 1]; e1 = rq_err[base + 1]; i1 = rq_id[base + 1];
      chk(!e0 && (d0 === line_data(p0)), "two-bank miss 1 data");
      chk(!e1 && (d1 === line_data(p1)), "two-bank miss 2 data");
      chk(i0 != i1, "two-bank miss: distinct responses");
      chk(u_slave.ar_cnt == ar_before + 2,
          $sformatf("two banks issue 2 AR (%0d)", u_slave.ar_cnt - ar_before));
    end

    // ---- 7. RRESP[2]=1（EXOKAY）不是错误 -------------------------------
    begin
      logic [39:0]  Z;
      logic [511:0] dz;
      int           ar_before;
      Z = 40'h0000_0000_0008_0000;
      u_slave.err_addr_q = Z;
      u_slave.rresp_val  = 4'b0100;             // EXOKAY：RRESP[2]=1, [1:0]=00
      ar_before = u_slave.ar_cnt;
      rd_line(Z, dz, rerr);
      chk(!rerr, "EXOKAY RRESP must not be treated as error");
      chk(dz === line_data(Z), "EXOKAY refill data correct");
      u_slave.err_addr_q = 40'hdead_0000;
      u_slave.rresp_val  = 4'd2;
      rd_line(Z, dz, rerr);
      chk(!rerr, "line readable after EXOKAY refill");
      chk(u_slave.ar_cnt == ar_before + 1,
          "EXOKAY refill installed the line (second read hits)");
    end

    // ---- 8. CMO 命中：clean 保持有效，invalidate 后失效 -----------------
    begin
      logic [39:0]  M;
      logic [511:0] dm;
      logic [3:0]   rid_m;
      int           ar_before, n;
      M = 40'h0000_0000_000C_0000;
      rd_line(M, dm, rerr);
      chk(!rerr, "cmo-hit: line filled");
      ar_before = u_slave.ar_cnt;
      // (a) clean（L1D 端口 op=CMO_ADDR，wstrb[1:0]=0）→ 行仍有效（clean 不清除）
      l1d_issue(L2_OP_CMO_ADDR, M, '0, 32'h0000_0000, 4'h0);
      wait_l1d_rsp(dm, rerr, rid_m);
      chk(!rerr, "cmo-clean response ok");
      rd_line(M, dm, rerr);
      chk(!rerr && (dm === line_data(M)), "clean keeps line data");
      chk(u_slave.ar_cnt == ar_before, "clean CMO keeps line resident");
      // (b) invalidate（CIU self-CMO，行子操作 ciu_req_subop_i=2）→ 行失效
      @(negedge clk);
      ciu_req_valid = 1'b1;
      ciu_req_op    = L2_CIU_SELF_CMO;
      ciu_req_subop = 2'd2;
      ciu_req_addr  = M;
      #0.05;
      while (!ciu_req_ready) @(negedge clk);
      @(posedge clk);
      #0.05;
      ciu_req_valid = 1'b0;
      for (n = 0; n < 5000; n++) begin
        @(posedge clk);
        #0.05;
        if (ciu_rsp_valid === 1'b1) break;
      end
      chk(ciu_rsp_valid === 1'b1, "cmo-inval response");
      chk(ciu_rsp_state == L2_ST_I, "cmo invalidate -> state I");
      rd_line(M, dm, rerr);
      chk(!rerr, "read after cmo invalidate");
      chk(u_slave.ar_cnt == ar_before + 1,
          "invalidated line misses again (new AR)");
    end

    // ---- 9. CMO 未命中不得失效同组其它行 -------------------------------
    begin
      logic [39:0]  Y, Zc;
      logic [511:0] dy;
      int           ar_before, n;
      Y  = 40'h0000_0000_0010_0000;
      Zc = Y + 40'h0000_0000_0002_0000;          // 同 set/bank，不同 tag
      rd_line(Y, dy, rerr);
      chk(!rerr, "cmo-miss: Y filled");
      ar_before = u_slave.ar_cnt;
      @(negedge clk);
      ciu_req_valid = 1'b1;
      ciu_req_op    = L2_CIU_SELF_CMO;
      ciu_req_subop = 2'd2;
      ciu_req_addr  = Zc;                        // 未命中 → 只应回状态 I
      #0.05;
      while (!ciu_req_ready) @(negedge clk);
      @(posedge clk);
      #0.05;
      ciu_req_valid = 1'b0;
      for (n = 0; n < 5000; n++) begin
        @(posedge clk);
        #0.05;
        if (ciu_rsp_valid === 1'b1) break;
      end
      chk(ciu_rsp_valid === 1'b1, "cmo-miss response");
      chk(ciu_rsp_state == L2_ST_I, "cmo-miss state I");
      rd_line(Y, dy, rerr);
      chk(!rerr, "Y readable after cmo-miss");
      chk(dy === line_data(Y), "Y data intact after cmo-miss");
      chk(u_slave.ar_cnt == ar_before,
          "CMO on a miss must not invalidate a live line");
    end

    // ---- 10. 整表 CMO 必须覆盖两个 bank -------------------------------
    begin
      logic [39:0]  B0, B1;
      logic [511:0] d;
      int           ar_before, n;
      B0 = 40'h0000_0000_0014_0000;
      B1 = B0 + 40'h0000_0000_0000_0040;          // bank1
      rd_line(B0, d, rerr);
      chk(!rerr && (d === line_data(B0)), "scan: B0 filled");
      rd_line(B1, d, rerr);
      chk(!rerr && (d === line_data(B1)), "scan: B1 filled");
      ar_before = u_slave.ar_cnt;
      l1d_issue(L2_OP_CMO_SETWAY, 40'h0, '0, 32'h0000_0001, 4'h0);
      for (n = 0; n < 200000; n++) begin
        @(posedge clk);
        #0.05;
        if (l1d_rsp_valid === 1'b1) break;
      end
      chk(l1d_rsp_valid === 1'b1, "whole-cache CMO response");
      chk(!l1d_rsp_err, "whole-cache CMO no error");
      rd_line(B0, d, rerr);
      chk(!rerr, "B0 refill after whole-cache CMO");
      rd_line(B1, d, rerr);
      chk(!rerr, "B1 refill after whole-cache CMO");
      chk(u_slave.ar_cnt == ar_before + 2,
          $sformatf("whole-cache CMO invalidated both banks (AR +%0d)",
                    u_slave.ar_cnt - ar_before));
    end

    // ---- 11. 扫描写回地址 = 行地址（tag + bank bit 都要对）------------
    begin
      logic [39:0]  W1;
      logic [511:0] dw;
      logic [3:0]   ridw;
      int           aw_before, n;
      W1 = 40'h0000_0000_0020_0040;               // bank1，非零 tag
      rd_line(W1, dw, rerr);
      chk(!rerr, "scan-wb: line filled");
      begin
        logic [255:0] wd;
        logic [31:0]  ws;
        for (int i = 0; i < 32; i++) wd[i*8+:8] = 8'h30 + 8'(i);
        ws = 32'hFFFF_FFFF;
        l1d_issue(L2_OP_WR, W1, wd, ws, 4'h0);
        wait_l1d_rsp(dw, rerr, ridw);
        chk(!rerr, "scan-wb: write hit ok");
      end
      aw_before = u_slave.aw_cnt;
      l1d_issue(L2_OP_CMO_SETWAY, 40'h0, '0, 32'h0000_0001, 4'h0);
      for (n = 0; n < 200000; n++) begin
        @(posedge clk);
        #0.05;
        if (l1d_rsp_valid === 1'b1) break;
      end
      chk(l1d_rsp_valid === 1'b1, "scan-wb: CMO response");
      repeat (400) @(negedge clk);
      begin
        int found;
        found = 0;
        for (int i = aw_before; i < u_slave.aw_log_n; i++) begin
          if (u_slave.aw_addr_log[i] == W1) found = 1;
        end
        chk(found == 1,
            $sformatf("scan writeback address == line %h (aw %0d..%0d)",
                      W1, aw_before, u_slave.aw_log_n));
      end
      chk(u_slave.beat_err_cnt == 0, "scan writeback beats ordered");
    end

    // ---- 12. 同址 fill 在飞时写入：不得把 bank 卡死 -------------------
    begin
      logic [39:0]  X;
      logic [511:0] dx;
      logic [255:0] wdx;
      logic [31:0]  wsx;
      int           n, base2;
      X = 40'h0000_0000_0024_0000;
      for (int i = 0; i < 32; i++) wdx[i*8+:8] = 8'h40 + 8'(i);
      wsx = 32'hFFFF_FFFF;
      base2 = rq_data.size();
      // 读 miss 与写同址紧邻发起（写必须等 refill 完成；wr_hazard 保护不得
      // 让 bank 停在 B_TAG 等一个不会来的 tag 读）
      l1d_issue(L2_OP_RD, X, '0, '0, 4'h1);
      l1d_issue(L2_OP_WR, X, wdx, wsx, 4'h2);
      n = 0;
      while ((rq_data.size() < base2 + 2) && (n < 4000)) begin
        @(posedge clk);
        n++;
      end
      chk(rq_data.size() >= base2 + 2,
          "store after same-line miss: both responses");
      dx = rq_data[base2];
      chk(dx === line_data(X), "miss response before store data");
      rd_line(X, dx, rerr);
      chk(!rerr, "line readable after miss+store");
      chk(dx[31:0] == {8'h43, 8'h42, 8'h41, 8'h40},
          "store merged into refilled line");
      begin
        logic [39:0] N;
        N = 40'h0000_0000_0028_0000;
        rd_line(N, dx, rerr);
        chk(!rerr && (dx === line_data(N)), "bank still alive after hazard path");
      end
    end

    // ---- 13. 双端口同拍 miss：MSHR 分配口必须仲裁（M-10）--------------
    begin
      logic [39:0]  q0, q1;
      logic [511:0] d0, d1;
      logic [2:0]   i0, i1;
      int           aw_before, n0, n1;
      q0 = 40'h0000_0000_0000_0380;          // set 7 / bank 0
      q1 = 40'h0000_0000_0000_03C0;          // set 7 / bank 1
      aw_before = u_slave.aw_cnt;
      n0 = rq_data.size();
      n1 = iq_data.size();
      @(negedge clk);
      l1d_req_op    = L2_OP_RD;
      l1d_req_addr  = q0;
      l1d_req_wdata = '0;
      l1d_req_wstrb = '0;
      l1d_req_id    = 4'h8;
      l1d_req_valid = 1'b1;
      l1i_req_addr  = q1[39:6];
      l1i_req_id    = 3'h5;
      l1i_req_valid = 1'b1;
      #0.05;                                 // 组合 ready 稳定后再采样
      // 两个 bank 都空闲 → 必须同拍受理（这样两个 tag 比较也同拍）
      begin
        int w;
        w = 0;
        while (!(l1d_req_ready && l1i_req_ready) && (w < 2000)) begin
          @(negedge clk);
          w++;
        end
        chk(l1d_req_ready && l1i_req_ready,
            "dual-port same-cycle accept (both ready)");
        @(posedge clk);                       // 受理拍
        #0.05;
        l1d_req_valid = 1'b0;
        l1i_req_valid = 1'b0;
      end
      begin
        logic [511:0] v0, v1;
        int w;
        w = 0;
        while (((rq_data.size() < n0 + 1) || (iq_data.size() < n1 + 1)) && (w < 4000)) begin
          @(posedge clk);
          w++;
        end
        chk(rq_data.size() >= n0 + 1, "dual-port miss: port0 response");
        chk(iq_data.size() >= n1 + 1, "dual-port miss: port1 response");
        if (rq_data.size() >= n0 + 1) begin
          v0 = rq_data[n0];
          chk(v0 === line_data(q0), "dual-port miss: port0 data");
          chk(rq_id[n0] == 4'h8, "dual-port miss: port0 id");
        end
        if (iq_data.size() >= n1 + 1) begin
          v1 = iq_data[n1];
          chk(v1 === line_data(q1), "dual-port miss: port1 data");
          chk(iq_id[n1] == 3'h5, "dual-port miss: port1 id");
        end
      end
      chk(u_slave.aw_cnt == aw_before, "dual-port miss issues no AW (reads)");
      chk(u_slave.beat_err_cnt == 0, "dual-port miss beats ordered");
      // 两条线都应已装入：再读一遍必须命中且数据正确
      rd_line(q0, d0, rerr);
      chk(!rerr && (d0 === line_data(q0)), "dual-port miss: q0 installed");
    end

    // ---- 14. 写回地址必须是 victim 行（非 0 路）-------------------------
    begin
      logic [39:0]  bl, dl;
      logic [511:0] dline;
      logic [255:0] wd2;
      logic [3:0]   rid2;
      int           aw_b, i, found;
      bl = 40'h0000_0000_0000_0280;          // set 5 / bank 0，空组
      for (i = 0; i < L2_WAYS; i++) begin
        rd_line(bl + (40'(i) << 16), dline, rerr);
        chk(!rerr, $sformatf("victim-way: fill %0d", i));
      end
      // way5 的行置脏
      dl = bl + (40'd5 << 16);
      for (i = 0; i < 32; i++) wd2[i*8+:8] = 8'h50 + 8'(i);
      l1d_issue(L2_OP_WR, dl, wd2, 32'hFFFF_FFFF, 4'h0);
      wait_l1d_rsp(dline, rerr, rid2);
      chk(!rerr, "victim-way: dirty write ok");
      // 再填 6 行：way0..4 先被换掉，第 6 次换出 way5（脏）
      aw_b = u_slave.aw_cnt;
      for (i = L2_WAYS; i < L2_WAYS + 6; i++)
        rd_line(bl + (40'(i) << 16), dline, rerr);
      repeat (60) @(negedge clk);
      found = 0;
      for (i = aw_b; i < u_slave.aw_log_n; i++)
        if (u_slave.aw_addr_log[i] == dl) found = 1;
      chk(found == 1,
          $sformatf("victim way5 writeback address (aw %0d..%0d)", aw_b,
                    u_slave.aw_log_n));
      chk(u_slave.beat_err_cnt == 0, "victim-way: writeback beats ordered");
    end

    // ---- 15. 同 bank 背靠背 + 双 bank 同时忙：请求槽位不得丢失 ----------
    // 回归（I-24）：bank_ready 只看 `bst_q==B_IDLE` 时，bank 正在消费上一笔槽位
    // （或即将转 B_MRSP / 起扫描）的那一拍，仲裁仍给同 bank 的新请求 ready ——
    // 槽位寄存器被覆盖，请求已握手却永远没有 AR/fill（核心实测死锁：
    // L1I 0x80002f80 与 L1D store miss 0x800050c0 都停在「已发未填充」）。
    // 本用例要求每一笔都拿到同 id、同地址的填充，且事后 MSHR 全部释放。
    begin
      logic [39:0] s0, s1, t0, t1;
      logic [L2_MSHR-1:0] mshr_base;
      int          ar_before;
      s0 = 40'h0000_0000_0034_0000;          // bank0 / set 0
      s1 = 40'h0000_0000_0034_0080;          // bank0 / set 2（同 bank 不同行）
      t0 = 40'h0000_0000_0034_00C0;          // bank0 / set 3
      t1 = 40'h0000_0000_0034_0040;          // bank1 / set 1
      ar_before = u_slave.ar_cnt;
      // MSHR 基线（前面的用例可能留下历史项，这里只对本用例的增量负责）
      mshr_base = u_dut.u_l2.mshr_valid;
      dual_issue(s0, 4'h9, s1[39:6], 3'h2);
      pop_l1d_id(4'h9, line_data(s0), "same-bank b2b L1D");
      pop_l1i_id(3'h2, line_data(s1), "same-bank b2b L1I");
      // (b) 两个 bank 都在飞时再压入一对（异 bank 同拍受理）
      dual_issue(t0, 4'hA, t1[39:6], 3'h3);
      pop_l1d_id(4'hA, line_data(t0), "both-banks-busy L1D");
      pop_l1i_id(3'h3, line_data(t1), "both-banks-busy L1I");
      chk(u_slave.ar_cnt == ar_before + 4,
          $sformatf("slot-loss cases issue 4 refills (%0d)",
                    u_slave.ar_cnt - ar_before));
      // 静默后 MSHR 必须回到基线：两 bank 同拍完成响应时也不得漏释放（旧实现
      // `rel_idx = rel_now[0] ? c_midx[0] : c_midx[1]` 会把 bank1 的项永久留下）
      repeat (20) @(negedge clk);
      if (u_dut.u_l2.mshr_valid !== mshr_base)
        $display("[tb] MSHR leak: base=%h now=%h state=%h is_wr=%h",
                 mshr_base, u_dut.u_l2.mshr_valid, u_dut.u_l2.mshr_state,
                 u_dut.u_l2.mshr_is_wr);
      chk(u_dut.u_l2.mshr_valid === mshr_base,
          "MSHR returns to baseline after back-to-back fills");
      // 四行都应已驻留：再读必须命中且不再出 AR
      ar_before = u_slave.ar_cnt;
      rd_line(s0, rd, rerr);
      chk(!rerr && (rd === line_data(s0)), "b2b line s0 resident");
      chk(u_slave.ar_cnt == ar_before, "b2b line s0 hits (no extra AR)");
    end

    // ---- 16. 写 miss 与整表 CMO 扫描并发：MSHR 不得误分配/变孤儿（I-27）
    // 根因：tag 比的 `cmp_valid` 只表示「4 拍前那次 tag 读比完了」，扫描
    // （B_SCAN）与 B_RETAG/B_TAG 的重复读都会在之后给出 cmp。旧实现把它当成
    // 当前请求的比对，用上一个请求的 c_op/c_addr 判 miss 并分配 MSHR；整表
    // CMO 扫描的第一个组（tag=0）必 miss，因此紧跟在一笔写之后就会分配一项
    // is_wr=1 的 MSHR —— 该地址并不是真请求，`mrsp_found` 又排除 is_wr、没有
    // bank 在 B_PENDW 认领，于是永久占位（MSHR 泄漏 → 最终 mshr_full 卡死）。
    // 修复：cmp 解码（mshr_alloc / dec_rd_issue / victim 写回 / hit-miss 事件）
    // 只在 bank 停在 B_TAG 时生效（cmp_req）；另加 `mshr orphan` SIM 断言兜底。
    begin
      logic [39:0]        wh, wm;
      logic [511:0]       dh;
      logic [255:0]       wd;
      logic [31:0]        ws;
      logic [3:0]         ridh;
      logic [L2_MSHR-1:0] base;
      int                 n, n0, want, id5, id0;
      bit                 saw_wm_miss, saw_overlap;
      wh = 40'h0000_0000_0040_0000;          // bank0 / set 0（先驻留，写命中留 WR 上下文）
      wm = 40'h0000_0000_0050_0040;          // bank1 / set 1，未驻留 → 真实写 miss
      base = u_dut.u_l2.mshr_valid;
      chk(base === '0, "I-27: MSHR empty before case");
      for (int i = 0; i < 32; i++) wd[i*8+:8] = 8'h60 + 8'(i);
      ws = 32'hFFFF_FFFF;
      rd_line(wh, dh, rerr);
      chk(!rerr, "I-27: wh filled");
      // (a) bank0 写命中：留下 c_op=WR 上下文（扫描的组比对会借用它判 miss）
      l1d_issue(L2_OP_WR, wh, wd, ws, 4'h4);
      wait_l1d_rsp(dh, rerr, ridh);
      chk(!rerr, "I-27: write hit on bank0");
      n0 = rq_data.size();
      // (b) bank1 真实写 miss（进 B_PENDW 等 fill 期间 MSHR 在飞）；bank0 空闲，
      //     因此整表 CMO 立刻被受理（arb 把 `CMO_SETWAY` 固定投到槽 0/bank0），
      //     扫描在写 miss 仍在飞时启动 —— 只需 4 拍 tag 比对，两者必然重叠。
      l1d_issue(L2_OP_WR, wm, wd, ws, 4'h5);
      l1d_issue(L2_OP_CMO_SETWAY, 40'h0000_0000_0000_0000, '0, 32'h0000_0001, 4'h0);
      want = 0;
      saw_wm_miss = 1'b0;
      saw_overlap = 1'b0;
      for (n = 0; (n < 40000) && (want < 2); n++) begin
        @(posedge clk);
        #0.05;
        want = rq_data.size() - n0;
        for (int i = 0; i < L2_MSHR; i++) begin
          if (u_dut.u_l2.mshr_valid[i] && u_dut.u_l2.mshr_is_wr[i] &&
              (u_dut.u_l2.mshr_addr[i] === wm)) saw_wm_miss = 1'b1;
        end
        if (saw_wm_miss && (u_dut.u_l2.mshr_valid != 0) &&
            (u_dut.u_l2.scan_pending_q != 2'b00)) saw_overlap = 1'b1;
      end
      chk(want >= 2, "I-27: write miss and whole-table CMO both responded");
      chk(saw_wm_miss, "I-27: write really missed (is_wr MSHR allocated for wm)");
      chk(saw_overlap, "I-27: whole-table scan overlapped the in-flight write miss");
      id5 = 0;
      id0 = 0;
      for (int i = n0; i < rq_data.size(); i++) begin
        if (rq_id[i] === 4'h5) id5 = 1;
        if (rq_id[i] === 4'h0) id0 = 1;
      end
      chk(id5 == 1, "I-27: write-miss response delivered (id=5)");
      chk(id0 == 1, "I-27: whole-table CMO response delivered (id=0)");
      // 静默后 MSHR 必须回到基线：旧实现会留下 1 项 is_wr=1 的孤儿
      repeat (50) @(negedge clk);
      if (u_dut.u_l2.mshr_valid !== base)
        $display("[tb] I-27 MSHR leak: base=%h now=%h state=%h is_wr=%h",
                 base, u_dut.u_l2.mshr_valid, u_dut.u_l2.mshr_state,
                 u_dut.u_l2.mshr_is_wr);
      chk(u_dut.u_l2.mshr_valid === base,
          "I-27: no orphan MSHR after write miss + whole-table CMO scan");
      chk(u_slave.beat_err_cnt == 0, "I-27: write-miss fill beats ordered");
      // L2 仍可用：整表 CMO 之后重新填充并读回
      rd_line(wh, dh, rerr);
      chk(!rerr && (dh === line_data(wh)), "I-27: L2 usable after concurrent scan");
    end

    // ---- 17. MSHR 分配原子性（I-86 latent）：写回槽不可用时不得预分配
    // 旧实现：B_TAG 判定 miss 时无条件 `mshr_alloc`，但「victim 脏且写回槽满」
    // 会让 bank 回 B_RETAG —— MSHR 已分配却没人认领（写项被 `mrsp_found` 排除）。
    // 该孤儿此后会让同址写请求在 `wr_hazard` 上无限 RETAG（bank_ready 恒 0、
    // 无 AXI），并把 32 项 MSHR 逐步耗尽。修复后分配与进入 B_PENDW 同拍原子化。
    // 这里用 force 直接制造「写回槽不可用」，不依赖时序竞争。
    begin
      logic [39:0]        a16;
      logic [511:0]       dd;
      logic [3:0]         rid;
      logic [255:0]       wdf;
      logic [L2_MSHR-1:0] base;
      base = u_dut.u_l2.mshr_valid;
      // set0（PA[15:6]=0，bank0）16 路全部填充并写脏 ⇒ 新 miss 的 victim 必脏
      for (int i = 0; i < 16; i++) begin
        a16 = 40'(i) << 16;
        rd_line(a16, dd, rerr);
        for (int j = 0; j < 32; j++) wdf[j*8+:8] = 8'hC0 + 8'(i);
        l1d_issue(L2_OP_WR, a16, wdf, 32'hFFFF_FFFF, 4'(i));
        wait_l1d_rsp(dd, rerr, rid);
      end
      // 写回槽强制不可用：旧实现会在这里预分配 MSHR 并回 B_RETAG
      force u_dut.u_l2.wb_push_ready = 1'b0;
      l1d_issue(L2_OP_WR, 40'h0000_0000_0010_0000, {128'b0, 128'hA5A5_5A5A_A5A5_5A5A},
                32'h0000_FFFF, 4'h7);
      repeat (40) @(negedge clk);
      chk(u_dut.u_l2.mshr_valid === base,
          $sformatf("I-86: no MSHR pre-allocated while wb slot unavailable (got %h)",
                    u_dut.u_l2.mshr_valid));
      release u_dut.u_l2.wb_push_ready;
      wait_l1d_rsp(dd, rerr, rid);
      chk(!rerr, "I-86: write miss completes after wb slot frees");
      repeat (40) @(negedge clk);
      chk(u_dut.u_l2.mshr_valid === base, "I-86: MSHR back to baseline");
    end

    // ---- 18. 16 B 部分行写（L1D 写回通道格式）+ 同 bank fill --------------
    // L1D 写回每拍是 16 B：{wdata 放在 addr[4] 选的 16 B 半区, wstrb 对应半区}。
    // L2 的合并必须只改这 16 B，且随后的同 bank fill 请求正常完成。
    begin
      logic [39:0]  P, Q;
      logic [511:0] d18, dexp;
      logic [3:0]   idp;
      logic [127:0] pa0, pa1;
      P  = 40'h0000_0000_0020_0000;          // bank0 / set0
      Q  = 40'h0000_0000_0020_0080;          // bank0 / set1（同 bank 的另一笔 fill）
      pa0 = 128'h1122_3344_5566_7788_99AA_BBDD_CCEE_FF00;
      pa1 = 128'hFEDC_BA98_7654_3210_0F1E_2D3C_4B5A_6978;
      rd_line(P, d18, rerr);
      chk(!rerr, "pw: line P filled");
      // addr[4]=0：低 16 B
      l1d_issue(L2_OP_WR, P, {128'b0, pa0}, 32'h0000_FFFF, 4'h1);
      wait_l1d_rsp(d18, rerr, idp);
      chk(!rerr, "pw: partial write (low 16B) no error");
      // addr[4]=1：高 16 B
      l1d_issue(L2_OP_WR, P + 40'd16, {pa1, 128'b0}, 32'hFFFF_0000, 4'h2);
      wait_l1d_rsp(d18, rerr, idp);
      chk(!rerr, "pw: partial write (high 16B) no error");
      dexp = line_data(P);
      dexp[127:0]   = pa0;
      dexp[255:128] = pa1;
      rd_line(P, d18, rerr);
      chk(!rerr, "pw: readback no error");
      chk(d18 === dexp, "pw: only the written 16 B changed (low+high halves)");
      // 同 bank 的相邻 set fill 必须正常（部分行写没有留下忙状态）
      rd_line(Q, d18, rerr);
      chk(!rerr && (d18 === line_data(Q)), "pw: same-bank fill after partial writes");
    end

    // ---- 19. 非块对齐可缓存读（PTW PTE 读形态）→ AR 必须块对齐、回包整线 ----
    //   回归 2026-12-09 boot：PTW 用 8 B 粒度地址读 PTE，L2 miss 时若把请求地址
    //   直接当 AR 地址，整条 64 B refill 会按 req[5:4] 位移 ⇒ 调用方切片读到 0
    //   ⇒ store page fault。检查点：AR 块对齐 + 非对齐读与块对齐读同数据。
    begin
      logic [39:0]  U;
      logic [511:0] du, dref;
      logic [3:0]   idu;
      int           ar0;
      U   = 40'h0000_0000_0021_0040;       // 未访问过的行 ⇒ 冷 miss
      dref = line_data(U);
      ar0 = u_slave.ar_cnt;
      // 8 B 粒度：行内偏移 0x28（pa[5:3]=5，pa[5:4]=2 ⇒ 旧实现位移 0x20）
      rd_line(U + 40'h28, du, rerr);
      chk(!rerr, "aligned-AR: unaligned read no error");
      chk(u_slave.ar_cnt > ar0, "aligned-AR: read did refill (cold miss)");
      chk(du === dref, "aligned-AR: unaligned read returns the whole line in order");
      // 同一行再按块对齐读：命中，数据与上面一致（证明上面不是巧合）
      rd_line(U, du, rerr);
      chk(!rerr && (du === dref), "aligned-AR: block-aligned re-read same data");
      // 16 B 偏移（pa[5:4]=1）同样必须正确
      rd_line(U + 40'h10, du, rerr);
      chk(!rerr && (du === dref), "aligned-AR: 16B-offset read same data");
      // 全程所有 AXI 读都必须块对齐（含 prefetch / 各 fill 源）
      chk(u_slave.ar_misalign_cnt == 0,
          $sformatf("aligned-AR: no misaligned AR (%0d seen)", u_slave.ar_misalign_cnt));
    end

    chk(evt_ecc_uncorr === 1'b0, "no uncorrectable ecc");
    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
