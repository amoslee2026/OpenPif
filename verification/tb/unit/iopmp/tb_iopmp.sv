// =============================================================================
// 文件: verification/tb/unit/iopmp/tb_iopmp.sv
// TB: tb_iopmp — openpif_iopmp_top 单元回归（IOPMP 1.0 子集）
//
// 结构
//   * DUT：openpif_iopmp_top（配置面 + 检查器 + AXI 过滤器）；
//   * CSR 驱动：AXI4-Lite 主（`s_*`）；
//   * 被保护 master：AXI4 主口（`c_*`），可指定 src_id / 地址 / burst / prot；
//   * 下游从设备：单笔在途 AXI4 内存模型（`m_*`），记录 AR/AW/W 次数用于验证
//     「被拒事务不下发」。
//
// 覆盖
//   1. 复位值（VERSION/ENTRYNUM/HWCFG0/CFG/ERRCFG/ERRINFO/MD）
//   2. CFG.en=0 旁路（任意 source / 地址都放行）
//   3. NAPOT 允许读/写；TOR 链允许；EXACT4K 允许
//   4. 默认拒绝、MD 越域、权限不足（R/W/X 分别覆盖）
//   5. burst 区间：同 key 放行 / 跨 4 KiB 拒绝
//   6. 被拒事务不下发（下游 AR/AW 计数不变），本地回 DECERR / SLVERR
//   7. 被拒读的 R 拍数/RLAST 正确；被拒写吸收 W 拍后回 B
//   8. ERRINFO/ERRADDR 快照字段 + 中断电平 + W1C 清除
//   9. CFG.lock / 条目 L 位冻结写
//
// 判据：`RESULT tb_iopmp PASS`（run.sh 同时检查退出码）
// =============================================================================
`timescale 1ns/1ps

module tb_iopmp;
  import openpif_iopmp_pkg::*;

  localparam int unsigned ADDR_W  = 40;
  localparam int unsigned DATA_W  = 64;
  localparam int unsigned ID_W    = 4;
  localparam int unsigned MD_NUM  = 4;
  localparam int unsigned EPM     = 4;      // ENTRY_PER_MD
  localparam int unsigned SRC_N   = 8;
  localparam int unsigned ENTRY_N = MD_NUM * EPM;
  localparam int unsigned STRB_W  = DATA_W / 8;

  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [1:0] RESP_DECERR = 2'b11;

  // ---- 时钟 / 复位 ---------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- DUT 端口 ------------------------------------------------------------
  logic [11:0]      s_awaddr;
  logic             s_awvalid;
  logic             s_awready;
  logic [31:0]      s_wdata;
  logic [3:0]       s_wstrb;
  logic             s_wvalid;
  logic             s_wready;
  logic [1:0]       s_bresp;
  logic             s_bvalid;
  logic             s_bready;
  logic [11:0]      s_araddr;
  logic             s_arvalid;
  logic             s_arready;
  logic [31:0]      s_rdata;
  logic [1:0]       s_rresp;
  logic             s_rvalid;
  logic             s_rready;

  logic [ID_W-1:0]       c_arid;
  logic [ADDR_W-1:0]     c_araddr;
  logic [7:0]            c_arlen;
  logic [2:0]            c_arsize;
  logic [1:0]            c_arburst;
  logic                  c_arlock;
  logic [3:0]            c_arcache;
  logic [2:0]            c_arprot;
  logic [1:0]            c_ardomain;
  logic [3:0]            c_arsnoop;
  logic                  c_arvalid;
  logic                  c_arready;
  logic [ID_W-1:0]       c_rid;
  logic [DATA_W-1:0]     c_rdata;
  logic [1:0]            c_rresp;
  logic                  c_rlast;
  logic                  c_rvalid;
  logic                  c_rready;

  logic [ID_W-1:0]       c_awid;
  logic [ADDR_W-1:0]     c_awaddr;
  logic [7:0]            c_awlen;
  logic [2:0]            c_awsize;
  logic [1:0]            c_awburst;
  logic                  c_awlock;
  logic [3:0]            c_awcache;
  logic [2:0]            c_awprot;
  logic [2:0]            c_awbar;
  logic [1:0]            c_awdomain;
  logic [3:0]            c_awsnoop;
  logic                  c_awvalid;
  logic                  c_awready;
  logic [DATA_W-1:0]     c_wdata;
  logic [STRB_W-1:0]     c_wstrb;
  logic                  c_wlast;
  logic                  c_wvalid;
  logic                  c_wready;
  logic [ID_W-1:0]       c_bid;
  logic [1:0]            c_bresp;
  logic                  c_bvalid;
  logic                  c_bready;

  logic [ID_W-1:0]       m_arid;
  logic [ADDR_W-1:0]     m_araddr;
  logic [7:0]            m_arlen;
  logic [2:0]            m_arsize;
  logic [1:0]            m_arburst;
  logic                  m_arlock;
  logic [3:0]            m_arcache;
  logic [2:0]            m_arprot;
  logic [1:0]            m_ardomain;
  logic [3:0]            m_arsnoop;
  logic                  m_arvalid;
  logic                  m_arready;
  logic [ID_W-1:0]       m_rid;
  logic [DATA_W-1:0]     m_rdata;
  logic [1:0]            m_rresp;
  logic                  m_rlast;
  logic                  m_rvalid;
  logic                  m_rready;

  logic [ID_W-1:0]       m_awid;
  logic [ADDR_W-1:0]     m_awaddr;
  logic [7:0]            m_awlen;
  logic [2:0]            m_awsize;
  logic [1:0]            m_awburst;
  logic                  m_awlock;
  logic [3:0]            m_awcache;
  logic [2:0]            m_awprot;
  logic [2:0]            m_awbar;
  logic [1:0]            m_awdomain;
  logic [3:0]            m_awsnoop;
  logic                  m_awvalid;
  logic                  m_awready;
  logic [DATA_W-1:0]     m_wdata;
  logic [STRB_W-1:0]     m_wstrb;
  logic                  m_wlast;
  logic                  m_wvalid;
  logic                  m_wready;
  logic [ID_W-1:0]       m_bid;
  logic [1:0]            m_bresp;
  logic                  m_bvalid;
  logic                  m_bready;

  logic [2:0]       src_id;
  logic             irq;

  // ---- 计分板 --------------------------------------------------------------
  int errs   = 0;
  int checks = 0;

  task automatic chk(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errs++;
      $display("[%0t] FAIL: %s", $time, msg);
    end
  endtask

  task automatic chk_eq32(input logic [31:0] got, input logic [31:0] exp,
                          input string msg);
    checks++;
    if (got !== exp) begin
      errs++;
      $display("[%0t] FAIL: %s got=0x%08h exp=0x%08h", $time, msg, got, exp);
    end
  endtask

  // ---- DUT ----------------------------------------------------------------
  openpif_iopmp_top #(
    .ADDR_W       (ADDR_W),
    .DATA_W       (DATA_W),
    .ID_W         (ID_W),
    .MD_NUM       (MD_NUM),
    .ENTRY_PER_MD (EPM),
    .SRC_N        (SRC_N)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (s_awaddr), .s_awvalid (s_awvalid), .s_awready (s_awready),
    .s_wdata  (s_wdata),  .s_wstrb   (s_wstrb),   .s_wvalid  (s_wvalid),
    .s_wready (s_wready), .s_bresp   (s_bresp),   .s_bvalid  (s_bvalid),
    .s_bready (s_bready),
    .s_araddr (s_araddr), .s_arvalid (s_arvalid), .s_arready (s_arready),
    .s_rdata  (s_rdata),  .s_rresp   (s_rresp),   .s_rvalid  (s_rvalid),
    .s_rready (s_rready),
    .c_arid   (c_arid),   .c_araddr  (c_araddr),  .c_arlen   (c_arlen),
    .c_arsize (c_arsize), .c_arburst (c_arburst), .c_arlock  (c_arlock),
    .c_arcache(c_arcache),.c_arprot  (c_arprot),  .c_ardomain(c_ardomain),
    .c_arsnoop(c_arsnoop),.c_arvalid (c_arvalid), .c_arready (c_arready),
    .c_rid    (c_rid),    .c_rdata   (c_rdata),   .c_rresp   (c_rresp),
    .c_rlast  (c_rlast),  .c_rvalid  (c_rvalid),  .c_rready  (c_rready),
    .c_awid   (c_awid),   .c_awaddr  (c_awaddr),  .c_awlen   (c_awlen),
    .c_awsize (c_awsize), .c_awburst (c_awburst), .c_awlock  (c_awlock),
    .c_awcache(c_awcache),.c_awprot  (c_awprot),  .c_awbar   (c_awbar),
    .c_awdomain(c_awdomain), .c_awsnoop(c_awsnoop),
    .c_awvalid(c_awvalid),.c_awready (c_awready),
    .c_wdata  (c_wdata),  .c_wstrb   (c_wstrb),   .c_wlast   (c_wlast),
    .c_wvalid (c_wvalid), .c_wready  (c_wready),
    .c_bid    (c_bid),    .c_bresp   (c_bresp),   .c_bvalid  (c_bvalid),
    .c_bready (c_bready),
    .m_arid   (m_arid),   .m_araddr  (m_araddr),  .m_arlen   (m_arlen),
    .m_arsize (m_arsize), .m_arburst (m_arburst), .m_arlock  (m_arlock),
    .m_arcache(m_arcache),.m_arprot  (m_arprot),  .m_ardomain(m_ardomain),
    .m_arsnoop(m_arsnoop),.m_arvalid (m_arvalid), .m_arready (m_arready),
    .m_rid    (m_rid),    .m_rdata   (m_rdata),   .m_rresp   (m_rresp),
    .m_rlast  (m_rlast),  .m_rvalid  (m_rvalid),  .m_rready  (m_rready),
    .m_awid   (m_awid),   .m_awaddr  (m_awaddr),  .m_awlen   (m_awlen),
    .m_awsize (m_awsize), .m_awburst (m_awburst), .m_awlock  (m_awlock),
    .m_awcache(m_awcache),.m_awprot  (m_awprot),  .m_awbar   (m_awbar),
    .m_awdomain(m_awdomain), .m_awsnoop(m_awsnoop),
    .m_awvalid(m_awvalid),.m_awready (m_awready),
    .m_wdata  (m_wdata),  .m_wstrb   (m_wstrb),   .m_wlast   (m_wlast),
    .m_wvalid (m_wvalid), .m_wready  (m_wready),
    .m_bid    (m_bid),    .m_bresp   (m_bresp),   .m_bvalid  (m_bvalid),
    .m_bready (m_bready),
    .src_id_i (src_id),
    .irq_o    (irq)
  );

  // ===========================================================================
  // 下游从设备：单笔在途 AXI4 内存模型
  // ===========================================================================
  logic             sl_r_pend;
  logic             sl_b_pend;
  logic [ID_W-1:0]  sl_r_id;
  logic [ID_W-1:0]  sl_w_id;
  logic [ID_W-1:0]  sl_b_id;
  logic [7:0]       sl_r_len;
  logic [7:0]       sl_r_cnt;
  logic [ADDR_W-1:0] sl_r_addr;

  int m_ar_seen = 0;
  int m_aw_seen = 0;
  int m_w_beats = 0;
  int m_b_seen  = 0;

  function automatic logic [DATA_W-1:0] rdata_pat(input logic [ADDR_W-1:0] a,
                                                  input logic [7:0] c);
    rdata_pat = {32'hDEAD_0000 | {24'h0, c}, a[31:0]};
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sl_r_pend <= 1'b0;
      sl_b_pend <= 1'b0;
      sl_r_id   <= '0;
      sl_w_id   <= '0;
      sl_b_id   <= '0;
      sl_r_len  <= '0;
      sl_r_cnt  <= '0;
      sl_r_addr <= '0;
    end else begin
      // 读：收到 AR 后逐拍回 R
      if (m_arvalid && m_arready) begin
        m_ar_seen <= m_ar_seen + 1;
        sl_r_id   <= m_arid;
        sl_r_addr <= m_araddr;
        sl_r_len  <= m_arlen;
        sl_r_cnt  <= 8'h0;
        sl_r_pend <= 1'b1;
      end else if (sl_r_pend && m_rvalid && m_rready) begin
        if (m_rlast) sl_r_pend <= 1'b0;
        else         sl_r_cnt  <= sl_r_cnt + 8'h1;
      end
      // 写：AW 锁 ID；W 末拍回 B
      if (m_awvalid && m_awready) begin
        m_aw_seen <= m_aw_seen + 1;
        sl_w_id   <= m_awid;
      end
      if (m_wvalid && m_wready) begin
        m_w_beats <= m_w_beats + 1;
        if (m_wlast) begin
          sl_b_pend <= 1'b1;
          sl_b_id   <= sl_w_id;
        end
      end
      if (sl_b_pend && m_bvalid && m_bready) begin
        m_b_seen  <= m_b_seen + 1;
        sl_b_pend <= 1'b0;
      end
    end
  end

  assign m_arready = ~sl_r_pend;
  assign m_awready = ~sl_b_pend;
  assign m_wready  = 1'b1;
  assign m_rvalid  = sl_r_pend;
  assign m_rid     = sl_r_id;
  assign m_rdata   = rdata_pat(sl_r_addr, sl_r_cnt);
  assign m_rresp   = RESP_OKAY;
  assign m_rlast   = (sl_r_cnt == sl_r_len);
  assign m_bvalid  = sl_b_pend;
  assign m_bid     = sl_b_id;
  assign m_bresp   = RESP_OKAY;

  // ===========================================================================
  // CSR（AXI4-Lite）驱动
  // ===========================================================================
  task automatic csr_wr(input logic [11:0] a, input logic [31:0] d);
    @(negedge clk);
    s_awaddr  = a;
    s_awvalid = 1'b1;
    s_wdata   = d;
    s_wstrb   = 4'hF;
    s_wvalid  = 1'b1;
    s_bready  = 1'b1;
    do begin
      @(posedge clk);
      if (s_awvalid && s_awready) s_awvalid <= 1'b0;
      if (s_wvalid  && s_wready)  s_wvalid  <= 1'b0;
    end while (s_awvalid || s_wvalid);
    @(posedge clk);
    while (!s_bvalid) @(posedge clk);
    @(negedge clk);
    s_bready  = 1'b0;
    s_awvalid = 1'b0;
    s_wvalid  = 1'b0;
  endtask

  task automatic csr_rd(input logic [11:0] a, output logic [31:0] d);
    @(negedge clk);
    s_araddr  = a;
    s_arvalid = 1'b1;
    s_rready  = 1'b1;
    @(posedge clk);
    while (!(s_arvalid && s_arready)) @(posedge clk);
    s_arvalid <= 1'b0;
    @(posedge clk);
    while (!s_rvalid) @(posedge clk);
    d = s_rdata;
    @(negedge clk);
    s_rready  = 1'b0;
    s_arvalid = 1'b0;
  endtask

  // ===========================================================================
  // 被保护 master（AXI4 主口）驱动
  // ===========================================================================
  task automatic axi_rd(input logic [ADDR_W-1:0] addr,
                        input logic [7:0]        len,
                        input logic [2:0]        size,
                        input logic [2:0]        prot,
                        output logic [1:0]       resp,
                        output int               beats);
    @(negedge clk);
    c_araddr  = addr;
    c_arlen   = len;
    c_arsize  = size;
    c_arburst = 2'b01;
    c_arid    = 4'h5;
    c_arprot  = prot;
    c_arvalid = 1'b1;
    c_rready  = 1'b1;
    @(posedge clk);
    while (!(c_arvalid && c_arready)) @(posedge clk);
    c_arvalid <= 1'b0;
    resp       = RESP_OKAY;
    beats      = 0;
    forever begin
      @(posedge clk);
      if (c_rvalid && c_rready) begin
        if (c_rresp != RESP_OKAY) resp = c_rresp;
        beats = beats + 1;
        if (c_rlast) break;
      end
    end
    @(negedge clk);
    c_rready  = 1'b0;
    c_arvalid = 1'b0;
  endtask

  task automatic axi_wr(input logic [ADDR_W-1:0] addr,
                        input logic [7:0]        len,
                        input logic [2:0]        size,
                        input logic [2:0]        prot,
                        output logic [1:0]       resp);
    @(negedge clk);
    c_awaddr  = addr;
    c_awlen   = len;
    c_awsize  = size;
    c_awburst = 2'b01;
    c_awid    = 4'h6;
    c_awprot  = prot;
    c_awvalid = 1'b1;
    @(posedge clk);
    while (!(c_awvalid && c_awready)) @(posedge clk);
    c_awvalid <= 1'b0;
    for (int b = 0; b <= int'(len); b++) begin
      @(negedge clk);
      c_wdata  = {32'hBEEF_0000, addr[31:0]} + 64'(b);
      c_wstrb  = {STRB_W{1'b1}};
      c_wlast  = (b == int'(len));
      c_wvalid = 1'b1;
      @(posedge clk);
      while (!(c_wvalid && c_wready)) @(posedge clk);
      c_wvalid <= 1'b0;
    end
    @(negedge clk);
    c_bready = 1'b1;
    @(posedge clk);
    while (!c_bvalid) @(posedge clk);
    resp = c_bresp;
    @(negedge clk);
    c_bready = 1'b0;
  endtask

  // ===========================================================================
  // 用例
  // ===========================================================================
  logic [31:0] d;
  logic [1:0]  resp;
  int          beats;
  int          ar0, aw0;

  task automatic ent_wr(input int idx, input logic [31:0] cfg,
                        input logic [31:0] addr, input logic [31:0] en);
    csr_wr(12'h100 + 12'(idx*16) + 12'h0, cfg);
    csr_wr(12'h100 + 12'(idx*16) + 12'h4, addr);
    csr_wr(12'h100 + 12'(idx*16) + 12'h8, en);
  endtask

  localparam logic [1:0] A_OFF   = 2'd0;
  localparam logic [1:0] A_TOR   = 2'd1;
  localparam logic [1:0] A_EXACT4K = 2'd2;   // 4 KiB key 精确（非 PMP NA4=4 B）
  localparam logic [1:0] A_NAPOT = 2'd3;

  // cfg 组装：A[4:3] | X | W | R
  function automatic logic [31:0] ecfg(input logic [1:0] a,
                                       input bit r, input bit w, input bit x);
    logic [31:0] v;
    v      = 32'h0;
    v[1:0] = {w, r};
    v[2]   = x;
    v[4:3] = a;
    ecfg   = v;
  endfunction

  initial begin
    s_awaddr = '0; s_awvalid = 1'b0; s_wdata = '0; s_wstrb = '0;
    s_wvalid = 1'b0; s_bready = 1'b0;
    s_araddr = '0; s_arvalid = 1'b0; s_rready = 1'b0;
    c_arid = '0; c_araddr = '0; c_arlen = '0; c_arsize = '0; c_arburst = '0;
    c_arlock = 1'b0; c_arcache = '0; c_arprot = '0; c_ardomain = '0;
    c_arsnoop = '0; c_arvalid = 1'b0; c_rready = 1'b0;
    c_awid = '0; c_awaddr = '0; c_awlen = '0; c_awsize = '0; c_awburst = '0;
    c_awlock = 1'b0; c_awcache = '0; c_awprot = '0; c_awbar = '0;
    c_awdomain = '0; c_awsnoop = '0; c_awvalid = 1'b0;
    c_wdata = '0; c_wstrb = '0; c_wlast = 1'b0; c_wvalid = 1'b0; c_bready = 1'b0;
    src_id = 3'd0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---- 1. 复位值 ---------------------------------------------------------
    $display("== phase 1: reset values ==");
    csr_rd(IOPMP_VERSION_OFF, d);  chk_eq32(d, 32'h0001_0000, "VERSION");
    csr_rd(IOPMP_ENTRYNUM_OFF, d); chk_eq32(d, 32'(ENTRY_N), "ENTRYNUM");
    csr_rd(IOPMP_HWCFG0_OFF, d);
    chk_eq32(d, {8'(ADDR_W), 8'(SRC_N), 8'(EPM), 8'(MD_NUM)}, "HWCFG0");
    csr_rd(IOPMP_CFG_OFF, d);     chk_eq32(d, 32'h0, "CFG reset");
    csr_rd(IOPMP_ERRCFG_OFF, d);  chk_eq32(d, 32'h0, "ERRCFG reset");
    csr_rd(IOPMP_ERRINFO_OFF, d); chk_eq32(d, 32'h0, "ERRINFO reset");
    csr_rd(IOPMP_MD_OFF, d);      chk_eq32(d, 32'h0, "MD reset");

    // ---- 2. CFG.en=0 旁路 --------------------------------------------------
    $display("== phase 2: bypass (en=0) ==");
    src_id = 3'd3;
    ar0 = m_ar_seen;
    axi_rd(40'h0000_3000, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_OKAY, "bypass: read should pass");
    chk(beats == 1, "bypass: 1 beat");
    chk(m_ar_seen == ar0 + 1, "bypass: AR reached downstream");

    // ---- 3. 编程规则 -------------------------------------------------------
    $display("== phase 3: program rules ==");
    csr_wr(IOPMP_CFG_OFF, 32'h1);                     // en=1
    csr_wr(IOPMP_MDCFG_BASE + 12'h0, 32'h10);         // MD0: 0x0000..0x0FFF
    csr_wr(IOPMP_MDCFG_BASE + 12'h4, 32'h20);         // MD1: 0x1000..0x1FFF
    csr_wr(IOPMP_MDCFG_BASE + 12'h8, 32'h30);         // MD2: 0x2000..0x2FFF
    csr_wr(IOPMP_MDCFG_BASE + 12'hC, 32'hFFFF_FFFF);  // MD3: 其余
    csr_wr(IOPMP_MD_OFF, 32'h3210);                   // src0→MD0 … src3→MD3

    // MD0 j0: NAPOT key 0x7（i=3 个尾 1 → 16 个 256 B key = 4 KiB，0x0000..0x0FFF）
    ent_wr(0, ecfg(A_NAPOT, 1'b1, 1'b1, 1'b0), 32'h0000_0007, 32'h1);
    // MD1 j0/j1: TOR 链 top=0x10 / 0x18 → 0x1000..0x17FF 可读写，仅 src1
    ent_wr(4, ecfg(A_TOR, 1'b1, 1'b1, 1'b0), 32'h0000_0010, 32'h2);
    ent_wr(5, ecfg(A_TOR, 1'b1, 1'b1, 1'b0), 32'h0000_0018, 32'h2);
    // MD1 j2: OFF（0x1800..0x1FFF 落空 → 默认拒绝），仅 src1
    ent_wr(6, ecfg(A_OFF, 1'b1, 1'b1, 1'b0), 32'h0000_0020, 32'h2);
    // MD2 j0: EXACT4K 0x2000，仅 X（取指），仅 src2
    ent_wr(8, ecfg(A_EXACT4K, 1'b0, 1'b0, 1'b1), 32'h0000_0020, 32'h4);
    // MD2 j1: EXACT4K 0x2100，仅 R，仅 src2
    ent_wr(9, ecfg(A_EXACT4K, 1'b1, 1'b0, 1'b0), 32'h0000_0021, 32'h4);

    csr_rd(IOPMP_MDCFG_BASE + 12'h0, d); chk_eq32(d, 32'h10, "MDCFG0 readback");
    csr_rd(IOPMP_MD_OFF, d);                 chk_eq32(d, 32'h3210, "MD readback");
    csr_rd(12'h100 + 12'h0, d);
    chk_eq32(d, ecfg(A_NAPOT, 1'b1, 1'b1, 1'b0), "ENTRY0 CFG");
    csr_rd(12'h100 + 12'h4, d); chk_eq32(d, 32'h7, "ENTRY0 ADDR");
    csr_rd(12'h100 + 12'h8, d); chk_eq32(d, 32'h1, "ENTRY0 EN");

    // ---- 4. NAPOT 允许 / MD 越域拒绝 --------------------------------------
    $display("== phase 4: NAPOT + MD check ==");
    src_id = 3'd0;
    ar0 = m_ar_seen;
    axi_rd(40'h0000_0000, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_OKAY, "src0 read 0x0 allowed");
    chk(m_ar_seen == ar0 + 1, "src0 allowed read reached downstream");

    axi_wr(40'h0000_0F00, 8'h0, 3'd3, 3'b000, resp);
    chk(resp == RESP_OKAY, "src0 write 0xF00 allowed");

    axi_rd(40'h0000_1000, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "src0 read 0x1000 denied (MD mismatch)");
    chk(m_ar_seen == ar0 + 1, "denied read not forwarded");

    ar0 = m_ar_seen;
    axi_rd(40'h0000_2000, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "src0 read 0x2000 denied (MD mismatch)");
    chk(m_ar_seen == ar0, "denied read 0x2000 not forwarded");

    // ---- 5. TOR 链 ---------------------------------------------------------
    $display("== phase 5: TOR chain ==");
    src_id = 3'd1;
    axi_wr(40'h0000_1000, 8'h0, 3'd3, 3'b000, resp);
    chk(resp == RESP_OKAY, "src1 write 0x1000 allowed by TOR j1");
    axi_rd(40'h0000_17F8, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_OKAY, "src1 read 0x17F8 allowed");
    ar0 = m_ar_seen;
    axi_rd(40'h0000_1800, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "src1 read 0x1800 denied (TOR j2 OFF)");
    chk(m_ar_seen == ar0, "denied TOR read not forwarded");
    axi_rd(40'h0000_1FFF, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "src1 read 0x1FFF denied");

    // ---- 6. EXACT4K + R/W/X 权限 ------------------------------------------
    $display("== phase 6: EXACT4K + permissions ==");
    src_id = 3'd2;
    axi_rd(40'h0000_2000, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "src2 read 0x2000 denied (X-only entry)");
    axi_rd(40'h0000_2000, 8'h0, 3'd3, 3'b100, resp, beats);   // AxPROT[2]=1 → 取指
    chk(resp == RESP_OKAY, "src2 exec 0x2000 allowed (X)");
    axi_rd(40'h0000_2000, 8'h0, 3'd3, 3'b001, resp, beats);   // AxPROT[0]=1 → 特权，不是取指
    chk(resp == RESP_DECERR, "src2 privileged read 0x2000 denied (R=0, prot[0] is not instr)");
    axi_rd(40'h0000_2100, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_OKAY, "src2 read 0x2100 allowed (R)");
    axi_wr(40'h0000_2100, 8'h0, 3'd3, 3'b000, resp);
    chk(resp == RESP_DECERR, "src2 write 0x2100 denied (W=0)");

    // ---- 7. 无条目 → 默认拒绝 ----------------------------------------------
    $display("== phase 7: default deny ==");
    src_id = 3'd3;
    aw0 = m_aw_seen;
    axi_wr(40'h0000_3000, 8'h0, 3'd3, 3'b000, resp);
    chk(resp == RESP_DECERR, "src3 write 0x3000 denied (no entry)");
    chk(m_aw_seen == aw0, "denied write not forwarded");

    // ---- 8. burst 区间 -----------------------------------------------------
    $display("== phase 8: burst span ==");
    src_id = 3'd0;
    axi_rd(40'h0000_0FF0, 8'h1, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_OKAY, "src0 burst inside NAPOT allowed");
    chk(beats == 2, "burst 2 beats");
    axi_rd(40'h0000_0FF8, 8'h1, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "src0 burst crossing 4 KiB denied");

    // ---- 9. 被拒突发读的 R 拍数 -------------------------------------------
    $display("== phase 9: denied burst read shape ==");
    axi_rd(40'h0000_1000, 8'h3, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "denied 4-beat read resp");
    chk(beats == 4, "denied 4-beat read returns 4 R beats");

    // ---- 10. 错误上报 / 中断 / W1C ----------------------------------------
    $display("== phase 10: ERRINFO / irq ==");
    csr_wr(IOPMP_ERRINFO_OFF, 32'h1);        // W1C 清 v
    csr_wr(IOPMP_ERRCFG_OFF, 32'h1);         // ie=1
    src_id = 3'd2;
    axi_wr(40'h0000_2100, 8'h0, 3'd3, 3'b000, resp);
    chk(resp == RESP_DECERR, "violation write denied");
    @(posedge clk);
    chk(irq === 1'b1, "irq asserted after violation");
    csr_rd(IOPMP_ERRINFO_OFF, d);
    chk(d[0] === 1'b1, "ERRINFO.v");
    chk(d[1] === 1'b1, "ERRINFO.type = write");
    chk(d[3:2] == 2'(IOPMP_CAUSE_PERM), "ERRINFO.cause = PERM");
    chk(d[9:4] == 6'd9, "ERRINFO.ent = 9");
    chk(d[13:10] == 4'd2, "ERRINFO.md = 2");
    chk(d[21:14] == 8'd2, "ERRINFO.src = 2");
    csr_rd(IOPMP_ERRADDR_OFF, d);
    chk_eq32(d, 32'h0000_2100, "ERRADDR");
    // 首错保留：再打一笔不同来源的违例，ERRINFO 不应被覆盖
    src_id = 3'd3;
    axi_rd(40'h0000_3000, 8'h0, 3'd3, 3'b000, resp, beats);
    csr_rd(IOPMP_ERRINFO_OFF, d);
    chk(d[0] === 1'b1, "first-error: v still set");
    chk(d[21:14] == 8'd2, "first-error: src stays 2");
    chk(d[9:4] == 6'd9, "first-error: ent stays 9");
    chk(d[1] === 1'b1, "first-error: type stays write");
    csr_wr(IOPMP_ERRINFO_OFF, 32'h1);
    @(posedge clk);
    chk(irq === 1'b0, "irq cleared by ERRINFO W1C");
    csr_rd(IOPMP_ERRINFO_OFF, d);
    chk(d[0] === 1'b0, "ERRINFO.v cleared");

    src_id = 3'd1;
    axi_rd(40'h0000_1800, 8'h0, 3'd3, 3'b000, resp, beats);
    csr_rd(IOPMP_ERRINFO_OFF, d);
    chk(d[0] === 1'b1, "ERRINFO.v after read violation");
    chk(d[1] === 1'b0, "ERRINFO.type = read");
    chk(d[3:2] == 2'(IOPMP_CAUSE_NOMATCH), "ERRINFO.cause = NOMATCH");

    // ---- 11. 响应码选择 ----------------------------------------------------
    $display("== phase 11: resp select ==");
    csr_wr(IOPMP_ERRCFG_OFF, 32'h5);         // ie=1, resp=1 → SLVERR
    axi_rd(40'h0000_1800, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_SLVERR, "ERRCFG.resp=1 → SLVERR");
    csr_wr(IOPMP_ERRCFG_OFF, 32'h1);         // 回 DECERR

    // ---- 12. 旁路恢复 ------------------------------------------------------
    $display("== phase 12: disable ==");
    csr_wr(IOPMP_CFG_OFF, 32'h0);            // en=0
    src_id = 3'd3;
    ar0 = m_ar_seen;
    axi_rd(40'h0000_3000, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_OKAY, "disable: read passes");
    chk(m_ar_seen == ar0 + 1, "disable: AR reached downstream");
    csr_wr(IOPMP_CFG_OFF, 32'h1);            // en=1

    // ---- 13. 条目 L 位冻结 -------------------------------------------------
    $display("== phase 13: entry lock ==");
    csr_wr(12'h100 + 12'(9*16) + 12'h0, ecfg(A_EXACT4K, 1'b1, 1'b0, 1'b0) | 32'h80);
    csr_wr(12'h100 + 12'(9*16) + 12'h0, ecfg(A_EXACT4K, 1'b0, 1'b0, 1'b0));
    csr_rd(12'h100 + 12'(9*16) + 12'h0, d);
    chk_eq32(d, ecfg(A_EXACT4K, 1'b1, 1'b0, 1'b0) | 32'h80, "entry L freezes CFG");

    // ---- 14. CFG.lock 冻结全局配置 ----------------------------------------
    $display("== phase 14: cfg lock ==");
    csr_wr(IOPMP_CFG_OFF, 32'h3);            // en=1, lock=1
    csr_wr(IOPMP_CFG_OFF, 32'h0);            // 应被忽略
    csr_rd(IOPMP_CFG_OFF, d);
    chk_eq32(d, 32'h3, "CFG.lock freezes CFG");
    src_id = 3'd3;
    axi_rd(40'h0000_3000, 8'h0, 3'd3, 3'b000, resp, beats);
    chk(resp == RESP_DECERR, "still enabled after lock");

    repeat (4) @(posedge clk);
    if (errs == 0) $display("RESULT tb_iopmp PASS (checks=%0d)", checks);
    else           $display("RESULT tb_iopmp FAIL (checks=%0d errs=%0d)",
                            checks, errs);
    $finish;
  end

  // 看门狗
  initial begin
    #2_000_000;
    $display("RESULT tb_iopmp FAIL (timeout)");
    $finish;
  end

endmodule
