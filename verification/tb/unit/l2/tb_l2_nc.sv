// tb_l2_nc.sv — L2 的 NC 旁路通道（L2_OP_NC_LD/NC_ST）单元 TB
//
// 覆盖（I-45）
//   1) NC_ST 到 tohost(0x8000_1000)：总线出现单拍 AW（AWLEN=0/AWSIZE=3、专用 AWID）
//      + 1 拍 W（WLAST=1、只在高/低 8 B lane 上给 strobe）+ B → L1D 端口响应；
//      从端的 tohost 监视器看到 data=2（也就是 CoreMark 的 tohost 写能到总线）。
//   2) NC_LD 同址读回：AR（ARLEN=0）→ 单拍 R → 响应 [63:0] 是"含该访问的 8 B 块"。
//   3) NC 不分配：每次 NC 访问都重新发 AR（不会命中 L2 阵列）。
//   4) 普通 DRAM 写（L2_OP_WR，cacheable）：整条路径没有 AW（写分配只在 L2 内合并）。
//   5) pa[3]=1 的 NC 写（窄传输上 lane）+ NC 读回验证字节落位。
//   6) NC 与 cacheable miss 并发：两者的响应都不丢（owner 仲裁不死锁）。
//
// 从端模型复用 `verification/tb/core/openpif_core_axi_ram.sv`（真实按 WSTRB 字节落盘 + tohost/UART
// 监视），因此这里断言的是"AXI 上真的发生了什么"，而不是 L2 内部信号。
`timescale 1ns/1ps

module tb_l2_nc;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  localparam logic [63:0] BASE = 64'h0000_0000_8000_0000;
  localparam int unsigned MEM_BYTES = 1024 * 1024;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #0.333 clk = ~clk;

  // ---- L1D 端口 ----------------------------------------------------------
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

  // ---- 其它 CPU 侧端口（不用，保持空闲）----------------------------------
  logic          l1i_req_valid, l1i_req_ready;
  logic [33:0]   l1i_req_addr;
  logic [2:0]    l1i_req_id;
  logic          l1i_rsp_valid, l1i_rsp_ready;
  logic [511:0]  l1i_rsp_rdata;
  logic          l1i_rsp_err;
  logic [2:0]    l1i_rsp_id;
  logic          ciu_req_valid, ciu_req_ready;
  logic [1:0]    ciu_req_op;
  logic [39:0]   ciu_req_addr;
  logic          ciu_rsp_valid, ciu_rsp_ready;
  logic [1:0]    ciu_rsp_state;
  logic          ciu_rsp_hit;
  logic [511:0]  ciu_rsp_data;

  // ---- 状态 / 事件 -------------------------------------------------------
  logic          init_done, bypass, busy;
  logic          sync_req, sync_ack;   // SYNC 请求（电平）/ 总线 ack（单拍）
  logic          evt_hit, evt_miss, evt_conflict, evt_mshr_full, evt_refill;
  logic          evt_wb_err, evt_wb_dirty, evt_ecc_corr, evt_ecc_uncorr;
  logic          evt_pf_issue, evt_pf_useful;
  logic          err_refill, err_pf, err_wb, err_cmo;
  logic [1:0]    err_code;

  // ---- AXI 引脚 ----------------------------------------------------------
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

  // ---- 从端模型 ----------------------------------------------------------
  logic          tohost_we, uart_we, ram_err;
  logic [63:0]   tohost_data;
  logic [7:0]    uart_data;
  logic          pre_we;
  logic [63:0]   pre_addr, pre_data;
  logic [31:0]   peek_idx;
  logic [63:0]   peek_data;

  openpif_core_axi_ram #(
      .BASE     (BASE),
      .MEM_BYTES(MEM_BYTES)
  ) u_ram (
      .clk_i         (clk),
      .rst_n         (rst_n),
      .latency_i     (16'd1),
      .tohost_addr_i (64'h0000_0000_8000_1000),
      .s_arid        (m_arid),
      .s_araddr      ({24'd0, m_araddr}),
      .s_arlen       (m_arlen),
      .s_arsize      (m_arsize),
      .s_arburst     (m_arburst),
      .s_arvalid     (m_arvalid),
      .s_arready     (m_arready),
      .s_rid         (m_rid),
      .s_rdata       (m_rdata),
      .s_rresp       (m_rresp),
      .s_rlast       (m_rlast),
      .s_rvalid      (m_rvalid),
      .s_rready      (m_rready),
      .s_awid        (m_awid),
      .s_awaddr      ({24'd0, m_awaddr}),
      .s_awlen       (m_awlen),
      .s_awsize      (m_awsize),
      .s_awburst     (m_awburst),
      .s_awvalid     (m_awvalid),
      .s_awready     (m_awready),
      .s_wdata       (m_wdata),
      .s_wstrb       (m_wstrb),
      .s_wlast       (m_wlast),
      .s_wvalid      (m_wvalid),
      .s_wready      (m_wready),
      .s_bid         (m_bid),
      .s_bresp       (m_bresp),
      .s_bvalid      (m_bvalid),
      .s_bready      (m_bready),
      .tohost_we     (tohost_we),
      .tohost_data   (tohost_data),
      .uart_we       (uart_we),
      .uart_data     (uart_data),
      .err_o         (ram_err),
      .pre_we        (pre_we),
      .pre_addr      (pre_addr),
      .pre_data      (pre_data),
      .peek_idx      (peek_idx),
      .peek_data     (peek_data)
  );

  openpif_l2_top #(
      .BUSTYPE (0),        // 纯 AXI4（本 TB 不关心 ACE sniff 属性）
      .RATIO   (1)
  ) u_dut (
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
      .ciu_req_subop_i(2'd0),  // I-594：单测不用整表 CMO，显式接 0
      .ciu_rsp_valid_o(ciu_rsp_valid), .ciu_rsp_ready_i(ciu_rsp_ready),
      .ciu_rsp_state_o(ciu_rsp_state), .ciu_rsp_hit_o(ciu_rsp_hit),
      .ciu_rsp_data_o(ciu_rsp_data),
      .pf_en_i(1'b0),
      .sync_req_i(sync_req), .sync_ack_o(sync_ack),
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

  int pass = 0;
  int fail = 0;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin fail++; $display("FAIL: %s", msg); end
  endtask

  // ---- AXI 写侧监视（AW/W 记录 + 计数）-----------------------------------
  int           aw_cnt = 0;
  int           ar_cnt = 0;
  logic [39:0]  ar_addr_q;
  logic [39:0]  aw_addr_q;
  logic [3:0]   aw_id_q;
  logic [7:0]   aw_len_q;
  logic [2:0]   aw_size_q;
  logic [15:0]  w_strb_q;
  logic [127:0] w_data_q;
  int           w_cnt = 0;
  int           tohost_cnt = 0;
  logic [63:0]  tohost_val_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_cnt <= 0; ar_cnt <= 0; w_cnt <= 0; tohost_cnt <= 0;
    end else begin
      if (m_arvalid && m_arready) begin
        ar_cnt    <= ar_cnt + 1;
        ar_addr_q <= m_araddr;
      end
      if (m_awvalid && m_awready) begin
        aw_cnt     <= aw_cnt + 1;
        aw_addr_q  <= m_awaddr;
        aw_id_q    <= m_awid;
        aw_len_q   <= m_awlen;
        aw_size_q  <= m_awsize;
      end
      if (m_wvalid && m_wready) begin
        w_cnt     <= w_cnt + 1;
        w_strb_q  <= m_wstrb;
        w_data_q  <= m_wdata;
      end
      if (tohost_we) begin
        tohost_cnt   <= tohost_cnt + 1;
        tohost_val_q <= tohost_data;
      end
    end
  end

  // ---- L1D 请求 / 响应 ---------------------------------------------------
  task automatic l1d_issue(input logic [2:0] op, input logic [39:0] addr,
                           input logic [63:0] wd, input logic [7:0] ws,
                           input logic [3:0] id);
    int guard;
    @(negedge clk);
    l1d_req_valid = 1'b1;
    l1d_req_op    = op;
    l1d_req_addr  = addr;
    l1d_req_wdata = {192'd0, wd};
    l1d_req_wstrb = {24'd0, ws};
    l1d_req_id    = id;
    #0.05;
    guard = 0;
    while (!l1d_req_ready && guard < 5000) begin
      @(negedge clk);
      guard++;
    end
    if (guard >= 5000) begin
      fail++;
      $display("FAIL: request never accepted (op=%0d addr=%h)", op, addr);
      l1d_req_valid = 1'b0;
      disable l1d_issue;
    end
    @(posedge clk);
    #0.05;
    l1d_req_valid = 1'b0;
  endtask

  task automatic wait_l1d_rsp(output logic [511:0] data, output logic err,
                              output logic [3:0] id, output int n);
    n = 0;
    while (!l1d_rsp_valid && n < 2000) begin
      @(posedge clk);
      n++;
    end
    data = l1d_rsp_rdata;
    err  = l1d_rsp_err;
    id   = l1d_rsp_id;
    #0.05;
  endtask

  logic [511:0] rd;
  logic         rerr;
  logic [3:0]   rid;
  int           lat;
  int           a0, ar0, w0, t0;

  initial begin
    l1d_req_valid = 1'b0;
    l1d_req_op    = '0;
    l1d_req_addr  = '0;
    l1d_req_wdata = '0;
    l1d_req_wstrb = '0;
    l1d_req_id    = '0;
    l1d_rsp_ready = 1'b1;
    sync_req      = 1'b0;
    l1i_req_valid = 1'b0;
    l1i_req_addr  = '0;
    l1i_req_id    = '0;
    l1i_rsp_ready = 1'b1;
    ciu_req_valid = 1'b0;
    ciu_req_op    = '0;
    ciu_req_addr  = '0;
    ciu_rsp_ready = 1'b1;

    // DRAM 预置：0x8000_2010 = 全 0（NC 写/读回的对拍）
    pre_we   = 1'b0;
    pre_addr = '0;
    pre_data = '0;
    peek_idx = '0;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;

    begin
      int n;
      n = 0;
      while (!init_done && n < 200000) begin
        @(negedge clk);
        n++;
      end
      chk(init_done === 1'b1, $sformatf("init_done within %0d cycles", n));
    end

    // =====================================================================
    // 1) NC_ST -> tohost 0x8000_1000：AXI 上有单拍 AW/W/B，从端看到 data=2
    // =====================================================================
    a0 = aw_cnt; w0 = w_cnt; t0 = tohost_cnt;
    l1d_issue(L2_OP_NC_ST, 40'h00_8000_1000, 64'd2, 8'hFF, 4'h1);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(aw_cnt == a0 + 1, "NC_ST issues exactly one AW");
    chk(aw_addr_q == 40'h00_8000_1000, "AW address is the tohost address");
    chk(aw_len_q == 8'd0, "NC_ST AWLEN=0 (single beat)");
    // 总线主的 AxSIZE 固定 3'b100（16 B/beat），因此单拍事务地址必须 16 B 对齐，
    // 窄传输用 WSTRB 选字节（AXI4 窄传输规则）。
    chk(aw_size_q == 3'd4, "NC_ST AWSIZE=4 (16 B/beat, narrow via WSTRB)");
    chk(aw_id_q == L2_NC_BUS_WR_ID, "NC_ST uses the dedicated NC AWID");
    chk(w_cnt == w0 + 1, "NC_ST issues exactly one W beat");
    chk(w_strb_q == 16'h00FF, "NC_ST WSTRB lands in the low 8B lane for addr[3]=0");
    chk(tohost_cnt == t0 + 1 && tohost_val_q == 64'd2,
        "tohost monitor sees data=2 from the NC store");
    chk(rid == 4'h1, "NC_ST response echoes the L1D request id");

    // =====================================================================
    // 2) NC_LD 同址：单拍 AR/R，返回 8 B 块；再次访问仍要 AR（不分配）
    // =====================================================================
    ar0 = ar_cnt;
    l1d_issue(L2_OP_NC_LD, 40'h00_8000_1000, 64'd0, 8'h00, 4'h1);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(ar_cnt == ar0 + 1, "NC_LD issues exactly one AR");
    // 设备/MMIO 寄存器副作用按**精确字节地址**译码（PLIC claim 0x…200004、
    // timer read-clear、UART）：NC 读的 ARADDR 不得做 16 B 对齐下压。
    chk(ar_addr_q == 40'h00_8000_1000, "NC_LD AR address is exact");
    chk(rd[63:0] == 64'd2, "NC_LD reads back the stored 8B block");
    chk(!rerr, "NC_LD no error");
    chk(rid == 4'h1, "NC_LD response echoes the L1D request id");

    l1d_issue(L2_OP_NC_LD, 40'h00_8000_1000, 64'd0, 8'h00, 4'h2);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(ar_cnt == ar0 + 2, "second NC_LD re-reads the bus (no allocation)");
    chk(rid == 4'h2, "second NC_LD id echo");

    // =====================================================================
    // 3) cacheable 写（L2_OP_WR）到 DRAM：不得产生 AW
    // =====================================================================
    a0 = aw_cnt;
    l1d_issue(L2_OP_WR, 40'h00_8000_2000, 64'h1111_2222_3333_4444, 8'hFF, 4'h3);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(aw_cnt == a0, "cacheable WR stays in L2 (no AW on the bus)");

    // =====================================================================
    // 4) NC 写 + NC 读回（DRAM 区，addr[3]=0）
    // =====================================================================
    a0 = aw_cnt;
    l1d_issue(L2_OP_NC_ST, 40'h00_8000_2010, 64'hA5, 8'h01, 4'h1);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(aw_cnt == a0 + 1, "DRAM NC_ST issues an AW");
    chk(aw_addr_q == 40'h00_8000_2010, "DRAM NC_ST AW address");
    l1d_issue(L2_OP_NC_LD, 40'h00_8000_2010, 64'd0, 8'h00, 4'h1);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(rd[7:0] == 8'hA5, "byte written by NC_ST read back by NC_LD");

    // =====================================================================
    // 5) addr[3]=1 的 NC 写：strobe/data 必须落在高 8 B lane
    // =====================================================================
    a0 = aw_cnt; w0 = w_cnt;
    l1d_issue(L2_OP_NC_ST, 40'h00_8000_2018, 64'hDEAD_BEEF, 8'h0F, 4'h1);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(aw_cnt == a0 + 1, "NC_ST addr[3]=1 issues an AW");
    chk(aw_addr_q == 40'h00_8000_2010, "addr[3]=1 AW address is the 16B-aligned word");
    chk(w_strb_q == 16'h0F00, "addr[3]=1 WSTRB uses the high 8B lane");
    chk(w_data_q[95:64] == 32'hDEAD_BEEF, "addr[3]=1 W data placed in the high lane");
    l1d_issue(L2_OP_NC_LD, 40'h00_8000_2018, 64'd0, 8'h00, 4'h1);
    wait_l1d_rsp(rd, rerr, rid, lat);
    chk(ar_addr_q == 40'h00_8000_2018, "addr[3]=1 NC_LD AR address is exact");
    chk(rd[63:0] == {32'h0000_0000, 32'hDEAD_BEEF},
        "NC_LD at addr[3]=1 returns the high-lane block");

    // =====================================================================
    // 6) NC 与 cacheable miss 并发：两个响应都不丢（owner 仲裁不死锁）
    // =====================================================================
    l1d_issue(L2_OP_RD, 40'h00_8000_4000, 64'd0, 8'h00, 4'h5);   // 冷 miss
    l1d_issue(L2_OP_NC_ST, 40'h00_8000_1000, 64'd3, 8'hFF, 4'h1); // 紧跟一笔 NC 写
    // 两笔响应（顺序不定）：先收一个，再收一个
    begin
      int got_n;
      int guard;
      logic [3:0] ids_seen [2];
      got_n = 0;
      guard = 0;
      while (got_n < 2 && guard < 4000) begin
        @(posedge clk);
        if (l1d_rsp_valid) begin
          ids_seen[got_n] = l1d_rsp_id;
          got_n++;
        end
        guard++;
      end
      chk(got_n == 2, "both concurrent responses delivered");
      chk(ids_seen[0] == 4'h5 || ids_seen[1] == 4'h5, "cacheable miss response delivered");
      chk(ids_seen[0] == 4'h1 || ids_seen[1] == 4'h1, "NC response delivered");
    end
    chk(tohost_val_q == 64'd3, "concurrent NC store updated tohost to 3");

    // =====================================================================
    // 7) SYNC 电平与 NC 写并发（I-125）：CPU 的 `sync_req` 是电平，会一直保持到
    //    本地 barrier 排空；而 L2 的 bus sync 会让总线主口 `aw_ok` 关门。旧实现
    //    每个 ack 后立刻重新发 sync ⇒ AW 长期不授理，NC 写拿不到 B、SQ 排不空、
    //    barrier 永不完成（官方 plic_int / i100_unalign 的 printf 第 2 笔起无 B）。
    //    判据：`sync_req` 保持期间连发 3 笔 NC_ST，每笔都在有限拍内完成且各
    //    对应一个 AW；`sync_req` 重新拉低再拉高后必须能产生新的一次 ack。
    // =====================================================================
    begin
      int n;
      @(negedge clk);
      sync_req = 1'b1;
      n = 0;
      while (!sync_ack && n < 2000) begin @(posedge clk); n++; end
      chk(sync_ack === 1'b1, "sync_ack pulse after sync_req rise");
      for (int k = 0; k < 3; k++) begin
        a0 = aw_cnt;
        l1d_issue(L2_OP_NC_ST, 40'h00_8000_1000, 64'(16 + k), 8'hFF, 4'h1);
        wait_l1d_rsp(rd, rerr, rid, lat);
        chk(lat < 2000,
            $sformatf("NC_ST #%0d completes while sync_req is held (lat=%0d)", k, lat));
        chk(aw_cnt == a0 + 1,
            $sformatf("NC_ST #%0d issues exactly one AW under sync hold", k));
      end
      // 电平撤销后再来一次：每"一个新的请求电平"仍须各发一次 bus sync。
      @(negedge clk); sync_req = 1'b0;
      repeat (4) @(posedge clk);
      @(negedge clk); sync_req = 1'b1;
      n = 0;
      while (!sync_ack && n < 2000) begin @(posedge clk); n++; end
      chk(sync_ack === 1'b1, "a new sync_req level issues a new bus sync");
      @(negedge clk); sync_req = 1'b0;
      repeat (4) @(posedge clk);
    end

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

  initial begin
    #2000000;
    $display("TIMEOUT");
    $finish;
  end

endmodule
