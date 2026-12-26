// openpif_fdsu.sv — 除法/开方单元（FDIV/FSQRT.{h,s,d}），单条在飞
//
// 职责
//   串行化 FDIV/FSQRT：H/BF16/S/D 各一份生成核（bf16 = 8/7 字段、div 5 拍）
//     `Pif_fp_div_seq_dr_<10/23/52>_<5/8/11>_1_<7/13/28>_0_1_1_0_0`（每 pass 2 位商）
//     `Pif_fp_div_seq_dr_7_8_1_5_0_1_1_0_0`（bf16，见 DIV_CYC_BF）
//   开方**不再是 rtl/gen 的 piped 核**（`Pif_piped_fp_sqrt_dr` 的 core 是纯组合、
//   外层 8 级只是输出寄存器 ⇒ fpu 块 0.400 ns 下单拍 491 级 / WNS −4.26），改用本仓
//   自己的多拍 restoring 核 `openpif_fp_sqrt_seq`（每拍 2 个根位，D 29 拍）。
//   除法与开方都用 `start` 单拍启动、固定拍数后取终值；两条路径都在完成拍组合出
//   「规范化 + fflags」并写回。
//
// 关键不变量
//   - 完成游标 `target_q`：DIV H8/BF6/S14/D29（= 核 CYCLES_PER_OP + 1，cnt 从 accept
//     拍的 1 起算），SQRT H8/BF7/S15/D29（= openpif_fp_sqrt_seq 的迭代拍数 + 2）。
//     换算成 accept → 写回拍为 DIV 7/5/13/28、SQRT 7/6/14/28（探针
//     temp/fpu_probe/tb_probe12.sv 在 fpu_top 端口实测）。
//     S/D 自 400 ps 波次起每 pass 2 位商（S=2），写回拍 9→13、19→28。
//     pkg 的 `FP_FDSU_*`/`FP_SQRT_LAT_*` 是计分口径（= 写回拍 + 2），改任一侧都要同步。
//   - 单条在飞：`busy_o` 从 accept 拍保持到完成拍，期间 `req_ready_o` = 0。
//   - NV 由本层判定：sNaN、0/0、inf/inf（除法），负的非零输入（开方）；
//     DZ/OF/UF/NX 取生成核 status（[7]/[4]/[3]&[5]/[5]）。
//   - NaN 结果统一写规范 qNaN（生成核可能给出负号 qNaN，例如 sqrt(-1)）。
//   - 迟到的 `ready` 不能当完成脉冲：div 生成核在 idle 态 `ready` 恒高
//     （开方核的 `ready` 是单拍脉冲，但本层不消费它）。游标
//     `cnt_q >= target_q` 是唯一完成判据。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.2（FDSU 状态机与 busy/done）
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FDIV/FSQRT 8–29 拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（DZ/NV/OF/UF/NX）
// @agent-caution 生成核的 `enable` 必须常 1：拉低会冻结内部迭代寄存器。
// I-68：`flush_i` 只把**在飞项**的写回取消（`kill_q`），不打断生成核的迭代状态：
//   核没有 abort 口，若在取消后立刻 start 下一条，商/余数寄存器还停在上一笔的
//   中间值上（实测 fdiv 后的结果错）。所以 busy 仍按原游标走到自然完成拍才释放。

module openpif_fdsu
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
(
    input  logic      clk_i,
    input  logic      rst_n_i,
    input  logic      flush_i,
    input  logic [ROB_W-1:0] flush_tag_i,
    input  logic      req_valid_i,
    output logic      req_ready_o,
    input  fp_stage_t req_i,
    output fp_wb_t    wb_o,
    output logic      busy_o
);

  // 生成核 README：start→ready 延迟 = CYCLES_PER_OP（H7/S9/D19）。但外层模块的
  // IN_REG 与内部 `mxvlyjt8` 各把启动推后一拍，实测终值出现在 start 后
  // CYCLES_PER_OP+1 拍（probe：D 配置 1.0/3.0 在 k=18 才是 0x3FD5555555555555，
  // k=17 还缺最低 4 位商数字）。故完成游标取 CYCLES_PER_OP+1。
  localparam int DIV_CYC_H = 8;    // Pif_fp_div_seq_dr h 配置（7+1）
  // bf16 的生成核被 ipgen 定在 CYCLES_PER_OP=5（SIG=7 时（P,S）必须满足
  // used=Q-(P-1)S>=0，7 拍会让内层重定标器的移位量为负、RTL 生成出越界切片），
  // 完成拍 = 5+1 = 6。改这一项必须同步 pkg 的 `FP_FDSU_BF` 与 tb 的 exp_lat。
  localparam int DIV_CYC_BF = 6;
  localparam int DIV_CYC_S = 14;   // s（13+1，每 pass 2 位商）
  localparam int DIV_CYC_D = 29;   // d（28+1，每 pass 2 位商）
  // 开方：`openpif_fp_sqrt_seq` 多拍 restoring 核（每拍 2 个根位，与组合核逐位同结果）。
  // 完成拍 = 1（预归约）+ ceil(NR/2)（迭代）+ 2（舍入/装箱 + 输出）⇒ R = NIT + 3，
  // 而 accept 拍的 cnt_q 记为 1、第 k 拍 cnt_q = k ⇒ 完成游标 target_q = NIT + 2。
  // NR = SIG+2：D 54 → 27 拍迭代 → 游标 29（旧 piped 核是 9）；S 25 → 13 → 15；
  // H 12 → 6 → 8；BF 9 → 5 → 7。
  localparam int SQRT_CYC_H  = 8;
  localparam int SQRT_CYC_BF = 7;
  localparam int SQRT_CYC_S  = 15;
  localparam int SQRT_CYC_D  = 29;

  // =======================================================================
  // 操作数切片与核实例
  // =======================================================================
  logic [15:0] a_h, b_h, a_bf, b_bf, z_h, z_bf;
  logic [31:0] a_s, b_s, z_s;
  logic [63:0] a_d, b_d, z_d;
  logic [7:0]  st_h, st_bf, st_s, st_d;

  /* verilator lint_off UNUSEDSIGNAL */  // data_o 是 64-bit 统一载体，各格式只取低 16/32/64 位
  logic [63:0] a_ok_h, b_ok_h, a_ok_bf, b_ok_bf, a_ok_s, b_ok_s, a_ok_d, b_ok_d;
  /* verilator lint_on UNUSEDSIGNAL */
  // 未装箱的窄格式（H/BF 高 48 位、S 高 32 位非全 1）读作规范 qNaN；D 的 data_o 等于原值
  assign a_h = a_ok_h[15:0];
  assign b_h = b_ok_h[15:0];
  assign a_bf = a_ok_bf[15:0];
  assign b_bf = b_ok_bf[15:0];
  assign a_s = a_ok_s[31:0];
  assign b_s = b_ok_s[31:0];
  assign a_d = a_ok_d[63:0];
  assign b_d = b_ok_d[63:0];

  logic        accept, is_sqrt;
  logic        div_start;

  assign is_sqrt   = (req_i.op == FP_SQRT);
  assign accept    = req_valid_i && req_ready_o;
  assign div_start = accept && !is_sqrt;

  /* verilator lint_off PINCONNECTEMPTY */
  Pif_fp_div_seq_dr_10_5_1_7_0_1_1_0_0 u_div_h (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(div_start),
      .a(a_h), .b(b_h), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}), .z(z_h), .status(st_h), .ready());
  Pif_fp_div_seq_dr_23_8_1_13_0_1_1_0_0 u_div_s (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(div_start),
      .a(a_s), .b(b_s), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}), .z(z_s), .status(st_s), .ready());
  // bf16：8/7 字段（SIG=7 的核只能用 CYCLES_PER_OP=5，见 DIV_CYC_BF 注释）
  Pif_fp_div_seq_dr_7_8_1_5_0_1_1_0_0 u_div_bf (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(div_start),
      .a(a_bf), .b(b_bf), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}), .z(z_bf), .status(st_bf), .ready());
  Pif_fp_div_seq_dr_52_11_1_28_0_1_1_0_0 u_div_d (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(div_start),
      .a(a_d), .b(b_d), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}), .z(z_d), .status(st_d), .ready());
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- 开方：多拍 restoring 核（start 单拍）----
  logic sqrt_start;
  assign sqrt_start = accept && is_sqrt;

  logic [15:0] sz_h, sz_bf;
  logic [31:0] sz_s;
  logic [63:0] sz_d;
  logic [7:0]  sst_h, sst_bf, sst_s, sst_d;

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_fp_sqrt_seq #(.SIG_WIDTH(10), .EXP_WIDTH(5)) u_sqrt_h (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(sqrt_start),
      .a(a_h), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}),
      .z(sz_h), .status(sst_h), .ready());
  openpif_fp_sqrt_seq #(.SIG_WIDTH(7), .EXP_WIDTH(8)) u_sqrt_bf (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(sqrt_start),
      .a(a_bf), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}),
      .z(sz_bf), .status(sst_bf), .ready());
  openpif_fp_sqrt_seq #(.SIG_WIDTH(23), .EXP_WIDTH(8)) u_sqrt_s (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(sqrt_start),
      .a(a_s), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}),
      .z(sz_s), .status(sst_s), .ready());
  openpif_fp_sqrt_seq #(.SIG_WIDTH(52), .EXP_WIDTH(11)) u_sqrt_d (
      .clk(clk_i), .rst_n(rst_n_i), .enable(1'b1), .start(sqrt_start),
      .a(a_d), .rnd_mode({req_i.rm_rmm, req_i.rm_hw}),
      .z(sz_d), .status(sst_d), .ready());
  /* verilator lint_on PINCONNECTEMPTY */

  // =======================================================================
  // accept 拍：类判定（NV 预计算）
  // =======================================================================
  logic anan_h, asnan_h, ainf_h, azero_h, asign_h;
  logic bsnan_h, binf_h, bzero_h;
  logic anan_bf, asnan_bf, ainf_bf, azero_bf, asign_bf;
  logic bsnan_bf, binf_bf, bzero_bf;
  logic anan_s, asnan_s, ainf_s, azero_s, asign_s;
  logic bsnan_s, binf_s, bzero_s;
  logic anan_d, asnan_d, ainf_d, azero_d, asign_d;
  logic bsnan_d, binf_d, bzero_d;

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_fp_unpack #(.FMT(FMT_H)) u_up_a_h (
      .data_i(req_i.src1), .sign_o(asign_h), .exp_o(), .mant_o(), .isnan_o(anan_h),
      .issnan_o(asnan_h), .isinf_o(ainf_h), .iszero_o(azero_h), .isden_o(),
      .unboxed_o(), .data_o(a_ok_h), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT_H)) u_up_b_h (
      .data_i(req_i.src2), .sign_o(), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(bsnan_h), .isinf_o(binf_h), .iszero_o(bzero_h), .isden_o(),
      .unboxed_o(), .data_o(b_ok_h), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT_BF)) u_up_a_bf (
      .data_i(req_i.src1), .sign_o(asign_bf), .exp_o(), .mant_o(), .isnan_o(anan_bf),
      .issnan_o(asnan_bf), .isinf_o(ainf_bf), .iszero_o(azero_bf), .isden_o(),
      .unboxed_o(), .data_o(a_ok_bf), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT_BF)) u_up_b_bf (
      .data_i(req_i.src2), .sign_o(), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(bsnan_bf), .isinf_o(binf_bf), .iszero_o(bzero_bf), .isden_o(),
      .unboxed_o(), .data_o(b_ok_bf), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT_S)) u_up_a_s (
      .data_i(req_i.src1), .sign_o(asign_s), .exp_o(), .mant_o(), .isnan_o(anan_s),
      .issnan_o(asnan_s), .isinf_o(ainf_s), .iszero_o(azero_s), .isden_o(),
      .unboxed_o(), .data_o(a_ok_s), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT_S)) u_up_b_s (
      .data_i(req_i.src2), .sign_o(), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(bsnan_s), .isinf_o(binf_s), .iszero_o(bzero_s), .isden_o(),
      .unboxed_o(), .data_o(b_ok_s), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT_D)) u_up_a_d (
      .data_i(req_i.src1), .sign_o(asign_d), .exp_o(), .mant_o(), .isnan_o(anan_d),
      .issnan_o(asnan_d), .isinf_o(ainf_d), .iszero_o(azero_d), .isden_o(),
      .unboxed_o(), .data_o(a_ok_d), .fclass_o());
  openpif_fp_unpack #(.FMT(FMT_D)) u_up_b_d (
      .data_i(req_i.src2), .sign_o(), .exp_o(), .mant_o(), .isnan_o(),
      .issnan_o(bsnan_d), .isinf_o(binf_d), .iszero_o(bzero_d), .isden_o(),
      .unboxed_o(), .data_o(b_ok_d), .fclass_o());
  /* verilator lint_on PINCONNECTEMPTY */

  logic nv_pre;

  always_comb begin
    nv_pre = 1'b0;
    if (is_sqrt) begin
      case (req_i.fmt)
        FMT_H:   nv_pre = asnan_h | (asign_h & !azero_h & !anan_h);
        FMT_BF:  nv_pre = asnan_bf | (asign_bf & !azero_bf & !anan_bf);
        FMT_S:   nv_pre = asnan_s | (asign_s & !azero_s & !anan_s);
        default: nv_pre = asnan_d | (asign_d & !azero_d & !anan_d);
      endcase
    end else begin
      case (req_i.fmt)
        FMT_H:   nv_pre = asnan_h | bsnan_h | (azero_h & bzero_h) | (ainf_h & binf_h);
        FMT_BF:  nv_pre = asnan_bf | bsnan_bf | (azero_bf & bzero_bf) | (ainf_bf & binf_bf);
        FMT_S:   nv_pre = asnan_s | bsnan_s | (azero_s & bzero_s) | (ainf_s & binf_s);
        default: nv_pre = asnan_d | bsnan_d | (azero_d & bzero_d) | (ainf_d & binf_d);
      endcase
    end
  end

  // =======================================================================
  // 在飞状态：单条 + 完成拍游标
  // =======================================================================
  /* verilator lint_off UNUSEDSIGNAL */  // op_q 只用到 fmt/op/dst_preg/rob_tag
  fp_stage_t  op_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic       busy_q;
  logic [4:0] cnt_q;
  logic [4:0] target_q;
  logic       nv_q;
  logic       kill_q;    // I-68：本在飞项已被 flush 取消（只压写回，不打断核）

  assign req_ready_o = !busy_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      busy_q   <= 1'b0;
      cnt_q    <= '0;
      target_q <= '0;
      op_q     <= '0;
      nv_q     <= 1'b0;
      kill_q   <= 1'b0;
    end else if (accept) begin
      busy_q   <= 1'b1;
      cnt_q    <= 5'd1;
      op_q     <= req_i;
      nv_q     <= nv_pre;
      kill_q   <= 1'b0;
      case (req_i.fmt)
        FMT_H:   target_q <= is_sqrt ? 5'(SQRT_CYC_H)  : 5'(DIV_CYC_H);
        FMT_BF:  target_q <= is_sqrt ? 5'(SQRT_CYC_BF) : 5'(DIV_CYC_BF);
        FMT_S:   target_q <= is_sqrt ? 5'(SQRT_CYC_S)  : 5'(DIV_CYC_S);
        default: target_q <= is_sqrt ? 5'(SQRT_CYC_D)  : 5'(DIV_CYC_D);
      endcase
    end else begin
      // I-68：flush 取消 —— 只杀严格年轻于 flush 点的在飞项
      if (flush_i && busy_q && fp_tag_younger(op_q.rob_tag, flush_tag_i))
        kill_q <= 1'b1;
      if (busy_q) begin
        if (cnt_q >= target_q) busy_q <= 1'b0;
        else                   cnt_q  <= cnt_q + 5'd1;
      end
    end
  end

  assign busy_o = busy_q;

  // =======================================================================
  // 完成拍：选结果 + 规范化 + 装箱 + fflags
  // =======================================================================
  logic        done;
  logic [63:0] raw_z;
  /* verilator lint_off UNUSEDSIGNAL */  // status[6,1:0] 不进入 fflags
  logic [7:0]  raw_st;
  /* verilator lint_on UNUSEDSIGNAL */

  assign done = busy_q && (cnt_q >= target_q);

  always_comb begin
    raw_z  = '0;
    raw_st = '0;
    case (op_q.fmt)
      FMT_H: begin
        if (op_q.op == FP_SQRT) begin raw_z = {48'h0, sz_h}; raw_st = sst_h; end
        else                    begin raw_z = {48'h0, z_h};  raw_st = st_h;  end
      end
      FMT_BF: begin
        if (op_q.op == FP_SQRT) begin raw_z = {48'h0, sz_bf}; raw_st = sst_bf; end
        else                    begin raw_z = {48'h0, z_bf};  raw_st = st_bf;  end
      end
      FMT_S: begin
        if (op_q.op == FP_SQRT) begin raw_z = {32'h0, sz_s}; raw_st = sst_s; end
        else                    begin raw_z = {32'h0, z_s};  raw_st = st_s;  end
      end
      default: begin
        if (op_q.op == FP_SQRT) begin raw_z = sz_d; raw_st = sst_d; end
        else                    begin raw_z = z_d;  raw_st = st_d;  end
      end
    endcase
  end

  always_comb begin
    wb_o               = '0;
    wb_o.valid         = done && !kill_q;   // I-68：被 flush 取消的项不写回
    wb_o.is_int        = 1'b0;
    wb_o.dst_preg      = op_q.dst_preg;
    wb_o.rob_tag       = op_q.rob_tag;
    wb_o.data          = raw_st[2] ? fp_box(op_q.fmt, fp_canon_nan(op_q.fmt))
                                   : fp_box(op_q.fmt, raw_z);
    wb_o.fflags[FF_NV] = nv_q;
    wb_o.fflags[FF_DZ] = raw_st[7];
    wb_o.fflags[FF_OF] = raw_st[4];
    wb_o.fflags[FF_UF] = raw_st[3] & raw_st[5];
    wb_o.fflags[FF_NX] = raw_st[5];
  end

endmodule
