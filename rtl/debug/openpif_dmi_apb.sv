// openpif_dmi_apb.sv — DMI → APB Master 桥（INT r2s1 §8.1.2 的 DMI Bus / tdt_dmi_*）
//
// 事务映射（APB 标准两相；slave 可用 pready 拉长任意拍）
//   · SETUP ：psel=1, penable=0，锁存 pwrite/paddr/pwdata；
//   · ACCESS：penable=1，在 pready=1 的上升沿收尾；
//   · paddr[11:0] = {dmi_addr[9:0], 2'b00}（DM 占 4 KB，字索引 → 字节地址）；
//   · 读：prdata → DMI 响应数据；写：pwdata = DMI 写数据，响应数据 0；
//   · pslverr=1 → DMI op=2'b10（failed），否则 op=2'b00（成功）；
//   · NOP 不发起 APB，立即回成功。
//
// 多端口（N_PORTS ∈ [1,32]）
//   · psel/pready/pslverr/prdata 按 N 展开；prdata 为 N×32 打包；
//   · 端口号由 i_port_idx[4:0] 给出（dbg_top 接 dmi_addr[9:7]：0.13.2 DM 寄存器只用
//     addr[6:0]，10-bit DMI 下可寻址 8 个端口）；
//   · i_port_idx ≥ N_PORTS ⇒ 不驱动 psel，直接回 op=10（failed）。
//
// 时序：全部在 APB 时钟域；DMI 侧 1 outstanding（上游 DTM/CDC 保证）。
//
// @spec-ref spec/ip/debug.md §4
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §8.1.2/§8.1.3
module openpif_dmi_apb #(
    parameter int N_PORTS = 1
) (
    input  logic clk,
    input  logic rst_n,
    // ---- DMI（APB 时钟域）------------------------------------------------
    input  logic        i_dmi_req_vld,
    input  logic [1:0]  i_dmi_req_op,
    input  logic [9:0]  i_dmi_req_addr,
    input  logic [31:0] i_dmi_req_data,
    /* verilator lint_off UNUSEDSIGNAL */
    // N_PORTS<32 时高位不参与比较，保留 5-bit 便于更宽 DMI 的集成形态直连。
    input  logic [4:0]  i_port_idx,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        o_dmi_rsp_vld,
    output logic [1:0]  o_dmi_rsp_op,
    output logic [31:0] o_dmi_rsp_data,
    // ---- APB Master ------------------------------------------------------
    output logic [N_PORTS-1:0]    o_psel,
    output logic                  o_penable,
    output logic                  o_pwrite,
    output logic [11:0]           o_paddr,
    output logic [31:0]           o_pwdata,
    input  logic [N_PORTS-1:0]    i_pready,
    input  logic [N_PORTS-1:0]    i_pslverr,
    input  logic [N_PORTS*32-1:0] i_prdata
);

  localparam int          PORT_SEL_W = (N_PORTS <= 1) ? 1 : $clog2(N_PORTS);
  localparam logic [1:0]  DMI_OP_FAIL = 2'b10;

  typedef enum logic [1:0] {
    ST_IDLE   = 2'd0,
    ST_SETUP  = 2'd1,
    ST_ACCESS = 2'd2
  } st_e;

  st_e                   st_q;
  logic                  wr_q;
  logic [11:0]           addr_q;
  logic [31:0]           wdata_q;
  logic [PORT_SEL_W-1:0] idx_q;

  logic [PORT_SEL_W-1:0] req_idx;
  logic [4:0]            req_idx5;
  logic                  req_port_ok;
  logic                  req_is_xfer;

  // 越界判决必须用完整的 5-bit 端口号：N=4 时端口 4–7 要回错，不能先截成 2 bit。
  assign req_idx5    = i_port_idx;
  assign req_port_ok = (32'(req_idx5) < 32'(N_PORTS));
  assign req_idx     = req_idx5[PORT_SEL_W-1:0];
  assign req_is_xfer = (i_dmi_req_op == 2'b01) || (i_dmi_req_op == 2'b10);

  // APB 输出只在 SETUP/ACCESS 两相有效；idx_q 在该两相内恒 < N_PORTS。
  always_comb begin
    o_psel    = '0;
    o_penable = (st_q == ST_ACCESS);
    o_pwrite  = wr_q;
    o_paddr   = addr_q;
    o_pwdata  = wdata_q;
    if ((st_q == ST_SETUP) || (st_q == ST_ACCESS)) begin
      o_psel[idx_q] = 1'b1;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q          <= ST_IDLE;
      wr_q          <= 1'b0;
      addr_q        <= 12'd0;
      wdata_q       <= 32'd0;
      idx_q         <= '0;
      o_dmi_rsp_vld <= 1'b0;
      o_dmi_rsp_op  <= 2'b00;
      o_dmi_rsp_data<= 32'd0;
    end else begin
      o_dmi_rsp_vld <= 1'b0;

      case (st_q)
        ST_IDLE: begin
          if (i_dmi_req_vld) begin
            if (req_is_xfer && req_port_ok) begin
              wr_q    <= (i_dmi_req_op == 2'b10);
              addr_q  <= {i_dmi_req_addr, 2'b00};
              wdata_q <= i_dmi_req_data;
              idx_q   <= req_idx;
              st_q    <= ST_SETUP;
            end else begin
              // NOP 或越界端口：不占用 APB。
              o_dmi_rsp_vld  <= 1'b1;
              o_dmi_rsp_op   <= req_is_xfer ? DMI_OP_FAIL : 2'b00;
              o_dmi_rsp_data <= 32'd0;
            end
          end
        end

        ST_SETUP: begin
          st_q <= ST_ACCESS;
        end

        ST_ACCESS: begin
          if (i_pready[idx_q]) begin
            o_dmi_rsp_vld  <= 1'b1;
            o_dmi_rsp_op   <= i_pslverr[idx_q] ? DMI_OP_FAIL : 2'b00;
            o_dmi_rsp_data <= wr_q ? 32'd0 : i_prdata[idx_q*32 +: 32];
            st_q           <= ST_IDLE;
          end
        end

        default: st_q <= ST_IDLE;
      endcase
    end
  end

endmodule
