// ref_fp_cvt_pipe.sv — CVT golden：从 main 原样拷来的「18 条生成核并联」实现（只改模块名）
//   供 tb_fpu_cvt_equiv 与新的 `openpif_fp_cvt_pipe`（共用 nr_pipe + F2I 短链）逐向量对拍。
// ref_fp_cvt_pipe.sv — 转换流水（int↔FP 与 H/BF16/S/D 互转），3 或 4 拍
//
// 职责
//   与 fpu_vector.md §3.1 的「int→FP：E1 转换 → E2 舍入（3）；FP→int 与格式
//   转换：… M1 int WB（4）」对齐：
//     E1 (s1)  锁存请求；
//     E2 (组合) 并行求值并按 (op, fmt, dst_fmt) 选择：
//               9 个 fp2fp 生成核（H/S/D 六向 + bf2d/s2bf/d2bf）
//               + bf2s 的精确移位（无生成核，见 f2f_lane 的 g_bf2s）
//               + 4 个 fxp2fp（int→H/BF/S/D）+ 4 个 fp2fxp（H/BF/S/D→int）；
//     E3 (p3)  结果寄存器（规范 NaN、装箱、fflags）——`FP_CVT_I2F` 在此拍写回；
//     E4 (p4)  `FP_CVT_FF`/`FP_CVT_F2I` 多一拍，对齐整数 WB 的 M1 边界。
//
// 关键不变量
//   - `wb_early_o`（3 拍）只承载 `FP_CVT_I2F`；`wb_late_o`（4 拍）承载
//     `FP_CVT_FF`/`FP_CVT_F2I`。两者由 `openpif_fpu_top` 按延迟预约，互斥。
//   - 每次转换只用**一个**生成核配置，禁止串接（二次舍入）。
//   - 装箱：H/S 结果写回高位置 1；整型结果不装箱。
//   - NV 由 lane 判定（sNaN 输入、FP→int 值域外/NaN/Inf）；NX 取 status[5]。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（转换延迟 3–4 拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（FP→int 饱和 + NV）
// @spec-ref spec/design/microarch/fpu_vector.md §3.4（Zfh 单一舍入）
// @agent-caution `p3`/`p4` 两级必须都保留 payload：只锁 `valid` 会让晚一类操作
//   读到下一笔的 payload。`is_late` 随 payload 一起走。

module ref_fp_cvt_pipe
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
    output fp_wb_t    wb_early_o,
    output fp_wb_t    wb_late_o
);

  typedef struct packed {
    logic                 valid;
    logic                 is_late;
    logic                 is_int;
    logic [63:0]          data;
    logic [4:0]           fflags;
    logic [PREG_W-1:0]    dst_preg;   // 9 b：FP→int 走整数 preg（I-10b）
    logic [ROB_W-1:0]     rob_tag;
  } cvt_pay_t;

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
  // 格式互转：H/S/D 六向 + bf16 的 4 个方向（bf2s 用精确移位，见 f2f_lane）
  // =======================================================================
  localparam logic [15:0] H_CANON  = 16'h7E00;   // half 规范 qNaN（未装箱口径）
  localparam logic [15:0] BF_CANON = 16'h7FC0;   // bf16 规范 qNaN（= fp32 高 16 位）

  logic [63:0] f2f_h2s, f2f_h2d, f2f_s2h, f2f_s2d, f2f_d2h, f2f_d2s;
  logic [7:0]  st_h2s, st_h2d, st_s2h, st_s2d, st_d2h, st_d2s;
  logic        nv_h2s, nv_h2d, nv_s2h, nv_s2d, nv_d2h, nv_d2s;
  logic [63:0] f2f_bf2s, f2f_bf2d, f2f_s2bf, f2f_d2bf;
  logic [7:0]  st_bf2s, st_bf2d, st_s2bf, st_d2bf;
  logic        nv_bf2s, nv_bf2d, nv_s2bf, nv_d2bf;

  openpif_fp_f2f_lane #(.SRC(FMT_H), .DST(FMT_S)) u_h2s (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i(H_CANON),
      .z_o(f2f_h2s), .st_o(st_h2s), .nv_o(nv_h2s));
  openpif_fp_f2f_lane #(.SRC(FMT_H), .DST(FMT_D)) u_h2d (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i(H_CANON),
      .z_o(f2f_h2d), .st_o(st_h2d), .nv_o(nv_h2d));
  openpif_fp_f2f_lane #(.SRC(FMT_S), .DST(FMT_H)) u_s2h (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i('0),
      .z_o(f2f_s2h), .st_o(st_s2h), .nv_o(nv_s2h));
  openpif_fp_f2f_lane #(.SRC(FMT_S), .DST(FMT_D)) u_s2d (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i('0),
      .z_o(f2f_s2d), .st_o(st_s2d), .nv_o(nv_s2d));
  openpif_fp_f2f_lane #(.SRC(FMT_D), .DST(FMT_H)) u_d2h (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i('0),
      .z_o(f2f_d2h), .st_o(st_d2h), .nv_o(nv_d2h));
  openpif_fp_f2f_lane #(.SRC(FMT_D), .DST(FMT_S)) u_d2s (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i('0),
      .z_o(f2f_d2s), .st_o(st_d2s), .nv_o(nv_d2s));

  // bf16（FXCR.BP16=1）：16 bit 与 S/D 的 4 个方向；同一格式族内（H↔BF16）无指令
  openpif_fp_f2f_lane #(.SRC(FMT_BF), .DST(FMT_S)) u_bf2s (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i(BF_CANON),
      .z_o(f2f_bf2s), .st_o(st_bf2s), .nv_o(nv_bf2s));
  openpif_fp_f2f_lane #(.SRC(FMT_BF), .DST(FMT_D)) u_bf2d (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i(BF_CANON),
      .z_o(f2f_bf2d), .st_o(st_bf2d), .nv_o(nv_bf2d));
  openpif_fp_f2f_lane #(.SRC(FMT_S), .DST(FMT_BF)) u_s2bf (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i('0),
      .z_o(f2f_s2bf), .st_o(st_s2bf), .nv_o(nv_s2bf));
  openpif_fp_f2f_lane #(.SRC(FMT_D), .DST(FMT_BF)) u_d2bf (
      .a_i(s1.src1), .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .canon_nan_i('0),
      .z_o(f2f_d2bf), .st_o(st_d2bf), .nv_o(nv_d2bf));

  // =======================================================================
  // int → FP / FP → int：每格式一个生成核
  // =======================================================================
  logic [63:0] i2f_h, i2f_bf, i2f_s, i2f_d;
  logic [7:0]  st_i2f_h, st_i2f_bf, st_i2f_s, st_i2f_d;
  logic [63:0] f2i_h, f2i_bf, f2i_s, f2i_d;
  logic [7:0]  st_f2i_h, st_f2i_bf, st_f2i_s, st_f2i_d;
  logic        nv_f2i_h, nv_f2i_bf, nv_f2i_s, nv_f2i_d;

  openpif_fp_i2f_lane #(.DST(FMT_H)) u_i2f_h (
      .src_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(i2f_h), .st_o(st_i2f_h));
  openpif_fp_i2f_lane #(.DST(FMT_BF)) u_i2f_bf (
      .src_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(i2f_bf), .st_o(st_i2f_bf));
  openpif_fp_i2f_lane #(.DST(FMT_S)) u_i2f_s (
      .src_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(i2f_s), .st_o(st_i2f_s));
  openpif_fp_i2f_lane #(.DST(FMT_D)) u_i2f_d (
      .src_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(i2f_d), .st_o(st_i2f_d));

  openpif_fp_f2i_lane #(.SRC(FMT_H)) u_f2i_h (
      .a_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(f2i_h), .st_o(st_f2i_h), .nv_o(nv_f2i_h));
  openpif_fp_f2i_lane #(.SRC(FMT_BF)) u_f2i_bf (
      .a_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(f2i_bf), .st_o(st_f2i_bf), .nv_o(nv_f2i_bf));
  openpif_fp_f2i_lane #(.SRC(FMT_S)) u_f2i_s (
      .a_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(f2i_s), .st_o(st_f2i_s), .nv_o(nv_f2i_s));
  openpif_fp_f2i_lane #(.SRC(FMT_D)) u_f2i_d (
      .a_i(s1.src1), .int_signed_i(s1.int_signed), .int_w_i(s1.int_w),
      .rm_hw_i(s1.rm_hw), .rm_rmm_i(s1.rm_rmm), .z_o(f2i_d), .st_o(st_f2i_d), .nv_o(nv_f2i_d));

  // =======================================================================
  // E3：选择 + 规范化 + 装箱 + fflags
  // =======================================================================
  logic [63:0] sel_raw;
  /* verilator lint_off UNUSEDSIGNAL */  // st[1:0] 是「结果为 Inf/零」类标记，不进 fflags
  logic [7:0]  sel_st;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        sel_is_int, sel_nv, sel_box, sel_nan;
  fp_fmt_e     sel_fmt;

  always_comb begin
    sel_raw    = '0;
    sel_st     = '0;
    sel_is_int = 1'b0;
    sel_nv     = 1'b0;
    sel_box    = 1'b1;
    sel_nan    = 1'b0;
    sel_fmt    = s1.fmt;

    case (s1.op)
      FP_CVT_I2F: begin
        sel_fmt = s1.dst_fmt;
        case (s1.dst_fmt)
          FMT_H:   begin sel_raw = i2f_h;  sel_st = st_i2f_h;  end
          FMT_BF:  begin sel_raw = i2f_bf; sel_st = st_i2f_bf; end
          FMT_S:   begin sel_raw = i2f_s;  sel_st = st_i2f_s;  end
          default: begin sel_raw = i2f_d;  sel_st = st_i2f_d;  end
        endcase
      end
      FP_CVT_F2I: begin
        sel_is_int = 1'b1;
        sel_box    = 1'b0;
        case (s1.fmt)
          FMT_H:   begin sel_raw = f2i_h;  sel_st = st_f2i_h;  sel_nv = nv_f2i_h;  end
          FMT_BF:  begin sel_raw = f2i_bf; sel_st = st_f2i_bf; sel_nv = nv_f2i_bf; end
          FMT_S:   begin sel_raw = f2i_s;  sel_st = st_f2i_s;  sel_nv = nv_f2i_s;  end
          default: begin sel_raw = f2i_d;  sel_st = st_f2i_d;  sel_nv = nv_f2i_d;  end
        endcase
      end
      default: begin   // FP_CVT_FF：10 个 (src,dst) 组合各一个生成核
        sel_fmt = s1.dst_fmt;
        case ({s1.fmt, s1.dst_fmt})
          {FMT_H,  FMT_S}:  begin sel_raw = f2f_h2s;  sel_st = st_h2s;  sel_nv = nv_h2s;  sel_nan = st_h2s[2];  end
          {FMT_H,  FMT_D}:  begin sel_raw = f2f_h2d;  sel_st = st_h2d;  sel_nv = nv_h2d;  sel_nan = st_h2d[2];  end
          {FMT_S,  FMT_H}:  begin sel_raw = f2f_s2h;  sel_st = st_s2h;  sel_nv = nv_s2h;  sel_nan = st_s2h[2];  end
          {FMT_S,  FMT_D}:  begin sel_raw = f2f_s2d;  sel_st = st_s2d;  sel_nv = nv_s2d;  sel_nan = st_s2d[2];  end
          {FMT_D,  FMT_H}:  begin sel_raw = f2f_d2h;  sel_st = st_d2h;  sel_nv = nv_d2h;  sel_nan = st_d2h[2];  end
          {FMT_D,  FMT_S}:  begin sel_raw = f2f_d2s;  sel_st = st_d2s;  sel_nv = nv_d2s;  sel_nan = st_d2s[2];  end
          {FMT_BF, FMT_S}:  begin sel_raw = f2f_bf2s; sel_st = st_bf2s; sel_nv = nv_bf2s; sel_nan = st_bf2s[2]; end
          {FMT_BF, FMT_D}:  begin sel_raw = f2f_bf2d; sel_st = st_bf2d; sel_nv = nv_bf2d; sel_nan = st_bf2d[2]; end
          {FMT_S,  FMT_BF}: begin sel_raw = f2f_s2bf; sel_st = st_s2bf; sel_nv = nv_s2bf; sel_nan = st_s2bf[2]; end
          {FMT_D,  FMT_BF}: begin sel_raw = f2f_d2bf; sel_st = st_d2bf; sel_nv = nv_d2bf; sel_nan = st_d2bf[2]; end
          // 无指令产生同族转换（H↔BF16 都是 16 bit），译码不会发这两种组合
          default:          begin sel_raw = f2f_d2s;  sel_st = st_d2s;  sel_nv = nv_d2s;  sel_nan = st_d2s[2];  end
        endcase
      end
    endcase
  end

  logic [63:0] sel_data;
  // fp_canon_nan() 是未装箱口径（H 只在低 16 位），H/S 写回必须再装箱一次，
  // 否则 NaN 结果会以「高 48 位为 0」的非装箱形态进 PRF（Zfh §3.1 要求装箱）。
  assign sel_data = sel_nan ? fp_box(sel_fmt, fp_canon_nan(sel_fmt))
                            : (sel_box ? fp_box(sel_fmt, sel_raw) : sel_raw);

  cvt_pay_t p3;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      p3 <= '0;
    end else begin
      p3.valid    <= s1_valid &&
                     !(flush_i && fp_tag_younger(s1.rob_tag, flush_tag_i));
      p3.is_late  <= (s1.op != FP_CVT_I2F);
      p3.is_int   <= sel_is_int;
      p3.data     <= sel_data;
      p3.dst_preg <= s1.dst_preg;
      p3.rob_tag  <= s1.rob_tag;
      p3.fflags   <= '0;
      p3.fflags[FF_NV] <= sel_nv;
      p3.fflags[FF_NX] <= sel_st[5];
      p3.fflags[FF_OF] <= sel_st[4];
      p3.fflags[FF_UF] <= sel_st[3] & sel_st[5];
      p3.fflags[FF_DZ] <= sel_st[7];
    end
  end

  // ---- 早/晚两路输出 -----------------------------------------------------
  // I-68：p4 是晚一类的输出级；flush 拍按 tag 清 valid（当拍写回仍由 wb_arb 屏蔽）。
  cvt_pay_t p4;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) p4 <= '0;
    else begin
      p4 <= p3;
      if (flush_i && fp_tag_younger(p3.rob_tag, flush_tag_i)) p4.valid <= 1'b0;
    end
  end

  always_comb begin
    wb_early_o          = '0;
    wb_early_o.valid    = p3.valid && !p3.is_late;
    wb_early_o.is_int   = p3.is_int;
    wb_early_o.data     = p3.data;
    wb_early_o.fflags   = p3.fflags;
    wb_early_o.dst_preg = p3.dst_preg;
    wb_early_o.rob_tag  = p3.rob_tag;

    wb_late_o           = '0;
    wb_late_o.valid     = p4.valid && p4.is_late;
    wb_late_o.is_int    = p4.is_int;
    wb_late_o.data      = p4.data;
    wb_late_o.fflags    = p4.fflags;
    wb_late_o.dst_preg  = p4.dst_preg;
    wb_late_o.rob_tag   = p4.rob_tag;
  end

endmodule
