// openpif_fp_add_pipe.sv — 加法类流水（FADD/FSUB/FMIN/FMAX/FSGNJ*/FCMP/FCLASS/FMV），3 拍
//
// 职责
//   延迟 3 拍（accept 记为第 1 拍）：
//     E1 (s1)  锁存请求；
//     E2 (组合) 四种格式并行求值（`openpif_fp_add_lane`）并按 `fmt` 选择；
//     E3 (s2)  结果寄存器：规范化 NaN、装箱 H/S、生成 `fflags`。
//   输出 `fp_wb_t`：`is_int=1` 的 FCMP/FCLASS/FMV.X 走整数写回，其余走 fp 写回。
//
// 关键不变量
//   - 输入到输出之间恰有 2 个寄存器（s1、s2），故延迟 = 3 拍，与
//     `FP_LAT_ADD` 一致；`openpif_fpu_top` 按该延迟预约写口，本层不做反压。
//   - 三份 lane 并行求值、按 `s1.fmt` 选结果：被选中的格式在 s1 已确定。
//   - NaN 结果统一写规范 qNaN（`fp_canon_nan`）并装箱；NV 由 lane 判定。
//   - 整型结果（cmp/fclass/fmv）不装箱、不带 OF/UF/NX，只可能带 NV。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FADD/比较/转换 3 拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（fflags 与规范 NaN）
// @agent-caution 写回**当拍**的 flush 合法性由 `wb_arb` 的 `flush_mask`（按
//   rob_tag 判龄）统一屏蔽；本 pipe 的 `flush_i` kill 只管还在流水里的项
//   （I-68）—— 广播只有一拍，晚几拍才到写回口的项必须在这里按 tag 清掉，
//   否则会写到已被复用的 preg 上。

module ref_fp_add_pipe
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

  // =======================================================================
  // E1：锁存请求
  // =======================================================================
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

  // =======================================================================
  // E2：四格式并行求值
  // =======================================================================
  logic [63:0] h_res, bf_res, s_res, d_res;
  logic [7:0]  h_st, bf_st, s_st, d_st;
  logic [63:0] h_int, bf_int, s_int, d_int;
  logic        h_isint, bf_isint, s_isint, d_isint;
  logic        h_nv, bf_nv, s_nv, d_nv;
  logic        h_nan, bf_nan, s_nan, d_nan;

  ref_fp_add_lane #(.FMT(FMT_H)) u_lane_h (
      .op_i(s1.op), .cmp_sel_i(s1.cmp_sel), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .a_i(s1.src1), .b_i(s1.src2),
      .res_o(h_res), .st_o(h_st), .int_o(h_int), .is_int_o(h_isint),
      .nv_o(h_nv), .nan_o(h_nan)
  );
  // bf16（FXCR.BP16=1 时的 16 bit）：字段 8/7 与 half 的 5/10 互斥，独立 lane
  ref_fp_add_lane #(.FMT(FMT_BF)) u_lane_bf (
      .op_i(s1.op), .cmp_sel_i(s1.cmp_sel), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .a_i(s1.src1), .b_i(s1.src2),
      .res_o(bf_res), .st_o(bf_st), .int_o(bf_int), .is_int_o(bf_isint),
      .nv_o(bf_nv), .nan_o(bf_nan)
  );
  ref_fp_add_lane #(.FMT(FMT_S)) u_lane_s (
      .op_i(s1.op), .cmp_sel_i(s1.cmp_sel), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .a_i(s1.src1), .b_i(s1.src2),
      .res_o(s_res), .st_o(s_st), .int_o(s_int), .is_int_o(s_isint),
      .nv_o(s_nv), .nan_o(s_nan)
  );
  ref_fp_add_lane #(.FMT(FMT_D)) u_lane_d (
      .op_i(s1.op), .cmp_sel_i(s1.cmp_sel), .rm_hw3_i({s1.rm_rmm, s1.rm_hw}),
      .a_i(s1.src1), .b_i(s1.src2),
      .res_o(d_res), .st_o(d_st), .int_o(d_int), .is_int_o(d_isint),
      .nv_o(d_nv), .nan_o(d_nan)
  );

  // =======================================================================
  // E3：选择 + 规范化 + 装箱 + fflags（结果寄存器）
  // =======================================================================
  logic [63:0] sel_res, sel_int;
  /* verilator lint_off UNUSEDSIGNAL */  // st[1:0] 是「结果为 Inf/零」类标记，不进 fflags
  logic [7:0]  sel_st;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        sel_isint, sel_nv, sel_nan;

  always_comb begin
    sel_res   = '0;
    sel_int   = '0;
    sel_st    = '0;
    sel_isint = 1'b0;
    sel_nv    = 1'b0;
    sel_nan   = 1'b0;
    case (s1.fmt)
      FMT_H: begin
        sel_res = h_res; sel_st = h_st; sel_int = h_int;
        sel_isint = h_isint; sel_nv = h_nv; sel_nan = h_nan | h_st[2];
      end
      FMT_BF: begin
        sel_res = bf_res; sel_st = bf_st; sel_int = bf_int;
        sel_isint = bf_isint; sel_nv = bf_nv; sel_nan = bf_nan | bf_st[2];
      end
      FMT_S: begin
        sel_res = s_res; sel_st = s_st; sel_int = s_int;
        sel_isint = s_isint; sel_nv = s_nv; sel_nan = s_nan | s_st[2];
      end
      default: begin
        sel_res = d_res; sel_st = d_st; sel_int = d_int;
        sel_isint = d_isint; sel_nv = d_nv; sel_nan = d_nan | d_st[2];
      end
    endcase
  end

  fp_wb_t s2;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      s2 <= '0;
    end else begin
      s2.valid    <= s1_valid &&
                     !(flush_i && fp_tag_younger(s1.rob_tag, flush_tag_i));
      s2.is_int   <= sel_isint;
      s2.dst_preg <= s1.dst_preg;
      s2.rob_tag  <= s1.rob_tag;
      s2.fflags   <= '0;
      if (sel_isint) begin
        // FCMP/FCLASS/FMV.X：整数写回，只有 NV 可能置位
        s2.data          <= sel_int;
        s2.fflags[FF_NV] <= sel_nv;
      end else begin
        s2.data          <= sel_nan ? fp_box(s1.fmt, fp_canon_nan(s1.fmt))
                                    : fp_box(s1.fmt, sel_res);
        s2.fflags[FF_NV] <= sel_nv;
        s2.fflags[FF_NX] <= sel_st[5];
        s2.fflags[FF_OF] <= sel_st[4];
        s2.fflags[FF_UF] <= sel_st[3] & sel_st[5];
        s2.fflags[FF_DZ] <= sel_st[7];
      end
    end
  end

  assign wb_o = s2;

endmodule
