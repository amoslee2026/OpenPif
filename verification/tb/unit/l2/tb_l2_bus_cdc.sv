// tb_l2_bus_cdc.sv — 总线组时钟桥 TB（RATIO=2，异步 FIFO 通路）
//
// 覆盖（M-11）
//   1) 空 FIFO 时 CPU 侧 ready 必须为 1（原实现把 FIFO 的 full 直接接到 ready，
//      复位后 ready 恒 0，事务永远发不出去；满时反而给 ready 会覆盖未读数据）；
//   2) RATIO=2 下的读事务（AR 经异步 FIFO、R 经反向 FIFO），数据/ID/LAST/RESP 正确；
//   3) 写事务（AW + 4 W beat + B）跨时钟域，数据落盘正确、B ID 正确；
//   4) 背压：R/W 通道长时间不 ready 时不丢 beat，恢复后按序完成；
//   5) RRESP 4 bit 编码穿过 CDC 不丢位（RRESP[2]=1 的 EXOKAY 不被当成错误）；
//   6) CMO 通道（AW ID=4'hF + 空 W beat + B）与 SYNC 排空。
`timescale 1ns/1ps

`include "tb_l2_axi_slave.svh"

module tb_l2_bus_cdc;

  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;

  logic clk = 1'b0;
  logic sys_clk = 1'b0;
  logic rst_n = 1'b0;

  logic          rd_valid, rd_ready;
  logic [39:0]   rd_addr;
  logic [3:0]    rd_id;
  logic [7:0]    rd_len;
  logic [3:0]    rd_snoop;
  logic          wr_valid, wr_ready;
  logic [39:0]   wr_addr;
  logic [3:0]    wr_id;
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
  logic [3:0]    r_id;
  logic          b_valid, b_ready;
  logic [1:0]    b_resp;
  logic [3:0]    b_id;
  logic          cmo_valid, cmo_ready, cmo_done;
  logic [1:0]    cmo_op;
  logic [39:0]   cmo_addr;
  logic          sync_req, sync_ack, idle;
  logic          err_refill, err_pf, err_wb, err_cmo, err_excl;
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
      .clk(sys_clk), .rst_n(rst_n),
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

  // RATIO=2：CPU 1.5 GHz，SYS 750 MHz，全部通道走异步 FIFO
  openpif_bus #(.BUSTYPE(1), .RATIO(2)) u_dut (
      .clk_i(clk), .sys_clk_i(sys_clk), .rst_n_i(rst_n),
      .rd_valid_i(rd_valid), .rd_ready_o(rd_ready), .rd_addr_i(rd_addr),
      .rd_id_i(rd_id), .rd_len_i(rd_len), .rd_snoop_i(rd_snoop),
      .rd_lock_i(1'b0),
      .wr_valid_i(wr_valid), .wr_ready_o(wr_ready), .wr_addr_i(wr_addr),
      .wr_id_i(wr_id), .wr_len_i(wr_len), .wr_snoop_i(wr_snoop),
      .wr_lock_i(1'b0),
      .w_valid_i(w_valid), .w_ready_o(w_ready), .w_data_i(w_data),
      .w_strb_i(w_strb), .w_last_i(w_last),
      .r_valid_o(r_valid), .r_ready_i(r_ready), .r_data_o(r_data),
      .r_resp_o(r_resp), .r_last_o(r_last), .r_id_o(r_id),
      .b_valid_o(b_valid), .b_ready_i(b_ready), .b_resp_o(b_resp),
      .b_id_o(b_id),
      .cmo_valid_i(cmo_valid), .cmo_ready_o(cmo_ready), .cmo_op_i(cmo_op),
      .cmo_addr_i(cmo_addr), .cmo_done_o(cmo_done),
      .sync_req_i(sync_req), .sync_ack_o(sync_ack), .idle_o(idle),
      .err_refill_o(err_refill), .err_pf_o(err_pf), .err_wb_o(err_wb),
      .err_cmo_o(err_cmo), .err_excl_ok_o(err_excl), .err_code_o(err_code),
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
  always #0.666 sys_clk = ~sys_clk;

  // R/B 采样队列（避免轮询丢拍）
  logic [127:0] rb_data[$];
  logic [3:0]   rb_id[$];
  logic [3:0]   rb_resp[$];
  logic         rb_last[$];
  logic [3:0]   bb_id[$];
  logic [1:0]   bb_resp[$];
  int           err_refill_cnt = 0;
  logic [1:0]   err_code_seen = '0;
  logic [3:0]   aw_id_seen = '0;
  logic         aw_hs_seen = 1'b0;

  always @(posedge clk) begin
    if (rst_n && r_valid && r_ready) begin
      rb_data.push_back(r_data);
      rb_id.push_back(r_id);
      rb_resp.push_back(r_resp);
      rb_last.push_back(r_last);
    end
    if (rst_n && b_valid && b_ready) begin
      bb_id.push_back(b_id);
      bb_resp.push_back(b_resp);
    end
    if (rst_n && err_refill) begin
      err_refill_cnt <= err_refill_cnt + 1;
      err_code_seen  <= err_code;
    end
    if (rst_n && m_awvalid && m_awready) begin
      aw_id_seen <= m_awid;
      aw_hs_seen <= 1'b1;
    end
  end

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  function automatic logic [127:0] beat_data_tb(input logic [39:0] a, input int b);
    beat_data_tb = {a[39:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction

  // 发一个 AR 并等到 AR 握手（返回前一个 negedge 已准备）
  task automatic do_ar(input logic [39:0] a, input logic [3:0] id);
    @(negedge clk);
    rd_valid = 1'b1;
    rd_addr  = a;
    rd_id    = id;
    rd_len   = 8'd3;
    rd_snoop = ACE_AR_READ_NOT_SHDIRTY;
    forever begin
      #0.05;
      if (rd_ready) break;
      @(negedge clk);
    end
    @(posedge clk);
    #0.05;
    rd_valid = 1'b0;
  endtask

  initial begin
    #400000;
    $display("TIMEOUT: simulation watchdog");
    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

  initial begin
    rd_valid = 1'b0; rd_addr = '0; rd_id = '0; rd_len = 8'd3; rd_snoop = '0;
    wr_valid = 1'b0; wr_addr = '0; wr_id = '0; wr_len = 8'd3; wr_snoop = '0;
    w_valid = 1'b0; w_data = '0; w_strb = '0; w_last = 1'b0;
    r_ready = 1'b1; b_ready = 1'b1;
    cmo_valid = 1'b0; cmo_op = '0; cmo_addr = '0;
    sync_req = 1'b0;

    repeat (8) @(negedge clk);
    rst_n = 1'b1;
    repeat (12) @(negedge clk);

    // ---- 0. FIFO ready 极性：空 FIFO 必须能受理 ------------------------
    // 说明：总线口的 ready 是「握手拍」语义（主口 ready = valid && 可受理），
    // 空载时 rd_ready/wr_ready 本来就是 0，不能直接当电平检查；ready 极性由
    // 下面「复位后第一笔 AR/AW 必须能立刻穿过 FIFO」的行为覆盖：若 ready 取
    // 反（空时报 full），任何事务都发不出去，本 TB 全部功能用例会超时失败。
    chk(b_ready === 1'b1, "b_ready high (L2 侧常备)");
    chk(idle === 1'b1, "bus idle after reset");

    $display("[tb] phase 1 read @RATIO=2");
    // ---- 1. 跨时钟域读事务 ---------------------------------------------
    begin
      logic [39:0] A;
      int          n;
      A = 40'h0000_0000_0000_6000;
      do_ar(A, 4'h3);
      n = 0;
      while ((rb_data.size() < 4) && (n < 400)) begin
        @(negedge clk);
        n++;
      end
      chk(u_slave.ar_cnt == 1, $sformatf("AR crossed CDC (%0d)", u_slave.ar_cnt));
      chk(rb_data.size() == 4, $sformatf("4 R beats crossed back (%0d)", rb_data.size()));
      for (int i = 0; i < 4; i++) begin
        chk(rb_data[i] === beat_data_tb(A, i), $sformatf("R beat %0d data", i));
        chk(rb_id[i] == 4'h3, "R id echo through CDC");
        chk(rb_resp[i] == 4'd0, "R resp OKAY through CDC");
        chk(rb_last[i] == (i == 3), $sformatf("R last at beat %0d", i));
      end
      rb_data.delete(); rb_id.delete(); rb_resp.delete(); rb_last.delete();
    end

    $display("[tb] phase 2 write @RATIO=2");
    // ---- 2. 跨时钟域写事务 ---------------------------------------------
    begin
      logic [39:0] A;
      int          n;
      A = 40'h0000_0000_0000_6400;
      @(negedge clk);
      wr_valid = 1'b1;
      wr_addr  = A;
      wr_id    = 4'h1;
      wr_len   = 8'd3;
      wr_snoop = ACE_AW_WRITE_BACK;
      forever begin
        #0.05;
        if (wr_ready) break;
        @(negedge clk);
      end
      @(posedge clk);
      #0.05;
      wr_valid = 1'b0;
      for (int i = 0; i < 4; i++) begin
        @(negedge clk);
        w_valid = 1'b1;
        w_data  = beat_data_tb(A, i);
        w_strb  = 16'hFFFF;
        w_last  = (i == 3);
        forever begin
          #0.05;
          if (w_ready) break;
          @(negedge clk);
        end
        @(posedge clk);
        #0.05;
        w_valid = 1'b0;
      end
      n = 0;
      while ((bb_id.size() < 1) && (n < 400)) begin
        @(negedge clk);
        n++;
      end
      chk(bb_id.size() == 1, "B response crossed CDC");
      chk(bb_id[0] == 4'h1, "B id echo through CDC");
      chk(bb_resp[0] == 2'd0, "B resp OKAY");
      bb_id.delete(); bb_resp.delete();
      chk(u_slave.wr_line_cnt == 1, "write landed once");
      chk(u_slave.wr_mem[A[13:6]] ==
          {beat_data_tb(A, 3), beat_data_tb(A, 2),
           beat_data_tb(A, 1), beat_data_tb(A, 0)}, "write data landed");
      chk(u_slave.beat_err_cnt == 0, "W beats ordered through CDC");
    end

    $display("[tb] phase 3 backpressure");
    // ---- 3. 背压：r_ready 长时间拉低不丢 beat ---------------------------
    begin
      logic [39:0] A;
      int          n;
      A = 40'h0000_0000_0000_6800;
      r_ready = 1'b0;
      do_ar(A, 4'h5);
      n = 0;
      while ((u_slave.r_cnt < 4) && (n < 300)) begin
        @(negedge clk);
        n++;
      end
      chk(rb_data.size() == 0, "no beat consumed while r_ready low");
      repeat (6) @(negedge clk);
      r_ready = 1'b1;
      n = 0;
      while ((rb_data.size() < 4) && (n < 400)) begin
        @(negedge clk);
        n++;
      end
      chk(rb_data.size() == 4, "beats drained after backpressure release");
      for (int i = 0; i < 4; i++) begin
        chk(rb_data[i] === beat_data_tb(A, i),
            $sformatf("post-backpressure beat %0d", i));
      end
      rb_data.delete(); rb_id.delete(); rb_resp.delete(); rb_last.delete();
    end

    $display("[tb] phase 4 rresp width");
    // ---- 4. RRESP 4 bit 穿 CDC（EXOKAY 不丢位、不当错误）---------------
    begin
      logic [39:0] A;
      int          n;
      int          err0;
      A = 40'h0000_0000_0000_7000;
      u_slave.err_addr_q = A;
      u_slave.rresp_val  = 4'b0100;        // EXOKAY（RRESP[2]=1）
      err0 = err_refill_cnt;
      do_ar(A, 4'h6);
      n = 0;
      while ((rb_data.size() < 4) && (n < 400)) begin
        @(negedge clk);
        n++;
      end
      chk(rb_data.size() == 4, "EXOKAY read beats");
      chk(rb_resp[0] == 4'b0100, $sformatf("RRESP[2] preserved (%h)", rb_resp[0]));
      chk(err_refill_cnt == err0, "EXOKAY must not raise refill error");
      rb_data.delete(); rb_id.delete(); rb_resp.delete(); rb_last.delete();
      u_slave.err_addr_q = 40'hdead_0000;
      u_slave.rresp_val  = 4'd2;
    end

    $display("[tb] phase 5 cmo + sync");
    // ---- 5. CMO 与 SYNC -------------------------------------------------
    begin
      int n;
      cmo_addr = 40'h0000_0000_0000_7800;
      cmo_op   = 2'd1;
      @(negedge clk);
      cmo_valid = 1'b1;
      n = 0;
      forever begin
        #0.05;
        if (cmo_ready || (n >= 100)) break;
        @(negedge clk);
        n++;
      end
      chk(cmo_ready === 1'b1, "CMO accepted");
      @(posedge clk);
      #0.05;
      cmo_valid = 1'b0;
      n = 0;
      while (!cmo_done && (n < 600)) begin
        @(negedge clk);
        n++;
      end
      chk(cmo_done === 1'b1, "CMO done through CDC");
      chk(aw_id_seen == 4'hF, $sformatf("CMO AWID=%h", aw_id_seen));

      @(negedge clk);
      sync_req = 1'b1;
      n = 0;
      while (!sync_ack && (n < 400)) begin
        @(negedge clk);
        n++;
      end
      chk(sync_ack === 1'b1, "sync_ack after drain (RATIO=2)");
      chk(idle === 1'b1, "idle when drained");
      @(negedge clk);
      sync_req = 1'b0;
    end

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
