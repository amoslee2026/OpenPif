// openpif_soc_port.sv — 单核 AXI 主口 → {PIC 32 bit 从口, 系统 AXI 主口}（SI-A4 SoC 胶合）
//
// 职责
//   把 `openpif_core_top` 的 128 bit AXI4 主口按地址分成两路：
//     * 地址命中 PLIC / CLINT 窗口（参数 `PLIC_BASE`/`CLINT_BASE` + size）→ 转成
//       PIC 的 32 bit 单拍 AXI 从口访问（寄存器窗口走 NC 路径）；
//     * 其余地址 → 原样旁路到系统 AXI 主口（由 `openpif_soc_axim_merge` 多核合并）。
//
// as-built 主口口径（`rtl/l2/openpif_l2_nc.sv`、`verification/tb/integration/soc_smoke/soc_pic_shim.sv`）
//   * 读：NC 读是 ARLEN=0、ARSIZE=16 B 的单拍，ARADDR 是**精确字节地址**（claim
//     读 0x…_200004 不能下压）。PIC 侧按 4 B 字读，读回值放到 128 bit beat 的
//     字节 lane `addr[3:2]`；L2 再按 `addr[3]` 选 8 B，LSU 按 `pa[2:0]` 取字节。
//   * 写：AWADDR 16 B 对齐、AWLEN=0，单拍 W 带 WSTRB；PIC 侧把「每个有 strobe
//     的 4 B 组」拆成一笔 32 bit 写（地址 = AWADDR + 4*组号），B 响应按位 OR
//     汇总后回一拍。
//   * 读写各自**单笔在途**（`rd_open_q`/`wr_open_q`）：系统主口由合并器加锁，
//     PIC 只有一套寄存器总线；单笔在途是功能无损的流量整形，避免响应乱序仲裁。
//     局限：多核/多 MSHR 的读带宽被压到 1 笔在途（性能项，非功能项）。
//
// 不支持（与 `soc_pic_shim` 同口径）
//   * PIC 窗口的跨 4 B 字/非对齐访问：PIC 回 SLVERR（PLIC/CLINT 寄存器均为 32 bit）。
//   * PIC 窗口的突发读（ARLEN>0）或突发写（AWLEN>0）：回 SLVERR 并排空拍数。
//
// @spec-ref spec/design/soc_integration.md §1.6 §2.3 §2.4
// @spec-ref spec/ip/interrupt_bus.md §1.3–§1.5 §3.1
module openpif_soc_port #(
    parameter int unsigned PA_W       = 40,
    parameter int unsigned ID_W       = 4,
    parameter logic [31:0] PLIC_BASE  = 32'h0C00_0000,
    parameter logic [31:0] CLINT_BASE = 32'h0200_0000,
    parameter int unsigned PLIC_SIZE  = 4 * 1024 * 1024,
    parameter int unsigned CLINT_SIZE = 64 * 1024
) (
    input  logic              clk,
    input  logic              rst_n,

    // ---- 核侧 AXI4 主口（本模块为从端视角，128 bit 数据面）------------------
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
    // Zone 属性（`openpif_zone_attr` 直通；PIC 路径不消费，系统路径随 AR 直通）
    input  logic [3:0]        c_arzoneid,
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
    input  logic [3:0]        c_awzoneid,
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

    // ---- PIC 侧（32 bit 单拍 AXI4 主口）-----------------------------------
    output logic [ID_W-1:0]   p_arid,
    output logic [31:0]       p_araddr,
    output logic [7:0]        p_arlen,
    output logic [2:0]        p_arsize,
    output logic [1:0]        p_arburst,
    output logic [2:0]        p_arprot,
    output logic [1:0]        p_aruser,
    output logic              p_arvalid,
    input  logic              p_arready,
    input  logic [ID_W-1:0]   p_rid,
    input  logic [31:0]       p_rdata,
    input  logic [1:0]        p_rresp,
    input  logic              p_rlast,
    input  logic              p_rvalid,
    output logic              p_rready,

    output logic [ID_W-1:0]   p_awid,
    output logic [31:0]       p_awaddr,
    output logic [7:0]        p_awlen,
    output logic [2:0]        p_awsize,
    output logic [1:0]        p_awburst,
    output logic [2:0]        p_awprot,
    output logic [1:0]        p_awuser,
    output logic              p_awvalid,
    input  logic              p_awready,
    output logic [31:0]       p_wdata,
    output logic [3:0]        p_wstrb,
    output logic              p_wlast,
    output logic              p_wvalid,
    input  logic              p_wready,
    input  logic [ID_W-1:0]   p_bid,
    input  logic [1:0]        p_bresp,
    input  logic              p_bvalid,
    output logic              p_bready,

    // ---- 系统 AXI 主口（128 bit，单笔在途；交多核合并器）-------------------
    output logic [ID_W-1:0]   s_arid,
    output logic [PA_W-1:0]   s_araddr,
    output logic [7:0]        s_arlen,
    output logic [2:0]        s_arsize,
    output logic [1:0]        s_arburst,
    output logic              s_arlock,
    output logic [3:0]        s_arcache,
    output logic [2:0]        s_arprot,
    output logic [1:0]        s_ardomain,
    output logic [3:0]        s_arsnoop,
    output logic [3:0]        s_arzoneid,
    output logic              s_arvalid,
    input  logic              s_arready,
    input  logic [ID_W-1:0]   s_rid,
    input  logic [127:0]      s_rdata,
    input  logic [3:0]        s_rresp,
    input  logic              s_rlast,
    input  logic              s_rvalid,
    output logic              s_rready,

    output logic [ID_W-1:0]   s_awid,
    output logic [PA_W-1:0]   s_awaddr,
    output logic [7:0]        s_awlen,
    output logic [2:0]        s_awsize,
    output logic [1:0]        s_awburst,
    output logic              s_awlock,
    output logic [3:0]        s_awcache,
    output logic [2:0]        s_awprot,
    output logic [2:0]        s_awbar,
    output logic [1:0]        s_awdomain,
    output logic [3:0]        s_awsnoop,
    output logic [3:0]        s_awzoneid,
    output logic              s_awvalid,
    input  logic              s_awready,
    output logic [127:0]      s_wdata,
    output logic [15:0]       s_wstrb,
    output logic              s_wlast,
    output logic              s_wvalid,
    input  logic              s_wready,
    input  logic [ID_W-1:0]   s_bid,
    input  logic [1:0]        s_bresp,
    input  logic              s_bvalid,
    output logic              s_bready
);

  localparam logic [1:0] RESP_SLVERR = 2'b10;

  localparam logic [63:0] PLIC_LO  = 64'(PLIC_BASE);
  localparam logic [63:0] PLIC_HI  = PLIC_LO  + 64'(PLIC_SIZE);
  localparam logic [63:0] CLINT_LO = 64'(CLINT_BASE);
  localparam logic [63:0] CLINT_HI = CLINT_LO + 64'(CLINT_SIZE);

  // ===========================================================================
  // 窗口译码（64 bit 比较，避免 base+size 回绕）
  // ===========================================================================
  function automatic logic in_pic(input logic [PA_W-1:0] a);
    logic [63:0] e;
    e = 64'(a);
    in_pic = ((e >= PLIC_LO) && (e < PLIC_HI)) ||
             ((e >= CLINT_LO) && (e < CLINT_HI));
  endfunction

  logic       ar_pic, aw_pic;
  logic       ar_fire, aw_fire;

  assign ar_pic  = in_pic(c_araddr);
  assign aw_pic  = in_pic(c_awaddr);
  assign ar_fire = c_arvalid && c_arready;
  assign aw_fire = c_awvalid && c_awready;

  // ===========================================================================
  // 在途 / 路由寄存器
  //   rd_open_q/wr_open_q：本方向单笔在途；
  //   *_pic_q：当前这笔走 PIC（1）还是系统主口（0）。
  // ===========================================================================
  logic rd_open_q, rd_pic_q;
  logic wr_open_q, wr_pic_q;

  logic [PA_W-1:0] rd_addr_q;
  logic [ID_W-1:0] rd_id_q;
  logic [7:0]      rd_len_q;
  logic [31:0]     pic_rdata_q;
  logic [1:0]      pic_rresp_q;
  logic [7:0]      rd_beat_q;

  logic [PA_W-1:0] wr_addr_q;
  logic [ID_W-1:0] wr_id_q;
  logic [7:0]      wr_len_q;
  logic [127:0]    pic_wdata_q;
  logic [15:0]     pic_wstrb_q;
  logic [1:0]      pic_grp_q;
  logic [1:0]      pic_bresp_q;
  logic [7:0]      wr_beat_q;

  // ===========================================================================
  // 读通道：PCI 单拍读 / 突发排空 / 系统主口直通
  // ===========================================================================
  typedef enum logic [2:0] {
    PR_IDLE, PR_AR, PR_RW, PR_RESP, PR_ERR
  } pic_rd_e;
  pic_rd_e pic_rd_q;

  logic pic_rd_vld;      // PIC 读响应有效
  logic pic_rd_err_vld;  // PIC 突发读的错误排空响应有效

  always_comb begin
    pic_rd_vld     = (pic_rd_q == PR_RESP);
    pic_rd_err_vld = (pic_rd_q == PR_ERR);
  end

  // 读通道握手：PIC 立即接；系统主口按合并器授予（s_arready）接。
  assign c_arready = !rd_open_q && (ar_pic ? 1'b1 : s_arready);

  // 系统主口 AR 直通（地址/属性由核保持到握手；握手后合并器已锁定，不再需要）
  assign s_arvalid  = c_arvalid && !ar_pic && !rd_open_q;
  assign s_arid     = c_arid;
  assign s_araddr   = c_araddr;
  assign s_arlen    = c_arlen;
  assign s_arsize   = c_arsize;
  assign s_arburst  = c_arburst;
  assign s_arlock   = c_arlock;
  assign s_arcache  = c_arcache;
  assign s_arprot   = c_arprot;
  assign s_ardomain = c_ardomain;
  assign s_arsnoop  = c_arsnoop;
  assign s_arzoneid = c_arzoneid;

  // PIC 读命令（单拍 4 B 字；精确字节地址低 32 位）
  assign p_arid    = rd_id_q;
  assign p_araddr  = rd_addr_q[31:0];
  assign p_arlen   = 8'd0;
  assign p_arsize  = 3'b010;
  assign p_arburst = 2'b01;
  assign p_arprot  = 3'b000;
  assign p_aruser  = 2'b11;
  assign p_arvalid = (pic_rd_q == PR_AR);
  assign p_rready  = (pic_rd_q == PR_RW);

  // 读响应：单笔在途 ⇒ PIC 与系统主口互斥，按 rd_pic_q 选。
  always_comb begin
    c_rvalid = 1'b0;
    c_rid    = rd_id_q;
    c_rdata  = 128'd0;
    c_rresp  = 4'd0;
    c_rlast  = 1'b0;
    if (rd_open_q && rd_pic_q) begin
      if (pic_rd_vld) begin
        c_rvalid = 1'b1;
        c_rdata[32 * rd_addr_q[3:2] +: 32] = pic_rdata_q;
        c_rresp  = {2'b00, pic_rresp_q};
        c_rlast  = 1'b1;
      end else if (pic_rd_err_vld) begin
        c_rvalid = 1'b1;
        c_rresp  = {2'b00, RESP_SLVERR};
        c_rlast  = (rd_beat_q == rd_len_q);
      end
    end else if (rd_open_q && !rd_pic_q) begin
      c_rvalid = s_rvalid;
      c_rid    = s_rid;
      c_rdata  = s_rdata;
      c_rresp  = s_rresp;
      c_rlast  = s_rlast;
    end
  end

  assign s_rready = rd_open_q && !rd_pic_q && c_rready;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_open_q <= 1'b0;
      rd_pic_q  <= 1'b0;
      rd_addr_q <= '0;
      rd_id_q   <= '0;
      rd_len_q  <= '0;
      rd_beat_q <= '0;
      pic_rdata_q <= 32'd0;
      pic_rresp_q <= 2'd0;
      pic_rd_q    <= PR_IDLE;
    end else begin
      // ---- 事务开关 ----
      if (ar_fire) begin
        rd_open_q <= 1'b1;
        rd_pic_q  <= ar_pic;
        rd_addr_q <= c_araddr;
        rd_id_q   <= c_arid;
        rd_len_q  <= c_arlen;
        rd_beat_q <= 8'd0;
      end
      if (rd_open_q && c_rvalid && c_rready && c_rlast) begin
        rd_open_q <= 1'b0;
      end

      // ---- PIC 读 FSM ----
      case (pic_rd_q)
        PR_IDLE: if (ar_fire && ar_pic) begin
          pic_rd_q <= (c_arlen == 8'd0) ? PR_AR : PR_ERR;
        end
        PR_AR: if (p_arready) pic_rd_q <= PR_RW;
        PR_RW: if (p_rvalid) begin
          pic_rdata_q <= p_rdata;
          pic_rresp_q <= p_rresp;
          pic_rd_q    <= PR_RESP;
        end
        PR_RESP: if (c_rready) pic_rd_q <= PR_IDLE;
        PR_ERR: if (c_rready) begin
          if (rd_beat_q == rd_len_q) pic_rd_q <= PR_IDLE;
          else                       rd_beat_q <= rd_beat_q + 8'd1;
        end
        default: pic_rd_q <= PR_IDLE;
      endcase
    end
  end

  // ===========================================================================
  // 写通道：PIC 按 strobe 拆 4 B 组 / 系统主口直通
  // ===========================================================================
  typedef enum logic [3:0] {
    PW_IDLE, PW_DATA, PW_SCAN, PW_AW, PW_W, PW_B, PW_RESP,
    PW_ERR_DATA, PW_ERR_B
  } pic_wr_e;
  pic_wr_e pic_wr_q;

  logic       pic_grp_found;
  logic [1:0] pic_grp_idx;

  always_comb begin
    pic_grp_found = 1'b0;
    pic_grp_idx   = 2'd0;
    for (int g = 3; g >= 0; g--) begin
      if ((g >= int'(pic_grp_q)) && (pic_wstrb_q[4*g +: 4] != 4'h0)) begin
        pic_grp_found = 1'b1;
        pic_grp_idx   = 2'(g);
      end
    end
  end

  // AW 握手：PIC 立即接；系统主口按合并器授予接。
  assign c_awready = !wr_open_q && (aw_pic ? 1'b1 : s_awready);

  assign s_awvalid  = c_awvalid && !aw_pic && !wr_open_q;
  assign s_awid     = c_awid;
  assign s_awaddr   = c_awaddr;
  assign s_awlen    = c_awlen;
  assign s_awsize   = c_awsize;
  assign s_awburst  = c_awburst;
  assign s_awlock   = c_awlock;
  assign s_awcache  = c_awcache;
  assign s_awprot   = c_awprot;
  assign s_awbar    = c_awbar;
  assign s_awdomain = c_awdomain;
  assign s_awsnoop  = c_awsnoop;
  assign s_awzoneid = c_awzoneid;

  // W 通道：AW 已受理后才按路由放行（核 bus master 保证 W 不早于对应 AW 被受理）。
  assign c_wready = wr_open_q && (wr_pic_q ? (pic_wr_q == PW_DATA) : s_wready);
  assign s_wvalid = c_wvalid && wr_open_q && !wr_pic_q;
  assign s_wdata  = c_wdata;
  assign s_wstrb  = c_wstrb;
  assign s_wlast  = c_wlast;

  // PIC 写命令：一笔 32 bit 单拍写 = 一个有 strobe 的 4 B 组
  assign p_awid    = wr_id_q;
  assign p_awaddr  = wr_addr_q[31:0] + 32'(4 * int'(pic_grp_idx));
  assign p_awlen   = 8'd0;
  assign p_awsize  = 3'b010;
  assign p_awburst = 2'b01;
  assign p_awprot  = 3'b000;
  assign p_awuser  = 2'b11;
  assign p_awvalid = (pic_wr_q == PW_AW);
  assign p_wdata   = pic_wdata_q[32 * pic_grp_idx +: 32];
  assign p_wstrb   = pic_wstrb_q[4 * pic_grp_idx +: 4];
  assign p_wlast   = 1'b1;
  assign p_wvalid  = (pic_wr_q == PW_W);
  assign p_bready  = (pic_wr_q == PW_B);

  // 写响应：PIC 与系统主口互斥
  logic pic_b_vld;
  assign pic_b_vld = (pic_wr_q == PW_RESP) || (pic_wr_q == PW_ERR_B);

  always_comb begin
    c_bvalid = 1'b0;
    c_bid    = wr_id_q;
    c_bresp  = 2'd0;
    if (wr_open_q && wr_pic_q) begin
      c_bvalid = pic_b_vld;
      c_bresp  = (pic_wr_q == PW_ERR_B) ? RESP_SLVERR : pic_bresp_q;
    end else if (wr_open_q && !wr_pic_q) begin
      c_bvalid = s_bvalid;
      c_bid    = s_bid;
      c_bresp  = s_bresp;
    end
  end

  assign s_bready = wr_open_q && !wr_pic_q && c_bready;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_open_q   <= 1'b0;
      wr_pic_q    <= 1'b0;
      wr_addr_q   <= '0;
      wr_id_q     <= '0;
      wr_len_q    <= '0;
      wr_beat_q   <= '0;
      pic_wdata_q <= '0;
      pic_wstrb_q <= '0;
      pic_grp_q   <= 2'd0;
      pic_bresp_q <= 2'd0;
      pic_wr_q    <= PW_IDLE;
    end else begin
      // ---- 事务开关 ----
      if (aw_fire) begin
        wr_open_q <= 1'b1;
        wr_pic_q  <= aw_pic;
        wr_addr_q <= c_awaddr;
        wr_id_q   <= c_awid;
        wr_len_q  <= c_awlen;
        wr_beat_q <= 8'd0;
      end
      if (wr_open_q && c_bvalid && c_bready) begin
        wr_open_q <= 1'b0;
      end

      // ---- PIC 写 FSM ----
      case (pic_wr_q)
        PW_IDLE: if (aw_fire && aw_pic) begin
          pic_wr_q <= (c_awlen == 8'd0) ? PW_DATA : PW_ERR_DATA;
        end
        PW_DATA: if (c_wvalid && c_wready) begin
          pic_wdata_q <= c_wdata;
          pic_wstrb_q <= c_wstrb;
          pic_grp_q   <= 2'd0;
          pic_bresp_q <= 2'd0;
          pic_wr_q    <= PW_SCAN;
        end
        PW_SCAN: pic_wr_q <= pic_grp_found ? PW_AW : PW_RESP;
        PW_AW: if (p_awready) pic_wr_q <= PW_W;
        PW_W:  if (p_wready)  pic_wr_q <= PW_B;
        PW_B: if (p_bvalid) begin
          pic_bresp_q <= pic_bresp_q | p_bresp;
          pic_grp_q   <= pic_grp_idx + 2'd1;
          pic_wr_q    <= PW_SCAN;
        end
        PW_RESP: if (c_bready) pic_wr_q <= PW_IDLE;
        PW_ERR_DATA: if (c_wvalid && c_wready) begin
          if (c_wlast || (wr_beat_q == wr_len_q)) pic_wr_q <= PW_ERR_B;
          else                                   wr_beat_q <= wr_beat_q + 8'd1;
        end
        PW_ERR_B: if (c_bready) pic_wr_q <= PW_IDLE;
        default: pic_wr_q <= PW_IDLE;
      endcase
    end
  end

  // ===========================================================================
  // 显式消费未用输入（PIC B/R 的 ID/last 在单拍单笔在途下无信息量）
  // ===========================================================================
  logic unused_ok;
  // PIC 窗口只有 32 bit 地址；PA_W 高位不参与译码，显式消费避免 lint 噪声。
  assign unused_ok = &{1'b0, p_rid, p_rlast, p_bid,
                       rd_addr_q[PA_W-1:32], wr_addr_q[PA_W-1:32]};

endmodule
