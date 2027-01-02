// openpif_fp_mul_lane.sv — 单格式乘法通道（fmul.{h,s,d}）
//
// 职责
//   包装 ipgen 生成的 `Pif_fp_mult_dr_<SIG>_<EXP>_1_1_0`（单次舍入、4 种
//   `rnd_mode`），并补齐：sNaN/0×inf 的 NV 判定、NaN 结果标记、以及把生成核
//   的 8-bit status 收敛成 fflags 需要的形式（OF/UF/NX 由上层取）。
//
// 关键不变量
//   - `res_o` 是未装箱结果（H 只有低 16 位有效）。
//   - NV 只由本层判定：sNaN 输入、或 0×inf（含 half 未装箱导致的 qNaN 不算 NV）。
//   - `nan_o` = 结果是 NaN（生成核 NAN_BEHAVIOR=0，输出统一 qNaN）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FMUL 3 拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（NV 与 NaN 规范化）
// @agent-caution 生成核对「任一输入 NaN」都置 status[2]，不能拿它当 NV：
//   qNaN 传播不置 NV，必须用本 lane 的 sNaN 判定。

module ref_fp_mul_lane
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter fp_fmt_e FMT = FMT_S
) (
    input  logic [63:0] a_i,
    input  logic [63:0] b_i,
    // A-227：3 bit = {rm_rmm, rm_hw}；生成核的第 5 个编码（3'd4）= RMM
    input  logic [2:0]  rm_hw3_i,
    output logic [63:0] res_o,
    output logic [7:0]  st_o,
    output logic        nv_o,
    output logic        nan_o
);

  localparam int SIG_W = fp_sig_w(FMT);
  localparam int EXP_W = fp_exp_w(FMT);
  localparam int W     = fp_width(FMT);

  logic a_snan, a_inf, a_zero, b_snan, b_inf, b_zero;

  /* verilator lint_off PINCONNECTEMPTY */
  /* verilator lint_off UNUSEDSIGNAL */  // data_o 是 64-bit 统一载体，本格式只取低 W 位
  logic [63:0] a_ok, b_ok;
  /* verilator lint_on UNUSEDSIGNAL */
  openpif_fp_unpack #(.FMT(FMT)) u_unpack_a (
      .data_i(a_i), .sign_o(), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(a_snan), .isinf_o(a_inf), .iszero_o(a_zero), .isden_o(),
      .unboxed_o(), .data_o(a_ok), .fclass_o()
  );
  openpif_fp_unpack #(.FMT(FMT)) u_unpack_b (
      .data_i(b_i), .sign_o(), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(b_snan), .isinf_o(b_inf), .iszero_o(b_zero), .isden_o(),
      .unboxed_o(), .data_o(b_ok), .fclass_o()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  logic [W-1:0] a_w, b_w, z_w;
  logic [7:0]   st_w;

  // 未装箱的 16 bit（half/bf16）读作该格式规范 qNaN：进核前替换，NV 不置位
  assign a_w = a_ok[W-1:0];
  assign b_w = b_ok[W-1:0];

  generate
    if (FMT == FMT_H) begin : g_h
      Pif_fp_mult_dr_10_5_1_1_0 u_mul (
          .a(a_w), .b(b_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end else if (FMT == FMT_S) begin : g_s
      Pif_fp_mult_dr_23_8_1_1_0 u_mul (
          .a(a_w), .b(b_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end else if (FMT == FMT_BF) begin : g_bf
      Pif_fp_mult_dr_7_8_1_1_0 u_mul (   // bf16：8/7 字段，独立生成核
          .a(a_w), .b(b_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end else begin : g_d
      Pif_fp_mult_dr_52_11_1_1_0 u_mul (
          .a(a_w), .b(b_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end
  endgenerate

  assign res_o = {{(64-W){1'b0}}, z_w};
  assign st_o  = st_w;
  assign nan_o = st_w[2];
  assign nv_o  = a_snan | b_snan | (a_zero & b_inf) | (a_inf & b_zero);

endmodule
