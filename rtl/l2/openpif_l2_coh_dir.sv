// openpif_l2_coh_dir.sv — L2 侧一致性目录/snoop 端口骨架（Phase-1：无协议行为）
//
// 职责
//   L2 私有 L2 与多 hart 之间的**一致性目录接口形状**：
//     1) `lk_*`   —— L2 tag 阵列命中后查询目录（行状态 + 共享者位图）；
//     2) `upd_*`  —— 行分配 / fill 完成 / 脏行写回 / CMO 失效时更新目录；
//     3) `snp_*`  —— 接收 `openpif_bus_ace_snoop` 的 snoop 查询，回 CR 语义的响应
//                    （是否共享、是否传脏数据、是否带数据 beat）；
//     4) `hit_o/dirty_o/block_o` —— 与数据面的耦合点（Phase-2：脏行回写、阻塞分配）。
//
// 时钟 / 复位
//   `clk_i` / `rst_n_i` 异步复位低有效；Phase-1 本体无状态（无目录阵列）。
//
// 关键不变量
//   I-1 `COH_EN=0`（默认）时全部输出为确定常量（ready/valid/hit 恒 0），**不占面积、
//       不改 L2 阵列行为**；`COH_EN=1` 在仿真里 `$error`，Phase-1 不提供一致性。
//   I-2 行状态口径为 ACE 5 态（I/SC/SD/UC/UD），对外报告用目录 3 态 E/S/M
//       （`BUS_COH_EN_DEFAULT` / `coh_state_to_esm` 在 `openpif_bus_pkg`）。
//   I-3 目录是 **snoop filter**：只记录"可能持有副本的 hart 位图"，真相源仍是各
//       hart 的 L1D；漏记必须表现为"多余探针"而不是"漏探针"（Phase-2 不变量）。
//   I-4 Phase-2 的目录阵列与 tag 阵列同址索引（512 组 × 16 路，1 hart/bit），
//       条目见 `openpif_bus_pkg::coh_sf_entry_t`。
//
// @spec-ref spec/ip/ace.md §3（目录/snoop filter）、§4（MSI）、§6（死锁边界）
// @spec-ref spec/design/microarch/l2_bus.md §2（L2 结构）

module openpif_l2_coh_dir
  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;
#(
    // 一致性总开关：默认 0（Phase-1 全树行为不变）。
    parameter bit COH_EN = BUS_COH_EN_DEFAULT,
    // 参与一致性的 hart/RN 数（1–4；位图宽度，非 L1 端口数）。
    parameter int HART_N = BUS_COH_MAX_HARTS,
    parameter int DATA_W = BUS_ACE_DATA_W
) (
    input  logic                      clk_i,
    input  logic                      rst_n_i,
    // ---- 目录查询（L2 tag 阵列侧）---------------------------------------
    input  logic                      lk_valid_i,
    output logic                      lk_ready_o,
    input  logic [PA_W-1:0]           lk_addr_i,
    output logic                      lk_hit_o,
    output logic [2:0]                lk_state_o,      // coh_line_state_e
    output logic [HART_N-1:0]         lk_sharers_o,
    // ---- 目录更新（分配 / fill / 写回 / CMO 失效）-----------------------
    input  logic                      upd_valid_i,
    output logic                      upd_ready_o,
    input  logic [PA_W-1:0]           upd_addr_i,
    input  logic                      upd_inval_i,
    input  logic [2:0]                upd_state_i,
    input  logic [HART_N-1:0]         upd_sharers_i,
    // ---- snoop 请求（← openpif_bus_ace_snoop.snp_req_*）-----------------
    input  logic                      snp_req_valid_i,
    output logic                      snp_req_ready_o,
    input  logic [PA_W-1:0]           snp_req_addr_i,
    input  logic [3:0]                snp_req_snoop_i,
    // ---- snoop 响应（→ openpif_bus_ace_snoop.snp_rsp_*）-----------------
    output logic                      snp_rsp_valid_o,
    input  logic                      snp_rsp_ready_i,
    output logic [BUS_ACE_RESP_W-1:0] snp_rsp_resp_o,
    output logic                      snp_rsp_data_valid_o,
    output logic [DATA_W-1:0]         snp_rsp_data_o,
    output logic                      snp_rsp_data_last_o,
    // ---- 与 L2 数据面的耦合（Phase-2 接线，Phase-1 恒 0）----------------
    output logic                      hit_o,
    output logic                      dirty_o,
    output logic                      block_o
);

  // Phase-1：所有输出保持确定常量（不 ack 查询、不 ack snoop、不阻塞数据面）。
  assign lk_ready_o            = 1'b0;
  assign lk_hit_o              = 1'b0;
  assign lk_state_o            = '0;            // COH_ST_I
  assign lk_sharers_o          = '0;
  assign upd_ready_o           = 1'b0;
  assign snp_req_ready_o       = 1'b0;
  assign snp_rsp_valid_o       = 1'b0;
  assign snp_rsp_resp_o        = '0;
  assign snp_rsp_data_valid_o  = 1'b0;
  assign snp_rsp_data_o        = '0;
  assign snp_rsp_data_last_o   = 1'b0;
  assign hit_o                 = 1'b0;
  assign dirty_o               = 1'b0;
  assign block_o               = 1'b0;

  // 输入进 reduction，防 lint 未用告警（Phase-2 由目录状态机消费）。
  logic unused_coh_in;
  assign unused_coh_in = &{1'b0, lk_valid_i, lk_addr_i, upd_valid_i, upd_addr_i,
                           upd_inval_i, upd_state_i, upd_sharers_i,
                           snp_req_valid_i, snp_req_addr_i, snp_req_snoop_i,
                           snp_rsp_ready_i};

`ifndef SYNTHESIS
  // Phase-1 明确拒绝打开：目录阵列与 MSI 状态机属 Phase-2。
  generate
    if (COH_EN) begin : g_coh_not_implemented
      initial $error("openpif_l2_coh_dir: COH_EN=1 的目录/snoop 状态机属 Phase-2，尚未实现");
    end
  endgenerate
`endif

  // 时钟/复位在 Phase-1 本体不使用，进 reduction 保持端口形状。
  logic unused_clk;
  assign unused_clk = &{1'b0, clk_i, rst_n_i};

endmodule
