// openpif_l2_arb.sv — L2 L0 仲裁：5 源 → 2 bank 槽位（`l2_bus.md` §5 L0、§6.1）
//
// 职责
//   * 每拍把最多两个请求装进「bank 槽位」寄存器（bank = PA[6]），同拍两槽必须异 bank；
//   * 源优先级：L1D > L1I > CIU > PF（`l2_bus.md` §2 的 5 源仲裁，DCP 经 CIU 进入）；
//   * 落选源拉低 ready（保持 valid，**相对顺序不变**）并给出 `bank_conflict_o` 脉冲，
//     计入 PMU `L2_BANK_CONFLICT`；
//   * `CMO_SETWAY`（整表遍历）独占本拍，只占槽 0，由 `openpif_l2_cmo` 逐组推进。
//
// 关键不变量
//   I-1 槽位寄存器是本模块唯一状态（L0 = 1 拍），无跨拍 payload 缓存。
//   I-2 `valid` 不依赖 `ready`：ready 仅由本拍仲裁结果决定（无组合环）。
//   I-3 同一源在一拍内最多被接受一次（onehot 源选择）。
//
// @spec-ref spec/design/microarch/l2_bus.md §5（L0）、§6.1（IDLE→ARB）
module openpif_l2_arb
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
(
    input  logic                       clk_i,
    input  logic                       rst_n_i,
    // ---- 源请求（0=L1D 1=L1I 2=CIU 3=PF）--------------------------------
    input  logic [3:0]                 src_valid_i,
    output logic [3:0]                 src_ready_o,
    input  logic [3:0][PA_W-1:0]       src_addr_i,
    input  logic [3:0][2:0]            src_op_i,
    input  logic [3:0][3:0]            src_id_i,
    input  logic [3:0][255:0]          src_wdata_i,
    input  logic [3:0][31:0]           src_wstrb_i,
    input  logic [3:0][1:0]            src_ciu_state_i,
    // 目标 bank 是否可接受新请求（bank FSM 空闲）
    input  logic [1:0]                 bank_ready_i,
    // I-594：整表 scan 进行中（任一 bank scan_pending）。scan 每 8 组让位一拍，
    //   让位拍 bank_ready=1 —— 此时**不得**受理第二笔 SETWAY（会重启进行中的
    //   扫描、覆盖 scan_subop_q）；普通请求不受限。
    input  logic                       scan_busy_i,
    // ---- 槽位输出（L0 寄存器；槽 0/1 = 两个 bank）------------------------
    output logic [1:0]                 slot_valid_o,
    output logic [1:0][PA_W-1:0]       slot_addr_o,
    output logic [1:0][2:0]            slot_op_o,
    output logic [1:0][1:0]            slot_port_o,
    output logic [1:0][3:0]            slot_id_o,
    output logic [1:0][255:0]          slot_wdata_o,
    output logic [1:0][31:0]           slot_wstrb_o,
    output logic [1:0][1:0]            slot_ciu_state_o,
    // ---- 事件 -------------------------------------------------------------
    output logic                       bank_conflict_o,
    output logic                       accept_o
);


  localparam logic [1:0] PORT_OF_SRC [0:3] = '{L2_PORT_L1D, L2_PORT_L1I,
                                               L2_PORT_CIU, L2_PORT_PF};

  // 组合选择
  logic [3:0]              grant;
  logic [1:0]              slot_used;      // 已被占用的 bank 位图
  logic [3:0]              want;           // 本拍想发的源（valid）
  logic [3:0]              sel_bank;       // 每源目标槽（bank；整表 CMO 固定槽 0）
  logic                    whole_cmo;

  always_comb begin
    for (int s = 0; s < 4; s++) begin
      sel_bank[s] = src_addr_i[s][BLK_W];
    end
    // I-594：整表 CMO 可来自 L1D（既有）或 CIU（th.l2cache.* 走 CIU 口）；
    // 两者都固定占槽 0（bank0 受理、唤醒两 bank 并行扫描）。
    sel_bank[0] = (src_op_i[0] == L2_OP_CMO_SETWAY) ? 1'b0 : src_addr_i[0][BLK_W];
    sel_bank[2] = (src_op_i[2] == L2_OP_CMO_SETWAY) ? 1'b0 : src_addr_i[2][BLK_W];
  end

  always_comb begin
    grant      = 4'b0000;
    slot_used  = 2'b00;
    want       = src_valid_i;
    bank_conflict_o = 1'b0;
    whole_cmo  = (src_valid_i[0] && (src_op_i[0] == L2_OP_CMO_SETWAY)) ||
                 (src_valid_i[2] && (src_op_i[2] == L2_OP_CMO_SETWAY));
    // SETWAY 受理还要求当前没有进行中的扫描（让位拍不得重启 scan）
    whole_cmo  = whole_cmo && !scan_busy_i;

    if (whole_cmo) begin
      // 整表 CMO 独占，只占槽 0（bank 位图置满，禁止同拍第二个请求）。
      // 与普通请求同样的约束：槽位只能由下一拍仍空闲的 bank 消费，否则等到 ready。
      grant[0]   = bank_ready_i[0] &&
                   src_valid_i[0] && (src_op_i[0] == L2_OP_CMO_SETWAY);
      grant[2]   = bank_ready_i[0] && !grant[0] &&
                   src_valid_i[2] && (src_op_i[2] == L2_OP_CMO_SETWAY);
      slot_used  = 2'b11;
      bank_conflict_o = (!bank_ready_i[0] || (!grant[0] && !grant[2])) |
                        (|(src_valid_i[3:1]));
    end else begin
      for (int s = 0; s < 4; s++) begin
        if (want[s]) begin
          if (!slot_used[sel_bank[s]] && bank_ready_i[sel_bank[s]]) begin
            grant[s]              = 1'b1;
            slot_used[sel_bank[s]] = 1'b1;
          end else begin
            bank_conflict_o = 1'b1;
          end
        end
      end
    end
  end

  assign src_ready_o = grant;
  assign accept_o    = |grant;

  // ---- L0 槽位寄存器 -----------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      slot_valid_o     <= 2'b00;
      slot_addr_o      <= '0;
      slot_op_o        <= '0;
      slot_port_o      <= '0;
      slot_id_o        <= '0;
      slot_wdata_o     <= '0;
      slot_wstrb_o     <= '0;
      slot_ciu_state_o <= '0;
    end else begin
      slot_valid_o <= 2'b00;
      for (int s = 0; s < 4; s++) begin
        if (grant[s]) begin
          slot_valid_o[sel_bank[s]] <= 1'b1;
        end
      end
      for (int b = 0; b < 2; b++) begin
        // payload 按槽位 bank 从被接受源中选择（同槽唯一）
        for (int s = 0; s < 4; s++) begin
          if (grant[s] && (sel_bank[s] == b[0])) begin
            slot_addr_o[b]      <= src_addr_i[s];
            slot_op_o[b]        <= src_op_i[s];
            slot_port_o[b]      <= PORT_OF_SRC[s];
            slot_id_o[b]        <= src_id_i[s];
            slot_wdata_o[b]     <= src_wdata_i[s];
            slot_wstrb_o[b]     <= src_wstrb_i[s];
            slot_ciu_state_o[b] <= src_ciu_state_i[s];
          end
        end
      end
    end
  end

endmodule
