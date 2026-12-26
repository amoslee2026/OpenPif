// openpif_fp_f2i_lane.sv — 浮点 → 整数通道（fcvt.{w,wu,l,lu}.{h,s,d}）
//   （FXCR.BP16=1 时 `.h` 源按 bfloat16 解释：SRC=FMT_BF，指数域 8）
//
// 职责
//   用 ipgen 生成的 `Pif_fp_fp2fxp_dr_<SIG>_<EXP>_1_64_0`（INT_WIDTH=64、
//   FRAC_WIDTH=0、带 4 种舍入、饱和到 64-bit 有符号）完成主路径；目标为 32-bit
//   （W/WU）或 **无符号 64-bit**（LU）时，由本层做范围裁决与饱和：
//     - W/WU 在 64-bit 结果上二次收敛到 32-bit 值域（饱和 + NV）；
//     - LU 的 [2^63, 2^64) 区间生成核放不下（ISIGN=1 只到 2^63-1），
//       由 `big_z` 用尾数移位精确构造（该区间内 x 必为整数，无需舍入）。
//
// 关键不变量
//   - NV 的判据是「舍入后的值不能用目标整型表示」：NaN/±Inf、正溢出、负值进
//     无符号目标。**不**采用生成核的 status 位序做唯一依据（核的 status[6] 同时
//     表示 NaN/Inf/溢出），类判定在本层独立完成。
//   - NX 直接取生成核的 status[5]（核按 `rnd_mode` 在整数边界舍入）。
//   - NaN 的目标值：有符号 → 最大值，无符号 → 全 1；±Inf/溢出按符号取极值。
//   - 未装箱的窄格式源（half / bf16 高 48 位、single 高 32 位非全 1）按该格式
//     规范 qNaN 处理（NaN 路径，NV 置位）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FP→int「3+1」拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（FP→int 饱和 + NV）
// @agent-caution 32-bit 目标不能只用生成核的 64-bit 饱和：FCVT.W.S 的值域是
//   int32，必须先按 64-bit 精确值再收敛，否则 2^33 这类值会被静默截断。

module openpif_fp_f2i_lane
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter fp_fmt_e SRC = FMT_S
) (
    input  logic [63:0] a_i,
    input  logic        int_signed_i,
    input  logic [UOP_FP_INT_W_W-1:0] int_w_i,      // 0 = W(32), 1 = L(64)
    input  logic [1:0]  rm_hw_i,
    input  logic        rm_rmm_i,      // rm=RMM：真 tie-away（I-153）
    output logic [63:0] z_o,
    output logic [7:0]  st_o,
    output logic        nv_o
);

  localparam int SIG_W = fp_sig_w(SRC);
  localparam int EXP_W = fp_exp_w(SRC);
  localparam int AW    = fp_width(SRC);
  localparam int BIAS  = (1 << (EXP_W - 1)) - 1;

  // ---- 源类判定 ----------------------------------------------------------
  logic [AW-1:0]    raw;
  logic [EXP_W-1:0] e_s;
  logic [SIG_W-1:0] f_s;
  logic             unboxed, is_nan, is_inf, sign;
  logic signed [15:0] e_unb;

  assign raw     = a_i[AW-1:0];
  assign sign    = raw[AW-1];
  assign e_s     = raw[AW-2 -: EXP_W];
  assign f_s     = raw[SIG_W-1:0];
  assign unboxed = ((SRC == FMT_H) || (SRC == FMT_BF))
                   ? (a_i[63:16] != 48'hFFFF_FFFF_FFFF)
                   : (SRC == FMT_S) ? (a_i[63:32] != 32'hFFFF_FFFF)
                   : 1'b0;
  assign is_nan  = (e_s == {EXP_W{1'b1}}) && (f_s != '0);
  assign is_inf  = (e_s == {EXP_W{1'b1}}) && (f_s == '0);
  // 未装箱的窄格式操作数按该格式规范 qNaN 读（`a_eff` 已替换）⇒ 类判定也必须把
  // 它算作 NaN：`is_nan` 是从**低 16 位原始位型**算的（未装箱时那 16 位可能是普通
  // 数），不复用会让 `fcvt.w.h`/`bf16` 的未装箱源漏掉 NV（official ISA_FP 用
  // `fcvt.l.h(0x0000_FFFF_FFFF_300D)` + `FPUEXCHK 0x30` 抓到这里）。
  logic is_nan_eff;
  assign is_nan_eff = is_nan | unboxed;
  assign e_unb   = $signed({{(16-EXP_W){1'b0}}, e_s}) - 16'(BIAS);

  // DC 不支持对函数返回值做位选（f(...)[AW-1:0]）：先接住 64 bit 结果再切片
  /* verilator lint_off UNUSEDSIGNAL */  // 高位在切片处丢弃，是 DC 兼容写法的副作用
  logic [63:0] canon_nan;
  assign canon_nan = fp_canon_nan(SRC);
  /* verilator lint_on UNUSEDSIGNAL */

  logic [AW-1:0] a_eff;
  assign a_eff = unboxed ? canon_nan[AW-1:0] : raw;

  logic [63:0] core_z;
  logic [7:0]  core_st;
  // 生成核 rnd_mode 3-bit（A-227 后统一为 {rm_rmm, rm_hw}，本层只用低 2 位
  // {RNE,RTZ,RUP,RDN}，最高位恒 0）：RMM 用 **RTZ** 拿向零截断值，
  // 再由本层按位型算出的「小数 ≥ 0.5」向远离零进 1 ulp（tie 也进 ⇒ tie-away）。
  logic [2:0]  core_rm;
  assign core_rm = rm_rmm_i ? 3'd1 : {1'b0, rm_hw_i};

  generate
    if (SRC == FMT_H) begin : g_h
      Pif_fp_fp2fxp_dr_10_5_1_64_0 u_f2i (
          .a(a_eff), .rnd_mode(core_rm), .z(core_z), .status(core_st));
    end else if (SRC == FMT_S) begin : g_s
      Pif_fp_fp2fxp_dr_23_8_1_64_0 u_f2i (
          .a(a_eff), .rnd_mode(core_rm), .z(core_z), .status(core_st));
    end else if (SRC == FMT_BF) begin : g_bf
      Pif_fp_fp2fxp_dr_7_8_1_64_0 u_f2i (
          .a(a_eff), .rnd_mode(core_rm), .z(core_z), .status(core_st));
    end else begin : g_d
      Pif_fp_fp2fxp_dr_52_11_1_64_0 u_f2i (
          .a(a_eff), .rnd_mode(core_rm), .z(core_z), .status(core_st));
    end
  endgenerate

  // ---- 无符号 64-bit 的 [2^63, 2^64) 精确构造 ----------------------------
  // e_unb == 63 ⇒ x ∈ [2^63, 2^64)：尾数左移 (63-SIG_W) 位即精确整数
  wire uns_l   = !int_signed_i && (int_w_i == 2'd1);
  wire uns_big = uns_l && !sign && (e_unb == 16'sd63) && !is_nan_eff && !is_inf;
  wire [63:0] big_z = {1'b1, f_s, {(63-SIG_W){1'b0}}};

  // ---- 目标极值 ----------------------------------------------------------
  logic [63:0] vmax, vmin;
  always_comb begin
    if (int_w_i == 2'd0) begin
      vmax = int_signed_i ? 64'h0000_0000_7FFF_FFFF : 64'h0000_0000_FFFF_FFFF;
      vmin = int_signed_i ? 64'hFFFF_FFFF_8000_0000 : 64'h0000_0000_0000_0000;
    end else begin
      vmax = int_signed_i ? 64'h7FFF_FFFF_FFFF_FFFF : 64'hFFFF_FFFF_FFFF_FFFF;
      vmin = int_signed_i ? 64'h8000_0000_0000_0000 : 64'h0000_0000_0000_0000;
    end
  end

  // ---- RMM（rm=4）的整数修正：tie 远离零 -------------------------------
  // 精确值 |x| = m·2^-shf（m 含隐藏位；次正规隐藏位为 0）；小数 ≥ 0.5 ⇔ m ≥ 2^(shf-1)。
  //   shf ≤ 0        ⇒ x 已是整数，无小数（不进位）
  //   shf = SIG_W+1  ⇒ x ∈ [0.5,1)：m ≥ 2^SIG_W ⇔ frac≠0 或恰为 0.5（tie 也要进）✓
  //   shf > SIG_W+1  ⇒ |x| < 0.5 ⇒ 截断即 0，不进位
  logic [SIG_W:0] m_sig;
  logic [63:0]    disc_i;
  logic [11:0]    shf;
  logic           inc_away;
  assign m_sig = {e_s != '0, f_s};
  always_comb begin
    shf      = 12'd0;
    inc_away = 1'b0;
    disc_i   = 64'd0;
    if (e_unb < 16'(SIG_W)) begin
      shf = 12'(16'(SIG_W) - e_unb);              // 1 .. SIG_W+BIAS
      if (shf <= 12'(SIG_W + 1)) begin
        disc_i   = 64'(m_sig) & ((64'd1 << shf) - 64'd1);   // 丢弃的低位
        inc_away = (disc_i >= (64'd1 << (shf - 12'd1)));    // ≥ 半个 ulp（tie 也进）
      end
    end
  end
  // 送进范围裁决/写回的值：RMM 时 = 向零截断值再向远离零进 1（负数用补码减 1）。
  // 核已饱和（status[6]=invalid）时不修正：那一侧的值域裁决本来就由饱和接管。
  logic [63:0] z_rt;
  always_comb begin
    z_rt = core_z;
    if (rm_rmm_i && inc_away && !core_st[6])
      z_rt = sign ? (core_z - 64'd1) : (core_z + 64'd1);
  end

  // ---- 结果与 NV ---------------------------------------------------------
  // 值域外的饱和**只报 NV**（NX 与 NV 互斥：饱和不是舍入；softfloat 同口径）。
  logic [63:0] z_pre;
  logic [31:0] z32;
  always_comb begin
    z_pre    = z_rt;
    z32      = '0;
    nv_o   = core_st[6];

    if (is_nan_eff) begin
      // NaN（含**未装箱**的 16 bit 源，按规范 qNaN 读）→ 目标最大正值 + NV
      z_pre  = vmax;
      nv_o = 1'b1;
    end else if (is_inf) begin
      // ±Inf → 按符号取极值（无符号目标的 vmin 就是 0）
      z_pre  = sign ? vmin : vmax;
      nv_o = 1'b1;
    end else if (uns_big) begin
      z_pre  = big_z;
      nv_o = 1'b0;
    end else if (int_w_i == 2'd0) begin
      // 32-bit 目标：在 64-bit 精确值上收敛到 int32/uint32，再按 RV64 的 W-form 规则
      // **符号扩展**到 64 位（`fcvt.wu` 也一样：饱和值 0xFFFF_FFFF → 全 1；
      // official ISA_FP 用 `fcvt.wu.h(sNaN)` 比 `li x11,-1` 抓到这里）。
      z32 = z_rt[31:0];
      if (int_signed_i) begin
        if ($signed(z_rt) > $signed(vmax)) begin
          z32 = 32'h7FFF_FFFF; nv_o = 1'b1;
        end else if ($signed(z_rt) < $signed(vmin)) begin
          z32 = 32'h8000_0000; nv_o = 1'b1;
        end
      end else begin
        if ($signed(z_rt) < 0) begin
          z32 = 32'h0000_0000; nv_o = 1'b1;
        end else if ($signed(z_rt) > $signed(vmax)) begin
          z32 = 32'hFFFF_FFFF; nv_o = 1'b1;
        end
      end
      z_pre = {{32{z32[31]}}, z32};
    end else if (!int_signed_i) begin
      // 无符号 64-bit：负值 → 0（含 NV），正溢出 → 全 1
      if ($signed(z_rt) < 0) begin
        z_pre = 64'h0; nv_o = 1'b1;
      end else if (z_rt == 64'h7FFF_FFFF_FFFF_FFFF) begin
        z_pre = vmax; nv_o = 1'b1;
      end
    end else if (int_w_i == 2'd1) begin
      // 有符号 64-bit：唯一可能越界的是 RMM 在 2^63-0.5 处向远离零进位（补码回绕
      // 到 0x8000…）。真正的 2^63 输入由核饱和（status[6]=invalid）处理，不会走到这。
      if (!sign && (z_rt == 64'h8000_0000_0000_0000)) begin
        z_pre = vmax; nv_o = 1'b1;
      end
    end
  end

  // RV64 的 W-form 规则：32-bit 目标的结果（含 NaN/Inf/饱和值）统一按 bit31
  // **符号扩展**到 64 位（`fcvt.wu` 也一样：0xFFFF_FFFF → 全 1）
  assign z_o = (int_w_i == 2'd0) ? {{32{z_pre[31]}}, z_pre[31:0]} : z_pre;

  // FP→int 的异常只有 NV / NX（RISC-V F §11.6 / softfloat：转整数不置 UF/OF/DZ），
  // 且**两者互斥**：值域外（含 NaN/±Inf）只置 NV，不再置 NX —— 饱和不是「舍入」，
  // 厂商 official ISA_FP 用 `fcvt.lu.h(-1.0)` + `FPUEXCHK 0x30` 抓到这里（多出 NX）。
  //   ① NaN/±Inf/值域外饱和：`nv_o=1` ⇒ 状态清零（NV 走 `nv_o` 旁带进 fflags）；
  //   ② 其余：只保留生成核的 NX（status[5]）；status[3] 是「次正规输入」类标记，
  //      上层按 `UF = status[3] & status[5]` 会误报下溢，一并清掉；
  //   ③ `uns_big` 是精确整数构造，核的饱和/不精确标记不适用。
  assign st_o = (nv_o || uns_big) ? 8'h00 : (core_st & 8'h20);

endmodule
