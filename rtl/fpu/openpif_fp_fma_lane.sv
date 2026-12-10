// openpif_fp_fma_lane.sv — 单格式融合乘加通道（fmadd/fmsub/fnmsub/fnmadd.{h,s,d}）
//
// 职责
//   包装 ipgen 生成的 `Pif_fp_madd_dr_<SIG>_<EXP>_1_1_0`：`a*b + c` 的乘积
//   全宽保留、三输入一次对齐、**单次舍入**（fpu_vector.md §3.1 的 FMA 语义）。
//   四个编码变体通过操作数符号位翻转实现（`neg_prod` 翻 a 的符号，`neg_add`
//   翻 c 的符号），翻转是精确的，不会引入第二次舍入。
//
// 关键不变量
//   - `res_o` 是未装箱结果（H 只有低 16 位有效）。
//   - NV：sNaN 输入、0×inf（乘积非法）、以及「无限乘积 + 反号无限加数」= inf-inf。
//     第三种无法从 status 分辨（status[2] 对 qNaN 传播也置位），用符号与类判定。
//   - `nan_o` = 结果是 NaN。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FMA 4 拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（NV 与 NaN 规范化）
// @agent-caution 不能把 fmsub 实现成「fmadd 后取反」：那会在 0 上产生 +0/−0
//   之外的差异（fnmsub/fnmadd 的符号语义必须在操作数侧翻转）。

module openpif_fp_fma_lane
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter fp_fmt_e FMT = FMT_S
) (
    input  logic [63:0] a_i,
    input  logic [63:0] b_i,
    input  logic [63:0] c_i,
    input  logic        neg_prod_i,
    input  logic        neg_add_i,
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

  logic sa, sb, sc;
  logic a_snan, a_inf, a_zero;
  logic b_snan, b_inf, b_zero;
  logic c_snan, c_inf;

  /* verilator lint_off PINCONNECTEMPTY */
  /* verilator lint_off UNUSEDSIGNAL */  // data_o 是 64-bit 统一载体，本格式只取低 W 位
  logic [63:0] a_ok, b_ok, c_ok;
  /* verilator lint_on UNUSEDSIGNAL */
  openpif_fp_unpack #(.FMT(FMT)) u_unpack_a (
      .data_i(a_i), .sign_o(sa), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(a_snan), .isinf_o(a_inf), .iszero_o(a_zero), .isden_o(),
      .unboxed_o(), .data_o(a_ok), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT)) u_unpack_b (
      .data_i(b_i), .sign_o(sb), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(b_snan), .isinf_o(b_inf), .iszero_o(b_zero), .isden_o(),
      .unboxed_o(), .data_o(b_ok), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT)) u_unpack_c (
      .data_i(c_i), .sign_o(sc), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(c_snan), .isinf_o(c_inf), .iszero_o(), .isden_o(),
      .unboxed_o(), .data_o(c_ok), .fclass_o());
  /* verilator lint_on PINCONNECTEMPTY */

  logic [W-1:0] a_w, b_w, c_w, z_w;
  logic [7:0]   st_w;

  // 符号翻转（精确）：乘积符号 = sa^sb^neg_prod；加数符号 = sc^neg_add
  // 未装箱的 16 bit（half/bf16）读作该格式规范 qNaN：先替换再翻符号
  assign a_w = {a_ok[W-1] ^ neg_prod_i, a_ok[W-2:0]};
  assign b_w = b_ok[W-1:0];
  assign c_w = {c_ok[W-1] ^ neg_add_i, c_ok[W-2:0]};

  generate
    if (FMT == FMT_H) begin : g_h
      Pif_fp_madd_dr_10_5_1_1_0 u_fma (
          .a(a_w), .b(b_w), .c(c_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end else if (FMT == FMT_S) begin : g_s
      Pif_fp_madd_dr_23_8_1_1_0 u_fma (
          .a(a_w), .b(b_w), .c(c_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end else if (FMT == FMT_BF) begin : g_bf
      Pif_fp_madd_dr_7_8_1_1_0 u_fma (   // bf16：8/7 字段，独立生成核（单次舍入）
          .a(a_w), .b(b_w), .c(c_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end else begin : g_d
      Pif_fp_madd_dr_52_11_1_1_0 u_fma (
          .a(a_w), .b(b_w), .c(c_w), .rnd_mode(rm_hw3_i), .z(z_w), .status(st_w));
    end
  endgenerate

  // 无限乘积（含 ±inf 操作数且非 0×inf）× 反号无限加数 ⇒ inf - inf
  wire prod_inf = (a_inf | b_inf) & !(a_zero | b_zero);
  wire prod_sgn = sa ^ sb ^ neg_prod_i;
  wire add_sgn  = sc ^ neg_add_i;
  wire inf_minus = prod_inf & c_inf & (prod_sgn != add_sgn);

  assign res_o = {{(64-W){1'b0}}, z_w};
  assign st_o  = st_w;
  assign nan_o = st_w[2];
  assign nv_o  = a_snan | b_snan | c_snan | (a_zero & b_inf) | (a_inf & b_zero) | inf_minus;

endmodule
