// openpif_fp_i2f_lane.sv — 整数 → 浮点通道（fcvt.{h,s,d}.{w,wu,l,lu}）
//   （FXCR.BP16=1 时 `.h` 目的按 bfloat16 解释：DST=FMT_BF，指数域 8）
//
// 职责
//   用 ipgen 生成的 `Pif_fp_fxp2fp_dr_64_0_1_<SIG>_<EXP>_1`（INT_WIDTH=64、
//   FRAC_WIDTH=0、ISIGN=1、单次舍入、4 种 `rnd_mode`）完成有符号转换；对
//   **无符号 64-bit 且 bit63=1** 的输入（超出生成核 [0, 2^63-1] 的正数范围）
//   用本层的规格化 + 一次舍入通道补齐（`u2f`）。
//
// 关键不变量
//   - 32-bit 源（W/WU）先按符号性扩展到 64 位再进核，与 RV64 语义一致。
//   - `u2f` 路径只在 `!int_signed && int_w==L && src[63]` 时启用；该路径必然
//     `NX = guard|sticky`，且对 H 目标基本都溢出到 Inf（H 的指数域放不下 2^63）。
//   - 整数→浮点永不产生 NV（没有非法运算），`of_o` 也不需要额外处理：溢出由
//     核/`u2f` 直接给出 ±Inf。
//   - `u2f` 的舍入与生成核同口径（RNE/RTZ/RDN/RUP，RMM 近似 RNE，见 pkg）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（int→FP 3 拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（5 种舍入与 fflags）
// @agent-caution 无符号 L 的 bit63 分支不能用「先转 a>>1 再翻倍」：`a>>1` 丢掉
//   的奇位会改变 RNE 的 tie 判定，必须走 `u2f` 的精确 guard/sticky。

module openpif_fp_i2f_lane
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter fp_fmt_e DST = FMT_S
) (
    input  logic [63:0] src_i,
    input  logic        int_signed_i,
    input  logic [UOP_FP_INT_W_W-1:0] int_w_i,      // 0 = W(32), 1 = L(64)
    input  logic [1:0]  rm_hw_i,
    input  logic        rm_rmm_i,      // rm=RMM：真 tie-away（I-153）
    output logic [63:0] z_o,
    output logic [7:0]  st_o
);

  localparam int SIG_W = fp_sig_w(DST);
  localparam int EXP_W = fp_exp_w(DST);
  localparam int ZW    = fp_width(DST);
  localparam int BIAS  = (1 << (EXP_W - 1)) - 1;

  // ---- 源扩展 ------------------------------------------------------------
  logic [63:0] a64;
  always_comb begin
    if (int_w_i == 2'd0) begin
      a64 = int_signed_i ? {{32{src_i[31]}}, src_i[31:0]} : {32'h0, src_i[31:0]};
    end else begin
      a64 = src_i;
    end
  end

  logic [ZW-1:0] core_z_w;
  logic [7:0]    core_st;

  generate
    if (DST == FMT_H) begin : g_h
      Pif_fp_fxp2fp_dr_64_0_1_10_5_1 u_i2f (
          .a(a64), .rnd_mode({1'b0, rm_hw_i}), .z(core_z_w), .status(core_st));
    end else if (DST == FMT_S) begin : g_s
      Pif_fp_fxp2fp_dr_64_0_1_23_8_1 u_i2f (
          .a(a64), .rnd_mode({1'b0, rm_hw_i}), .z(core_z_w), .status(core_st));
    end else if (DST == FMT_BF) begin : g_bf
      Pif_fp_fxp2fp_dr_64_0_1_7_8_1 u_i2f (
          .a(a64), .rnd_mode({1'b0, rm_hw_i}), .z(core_z_w), .status(core_st));
    end else begin : g_d
      Pif_fp_fxp2fp_dr_64_0_1_52_11_1 u_i2f (
          .a(a64), .rnd_mode({1'b0, rm_hw_i}), .z(core_z_w), .status(core_st));
    end
  endgenerate


  // ---- 精确通道（u2f：unsigned-64 高半区；RMM：全部宽度/符号）------------
  wire uns_big = !int_signed_i && (int_w_i == 2'd1) && a64[63];
  // RMM 用**幅值 + 符号**做一次精确舍入（整数是精确值，GRS 直接可算）：
  //   |x| = a64 的补码绝对值（INT64_MIN 取反后仍是 0x8000…，幅值 2^63 正确）
  wire [63:0] mag_neg = ~a64 + 64'd1;
  wire        neg     = int_signed_i && a64[63];
  wire [63:0] mag64   = neg ? mag_neg : a64;

  logic [6:0]       lz;        // 最高有效位之上的零个数（0..63）
  logic [63:0]      norm;
  logic [SIG_W:0]   mant;
  logic             guard, sticky, inc;
  logic [11:0]      biased;
  logic [ZW-1:0]    u2f_z;
  logic             u2f_nx;
  logic             u2f_of;

  // 前导零：6 级二分（与生成核 fp_fxp2fp 的 lzc 同构），替代 64 次串行扫描。
  // mag64 == 0 时保持旧语义（lz = 0），行为与改写前逐位一致。
  logic [63:0] lzw;
  logic [31:0] lw1;
  logic [15:0] lw2;
  logic [7:0]  lw3;
  logic [3:0]  lw4;
  logic [1:0]  lw5;
  always_comb begin
    lzw = mag64;
    lz  = 7'd0;
    if (|lzw[63:32]) lw1 = lzw[63:32];
    else begin lw1 = lzw[31:0]; lz = lz + 7'd32; end
    if (|lw1[31:16]) lw2 = lw1[31:16];
    else begin lw2 = lw1[15:0]; lz = lz + 7'd16; end
    if (|lw2[15:8])  lw3 = lw2[15:8];
    else begin lw3 = lw2[7:0];  lz = lz + 7'd8;  end
    if (|lw3[7:4])   lw4 = lw3[7:4];
    else begin lw4 = lw3[3:0];  lz = lz + 7'd4;  end
    if (|lw4[3:2])   lw5 = lw4[3:2];
    else begin lw5 = lw4[1:0];  lz = lz + 7'd2;  end
    if (lw5[1]) ;
    else if (lw5[0]) lz = lz + 7'd1;
    else lz = lz + 7'd2;
    if (mag64 == '0) lz = 7'd0;
  end

  assign norm   = mag64 << lz;
  assign mant   = norm[63 -: SIG_W+1];
  assign guard  = norm[63-SIG_W-1];
  assign sticky = |norm[62-SIG_W-1:0];

  always_comb begin
    case (rm_hw_i)
      // 生成核 rnd_mode 顺序 = {0 RNE, 1 RTZ, 2 RUP, 3 RDN}（见 fp_rm_hw 注释）；
      // u2f 只处理 unsigned-64，结果恒为正 ⇒ RDN 截断、RUP 距 0 进位。
      2'd1:    inc = 1'b0;                                  // RTZ
      2'd3:    inc = 1'b0;                                  // RDN
      2'd2:    inc = guard | sticky;                        // RUP
      default: inc = guard && (sticky || mant[0]);          // RNE / RMM 近似
    endcase
  end

  // 多留 1 位进位：全 1 尾数 +1 时低位自然归零，只有指数需要 +1
  /* verilator lint_off UNUSEDSIGNAL */  // mant_r[SIG_W] 是恒 1 的隐藏位，不参与编码
  wire [SIG_W+1:0] mant_r = {1'b0, mant} + {{(SIG_W+1){1'b0}}, inc};
  wire             carry  = mant_r[SIG_W+1];
  wire [SIG_W:0]   mant_f = mant_r[SIG_W:0];
  /* verilator lint_on UNUSEDSIGNAL */
  assign biased = 12'd63 - {5'd0, lz} + 12'(BIAS) + {11'd0, carry};

  always_comb begin
    u2f_nx = guard | sticky;
    u2f_of = (biased >= 12'((1 << EXP_W) - 1));
    if (u2f_of) begin
      // 溢出：RNE/RUP 送 Inf，RTZ/RDN 送同号最大值（结果恒为正 ⇒ 正 max）
      u2f_z = (rm_hw_i == 2'd0 || rm_hw_i == 2'd2)
              ? {1'b0, {EXP_W{1'b1}}, {SIG_W{1'b0}}}
              : {1'b0, {(EXP_W-1){1'b1}}, 1'b0, {SIG_W{1'b1}}};
    end else begin
      u2f_z = {1'b0, biased[EXP_W-1:0], mant_f[SIG_W-1:0]};
    end
    u2f_z = u2f_z[ZW-1:0];
  end

  // ---- RMM（rm=4）：幅值精确舍入，tie 远离零 ----------------------------
  // inc = guard（丢弃部分 ≥ 半个 ulp 就进位；恰为半个 ulp 时 guard=1、rest=0，
  // 同样进位 ⇒ tie away）。整数→FP 不会产生次正规结果，只需正规/溢出两档。
  wire             rmm_inc    = guard;
  wire [SIG_W+1:0] rmm_mant_r = {1'b0, mant} + {{(SIG_W+1){1'b0}}, rmm_inc};
  /* verilator lint_off UNUSEDSIGNAL */  // 隐藏位不参与编码
  wire             rmm_carry  = rmm_mant_r[SIG_W+1];
  wire [SIG_W:0]   rmm_mant_f = rmm_mant_r[SIG_W:0];
  /* verilator lint_on UNUSEDSIGNAL */
  wire [11:0]      rmm_biased = 12'd63 - {5'd0, lz} + 12'(BIAS) + {11'd0, rmm_carry};
  wire             rmm_of     = (mag64 != '0) && (rmm_biased >= 12'((1 << EXP_W) - 1));
  wire             rmm_nx     = guard | sticky;
  logic [ZW-1:0]   rmm_z;

  always_comb begin
    if (mag64 == '0) rmm_z = '0;                                       // 0 → +0
    else if (rmm_of) rmm_z = {neg, {EXP_W{1'b1}}, {SIG_W{1'b0}}};      // 远离零 ⇒ ±Inf
    else             rmm_z = {neg, rmm_biased[EXP_W-1:0], rmm_mant_f[SIG_W-1:0]};
    rmm_z = rmm_z[ZW-1:0];
  end

  // ---- 选择与 status -----------------------------------------------------
  assign z_o  = rm_rmm_i ? {{(64-ZW){1'b0}}, rmm_z}
               : (uns_big ? {{(64-ZW){1'b0}}, u2f_z} : {{(64-ZW){1'b0}}, core_z_w});
  // u2f 只用于 unsigned-64 高半区，其结果恒为正 ⇒ 只需 NX/OF 两位。
  // 生成核对 int→FP 溢出的口径为 0x32（NX|OF|Inf 结果），这里保持对齐。
  assign st_o = rm_rmm_i ? (rmm_of ? 8'h32 : (rmm_nx ? 8'h20 : 8'h00))
               : (uns_big ? (u2f_of ? 8'h32 : (u2f_nx ? 8'h20 : 8'h00)) : core_st);

endmodule
