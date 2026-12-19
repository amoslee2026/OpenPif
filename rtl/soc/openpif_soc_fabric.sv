// openpif_soc_fabric.sv — SoC 数据面：N 核主口分路 + 系统 AXI 合并 + PIC 窗口
//
// 职责
//   1) 每核一个 `openpif_soc_port`：按 PLIC/CLINT 窗口把核的 128 bit AXI 主口
//      分到 PIC（32 bit 单拍）与系统主口；
//   2) `openpif_soc_axim_merge`（128 bit）把 N 核系统流量并成 SoC 对外主口；
//   3) `openpif_soc_axim_merge`（32 bit）把 N 核 PIC 访问并到 `openpif_pic_top`
//      的 AXI4 从口；
//   4) PIC 例化与 6 路/核中断打包（`irq_o[6*c+k]`，k 序 me/ms/mt/se/ss/st）。
//
// PIC 特权/配置口径
//   * core 主口无 `AxUSER`，PIC 用 `USE_AXUSER=0`（一律按 M 处理，A-PIC-1）；
//   * CLINT 外部使能 `clint_ee_i` 本波 tie 1（手册 `mxstatus.CLINTEE` 复位后
//     缺省可用），`stce_i` tie 0（S 态计时器走 `stimecmp` 的既有路径）；两信号
//     的 CSR 直连属 SI-B/SI-C 后续项，见 spec §1.6 tie 表。
//
// 局限（与 `openpif_soc_port` 一致）
//   * 每核每方向单笔在途；多核合并静态优先级（低号核优先），非公平但功能正确。
//
// @spec-ref spec/design/soc_integration.md §1.6 §2.3 §2.4
// @spec-ref spec/ip/interrupt_bus.md §1.4 §3.1
module openpif_soc_fabric
  import openpif_params_pkg::*;
#(
    parameter int unsigned N_CORES    = 1,
    parameter int unsigned N_SRC      = 1024,
    parameter logic [31:0] PLIC_BASE  = 32'h0C00_0000,
    parameter logic [31:0] CLINT_BASE = 32'h0200_0000,
    parameter int unsigned PLIC_SIZE  = 4 * 1024 * 1024,
    parameter int unsigned CLINT_SIZE = 64 * 1024,
    // ---- 安全接入段（默认全关：对应级不例化，系统主口逐位直通）------------
    // IOPMP 数据面过滤（master 侧）；配置窗口 4 KiB @IOPMP_BASE
    parameter bit          IOPMP_EN       = 1'b0,
    parameter logic [31:0] IOPMP_BASE     = 32'h0D00_0000,
    parameter int unsigned IOPMP_SRC_ID   = 0,
    // IOPMP 违规中断的 PLIC 源号（源 1 预留给 L2 ECC，故缺省 2）
    parameter int unsigned IOPMP_PLIC_SRC = 2,
    // Zone 属性插入 + TEE 总线鉴权；配置窗口 4 KiB @TEE_CFG_BASE
    parameter bit          ZONE_EN        = 1'b0,
    parameter logic [31:0] TEE_CFG_BASE   = 32'h0D00_1000,
    // PIC 安全中断分组（TEE 扩展寄存器 + 奇偶/篡改指示）
    parameter bit          TEE_EXT        = 1'b0
) (
    input  logic              clk,
    input  logic              rst_n,

    // ---- 每核 AXI4 主口（来自 `openpif_cluster`）---------------------------
    input  logic [N_CORES-1:0][BUS_ID_W-1:0]  c_arid,
    input  logic [N_CORES-1:0][PA_W-1:0]      c_araddr,
    input  logic [N_CORES-1:0][7:0]           c_arlen,
    input  logic [N_CORES-1:0][2:0]           c_arsize,
    input  logic [N_CORES-1:0][1:0]           c_arburst,
    input  logic [N_CORES-1:0]                c_arlock,
    input  logic [N_CORES-1:0][3:0]           c_arcache,
    input  logic [N_CORES-1:0][2:0]           c_arprot,
    input  logic [N_CORES-1:0][1:0]           c_ardomain,
    input  logic [N_CORES-1:0][3:0]           c_arsnoop,
    input  logic [N_CORES-1:0]                c_arvalid,
    output logic [N_CORES-1:0]                c_arready,
    output logic [N_CORES-1:0][BUS_ID_W-1:0]  c_rid,
    output logic [N_CORES-1:0][127:0]         c_rdata,
    output logic [N_CORES-1:0][3:0]           c_rresp,
    output logic [N_CORES-1:0]                c_rlast,
    output logic [N_CORES-1:0]                c_rvalid,
    input  logic [N_CORES-1:0]                c_rready,

    input  logic [N_CORES-1:0][BUS_ID_W-1:0]  c_awid,
    input  logic [N_CORES-1:0][PA_W-1:0]      c_awaddr,
    input  logic [N_CORES-1:0][7:0]           c_awlen,
    input  logic [N_CORES-1:0][2:0]           c_awsize,
    input  logic [N_CORES-1:0][1:0]           c_awburst,
    input  logic [N_CORES-1:0]                c_awlock,
    input  logic [N_CORES-1:0][3:0]           c_awcache,
    input  logic [N_CORES-1:0][2:0]           c_awprot,
    input  logic [N_CORES-1:0][2:0]           c_awbar,
    input  logic [N_CORES-1:0][1:0]           c_awdomain,
    input  logic [N_CORES-1:0][3:0]           c_awsnoop,
    input  logic [N_CORES-1:0]                c_awvalid,
    output logic [N_CORES-1:0]                c_awready,
    input  logic [N_CORES-1:0][127:0]         c_wdata,
    input  logic [N_CORES-1:0][15:0]          c_wstrb,
    input  logic [N_CORES-1:0]                c_wlast,
    input  logic [N_CORES-1:0]                c_wvalid,
    output logic [N_CORES-1:0]                c_wready,
    output logic [N_CORES-1:0][BUS_ID_W-1:0]  c_bid,
    output logic [N_CORES-1:0][1:0]           c_bresp,
    output logic [N_CORES-1:0]                c_bvalid,
    input  logic [N_CORES-1:0]                c_bready,

    // ---- Zone / TEE 属性与鉴权输入 ----------------------------------------
    // 每核当前 Zone（来自 cluster 的 `core(x)_pad_zoneid[3:0]`）
    input  logic [N_CORES-1:0][3:0]           c_zoneid,
    // 每核处于 Debug Mode（halted）→ 该核的访存记为调试口访问（req_dbg）
    input  logic [N_CORES-1:0]                c_dbg,
    // TEE 安全使能（pad 层；与 core_top 的 `dbg_sec_en` 同式）
    input  logic                              mdbgen_i,
    input  logic [15:0]                       zdbgen_i,

    // ---- PIC 非 AXI 输入 / 中断输出 ---------------------------------------
    input  logic [N_SRC-1:0]  irq_src_i,
    input  logic [N_SRC-1:0]  irq_src_pulse_i,
    input  logic [63:0]       sys_cnt_i,
    output logic [6*N_CORES-1:0] irq_o,
    // PIC TEE 篡改指示（TEE_EXT=0 恒 0；接顶层复位控制器）
    output logic              par_violation_o,
    // TEE 总线鉴权粘滞违规（ZONE_EN=0 恒 0；接顶层复位控制器）
    output logic              tee_viol_o,
    // IOPMP 违规中断电平（接 PIC 的 IOPMP_PLIC_SRC 源；IOPMP_EN=0 恒 0）
    output logic              iopmp_irq_o,

    // ---- 系统 AXI4 主口（SoC 对外，接 RAM/互连）---------------------------
    output logic [BUS_ID_W-1:0]  m_arid,
    output logic [PA_W-1:0]      m_araddr,
    output logic [7:0]           m_arlen,
    output logic [2:0]           m_arsize,
    output logic [1:0]           m_arburst,
    output logic                 m_arlock,
    output logic [3:0]           m_arcache,
    output logic [2:0]           m_arprot,
    output logic [1:0]           m_ardomain,
    output logic [3:0]           m_arsnoop,
    output logic [3:0]           m_arzoneid,
    output logic                 m_arvalid,
    input  logic                 m_arready,
    input  logic [BUS_ID_W-1:0]  m_rid,
    input  logic [127:0]         m_rdata,
    input  logic [3:0]           m_rresp,
    input  logic                 m_rlast,
    input  logic                 m_rvalid,
    output logic                 m_rready,

    output logic [BUS_ID_W-1:0]  m_awid,
    output logic [PA_W-1:0]      m_awaddr,
    output logic [7:0]           m_awlen,
    output logic [2:0]           m_awsize,
    output logic [1:0]           m_awburst,
    output logic                 m_awlock,
    output logic [3:0]           m_awcache,
    output logic [2:0]           m_awprot,
    output logic [2:0]           m_awbar,
    output logic [1:0]           m_awdomain,
    output logic [3:0]           m_awsnoop,
    output logic [3:0]           m_awzoneid,
    output logic                 m_awvalid,
    input  logic                 m_awready,
    output logic [127:0]         m_wdata,
    output logic [15:0]          m_wstrb,
    output logic                 m_wlast,
    output logic                 m_wvalid,
    input  logic                 m_wready,
    input  logic [BUS_ID_W-1:0]  m_bid,
    input  logic [1:0]           m_bresp,
    input  logic                 m_bvalid,
    output logic                 m_bready
);

  // ===========================================================================
  // 每核分路器
  // ===========================================================================
  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_s_arid;
  logic [N_CORES-1:0][PA_W-1:0]      pt_s_araddr;
  logic [N_CORES-1:0][7:0]           pt_s_arlen;
  logic [N_CORES-1:0][2:0]           pt_s_arsize;
  logic [N_CORES-1:0][1:0]           pt_s_arburst;
  logic [N_CORES-1:0]                pt_s_arlock;
  logic [N_CORES-1:0][3:0]           pt_s_arcache;
  logic [N_CORES-1:0][2:0]           pt_s_arprot;
  logic [N_CORES-1:0][1:0]           pt_s_ardomain;
  logic [N_CORES-1:0][3:0]           pt_s_arsnoop;
  logic [N_CORES-1:0][3:0]           pt_s_arzoneid;
  logic [N_CORES-1:0]                pt_s_arvalid;
  logic [N_CORES-1:0]                pt_s_arready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_s_rid;
  logic [N_CORES-1:0][127:0]         pt_s_rdata;
  logic [N_CORES-1:0][3:0]           pt_s_rresp;
  logic [N_CORES-1:0]                pt_s_rlast;
  logic [N_CORES-1:0]                pt_s_rvalid;
  logic [N_CORES-1:0]                pt_s_rready;

  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_s_awid;
  logic [N_CORES-1:0][PA_W-1:0]      pt_s_awaddr;
  logic [N_CORES-1:0][7:0]           pt_s_awlen;
  logic [N_CORES-1:0][2:0]           pt_s_awsize;
  logic [N_CORES-1:0][1:0]           pt_s_awburst;
  logic [N_CORES-1:0]                pt_s_awlock;
  logic [N_CORES-1:0][3:0]           pt_s_awcache;
  logic [N_CORES-1:0][2:0]           pt_s_awprot;
  logic [N_CORES-1:0][2:0]           pt_s_awbar;
  logic [N_CORES-1:0][1:0]           pt_s_awdomain;
  logic [N_CORES-1:0][3:0]           pt_s_awsnoop;
  logic [N_CORES-1:0][3:0]           pt_s_awzoneid;
  logic [N_CORES-1:0]                pt_s_awvalid;
  logic [N_CORES-1:0]                pt_s_awready;
  logic [N_CORES-1:0][127:0]         pt_s_wdata;
  logic [N_CORES-1:0][15:0]          pt_s_wstrb;
  logic [N_CORES-1:0]                pt_s_wlast;
  logic [N_CORES-1:0]                pt_s_wvalid;
  logic [N_CORES-1:0]                pt_s_wready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_s_bid;
  logic [N_CORES-1:0][1:0]           pt_s_bresp;
  logic [N_CORES-1:0]                pt_s_bvalid;
  logic [N_CORES-1:0]                pt_s_bready;

  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_p_arid;
  logic [N_CORES-1:0][31:0]          pt_p_araddr;
  logic [N_CORES-1:0][7:0]           pt_p_arlen;
  logic [N_CORES-1:0][2:0]           pt_p_arsize;
  logic [N_CORES-1:0][1:0]           pt_p_arburst;
  logic [N_CORES-1:0][2:0]           pt_p_arprot;
  logic [N_CORES-1:0]                pt_p_arvalid;
  logic [N_CORES-1:0]                pt_p_arready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_p_rid;
  logic [N_CORES-1:0][31:0]          pt_p_rdata;
  logic [N_CORES-1:0][1:0]           pt_p_rresp;
  logic [N_CORES-1:0]                pt_p_rlast;
  logic [N_CORES-1:0]                pt_p_rvalid;
  logic [N_CORES-1:0]                pt_p_rready;

  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_p_awid;
  logic [N_CORES-1:0][31:0]          pt_p_awaddr;
  logic [N_CORES-1:0][7:0]           pt_p_awlen;
  logic [N_CORES-1:0][2:0]           pt_p_awsize;
  logic [N_CORES-1:0][1:0]           pt_p_awburst;
  logic [N_CORES-1:0][2:0]           pt_p_awprot;
  logic [N_CORES-1:0]                pt_p_awvalid;
  logic [N_CORES-1:0]                pt_p_awready;
  logic [N_CORES-1:0][31:0]          pt_p_wdata;
  logic [N_CORES-1:0][3:0]           pt_p_wstrb;
  logic [N_CORES-1:0]                pt_p_wlast;
  logic [N_CORES-1:0]                pt_p_wvalid;
  logic [N_CORES-1:0]                pt_p_wready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  pt_p_bid;
  logic [N_CORES-1:0][1:0]           pt_p_bresp;
  logic [N_CORES-1:0]                pt_p_bvalid;
  logic [N_CORES-1:0]                pt_p_bready;

  // ===========================================================================
  // 每核核侧 bundle：`openpif_zone_attr` 之后（ZONE_EN=0 时纯直连，属性恒 0）
  // ===========================================================================
  logic [N_CORES-1:0][BUS_ID_W-1:0]  zc_arid;
  logic [N_CORES-1:0][PA_W-1:0]      zc_araddr;
  logic [N_CORES-1:0][7:0]           zc_arlen;
  logic [N_CORES-1:0][2:0]           zc_arsize;
  logic [N_CORES-1:0][1:0]           zc_arburst;
  logic [N_CORES-1:0]                zc_arlock;
  logic [N_CORES-1:0][3:0]           zc_arcache;
  logic [N_CORES-1:0][2:0]           zc_arprot;
  logic [N_CORES-1:0][1:0]           zc_ardomain;
  logic [N_CORES-1:0][3:0]           zc_arsnoop;
  logic [N_CORES-1:0][3:0]           zc_arzoneid;
  logic [N_CORES-1:0]                zc_arvalid;
  logic [N_CORES-1:0]                zc_arready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  zc_rid;
  logic [N_CORES-1:0][127:0]         zc_rdata;
  logic [N_CORES-1:0][3:0]           zc_rresp;
  logic [N_CORES-1:0]                zc_rlast;
  logic [N_CORES-1:0]                zc_rvalid;
  logic [N_CORES-1:0]                zc_rready;

  logic [N_CORES-1:0][BUS_ID_W-1:0]  zc_awid;
  logic [N_CORES-1:0][PA_W-1:0]      zc_awaddr;
  logic [N_CORES-1:0][7:0]           zc_awlen;
  logic [N_CORES-1:0][2:0]           zc_awsize;
  logic [N_CORES-1:0][1:0]           zc_awburst;
  logic [N_CORES-1:0]                zc_awlock;
  logic [N_CORES-1:0][3:0]           zc_awcache;
  logic [N_CORES-1:0][2:0]           zc_awprot;
  logic [N_CORES-1:0][2:0]           zc_awbar;
  logic [N_CORES-1:0][1:0]           zc_awdomain;
  logic [N_CORES-1:0][3:0]           zc_awsnoop;
  logic [N_CORES-1:0][3:0]           zc_awzoneid;
  logic [N_CORES-1:0]                zc_awvalid;
  logic [N_CORES-1:0]                zc_awready;
  logic [N_CORES-1:0][127:0]         zc_wdata;
  logic [N_CORES-1:0][15:0]          zc_wstrb;
  logic [N_CORES-1:0]                zc_wlast;
  logic [N_CORES-1:0]                zc_wvalid;
  logic [N_CORES-1:0]                zc_wready;
  logic [N_CORES-1:0][BUS_ID_W-1:0]  zc_bid;
  logic [N_CORES-1:0][1:0]           zc_bresp;
  logic [N_CORES-1:0]                zc_bvalid;
  logic [N_CORES-1:0]                zc_bready;

  for (genvar gz = 0; gz < N_CORES; gz++) begin : g_zone
    if (ZONE_EN) begin : g_tag
      openpif_zone_attr #(
        .ID_W   (BUS_ID_W),
        .DATA_W (128),
        .USER_W (8),
        .ZONE_W (4)
      ) u_zone (
        .zoneid_i (c_zoneid[gz]),
        .tag_en_i (1'b1),

        .s_arid (c_arid[gz]), .s_araddr (c_araddr[gz]),
        .s_arlen (c_arlen[gz]), .s_arsize (c_arsize[gz]),
        .s_arburst (c_arburst[gz]), .s_arlock (c_arlock[gz]),
        .s_arcache (c_arcache[gz]), .s_arprot (c_arprot[gz]),
        .s_ardomain (c_ardomain[gz]), .s_arsnoop (c_arsnoop[gz]),
        .s_arvalid (c_arvalid[gz]), .s_arready (c_arready[gz]),
        .s_rid (c_rid[gz]), .s_rdata (c_rdata[gz]),
        .s_rresp (c_rresp[gz]), .s_rlast (c_rlast[gz]),
        .s_rvalid (c_rvalid[gz]), .s_rready (c_rready[gz]),

        .s_awid (c_awid[gz]), .s_awaddr (c_awaddr[gz]),
        .s_awlen (c_awlen[gz]), .s_awsize (c_awsize[gz]),
        .s_awburst (c_awburst[gz]), .s_awlock (c_awlock[gz]),
        .s_awcache (c_awcache[gz]), .s_awprot (c_awprot[gz]),
        .s_awbar (c_awbar[gz]), .s_awdomain (c_awdomain[gz]),
        .s_awsnoop (c_awsnoop[gz]), .s_awvalid (c_awvalid[gz]),
        .s_awready (c_awready[gz]),
        .s_wdata (c_wdata[gz]), .s_wstrb (c_wstrb[gz]),
        .s_wlast (c_wlast[gz]), .s_wvalid (c_wvalid[gz]),
        .s_wready (c_wready[gz]),
        .s_bid (c_bid[gz]), .s_bresp (c_bresp[gz]),
        .s_bvalid (c_bvalid[gz]), .s_bready (c_bready[gz]),

        .m_arid (zc_arid[gz]), .m_araddr (zc_araddr[gz]),
        .m_arlen (zc_arlen[gz]), .m_arsize (zc_arsize[gz]),
        .m_arburst (zc_arburst[gz]), .m_arlock (zc_arlock[gz]),
        .m_arcache (zc_arcache[gz]), .m_arprot (zc_arprot[gz]),
        .m_ardomain (zc_ardomain[gz]), .m_arsnoop (zc_arsnoop[gz]),
        .m_aruser (), .m_arzoneid (zc_arzoneid[gz]),
        .m_arvalid (zc_arvalid[gz]), .m_arready (zc_arready[gz]),
        .m_rid (zc_rid[gz]), .m_rdata (zc_rdata[gz]),
        .m_rresp (zc_rresp[gz]), .m_rlast (zc_rlast[gz]),
        .m_rvalid (zc_rvalid[gz]), .m_rready (zc_rready[gz]),

        .m_awid (zc_awid[gz]), .m_awaddr (zc_awaddr[gz]),
        .m_awlen (zc_awlen[gz]), .m_awsize (zc_awsize[gz]),
        .m_awburst (zc_awburst[gz]), .m_awlock (zc_awlock[gz]),
        .m_awcache (zc_awcache[gz]), .m_awprot (zc_awprot[gz]),
        .m_awbar (zc_awbar[gz]), .m_awdomain (zc_awdomain[gz]),
        .m_awsnoop (zc_awsnoop[gz]), .m_awuser (),
        .m_awzoneid (zc_awzoneid[gz]),
        .m_awvalid (zc_awvalid[gz]), .m_awready (zc_awready[gz]),
        .m_wdata (zc_wdata[gz]), .m_wstrb (zc_wstrb[gz]),
        .m_wlast (zc_wlast[gz]), .m_wvalid (zc_wvalid[gz]),
        .m_wready (zc_wready[gz]),
        .m_bid (zc_bid[gz]), .m_bresp (zc_bresp[gz]),
        .m_bvalid (zc_bvalid[gz]), .m_bready (zc_bready[gz])
      );
    end else begin : g_no_tag
      assign zc_arid    = c_arid;
      assign zc_araddr  = c_araddr;
      assign zc_arlen   = c_arlen;
      assign zc_arsize  = c_arsize;
      assign zc_arburst = c_arburst;
      assign zc_arlock  = c_arlock;
      assign zc_arcache = c_arcache;
      assign zc_arprot  = c_arprot;
      assign zc_ardomain = c_ardomain;
      assign zc_arsnoop = c_arsnoop;
      assign zc_arzoneid = '0;
      assign zc_arvalid = c_arvalid;
      assign c_arready  = zc_arready;
      assign c_rid      = zc_rid;
      assign c_rdata    = zc_rdata;
      assign c_rresp    = zc_rresp;
      assign c_rlast    = zc_rlast;
      assign c_rvalid   = zc_rvalid;
      assign zc_rready  = c_rready;

      assign zc_awid    = c_awid;
      assign zc_awaddr  = c_awaddr;
      assign zc_awlen   = c_awlen;
      assign zc_awsize  = c_awsize;
      assign zc_awburst = c_awburst;
      assign zc_awlock  = c_awlock;
      assign zc_awcache = c_awcache;
      assign zc_awprot  = c_awprot;
      assign zc_awbar   = c_awbar;
      assign zc_awdomain = c_awdomain;
      assign zc_awsnoop = c_awsnoop;
      assign zc_awzoneid = '0;
      assign zc_awvalid = c_awvalid;
      assign c_awready  = zc_awready;
      assign zc_wdata   = c_wdata;
      assign zc_wstrb   = c_wstrb;
      assign zc_wlast   = c_wlast;
      assign zc_wvalid  = c_wvalid;
      assign c_wready   = zc_wready;
      assign c_bid      = zc_bid;
      assign c_bresp    = zc_bresp;
      assign c_bvalid   = zc_bvalid;
      assign zc_bready  = c_bready;
    end
  end

  for (genvar g = 0; g < N_CORES; g++) begin : g_port
    openpif_soc_port #(
      .PA_W       (PA_W),
      .ID_W       (BUS_ID_W),
      .PLIC_BASE  (PLIC_BASE),
      .CLINT_BASE (CLINT_BASE),
      .PLIC_SIZE  (PLIC_SIZE),
      .CLINT_SIZE (CLINT_SIZE)
    ) u_port (
      .clk (clk), .rst_n (rst_n),

      .c_arid (zc_arid[g]), .c_araddr (zc_araddr[g]), .c_arlen (zc_arlen[g]),
      .c_arsize (zc_arsize[g]), .c_arburst (zc_arburst[g]),
      .c_arlock (zc_arlock[g]), .c_arcache (zc_arcache[g]),
      .c_arprot (zc_arprot[g]), .c_ardomain (zc_ardomain[g]),
      .c_arsnoop (zc_arsnoop[g]), .c_arzoneid (zc_arzoneid[g]),
      .c_arvalid (zc_arvalid[g]), .c_arready (zc_arready[g]),
      .c_rid (zc_rid[g]), .c_rdata (zc_rdata[g]), .c_rresp (zc_rresp[g]),
      .c_rlast (zc_rlast[g]), .c_rvalid (zc_rvalid[g]), .c_rready (zc_rready[g]),

      .c_awid (zc_awid[g]), .c_awaddr (zc_awaddr[g]), .c_awlen (zc_awlen[g]),
      .c_awsize (zc_awsize[g]), .c_awburst (zc_awburst[g]),
      .c_awlock (zc_awlock[g]), .c_awcache (zc_awcache[g]),
      .c_awprot (zc_awprot[g]), .c_awbar (zc_awbar[g]),
      .c_awdomain (zc_awdomain[g]), .c_awsnoop (zc_awsnoop[g]),
      .c_awzoneid (zc_awzoneid[g]),
      .c_awvalid (zc_awvalid[g]), .c_awready (zc_awready[g]),
      .c_wdata (zc_wdata[g]), .c_wstrb (zc_wstrb[g]), .c_wlast (zc_wlast[g]),
      .c_wvalid (zc_wvalid[g]), .c_wready (zc_wready[g]),
      .c_bid (zc_bid[g]), .c_bresp (zc_bresp[g]), .c_bvalid (zc_bvalid[g]),
      .c_bready (zc_bready[g]),

      .p_arid (pt_p_arid[g]), .p_araddr (pt_p_araddr[g]),
      .p_arlen (pt_p_arlen[g]), .p_arsize (pt_p_arsize[g]),
      .p_arburst (pt_p_arburst[g]), .p_arprot (pt_p_arprot[g]),
      .p_aruser (),
      .p_arvalid (pt_p_arvalid[g]), .p_arready (pt_p_arready[g]),
      .p_rid (pt_p_rid[g]), .p_rdata (pt_p_rdata[g]),
      .p_rresp (pt_p_rresp[g]), .p_rlast (pt_p_rlast[g]),
      .p_rvalid (pt_p_rvalid[g]), .p_rready (pt_p_rready[g]),

      .p_awid (pt_p_awid[g]), .p_awaddr (pt_p_awaddr[g]),
      .p_awlen (pt_p_awlen[g]), .p_awsize (pt_p_awsize[g]),
      .p_awburst (pt_p_awburst[g]), .p_awprot (pt_p_awprot[g]),
      .p_awuser (),
      .p_awvalid (pt_p_awvalid[g]), .p_awready (pt_p_awready[g]),
      .p_wdata (pt_p_wdata[g]), .p_wstrb (pt_p_wstrb[g]),
      .p_wlast (pt_p_wlast[g]), .p_wvalid (pt_p_wvalid[g]),
      .p_wready (pt_p_wready[g]),
      .p_bid (pt_p_bid[g]), .p_bresp (pt_p_bresp[g]),
      .p_bvalid (pt_p_bvalid[g]), .p_bready (pt_p_bready[g]),

      .s_arid (pt_s_arid[g]), .s_araddr (pt_s_araddr[g]),
      .s_arlen (pt_s_arlen[g]), .s_arsize (pt_s_arsize[g]),
      .s_arburst (pt_s_arburst[g]), .s_arlock (pt_s_arlock[g]),
      .s_arcache (pt_s_arcache[g]), .s_arprot (pt_s_arprot[g]),
      .s_ardomain (pt_s_ardomain[g]), .s_arsnoop (pt_s_arsnoop[g]),
      .s_arzoneid (pt_s_arzoneid[g]), .s_arvalid (pt_s_arvalid[g]), .s_arready (pt_s_arready[g]),
      .s_rid (pt_s_rid[g]), .s_rdata (pt_s_rdata[g]),
      .s_rresp (pt_s_rresp[g]), .s_rlast (pt_s_rlast[g]),
      .s_rvalid (pt_s_rvalid[g]), .s_rready (pt_s_rready[g]),

      .s_awid (pt_s_awid[g]), .s_awaddr (pt_s_awaddr[g]),
      .s_awlen (pt_s_awlen[g]), .s_awsize (pt_s_awsize[g]),
      .s_awburst (pt_s_awburst[g]), .s_awlock (pt_s_awlock[g]),
      .s_awcache (pt_s_awcache[g]), .s_awprot (pt_s_awprot[g]),
      .s_awbar (pt_s_awbar[g]), .s_awdomain (pt_s_awdomain[g]),
      .s_awsnoop (pt_s_awsnoop[g]), .s_awzoneid (pt_s_awzoneid[g]),
      .s_awvalid (pt_s_awvalid[g]),
      .s_awready (pt_s_awready[g]),
      .s_wdata (pt_s_wdata[g]), .s_wstrb (pt_s_wstrb[g]),
      .s_wlast (pt_s_wlast[g]), .s_wvalid (pt_s_wvalid[g]),
      .s_wready (pt_s_wready[g]),
      .s_bid (pt_s_bid[g]), .s_bresp (pt_s_bresp[g]),
      .s_bvalid (pt_s_bvalid[g]), .s_bready (pt_s_bready[g])
    );
  end

  // ===========================================================================
  // 系统主口合并（128 bit）
  // ===========================================================================
  // merge 输出 → 安全接入段（`openpif_soc_syspath`）→ SoC 对外主口
  logic [BUS_ID_W-1:0]  sys_arid, sys_rid, sys_awid, sys_bid;
  logic [PA_W-1:0]      sys_araddr, sys_awaddr;
  logic [7:0]           sys_arlen, sys_awlen;
  logic [2:0]           sys_arsize, sys_awsize, sys_arprot, sys_awprot;
  logic [2:0]           sys_awbar;
  logic [1:0]           sys_arburst, sys_awburst, sys_ardomain, sys_awdomain;
  logic [3:0]           sys_arcache, sys_awcache, sys_arsnoop, sys_awsnoop;
  logic [3:0]           sys_arzoneid, sys_awzoneid;
  logic                 sys_ardbg, sys_awdbg;
  logic                 sys_arlock, sys_awlock;
  logic                 sys_arvalid, sys_arready, sys_awvalid, sys_awready;
  logic [127:0]         sys_rdata, sys_wdata;
  logic [3:0]           sys_rresp;
  logic [15:0]          sys_wstrb;
  logic                 sys_rlast, sys_rvalid, sys_rready;
  logic                 sys_wlast, sys_wvalid, sys_wready;
  logic [1:0]           sys_bresp;
  logic                 sys_bvalid, sys_bready;

  openpif_soc_axim_merge #(
    .N      (N_CORES),
    .ADDR_W (PA_W),
    .DATA_W (128),
    .STRB_W (16),
    .ID_W   (BUS_ID_W),
    .RESP_W (4)
  ) u_sys_merge (
    .clk (clk), .rst_n (rst_n),

    .s_arid (pt_s_arid), .s_araddr (pt_s_araddr), .s_arlen (pt_s_arlen),
    .s_arsize (pt_s_arsize), .s_arburst (pt_s_arburst),
    .s_arlock (pt_s_arlock), .s_arcache (pt_s_arcache),
    .s_arprot (pt_s_arprot), .s_ardomain (pt_s_ardomain),
    .s_arsnoop (pt_s_arsnoop), .s_arzoneid (pt_s_arzoneid),
    .s_ardbg (c_dbg),
    .s_arvalid (pt_s_arvalid),
    .s_arready (pt_s_arready),
    .s_rid (pt_s_rid), .s_rdata (pt_s_rdata), .s_rresp (pt_s_rresp),
    .s_rlast (pt_s_rlast), .s_rvalid (pt_s_rvalid), .s_rready (pt_s_rready),

    .s_awid (pt_s_awid), .s_awaddr (pt_s_awaddr), .s_awlen (pt_s_awlen),
    .s_awsize (pt_s_awsize), .s_awburst (pt_s_awburst),
    .s_awlock (pt_s_awlock), .s_awcache (pt_s_awcache),
    .s_awprot (pt_s_awprot), .s_awbar (pt_s_awbar),
    .s_awdomain (pt_s_awdomain), .s_awsnoop (pt_s_awsnoop),
    .s_awzoneid (pt_s_awzoneid), .s_awdbg (c_dbg),
    .s_awvalid (pt_s_awvalid), .s_awready (pt_s_awready),
    .s_wdata (pt_s_wdata), .s_wstrb (pt_s_wstrb), .s_wlast (pt_s_wlast),
    .s_wvalid (pt_s_wvalid), .s_wready (pt_s_wready),
    .s_bid (pt_s_bid), .s_bresp (pt_s_bresp), .s_bvalid (pt_s_bvalid),
    .s_bready (pt_s_bready),

    .m_arid (sys_arid), .m_araddr (sys_araddr), .m_arlen (sys_arlen),
    .m_arsize (sys_arsize), .m_arburst (sys_arburst), .m_arlock (sys_arlock),
    .m_arcache (sys_arcache), .m_arprot (sys_arprot),
    .m_ardomain (sys_ardomain), .m_arsnoop (sys_arsnoop),
    .m_arzoneid (sys_arzoneid), .m_ardbg (sys_ardbg),
    .m_arvalid (sys_arvalid), .m_arready (sys_arready),
    .m_rid (sys_rid), .m_rdata (sys_rdata), .m_rresp (sys_rresp),
    .m_rlast (sys_rlast), .m_rvalid (sys_rvalid), .m_rready (sys_rready),

    .m_awid (sys_awid), .m_awaddr (sys_awaddr), .m_awlen (sys_awlen),
    .m_awsize (sys_awsize), .m_awburst (sys_awburst), .m_awlock (sys_awlock),
    .m_awcache (sys_awcache), .m_awprot (sys_awprot), .m_awbar (sys_awbar),
    .m_awdomain (sys_awdomain), .m_awsnoop (sys_awsnoop),
    .m_awzoneid (sys_awzoneid), .m_awdbg (sys_awdbg),
    .m_awvalid (sys_awvalid), .m_awready (sys_awready),
    .m_wdata (sys_wdata), .m_wstrb (sys_wstrb), .m_wlast (sys_wlast),
    .m_wvalid (sys_wvalid), .m_wready (sys_wready),
    .m_bid (sys_bid), .m_bresp (sys_bresp), .m_bvalid (sys_bvalid),
    .m_bready (sys_bready)
  );

  // Zone 属性在 merge 握手拍给出；IOPMP 数据面是单笔在途的状态机，真正驱动
  // 系统主口的 AR/AW 比 merge 握手晚一拍，故属性要在安全段后跟随（寄存一拍），
  // 保证 `m_*zoneid` 与 `m_*valid` 同拍有效。IOPMP_EN=0 时同一拍直通。
  generate
    if (IOPMP_EN) begin : g_zone_follow
      logic [3:0] ar_zone_q, aw_zone_q;
      always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
          ar_zone_q <= 4'd0;
          aw_zone_q <= 4'd0;
        end else begin
          if (sys_arvalid && sys_arready) ar_zone_q <= sys_arzoneid;
          if (sys_awvalid && sys_awready) aw_zone_q <= sys_awzoneid;
        end
      end
      assign m_arzoneid = m_arvalid ? ar_zone_q : 4'd0;
      assign m_awzoneid = m_awvalid ? aw_zone_q : 4'd0;
    end else begin : g_zone_direct
      assign m_arzoneid = sys_arzoneid;
      assign m_awzoneid = sys_awzoneid;
    end
  endgenerate

  // ===========================================================================
  // 安全接入段：IOPMP CSR/数据面 + TEE 鉴权 CSR/闸门
  //   IOPMP_EN=0 / ZONE_EN=0 时各级不例化（sys_* → m_* 逐位直连）
  // ===========================================================================
  openpif_soc_syspath #(
    .IOPMP_EN     (IOPMP_EN),
    .IOPMP_BASE   (IOPMP_BASE),
    .IOPMP_SRC_ID (IOPMP_SRC_ID),
    .ZONE_EN      (ZONE_EN),
    .TEE_CFG_BASE (TEE_CFG_BASE)
  ) u_syspath (
    .clk (clk), .rst_n (rst_n),

    .c_arzoneid (sys_arzoneid), .c_ardbg (sys_ardbg),
    .c_awzoneid (sys_awzoneid), .c_awdbg (sys_awdbg),
    .mdbgen_i (mdbgen_i), .zdbgen_i (zdbgen_i),
    .iopmp_irq_o (iopmp_irq_o), .tee_viol_o (tee_viol_o),

    .c_arid (sys_arid), .c_araddr (sys_araddr), .c_arlen (sys_arlen),
    .c_arsize (sys_arsize), .c_arburst (sys_arburst), .c_arlock (sys_arlock),
    .c_arcache (sys_arcache), .c_arprot (sys_arprot),
    .c_ardomain (sys_ardomain), .c_arsnoop (sys_arsnoop),
    .c_arvalid (sys_arvalid), .c_arready (sys_arready),
    .c_rid (sys_rid), .c_rdata (sys_rdata), .c_rresp (sys_rresp),
    .c_rlast (sys_rlast), .c_rvalid (sys_rvalid), .c_rready (sys_rready),

    .c_awid (sys_awid), .c_awaddr (sys_awaddr), .c_awlen (sys_awlen),
    .c_awsize (sys_awsize), .c_awburst (sys_awburst), .c_awlock (sys_awlock),
    .c_awcache (sys_awcache), .c_awprot (sys_awprot), .c_awbar (sys_awbar),
    .c_awdomain (sys_awdomain), .c_awsnoop (sys_awsnoop),
    .c_awvalid (sys_awvalid), .c_awready (sys_awready),
    .c_wdata (sys_wdata), .c_wstrb (sys_wstrb), .c_wlast (sys_wlast),
    .c_wvalid (sys_wvalid), .c_wready (sys_wready),
    .c_bid (sys_bid), .c_bresp (sys_bresp), .c_bvalid (sys_bvalid),
    .c_bready (sys_bready),

    .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen),
    .m_arsize (m_arsize), .m_arburst (m_arburst), .m_arlock (m_arlock),
    .m_arcache (m_arcache), .m_arprot (m_arprot),
    .m_ardomain (m_ardomain), .m_arsnoop (m_arsnoop),
    .m_arvalid (m_arvalid), .m_arready (m_arready),
    .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp),
    .m_rlast (m_rlast), .m_rvalid (m_rvalid), .m_rready (m_rready),

    .m_awid (m_awid), .m_awaddr (m_awaddr), .m_awlen (m_awlen),
    .m_awsize (m_awsize), .m_awburst (m_awburst), .m_awlock (m_awlock),
    .m_awcache (m_awcache), .m_awprot (m_awprot), .m_awbar (m_awbar),
    .m_awdomain (m_awdomain), .m_awsnoop (m_awsnoop),
    .m_awvalid (m_awvalid), .m_awready (m_awready),
    .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast),
    .m_wvalid (m_wvalid), .m_wready (m_wready),
    .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid),
    .m_bready (m_bready)
  );

  // ===========================================================================
  // PIC 从口合并（32 bit）
  // ===========================================================================
  logic [BUS_ID_W-1:0]  pic_arid, pic_rid, pic_awid, pic_bid;
  logic [31:0]          pic_araddr, pic_rdata, pic_awaddr, pic_wdata;
  logic [7:0]           pic_arlen, pic_awlen;
  logic [2:0]           pic_arsize, pic_awsize, pic_arprot, pic_awprot;
  logic [1:0]           pic_arburst, pic_awburst, pic_rresp, pic_bresp;
  logic                 pic_arvalid, pic_arready, pic_rlast, pic_rvalid, pic_rready;
  logic                 pic_awvalid, pic_awready, pic_wlast, pic_wvalid, pic_wready;
  logic                 pic_bvalid, pic_bready;
  logic [3:0]           pic_wstrb;

  openpif_soc_axim_merge #(
    .N      (N_CORES),
    .ADDR_W (32),
    .DATA_W (32),
    .STRB_W (4),
    .ID_W   (BUS_ID_W),
    .RESP_W (2)
  ) u_pic_merge (
    .clk (clk), .rst_n (rst_n),

    .s_arid (pt_p_arid), .s_araddr (pt_p_araddr), .s_arlen (pt_p_arlen),
    .s_arsize (pt_p_arsize), .s_arburst (pt_p_arburst),
    .s_arlock ('0), .s_arcache ('0), .s_arprot (pt_p_arprot),
    .s_ardomain ('0), .s_arsnoop ('0), .s_arzoneid ('0),
    .s_ardbg ('0), .s_arvalid (pt_p_arvalid),
    .s_arready (pt_p_arready),
    .s_rid (pt_p_rid), .s_rdata (pt_p_rdata), .s_rresp (pt_p_rresp),
    .s_rlast (pt_p_rlast), .s_rvalid (pt_p_rvalid), .s_rready (pt_p_rready),

    .s_awid (pt_p_awid), .s_awaddr (pt_p_awaddr), .s_awlen (pt_p_awlen),
    .s_awsize (pt_p_awsize), .s_awburst (pt_p_awburst),
    .s_awlock ('0), .s_awcache ('0), .s_awprot (pt_p_awprot),
    .s_awbar ('0), .s_awdomain ('0), .s_awsnoop ('0),
    .s_awzoneid ('0), .s_awdbg ('0),
    .s_awvalid (pt_p_awvalid), .s_awready (pt_p_awready),
    .s_wdata (pt_p_wdata), .s_wstrb (pt_p_wstrb), .s_wlast (pt_p_wlast),
    .s_wvalid (pt_p_wvalid), .s_wready (pt_p_wready),
    .s_bid (pt_p_bid), .s_bresp (pt_p_bresp), .s_bvalid (pt_p_bvalid),
    .s_bready (pt_p_bready),

    .m_arid (pic_arid), .m_araddr (pic_araddr), .m_arlen (pic_arlen),
    .m_arsize (pic_arsize), .m_arburst (pic_arburst),
    .m_arlock (), .m_arcache (), .m_arprot (pic_arprot),
    .m_ardomain (), .m_arsnoop (),
    .m_arzoneid (), .m_ardbg (),
    .m_arvalid (pic_arvalid), .m_arready (pic_arready),
    .m_rid (pic_rid), .m_rdata (pic_rdata), .m_rresp (pic_rresp),
    .m_rlast (pic_rlast), .m_rvalid (pic_rvalid), .m_rready (pic_rready),

    .m_awid (pic_awid), .m_awaddr (pic_awaddr), .m_awlen (pic_awlen),
    .m_awsize (pic_awsize), .m_awburst (pic_awburst),
    .m_awlock (), .m_awcache (), .m_awprot (pic_awprot),
    .m_awbar (), .m_awdomain (), .m_awsnoop (),
    .m_awzoneid (), .m_awdbg (),
    .m_awvalid (pic_awvalid), .m_awready (pic_awready),
    .m_wdata (pic_wdata), .m_wstrb (pic_wstrb), .m_wlast (pic_wlast),
    .m_wvalid (pic_wvalid), .m_wready (pic_wready),
    .m_bid (pic_bid), .m_bresp (pic_bresp), .m_bvalid (pic_bvalid),
    .m_bready (pic_bready)
  );

  // ===========================================================================
  // PIC：CLINT 外部使能本波 tie（CLINTEE=1 / STCE=0）
  //   IOPMP 违规中断按参数并到 PLIC 的一路源（默认源 2，源 1 留给 L2 ECC）
  // ===========================================================================
  localparam bit IOPMP_SRC_OK = (IOPMP_PLIC_SRC < N_SRC);
  logic [N_SRC-1:0] pic_src;

  generate
    if (IOPMP_SRC_OK) begin : g_iopmp_irq
      assign pic_src = irq_src_i |
                       (iopmp_irq_o
                          ? ({{(N_SRC-1){1'b0}}, 1'b1} << IOPMP_PLIC_SRC)
                          : {N_SRC{1'b0}});
    end else begin : g_no_iopmp_irq
      assign pic_src = irq_src_i;
    end
  endgenerate

  openpif_pic_top #(
    .N_CORES        (N_CORES),
    .N_SRC          (N_SRC),
    .ADDR_W         (32),
    .ID_W           (BUS_ID_W),
    .PLIC_BASE      (PLIC_BASE),
    .CLINT_BASE     (CLINT_BASE),
    .PLIC_SIZE      (PLIC_SIZE),
    .CLINT_SIZE     (CLINT_SIZE),
    .MTIME_INTERNAL (1'b0),
    .USE_AXUSER     (1'b0),
    .TEE_EXT        (TEE_EXT)
  ) u_pic (
    .clk (clk), .rst_n (rst_n),

    .s_axi_awid (pic_awid), .s_axi_awaddr (pic_awaddr),
    .s_axi_awlen (pic_awlen), .s_axi_awsize (pic_awsize),
    .s_axi_awburst (pic_awburst), .s_axi_awprot (pic_awprot),
    .s_axi_awuser (2'b11), .s_axi_awvalid (pic_awvalid),
    .s_axi_awready (pic_awready),
    .s_axi_wdata (pic_wdata), .s_axi_wstrb (pic_wstrb),
    .s_axi_wlast (pic_wlast), .s_axi_wvalid (pic_wvalid),
    .s_axi_wready (pic_wready),
    .s_axi_bid (pic_bid), .s_axi_bresp (pic_bresp),
    .s_axi_bvalid (pic_bvalid), .s_axi_bready (pic_bready),

    .s_axi_arid (pic_arid), .s_axi_araddr (pic_araddr),
    .s_axi_arlen (pic_arlen), .s_axi_arsize (pic_arsize),
    .s_axi_arburst (pic_arburst), .s_axi_arprot (pic_arprot),
    .s_axi_aruser (2'b11), .s_axi_arvalid (pic_arvalid),
    .s_axi_arready (pic_arready),
    .s_axi_rid (pic_rid), .s_axi_rdata (pic_rdata),
    .s_axi_rresp (pic_rresp), .s_axi_rlast (pic_rlast),
    .s_axi_rvalid (pic_rvalid), .s_axi_rready (pic_rready),

    .src_i (pic_src), .src_pulse_i (irq_src_pulse_i),
    .sys_cnt_i (sys_cnt_i),
    .clint_ee_i ({N_CORES{1'b1}}),
    .stce_i ({N_CORES{1'b0}}),
    .irq_o (irq_o),
    .par_violation_o (par_violation_o)
  );

endmodule
