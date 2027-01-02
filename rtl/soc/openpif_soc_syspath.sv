// =============================================================================
// 文件: rtl/soc/openpif_soc_syspath.sv
// 模块: openpif_soc_syspath — SoC 系统主口的「安全接入段」
//
// 拓扑（`openpif_soc_axim_merge` 系统主口 → SoC 对外主口）
//
//   merge.m_* ─┬─(IOPMP_EN)  openpif_soc_port[4 KiB @IOPMP_BASE] ── p_* → IOPMP 配置口
//              │
//              ├─(ZONE_EN)   openpif_soc_port[4 KiB @TEE_CFG_BASE] ─ p_* → zone_auth 配置口
//              │
//              ├─(ZONE_EN)   openpif_soc_tee_gate（鉴权拒绝 → 本地 DECERR）
//              │
//              └─(IOPMP_EN)  openpif_iopmp_top（数据面过滤；CSR 已在前级抽头）
//                                       │
//                                       └→ SoC 对外 AXI4 主口
//
//   两处 CSR 窗口都必须在 IOPMP **数据面之前**抽头：配置访问不能被 IOPMP 的
//   规则挡住（否则软件无法先配置再使能）。`ZONE_EN=0` / `IOPMP_EN=0` 时对应级
//   整体不例化，前后逐位直连（默认路径不变）。
//
//   Zone/调试 side-band（`c_*zoneid`、`c_*dbg`）由 merge 在握手拍给出，与本模块
//   内的 CSR 抽头并行传递：CSR 窗口命中时不会到达闸门/IOPMP，未命中时组合直通，
//   因此闸门看到的属性与它当前受理的请求同拍一致。
//
// @spec-ref spec/ip/iopmp.md §3.1 §3.6（配置流程、master 侧挂载）
// @spec-ref spec/ip/zone.md（Z-L2/Z-L3：Zone 域与外设隔离）
// @spec-ref spec/design/soc_integration.md §1.6 §2.3（SoC 窗口与主口口径）
// =============================================================================
module openpif_soc_syspath
  import openpif_params_pkg::*;
#(
    parameter bit          IOPMP_EN     = 1'b0,
    parameter logic [31:0] IOPMP_BASE   = 32'h0D00_0000,
    parameter int unsigned IOPMP_SRC_ID = 0,
    parameter bit          ZONE_EN      = 1'b0,
    parameter logic [31:0] TEE_CFG_BASE = 32'h0D00_1000
) (
    input  logic              clk,
    input  logic              rst_n,

    // ---- Zone / 调试 side-band（merge 握手拍）------------------------------
    input  logic [3:0]        c_arzoneid,
    input  logic              c_ardbg,
    input  logic [3:0]        c_awzoneid,
    input  logic              c_awdbg,
    // ---- TEE 安全使能（pad 层）--------------------------------------------
    input  logic              mdbgen_i,
    input  logic [15:0]       zdbgen_i,
    // ---- 观测 ---------------------------------------------------------------
    output logic              iopmp_irq_o,
    output logic              tee_viol_o,

    // ---- 上游：系统合并器主口（128 bit）-------------------------------------
    input  logic [BUS_ID_W-1:0] c_arid,
    input  logic [PA_W-1:0]     c_araddr,
    input  logic [7:0]          c_arlen,
    input  logic [2:0]          c_arsize,
    input  logic [1:0]          c_arburst,
    input  logic                c_arlock,
    input  logic [3:0]          c_arcache,
    input  logic [2:0]          c_arprot,
    input  logic [1:0]          c_ardomain,
    input  logic [3:0]          c_arsnoop,
    input  logic                c_arvalid,
    output logic                c_arready,
    output logic [BUS_ID_W-1:0] c_rid,
    output logic [127:0]        c_rdata,
    output logic [3:0]          c_rresp,
    output logic                c_rlast,
    output logic                c_rvalid,
    input  logic                c_rready,

    input  logic [BUS_ID_W-1:0] c_awid,
    input  logic [PA_W-1:0]     c_awaddr,
    input  logic [7:0]          c_awlen,
    input  logic [2:0]          c_awsize,
    input  logic [1:0]          c_awburst,
    input  logic                c_awlock,
    input  logic [3:0]          c_awcache,
    input  logic [2:0]          c_awprot,
    input  logic [2:0]          c_awbar,
    input  logic [1:0]          c_awdomain,
    input  logic [3:0]          c_awsnoop,
    input  logic                c_awvalid,
    output logic                c_awready,
    input  logic [127:0]        c_wdata,
    input  logic [15:0]         c_wstrb,
    input  logic                c_wlast,
    input  logic                c_wvalid,
    output logic                c_wready,
    output logic [BUS_ID_W-1:0] c_bid,
    output logic [1:0]          c_bresp,
    output logic                c_bvalid,
    input  logic                c_bready,

    // ---- 下游：SoC 对外 AXI4 主口 ------------------------------------------
    output logic [BUS_ID_W-1:0] m_arid,
    output logic [PA_W-1:0]     m_araddr,
    output logic [7:0]          m_arlen,
    output logic [2:0]          m_arsize,
    output logic [1:0]          m_arburst,
    output logic                m_arlock,
    output logic [3:0]          m_arcache,
    output logic [2:0]          m_arprot,
    output logic [1:0]          m_ardomain,
    output logic [3:0]          m_arsnoop,
    output logic                m_arvalid,
    input  logic                m_arready,
    input  logic [BUS_ID_W-1:0] m_rid,
    input  logic [127:0]        m_rdata,
    input  logic [3:0]          m_rresp,
    input  logic                m_rlast,
    input  logic                m_rvalid,
    output logic                m_rready,

    output logic [BUS_ID_W-1:0] m_awid,
    output logic [PA_W-1:0]     m_awaddr,
    output logic [7:0]          m_awlen,
    output logic [2:0]          m_awsize,
    output logic [1:0]          m_awburst,
    output logic                m_awlock,
    output logic [3:0]          m_awcache,
    output logic [2:0]          m_awprot,
    output logic [2:0]          m_awbar,
    output logic [1:0]          m_awdomain,
    output logic [3:0]          m_awsnoop,
    output logic                m_awvalid,
    input  logic                m_awready,
    output logic [127:0]        m_wdata,
    output logic [15:0]         m_wstrb,
    output logic                m_wlast,
    output logic                m_wvalid,
    input  logic                m_wready,
    input  logic [BUS_ID_W-1:0] m_bid,
    input  logic [1:0]          m_bresp,
    input  logic                m_bvalid,
    output logic                m_bready
);

  localparam int unsigned CSR_SIZE = 4 * 1024;
  localparam int unsigned SRC_N    = 8;
  localparam int unsigned SRC_W    = $clog2(SRC_N);

  // ===========================================================================
  // 级间 bundle：p1（IOPMP CSR 抽头后）、p2（TEE CSR 抽头后）、p3（闸门后）
  //   * 方向口径与 AXI 一致：forward（AR/AW/W 请求）向上游→下游；ready 与 R/B
  //     响应反向；每个信号只有一侧驱动。
  // ===========================================================================
  logic [BUS_ID_W-1:0] p1_arid, p1_rid, p1_awid, p1_bid;
  logic [PA_W-1:0]     p1_araddr, p1_awaddr;
  logic [7:0]          p1_arlen, p1_awlen;
  logic [2:0]          p1_arsize, p1_awsize, p1_arprot, p1_awprot, p1_awbar;
  logic [1:0]          p1_arburst, p1_awburst, p1_ardomain, p1_awdomain;
  logic [3:0]          p1_arcache, p1_awcache, p1_arsnoop, p1_awsnoop;
  logic [3:0]          p1_arzoneid, p1_awzoneid;
  logic                p1_arlock, p1_awlock;
  logic                p1_arvalid, p1_arready, p1_awvalid, p1_awready;
  logic [127:0]        p1_rdata, p1_wdata;
  logic [3:0]          p1_rresp;
  logic [15:0]         p1_wstrb;
  logic                p1_rlast, p1_rvalid, p1_rready;
  logic                p1_wlast, p1_wvalid, p1_wready;
  logic [1:0]          p1_bresp;
  logic                p1_bvalid, p1_bready;

  logic [BUS_ID_W-1:0] p2_arid, p2_rid, p2_awid, p2_bid;
  logic [PA_W-1:0]     p2_araddr, p2_awaddr;
  logic [7:0]          p2_arlen, p2_awlen;
  logic [2:0]          p2_arsize, p2_awsize, p2_arprot, p2_awprot, p2_awbar;
  logic [1:0]          p2_arburst, p2_awburst, p2_ardomain, p2_awdomain;
  logic [3:0]          p2_arcache, p2_awcache, p2_arsnoop, p2_awsnoop;
  logic [3:0]          p2_arzoneid, p2_awzoneid;
  logic                p2_arlock, p2_awlock;
  logic                p2_arvalid, p2_arready, p2_awvalid, p2_awready;
  logic [127:0]        p2_rdata, p2_wdata;
  logic [3:0]          p2_rresp;
  logic [15:0]         p2_wstrb;
  logic                p2_rlast, p2_rvalid, p2_rready;
  logic                p2_wlast, p2_wvalid, p2_wready;
  logic [1:0]          p2_bresp;
  logic                p2_bvalid, p2_bready;

  logic [BUS_ID_W-1:0] p3_arid, p3_rid, p3_awid, p3_bid;
  logic [PA_W-1:0]     p3_araddr, p3_awaddr;
  logic [7:0]          p3_arlen, p3_awlen;
  logic [2:0]          p3_arsize, p3_awsize, p3_arprot, p3_awprot, p3_awbar;
  logic [1:0]          p3_arburst, p3_awburst, p3_ardomain, p3_awdomain;
  logic [3:0]          p3_arcache, p3_awcache, p3_arsnoop, p3_awsnoop;
  logic                p3_arlock, p3_awlock;
  logic                p3_arvalid, p3_arready, p3_awvalid, p3_awready;
  logic [127:0]        p3_rdata, p3_wdata;
  logic [3:0]          p3_rresp;
  logic [15:0]         p3_wstrb;
  logic                p3_rlast, p3_rvalid, p3_rready;
  logic                p3_wlast, p3_wvalid, p3_wready;
  logic [1:0]          p3_bresp;
  logic                p3_bvalid, p3_bready;

  // IOPMP 上游侧只有 2 bit RESP：先回窄总线，再补零成 4 bit
  logic [1:0]          p3_rresp_i, p3_bresp_i;

  // ---------- IOPMP 配置口（AXI4-Lite 32 bit）-------------------------------
  logic [11:0] iop_awaddr, iop_araddr;
  logic [31:0] iop_p_awaddr, iop_p_araddr;
  logic [31:0] iop_wdata, iop_rdata;
  logic [3:0]  iop_wstrb;
  logic [1:0]  iop_bresp, iop_rresp;
  logic        iop_awvalid, iop_awready, iop_wvalid, iop_wready;
  logic        iop_bvalid, iop_bready, iop_arvalid, iop_arready;
  logic        iop_rvalid, iop_rready;

  // ---------- zone_auth 配置口 ---------------------------------------------
  logic        tee_cfg_wr;
  logic [11:0] tee_cfg_addr;
  logic [63:0] tee_cfg_wdata, tee_cfg_rdata;

  // TEE 窗口（32 bit AXI）
  logic [31:0] tee_awaddr, tee_araddr, tee_wdata, tee_rdata;
  logic [3:0]  tee_wstrb;
  logic [1:0]  tee_bresp, tee_rresp;
  logic        tee_awvalid, tee_awready, tee_wvalid, tee_wready;
  logic        tee_bvalid, tee_bready, tee_arvalid, tee_arready;
  logic        tee_rvalid, tee_rready;

  localparam logic [SRC_W-1:0] SRC_ID_C = SRC_W'(IOPMP_SRC_ID);

  // ===========================================================================
  // 级 1：IOPMP CSR 窗口（4 KiB @IOPMP_BASE）
  // ===========================================================================
  generate
    if (IOPMP_EN) begin : g_iopmp
      openpif_soc_port #(
        .PA_W       (PA_W),
        .ID_W       (BUS_ID_W),
        .PLIC_BASE  (IOPMP_BASE),
        .CLINT_BASE (32'hFFFF_F000),
        .PLIC_SIZE  (CSR_SIZE),
        .CLINT_SIZE (0)
      ) u_csr (
        .clk (clk), .rst_n (rst_n),
        .c_arid (c_arid), .c_araddr (c_araddr), .c_arlen (c_arlen),
        .c_arsize (c_arsize), .c_arburst (c_arburst), .c_arlock (c_arlock),
        .c_arcache (c_arcache), .c_arprot (c_arprot),
        .c_ardomain (c_ardomain), .c_arsnoop (c_arsnoop),
        .c_arzoneid (c_arzoneid), .c_arvalid (c_arvalid),
        .c_arready (c_arready),
        .c_rid (c_rid), .c_rdata (c_rdata), .c_rresp (c_rresp),
        .c_rlast (c_rlast), .c_rvalid (c_rvalid), .c_rready (c_rready),

        .c_awid (c_awid), .c_awaddr (c_awaddr), .c_awlen (c_awlen),
        .c_awsize (c_awsize), .c_awburst (c_awburst), .c_awlock (c_awlock),
        .c_awcache (c_awcache), .c_awprot (c_awprot), .c_awbar (c_awbar),
        .c_awdomain (c_awdomain), .c_awsnoop (c_awsnoop),
        .c_awzoneid (c_awzoneid), .c_awvalid (c_awvalid),
        .c_awready (c_awready),
        .c_wdata (c_wdata), .c_wstrb (c_wstrb), .c_wlast (c_wlast),
        .c_wvalid (c_wvalid), .c_wready (c_wready),
        .c_bid (c_bid), .c_bresp (c_bresp), .c_bvalid (c_bvalid),
        .c_bready (c_bready),

        .p_arid (), .p_araddr (iop_p_araddr), .p_arlen (), .p_arsize (),
        .p_arburst (), .p_arprot (), .p_aruser (),
        .p_arvalid (iop_arvalid), .p_arready (iop_arready),
        .p_rid (), .p_rdata (iop_rdata), .p_rresp (iop_rresp),
        .p_rlast (), .p_rvalid (iop_rvalid), .p_rready (iop_rready),

        .p_awid (), .p_awaddr (iop_p_awaddr), .p_awlen (), .p_awsize (),
        .p_awburst (), .p_awprot (), .p_awuser (),
        .p_awvalid (iop_awvalid), .p_awready (iop_awready),
        .p_wdata (iop_wdata), .p_wstrb (iop_wstrb), .p_wlast (),
        .p_wvalid (iop_wvalid), .p_wready (iop_wready),
        .p_bid (), .p_bresp (iop_bresp), .p_bvalid (iop_bvalid),
        .p_bready (iop_bready),

        .s_arid (p1_arid), .s_araddr (p1_araddr), .s_arlen (p1_arlen),
        .s_arsize (p1_arsize), .s_arburst (p1_arburst),
        .s_arlock (p1_arlock), .s_arcache (p1_arcache),
        .s_arprot (p1_arprot), .s_ardomain (p1_ardomain),
        .s_arsnoop (p1_arsnoop), .s_arzoneid (p1_arzoneid),
        .s_arvalid (p1_arvalid), .s_arready (p1_arready),
        .s_rid (p1_rid), .s_rdata (p1_rdata), .s_rresp (p1_rresp),
        .s_rlast (p1_rlast), .s_rvalid (p1_rvalid), .s_rready (p1_rready),

        .s_awid (p1_awid), .s_awaddr (p1_awaddr), .s_awlen (p1_awlen),
        .s_awsize (p1_awsize), .s_awburst (p1_awburst),
        .s_awlock (p1_awlock), .s_awcache (p1_awcache),
        .s_awprot (p1_awprot), .s_awbar (p1_awbar),
        .s_awdomain (p1_awdomain), .s_awsnoop (p1_awsnoop),
        .s_awzoneid (p1_awzoneid), .s_awvalid (p1_awvalid),
        .s_awready (p1_awready),
        .s_wdata (p1_wdata), .s_wstrb (p1_wstrb), .s_wlast (p1_wlast),
        .s_wvalid (p1_wvalid), .s_wready (p1_wready),
        .s_bid (p1_bid), .s_bresp (p1_bresp), .s_bvalid (p1_bvalid),
        .s_bready (p1_bready)
      );

      openpif_iopmp_top #(
        .ADDR_W       (PA_W),
        .DATA_W       (128),
        .ID_W         (BUS_ID_W),
        .MD_NUM       (4),
        .ENTRY_PER_MD (4),
        .SRC_N        (SRC_N)
      ) u_iopmp (
        .clk (clk), .rst_n (rst_n),

        .s_awaddr (iop_awaddr), .s_awvalid (iop_awvalid),
        .s_awready (iop_awready),
        .s_wdata (iop_wdata), .s_wstrb (iop_wstrb),
        .s_wvalid (iop_wvalid), .s_wready (iop_wready),
        .s_bresp (iop_bresp), .s_bvalid (iop_bvalid), .s_bready (iop_bready),

        .s_araddr (iop_araddr), .s_arvalid (iop_arvalid),
        .s_arready (iop_arready),
        .s_rdata (iop_rdata), .s_rresp (iop_rresp),
        .s_rvalid (iop_rvalid), .s_rready (iop_rready),

        .c_arid (p3_arid), .c_araddr (p3_araddr), .c_arlen (p3_arlen),
        .c_arsize (p3_arsize), .c_arburst (p3_arburst),
        .c_arlock (p3_arlock), .c_arcache (p3_arcache),
        .c_arprot (p3_arprot), .c_ardomain (p3_ardomain),
        .c_arsnoop (p3_arsnoop), .c_arvalid (p3_arvalid),
        .c_arready (p3_arready),
        .c_rid (p3_rid), .c_rdata (p3_rdata), .c_rresp (p3_rresp_i),
        .c_rlast (p3_rlast), .c_rvalid (p3_rvalid), .c_rready (p3_rready),

        .c_awid (p3_awid), .c_awaddr (p3_awaddr), .c_awlen (p3_awlen),
        .c_awsize (p3_awsize), .c_awburst (p3_awburst),
        .c_awlock (p3_awlock), .c_awcache (p3_awcache),
        .c_awprot (p3_awprot), .c_awbar (p3_awbar),
        .c_awdomain (p3_awdomain), .c_awsnoop (p3_awsnoop),
        .c_awvalid (p3_awvalid), .c_awready (p3_awready),
        .c_wdata (p3_wdata), .c_wstrb (p3_wstrb), .c_wlast (p3_wlast),
        .c_wvalid (p3_wvalid), .c_wready (p3_wready),
        .c_bid (p3_bid), .c_bresp (p3_bresp_i), .c_bvalid (p3_bvalid),
        .c_bready (p3_bready),

        .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen),
        .m_arsize (m_arsize), .m_arburst (m_arburst),
        .m_arlock (m_arlock), .m_arcache (m_arcache),
        .m_arprot (m_arprot), .m_ardomain (m_ardomain),
        .m_arsnoop (m_arsnoop), .m_arvalid (m_arvalid),
        .m_arready (m_arready),
        .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp[1:0]),
        .m_rlast (m_rlast), .m_rvalid (m_rvalid), .m_rready (m_rready),

        .m_awid (m_awid), .m_awaddr (m_awaddr), .m_awlen (m_awlen),
        .m_awsize (m_awsize), .m_awburst (m_awburst),
        .m_awlock (m_awlock), .m_awcache (m_awcache),
        .m_awprot (m_awprot), .m_awbar (m_awbar),
        .m_awdomain (m_awdomain), .m_awsnoop (m_awsnoop),
        .m_awvalid (m_awvalid), .m_awready (m_awready),
        .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast),
        .m_wvalid (m_wvalid), .m_wready (m_wready),
        .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid),
        .m_bready (m_bready),

        .src_id_i (SRC_ID_C),
        .irq_o    (iopmp_irq_o)
      );

      assign p3_rresp = {2'b00, p3_rresp_i};
      assign p3_bresp = p3_bresp_i;
      assign iop_araddr = iop_p_araddr[11:0];
      assign iop_awaddr = iop_p_awaddr[11:0];
    end else begin : g_no_iopmp
      // ---- 边界 c_* ↔ p1（正向）------------------------------------------
      assign p1_arid    = c_arid;
      assign p1_araddr  = c_araddr;
      assign p1_arlen   = c_arlen;
      assign p1_arsize  = c_arsize;
      assign p1_arburst = c_arburst;
      assign p1_arlock  = c_arlock;
      assign p1_arcache = c_arcache;
      assign p1_arprot  = c_arprot;
      assign p1_ardomain = c_ardomain;
      assign p1_arsnoop = c_arsnoop;
      assign p1_arzoneid = c_arzoneid;
      assign p1_arvalid = c_arvalid;
      assign c_arready  = p1_arready;

      assign p1_awid    = c_awid;
      assign p1_awaddr  = c_awaddr;
      assign p1_awlen   = c_awlen;
      assign p1_awsize  = c_awsize;
      assign p1_awburst = c_awburst;
      assign p1_awlock  = c_awlock;
      assign p1_awcache = c_awcache;
      assign p1_awprot  = c_awprot;
      assign p1_awbar   = c_awbar;
      assign p1_awdomain = c_awdomain;
      assign p1_awsnoop = c_awsnoop;
      assign p1_awzoneid = c_awzoneid;
      assign p1_awvalid = c_awvalid;
      assign c_awready  = p1_awready;

      assign p1_wdata   = c_wdata;
      assign p1_wstrb   = c_wstrb;
      assign p1_wlast   = c_wlast;
      assign p1_wvalid  = c_wvalid;
      assign c_wready   = p1_wready;

      // ---- 边界 c_* ↔ p1（响应反向）--------------------------------------
      assign c_rid     = p1_rid;
      assign c_rdata   = p1_rdata;
      assign c_rresp   = p1_rresp;
      assign c_rlast   = p1_rlast;
      assign c_rvalid  = p1_rvalid;
      assign p1_rready = c_rready;

      assign c_bid     = p1_bid;
      assign c_bresp   = p1_bresp;
      assign c_bvalid  = p1_bvalid;
      assign p1_bready = c_bready;

      assign iopmp_irq_o = 1'b0;
      // IOPMP 例化分支未用
      assign p3_rresp_i = 2'd0;
      assign p3_bresp_i = 2'd0;
    end
  endgenerate

  // ===========================================================================
  // 级 2：Zone/TEE 鉴权配置窗口（4 KiB @TEE_CFG_BASE）
  // ===========================================================================
  generate
    if (ZONE_EN) begin : g_tee_csr
      openpif_soc_port #(
        .PA_W       (PA_W),
        .ID_W       (BUS_ID_W),
        .PLIC_BASE  (TEE_CFG_BASE),
        .CLINT_BASE (32'hFFFF_F000),
        .PLIC_SIZE  (CSR_SIZE),
        .CLINT_SIZE (0)
      ) u_csr (
        .clk (clk), .rst_n (rst_n),
        .c_arid (p1_arid), .c_araddr (p1_araddr), .c_arlen (p1_arlen),
        .c_arsize (p1_arsize), .c_arburst (p1_arburst), .c_arlock (p1_arlock),
        .c_arcache (p1_arcache), .c_arprot (p1_arprot),
        .c_ardomain (p1_ardomain), .c_arsnoop (p1_arsnoop),
        .c_arzoneid (p1_arzoneid), .c_arvalid (p1_arvalid),
        .c_arready (p1_arready),
        .c_rid (p1_rid), .c_rdata (p1_rdata), .c_rresp (p1_rresp),
        .c_rlast (p1_rlast), .c_rvalid (p1_rvalid), .c_rready (p1_rready),

        .c_awid (p1_awid), .c_awaddr (p1_awaddr), .c_awlen (p1_awlen),
        .c_awsize (p1_awsize), .c_awburst (p1_awburst), .c_awlock (p1_awlock),
        .c_awcache (p1_awcache), .c_awprot (p1_awprot), .c_awbar (p1_awbar),
        .c_awdomain (p1_awdomain), .c_awsnoop (p1_awsnoop),
        .c_awzoneid (p1_awzoneid), .c_awvalid (p1_awvalid),
        .c_awready (p1_awready),
        .c_wdata (p1_wdata), .c_wstrb (p1_wstrb), .c_wlast (p1_wlast),
        .c_wvalid (p1_wvalid), .c_wready (p1_wready),
        .c_bid (p1_bid), .c_bresp (p1_bresp), .c_bvalid (p1_bvalid),
        .c_bready (p1_bready),

        .p_arid (), .p_araddr (tee_araddr), .p_arlen (), .p_arsize (),
        .p_arburst (), .p_arprot (), .p_aruser (),
        .p_arvalid (tee_arvalid), .p_arready (tee_arready),
        .p_rid (), .p_rdata (tee_rdata), .p_rresp (tee_rresp),
        .p_rlast (), .p_rvalid (tee_rvalid), .p_rready (tee_rready),

        .p_awid (), .p_awaddr (tee_awaddr), .p_awlen (), .p_awsize (),
        .p_awburst (), .p_awprot (), .p_awuser (),
        .p_awvalid (tee_awvalid), .p_awready (tee_awready),
        .p_wdata (tee_wdata), .p_wstrb (tee_wstrb), .p_wlast (),
        .p_wvalid (tee_wvalid), .p_wready (tee_wready),
        .p_bid (), .p_bresp (tee_bresp), .p_bvalid (tee_bvalid),
        .p_bready (tee_bready),

        .s_arid (p2_arid), .s_araddr (p2_araddr), .s_arlen (p2_arlen),
        .s_arsize (p2_arsize), .s_arburst (p2_arburst),
        .s_arlock (p2_arlock), .s_arcache (p2_arcache),
        .s_arprot (p2_arprot), .s_ardomain (p2_ardomain),
        .s_arsnoop (p2_arsnoop), .s_arzoneid (p2_arzoneid),
        .s_arvalid (p2_arvalid), .s_arready (p2_arready),
        .s_rid (p2_rid), .s_rdata (p2_rdata), .s_rresp (p2_rresp),
        .s_rlast (p2_rlast), .s_rvalid (p2_rvalid), .s_rready (p2_rready),

        .s_awid (p2_awid), .s_awaddr (p2_awaddr), .s_awlen (p2_awlen),
        .s_awsize (p2_awsize), .s_awburst (p2_awburst),
        .s_awlock (p2_awlock), .s_awcache (p2_awcache),
        .s_awprot (p2_awprot), .s_awbar (p2_awbar),
        .s_awdomain (p2_awdomain), .s_awsnoop (p2_awsnoop),
        .s_awzoneid (p2_awzoneid), .s_awvalid (p2_awvalid),
        .s_awready (p2_awready),
        .s_wdata (p2_wdata), .s_wstrb (p2_wstrb), .s_wlast (p2_wlast),
        .s_wvalid (p2_wvalid), .s_wready (p2_wready),
        .s_bid (p2_bid), .s_bresp (p2_bresp), .s_bvalid (p2_bvalid),
        .s_bready (p2_bready)
      );

      openpif_soc_tee_csr u_tee_csr (
        .clk (clk), .rst_n (rst_n),
        .s_awaddr (tee_awaddr), .s_awvalid (tee_awvalid),
        .s_awready (tee_awready),
        .s_wdata (tee_wdata), .s_wstrb (tee_wstrb),
        .s_wvalid (tee_wvalid), .s_wready (tee_wready),
        .s_bresp (tee_bresp), .s_bvalid (tee_bvalid), .s_bready (tee_bready),
        .s_araddr (tee_araddr), .s_arvalid (tee_arvalid),
        .s_arready (tee_arready),
        .s_rdata (tee_rdata), .s_rresp (tee_rresp),
        .s_rvalid (tee_rvalid), .s_rready (tee_rready),
        .cfg_wr_o (tee_cfg_wr), .cfg_addr_o (tee_cfg_addr),
        .cfg_wdata_o (tee_cfg_wdata), .cfg_rdata_i (tee_cfg_rdata)
      );
    end else begin : g_no_tee_csr
      assign p2_arid    = p1_arid;
      assign p2_araddr  = p1_araddr;
      assign p2_arlen   = p1_arlen;
      assign p2_arsize  = p1_arsize;
      assign p2_arburst = p1_arburst;
      assign p2_arlock  = p1_arlock;
      assign p2_arcache = p1_arcache;
      assign p2_arprot  = p1_arprot;
      assign p2_ardomain = p1_ardomain;
      assign p2_arsnoop = p1_arsnoop;
      assign p2_arzoneid = p1_arzoneid;
      assign p2_arvalid = p1_arvalid;
      assign p1_arready = p2_arready;

      assign p2_awid    = p1_awid;
      assign p2_awaddr  = p1_awaddr;
      assign p2_awlen   = p1_awlen;
      assign p2_awsize  = p1_awsize;
      assign p2_awburst = p1_awburst;
      assign p2_awlock  = p1_awlock;
      assign p2_awcache = p1_awcache;
      assign p2_awprot  = p1_awprot;
      assign p2_awbar   = p1_awbar;
      assign p2_awdomain = p1_awdomain;
      assign p2_awsnoop = p1_awsnoop;
      assign p2_awzoneid = p1_awzoneid;
      assign p2_awvalid = p1_awvalid;
      assign p1_awready = p2_awready;

      assign p2_wdata   = p1_wdata;
      assign p2_wstrb   = p1_wstrb;
      assign p2_wlast   = p1_wlast;
      assign p2_wvalid  = p1_wvalid;
      assign p1_wready  = p2_wready;

      assign p1_rid     = p2_rid;
      assign p1_rdata   = p2_rdata;
      assign p1_rresp   = p2_rresp;
      assign p1_rlast   = p2_rlast;
      assign p1_rvalid  = p2_rvalid;
      assign p2_rready  = p1_rready;

      assign p1_bid     = p2_bid;
      assign p1_bresp   = p2_bresp;
      assign p1_bvalid  = p2_bvalid;
      assign p2_bready  = p1_bready;

      assign tee_cfg_wr    = 1'b0;
      assign tee_cfg_addr  = 12'd0;
      assign tee_cfg_wdata = 64'd0;
      assign tee_cfg_rdata = 64'd0;
    end
  endgenerate

  // ===========================================================================
  // 级 3：TEE 总线鉴权闸门（拒绝 → 本地 DECERR）
  // ===========================================================================
  generate
    if (ZONE_EN) begin : g_gate
      openpif_soc_tee_gate #(
        .ID_W (BUS_ID_W)
      ) u_gate (
        .clk (clk), .rst_n (rst_n),
        .c_arzoneid (p2_arzoneid), .c_ardbg (c_ardbg),
        .c_awzoneid (p2_awzoneid), .c_awdbg (c_awdbg),
        .mdbgen_i (mdbgen_i), .zdbgen_i (zdbgen_i),
        .cfg_wr_i (tee_cfg_wr), .cfg_addr_i (tee_cfg_addr),
        .cfg_wdata_i (tee_cfg_wdata), .cfg_rdata_o (tee_cfg_rdata),
        .viol_o (tee_viol_o),

        .c_arid (p2_arid), .c_araddr (p2_araddr), .c_arlen (p2_arlen),
        .c_arsize (p2_arsize), .c_arburst (p2_arburst),
        .c_arlock (p2_arlock), .c_arcache (p2_arcache),
        .c_arprot (p2_arprot), .c_ardomain (p2_ardomain),
        .c_arsnoop (p2_arsnoop), .c_arvalid (p2_arvalid),
        .c_arready (p2_arready),
        .c_rid (p2_rid), .c_rdata (p2_rdata), .c_rresp (p2_rresp),
        .c_rlast (p2_rlast), .c_rvalid (p2_rvalid), .c_rready (p2_rready),

        .c_awid (p2_awid), .c_awaddr (p2_awaddr), .c_awlen (p2_awlen),
        .c_awsize (p2_awsize), .c_awburst (p2_awburst),
        .c_awlock (p2_awlock), .c_awcache (p2_awcache),
        .c_awprot (p2_awprot), .c_awbar (p2_awbar),
        .c_awdomain (p2_awdomain), .c_awsnoop (p2_awsnoop),
        .c_awvalid (p2_awvalid), .c_awready (p2_awready),
        .c_wdata (p2_wdata), .c_wstrb (p2_wstrb), .c_wlast (p2_wlast),
        .c_wvalid (p2_wvalid), .c_wready (p2_wready),
        .c_bid (p2_bid), .c_bresp (p2_bresp), .c_bvalid (p2_bvalid),
        .c_bready (p2_bready),

        .m_arid (p3_arid), .m_araddr (p3_araddr), .m_arlen (p3_arlen),
        .m_arsize (p3_arsize), .m_arburst (p3_arburst),
        .m_arlock (p3_arlock), .m_arcache (p3_arcache),
        .m_arprot (p3_arprot), .m_ardomain (p3_ardomain),
        .m_arsnoop (p3_arsnoop), .m_arvalid (p3_arvalid),
        .m_arready (p3_arready),
        .m_rid (p3_rid), .m_rdata (p3_rdata), .m_rresp (p3_rresp),
        .m_rlast (p3_rlast), .m_rvalid (p3_rvalid), .m_rready (p3_rready),

        .m_awid (p3_awid), .m_awaddr (p3_awaddr), .m_awlen (p3_awlen),
        .m_awsize (p3_awsize), .m_awburst (p3_awburst),
        .m_awlock (p3_awlock), .m_awcache (p3_awcache),
        .m_awprot (p3_awprot), .m_awbar (p3_awbar),
        .m_awdomain (p3_awdomain), .m_awsnoop (p3_awsnoop),
        .m_awvalid (p3_awvalid), .m_awready (p3_awready),
        .m_wdata (p3_wdata), .m_wstrb (p3_wstrb), .m_wlast (p3_wlast),
        .m_wvalid (p3_wvalid), .m_wready (p3_wready),
        .m_bid (p3_bid), .m_bresp (p3_bresp), .m_bvalid (p3_bvalid),
        .m_bready (p3_bready)
      );
    end else begin : g_no_gate
      assign p3_arid    = p2_arid;
      assign p3_araddr  = p2_araddr;
      assign p3_arlen   = p2_arlen;
      assign p3_arsize  = p2_arsize;
      assign p3_arburst = p2_arburst;
      assign p3_arlock  = p2_arlock;
      assign p3_arcache = p2_arcache;
      assign p3_arprot  = p2_arprot;
      assign p3_ardomain = p2_ardomain;
      assign p3_arsnoop = p2_arsnoop;
      assign p3_arvalid = p2_arvalid;
      assign p2_arready = p3_arready;

      assign p3_awid    = p2_awid;
      assign p3_awaddr  = p2_awaddr;
      assign p3_awlen   = p2_awlen;
      assign p3_awsize  = p2_awsize;
      assign p3_awburst = p2_awburst;
      assign p3_awlock  = p2_awlock;
      assign p3_awcache = p2_awcache;
      assign p3_awprot  = p2_awprot;
      assign p3_awbar   = p2_awbar;
      assign p3_awdomain = p2_awdomain;
      assign p3_awsnoop = p2_awsnoop;
      assign p3_awvalid = p2_awvalid;
      assign p2_awready = p3_awready;

      assign p3_wdata   = p2_wdata;
      assign p3_wstrb   = p2_wstrb;
      assign p3_wlast   = p2_wlast;
      assign p3_wvalid  = p2_wvalid;
      assign p2_wready  = p3_wready;

      assign p2_rid     = p3_rid;
      assign p2_rdata   = p3_rdata;
      assign p2_rresp   = p3_rresp;
      assign p2_rlast   = p3_rlast;
      assign p2_rvalid  = p3_rvalid;
      assign p3_rready  = p2_rready;

      assign p2_bid     = p3_bid;
      assign p2_bresp   = p3_bresp;
      assign p2_bvalid  = p3_bvalid;
      assign p3_bready  = p2_bready;

      assign tee_viol_o = 1'b0;
    end
  endgenerate

  // ===========================================================================
  // 下游边界：IOPMP 未启用时 p3 直连 m_*
  // ===========================================================================
  generate
    if (!IOPMP_EN) begin : g_bypass_data
      assign m_arid    = p3_arid;
      assign m_araddr  = p3_araddr;
      assign m_arlen   = p3_arlen;
      assign m_arsize  = p3_arsize;
      assign m_arburst = p3_arburst;
      assign m_arlock  = p3_arlock;
      assign m_arcache = p3_arcache;
      assign m_arprot  = p3_arprot;
      assign m_ardomain = p3_ardomain;
      assign m_arsnoop = p3_arsnoop;
      assign m_arvalid = p3_arvalid;
      assign p3_arready = m_arready;

      assign m_awid    = p3_awid;
      assign m_awaddr  = p3_awaddr;
      assign m_awlen   = p3_awlen;
      assign m_awsize  = p3_awsize;
      assign m_awburst = p3_awburst;
      assign m_awlock  = p3_awlock;
      assign m_awcache = p3_awcache;
      assign m_awprot  = p3_awprot;
      assign m_awbar   = p3_awbar;
      assign m_awdomain = p3_awdomain;
      assign m_awsnoop = p3_awsnoop;
      assign m_awvalid = p3_awvalid;
      assign p3_awready = m_awready;

      assign m_wdata   = p3_wdata;
      assign m_wstrb   = p3_wstrb;
      assign m_wlast   = p3_wlast;
      assign m_wvalid  = p3_wvalid;
      assign p3_wready = m_wready;

      assign p3_rid    = m_rid;
      assign p3_rdata  = m_rdata;
      assign p3_rresp  = m_rresp;
      assign p3_rlast  = m_rlast;
      assign p3_rvalid = m_rvalid;
      assign m_rready  = p3_rready;

      assign p3_bid    = m_bid;
      assign p3_bresp  = m_bresp;
      assign p3_bvalid = m_bvalid;
      assign m_bready  = p3_bready;
    end
  endgenerate

endmodule
