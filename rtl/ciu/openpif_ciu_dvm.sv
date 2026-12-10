// openpif_ciu_dvm.sv — sfence.vma → DVM 消息编码器（S 态本核广播出口）
//
// 职责
//   把核内 `sfence.vma`（已退休、由 flush_ctrl 给出的 flush 握手）编码成一条**本地
//   DVM 消息**，按电平握手交给 CIU 广播到全部 L1D：
//     sf_valid_i 保持到 sf_ready_o  ⇒  DVM 消息 valid 保持到 CIU 受理（dvm_ready_i）
//                                    ⇒ 等 CIU 全部 L1D 完成后回 dvm_done_i
//   编码（最小集，见 `openpif_ciu_pkg::ciu_dvm_op_e`）：
//     rs1=x0, rs2=x0            ⇒ CIU_DVM_ALL   （整地址空间）
//     rs2≠x0                    ⇒ CIU_DVM_ASID  （按 ASID）
//     rs1≠x0                    ⇒ CIU_DVM_VA    （按 VA）
//
// 为什么需要这一层（而不是把 sfence 直接接进 CIU）
//   * `sfence.vma` 是**核内已退休**的事件，需要在核的 flush 握手里被"应答"；CIU 的
//     事务 FSM 是异步于核的（可能正忙），故必须有一个保持式请求 + 完成回执的状态机；
//   * 权限判定（U 态 sfence 非法）在核内已做；本模块只做**防御性**过滤，避免一条
//     非法请求把整套 L1D 刷掉（`prv_err_o` 单拍上报，CIU 侧不受影响）。
//
// 关键不变量
//   I-1 单 outstanding：一次 sfence 从受理到 DVM 完成之间不再接受新的 sfence
//       （`sf_ready_o=0`），保证 DVM 消息顺序 = 核内 retire 顺序。
//   I-2 `dvm_valid_o` 是**电平**：CIU 可能正忙于目录事务（单事务在飞），不得丢失。
//   I-3 完成回执 `dvm_done_i` 只在 WAIT 态被认领；QUIET 一拍后回 IDLE，避免同一
//       条消息被 CIU 重复受理（同 snoop 换源的 QUIET 口径，ace.md §6 R6）。
//
// @spec-ref spec/ip/ace.md §2.4（as-built 无 DVM）、§6.4（DVM 广播与死锁）
// @spec-ref spec/design/ace_if.md §10（DVM 端口，v1.1.0）
module openpif_ciu_dvm
  import openpif_params_pkg::*;
  import openpif_ciu_pkg::*;
(
    input  logic               clk_i,
    input  logic               rst_n_i,
    // ---- sfence.vma（核内 retire / flush_ctrl）---------------------------
    input  logic               sf_valid_i,
    output logic               sf_ready_o,
    input  logic               sf_all_i,      // rs1=x0 && rs2=x0
    input  logic [15:0]        sf_asid_i,     // rs2（0 = 不限 ASID）
    input  logic [PA_W-1:0]    sf_va_i,       // rs1（0 = 不限 VA）
    input  logic [1:0]         sf_prv_i,      // 2'b00=U / 2'b01=S / 2'b11=M
    // ---- DVM 消息（→ CIU `dvm_req_*` / `dvm_done_o`）---------------------
    output logic               dvm_valid_o,
    input  logic               dvm_ready_i,
    output logic [1:0]         dvm_op_o,
    output logic [15:0]        dvm_asid_o,
    output logic [PA_W-1:0]    dvm_va_o,
    input  logic               dvm_done_i,
    // ---- 观测 ------------------------------------------------------------
    output logic               busy_o,
    output logic               prv_err_o     // 单拍：U 态 sfence.vma（核内应已拦）
);

  typedef enum logic [1:0] {
    DVM_IDLE  = 2'd0,
    DVM_REQ   = 2'd1,   // valid 保持到 ready
    DVM_WAIT  = 2'd2,   // 等全部 L1D 完成
    DVM_QUIET = 2'd3    // 一拍间隔（同一 sfence 不被重复编码）
  } dvm_tx_e;

  dvm_tx_e         st_q;
  logic [1:0]      op_q;
  logic [15:0]     asid_q;
  logic [PA_W-1:0] va_q;

  assign sf_ready_o  = (st_q == DVM_IDLE);
  assign dvm_valid_o = (st_q == DVM_REQ);
  assign dvm_op_o    = op_q;
  assign dvm_asid_o  = asid_q;
  assign dvm_va_o    = va_q;
  assign busy_o      = (st_q != DVM_IDLE);

  always_comb begin
    prv_err_o = 1'b0;
    if (st_q == DVM_IDLE && sf_valid_i && !(|sf_prv_i)) prv_err_o = 1'b1;
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q   <= DVM_IDLE;
      op_q   <= 2'(CIU_DVM_ALL);
      asid_q <= '0;
      va_q   <= '0;
    end else begin
      case (st_q)
        DVM_IDLE: begin
          if (sf_valid_i) begin
            if (|sf_prv_i) begin
              op_q <= sf_all_i ? 2'(CIU_DVM_ALL) :
                      (sf_asid_i != 16'd0) ? 2'(CIU_DVM_ASID)
                                           : 2'(CIU_DVM_VA);
              asid_q <= sf_asid_i;
              va_q   <= sf_va_i;
              st_q   <= DVM_REQ;
            end else begin
              st_q <= DVM_QUIET;   // 防御性丢弃：不刷缓存，单拍上报
            end
          end
        end
        DVM_REQ: begin
          if (dvm_ready_i) st_q <= DVM_WAIT;
        end
        DVM_WAIT: begin
          if (dvm_done_i) st_q <= DVM_QUIET;
        end
        default: st_q <= DVM_IDLE;
      endcase
    end
  end

`ifndef SYNTHESIS
  /* verilator lint_off SYNCASYNCNET */
  // I-3：完成回执只在"已受理、等 done"时被认领；其它状态收到 done 说明协议被破坏
  always_ff @(posedge clk_i) begin
    if (rst_n_i && dvm_done_i && (st_q != DVM_WAIT))
      $error("ciu_dvm: unexpected dvm_done in state %0d", st_q);
  end
  /* verilator lint_on SYNCASYNCNET */
`endif

endmodule
