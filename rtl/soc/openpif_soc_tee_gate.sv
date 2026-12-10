// =============================================================================
// 文件: rtl/soc/openpif_soc_tee_gate.sv
// 模块: openpif_soc_tee_gate — SoC 系统主口上的 TEE 总线鉴权闸门
//
// 职责
//   把 `openpif_zone_auth` 的判定接到**真实事务通路**上：
//     * 读：AR 握手拍判定；拒绝时不向下游发 AR，本地按 ARLEN+1 拍回
//       `RRESP=DENY_RESP` 的 R（RID/RLAST 正确），与 `openpif_iopmp_axi` 同口径；
//     * 写：AW 握手拍判定；拒绝时不向下游发 AW，吸收 AWLEN+1 拍 W 后回一拍
//       `BRESP=DENY_RESP` 的 B，避免上游卡在 W 通道；
//     * 放行：AR/AW/W/R/B 全字段逐位直通（读响应 4 bit 宽，高位补 0）。
//   闸门读/写方向各**单笔在途**（与 `openpif_soc_axim_merge`、`openpif_soc_port`
//   同口径），因此拒绝路径不需要 tag 队列。
//
// 鉴权输入口径（SoC 总线无 priv/S 态区分）
//   * `priv_i` 由 `AxPROT[0]`（privileged）映射：1 → M（`openpif_zone_auth` 的
//     M 态恒放行），0 → S（`AUTH_EN=1` 时按 `dbg_sec_en` 鉴权）；
//   * `req_dbg_i` 来自 cluster 的 `halted`（Debug Mode 下 PB/抽象命令访存），
//     由 `openpif_soc_axim_merge` 按锁定的核选出；
//   * `zoneid_i` 来自同一握手的 Zone 属性（`openpif_zone_attr` → merge）。
//
// 配置
//   `openpif_zone_auth` 的两个实例（读/写）共享同一组配置写：`cfg_wr_i` 同拍写入
//   两边；`cfg_rdata_o` 对 STATUS(0x008) 做 OR（任一方向的粘滞违规），其余寄存器
//   两边内容恒相同，取读侧。复位后 CTRL=0 ⇒ 不鉴权、直通，接上本模块不改变既有
//   行为（`openpif_soc_fabric` 的 `ZONE_EN=0` 时整体不例化）。
//
// @spec-ref spec/ip/zone.md（Z-L3：外设访问带 zoneid + 目标端/主设备端放行）
// @spec-ref rtl/csr/openpif_zone_auth.sv 头注释（鉴权式与寄存器窗口）
// =============================================================================
module openpif_soc_tee_gate
  import openpif_params_pkg::*;
#(
    parameter int unsigned ID_W = 4
) (
    input  logic              clk,
    input  logic              rst_n,

    // ---- 请求属性（与 AR/AW 握手同拍）---------------------------------------
    input  logic [3:0]        c_arzoneid,
    input  logic              c_ardbg,
    input  logic [3:0]        c_awzoneid,
    input  logic              c_awdbg,

    // ---- TEE 安全使能（pad 层）--------------------------------------------
    input  logic              mdbgen_i,
    input  logic [15:0]       zdbgen_i,

    // ---- 配置窗口（由 `openpif_soc_tee_csr` 驱动；8 B 对齐）----------------
    input  logic              cfg_wr_i,
    input  logic [11:0]       cfg_addr_i,
    input  logic [63:0]       cfg_wdata_i,
    output logic [63:0]       cfg_rdata_o,
    output logic              viol_o,

    // ---- 上游：CSR 抽头后的系统 AXI4（128 bit）-----------------------------
    input  logic [ID_W-1:0]   c_arid,
    input  logic [PA_W-1:0]   c_araddr,
    input  logic [7:0]        c_arlen,
    input  logic [2:0]        c_arsize,
    input  logic [1:0]        c_arburst,
    input  logic              c_arlock,
    input  logic [3:0]        c_arcache,
    input  logic [2:0]        c_arprot,
    input  logic [1:0]        c_ardomain,
    input  logic [3:0]        c_arsnoop,
    input  logic              c_arvalid,
    output logic              c_arready,
    output logic [ID_W-1:0]   c_rid,
    output logic [127:0]      c_rdata,
    output logic [3:0]        c_rresp,
    output logic              c_rlast,
    output logic              c_rvalid,
    input  logic              c_rready,

    input  logic [ID_W-1:0]   c_awid,
    input  logic [PA_W-1:0]   c_awaddr,
    input  logic [7:0]        c_awlen,
    input  logic [2:0]        c_awsize,
    input  logic [1:0]        c_awburst,
    input  logic              c_awlock,
    input  logic [3:0]        c_awcache,
    input  logic [2:0]        c_awprot,
    input  logic [2:0]        c_awbar,
    input  logic [1:0]        c_awdomain,
    input  logic [3:0]        c_awsnoop,
    input  logic              c_awvalid,
    output logic              c_awready,
    input  logic [127:0]      c_wdata,
    input  logic [15:0]       c_wstrb,
    input  logic              c_wlast,
    input  logic              c_wvalid,
    output logic              c_wready,
    output logic [ID_W-1:0]   c_bid,
    output logic [1:0]        c_bresp,
    output logic              c_bvalid,
    input  logic              c_bready,

    // ---- 下游：IOPMP / 系统主口 --------------------------------------------
    output logic [ID_W-1:0]   m_arid,
    output logic [PA_W-1:0]   m_araddr,
    output logic [7:0]        m_arlen,
    output logic [2:0]        m_arsize,
    output logic [1:0]        m_arburst,
    output logic              m_arlock,
    output logic [3:0]        m_arcache,
    output logic [2:0]        m_arprot,
    output logic [1:0]        m_ardomain,
    output logic [3:0]        m_arsnoop,
    output logic              m_arvalid,
    input  logic              m_arready,
    input  logic [ID_W-1:0]   m_rid,
    input  logic [127:0]      m_rdata,
    input  logic [3:0]        m_rresp,
    input  logic              m_rlast,
    input  logic              m_rvalid,
    output logic              m_rready,

    output logic [ID_W-1:0]   m_awid,
    output logic [PA_W-1:0]   m_awaddr,
    output logic [7:0]        m_awlen,
    output logic [2:0]        m_awsize,
    output logic [1:0]        m_awburst,
    output logic              m_awlock,
    output logic [3:0]        m_awcache,
    output logic [2:0]        m_awprot,
    output logic [2:0]        m_awbar,
    output logic [1:0]        m_awdomain,
    output logic [3:0]        m_awsnoop,
    output logic              m_awvalid,
    input  logic              m_awready,
    output logic [127:0]      m_wdata,
    output logic [15:0]       m_wstrb,
    output logic              m_wlast,
    output logic              m_wvalid,
    input  logic              m_wready,
    input  logic [ID_W-1:0]   m_bid,
    input  logic [1:0]        m_bresp,
    input  logic              m_bvalid,
    output logic              m_bready
);

  logic        rd_deny_c, wr_deny_c;
  logic [1:0]  rd_resp_c, wr_resp_c;
  logic        rd_viol, wr_viol;
  logic [63:0] rd_cfg_rdata, wr_cfg_rdata;
  logic        rd_busy_q, wr_busy_q;

  // ---------------------------------------------------------------------------
  // 判定：读 / 写各一个 `openpif_zone_auth`，共享配置写
  // ---------------------------------------------------------------------------
  logic [1:0] rd_priv;
  assign rd_priv = c_arprot[0] ? 2'b11 : 2'b01;   // privileged → M（恒放行）

  logic rd_req_vld, wr_req_vld;

  openpif_zone_auth #(
    .ZONE_W   (4),
    .DENY_RESP(2'b11)
  ) u_auth_rd (
    .clk          (clk),
    .rst_n        (rst_n),
    .zoneid_i     (c_arzoneid),
    .priv_i       (rd_priv),
    .req_vld_i    (rd_req_vld),
    .req_wr_i     (1'b0),
    .req_dbg_i    (c_ardbg),
    .addr_i       (c_araddr),
    .mdbgen_i     (mdbgen_i),
    .zdbgen_i     (zdbgen_i),
    .cfg_wr_i     (cfg_wr_i),
    .cfg_addr_i   (cfg_addr_i),
    .cfg_wdata_i  (cfg_wdata_i),
    .cfg_rdata_o  (rd_cfg_rdata),
    .dbg_sec_en_o (),
    .deny_o       (rd_deny_c),
    .allow_o      (),
    .resp_o       (rd_resp_c),
    .deny_reason_o(),
    .viol_o       (rd_viol)
  );

  openpif_zone_auth #(
    .ZONE_W   (4),
    .DENY_RESP(2'b11)
  ) u_auth_wr (
    .clk          (clk),
    .rst_n        (rst_n),
    .zoneid_i     (c_awzoneid),
    .priv_i       ({1'b1, c_awprot[0]}),
    .req_vld_i    (wr_req_vld),
    .req_wr_i     (1'b1),
    .req_dbg_i    (c_awdbg),
    .addr_i       (c_awaddr),
    .mdbgen_i     (mdbgen_i),
    .zdbgen_i     (zdbgen_i),
    .cfg_wr_i     (cfg_wr_i),
    .cfg_addr_i   (cfg_addr_i),
    .cfg_wdata_i  (cfg_wdata_i),
    .cfg_rdata_o  (wr_cfg_rdata),
    .dbg_sec_en_o (),
    .deny_o       (wr_deny_c),
    .allow_o      (),
    .resp_o       (wr_resp_c),
    .deny_reason_o(),
    .viol_o       (wr_viol)
  );

  assign viol_o = rd_viol | wr_viol;

  // 读侧与前一次拒绝响应同拍不重复判定
  assign rd_req_vld = c_arvalid && !rd_busy_q;
  assign wr_req_vld = c_awvalid && !wr_busy_q;

  // ---------------------------------------------------------------------------
  // 配置读回（8 B 对齐；STATUS 取两方向 OR）
  // ---------------------------------------------------------------------------
  always_comb begin
    cfg_rdata_o = rd_cfg_rdata;
    if (cfg_addr_i == 12'h008) cfg_rdata_o = {63'd0, rd_cfg_rdata[0] | wr_cfg_rdata[0]};
  end

  // ---------------------------------------------------------------------------
  // 读通道
  // ---------------------------------------------------------------------------
  logic [ID_W-1:0]  rd_id_q;
  logic [7:0]       rd_len_q;
  logic [7:0]       rd_cnt_q;
  logic [1:0]       rd_resp_q;

  logic ar_fire;
  assign ar_fire = c_arvalid && c_arready;

  assign c_arready  = rd_busy_q ? 1'b0 : (rd_deny_c ? 1'b1 : m_arready);
  assign m_arvalid  = c_arvalid && !rd_deny_c && !rd_busy_q;
  assign m_arid     = c_arid;
  assign m_araddr   = c_araddr;
  assign m_arlen    = c_arlen;
  assign m_arsize   = c_arsize;
  assign m_arburst  = c_arburst;
  assign m_arlock   = c_arlock;
  assign m_arcache  = c_arcache;
  assign m_arprot   = c_arprot;
  assign m_ardomain = c_ardomain;
  assign m_arsnoop  = c_arsnoop;

  // 读响应：拒绝时本地回 ARLEN+1 拍；放行时直通
  logic rd_last;
  assign rd_last = (rd_cnt_q == rd_len_q);

  always_comb begin
    c_rid    = rd_id_q;
    c_rdata  = 128'd0;
    c_rresp  = 4'd0;
    c_rlast  = 1'b0;
    c_rvalid = 1'b0;
    m_rready = 1'b0;
    if (rd_busy_q) begin
      c_rvalid = 1'b1;
      c_rdata  = 128'd0;
      c_rresp  = {2'b00, rd_resp_q};
      c_rlast  = rd_last;
    end else begin
      c_rid    = m_rid;
      c_rdata  = m_rdata;
      c_rresp  = m_rresp;
      c_rlast  = m_rlast;
      c_rvalid = m_rvalid;
      m_rready = c_rready;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_busy_q <= 1'b0;
      rd_id_q   <= '0;
      rd_len_q  <= 8'd0;
      rd_cnt_q  <= 8'd0;
      rd_resp_q <= 2'd0;
    end else begin
      if (ar_fire && rd_deny_c) begin
        rd_busy_q <= 1'b1;
        rd_id_q   <= c_arid;
        rd_len_q  <= c_arlen;
        rd_cnt_q  <= 8'd0;
        rd_resp_q <= rd_resp_c;
      end else if (rd_busy_q && c_rready) begin
        if (rd_last) rd_busy_q <= 1'b0;
        else         rd_cnt_q  <= rd_cnt_q + 8'd1;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 写通道
  // ---------------------------------------------------------------------------
  logic             wr_bph_q;      // 0 = 吸 W 拍，1 = 等 B 握手
  logic [ID_W-1:0]  wr_id_q;
  logic [7:0]       wr_len_q;
  logic [7:0]       wr_cnt_q;
  logic [1:0]       wr_resp_q;

  logic aw_fire;
  assign aw_fire = c_awvalid && c_awready;

  assign c_awready  = wr_busy_q ? 1'b0 : (wr_deny_c ? 1'b1 : m_awready);
  assign m_awvalid  = c_awvalid && !wr_deny_c && !wr_busy_q;
  assign m_awid     = c_awid;
  assign m_awaddr   = c_awaddr;
  assign m_awlen    = c_awlen;
  assign m_awsize   = c_awsize;
  assign m_awburst  = c_awburst;
  assign m_awlock   = c_awlock;
  assign m_awcache  = c_awcache;
  assign m_awprot   = c_awprot;
  assign m_awbar    = c_awbar;
  assign m_awdomain = c_awdomain;
  assign m_awsnoop  = c_awsnoop;

  assign m_wdata = c_wdata;
  assign m_wstrb = c_wstrb;
  assign m_wlast = c_wlast;
  assign m_wvalid = c_wvalid && !wr_busy_q;
  assign c_wready = wr_busy_q ? !wr_bph_q : m_wready;

  logic wr_w_last;
  assign wr_w_last = (wr_cnt_q == wr_len_q);

  always_comb begin
    c_bid    = wr_id_q;
    c_bresp  = 2'd0;
    c_bvalid = 1'b0;
    m_bready = 1'b0;
    if (wr_busy_q) begin
      c_bid    = wr_id_q;
      c_bresp  = wr_resp_q;
      c_bvalid = wr_bph_q;
    end else begin
      c_bid    = m_bid;
      c_bresp  = m_bresp;
      c_bvalid = m_bvalid;
      m_bready = c_bready;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_busy_q <= 1'b0;
      wr_bph_q  <= 1'b0;
      wr_id_q   <= '0;
      wr_len_q  <= 8'd0;
      wr_cnt_q  <= 8'd0;
      wr_resp_q <= 2'd0;
    end else if (aw_fire && wr_deny_c) begin
      wr_busy_q <= 1'b1;
      wr_bph_q  <= 1'b0;
      wr_id_q   <= c_awid;
      wr_len_q  <= c_awlen;
      wr_cnt_q  <= 8'd0;
      wr_resp_q <= wr_resp_c;
    end else if (wr_busy_q) begin
      if (!wr_bph_q) begin
        // 吸收整笔 W 突发（AXI: 恰 AWLEN+1 拍）
        if (c_wvalid && c_wready) begin
          if (wr_w_last) wr_bph_q <= 1'b1;
          else           wr_cnt_q <= wr_cnt_q + 8'd1;
        end
      end else if (c_bready) begin
        wr_busy_q <= 1'b0;
      end
    end
  end

endmodule
