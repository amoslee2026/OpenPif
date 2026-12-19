// openpif_lsu_vec_intf.sv — 向量访存定序器 ↔ LSU 组口 的集成适配层（S3）
//
// 职责
//   把 `openpif_vec_mem`（rtl/vector/，**元素粒度**、单飞、无 flush 接口）的元素
//   请求直通到 LSU 的**组**口（≤ VEC_MEM_GROUP_BYTES=16 B + 组内字节掩码）：
//     · 元素宽 ≤8 B ⇒ 一条元素就是一条"单字节位置"的组：`be` = 该元素字节掩码，
//       `wdata` 放在组内 bit0 起，`elem_idx` 原样透传（fault 定位用）；
//     · 反向：组响应按元素起点右对齐返回低 64 bit（组起点 = 元素 VA ⇒ 组内
//       字节 0..EEW-1 就是元素值）；fault 与 cause 由 LSU 给出，本层只透传
//       `valid/fault`（定序器的端口只有这两个，cause 由定序器按方向回退 13/15）。
//     · 定序器不提供 rsp ready（它单飞，受理后必收）⇒ 本层恒 ready，组响应当拍
//       出队。
//
// 为什么直通而不是合组
//   定序器单飞：元素 k 的响应回来之前不会发 k+1，适配层无法跨请求攒组。真正
//   的合组（unit-stride 连续元素合成 16 B 组）要以定序器支持"批量元素请求"为
//   前提；当前契约下直通即正确（LSU 组引擎本身就是按元素/组通用的）。
//
// 默认档：`ENABLE_RVV=0` 时 core_top 把元素侧恒接 0，本层不产生任何 LSU 请求。
//
// @spec-ref spec/design/microarch/fpu_vector.md §5.3/§5.4
// @spec-ref spec/design/microarch/rvv.md 附录 A-6
module openpif_lsu_vec_intf
  import openpif_params_pkg::*;
(
    input  logic        clk_i,
    input  logic        rst_n_i,

    // ---- 元素侧（与 openpif_vec_mem 的元素请求流同名同义）----------------
    input  logic        elem_req_valid_i,
    output logic        elem_req_ready_o,
    input  logic        elem_we_i,
    // 高 (64-VA_W) 位是定序器的 64 bit 地址高位；本层只接 VA_W（与 LSU 同宽）。
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] elem_va_i,
    input  logic [3:0]  elem_nbytes_i,      // 1/2/4/8
    input  logic [63:0] elem_wdata_i,       // store 元素数据
    input  logic [7:0]  elem_idx_i,         // 元素号（fault 定位旁带）
    output logic        elem_rsp_valid_o,
    output logic [63:0] elem_rsp_data_o,
    output logic        elem_rsp_fault_o,
    // 组响应里的真实 fault 归因（access/page fault 的 cause 与 tval）：定序器
    // 只有 fault 一位，调用方（vu_exec）据此给 ROB 的异常完成项——本层只透传。
    output logic [4:0]  elem_rsp_cause_o,
    output logic [VA_W-1:0] elem_rsp_tval_o,

    // ---- 组侧（接 openpif_lsu 的 vec_req_* / vec_rsp_*）-------------------
    output logic        vec_req_valid_o,
    input  logic        vec_req_ready_i,
    output logic        vec_req_we_o,
    output logic [VA_W-1:0] vec_req_va_o,
    output logic [4:0]  vec_req_nbytes_o,
    output logic [127:0] vec_req_wdata_o,
    output logic [15:0] vec_req_be_o,
    output logic [7:0]  vec_req_elem_idx_o,
    input  logic        vec_rsp_valid_i,
    output logic        vec_rsp_ready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [127:0] vec_rsp_rdata_i,
    input  logic [15:0] vec_rsp_be_i,
    input  logic [7:0]  vec_rsp_elem_idx_i,
    input  logic        vec_rsp_fault_i,
    input  logic [4:0]  vec_rsp_cause_i,
    input  logic [VA_W-1:0] vec_rsp_tval_i,
    input  logic [3:0]  vec_rsp_fault_boff_i
    /* verilator lint_on UNUSEDSIGNAL */
);

  // ---- 元素 → 组 ----------------------------------------------------------
  assign vec_req_valid_o    = elem_req_valid_i;
  assign elem_req_ready_o   = vec_req_ready_i;
  assign vec_req_we_o       = elem_we_i;
  assign vec_req_va_o       = elem_va_i[VA_W-1:0];
  assign vec_req_nbytes_o   = {1'b0, elem_nbytes_i};   // 元素 ≤8 B，组口是 1..16
  assign vec_req_wdata_o    = {64'd0, elem_wdata_i};
  // 元素字节掩码：nbytes ∈ {1,2,4,8} ⇒ (1<<nbytes)-1；放到组内 bit0 起。
  assign vec_req_be_o       = 16'((16'd1 << elem_nbytes_i) - 16'd1);
  assign vec_req_elem_idx_o = elem_idx_i;

  // ---- 组 → 元素 ----------------------------------------------------------
  assign vec_rsp_ready_o   = 1'b1;                 // 定序器单飞、无 rsp ready 口
  assign elem_rsp_valid_o  = vec_rsp_valid_i;
  assign elem_rsp_data_o   = vec_rsp_rdata_i[63:0]; // 组起点 = 元素 VA ⇒ 低 64 bit
  assign elem_rsp_fault_o  = vec_rsp_fault_i;
  assign elem_rsp_cause_o  = vec_rsp_fault_i ? vec_rsp_cause_i : 5'd0;
  assign elem_rsp_tval_o   = vec_rsp_fault_i ? vec_rsp_tval_i  : '0;

  // 未接的旁带（cause/tval/boff）保留在端口上，供后续定序器扩展直接用；
  // 本层不做语义变换。显式引用避免 lint UNUSED（值恒等）。
  logic unused_ok;
  assign unused_ok = (vec_rsp_be_i != 16'd0) | (vec_rsp_elem_idx_i == vec_rsp_elem_idx_i) |
                     (vec_rsp_fault_boff_i == vec_rsp_fault_boff_i) |
                     (clk_i == clk_i) | (rst_n_i == rst_n_i);

endmodule
