// openpif_fp_add_lane.sv — 单格式「加法类」运算通道（FADD/FSUB/FMIN/FMAX/
// FSGNJ*/FCMP/FCLASS/FMV）
//
// 职责
//   把一种格式（H/BF/S/D）的 Pif 核组合成一个可复用的通道：
//     `Pif_fp_add_dr_*`  加/减 + 舍入 + status
//     `Pif_fp_max2_*`    min/max 的数值选择（含 ±0 的 key 序）
//     `Pif_fp_cmp_*`     feq/flt/fle 的无序与三态比较
//   并补齐生成核不做的部分：NaN/±0 的 RISC-V 语义、符号注入、`fclass`、
//   `fmv` 位搬移、以及 `fflags` 的 NV 判定。
//
// 关键不变量
//   - `res_o` 是**未装箱**结果（H 只有低 16 位有效，由上层 `fp_box` 装箱）。
//   - `nv_o` 由本层独立判定，不采用 IP 的 status[2]：生成核对任何 NaN 输入都
//     置 status[2]（含 qNaN 传播），而 IEEE/RISC-V 只在 sNaN 输入或非法运算
//     （inf-inf、0×inf、0/0、inf/inf、sqrt 负数）时置 NV。
//   - `st_o` 仅对 ADD/SUB 有效（其余操作的 OF/UF/NX/DZ 恒 0）。
//   - `nan_o` 表示结果是 NaN，用于上层统一写规范 qNaN（符号位 0）。
//   - FMIN/FMAX 用 `fp_max2` 的 `sel`（b > a，-0 < +0）而不是 `fp_cmp` 的
//     z0/z1：后者的 key 序在 ±0 上给出相反的极值（cmp 只用于 feq/flt/fle）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FADD 3 拍、比较在 M1）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（NaN/±0 与 fflags）
// @agent-caution `fp_cmp` 的 z0/z1/status0/status1 在本设计不承载 RISC-V 语义
//   （±0 极值方向相反），只有 aeqb/altb/agtb/unordered 是契约的一部分。

module ref_fp_add_lane
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter fp_fmt_e FMT = FMT_S
) (
    input  fp_op_e      op_i,
    input  logic [UOP_FP_CMP_SEL_W-1:0] cmp_sel_i,   // 0 = eq, 1 = lt, 2 = le
    // A-227：3 bit = {rm_rmm, rm_hw}；生成核的第 5 个编码（3'd4）= RMM
    input  logic [2:0]  rm_hw3_i,
    input  logic [63:0] a_i,
    input  logic [63:0] b_i,
    output logic [63:0] res_o,
    output logic [7:0]  st_o,
    output logic [63:0] int_o,
    output logic        is_int_o,
    output logic        nv_o,
    output logic        nan_o
);

  localparam int SIG_W = fp_sig_w(FMT);
  localparam int EXP_W = fp_exp_w(FMT);
  localparam int W     = fp_width(FMT);

  /* verilator lint_off PINCONNECTEMPTY */
  // 操作数解包（b 的 fclass 不用；cmp 的 z0/z1/status 不承载本设计语义）
  logic        sa, sb;
  logic        a_nan, a_snan, a_inf;
  logic        b_nan, b_snan, b_inf;
  logic [9:0]  fclass_a;

  // 只用 sign/NaN(sNaN)/Inf/class 四类；其余字段空接（见文件头 lint_off）
  /* verilator lint_off UNUSEDSIGNAL */  // data_o 是 64-bit 统一载体，本格式只取低 W 位
  logic [63:0] a_ok, b_ok;
  /* verilator lint_on UNUSEDSIGNAL */
  openpif_fp_unpack #(.FMT(FMT)) u_unpack_a (
      .data_i (a_i), .sign_o (sa), .exp_o (), .mant_o (),
      .isnan_o(a_nan), .issnan_o(a_snan), .isinf_o(a_inf), .iszero_o(),
      .isden_o(), .unboxed_o(), .data_o(a_ok), .fclass_o(fclass_a)
  );

  openpif_fp_unpack #(.FMT(FMT)) u_unpack_b (
      .data_i (b_i), .sign_o (sb), .exp_o (), .mant_o (),
      .isnan_o(b_nan), .issnan_o(b_snan), .isinf_o(b_inf), .iszero_o(),
      .isden_o(), .unboxed_o(), .data_o(b_ok), .fclass_o ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- 生成核 ------------------------------------------------------------
  logic [W-1:0] a_w, b_w, b_sub_w, b_op_w, z_add, z_max, z_w;
  logic [7:0]   st_add;
  logic         max_sel;      // b > a（含 ±0 的 key 序）
  logic         cmp_eq, cmp_lt, cmp_unord;

  // DC 不支持对函数返回值做位选（f(...)[W-1:0]）：先在模块级接住 64 bit 结果再切片
  /* verilator lint_off UNUSEDSIGNAL */  // 高位在切片处丢弃，是 DC 兼容写法的副作用
  logic [63:0] canon_nan;
  assign canon_nan = fp_canon_nan(FMT);
  /* verilator lint_on UNUSEDSIGNAL */

  // 未装箱的 half 读作规范 qNaN（Zfh §3.1）：进核/选择树前替换，NV 不置位
  assign a_w     = a_ok[W-1:0];
  assign b_w     = b_ok[W-1:0];
  // 减法通过翻转第二个操作数的符号位实现（精确取负，不引入第二次舍入）。
  // @agent-caution 加法核只有一个加法口：b 必须按 op 选通，否则 FADD 会退化成
  //   FSUB（1.0+1.0→0）而 FSUB 仍「看起来正确」，症状只在部分向量上出现。
  assign b_sub_w = {~b_w[W-1], b_w[W-2:0]};
  assign b_op_w  = (op_i == FP_SUB) ? b_sub_w : b_w;

  /* verilator lint_off PINCONNECTEMPTY */  // cmp 的 z0/z1/status 与 unpack 的未用字段
  generate
    if (FMT == FMT_H) begin : g_h
      Pif_fp_add_dr_10_5_1_1_0 u_add (
          .a(a_w), .b(b_op_w), .rnd_mode(rm_hw3_i), .z(z_add), .status(st_add)
      );
      Pif_fp_max2_10_5 u_max2 (
          .a(a_w), .b(b_w), .sel(max_sel), .z(z_max), .status()
      );
      Pif_fp_cmp_10_5_1 u_cmp (
          .a(a_w), .b(b_w), .zctr(1'b0), .aeqb(cmp_eq), .altb(cmp_lt),
          .agtb(), .unordered(cmp_unord), .z0(), .z1(), .status0(), .status1()
      );
    end else if (FMT == FMT_S) begin : g_s
      Pif_fp_add_dr_23_8_1_1_0 u_add (
          .a(a_w), .b(b_op_w), .rnd_mode(rm_hw3_i), .z(z_add), .status(st_add)
      );
      Pif_fp_max2_23_8 u_max2 (
          .a(a_w), .b(b_w), .sel(max_sel), .z(z_max), .status()
      );
      Pif_fp_cmp_23_8_1 u_cmp (
          .a(a_w), .b(b_w), .zctr(1'b0), .aeqb(cmp_eq), .altb(cmp_lt),
          .agtb(), .unordered(cmp_unord), .z0(), .z1(), .status0(), .status1()
      );
    end else if (FMT == FMT_BF) begin : g_bf
      // bf16：字段 8/7 与 half 的 5/10 完全不同，必须独立的生成核（D-MAS-BE-23），
      // 不能复用 S 通路（fp32 加法后再舍入 = 二次舍入）。
      Pif_fp_add_dr_7_8_1_1_0 u_add (
          .a(a_w), .b(b_op_w), .rnd_mode(rm_hw3_i), .z(z_add), .status(st_add)
      );
      Pif_fp_max2_7_8 u_max2 (
          .a(a_w), .b(b_w), .sel(max_sel), .z(z_max), .status()
      );
      Pif_fp_cmp_7_8_1 u_cmp (
          .a(a_w), .b(b_w), .zctr(1'b0), .aeqb(cmp_eq), .altb(cmp_lt),
          .agtb(), .unordered(cmp_unord), .z0(), .z1(), .status0(), .status1()
      );
    end else begin : g_d
      Pif_fp_add_dr_52_11_1_1_0 u_add (
          .a(a_w), .b(b_op_w), .rnd_mode(rm_hw3_i), .z(z_add), .status(st_add)
      );
      Pif_fp_max2_52_11 u_max2 (
          .a(a_w), .b(b_w), .sel(max_sel), .z(z_max), .status()
      );
      Pif_fp_cmp_52_11_1 u_cmp (
          .a(a_w), .b(b_w), .zctr(1'b0), .aeqb(cmp_eq), .altb(cmp_lt),
          .agtb(), .unordered(cmp_unord), .z0(), .z1(), .status0(), .status1()
      );
    end
  endgenerate
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- 结果选择 ----------------------------------------------------------
  logic        res_nan, res_is_int;
  logic [63:0] int_d;

  always_comb begin
    z_w        = '0;
    st_o       = '0;
    nv_o       = 1'b0;
    res_nan    = 1'b0;
    res_is_int = 1'b0;
    int_d      = '0;

    case (op_i)
      FP_ADD, FP_SUB: begin
        z_w     = z_add;
        st_o    = st_add;
        res_nan = st_add[2];
        // inf ∓ inf（同号相减 / 异号相加）是加/减唯一的非 NaN 输入非法运算；
        // 减法要先按算术语义把 b 的符号翻回来再比：inf - (-inf) = inf，合法。
        nv_o    = a_snan | b_snan |
                  (a_inf & b_inf & (sa ^ sb ^ (op_i == FP_SUB)));
      end
      FP_MIN, FP_MAX: begin
        // 数值选择：max_sel = (b > a)，-0 < +0；相等时取 a
        z_w = (op_i == FP_MAX) ? z_max : (max_sel ? a_w : b_w);
        // 单侧 NaN 返回另一侧；双侧 NaN 返回规范 qNaN
        if (a_nan & b_nan) begin
          z_w     = canon_nan[W-1:0];
          res_nan = 1'b1;
        end else if (a_nan) begin
          z_w = b_w;
        end else if (b_nan) begin
          z_w = a_w;
        end
        nv_o = a_snan | b_snan;
      end
      FP_SGNJ, FP_SGNJN, FP_SGNJX: begin
        z_w      = a_w;
        z_w[W-1] = (op_i == FP_SGNJ)  ? sb :
                   (op_i == FP_SGNJN) ? ~sb : (sa ^ sb);
      end
      FP_CMP: begin
        res_is_int = 1'b1;
        int_d[0]   = !cmp_unord && ((cmp_sel_i == 2'd0) ? cmp_eq :
                                    (cmp_sel_i == 2'd1) ? cmp_lt : (cmp_lt | cmp_eq));
        // F §11.6：**FEQ 只有 sNaN 置 NV**（quiet NaN 参与比较不报非法），
        // FLT/FLE 才是任一 NaN 置 NV。写错会让 `feq.h(qNaN, x)` 误报 NV
        // （official ISA_FP 的 BP16 段用 FPUEXCHK 0x0 抓到这里）。
        nv_o       = (cmp_sel_i == 2'd0) ? (a_snan | b_snan) : (a_nan | b_nan);
      end
      FP_CLASS: begin
        res_is_int = 1'b1;
        int_d      = {54'h0, fclass_a};
      end
      FP_MV_XF: begin
        // fmv.x.w / fmv.x.h / fmv.x.d：取低 W 位并符号扩展
        res_is_int = 1'b1;
        if (W == 64)      int_d = a_i;
        else if (W == 32) int_d = {{32{a_i[31]}}, a_i[31:0]};
        else              int_d = {{48{a_i[15]}}, a_i[15:0]};
      end
      FP_MV_FX: begin
        // fmv.h.x/fmv.w.x 是整数位搬移：不套用「未装箱 half 读作 qNaN」规则
        z_w = a_i[W-1:0];
      end
      default: begin
        z_w = z_add;
      end
    endcase

    res_o    = 64'(z_w);
    int_o    = int_d;
    is_int_o = res_is_int;
    nan_o    = res_nan;
  end

endmodule
