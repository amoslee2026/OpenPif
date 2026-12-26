// openpif_fp_f2f_lane.sv — 单组合的格式转换通道（fcvt.{s,d,h}.{s,d,h} 与 bf16 方向）
//
// 职责
//   用 ipgen 生成的 `Pif_fp_fp2fp_dr_<A>_<Z>_0` 完成一次**单次舍入**的
//   SRC→DST 转换，并补上生成核不做的部分：
//     - 16 bit（half / bf16，高 48 位）与 32 bit（single，高 32 位）源操作数的
//       NaN 装箱检查（填充区非全 1 ⇒ 读作该格式的规范 qNaN，不置 NV）；
//     - sNaN 输入的 NV 判定（生成核的 status[2] 对 qNaN 传播也置位，不能用）；
//     - NaN 结果统一规范 qNaN（由上层 `fp_box`/`fp_canon_nan` 落地）；
//     - **bf16 → fp32 不做成生成核**：该变换是精确的（同 bias，fp32 的次正规粒度
//       细 2^16），位型就是 `{a[15:0], 16'h0}`；生成核 `Pif_fp_fp2fp_dr_7_8_1_
//       23_8_1_0` 在 AS<ZS 且结果为次正规时把右移量算成负数（I-146），会把 bf16
//       次正规 flush 成 0，故 g_bf2s 走纯移位。
//
// 关键不变量
//   - `z_o` 是 DST 的**未装箱**位模式（H/BF 只在低 16 位有效）。
//   - 窄化（S→H、D→H、D→S、S→BF、D→BF）才有 OF/UF/NX；加宽是精确的，status
//     只会带 NaN/Inf/零/denormal 类标记，`fflags` 只取 NX/OF/UF 位，故加宽恒 0。
//   - 本 lane 不接通装箱（窄格式源未装箱）与 NV 的耦合：未装箱的 half/bf16/single 是
//     **规范 qNaN**，quiet，不置 NV（fpu_vector.md §3.4 / D-MAS-BE-23）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（格式转换 3–4 拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.4（Zfh 装箱与单一舍入）
// @spec-ref spec/design/mas_backend.md D-MAS-BE-23（FXCR.BP16 = bfloat16）
// @agent-caution 不得把 H↔S 拆成 H→D→S：那会二次舍入。每对格式必须用自己的
//   生成核配置（`rtl/gen/Pif_fp_fp2fp_dr/<h2s,s2h,...>/`）。

module openpif_fp_f2f_lane
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter fp_fmt_e SRC = FMT_S,
    parameter fp_fmt_e DST = FMT_D
) (
    input  logic [63:0] a_i,
    /* verilator lint_off UNUSEDSIGNAL */  // bf2s（纯移位）的实例不用 rnd_mode
    input  logic [1:0]  rm_hw_i,
    input  logic        rm_rmm_i,      // rm=RMM：真 tie-away（I-153）
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [15:0] canon_nan_i,   // 源格式（H）的规范 qNaN，仅未装箱时使用
    output logic [63:0] z_o,
    output logic [7:0]  st_o,
    output logic        nv_o
);

  localparam int SIG_W = fp_sig_w(SRC);
  localparam int EXP_W = fp_exp_w(SRC);
  localparam int AW    = fp_width(SRC);
  localparam int ZW    = fp_width(DST);

  logic [AW-1:0]     raw;
  logic [EXP_W-1:0]  e_s;
  logic [SIG_W-1:0]  f_s;
  logic              unboxed, is_nan, is_snan;
  logic [ZW-1:0]     z_core;   // 生成核/精确移位分支的输出（非 RMM）
  logic [7:0]        st_core;
  logic [ZW-1:0]     z_rmm;    // RMM 手工窄化舍入（I-153）
  logic [7:0]        st_rmm;
  logic [ZW-1:0]     z_w;
  logic [7:0]        st_w;

  assign raw     = a_i[AW-1:0];
  assign e_s     = raw[AW-2 -: EXP_W];
  assign f_s     = raw[SIG_W-1:0];
  assign unboxed = ((SRC == FMT_H) || (SRC == FMT_BF))
                   ? (a_i[63:16] != 48'hFFFF_FFFF_FFFF)
                   : (SRC == FMT_S) ? (a_i[63:32] != 32'hFFFF_FFFF)
                   : 1'b0;
  assign is_nan  = (e_s == {EXP_W{1'b1}}) && (f_s != '0);
  assign is_snan = is_nan && !f_s[SIG_W-1];
  logic is_inf;                     // RMM 路径要区分 Inf（RMM 分支里直接搬）
  assign is_inf  = (e_s == {EXP_W{1'b1}}) && (f_s == '0);

  // 未装箱的窄格式读作规范 qNaN：替换后再进核，NV 不置位
  logic [31:0]   canon_eff;
  logic [AW-1:0] a_eff;
  always_comb begin
    canon_eff = 32'(canon_nan_i);
    if (SRC == FMT_S) canon_eff = 32'h7FC0_0000;
  end
  assign a_eff = unboxed ? canon_eff[AW-1:0] : raw;

  generate
    if (SRC == FMT_H && DST == FMT_S) begin : g_h2s
      Pif_fp_fp2fp_dr_10_5_1_23_8_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else if (SRC == FMT_H && DST == FMT_D) begin : g_h2d
      Pif_fp_fp2fp_dr_10_5_1_52_11_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else if (SRC == FMT_S && DST == FMT_H) begin : g_s2h
      Pif_fp_fp2fp_dr_23_8_1_10_5_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else if (SRC == FMT_S && DST == FMT_D) begin : g_s2d
      Pif_fp_fp2fp_dr_23_8_1_52_11_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else if (SRC == FMT_D && DST == FMT_H) begin : g_d2h
      Pif_fp_fp2fp_dr_52_11_1_10_5_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else if (SRC == FMT_BF && DST == FMT_S) begin : g_bf2s
      /* verilator lint_off UNUSEDSIGNAL */  // 纯移位：精确变换，不用 rnd_mode
      // bf16 → fp32 是**精确**变换：同一 bias，指数域全包含，且 fp32 的次正规
      // 粒度细 2^16（bf16 次正规 k*2^-133 ⇒ fp32 的 frac=k<<16），所以位型就是
      // `{a, 16'h0}`，不需要生成核。
      // @agent-caution 不能用 `Pif_fp_fp2fp_dr_7_8_1_23_8_1_0`：生成模板在
      //   AS<ZS 且输出为次正规时把右移量算成负数（`sh=AS+1-ZS-ew`，bf2s 为 -9），
      //   被当无符号移位后把 bf16 次正规 flush 成 0（sim 14/200 mismatch，
      //   asm=0x0001..0x007F 全输出 0）。改成移位后该几何无生成核可用，属已知偏差。
      localparam logic [EXP_W-1:0] E_ALL = {EXP_W{1'b1}};
      logic eff_nan, eff_inf, eff_den, eff_zero;
      assign eff_nan  = (a_eff[AW-2 -: EXP_W] == E_ALL) && (a_eff[SIG_W-1:0] != '0);
      assign eff_inf  = (a_eff[AW-2 -: EXP_W] == E_ALL) && (a_eff[SIG_W-1:0] == '0);
      assign eff_den  = (a_eff[AW-2 -: EXP_W] == '0) && (a_eff[SIG_W-1:0] != '0);
      assign eff_zero = (a_eff == '0);
      assign z_core  = {a_eff, {(ZW-AW){1'b0}}};
      // 状态位序与生成核一致：[7] DZ、[6] invalid、[5] NX、[4] OF、[3] tiny、
      // [2] NaN、[1] Inf、[0] zero。加宽恒精确 ⇒ NX/OF/DZ 全 0。
      assign st_core = {1'b0, 1'b0, 1'b0, 1'b0, eff_den, eff_nan, eff_inf, eff_zero};
      /* verilator lint_on UNUSEDSIGNAL */
    end else if (SRC == FMT_BF && DST == FMT_D) begin : g_bf2d
      Pif_fp_fp2fp_dr_7_8_1_52_11_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else if (SRC == FMT_S && DST == FMT_BF) begin : g_s2bf
      Pif_fp_fp2fp_dr_23_8_1_7_8_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else if (SRC == FMT_D && DST == FMT_BF) begin : g_d2bf
      Pif_fp_fp2fp_dr_52_11_1_7_8_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end else begin : g_d2s
      Pif_fp_fp2fp_dr_52_11_1_23_8_1_0 u_cvt (
          .a(a_eff), .rnd_mode({1'b0, rm_hw_i}), .z(z_core), .status(st_core));
    end
  endgenerate

  // =====================================================================
  // RMM（rm=4）：窄化时按**源精确值**直接算 GRS 舍入（I-153）
  // =====================================================================
  // 生成核只有 2-bit rnd_mode（RNE/RTZ/RUP/RDN），没有 tie 观测点；但源是精确值，
  // 所以窄化的 RMM 可以自己算：|x| = m_src·2^(e_eff−SIG_W)，目标量化
  //   q = |x| / 2^(et−SZ)，et = max(e_eff, EMIN_Z)（结果次正规时钳到最小正规指数）
  //   丢弃位数 shf = SIG_W − SZ + max(0, EMIN_Z − e_eff)
  // RMM 判据：丢弃部分 ≥ 半个 ulp 就进位（恰为半个 ulp 也进 ⇒ tie 远离零），
  // 在无标度整数域上就是 `m_src ≥ 2^(shf−1)`（shf ≤ SIG_W+1 时才有意义）。
  // 加宽（SZ ≥ SIG_W）是精确变换，与 RMM 无关，直接取核结果。
  localparam int SZ     = fp_sig_w(DST);
  localparam int EZ     = fp_exp_w(DST);
  localparam int PZ     = SZ + 1;
  localparam int BZ     = (1 << (EZ - 1)) - 1;
  localparam int EMIN_Z = 1 - BZ;
  localparam int EMAX_Z = BZ;
  localparam int BW_S   = (1 << (EXP_W - 1)) - 1;
  localparam int EMIN_S = 1 - BW_S;

  /* verilator lint_off UNUSEDSIGNAL */  // 加宽/窄化配置下尾数只用低 PZ 位（格式相关）
  logic [63:0]       q64, disc64, thr64;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SIG_W:0]    m_src, m_n;     // 源尾数（含隐藏位）/ 规范化后的尾数
  logic [5:0]        mlz;
  logic              s_sign;
  assign m_src  = {e_s != '0, f_s};
  assign s_sign = raw[AW-1];

  // 先规范化源尾数（msb 提到 SIG_W 位）：次正规源也能用同一套指数/量化公式。
  // 前导零用 6 级二分（一次并行），替代 SIG_W+1 次串行扫描；m_src == 0 时保持
  // 旧语义（mlz = 0），与改写前逐位一致。
  logic [63:0] mlzw;
  logic [31:0] mw1;
  logic [15:0] mw2;
  logic [7:0]  mw3;
  logic [3:0]  mw4;
  logic [1:0]  mw5;
  always_comb begin
    mlzw = 64'(m_src);
    mlz  = 6'd0;
    if (|mlzw[63:32]) mw1 = mlzw[63:32];
    else begin mw1 = mlzw[31:0]; mlz = mlz + 6'd32; end
    if (|mw1[31:16]) mw2 = mw1[31:16];
    else begin mw2 = mw1[15:0];  mlz = mlz + 6'd16; end
    if (|mw2[15:8])  mw3 = mw2[15:8];
    else begin mw3 = mw2[7:0];   mlz = mlz + 6'd8;  end
    if (|mw3[7:4])   mw4 = mw3[7:4];
    else begin mw4 = mw3[3:0];   mlz = mlz + 6'd4;  end
    if (|mw4[3:2])   mw5 = mw4[3:2];
    else begin mw5 = mw4[1:0];   mlz = mlz + 6'd2;  end
    if (mw5[1]) ;
    else if (mw5[0]) mlz = mlz + 6'd1;
    else mlz = mlz + 6'd2;
    // 64 位窗口的高位填充要扣掉：mlz = lzc64 - (63 - SIG_W)
    mlz = mlz - 6'(63 - SIG_W);
    if (m_src == '0) mlz = 6'd0;
  end
  assign m_n = m_src << mlz;

  logic [15:0]        e_eff_u;
  logic signed [15:0] e_n, et;
  logic signed [15:0] sh_s;      // 量化右移量（可负 = 左移）
  logic               rmm_up, rmm_nx, rmm_of, rmm_tiny, rmm_zero;
  logic [PZ-1:0]      qf;
  logic [15:0]        et_f;

  always_comb begin
    // value = m_n·2^(e_n − SIG_W)，m_n ∈ [2^SIG_W, 2^(SIG_W+1))（m_src=0 时另行处理）
    e_eff_u = (e_s == '0) ? 16'(EMIN_S)
                          : 16'($signed({{(16-EXP_W){1'b0}}, e_s}) - 16'((1 << (EXP_W-1)) - 1));
    e_n     = $signed(e_eff_u) - $signed(16'(mlz));
    et      = (e_n < $signed(16'(EMIN_Z))) ? $signed(16'(EMIN_Z)) : e_n;
    // 量化：q = |x| / 2^(et−SZ) = m_n / 2^shift，shift 可正（丢弃）可负（左移）。
    // et = max(e_n, EMIN_Z) ⇒ shift = (SIG_W − SZ) + (et − e_n) ≥ SIG_W − SZ。
    sh_s    = $signed(16'(SIG_W)) - $signed(16'(SZ)) + $signed(et) - $signed(e_n);
    q64     = 64'd0;
    thr64   = 64'd0;
    disc64  = 64'd0;
    rmm_up  = 1'b0;
    rmm_nx  = 1'b0;
    rmm_zero = (m_src == '0);
    if (sh_s <= 0) begin
      q64 = 64'(m_n) << 12'(-sh_s);                // 左移：精确（加宽/同宽）
    end else if (sh_s > $signed(16'(63))) begin
      // 右移量超出位宽：全部有效位都被丢弃（远小于半个目标 ulp）⇒ 结果 0 + NX
      q64    = 64'd0;
      disc64 = 64'(m_n);
      rmm_nx = (m_n != '0);
    end else begin
      q64    = 64'(m_n) >> sh_s[5:0];
      disc64 = 64'(m_n) & ((64'd1 << sh_s[5:0]) - 64'd1);
      rmm_nx = (disc64 != 64'd0);
      if (sh_s <= $signed(16'(SIG_W + 1))) begin
        thr64  = 64'd1 << (sh_s[5:0] - 6'd1);
        rmm_up = (disc64 >= thr64);                 // 丢弃部分 ≥ 半个 ulp（tie 也进）
      end
    end
  end

  // 进位 / 溢出 / 编码
  always_comb begin
    logic [PZ:0] qr;
    qr       = (PZ+1)'(q64) + (PZ+1)'(rmm_up);
    qf       = qr[PZ-1:0];
    et_f     = et;
    rmm_of   = 1'b0;
    if (qr[PZ]) begin                              // 尾数进位 ⇒ 指数 +1
      qf   = qr[PZ:1];
      et_f = et + 16'd1;
    end
    if (e_n > $signed(16'(EMAX_Z))) begin
      rmm_of = 1'b1;                               // 源本身就超目标范围
    end else if ($signed(et_f) > $signed(16'(EMAX_Z))) begin
      rmm_of = 1'b1;                               // 舍入进位到 Inf
    end
    // 结果次正规：值本身低于目标最小正规（e_n < EMIN_Z）。舍入后 qf 达到 2^SZ 时
    // 变成最小正规数（指数域 1、尾数 0），下面按指数域单独处理。
    rmm_tiny = (!rmm_of) && (e_n < $signed(16'(EMIN_Z)));
  end

  always_comb begin
    z_rmm  = '0;
    st_rmm = '0;
    if (is_nan | unboxed) begin
      st_rmm[2] = 1'b1;                            // 交给上层写该格式规范 qNaN
    end else if (rmm_zero) begin
      z_rmm = {s_sign, {(EZ+SZ){1'b0}}};           // ±0（源是精确零，无标志）
    end else if (is_inf) begin
      z_rmm     = {s_sign, {EZ{1'b1}}, {SZ{1'b0}}};
      st_rmm[1] = 1'b1;
    end else if (rmm_of) begin
      z_rmm     = {s_sign, {EZ{1'b1}}, {SZ{1'b0}}};  // RMM 远离零 ⇒ ±Inf
      st_rmm[4] = 1'b1;                              // OF
      st_rmm[5] = 1'b1;                              // NX
    end else if (rmm_tiny) begin
      st_rmm[3] = 1'b1;                              // tiny（UF = 本位 & NX）
      st_rmm[5] = rmm_nx;
      if (qf[SZ]) z_rmm = {s_sign, {EZ{1'b0}}, 1'b1, {(SZ-1){1'b0}}};  // 最小正规
      else        z_rmm = {s_sign, {EZ{1'b0}}, qf[SZ-1:0]};
    end else begin
      z_rmm     = {s_sign, (et_f[EZ-1:0] + EZ'(BZ)), qf[SZ-1:0]};
      st_rmm[5] = rmm_nx;
    end
  end

  assign z_w  = rm_rmm_i ? z_rmm  : z_core;
  assign st_w = rm_rmm_i ? st_rmm : st_core;
  assign z_o  = {{(64-ZW){1'b0}}, z_w};
  assign st_o = st_w;
  assign nv_o = is_snan && !unboxed;

endmodule
