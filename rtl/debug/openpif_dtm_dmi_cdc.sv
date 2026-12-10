// openpif_dtm_dmi_cdc.sv — DMI 请求/响应的 4 相（toggle + 稳定载荷）跨时钟域桥
//
// 两个时钟域：tclk（JTAG）⇄ clk（core/DM）。
//   · 请求方向 tclk → clk：tclk 侧翻转 req_tog 后**保持** op/addr/data 不变，
//     clk 侧 2 级同步后检测到翻转，寄存载荷并产生 1 拍 o_req_vld。
//   · 响应方向 clk → tclk：clk 侧在得到 i_rsp_vld 后寄存 op/data，再翻转 ack_tog；
//     tclk 侧 2 级同步后检测到翻转，产生 1 拍 o_rsp_vld（载荷此时已稳定 ≥2 个 tclk）。
//   · 两个 toggle 复位值都是 0，两侧各用各的复位，复位后不会误判成"有新事务"。
//
// 载荷是准静态多 bit 跨域（翻转前不变、翻转后保持到对端确认），等价于 0.13.2 §6.1
// 的 DMI 时序；不做格雷码/异步 FIFO（DMI 天然单 outstanding）。
//
// @spec-ref spec/design/mas_debug.md §6
module openpif_dtm_dmi_cdc (
    // ---- tclk 域 ---------------------------------------------------------
    input  logic        tclk,
    input  logic        trst_n,
    input  logic        i_req_vld,
    input  logic [1:0]  i_req_op,
    input  logic [9:0]  i_req_addr,
    input  logic [31:0] i_req_data,
    output logic        o_busy,
    output logic        o_rsp_vld,
    output logic [1:0]  o_rsp_op,
    output logic [31:0] o_rsp_data,
    // ---- clk 域 ----------------------------------------------------------
    input  logic        clk,
    input  logic        rst_n,
    output logic        o_req_vld,
    output logic [1:0]  o_req_op,
    output logic [9:0]  o_req_addr,
    output logic [31:0] o_req_data,
    input  logic        i_rsp_vld,
    input  logic [1:0]  i_rsp_op,
    input  logic [31:0] i_rsp_data
);

  // =========================================================================
  // tclk 域：发请求、收响应
  // =========================================================================
  logic        req_tog_q;
  logic        busy_q;
  logic [1:0]  req_op_q;
  logic [9:0]  req_addr_q;
  logic [31:0] req_data_q;

  (* ASYNC_REG = "true" *) logic [1:0] ack_sync_q;
  logic        ack_seen_q;

  // clk 域 → tclk 域（准静态，ack_tog 翻转前已稳定 ≥1 clk）
  logic        ack_tog_clk;
  logic [1:0]  rsp_op_clk;
  logic [31:0] rsp_data_clk;

  always_ff @(posedge tclk or negedge trst_n) begin
    if (!trst_n) begin
      req_tog_q <= 1'b0;
      busy_q    <= 1'b0;
      req_op_q  <= 2'd0;
      req_addr_q<= 10'd0;
      req_data_q<= 32'd0;
      ack_sync_q<= 2'b00;
      ack_seen_q<= 1'b0;
      o_rsp_vld <= 1'b0;
      o_rsp_op  <= 2'd0;
      o_rsp_data<= 32'd0;
    end else begin
      ack_sync_q <= {ack_sync_q[0], ack_tog_clk};
      ack_seen_q <= ack_sync_q[1];
      o_rsp_vld  <= 1'b0;

      // 新请求：只在空闲时接收（DTM 侧已做丢弃判决，这里做最后防线）
      if (i_req_vld && !busy_q) begin
        req_tog_q  <= ~req_tog_q;
        busy_q     <= 1'b1;
        req_op_q   <= i_req_op;
        req_addr_q <= i_req_addr;
        req_data_q <= i_req_data;
      end

      // 响应到达：撤 busy + 1 拍脉冲带出数据
      if (ack_sync_q[1] ^ ack_seen_q) begin
        busy_q    <= 1'b0;
        o_rsp_vld <= 1'b1;
        o_rsp_op  <= rsp_op_clk;
        o_rsp_data<= rsp_data_clk;
      end
    end
  end

  assign o_busy = busy_q;

  // =========================================================================
  // clk 域：收请求、发响应
  // =========================================================================
  (* ASYNC_REG = "true" *) logic [1:0] req_sync_q;
  logic        req_seen_q;
  logic        ack_tog_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      req_sync_q   <= 2'b00;
      req_seen_q   <= 1'b0;
      ack_tog_q    <= 1'b0;
      ack_tog_clk  <= 1'b0;
      rsp_op_clk   <= 2'd0;
      rsp_data_clk <= 32'd0;
      o_req_vld    <= 1'b0;
      o_req_op     <= 2'd0;
      o_req_addr   <= 10'd0;
      o_req_data   <= 32'd0;
    end else begin
      req_sync_q <= {req_sync_q[0], req_tog_q};
      req_seen_q <= req_sync_q[1];
      ack_tog_clk<= ack_tog_q;
      o_req_vld  <= 1'b0;

      if (req_sync_q[1] ^ req_seen_q) begin
        o_req_vld  <= 1'b1;
        o_req_op   <= req_op_q;
        o_req_addr <= req_addr_q;
        o_req_data <= req_data_q;
      end

      if (i_rsp_vld) begin
        rsp_op_clk   <= i_rsp_op;
        rsp_data_clk <= i_rsp_data;
        ack_tog_q    <= ~ack_tog_q;
      end
    end
  end

endmodule
