// =============================================================================
// 文件: rtl/soc/openpif_soc_tee_csr.sv
// 模块: openpif_soc_tee_csr — `openpif_zone_auth` 配置窗口的 AXI4 从口
//
// 职责
//   把系统总线上的一笔 32 bit 单拍访问翻译成 `openpif_zone_auth` 的
//   `cfg_wr_i / cfg_addr_i / cfg_wdata_i`（8 B 对齐的 64 bit 寄存器视图）：
//     * 写：AW/W 配对后产生一拍 `cfg_wr_o`，`cfg_wdata_o` 按地址低 3 位放到
//       64 bit 的高/低 32 bit 半字（CTRL/STATUS/DENY_* 均为 32 bit 内字段）；
//     * 读：`cfg_rdata_i` 按地址低 3 位选半字回 32 bit。
//   端口为 AXI4（与 `openpif_soc_port` 的 32 bit PIC 主口同口径），但只认单拍、
//   不检查 len/size（上游 shim 已保证单拍 4 B）；ID 不参与（单笔在途）。
//
// 时序：写 3 拍（AW/W → cfg 写脉冲 → B），读 2 拍（AR → R）。
//
// @spec-ref rtl/csr/openpif_zone_auth.sv 头注释（配置窗口 0x00/0x08/0x10/0x18）
// =============================================================================
module openpif_soc_tee_csr (
    input  logic        clk,
    input  logic        rst_n,

    // ---- 上游 32 bit AXI4 从口（来自 `openpif_soc_port` 的 PIC 主口）--------
    input  logic [31:0] s_awaddr,
    input  logic        s_awvalid,
    output logic        s_awready,
    input  logic [31:0] s_wdata,
    input  logic [3:0]  s_wstrb,
    input  logic        s_wvalid,
    output logic        s_wready,
    output logic [1:0]  s_bresp,
    output logic        s_bvalid,
    input  logic        s_bready,

    input  logic [31:0] s_araddr,
    input  logic        s_arvalid,
    output logic        s_arready,
    output logic [31:0] s_rdata,
    output logic [1:0]  s_rresp,
    output logic        s_rvalid,
    input  logic        s_rready,

    // ---- 到 openpif_zone_auth 的配置口 --------------------------------------
    output logic        cfg_wr_o,
    output logic [11:0] cfg_addr_o,
    output logic [63:0] cfg_wdata_o,
    input  logic [63:0] cfg_rdata_i
);

  localparam logic [1:0] RESP_OKAY = 2'b00;

  // 读、写互斥（共享 cfg 地址口）：写事务在办不收 AR，读事务在办不收 AW。
  logic        rd_q;
  logic [31:0] rd_addr_q;

  // ===========================================================================
  // 写通道：AW → W（成对）→ cfg 写脉冲 → B
  // ===========================================================================
  typedef enum logic [1:0] {
    WR_IDLE, WR_WDATA, WR_RESP
  } wr_e;
  wr_e wr_q;

  logic [31:0] wr_addr_q;
  logic [31:0] wr_data_q;

  assign s_awready = (wr_q == WR_IDLE) && !rd_q;
  assign s_wready  = (wr_q == WR_WDATA);
  assign s_bvalid  = (wr_q == WR_RESP);
  assign s_bresp   = RESP_OKAY;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_q      <= WR_IDLE;
      wr_addr_q <= 32'd0;
      wr_data_q <= 32'd0;
    end else begin
      case (wr_q)
        WR_IDLE: if (s_awvalid) begin
          wr_addr_q <= s_awaddr;
          wr_q      <= WR_WDATA;
        end
        WR_WDATA: if (s_wvalid) begin
          wr_data_q <= s_wdata;
          wr_q      <= WR_RESP;
        end
        WR_RESP: if (s_bready) wr_q <= WR_IDLE;
        default: wr_q <= WR_IDLE;
      endcase
    end
  end

  // ===========================================================================
  // 读通道：AR → R（cfg 组合读回，1 拍）
  // ===========================================================================
  assign s_arready = !rd_q && (wr_q == WR_IDLE);
  assign s_rvalid  = rd_q;
  assign s_rresp   = RESP_OKAY;
  assign s_rdata   = rd_addr_q[2] ? cfg_rdata_i[63:32] : cfg_rdata_i[31:0];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_q      <= 1'b0;
      rd_addr_q <= 32'd0;
    end else if (!rd_q) begin
      if (s_arvalid && s_arready) begin
        rd_addr_q <= s_araddr;
        rd_q      <= 1'b1;
      end
    end else if (s_rready) begin
      rd_q <= 1'b0;
    end
  end

  // 写相位：cfg 地址取写地址；读相位（此时无写事务）取读地址。
  assign cfg_wr_o    = (wr_q == WR_RESP);
  assign cfg_addr_o  = rd_q ? {rd_addr_q[11:3], 3'b000} : {wr_addr_q[11:3], 3'b000};
  assign cfg_wdata_o = wr_addr_q[2] ? {wr_data_q, 32'd0} : {32'd0, wr_data_q};

  // WSTRB 不参与：寄存器按整 32 bit 字写入（软件保证 4 B 对齐整字访问）
  logic unused_ok;
  assign unused_ok = &{1'b0, s_wstrb};

endmodule
