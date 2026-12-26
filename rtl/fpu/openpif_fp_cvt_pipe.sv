// openpif_fp_cvt_pipe.sv — 转换通路（I2F / FF / F2I），2 GHz 重构
//
// 职责
//   FCVT 全族的**全流水**执行单元（每拍可接收一条）。原实现把 18 条生成核
//   （6 个 fp2fp + 4 个 fxp2fp + 4 个 fp2fxp + 4 个 bf16 方向）**并联在单拍**里
//   ⇒ 块级 flat 实测 45 级 / 0.6915 ns（0.5 ns 档 boss，见
//   `spec/design/fpu_structure_ref.md §3`）。本实现改成三条短路径：
//
//     I2F / FF ：accept 拍出「定帧 + 基指数」→ 共用 `openpif_fp_nr_pipe` 5 级
//                （前导零×2 → 桶形 → 次正规 → 舍入 → 装箱）
//     F2I      ：accept 拍出移位量 → E2 移位（带 guard/sticky）→ E3 舍入+饱和+
//                W-form 符号扩展 → 3 级 pass → 输出
//
//   三条路径**统一 accept 后第 5 拍写回**（单发射口 ⇒ 同拍最多一条），因此
//   不需要额外的写口互斥逻辑；`wb_early_o` 只承载 I2F，`wb_late_o` 承载 FF 与 F2I。
//
// 关键不变量（与 `verification/tb/unit/fpu/fp_ref.py` 的判据逐条对应）
//   - **I2F / FF 复用同一份舍入实现**（`nr_pipe`）：`frame` = 源有效数（I2F 是
//     整数幅值），`erb` = 「源实指数 + 目的 bias + 127」⇒ 只有一次舍入。
//   - **F2I 的 NV/NX 互斥**：值域外（含 NaN/±Inf）只置 NV（饱和不是舍入）；
//     只有值域内被舍掉小数才置 NX。
//   - **W-form**：32 bit 目的的结果符号扩展到 64 位（含饱和值 0xFFFF_FFFF → 全 1）。
//   - H/BF/S 的未装箱输入按该格式规范 qNaN 处理（`_unbox_src` 口径）。
//   - `flush_i` 逐级按 tag 清 valid。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（转换延迟）/§3.3（fflags、饱和）
// @spec-ref spec/design/microarch/fpu_vector.md §3.4（Zfh 单一舍入）
// @spec-ref spec/design/fpu_structure_ref.md（R-01：与 MUL/FMA 共用规格化/舍入流水）
// @agent-caution 不能把 FF 做成「先转 S 再转 D」两跳：二次舍入（Zfh §3.4）。
// @agent-caution 声明必须写在首个使用点之前：DC 的 SV parser 不接受模块级前向
//   引用（VER-956，I-235）。

/* verilator lint_off UNUSEDSIGNAL */  // `fp_stage_t` 是各族共用载体：本族只取子集
module openpif_fp_cvt_pipe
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
/* verilator lint_on UNUSEDSIGNAL */

  // =======================================================================
  // 路径分类
  // =======================================================================
  logic is_i2f, is_f2i;
  logic accept, kill_in;

  always_comb begin
    is_i2f = (req_i.op == FP_CVT_I2F);
    is_f2i = (req_i.op == FP_CVT_F2I);
  end
  assign accept = req_valid_i;

  always_comb begin
    kill_in = flush_i && fp_tag_younger(req_i.rob_tag, flush_tag_i);
  end

  // =======================================================================
  // 源格式常量（FF / F2I）
  // =======================================================================
  logic [6:0]  s_sb;
  logic [10:0] s_bias;
  logic [63:0] s_signbit, s_fracmask, s_emask;

  always_comb begin
    case (req_i.fmt)
      FMT_H:  begin s_sb = 7'd10; s_bias = 11'd15;
                  s_signbit = 64'h0000_0000_0000_8000;
                  s_fracmask = 64'h0000_0000_0000_03FF;
                  s_emask = 64'h0000_0000_0000_7C00; end
      FMT_BF: begin s_sb = 7'd7;  s_bias = 11'd127;
                  s_signbit = 64'h0000_0000_0000_8000;
                  s_fracmask = 64'h0000_0000_0000_007F;
                  s_emask = 64'h0000_0000_0000_7F80; end
      FMT_S:  begin s_sb = 7'd23; s_bias = 11'd127;
                  s_signbit = 64'h0000_0000_8000_0000;
                  s_fracmask = 64'h0000_0000_007F_FFFF;
                  s_emask = 64'h0000_0000_7F80_0000; end
      default:begin s_sb = 7'd52; s_bias = 11'd1023;
                  s_signbit = 64'h8000_0000_0000_0000;
                  s_fracmask = 64'h000F_FFFF_FFFF_FFFF;
                  s_emask = 64'h7FF0_0000_0000_0000; end
    endcase
  end

  // =======================================================================
  // 目的格式常量（I2F / FF）
  // =======================================================================
  logic [10:0] d_bias;
  logic [63:0] d_signbit, d_emask;

  always_comb begin
    case (req_i.dst_fmt)
      FMT_H:  begin d_bias = 11'd15;
                  d_signbit = 64'h0000_0000_0000_8000;
                  d_emask = 64'h0000_0000_0000_7C00; end
      FMT_BF: begin d_bias = 11'd127;
                  d_signbit = 64'h0000_0000_0000_8000;
                  d_emask = 64'h0000_0000_0000_7F80; end
      FMT_S:  begin d_bias = 11'd127;
                  d_signbit = 64'h0000_0000_8000_0000;
                  d_emask = 64'h0000_0000_7F80_0000; end
      default:begin d_bias = 11'd1023;
                  d_signbit = 64'h8000_0000_0000_0000;
                  d_emask = 64'h7FF0_0000_0000_0000; end
    endcase
  end

  // =======================================================================
  // 源操作数解包（FF / F2I 共用）
  //   窄格式未装箱 ⇒ 该格式规范 qNaN；次正规/零用 exp=1、无隐藏位（与参考同口径）
  // =======================================================================
  logic [63:0] sun_n;

  always_comb begin
    sun_n = req_i.src1;
    case (req_i.fmt)
      FMT_H: begin
        if (req_i.src1[63:16] != 48'hFFFF_FFFF_FFFF) sun_n = {48'h0, 16'h7E00};
        else                                        sun_n = {48'h0, req_i.src1[15:0]};
      end
      FMT_BF: begin
        if (req_i.src1[63:16] != 48'hFFFF_FFFF_FFFF) sun_n = {48'h0, 16'h7FC0};
        else                                        sun_n = {48'h0, req_i.src1[15:0]};
      end
      FMT_S: begin
        if (req_i.src1[63:32] != 32'hFFFF_FFFF) sun_n = {32'h0, 32'h7FC0_0000};
        else                                    sun_n = {32'h0, req_i.src1[31:0]};
      end
      default: ;
    endcase
  end

  logic        s_sign, s_nan, s_snan, s_inf, s_zero;
  logic [10:0] s_exp_e;
  logic [52:0] s_sig;

  always_comb begin
    s_sign  = |(sun_n & s_signbit);
    s_inf   = ((sun_n & s_emask) == s_emask) && ((sun_n & s_fracmask) == 64'd0);
    s_nan   = ((sun_n & s_emask) == s_emask) && ((sun_n & s_fracmask) != 64'd0);
    s_zero  = ((sun_n & s_emask) == 64'd0)    && ((sun_n & s_fracmask) == 64'd0);
    s_snan  = s_nan && !(|(sun_n & (s_fracmask & ~(s_fracmask >> 1))));
    s_exp_e = (|(sun_n & s_emask)) ? 11'((sun_n & s_emask) >> s_sb) : 11'd1;
    s_sig   = 53'((((sun_n & s_emask) != 64'd0) ? (64'd1 << s_sb) : 64'd0) |
                  (sun_n & s_fracmask));
  end

  // =======================================================================
  // I2F：整数 → 符号 + 幅值
  // =======================================================================
  logic [127:0] i_mag;
  logic         i_sign;

  always_comb begin
    if (req_i.int_w == 2'd0) begin                     // W：32 bit
      if (req_i.int_signed && req_i.src1[31]) begin
        i_sign = 1'b1;
        i_mag  = {96'd0, (32'd0 - req_i.src1[31:0])};   // 32 bit 内取补（不能升到 128 位再取补）
      end else begin
        i_sign = 1'b0;
        i_mag  = {96'd0, req_i.src1[31:0]};
      end
    end else begin                                     // L：64 bit
      if (req_i.int_signed && req_i.src1[63]) begin
        i_sign = 1'b1;
        i_mag  = {64'd0, (64'd0 - req_i.src1)};          // 64 bit 内取补
      end else begin
        i_sign = 1'b0;
        i_mag  = {64'd0, req_i.src1};
      end
    end
  end

  // =======================================================================
  // 路径 A（I2F / FF）：定帧 + 基指数 + 特殊值 → nr_pipe
  // =======================================================================
  logic [127:0]       pa_frame;
  logic signed [14:0] pa_erb;
  logic               pa_sign, pa_nv;
  logic [1:0]         pa_sp;
  logic [63:0]        pa_spval;

  always_comb begin
    pa_frame = 128'd0;
    pa_erb   = 15'sd0;
    pa_sign  = 1'b0;
    pa_nv    = 1'b0;
    pa_sp    = 2'd0;
    pa_spval = 64'd0;

    if (is_i2f) begin
      pa_frame = i_mag;
      pa_erb   = $signed({4'd0, d_bias}) + 15'sd127;
      pa_sign  = i_sign;
      if (i_mag == 128'd0) pa_sp = 2'd3;               // +0
    end else begin                                     // FF
      pa_frame = 128'(s_sig);
      pa_erb   = ($signed({4'd0, s_exp_e}) - $signed({4'd0, s_bias}) -
                  $signed({8'd0, s_sb})) + $signed({4'd0, d_bias}) + 15'sd127;
      pa_sign  = s_sign;
      if (s_nan) begin
        pa_sp = 2'd1;                                  // NaN（装箱用目的格式 canon）
        pa_nv = s_snan;
      end else if (s_inf) begin
        pa_sp    = 2'd2;
        pa_spval = d_emask | (s_sign ? d_signbit : 64'd0);
      end else if (s_zero) begin
        pa_sp    = 2'd3;
        pa_spval = s_sign ? d_signbit : 64'd0;
      end
    end
  end

  logic   pa_tag_o;
  /* verilator lint_off UNUSEDSIGNAL */  // fp_wb_t 是共用载体，is_int 位在本族不用
  fp_wb_t pa_wb;
  /* verilator lint_on UNUSEDSIGNAL */

  openpif_fp_nr_pipe u_nr (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .valid_i(accept && !is_f2i),
      .tag_i(!is_i2f),                                 // 1 = FF（走晚期口）
      .fmt_i(req_i.dst_fmt),
      .rnd_i({req_i.rm_rmm, req_i.rm_hw}),
      .dst_preg_i(req_i.dst_preg),
      .rob_tag_i(req_i.rob_tag),
      .sign_i(pa_sign),
      .nv_i(pa_nv),
      .sp_i(pa_sp),
      .spval_i(pa_spval),
      .erb_i(pa_erb),
      .frame_i(pa_frame),
      .sticky_i(1'b0),
      .wb_o(pa_wb),
      .tag_o(pa_tag_o));

  // =======================================================================
  // 路径 B（F2I）：移位 → 舍入/饱和 → 3 级 pass
  //   value = sig·2^(exp-bias-SB)；右移量 s = (bias+SB) - exp
  //     s ≥ 1：右移 (s-1) 后取 {整数, guard}，被丢低位进 sticky
  //     s ≤ 0：左移 |s|（精确，无 guard/sticky）
  // =======================================================================
  logic signed [12:0] f2i_s;
  logic [6:0]         f2i_shr;
  logic [5:0]         f2i_shl;
  logic               f2i_shz, f2i_lovf;

  always_comb begin
    f2i_s = 13'($signed({4'd0, s_bias}) + $signed({8'd0, s_sb}) - $signed({4'd0, s_exp_e}));
    f2i_shz   = (f2i_s > 13'sd128);                    // (s-1) > 127 ⇒ 结果 0，只剩 sticky
    f2i_shr   = (f2i_s >= 13'sd1) ? 7'(((f2i_s - 13'sd1) > 13'sd127)
                                       ? 13'sd127 : (f2i_s - 13'sd1)) : 7'd0;
    f2i_lovf  = (f2i_s < -13'sd64);                    // 左移 > 64 ⇒ 必饱和
    f2i_shl   = (f2i_s <= 13'sd0) ? 6'(((-f2i_s) > 13'sd63) ? 13'sd63 : (-f2i_s)) : 6'd0;
  end

  logic [127:0] f2i_sig, f2i_rsh, f2i_lsh;
  logic [127:0] f2i_r0, f2i_r1, f2i_r2, f2i_r3;   // 4 级 4:1 桶形的级间
  logic         f2i_stk;
  // sticky 的分级（按字节）计算用：丢弃区 = f2i_sig[f2i_shr-1:0]
  logic [15:0]  f2is_bo;
  logic [3:0]   f2is_bidx;
  logic [15:0]  f2is_bmsk;
  logic [7:0]   f2is_bval;
  logic [7:0]   f2is_bpor;

  always_comb begin
    f2i_sig = 128'(s_sig);
    // 128 位右移桶形改 **4 级 4:1**（原 7 级 2:1 串行）：
    //   每级只按自己那 2 bit 选 {0,1,2,3} 个常量移位后的副本——常量移位是纯连线，
    //   所以每级只花一级 mux（DC 用 AOI22/OAI22）。级数 7 → 4，语义逐位不变：
    //   shr = shr[1:0] + 4·shr[3:2] + 16·shr[5:4] + 64·shr[6]。
    //   0.4 ns 平铺口径下 `req_i[src1] → u_cvt_pipe/b1_int_reg`（本桶形）曾是 fpu_top 的限幅级。
    f2i_r0 = f2i_sig;
    f2i_r1 = (f2i_shr[1:0] == 2'd3) ? (f2i_r0 >> 3)
           : (f2i_shr[1:0] == 2'd2) ? (f2i_r0 >> 2)
           : (f2i_shr[1:0] == 2'd1) ? (f2i_r0 >> 1) : f2i_r0;
    f2i_r2 = (f2i_shr[3:2] == 2'd3) ? (f2i_r1 >> 12)
           : (f2i_shr[3:2] == 2'd2) ? (f2i_r1 >> 8)
           : (f2i_shr[3:2] == 2'd1) ? (f2i_r1 >> 4) : f2i_r1;
    f2i_r3 = (f2i_shr[5:4] == 2'd3) ? (f2i_r2 >> 48)
           : (f2i_shr[5:4] == 2'd2) ? (f2i_r2 >> 32)
           : (f2i_shr[5:4] == 2'd1) ? (f2i_r2 >> 16) : f2i_r2;
    f2i_rsh = f2i_shr[6] ? (f2i_r3 >> 64) : f2i_r3;
    if (f2i_shz)    f2i_rsh = 128'd0;

    // sticky 改**分级（按字节）**：原实现把「每级丢掉的那片」串在桶形之后累加
    //   （7×2 级 AND-OR 链 ≈14 级），是 0.4 ns 档 `req_i[fmt] → b1_stk` 的限幅级。
    //   改为 16 个字节 OR（并行）+ 边界字节部分掩码 ⇒ 与桶形并行。
    for (int k = 0; k < 16; k = k + 1) f2is_bo[k] = |f2i_sig[8*k +: 8];
    f2is_bidx = f2i_shr[6:3];
    f2is_bmsk = 16'((16'd1 << f2is_bidx) - 16'd1);
    f2is_bval = 8'd0;
    for (int k = 0; k < 16; k = k + 1) if (f2is_bidx == 4'(k)) f2is_bval = f2i_sig[8*k +: 8];
    f2is_bpor = 8'(8'd1 << f2i_shr[2:0]) - 8'd1;
    f2i_stk   = (|(f2is_bo & f2is_bmsk)) |
                (|(f2is_bval & f2is_bpor)) |
                (f2i_shz ? (|f2i_sig) : 1'b0);
  end

  always_comb begin
    f2i_lsh = f2i_sig;
    if (f2i_shl[0]) f2i_lsh = f2i_lsh << 1;
    if (f2i_shl[1]) f2i_lsh = f2i_lsh << 2;
    if (f2i_shl[2]) f2i_lsh = f2i_lsh << 4;
    if (f2i_shl[3]) f2i_lsh = f2i_lsh << 8;
    if (f2i_shl[4]) f2i_lsh = f2i_lsh << 16;
    if (f2i_shl[5]) f2i_lsh = f2i_lsh << 32;
  end

  // ---- accept 拍的移位结果 ----
  logic [127:0] f2i_int;
  logic         f2i_guard, f2i_stksum;

  always_comb begin
    if (f2i_s >= 13'sd1) begin
      f2i_int    = {1'b0, f2i_rsh[127:1]};
      f2i_guard  = f2i_rsh[0];
      f2i_stksum = f2i_stk;
    end else begin
      f2i_int    = f2i_lovf ? {128{1'b1}} : f2i_lsh;
      f2i_guard  = 1'b0;
      f2i_stksum = 1'b0;
    end
  end

  // ---- 控制载荷 ----
  typedef struct packed {
    logic [2:0]        rnd;
    logic [PREG_W-1:0] dst_preg;
    logic [ROB_W-1:0]  rob_tag;
    logic              sign;
    logic              sgn;      // int_signed
    logic              wide;     // int_w：1 = 64 bit
    logic              nan;
    logic              inf;
  } f2i_ctl_t;

  /* verilator lint_off UNUSEDSIGNAL */  // 载荷逐级前送，中途级只消费部分字段
  f2i_ctl_t b1, b2, b3, b4, b5;
  /* verilator lint_on UNUSEDSIGNAL */
  logic     v1, v2, v3, v4, v5;
  // 打拍数据（声明必须在使用点之前：DC VER-956）
  logic [63:0] b2_data, b3_data, b4_data, b5_data;
  logic [4:0]  b2_flags, b3_flags, b4_flags, b5_flags;
  logic [127:0]     b1_int;
  logic             b1_guard, b1_stk;

  // ---- E2 组合：舍入 + 饱和 + W-form 符号扩展 ----
  logic [63:0] vmax_c, vmin_mag_c;
  always_comb begin
    case ({b1.sgn, b1.wide})
      2'b00:   begin vmax_c = 64'h0000_0000_FFFF_FFFF; vmin_mag_c = 64'h0000_0000_0000_0000; end
      2'b01:   begin vmax_c = 64'hFFFF_FFFF_FFFF_FFFF; vmin_mag_c = 64'h0000_0000_0000_0000; end
      2'b10:   begin vmax_c = 64'h0000_0000_7FFF_FFFF; vmin_mag_c = 64'h0000_0000_8000_0000; end
      default: begin vmax_c = 64'h7FFF_FFFF_FFFF_FFFF; vmin_mag_c = 64'h8000_0000_0000_0000; end
    endcase
  end

  logic         nx_c, inc_c, ovf_c;
  logic [128:0] mag_c;
  logic [63:0]  sel_c, res_c;
  logic [4:0]   flg_c;

  always_comb begin
    nx_c = b1_guard | b1_stk;
    case (b1.rnd[1:0])
      2'd0:    inc_c = b1_guard & (b1_stk | b1_int[0]);    // RNE
      2'd1:    inc_c = 1'b0;                               // RTZ
      2'd2:    inc_c = !b1.sign & nx_c;                    // RUP
      default: inc_c = b1.sign & nx_c;                     // RDN
    endcase
    if (b1.rnd[2]) inc_c = b1_guard;                       // RMM

    mag_c = {1'b0, b1_int} + {{128{1'b0}}, inc_c};
    ovf_c = b1.sign ? (mag_c > {65'd0, vmin_mag_c}) : (mag_c > {65'd0, vmax_c});

    sel_c = b1.nan ? vmax_c
          : (b1.inf | ovf_c) ? (b1.sign ? vmin_mag_c : vmax_c)
          : mag_c[63:0];
    // NaN 的符号无关（参考模型：k = vmax，不取补）；±Inf 与饱和才按符号取负
    res_c = (b1.sign & ~b1.nan) ? (~sel_c + 64'd1) : sel_c;
    // W-form：32 bit 目的的结果**一律**符号扩展到 64 bit（fcvt.wu 的饱和值
    // 0xFFFF_FFFF 也变全 1，与 fp_ref.fp_to_int 的 sext32 口径一致）
    if (!b1.wide) res_c = {{32{res_c[31]}}, res_c[31:0]};

    flg_c = 5'd0;
    flg_c[FF_NV] = ovf_c | b1.nan | b1.inf;
    flg_c[FF_NX] = nx_c & ~ovf_c & ~b1.nan & ~b1.inf;
  end

  // ---- 输出 ----
  always_comb begin
    wb_early_o          = '0;
    wb_early_o.valid    = pa_wb.valid && !pa_tag_o;
    wb_early_o.is_int   = 1'b0;
    wb_early_o.data     = pa_wb.data;
    wb_early_o.fflags   = pa_wb.fflags;
    wb_early_o.dst_preg = pa_wb.dst_preg;
    wb_early_o.rob_tag  = pa_wb.rob_tag;

    wb_late_o           = '0;
    if (v5) begin
      wb_late_o.valid    = 1'b1;
      wb_late_o.is_int   = 1'b1;
      wb_late_o.data     = b5_data;
      wb_late_o.fflags   = b5_flags;
      wb_late_o.dst_preg = b5.dst_preg;
      wb_late_o.rob_tag  = b5.rob_tag;
    end else begin
      wb_late_o.valid    = pa_wb.valid && pa_tag_o;
      wb_late_o.is_int   = 1'b0;
      wb_late_o.data     = pa_wb.data;
      wb_late_o.fflags   = pa_wb.fflags;
      wb_late_o.dst_preg = pa_wb.dst_preg;
      wb_late_o.rob_tag  = pa_wb.rob_tag;
    end
  end

  // =======================================================================
  // 流水寄存器
  //   accept(0) → E2 舍入(1) → E3(2) → E4(3) → E5(4) → 写回(5)
  //   与路径 A（nr_pipe 5 级）同延迟
  // =======================================================================
  logic kill1, kill2, kill3, kill4;

  assign kill1 = flush_i && fp_tag_younger(b1.rob_tag, flush_tag_i);
  assign kill2 = flush_i && fp_tag_younger(b2.rob_tag, flush_tag_i);
  assign kill3 = flush_i && fp_tag_younger(b3.rob_tag, flush_tag_i);
  assign kill4 = flush_i && fp_tag_younger(b4.rob_tag, flush_tag_i);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0; v5 <= 1'b0;
      b1 <= '0; b2 <= '0; b3 <= '0; b4 <= '0; b5 <= '0;
      b1_int <= '0; b1_guard <= 1'b0; b1_stk <= 1'b0;
      b2_data <= '0; b3_data <= '0; b4_data <= '0; b5_data <= '0;
      b2_flags <= '0; b3_flags <= '0; b4_flags <= '0; b5_flags <= '0;
    end else begin
      // ---- accept → E2（移位结果 + 载荷）----
      v1 <= accept && is_f2i && !kill_in;
      if (accept && is_f2i) begin
        b1.rnd      <= {req_i.rm_rmm, req_i.rm_hw};
        b1.dst_preg <= req_i.dst_preg;
        b1.rob_tag  <= req_i.rob_tag;
        b1.sign     <= s_sign;
        b1.sgn      <= req_i.int_signed;
        b1.wide     <= (req_i.int_w != 2'd0);
        b1.nan      <= s_nan;
        b1.inf      <= s_inf;
        b1_int      <= f2i_int;
        b1_guard    <= f2i_guard;
        b1_stk      <= f2i_stksum;
      end

      // ---- E2 → E3（舍入/饱和结果）----
      v2 <= v1 && !kill1;
      if (v1) begin
        b2       <= b1;
        b2_data  <= res_c;
        b2_flags <= flg_c;
      end

      // ---- E3 → E4（pass）----
      v3 <= v2 && !kill2;
      if (v2) begin
        b3       <= b2;
        b3_data  <= b2_data;
        b3_flags <= b2_flags;
      end

      // ---- E4 → E5（pass）----
      v4 <= v3 && !kill3;
      if (v3) begin
        b4       <= b3;
        b4_data  <= b3_data;
        b4_flags <= b3_flags;
      end

      // ---- E4 → E5（pass，凑齐与 nr_pipe 相同的 accept+4）----
      v5 <= v4 && !kill4;
      if (v4) begin
        b5       <= b4;
        b5_data  <= b4_data;
        b5_flags <= b4_flags;
      end

    end
  end

endmodule
