// =============================================================================
// 文件: rtl/csr/openpif_zone_attr.sv
// 模块: openpif_zone_attr — 核主口 Zone 属性插入（TEE 总线属性的产生点）
//
// 职责
//   在「核/cluster 主口 → fabric」的边界上把当前 Zone ID 附加到每一笔 AR/AW：
//     * `m_arzoneid` / `m_awzoneid`：专用 4 bit 属性线（推荐 fabric 消费）；
//     * `m_aruser`   / `m_awuser`  ：同一属性在 AxUSER[3:0] 上的复用编码，
//       供只有 user 通道的商用 IP（IOPMP / 互连）消费。
//   两侧其余 AXI4/ACE-lite 信号逐位直通，本模块**无状态**（组合旁路）：属性在
//   下游 AR/AW 握手拍被采样，与请求同拍到达，不需要额外的 tag 队列。
//
// 语义/约束（@spec-ref rtl/cluster/openpif_cluster_lpm_tee.sv §2 的 zoneid 源）
//   * `zoneid_i` 即 `core(x)_pad_zoneid[3:0]`（= 该核 `mzoneid[3:0]` 镜像）。
//   * `tag_en_i=0`（复位缺省）时属性线与 AxUSER 恒 0：接上本模块不改既有行为。
//   * Zone 切换（M 态 TF 写 `mzoneid`）与在飞传输的先后顺序由 TF 负责：切换前
//     必须用 fence/barrier 排空，或保证被切换核无在飞请求。本模块不缓存属性，
//     因此不存在「旧请求带新 zone」以外的失配来源。
//   * `AxUSER` 其余高位保持 0（本仓 SoC 主口原本没有 user 通道，`BUS_PROT_DEFAULT`
//     之外没有既有 user 语义）。
//
// 时序: 纯组合（0 拍延迟），无时钟/复位。
//
// @spec-ref inputs_docs/user_manual_r3s1/user_manual_r3s1.md §9.3（Zone 安全模型）
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §4.9（表 4.10）
// =============================================================================

module openpif_zone_attr
  import openpif_params_pkg::*;
#(
    parameter int unsigned ID_W   = 4,
    parameter int unsigned DATA_W = 128,
    // AxUSER 通道宽度（fabric 侧）；属性占低 4 bit。
    parameter int unsigned USER_W = 8,
    // Zone 属性位宽（手册表 4.10：core(x)_pad_zoneid[3:0]）。
    parameter int unsigned ZONE_W = 4
) (
    // ---- 属性输入 --------------------------------------------------------
    input  logic [ZONE_W-1:0]            zoneid_i,
    input  logic                         tag_en_i,

    // ---- 核侧（core / cluster 主口，无 user 通道）------------------------
    input  logic [ID_W-1:0]              s_arid,
    input  logic [PA_W-1:0]              s_araddr,
    input  logic [7:0]                   s_arlen,
    input  logic [2:0]                   s_arsize,
    input  logic [1:0]                   s_arburst,
    input  logic                         s_arlock,
    input  logic [3:0]                   s_arcache,
    input  logic [2:0]                   s_arprot,
    input  logic [1:0]                   s_ardomain,
    input  logic [3:0]                   s_arsnoop,
    input  logic                         s_arvalid,
    output logic                         s_arready,
    output logic [ID_W-1:0]              s_rid,
    output logic [DATA_W-1:0]            s_rdata,
    output logic [3:0]                   s_rresp,
    output logic                         s_rlast,
    output logic                         s_rvalid,
    input  logic                         s_rready,

    input  logic [ID_W-1:0]              s_awid,
    input  logic [PA_W-1:0]              s_awaddr,
    input  logic [7:0]                   s_awlen,
    input  logic [2:0]                   s_awsize,
    input  logic [1:0]                   s_awburst,
    input  logic                         s_awlock,
    input  logic [3:0]                   s_awcache,
    input  logic [2:0]                   s_awprot,
    input  logic [2:0]                   s_awbar,
    input  logic [1:0]                   s_awdomain,
    input  logic [3:0]                   s_awsnoop,
    input  logic                         s_awvalid,
    output logic                         s_awready,
    input  logic [DATA_W-1:0]            s_wdata,
    input  logic [(DATA_W/8)-1:0]        s_wstrb,
    input  logic                         s_wlast,
    input  logic                         s_wvalid,
    output logic                         s_wready,
    output logic [ID_W-1:0]              s_bid,
    output logic [1:0]                   s_bresp,
    output logic                         s_bvalid,
    input  logic                         s_bready,

    // ---- fabric 侧（带 Zone 属性）---------------------------------------
    output logic [ID_W-1:0]              m_arid,
    output logic [PA_W-1:0]              m_araddr,
    output logic [7:0]                   m_arlen,
    output logic [2:0]                   m_arsize,
    output logic [1:0]                   m_arburst,
    output logic                         m_arlock,
    output logic [3:0]                   m_arcache,
    output logic [2:0]                   m_arprot,
    output logic [1:0]                   m_ardomain,
    output logic [3:0]                   m_arsnoop,
    output logic [USER_W-1:0]            m_aruser,
    output logic [ZONE_W-1:0]            m_arzoneid,
    output logic                         m_arvalid,
    input  logic                         m_arready,
    input  logic [ID_W-1:0]              m_rid,
    input  logic [DATA_W-1:0]            m_rdata,
    input  logic [3:0]                   m_rresp,
    input  logic                         m_rlast,
    input  logic                         m_rvalid,
    output logic                         m_rready,

    output logic [ID_W-1:0]              m_awid,
    output logic [PA_W-1:0]              m_awaddr,
    output logic [7:0]                   m_awlen,
    output logic [2:0]                   m_awsize,
    output logic [1:0]                   m_awburst,
    output logic                         m_awlock,
    output logic [3:0]                   m_awcache,
    output logic [2:0]                   m_awprot,
    output logic [2:0]                   m_awbar,
    output logic [1:0]                   m_awdomain,
    output logic [3:0]                   m_awsnoop,
    output logic [USER_W-1:0]            m_awuser,
    output logic [ZONE_W-1:0]            m_awzoneid,
    output logic                         m_awvalid,
    input  logic                         m_awready,
    output logic [DATA_W-1:0]            m_wdata,
    output logic [(DATA_W/8)-1:0]        m_wstrb,
    output logic                         m_wlast,
    output logic                         m_wvalid,
    input  logic                         m_wready,
    input  logic [ID_W-1:0]              m_bid,
    input  logic [1:0]                   m_bresp,
    input  logic                         m_bvalid,
    output logic                         m_bready
);

  // ---------------------------------------------------------------------------
  // Zone 属性（专用线 + AxUSER 复用编码）
  // ---------------------------------------------------------------------------
  logic [ZONE_W-1:0] zone_tag;
  assign zone_tag = tag_en_i ? zoneid_i : '0;

  assign m_arzoneid = zone_tag;
  assign m_awzoneid = zone_tag;
  assign m_aruser   = {{(USER_W-ZONE_W){1'b0}}, zone_tag};
  assign m_awuser   = {{(USER_W-ZONE_W){1'b0}}, zone_tag};

  // ---------------------------------------------------------------------------
  // 直通（读请求 / 读数据）
  // ---------------------------------------------------------------------------
  assign m_arid    = s_arid;
  assign m_araddr  = s_araddr;
  assign m_arlen   = s_arlen;
  assign m_arsize  = s_arsize;
  assign m_arburst = s_arburst;
  assign m_arlock  = s_arlock;
  assign m_arcache = s_arcache;
  assign m_arprot  = s_arprot;
  assign m_ardomain = s_ardomain;
  assign m_arsnoop = s_arsnoop;
  assign m_arvalid = s_arvalid;
  assign s_arready = m_arready;

  assign s_rid    = m_rid;
  assign s_rdata  = m_rdata;
  assign s_rresp  = m_rresp;
  assign s_rlast  = m_rlast;
  assign s_rvalid = m_rvalid;
  assign m_rready = s_rready;

  // ---------------------------------------------------------------------------
  // 直通（写请求 / 写响应）
  // ---------------------------------------------------------------------------
  assign m_awid    = s_awid;
  assign m_awaddr  = s_awaddr;
  assign m_awlen   = s_awlen;
  assign m_awsize  = s_awsize;
  assign m_awburst = s_awburst;
  assign m_awlock  = s_awlock;
  assign m_awcache = s_awcache;
  assign m_awprot  = s_awprot;
  assign m_awbar   = s_awbar;
  assign m_awdomain = s_awdomain;
  assign m_awsnoop = s_awsnoop;
  assign m_awvalid = s_awvalid;
  assign s_awready = m_awready;

  assign m_wdata  = s_wdata;
  assign m_wstrb  = s_wstrb;
  assign m_wlast  = s_wlast;
  assign m_wvalid = s_wvalid;
  assign s_wready = m_wready;

  assign s_bid    = m_bid;
  assign s_bresp  = m_bresp;
  assign s_bvalid = m_bvalid;
  assign m_bready = s_bready;

endmodule
