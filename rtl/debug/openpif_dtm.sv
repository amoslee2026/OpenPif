// openpif_dtm.sv — JTAG TAP + DTM（Debug Transport Module），全部在 tclk 域
//
// 结构（IEEE 1149.1 / RISC-V External Debug 0.13.2 §6）
//   TAP 16 态 FSM → IR（5 bit）→ DR 复用器
//     IR=0x00 BYPASS（32 bit 扫描，出 0）
//     IR=0x01 IDCODE（32 bit，参数 IDCODE）
//     IR=0x02 DMIACC（厂商预留，按 BYPASS 处理）
//     IR=0x10 DTMCS（32 bit：version=1 / abits=10 / dmistat / idle=0）
//     IR=0x11 DMI（44 bit：{op[1:0], data[31:0], addr[9:0]}，LSB 先出）
//     IR=0x1F BYPASS1（同 BYPASS）
//
// 时序约定（与厂商 BFM `vendor_tb/tests/cases/debug/JTAG_DRV.vh` 对齐）：
//   · BFM 在 tclk **下降沿**驱动 TMS/TDI，在 **上升沿**采样 TDO；
//   · 本模块在上升沿采样 TMS/TDI 并更新 TAP/移位寄存器，TDO 在下降沿更新；
//   · 因此 TDO 呈现的是"下一次上升沿应被采样的那一位"。
//
// DMI 帧语义（0.13.2 §6.1，BFM 的 2 次扫描/访问模型）
//   · Capture-DR 装载 {上一条响应的 op, data, addr}；上一条未完成则 op=2'b11（进行中）。
//   · Update-DR 提交新请求；忙时新请求被**丢弃**并置 dmistat=2（粘滞，写 1 清）。
//   · 本 DTM 永不回 op=2'b10（失败）——BFM 把失败当错误累加，真错误只走 abstractcs.cmderr。
//
// @spec-ref spec/design/mas_debug.md §3
// @spec-ref inputs_docs/user_manual_r3s1 §13.1（5 线 JTAG）
module openpif_dtm
  import openpif_dm_pkg::*;
#(
    // JTAG IDCODE（厂商 OpenPif 参考值；BFM 不校验其内容）
    parameter logic [31:0] IDCODE = 32'h1C92_06DB
) (
    input  logic        tclk,
    input  logic        trst_n,        // DTM 异步复位（只复位 DTM，不进 clk 域）
    input  logic        tms,
    input  logic        tdi,
    output logic        tdo,
    // ---- 到 DMI 跨域桥（tclk 侧）-----------------------------------------
    output logic        o_dmi_req_vld,
    output logic [1:0]  o_dmi_req_op,
    output logic [9:0]  o_dmi_req_addr,
    output logic [31:0] o_dmi_req_data,
    input  logic        i_dmi_busy,
    input  logic        i_dmi_rsp_vld,
    input  logic [1:0]  i_dmi_rsp_op,
    input  logic [31:0] i_dmi_rsp_data
);

  // =========================================================================
  // TAP 状态机
  // =========================================================================
  typedef enum logic [3:0] {
    TAP_TLR    = 4'h0,
    TAP_RTI    = 4'h1,
    TAP_SEL_DR = 4'h2,
    TAP_CAP_DR = 4'h3,
    TAP_SH_DR  = 4'h4,
    TAP_EX1_DR = 4'h5,
    TAP_PAU_DR = 4'h6,
    TAP_EX2_DR = 4'h7,
    TAP_UPD_DR = 4'h8,
    TAP_SEL_IR = 4'h9,
    TAP_CAP_IR = 4'hA,
    TAP_SH_IR  = 4'hB,
    TAP_EX1_IR = 4'hC,
    TAP_PAU_IR = 4'hD,
    TAP_EX2_IR = 4'hE,
    TAP_UPD_IR = 4'hF
  } tap_state_e;

  tap_state_e state_q;
  tap_state_e state_d;

  always_comb begin
    case (state_q)
      TAP_TLR   : state_d = tms ? TAP_TLR    : TAP_RTI;
      TAP_RTI   : state_d = tms ? TAP_SEL_DR : TAP_RTI;
      TAP_SEL_DR: state_d = tms ? TAP_SEL_IR : TAP_CAP_DR;
      TAP_CAP_DR: state_d = tms ? TAP_EX1_DR : TAP_SH_DR;
      TAP_SH_DR : state_d = tms ? TAP_EX1_DR : TAP_SH_DR;
      TAP_EX1_DR: state_d = tms ? TAP_UPD_DR : TAP_PAU_DR;
      TAP_PAU_DR: state_d = tms ? TAP_EX2_DR : TAP_PAU_DR;
      TAP_EX2_DR: state_d = tms ? TAP_UPD_DR : TAP_SH_DR;
      TAP_UPD_DR: state_d = tms ? TAP_SEL_DR : TAP_RTI;
      TAP_SEL_IR: state_d = tms ? TAP_TLR    : TAP_CAP_IR;
      TAP_CAP_IR: state_d = tms ? TAP_EX1_IR : TAP_SH_IR;
      TAP_SH_IR : state_d = tms ? TAP_EX1_IR : TAP_SH_IR;
      TAP_EX1_IR: state_d = tms ? TAP_UPD_IR : TAP_PAU_IR;
      TAP_PAU_IR: state_d = tms ? TAP_EX2_IR : TAP_PAU_IR;
      TAP_EX2_IR: state_d = tms ? TAP_UPD_IR : TAP_SH_IR;
      TAP_UPD_IR: state_d = tms ? TAP_SEL_DR : TAP_RTI;
      default   : state_d = TAP_TLR;
    endcase
  end

  // =========================================================================
  // IR / DR 移位与 DMI 请求-响应寄存器
  // =========================================================================
  logic [4:0]              ir_q;
  logic [4:0]              ir_shift_q;
  logic [DMI_FRAME_W-1:0]  sr_q;             // 通用 DR 移位寄存器（44 bit）

  logic                    upd_seen_q;       // Update-DR 单次触发标记
  logic                    ir_upd_seen_q;    // Update-IR 单次触发标记
  logic                    req_pend_q;       // 已发出请求、等响应
  logic [9:0]              req_addr_q;       // 在飞请求的地址（响应回显）
  logic [1:0]              rsp_op_q;
  logic [31:0]             rsp_data_q;
  logic [9:0]              rsp_addr_q;
  logic                    dmistat_q;        // 粘滞：请求被丢弃
  logic                    tdo_r;

  logic [31:0]             dtmcs_val;
  logic [1:0]              dmi_cap_op;

  // DTMCS 读值：{16'd0, bit15=0, idle[14:12], dmistat[11], bit10=0, abits[9:4], version[3:0]}
  assign dtmcs_val  = {16'd0, 1'b0, DTMCS_IDLE, dmistat_q, 1'b0,
                       DTMCS_ABITS, DTMCS_VERSION};
  // Capture-DR 的 DMI 响应状态位：上一条未完成 ⇒ 2'b11（进行中）
  assign dmi_cap_op = (req_pend_q || i_dmi_busy) ? DMI_OP_BUSY : rsp_op_q;

  always_ff @(posedge tclk or negedge trst_n) begin
    if (!trst_n) begin
      state_q        <= TAP_TLR;
      ir_q           <= IR_IDCODE;
      ir_shift_q     <= 5'b0;
      sr_q           <= '0;
      upd_seen_q     <= 1'b0;
      ir_upd_seen_q  <= 1'b0;
      req_pend_q     <= 1'b0;
      req_addr_q     <= '0;
      rsp_op_q       <= DMI_OP_NOP;
      rsp_data_q     <= '0;
      rsp_addr_q     <= '0;
      dmistat_q      <= 1'b0;
      o_dmi_req_vld  <= 1'b0;
      o_dmi_req_op   <= DMI_OP_NOP;
      o_dmi_req_addr <= '0;
      o_dmi_req_data <= '0;
    end else begin
      state_q        <= state_d;
      o_dmi_req_vld  <= 1'b0;
      upd_seen_q     <= (state_q == TAP_UPD_DR);
      ir_upd_seen_q  <= (state_q == TAP_UPD_IR);

      // ---- 1) 响应到达（先处理，保证同拍新请求的 pending 不被误清）-------
      if (i_dmi_rsp_vld) begin
        rsp_op_q   <= i_dmi_rsp_op;
        rsp_data_q <= i_dmi_rsp_data;
        rsp_addr_q <= req_addr_q;
        req_pend_q <= 1'b0;
      end

      // ---- 2) IR 移位 ---------------------------------------------------
      if (state_q == TAP_CAP_IR) begin
        ir_shift_q <= 5'b0;
      end else if (state_q == TAP_SH_IR) begin
        // LSB 先出：输出 ir_shift_q[0]，TDI 从最高位进入
        ir_shift_q <= {tdi, ir_shift_q[4:1]};
      end else if (state_q == TAP_UPD_IR && !ir_upd_seen_q) begin
        ir_q <= ir_shift_q;
      end

      // ---- 3) DR：Capture / Shift --------------------------------------
      if (state_q == TAP_CAP_DR) begin
        case (ir_q)
          IR_IDCODE: sr_q <= {12'd0, IDCODE};
          IR_DTMCS : sr_q <= {12'd0, dtmcs_val};
          IR_DMI   : sr_q <= {rsp_addr_q, rsp_data_q, dmi_cap_op};
          default  : sr_q <= '0;                      // BYPASS / BYPASS1 / DMIACC
        endcase
      end else if (state_q == TAP_SH_DR) begin
        sr_q <= {tdi, sr_q[DMI_FRAME_W-1:1]};
      end

      // ---- 4) DR：Update -----------------------------------------------
      if (state_q == TAP_UPD_DR && !upd_seen_q) begin
        case (ir_q)
          IR_DTMCS: begin
            if (sr_q[11]) dmistat_q <= 1'b0;          // W1C
          end
          IR_DMI: begin
            if (!req_pend_q && !i_dmi_busy) begin
              case (sr_q[1:0])
                DMI_OP_READ, DMI_OP_WRITE: begin
                  o_dmi_req_vld  <= 1'b1;
                  o_dmi_req_op   <= sr_q[1:0];
                  o_dmi_req_addr <= sr_q[43:34];
                  o_dmi_req_data <= sr_q[33:2];
                  req_pend_q     <= 1'b1;
                  req_addr_q     <= sr_q[43:34];
                end
                default: ;                            // NOP：只取回上一条响应
              endcase
            end else if (sr_q[1:0] != DMI_OP_NOP) begin
              dmistat_q <= 1'b1;                      // 丢弃 + 粘滞 busy 错误
            end
          end
          default: ;
        endcase
      end
    end
  end

  // TDO 在下降沿更新（IEEE 1149.1；BFM 在上升沿采样）
  always_ff @(negedge tclk or negedge trst_n) begin
    if (!trst_n) begin
      tdo_r <= 1'b0;
    end else begin
      case (state_q)
        TAP_SH_DR: tdo_r <= sr_q[0];
        TAP_SH_IR: tdo_r <= ir_shift_q[0];
        default  : tdo_r <= 1'b0;
      endcase
    end
  end

  assign tdo = tdo_r;

endmodule
