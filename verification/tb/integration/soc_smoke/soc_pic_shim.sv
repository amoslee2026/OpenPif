// =============================================================================
// 文件: verification/tb/integration/soc_smoke/soc_pic_shim.sv
// 模块: soc_pic_shim — core AXI4 主口 → {PIC 32 bit AXI 从口, RAM 128 bit 从口}
//
// 目的（verification/tb/integration/soc_smoke）:
//   给 `openpif_core_top` 的 128 bit AXI4 主口提供最小平台：
//     * 地址落在 PIC 窗口（PLIC_BASE..+PLIC_SIZE / CLINT_BASE..+CLINT_SIZE）→
//       转成 32 bit 单拍访问发给 `openpif_pic_top`；
//     * 其余地址 → 透传给 `cluster_axi_ram`（PORTS=1）。
//
// as-built 主口约定（本仓 core L2/bus 实测）:
//   * NC/Device **写**按 16 B 一拍（AxSIZE=4）、AWADDR 16 B 对齐，用 WSTRB 选字节；
//     本 shim 把「每个有 strobe 的 4 B 组」翻译成一笔 32 bit PIC 写（地址 =
//     AWADDR + 4*组号）。
//   * Device **读**按字节地址单拍（AxSIZE=2），直接取 ARADDR 低 32 位。
//   * 一笔一清（single outstanding），读写互斥；寄存器访问对带宽不敏感。
//
// 限制: PIC 路径不支持突发写（AWLEN>0 只消费首拍并回 SLVERR）；读只回 1 拍。
//   本 TB 程序只用 lw/sw。
//
// @spec-ref spec/ip/interrupt_bus.md §1.3–§1.5 §3.1
// @spec-ref verification/tb/integration/cluster/{run.sh,tb_cluster_2hart.sv}（Verilator 构建口径）
// =============================================================================

module soc_pic_shim #(
  parameter int unsigned PA_W       = 40,
  parameter int unsigned ID_W       = 4,
  parameter logic [39:0] PLIC_BASE  = 40'h00_0C00_0000,
  parameter logic [39:0] CLINT_BASE = 40'h00_0200_0000,
  parameter int unsigned PLIC_SIZE  = 4 * 1024 * 1024,
  parameter int unsigned CLINT_SIZE = 64 * 1024
) (
  input  logic              clk,
  input  logic              rst_n,

  // ---- core 主口（AXI4 slave 视角）----
  input  logic [ID_W-1:0]   c_arid,
  input  logic [PA_W-1:0]   c_araddr,
  input  logic [7:0]        c_arlen,
  input  logic [2:0]        c_arsize,
  input  logic [1:0]        c_arburst,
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

  // ---- PIC 32 bit AXI 从口 ----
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

  // ---- RAM 128 bit AXI 从口（接 cluster_axi_ram，PORTS=1）----
  output logic [ID_W-1:0]   r_arid,
  output logic [PA_W-1:0]   r_araddr,
  output logic [7:0]        r_arlen,
  output logic [2:0]        r_arsize,
  output logic [1:0]        r_arburst,
  output logic              r_arvalid,
  input  logic              r_arready,
  input  logic [ID_W-1:0]   r_rid,
  input  logic [127:0]      r_rdata,
  input  logic [1:0]        r_rresp,
  input  logic              r_rlast,
  input  logic              r_rvalid,
  output logic              r_rready,

  output logic [ID_W-1:0]   r_awid,
  output logic [PA_W-1:0]   r_awaddr,
  output logic [7:0]        r_awlen,
  output logic [2:0]        r_awsize,
  output logic [1:0]        r_awburst,
  output logic              r_awvalid,
  input  logic              r_awready,
  output logic [127:0]      r_wdata,
  output logic [15:0]       r_wstrb,
  output logic              r_wlast,
  output logic              r_wvalid,
  input  logic              r_wready,
  input  logic [ID_W-1:0]   r_bid,
  input  logic [1:0]        r_bresp,
  input  logic              r_bvalid,
  output logic              r_bready
);

  localparam logic [63:0] PLIC_LO  = {24'd0, PLIC_BASE};
  localparam logic [63:0] PLIC_HI  = PLIC_LO  + 64'(PLIC_SIZE);
  localparam logic [63:0] CLINT_LO = {24'd0, CLINT_BASE};
  localparam logic [63:0] CLINT_HI = CLINT_LO + 64'(CLINT_SIZE);

  function automatic logic in_pic(input logic [PA_W-1:0] a);
    logic [63:0] e;
    e = 64'(a);
    in_pic = ((e >= PLIC_LO) && (e < PLIC_HI)) ||
             ((e >= CLINT_LO) && (e < CLINT_HI));
  endfunction

  typedef enum logic [3:0] {
    S_IDLE,
    S_RAM_RD_REQ, S_RAM_RD_RSP,
    S_RAM_WR_REQ, S_RAM_WR_W, S_RAM_WR_B,
    S_PIC_RD_REQ, S_PIC_RD_RSP, S_PIC_R_RESP,
    S_PIC_WR_DATA, S_PIC_WR_SCAN, S_PIC_WR_ADDR, S_PIC_WR_W,
    S_PIC_WR_B, S_PIC_B_RESP
  } st_e;

  st_e               st_q;
  logic [PA_W-1:0]   addr_q;
  logic [ID_W-1:0]   id_q;
  logic [7:0]        len_q;
  logic [2:0]        size_q;
  logic [31:0]       pic_rdata_q;
  logic [1:0]        pic_rresp_q;

  // PIC 写：从 16 B 一拍 + WSTRB 中拆出 4 B 组
  logic [127:0]      wdata_q;
  logic [15:0]       wstrb_q;
  logic [1:0]        grp_q;
  logic [31:0]       pic_waddr_q;
  logic [31:0]       pic_wdata_q;
  logic [3:0]        pic_wstrb_q;
  logic [1:0]        pic_bresp_acc;

  logic [1:0]        scan_idx;
  logic              scan_found;
  always_comb begin
    scan_idx   = 2'd0;
    scan_found = 1'b0;
    for (int g = 3; g >= 0; g--) begin
      if ((g >= int'(grp_q)) && (wstrb_q[4*g +: 4] != 4'h0)) begin
        scan_found = 1'b1;
        scan_idx   = 2'(g);
      end
    end
  end

  // PIC 读的字节 lane（读地址是字节地址）
  logic [1:0] pic_lane;
  assign pic_lane = addr_q[3:2];

  // ---------------------------------------------------------------------------
  // 组合输出
  // ---------------------------------------------------------------------------
  always_comb begin
    c_awready = (st_q == S_IDLE);
    c_arready = (st_q == S_IDLE) && !c_awvalid;   // AW 优先，一笔一清
    c_wready  = 1'b0;
    c_bvalid  = 1'b0;
    c_bid     = id_q;
    c_bresp   = pic_bresp_acc;

    c_rvalid  = 1'b0;
    c_rid     = id_q;
    c_rdata   = 128'd0;
    c_rresp   = 4'b0000;
    c_rlast   = 1'b0;

    r_arid    = id_q;
    r_araddr  = addr_q;
    r_arlen   = len_q;
    r_arsize  = size_q;
    r_arburst = 2'b01;
    r_arvalid = 1'b0;
    r_awid    = id_q;
    r_awaddr  = addr_q;
    r_awlen   = len_q;
    r_awsize  = size_q;
    r_awburst = 2'b01;
    r_awvalid = 1'b0;
    r_wdata   = c_wdata;
    r_wstrb   = c_wstrb;
    r_wlast   = c_wlast;
    r_wvalid  = 1'b0;

    p_arid    = '0;
    p_araddr  = addr_q[31:0];
    p_arlen   = 8'd0;
    p_arsize  = 3'b010;
    p_arburst = 2'b01;
    p_arprot  = 3'b000;
    p_aruser  = 2'b11;
    p_arvalid = 1'b0;
    p_awid    = '0;
    p_awaddr  = pic_waddr_q;
    p_awlen   = 8'd0;
    p_awsize  = 3'b010;
    p_awburst = 2'b01;
    p_awprot  = 3'b000;
    p_awuser  = 2'b11;
    p_awvalid = 1'b0;
    p_wdata   = pic_wdata_q;
    p_wstrb   = pic_wstrb_q;
    p_wlast   = 1'b1;
    p_wvalid  = 1'b0;

    case (st_q)
      S_RAM_RD_REQ: r_arvalid = 1'b1;
      S_RAM_RD_RSP: begin
        c_rvalid = r_rvalid;
        c_rid    = r_rid;
        c_rdata  = r_rdata;
        c_rresp  = {2'b00, r_rresp};
        c_rlast  = r_rlast;
      end
      S_RAM_WR_REQ: r_awvalid = 1'b1;
      S_RAM_WR_W: begin
        r_wvalid = c_wvalid;
        c_wready = r_wready;
      end
      S_RAM_WR_B: begin
        c_bvalid = r_bvalid;
        c_bid    = r_bid;
        c_bresp  = r_bresp;
      end
      S_PIC_RD_REQ: p_arvalid = 1'b1;
      S_PIC_RD_RSP: p_rready = 1'b1;
      S_PIC_R_RESP: begin
        c_rvalid = 1'b1;
        c_rresp  = {2'b00, pic_rresp_q};
        c_rlast  = 1'b1;
        c_rdata[32*pic_lane +: 32] = pic_rdata_q;
      end
      S_PIC_WR_DATA: c_wready = 1'b1;
      S_PIC_WR_ADDR: p_awvalid = 1'b1;
      S_PIC_WR_W:    p_wvalid  = 1'b1;
      S_PIC_WR_B:    p_bready  = 1'b1;
      S_PIC_B_RESP: begin
        c_bvalid = 1'b1;
        c_bresp  = pic_bresp_acc;
      end
      default: ;
    endcase
  end

  assign r_rready = c_rready;
  assign r_bready = c_bready;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q          <= S_IDLE;
      addr_q        <= '0;
      id_q          <= '0;
      len_q         <= '0;
      size_q        <= '0;
      pic_rdata_q   <= '0;
      pic_rresp_q   <= '0;
      wdata_q       <= '0;
      wstrb_q       <= '0;
      grp_q         <= '0;
      pic_waddr_q   <= '0;
      pic_wdata_q   <= '0;
      pic_wstrb_q   <= '0;
      pic_bresp_acc <= '0;
    end else begin
      case (st_q)
        S_IDLE: begin
          if (c_awvalid && c_awready) begin
            addr_q <= c_awaddr;
            id_q   <= c_awid;
            len_q  <= c_awlen;
            size_q <= c_awsize;
            st_q   <= in_pic(c_awaddr) ? S_PIC_WR_DATA : S_RAM_WR_REQ;
          end else if (c_arvalid && c_arready) begin
            addr_q <= c_araddr;
            id_q   <= c_arid;
            len_q  <= c_arlen;
            size_q <= c_arsize;
            st_q   <= in_pic(c_araddr) ? S_PIC_RD_REQ : S_RAM_RD_REQ;
          end
        end
        // ---- RAM 读 ----
        S_RAM_RD_REQ: if (r_arready) st_q <= S_RAM_RD_RSP;
        S_RAM_RD_RSP: if (r_rvalid && c_rready && r_rlast) st_q <= S_IDLE;
        // ---- RAM 写 ----
        S_RAM_WR_REQ: if (r_awready) st_q <= S_RAM_WR_W;
        S_RAM_WR_W: if (c_wvalid && c_wready && c_wlast) st_q <= S_RAM_WR_B;
        S_RAM_WR_B: if (r_bvalid && c_bready) st_q <= S_IDLE;
        // ---- PIC 读 ----
        S_PIC_RD_REQ: if (p_arready) st_q <= S_PIC_RD_RSP;
        S_PIC_RD_RSP: if (p_rvalid) begin
          pic_rdata_q <= p_rdata;
          pic_rresp_q <= p_rresp;
          st_q        <= S_PIC_R_RESP;
        end
        S_PIC_R_RESP: if (c_rready) st_q <= S_IDLE;
        // ---- PIC 写：先收首拍 W，再按 strobe 分组成 32 bit 写 ----
        S_PIC_WR_DATA: if (c_wvalid) begin
          wdata_q       <= c_wdata;
          wstrb_q       <= c_wstrb;
          grp_q         <= 2'd0;
          pic_bresp_acc <= 2'b00;
          st_q          <= S_PIC_WR_SCAN;
        end
        S_PIC_WR_SCAN: begin
          if (scan_found) begin
            pic_waddr_q <= addr_q[31:0] + 32'(4 * int'(scan_idx));
            pic_wdata_q <= wdata_q[32*scan_idx +: 32];
            pic_wstrb_q <= wstrb_q[4*scan_idx +: 4];
            grp_q       <= scan_idx + 2'd1;
            st_q        <= S_PIC_WR_ADDR;
          end else begin
            st_q <= S_PIC_B_RESP;
          end
        end
        S_PIC_WR_ADDR: if (p_awready) st_q <= S_PIC_WR_W;
        S_PIC_WR_W:    if (p_wready)  st_q <= S_PIC_WR_B;
        S_PIC_WR_B: if (p_bvalid) begin
          pic_bresp_acc <= pic_bresp_acc | p_bresp;
          st_q          <= S_PIC_WR_SCAN;      // 还有别的字节组就继续
        end
        S_PIC_B_RESP: if (c_bready) st_q <= S_IDLE;
        default: st_q <= S_IDLE;
      endcase
    end
  end

endmodule
