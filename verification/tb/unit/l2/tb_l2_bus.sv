// tb_l2_bus.sv — 总线组 TB（ACE-lite 主口 + 时钟桥 RATIO=2 + CMO + SYNC + 错误映射）
//
// 覆盖
//   1) 读事务：AR 握手（ARSnoop=ReadNotSharedDirty、ARLEN=3）→ 4 beat R → 数据/LAST；
//   2) 写事务：AW + 4 W beat + B；
//   3) CMO：AW(AWSNOOP=CleanInvalid, ID=4'hF) + 空 W beat + B → cmo_done；
//   4) 读错误响应 → err_refill 脉冲与 err_code；
//   5) SYNC：sync_req 后等在飞事务排空再给 sync_ack。
`timescale 1ns/1ps

`include "tb_l2_axi_slave.svh"

module tb_l2_bus #(
    // 0 = 纯 AXI4（ACE 专属属性恒 0）；1 = ACE-lite（默认）
    parameter int BUSTYPE = 1
);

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

  // 说明：RATIO=1 旁路路径（L2 集成默认）；异步桥的 FIFO 由 tb_l2_bus_fifo 单独验证
  openpif_bus #(.BUSTYPE(BUSTYPE), .RATIO(1)) u_dut (
      .clk_i(clk), .sys_clk_i(clk), .rst_n_i(rst_n),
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

  // CPU 域 1.5 GHz，SYS 域半速（RATIO=2），同源
  always #0.333 clk = ~clk;
  always #0.666 sys_clk = ~sys_clk;

  // AR/AW 属性与错误脉冲的采样（属性在握手拍有效）
  logic [3:0] ar_snoop_seen = '0;
  logic [3:0] ar_cache_seen = '0;
  logic [1:0] ar_domain_seen = '0;
  logic [3:0] aw_id_seen = '0;
  logic [3:0] aw_snoop_seen = '0;
  logic [7:0] aw_len_seen = '0;
  int         err_refill_cnt = 0;
  logic [1:0] err_code_seen = '0;

  always @(posedge clk) begin
    if (rst_n && m_arvalid && m_arready) begin
      ar_snoop_seen  <= m_arsnoop;
      ar_cache_seen  <= m_arcache;
      ar_domain_seen <= m_ardomain;
    end
    if (rst_n && m_awvalid && m_awready) begin
      aw_id_seen    <= m_awid;
      aw_snoop_seen <= m_awsnoop;
      aw_len_seen   <= m_awlen;
    end
  end


  always @(posedge clk) begin
    if (rst_n && err_refill) begin
      err_refill_cnt <= err_refill_cnt + 1;
      err_code_seen  <= err_code;
    end
  end

  // ---- 非一致性档（BUSTYPE=0）的 ACE 常量检查（REQ-BUS-02/03）------------
  // AXI4 模式下 arsnoop/awsnoop/ardomain/awdomain 必须恒 0；任何一拍偏离即计错。
  int ace_attr_bad = 0;
  logic awbar_bad = 1'b0;
  always @(posedge clk) begin
    if (rst_n) begin
      if (BUSTYPE == 0) begin
        if ((m_arsnoop !== 4'd0) || (m_ardomain !== 2'd0) ||
            (m_awsnoop !== 4'd0) || (m_awdomain !== 2'd0)) begin
          ace_attr_bad <= ace_attr_bad + 1;
        end
      end
      if (m_awbar !== 3'b000) awbar_bad <= 1'b1;
    end
  end

  initial begin
    #200000;
    $display("TIMEOUT: simulation watchdog");
    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

  // R/B 响应队列（避免轮询丢拍）
  logic [127:0] rb_data[$];
  logic [3:0]   rb_id[$];
  logic [3:0]   rb_resp[$];
  logic         rb_last[$];
  logic [3:0]   bb_id[$];
  logic [1:0]   bb_resp[$];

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

  initial begin
    rd_valid = 1'b0; rd_addr = '0; rd_id = '0; rd_len = 8'd3; rd_snoop = '0;
    wr_valid = 1'b0; wr_addr = '0; wr_id = '0; wr_len = 8'd3; wr_snoop = '0;
    w_valid = 1'b0; w_data = '0; w_strb = '0; w_last = 1'b0;
    r_ready = 1'b1; b_ready = 1'b1;
    cmo_valid = 1'b0; cmo_op = '0; cmo_addr = '0;
    sync_req = 1'b0;

    repeat (8) @(negedge clk);
    rst_n = 1'b1;
    repeat (10) @(negedge clk);

    $display("[tb] phase 1 read");
    // ---- 1. 读事务 -----------------------------------------------------
    begin
      logic [39:0] A;
      int          n;
      int          beats;
      A = 40'h0000_0000_0000_2000;
      rd_snoop = ACE_AR_READ_NOT_SHDIRTY;
      @(negedge clk);
      rd_valid = 1'b1;
      rd_addr  = A;
      rd_id    = 4'h3;
      forever begin
        #0.05;
        if (rd_ready) break;
        @(negedge clk);
      end
      @(posedge clk);          // 握手拍
      @(negedge clk);
      rd_valid = 1'b0;

      chk(u_slave.ar_cnt == 1, $sformatf("one AR (%0d)", u_slave.ar_cnt));
      repeat (2) @(negedge clk);
      // AR 握手拍采样到的 ACE 属性（BUSTYPE=0 时 ACE 专属字段必须恒 0）
      if (BUSTYPE == 0) begin
        chk(ar_snoop_seen == 4'd0, $sformatf("AXI4 ARSNOOP=0 (%h)", ar_snoop_seen));
        chk(ar_cache_seen == BUS_CACHE_DEV, "AXI4 ARCACHE device");
        chk(ar_domain_seen == 2'd0, $sformatf("AXI4 ARDOMAIN=0 (%h)", ar_domain_seen));
      end else begin
        chk(ar_snoop_seen == ACE_AR_READ_NOT_SHDIRTY, "ARSNOOP ReadNotSharedDirty");
        chk(ar_cache_seen == BUS_CACHE_ALLOC, "ARCACHE allocate");
        chk(ar_domain_seen == ACE_DOMAIN_INNER_SHAREABLE, "ARDOMAIN inner shareable");
      end

      n = 0;
      while ((rb_data.size() < 4) && n < 400) begin
        @(negedge clk);
        n++;
      end
      chk(rb_data.size() == 4, $sformatf("read returned 4 beats (%0d)", rb_data.size()));
      for (int i = 0; i < 4; i++) begin
        chk(rb_data[i] === beat_data_tb(A, i), $sformatf("R beat %0d data", i));
        chk(rb_id[i] == 4'h3, "R id echo");
        chk(rb_resp[i] == 4'd0, "R resp OKAY");
        chk(rb_last[i] == (i == 3), $sformatf("R last at beat %0d", i));
      end
      rb_data.delete(); rb_id.delete(); rb_resp.delete(); rb_last.delete();
    end

    $display("[tb] phase 2 write");
    // ---- 2. 写事务 -----------------------------------------------------
    begin
      logic [39:0] A;
      A = 40'h0000_0000_0000_2400;
      @(negedge clk);
      wr_valid = 1'b1;
      wr_addr  = A;
      wr_id    = 4'h1;
      wr_snoop = ACE_AW_WRITE_BACK;
      forever begin
        #0.05;
        if (wr_ready) break;
        @(negedge clk);
      end
      @(posedge clk);
      @(negedge clk);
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
        @(negedge clk);
        w_valid = 1'b0;
      end
      begin
        int n;
        n = 0;
        while ((bb_id.size() < 1) && n < 400) begin
          @(negedge clk);
          n++;
        end
        chk(bb_id.size() == 1, "B response");
        chk(bb_id[0] == 4'h1, "B id echo");
        chk(bb_resp[0] == 2'd0, "B resp OKAY");
        bb_id.delete(); bb_resp.delete();
      end
      chk(u_slave.aw_cnt == 1, $sformatf("one AW (%0d)", u_slave.aw_cnt));
      chk(u_slave.w_cnt >= 4, "four W beats");
      chk(u_slave.wr_line_cnt == 1, "line landed once");
      chk(u_slave.wr_mem[A[13:6]] ==
          {beat_data_tb(A, 3), beat_data_tb(A, 2),
           beat_data_tb(A, 1), beat_data_tb(A, 0)}, "write data landed");
    end


    $display("[tb] phase 2b write-vs-cmo order");
    // ---- 2b. L2 写 burst 与 CMO 的空 W beat 不得交错（M-12）------------
    // W 通道没有 WID，AXI 要求 W 顺序与 AW 顺序一致：CMO 若在 L2 的 4 beat
    // burst 中间插入自己的空 beat，两笔写的数据会错配到对方地址。
    begin
      logic [39:0] A2, C2;
      int          n;
      A2 = 40'h0000_0000_0000_2C00;
      C2 = 40'h0000_0000_0000_2C40;
      @(negedge clk);
      wr_valid = 1'b1;
      wr_addr  = A2;
      wr_id    = 4'h4;
      wr_snoop = ACE_AW_WRITE_BACK;
      forever begin
        #0.05;
        if (wr_ready) break;
        @(negedge clk);
      end
      @(posedge clk);
      #0.05;
      wr_valid = 1'b0;
      // 发前 2 拍
      for (int i = 0; i < 2; i++) begin
        @(negedge clk);
        w_valid = 1'b1;
        w_data  = beat_data_tb(A2, i);
        w_strb  = 16'hFFFF;
        w_last  = 1'b0;
        forever begin
          #0.05;
          if (w_ready) break;
          @(negedge clk);
        end
        @(posedge clk);
        #0.05;
        w_valid = 1'b0;
      end
      // burst 中间拉起 CMO：它在 burst 结束前不得被受理
      cmo_addr = C2;
      cmo_op   = 2'd1;
      @(negedge clk);
      cmo_valid = 1'b1;
      repeat (3) @(negedge clk);
      chk(cmo_ready === 1'b0, "CMO must wait for in-flight L2 write burst");
      // 补完剩余 2 拍
      for (int i = 2; i < 4; i++) begin
        @(negedge clk);
        w_valid = 1'b1;
        w_data  = beat_data_tb(A2, i);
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
      chk(bb_id.size() == 1, "L2 write B response");
      chk(bb_id[0] == 4'h4, "L2 write B id echo");
      bb_id.delete(); bb_resp.delete();
      // burst 收齐后 CMO 才能进场
      n = 0;
      while (!cmo_done && (n < 400)) begin
        @(negedge clk);
        n++;
      end
      chk(cmo_done === 1'b1, "CMO proceeds after L2 burst drained");
      chk(aw_id_seen == 4'hF, $sformatf("CMO AWID after burst = %h", aw_id_seen));
      @(negedge clk);
      cmo_valid = 1'b0;
      repeat (4) @(negedge clk);
      chk(u_slave.wr_mem[A2[13:6]] ==
          {beat_data_tb(A2, 3), beat_data_tb(A2, 2),
           beat_data_tb(A2, 1), beat_data_tb(A2, 0)},
          "L2 write data not displaced by CMO beat");
      chk(u_slave.beat_err_cnt == 0,
          $sformatf("no W beat interleaving (%0d)", u_slave.beat_err_cnt));
    end

    $display("[tb] phase 3 cmo");
    // ---- 3. CMO --------------------------------------------------------
    begin
      int n;
      cmo_addr = 40'h0000_0000_0000_2800;
      cmo_op   = 2'd1;     // flush
      @(negedge clk);
      cmo_valid = 1'b1;
      n = 0;
      forever begin
        #0.05;
        if (cmo_ready || n >= 50) break;
        @(negedge clk);
        n++;
      end
      chk(cmo_ready === 1'b1, "CMO accepted");
      @(posedge clk);
      @(negedge clk);
      cmo_valid = 1'b0;
      n = 0;
      while (!cmo_done && n < 300) begin
        @(negedge clk);
        n++;
      end
      chk(cmo_done === 1'b1, "CMO done");
      chk(aw_id_seen == 4'hF, $sformatf("CMO AWID=%h", aw_id_seen));
      if (BUSTYPE == 0) begin
        chk(aw_snoop_seen == 4'd0, $sformatf("AXI4 AWSNOOP=0 (%h)", aw_snoop_seen));
      end else begin
        chk(aw_snoop_seen == ACE_AW_CLEAN_INVALID,
            $sformatf("CMO AWSNOOP=%h", aw_snoop_seen));
      end
      chk(aw_len_seen == 8'd0, "CMO AWLEN=0");
    end

    $display("[tb] phase 4 err");
    // ---- 4. 读错误 ------------------------------------------------------
    begin
      logic [39:0] A;
      int n;
      A = 40'h0000_0000_0000_3800;
      u_slave.err_addr_q = A;
      @(negedge clk);
      rd_valid = 1'b1;
      rd_addr  = A;
      rd_id    = 4'h2;
      while (!rd_ready) @(negedge clk);
      rd_valid = 1'b0;   // 握手已在前一个 posedge 完成
      n = 0;
      while (n < 200) begin
        @(negedge clk);
        n++;
        if (r_valid && r_ready) begin
          chk(r_resp == 4'd2, "SLVERR propagated on R");
          break;
        end
      end
      repeat (4) @(negedge clk);
      chk(err_refill_cnt >= 1, "err_refill pulsed");
      chk(err_code_seen == 2'd1, $sformatf("err_code SLVERR (%0d)", err_code_seen));
      u_slave.err_addr_q = 40'hdead_0000;
    end

    $display("[tb] phase 5 sync");
    // ---- 5. SYNC -------------------------------------------------------
    begin
      int n;
      @(negedge clk);
      sync_req = 1'b1;
      n = 0;
      while (!sync_ack && n < 200) begin
        @(negedge clk);
        n++;
      end
      chk(sync_ack === 1'b1, "sync_ack after drain");
      chk(idle === 1'b1, "idle when drained");
      @(negedge clk);
      sync_req = 1'b0;
    end

    $display("[tb] phase 6 attr constants");
    // ---- 6. 非一致性档的 ACE 属性 --------------------------------------
    chk(awbar_bad === 1'b0, "AWBAR constant 0");
    if (BUSTYPE == 0) begin
      chk(ace_attr_bad == 0,
          $sformatf("ACE attrs constant 0 over whole run (%0d bad cycles)",
                    ace_attr_bad));
      chk({m_arsnoop, m_ardomain, m_awsnoop, m_awdomain} === '0,
          "ACE attrs final value 0");
    end

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
