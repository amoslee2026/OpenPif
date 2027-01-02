// openpif_fp_unpack.sv — 单格式（H/BF16/S/D 之一）操作数解包与分类
//
// 职责
//   把 64-bit FPR 内容按 `FMT` 解成 sign/exp/含隐藏位的尾数，并给出 IEEE 分类
//   （NaN/Inf/零/subnormal；sNaN 单独标记）与 `fclass` 的 10-bit 编码。
//   同时实现窄格式的装箱检查：16 bit（half / bfloat16）操作数高 48 位不是全 1、
//   32 bit（single）操作数高 32 位不是全 1 时，按该格式的规范 qNaN 处理
//   （RISC-V F §11.3 / fpu_vector.md §3.4「装箱规则」），`unboxed_o` 供上层选用（不置 NV）。
//
// 关键不变量
//   - `mant_o` **含隐藏位**（H 11 / S 24 / D 53 位，高位补零到 53）；
//     subnormal 的隐藏位为 0，`exp_o` 为 0（不做偏置换算，调用者按需减 BIAS）。
//   - 只有 `isnan_o`/`issnan_o` 会因为窄格式未装箱而由「任意位模式」变成「规范
//     qNaN」；其余字段在该情形下全部为 qNaN 的编码。
//   - 纯组合，无时钟、无复位。
//
// @spec-ref spec/design/microarch/fpu_vector.md §2.1（`openpif_fp_unpack`）
// @spec-ref spec/design/microarch/fpu_vector.md §3.4（Zfh 装箱）
// @agent-caution `fclass_o` 的位序是 RISC-V 定义的 10 类，禁止按「符号/数值」
//   直觉重排；`exp_o` 保留原始偏置编码，避免与 `fp_exp_w()` 的位宽混淆。

module openpif_fp_unpack
  import openpif_fpu_pkg::*;
#(
    parameter fp_fmt_e FMT = FMT_S
) (
    input  logic [63:0] data_i,
    output logic        sign_o,
    output logic [10:0] exp_o,
    output logic [52:0] mant_o,
    output logic        isnan_o,
    output logic        issnan_o,
    output logic        isinf_o,
    output logic        iszero_o,
    output logic        isden_o,      // subnormal（exp==0 且 mant!=0）
    output logic        unboxed_o,    // H/BF：高 48 位非全 1；S：高 32 位非全 1（按规范 qNaN 处理）
    output logic [63:0] data_o,       // 规范化后的原始位（未装箱窄格式已被替换为 qNaN）
    output logic [9:0]  fclass_o
);

  localparam int SIG_W = fp_sig_w(FMT);   // 不含隐藏位
  localparam int EXP_W = fp_exp_w(FMT);
  localparam int W     = fp_width(FMT);

  logic [63:0] raw;
  logic [EXP_W-1:0] exp_f;
  logic [SIG_W-1:0] frac_f;
  logic             exp_all, exp_zero, frac_zero, hidden;

  // 16 bit 的两种解释各有自己的规范 qNaN：half = 0x7E00（Zfh §3.1）、
  // bfloat16 = 0x7FC0（= fp32 规范 qNaN 的高 16 位，D-MAS-BE-23）。装箱规则相同
  // （高 48 位全 1 才算装箱），所以未装箱替换只差这个常数。
  localparam logic [15:0] CANON16 = (FMT == FMT_BF) ? 16'h7FC0 : 16'h7E00;
  localparam logic [31:0] CANON32 = 32'h7FC0_0000;   // single 规范 qNaN

  always_comb begin
    // H/BF：高 48 位非全 1 ⇒ 未装箱 ⇒ 等价读取规范 qNaN
    // S：高 32 位非全 1 ⇒ 未装箱 ⇒ 等价读取规范 qNaN（D 无填充区，原样）
    unboxed_o = 1'b0;
    if ((FMT == FMT_H) || (FMT == FMT_BF)) begin
      unboxed_o = (data_i[63:16] != 48'hFFFF_FFFF_FFFF);
      raw       = unboxed_o ? {48'h0000_0000_0000, CANON16} : data_i;
    end else if (FMT == FMT_S) begin
      unboxed_o = (data_i[63:32] != 32'hFFFF_FFFF);
      raw       = unboxed_o ? {32'h0000_0000, CANON32} : data_i;
    end else begin
      raw = data_i;
    end
  end

  assign data_o    = raw;
  assign sign_o    = raw[W-1];
  assign exp_f     = raw[W-2 -: EXP_W];
  assign frac_f    = raw[SIG_W-1:0];
  assign exp_all   = (exp_f == {EXP_W{1'b1}});
  assign exp_zero  = (exp_f == {EXP_W{1'b0}});
  assign frac_zero = (frac_f == {SIG_W{1'b0}});

  assign isnan_o  = exp_all && !frac_zero;
  assign issnan_o = isnan_o && !frac_f[SIG_W-1];
  assign isinf_o  = exp_all && frac_zero;
  assign iszero_o = exp_zero && frac_zero;
  assign isden_o  = exp_zero && !frac_zero;

  assign hidden = !exp_zero;

  always_comb begin
    exp_o  = 11'(exp_f);
    mant_o = '0;
    mant_o[SIG_W] = hidden;
    mant_o[SIG_W-1:0] = frac_f;
  end

  // RISC-V fclass 位序：0 -Inf, 1 -norm, 2 -sub, 3 -0, 4 +0, 5 +sub, 6 +norm,
  // 7 +Inf, 8 sNaN, 9 qNaN。
  always_comb begin
    fclass_o = '0;
    if (isnan_o) begin
      fclass_o[issnan_o ? 8 : 9] = 1'b1;
    end else if (isinf_o) begin
      fclass_o[sign_o ? 0 : 7] = 1'b1;
    end else if (iszero_o) begin
      fclass_o[sign_o ? 3 : 4] = 1'b1;
    end else if (isden_o) begin
      fclass_o[sign_o ? 2 : 5] = 1'b1;
    end else begin
      fclass_o[sign_o ? 1 : 6] = 1'b1;
    end
  end

endmodule
