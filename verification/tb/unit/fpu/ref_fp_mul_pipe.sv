// openpif_fp_mul_pipe.sv — 乘法流水（FMUL.{h,s,d}），3 拍
//
// 职责
//   延迟 3 拍：E1 锁存 → E2 四格式并行乘法（`openpif_fp_mul_lane`）+ 按 fmt 选择
//   → E3 结果寄存器（规范 NaN、装箱、fflags）。
//
// 关键不变量
//   - 与 `FP_LAT_MUL` 一致：输入到输出 2 个寄存器。
//   - DZ 恒 0（乘法不产生除零）；NV 由 lane 判定（sNaN / 0×inf）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FMUL 3 拍、1/拍启动）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（fflags）
// @agent-caution 生成核的 NAN_BEHAVIOR=0 已统一输出 qNaN，但符号位由核的规则
//   决定；本层强制写规范 qNaN，禁止把核的 NaN 位模式直接写回。
//
// I-68：`flush_i`/`flush_tag_i` 在每个级寄存器上按 rob_tag 清 valid（只杀严格
//   年轻于 flush 点的项）。写回当拍的 flush 另由 wb_arb 的 flush_mask 屏蔽；
//   这里的 kill 覆盖的是**之后几拍**才到写回口的在飞项。

module ref_fp_mul_pipe
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
(
    input  logic      clk_i,
    input  logic      rst_n_i,
    input  logic      flush_i,
    input  logic [ROB_W-1:0] flush_tag_i,
    input  logic      req_valid_i,
    input  fp_stage_t req_i,
    output fp_wb_t    wb_o
);

  logic      s1_valid;
  /* verilator lint_off UNUSEDSIGNAL */  // s1 承载完整请求位图，本 pipe 只取所需字段
  fp_stage_t s1;
  /* verilator lint_on UNUSEDSIGNAL */

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) s1_valid <= 1'b0;
    else          s1_valid <= req_valid_i &&
                              !(flush_i && fp_tag_younger(req_i.rob_tag, flush_tag_i));
  end

  always_ff @(posedge clk_i) begin
    if (req_valid_i) s1 <= req_i;
  end

  logic [63:0] h_res, bf_res, s_res, d_res;
  logic [7:0]  h_st, bf_st, s_st, d_st;
  logic        h_nv, bf_nv, s_nv, d_nv, h_nan, bf_nan, s_nan, d_nan;

  ref_fp_mul_lane #(.FMT(FMT_H)) u_lane_h (
      .a_i(s1.src1), .b_i(s1.src2), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .res_o(h_res), .st_o(h_st), .nv_o(h_nv), .nan_o(h_nan));
  // bf16：8/7 字段的独立生成核（half 的 5/10 核不可复用）
  ref_fp_mul_lane #(.FMT(FMT_BF)) u_lane_bf (
      .a_i(s1.src1), .b_i(s1.src2), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .res_o(bf_res), .st_o(bf_st), .nv_o(bf_nv), .nan_o(bf_nan));
  ref_fp_mul_lane #(.FMT(FMT_S)) u_lane_s (
      .a_i(s1.src1), .b_i(s1.src2), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .res_o(s_res), .st_o(s_st), .nv_o(s_nv), .nan_o(s_nan));
  ref_fp_mul_lane #(.FMT(FMT_D)) u_lane_d (
      .a_i(s1.src1), .b_i(s1.src2), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .res_o(d_res), .st_o(d_st), .nv_o(d_nv), .nan_o(d_nan));

  logic [63:0] sel_res;
  /* verilator lint_off UNUSEDSIGNAL */  // st[1:0] 是「结果为 Inf/零」类标记，不进 fflags
  logic [7:0]  sel_st;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        sel_nv, sel_nan;

  always_comb begin
    sel_res = '0;
    sel_st  = '0;
    sel_nv  = 1'b0;
    sel_nan = 1'b0;
    case (s1.fmt)
      FMT_H: begin sel_res = h_res; sel_st = h_st; sel_nv = h_nv; sel_nan = h_nan | h_st[2]; end
      FMT_BF: begin sel_res = bf_res; sel_st = bf_st; sel_nv = bf_nv; sel_nan = bf_nan | bf_st[2]; end
      FMT_S: begin sel_res = s_res; sel_st = s_st; sel_nv = s_nv; sel_nan = s_nan | s_st[2]; end
      default: begin sel_res = d_res; sel_st = d_st; sel_nv = d_nv; sel_nan = d_nan | d_st[2]; end
    endcase
  end

  fp_wb_t s2;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      s2 <= '0;
    end else begin
      s2.valid         <= s1_valid &&
                          !(flush_i && fp_tag_younger(s1.rob_tag, flush_tag_i));
      s2.is_int        <= 1'b0;
      s2.dst_preg      <= s1.dst_preg;
      s2.rob_tag       <= s1.rob_tag;
      s2.data          <= sel_nan ? fp_box(s1.fmt, fp_canon_nan(s1.fmt))
                                  : fp_box(s1.fmt, sel_res);
      s2.fflags[FF_NV] <= sel_nv;
      s2.fflags[FF_NX] <= sel_st[5];
      s2.fflags[FF_OF] <= sel_st[4];
      s2.fflags[FF_UF] <= sel_st[3] & sel_st[5];
      s2.fflags[FF_DZ] <= sel_st[7];
    end
  end

  assign wb_o = s2;

endmodule
