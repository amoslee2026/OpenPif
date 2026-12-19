// openpif_soc_axim_merge.sv — N 个单笔在途 AXI 主口 → 1 个 AXI 主口（SI-A4 SoC 胶合）
//
// 职责
//   把 N 个 `openpif_soc_port` 的系统主口（每个方向最多 1 笔在途）静态优先级
//   合并成一个系统 AXI 主口。读、写方向各自独立加锁：
//     * AR 握手时选核并锁住，直到该笔 `RLAST` 握手；期间不接其它核的 AR。
//     * AW 握手时选核并锁住，直到该笔 `B` 握手；W 拍只在锁定后从被选核转发。
//   ACE-lite side-band（lock/cache/prot/domain/snoop/bar）在握手拍随地址直通；
//   合并器不加锁保存它们（从端在握手拍采样即可）。
//
// 选中策略与局限
//   * 静态优先级（核号小者优先）。低号核持续有流量时高号核会饿死 —— 功能正确，
//     吞吐非公平。轮询仲裁与多笔在途属后续性能项（见 spec §2.4 / SI-A4 记录）。
//   * 响应按「锁定的核」路由，不按 ID 路由：因此不同核的 ID 可以重名；同一时刻
//     只有一个核的一笔事务在飞，ID 不会混叠。
//
// @spec-ref spec/design/soc_integration.md §1.3 §2.4
// @spec-ref spec/design/microarch/l2_bus.md §9（AXI/ACE-lite 主口子集）
module openpif_soc_axim_merge #(
    parameter int unsigned N      = 1,
    parameter int unsigned ADDR_W = 40,
    parameter int unsigned DATA_W = 128,
    parameter int unsigned STRB_W = 16,
    parameter int unsigned ID_W   = 4,
    parameter int unsigned RESP_W = 4
) (
    input  logic              clk,
    input  logic              rst_n,

    // ---- 从端：每核一个单笔在途主口 ----------------------------------------
    input  logic [N-1:0][ID_W-1:0]     s_arid,
    input  logic [N-1:0][ADDR_W-1:0]   s_araddr,
    input  logic [N-1:0][7:0]          s_arlen,
    input  logic [N-1:0][2:0]          s_arsize,
    input  logic [N-1:0][1:0]          s_arburst,
    input  logic [N-1:0]               s_arlock,
    input  logic [N-1:0][3:0]          s_arcache,
    input  logic [N-1:0][2:0]          s_arprot,
    input  logic [N-1:0][1:0]          s_ardomain,
    input  logic [N-1:0][3:0]          s_arsnoop,
    // Zone 属性（`openpif_zone_attr` 输出）；握手拍随地址直通，不锁存
    input  logic [N-1:0][3:0]          s_arzoneid,
    // 调试口指示（该核处于 Debug Mode 发起的访问）；供 TEE 鉴权同拍采样
    input  logic [N-1:0]               s_ardbg,
    input  logic [N-1:0]               s_arvalid,
    output logic [N-1:0]               s_arready,
    output logic [N-1:0][ID_W-1:0]     s_rid,
    output logic [N-1:0][DATA_W-1:0]   s_rdata,
    output logic [N-1:0][RESP_W-1:0]   s_rresp,
    output logic [N-1:0]               s_rlast,
    output logic [N-1:0]               s_rvalid,
    input  logic [N-1:0]               s_rready,

    input  logic [N-1:0][ID_W-1:0]     s_awid,
    input  logic [N-1:0][ADDR_W-1:0]   s_awaddr,
    input  logic [N-1:0][7:0]          s_awlen,
    input  logic [N-1:0][2:0]          s_awsize,
    input  logic [N-1:0][1:0]          s_awburst,
    input  logic [N-1:0]               s_awlock,
    input  logic [N-1:0][3:0]          s_awcache,
    input  logic [N-1:0][2:0]          s_awprot,
    input  logic [N-1:0][2:0]          s_awbar,
    input  logic [N-1:0][1:0]          s_awdomain,
    input  logic [N-1:0][3:0]          s_awsnoop,
    input  logic [N-1:0][3:0]          s_awzoneid,
    input  logic [N-1:0]               s_awdbg,
    input  logic [N-1:0]               s_awvalid,
    output logic [N-1:0]               s_awready,
    input  logic [N-1:0][DATA_W-1:0]   s_wdata,
    input  logic [N-1:0][STRB_W-1:0]   s_wstrb,
    input  logic [N-1:0]               s_wlast,
    input  logic [N-1:0]               s_wvalid,
    output logic [N-1:0]               s_wready,
    output logic [N-1:0][ID_W-1:0]     s_bid,
    output logic [N-1:0][1:0]          s_bresp,
    output logic [N-1:0]               s_bvalid,
    input  logic [N-1:0]               s_bready,

    // ---- 主端：系统 AXI4 主口 ----------------------------------------------
    output logic [ID_W-1:0]   m_arid,
    output logic [ADDR_W-1:0] m_araddr,
    output logic [7:0]        m_arlen,
    output logic [2:0]        m_arsize,
    output logic [1:0]        m_arburst,
    output logic              m_arlock,
    output logic [3:0]        m_arcache,
    output logic [2:0]        m_arprot,
    output logic [1:0]        m_ardomain,
    output logic [3:0]        m_arsnoop,
    output logic [3:0]        m_arzoneid,
    output logic              m_ardbg,
    output logic              m_arvalid,
    input  logic              m_arready,
    input  logic [ID_W-1:0]   m_rid,
    input  logic [DATA_W-1:0] m_rdata,
    input  logic [RESP_W-1:0] m_rresp,
    input  logic              m_rlast,
    input  logic              m_rvalid,
    output logic              m_rready,

    output logic [ID_W-1:0]   m_awid,
    output logic [ADDR_W-1:0] m_awaddr,
    output logic [7:0]        m_awlen,
    output logic [2:0]        m_awsize,
    output logic [1:0]        m_awburst,
    output logic              m_awlock,
    output logic [3:0]        m_awcache,
    output logic [2:0]        m_awprot,
    output logic [2:0]        m_awbar,
    output logic [1:0]        m_awdomain,
    output logic [3:0]        m_awsnoop,
    output logic [3:0]        m_awzoneid,
    output logic              m_awdbg,
    output logic              m_awvalid,
    input  logic              m_awready,
    output logic [DATA_W-1:0] m_wdata,
    output logic [STRB_W-1:0] m_wstrb,
    output logic              m_wlast,
    output logic              m_wvalid,
    input  logic              m_wready,
    input  logic [ID_W-1:0]   m_bid,
    input  logic [1:0]        m_bresp,
    input  logic              m_bvalid,
    output logic              m_bready
);

  localparam int unsigned IDX_W = (N <= 1) ? 1 : $clog2(N);

  logic             rd_lock_q;
  logic [IDX_W-1:0] rd_grant_q;
  logic             wr_lock_q;
  logic [IDX_W-1:0] wr_grant_q;

  logic             rd_pick_v;
  logic [IDX_W-1:0] rd_pick;
  logic             wr_pick_v;
  logic [IDX_W-1:0] wr_pick;

  // 静态优先级：从高到低扫描，最后一次命中（= 最小核号）胜出。
  always_comb begin
    rd_pick_v = 1'b0;
    rd_pick   = '0;
    for (int i = int'(N) - 1; i >= 0; i--) begin
      if (s_arvalid[i]) begin
        rd_pick_v = 1'b1;
        rd_pick   = IDX_W'(i);
      end
    end
  end

  always_comb begin
    wr_pick_v = 1'b0;
    wr_pick   = '0;
    for (int i = int'(N) - 1; i >= 0; i--) begin
      if (s_awvalid[i]) begin
        wr_pick_v = 1'b1;
        wr_pick   = IDX_W'(i);
      end
    end
  end

  // ===========================================================================
  // 读通道
  // ===========================================================================
  always_comb begin
    s_arready = '0;
    m_arid    = '0;
    m_araddr  = '0;
    m_arlen   = '0;
    m_arsize  = '0;
    m_arburst = '0;
    m_arlock  = 1'b0;
    m_arcache = '0;
    m_arprot  = '0;
    m_ardomain = '0;
    m_arsnoop = '0;
    m_arzoneid = '0;
    m_ardbg   = 1'b0;
    m_arvalid = 1'b0;

    if (!rd_lock_q && rd_pick_v) begin
      m_arvalid          = s_arvalid[rd_pick];
      m_arid             = s_arid[rd_pick];
      m_araddr           = s_araddr[rd_pick];
      m_arlen            = s_arlen[rd_pick];
      m_arsize           = s_arsize[rd_pick];
      m_arburst          = s_arburst[rd_pick];
      m_arlock           = s_arlock[rd_pick];
      m_arcache          = s_arcache[rd_pick];
      m_arprot           = s_arprot[rd_pick];
      m_ardomain         = s_ardomain[rd_pick];
      m_arsnoop          = s_arsnoop[rd_pick];
      m_arzoneid         = s_arzoneid[rd_pick];
      m_ardbg            = s_ardbg[rd_pick];
      s_arready[rd_pick] = m_arready;
    end

    // R 响应按锁定核路由
    s_rid   = '0;
    s_rdata = '0;
    s_rresp = '0;
    s_rlast = '0;
    s_rvalid = '0;
    m_rready = 1'b0;
    if (rd_lock_q) begin
      s_rvalid[rd_grant_q] = m_rvalid;
      s_rid[rd_grant_q]    = m_rid;
      s_rdata[rd_grant_q]  = m_rdata;
      s_rresp[rd_grant_q]  = m_rresp;
      s_rlast[rd_grant_q]  = m_rlast;
      m_rready             = s_rready[rd_grant_q];
    end
  end

  // ===========================================================================
  // 写通道
  // ===========================================================================
  always_comb begin
    s_awready = '0;
    m_awid    = '0;
    m_awaddr  = '0;
    m_awlen   = '0;
    m_awsize  = '0;
    m_awburst = '0;
    m_awlock  = 1'b0;
    m_awcache = '0;
    m_awprot  = '0;
    m_awbar   = '0;
    m_awdomain = '0;
    m_awsnoop = '0;
    m_awzoneid = '0;
    m_awdbg   = 1'b0;
    m_awvalid = 1'b0;

    if (!wr_lock_q && wr_pick_v) begin
      m_awvalid          = s_awvalid[wr_pick];
      m_awid             = s_awid[wr_pick];
      m_awaddr           = s_awaddr[wr_pick];
      m_awlen            = s_awlen[wr_pick];
      m_awsize           = s_awsize[wr_pick];
      m_awburst          = s_awburst[wr_pick];
      m_awlock           = s_awlock[wr_pick];
      m_awcache          = s_awcache[wr_pick];
      m_awprot           = s_awprot[wr_pick];
      m_awbar            = s_awbar[wr_pick];
      m_awdomain         = s_awdomain[wr_pick];
      m_awsnoop          = s_awsnoop[wr_pick];
      m_awzoneid         = s_awzoneid[wr_pick];
      m_awdbg            = s_awdbg[wr_pick];
      s_awready[wr_pick] = m_awready;
    end

    // W/B 只在锁定后从被选核转发
    s_wready = '0;
    m_wdata  = '0;
    m_wstrb  = '0;
    m_wlast  = 1'b0;
    m_wvalid = 1'b0;
    s_bid    = '0;
    s_bresp  = '0;
    s_bvalid = '0;
    m_bready = 1'b0;
    if (wr_lock_q) begin
      m_wvalid             = s_wvalid[wr_grant_q];
      m_wdata              = s_wdata[wr_grant_q];
      m_wstrb              = s_wstrb[wr_grant_q];
      m_wlast              = s_wlast[wr_grant_q];
      s_wready[wr_grant_q] = m_wready;
      s_bvalid[wr_grant_q] = m_bvalid;
      s_bid[wr_grant_q]    = m_bid;
      s_bresp[wr_grant_q]  = m_bresp;
      m_bready             = s_bready[wr_grant_q];
    end
  end

  // ===========================================================================
  // 锁存器
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_lock_q  <= 1'b0;
      rd_grant_q <= '0;
      wr_lock_q  <= 1'b0;
      wr_grant_q <= '0;
    end else begin
      if (!rd_lock_q) begin
        if (m_arvalid && m_arready) begin
          rd_lock_q  <= 1'b1;
          rd_grant_q <= rd_pick;
        end
      end else if (m_rvalid && m_rready && m_rlast) begin
        rd_lock_q <= 1'b0;
      end

      if (!wr_lock_q) begin
        if (m_awvalid && m_awready) begin
          wr_lock_q  <= 1'b1;
          wr_grant_q <= wr_pick;
        end
      end else if (m_bvalid && m_bready) begin
        wr_lock_q <= 1'b0;
      end
    end
  end

endmodule
