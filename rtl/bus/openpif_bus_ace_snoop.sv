// openpif_bus_ace_snoop.sv — ACE AC/CR/CD snoop 通道骨架（Phase-1：无协议行为）
//
// 职责
//   fabric 与 L2 之间 snoop 通道的**形状**：AC（snoop 请求）进、CR（snoop 响应）与
//   CD（snoop 数据）出，并把 AC 翻译成对 L2 目录的查询（`snp_req_*` / `snp_rsp_*`，
//   由 `openpif_l2_coh_dir` 应答）。
//
// 时钟 / 复位
//   `clk_i` / `rst_n_i` 异步复位低有效；Phase-1 本体无状态（见下）。
//
// 关键不变量
//   I-1 `COH_EN=0`（默认）时 AC 永不被接受（`ac_ready_o=0`），CR/CD 恒 0，目录查询
//       恒 0 —— 与加本模块前逐位一致，AC/CR/CD 引脚在全树不存在。
//   I-2 Phase-1 **不实现** AC→CR/CD 的数据通路；`COH_EN=1` 在仿真里 `$error` 直接
//       报错，避免"看似打开一致性、实际静默丢弃 snoop"的误用。
//   I-3 本模块不持有跨事务状态，Phase-2 的状态机（snoop 独占/重试）在此文件内实现。
//
// @spec-ref spec/ip/ace.md §2（通道）、§4（MSI 消息集）、§6（死锁边界）

module openpif_bus_ace_snoop
  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;
#(
    // 一致性总开关：默认 0（Phase-1 全树行为不变）。
    parameter bit COH_EN = BUS_COH_EN_DEFAULT,
    parameter int DATA_W = BUS_ACE_DATA_W,
    parameter int ID_W   = BUS_ACE_ID_W
) (
    input  logic                      clk_i,
    input  logic                      rst_n_i,
    // ---- AC：snoop 请求（interconnect → 本模块）-------------------------
    input  logic                      ac_valid_i,
    output logic                      ac_ready_o,
    input  logic [PA_W-1:0]           ac_addr_i,
    input  logic [3:0]                ac_snoop_i,
    input  logic [2:0]                ac_prot_i,
    input  logic [ID_W-1:0]           ac_id_i,
    // ---- CR：snoop 响应（本模块 → interconnect）-------------------------
    output logic                      cr_valid_o,
    input  logic                      cr_ready_i,
    output logic [BUS_ACE_RESP_W-1:0] cr_resp_o,
    // ---- CD：snoop 数据（本模块 → interconnect）-------------------------
    output logic                      cd_valid_o,
    input  logic                      cd_ready_i,
    output logic [DATA_W-1:0]         cd_data_o,
    output logic                      cd_last_o,
    // ---- 目录查询（→ openpif_l2_coh_dir 的 snp_req_* / snp_rsp_*）-------
    output logic                      snp_req_valid_o,
    input  logic                      snp_req_ready_i,
    output logic [PA_W-1:0]           snp_req_addr_o,
    output logic [3:0]                snp_req_snoop_o,
    input  logic                      snp_rsp_valid_i,
    output logic                      snp_rsp_ready_o,
    input  logic [BUS_ACE_RESP_W-1:0] snp_rsp_resp_i,
    input  logic                      snp_rsp_data_valid_i,
    input  logic [DATA_W-1:0]         snp_rsp_data_i,
    input  logic                      snp_rsp_data_last_i
);

  // Phase-1：所有通道输出保持确定常量，AC 永不被接受（不假装完成 snoop）。
  assign ac_ready_o          = 1'b0;
  assign cr_valid_o          = 1'b0;
  assign cr_resp_o           = '0;
  assign cd_valid_o          = 1'b0;
  assign cd_data_o           = '0;
  assign cd_last_o           = 1'b0;
  assign snp_req_valid_o     = 1'b0;
  assign snp_req_addr_o      = '0;
  assign snp_req_snoop_o     = '0;
  assign snp_rsp_ready_o     = 1'b0;

  // 输入进 reduction，防 lint 未用告警（Phase-2 由真实逻辑消费）。
  logic unused_ace_in;
  assign unused_ace_in = &{1'b0, ac_valid_i, ac_addr_i, ac_snoop_i, ac_prot_i, ac_id_i,
                           cr_ready_i, cd_ready_i, snp_req_ready_i, snp_rsp_valid_i,
                           snp_rsp_resp_i, snp_rsp_data_valid_i, snp_rsp_data_i,
                           snp_rsp_data_last_i};

`ifndef SYNTHESIS
  // Phase-1 明确拒绝打开：不把"恒 0 响应"当成一致性实现。
  generate
    if (COH_EN) begin : g_coh_not_implemented
      initial $error("openpif_bus_ace_snoop: COH_EN=1 的 AC/CR/CD 协议属 Phase-2，尚未实现");
    end
  endgenerate
`endif

  // 时钟/复位在 Phase-1 本体不使用，进 reduction 保持端口形状。
  logic unused_clk;
  assign unused_clk = &{1'b0, clk_i, rst_n_i};

endmodule
