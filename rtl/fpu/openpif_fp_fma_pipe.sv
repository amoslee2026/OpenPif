// openpif_fp_fma_pipe.sv — FMA 通路：乘积 CSA 树 + 加数对齐 + 单 CPA（2 GHz 重构）
//
// 职责
//   FMADD/FMSUB/FNMSUB/FNMADD.{h,bf,s,d} 的**全流水**执行单元（每拍可接收一条）。
//   取代原「4 条 `Pif_fp_madd_dr_*` 组合核并行」的实现（那版在 0.5 ns 档是
//   `fpu_top` 的最差锥，见 `spec/design/fpu_structure_ref.md §3`）。
//
//   结构（「三输入 → CSA 归约 → 末级单 CPA」）：
//     E1  accept：三操作数解包/分类、Booth 编码、指数锚点（`Ep` 乘积侧 / `Ec2` 加数侧）
//     E2  部分积行生成 + CSA L1..L3（28 行 → 9 行）
//     E3  CSA L4..L7（9 行 → 2 行）
//     E4  末级单 CPA（106 位 Kogge-Stone）→ 精确乘积 P
//     E5  加数对齐：把**较小**的一方右移 |Ep-Ec2|（饱和 128，带 sticky）
//     E6  幅值比较（base vs aligned）→ 大者/小者 + 大者符号
//     E7  同号相加 / 异号相减（单 CPA）→ 精确和 + 结果符号
//     （`openpif_fp_nr_pipe`：前导零×2 → 桶形 → 次正规右移 → 舍入 → 装箱）
//
// 关键口径
//   - **单次舍入**：乘积 `P = siga·sigb` 精确保留（106 bit），与对齐后的加数在
//     同一个定点帧里相加，只有 `nr_pipe` 末尾舍入一次。
//   - **锚点约定**：乘积的隐藏位在 bit 105（`siga·sigb < 2^106`）；加数按
//     「伪乘积」`sigc·2^53` 同样落到 bit 105（`sigc` 隐藏位在 52）。于是两者
//     LSB 相同时直接相加，指数不同时把**较小的一方右移**（这正是「对齐到较大
//     指数」的定点实现），右移丢位进 sticky。
//   - **指数**：`Ep = ea+eb+KB`（KB = -2·bias-2·SB），`Ec2 = ec+KC2`
//     （KC2 = -bias-SB-53）；锚点 `A = max(Ep,Ec2)`；`nr_pipe` 的基指数
//     `erb = A + bias + 127`（推导见 `spec/design/fpu_structure_ref.md §2.1`）。
//   - **零结果符号**：全抵消时 `+0`，仅 RDN 取 `-0`（IEEE）；同号零相加取公共符号。
//   - `flush_i` 逐级按 tag 清 valid。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FMA 拍数）/§3.3（fflags、NaN）
// @spec-ref spec/design/microarch/fpu_vector.md §3.5（flush 取消）
// @spec-ref spec/design/fpu_structure_ref.md（R-01：CSA 树 + 末级单 CPA）
// @agent-caution 不能把 fmsub 实现成「fmadd 后取反」：符号语义必须在操作数侧翻转
//   （`neg_prod` 翻乘积符号、`neg_add` 翻加数符号）。
// @agent-caution 声明必须写在首个使用点之前：DC 的 SV parser 不接受模块级前向
//   引用（VER-956，I-235）。

/* verilator lint_off UNUSEDSIGNAL */  // `fp_stage_t` 是各族共用载体：本族不消费
  // cmp_sel / int_signed / int_w / dst_fmt / src1 的宽度外层
module openpif_fp_fma_pipe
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
    output fp_wb_t    wb_o,
    // A-232（th.fma.acc）：本拍请求是否携带「rs3 为链式累加数」提示，以及第三源
    // 物理号。只影响 E5 加数来源（写回历史 CAM），不改变结果/fflags/延迟。
    input  logic      acc_hint_i,
    input  logic [FP_PREG_W-1:0] src3_preg_i
);
/* verilator lint_on UNUSEDSIGNAL */

  // =======================================================================
  // 几何常量
  // =======================================================================
  localparam int MW   = 106;   // 乘积工作域：53×53 < 2^106
  localparam int ND   = 27;    // radix-4 Booth 位数（D 宽通吃四格式）
  localparam int NROW = 28;    // 部分积行数 = ND + 1（负行常数补偿行）

  // =======================================================================
  // 流水控制载荷（E1..E7）
  // =======================================================================
  typedef struct packed {
    logic [1:0]        fmt;
    logic [2:0]        rnd;       // {rm_rmm, rm_hw}
    logic [PREG_W-1:0] dst_preg;
    logic [ROB_W-1:0]  rob_tag;
    logic              p_sign;    // 乘积符号 sa^sb^neg_prod
    logic              c_sign;    // 加数符号 sc^neg_add
    logic              same_sign; // p_sign == c_sign
    logic              nv;
    logic [1:0]        sp;        // 0 正常 / 1 NaN 结果 / 2 Inf 结果 / 3 零结果
    logic [63:0]       spval;
    logic signed [14:0] A;        // 锚点指数（Ep 或 Ec2）
    logic [15:0]       shamt;     // |Ep - Ec2|（饱和）
    logic              sel_p;     // 1 = 乘积侧为锚点（P 不右移）
    // ---- A-232：晚到加数（th.fma.acc）在 E5 重算所需的载荷 ----
    logic [FP_PREG_W-1:0] src3_preg;
    logic              acc_hint;
    logic              neg_add;
    logic signed [14:0] t;        // E1 的 t = ea + eb（E5 重算 u/sel_p/shamt 用）
    logic              nan_ab;    // a_nan | b_nan
    logic              prod_inf;  // a_inf | b_inf
    logic              prod_zero; // a_zero | b_zero
    logic              ab_nv;     // a_snan|b_snan|(a_zero&b_inf)|(a_inf&b_zero)
    logic              ab_zinf;   // (a_zero & b_inf) | (a_inf & b_zero)
  } fa_ctl_t;

  /* verilator lint_off UNUSEDSIGNAL */  // 载荷逐级前送，中途级的字段按需消费
  fa_ctl_t c1, c2, c3, c4, c5, c6, c7;
  /* verilator lint_on UNUSEDSIGNAL */
  logic    v1, v2, v3, v4, v5, v6, v7;

  logic    kill1, kill2, kill3, kill4, kill5, kill6;

  // =======================================================================
  // E1：accept —— 三操作数解包/分类 + Booth + 指数锚点
  // =======================================================================
  logic accept;
  assign accept = req_valid_i;

  logic [3:0]  a_eb;
  logic [10:0] a_bias, a_sb;
  logic [63:0] a_vmask, a_signbit, a_fracmask, a_emask;

  always_comb begin
    case (req_i.fmt)
      FMT_H:  begin a_eb = 4'd5;  a_bias = 11'd15;   a_sb = 11'd10; a_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_BF: begin a_eb = 4'd8;  a_bias = 11'd127;  a_sb = 11'd7;  a_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_S:  begin a_eb = 4'd8;  a_bias = 11'd127;  a_sb = 11'd23; a_vmask = 64'h0000_0000_FFFF_FFFF; end
      default:begin a_eb = 4'd11; a_bias = 11'd1023; a_sb = 11'd52; a_vmask = {64{1'b1}}; end
    endcase
    a_signbit  = a_vmask ^ (a_vmask >> 1);
    a_fracmask = a_vmask >> (a_eb + 4'd1);
    a_emask    = (a_vmask >> 1) & ~a_fracmask;
  end

  logic [63:0] aun_n, bun_n, cun_n;

  always_comb begin
    aun_n = req_i.src1;
    bun_n = req_i.src2;
    cun_n = req_i.src3;
    case (req_i.fmt)
      FMT_H: begin
        if (req_i.src1[63:16] != 48'hFFFF_FFFF_FFFF) aun_n = {48'h0, 16'h7E00};
        if (req_i.src2[63:16] != 48'hFFFF_FFFF_FFFF) bun_n = {48'h0, 16'h7E00};
        if (req_i.src3[63:16] != 48'hFFFF_FFFF_FFFF) cun_n = {48'h0, 16'h7E00};
      end
      FMT_BF: begin
        if (req_i.src1[63:16] != 48'hFFFF_FFFF_FFFF) aun_n = {48'h0, 16'h7FC0};
        if (req_i.src2[63:16] != 48'hFFFF_FFFF_FFFF) bun_n = {48'h0, 16'h7FC0};
        if (req_i.src3[63:16] != 48'hFFFF_FFFF_FFFF) cun_n = {48'h0, 16'h7FC0};
      end
      FMT_S: begin
        if (req_i.src1[63:32] != 32'hFFFF_FFFF) aun_n = {32'h0, 32'h7FC0_0000};
        else                                    aun_n = {32'h0, req_i.src1[31:0]};
        if (req_i.src2[63:32] != 32'hFFFF_FFFF) bun_n = {32'h0, 32'h7FC0_0000};
        else                                    bun_n = {32'h0, req_i.src2[31:0]};
        if (req_i.src3[63:32] != 32'hFFFF_FFFF) cun_n = {32'h0, 32'h7FC0_0000};
        else                                    cun_n = {32'h0, req_i.src3[31:0]};
      end
      default: ;
    endcase
  end

  logic        aexp_all, bexp_all, cexp_all;
  logic        aexp_zero, bexp_zero, cexp_zero;
  logic        afrac_zero, bfrac_zero, cfrac_zero;
  logic        a_nan, b_nan, c_nan, a_snan, b_snan, c_snan;
  logic        a_inf, b_inf, c_inf, a_zero, b_zero, c_zero;
  logic        sa_n, sb_n, sc_n;
  logic [10:0] ea_c, eb_c, ec_c;
  logic [52:0] siga_c, sigb_c, sigc_c;

  always_comb begin
    aexp_all   = ((aun_n & a_emask) == a_emask);
    bexp_all   = ((bun_n & a_emask) == a_emask);
    cexp_all   = ((cun_n & a_emask) == a_emask);
    aexp_zero  = ((aun_n & a_emask) == 64'd0);
    bexp_zero  = ((bun_n & a_emask) == 64'd0);
    cexp_zero  = ((cun_n & a_emask) == 64'd0);
    afrac_zero = ((aun_n & a_fracmask) == 64'd0);
    bfrac_zero = ((bun_n & a_fracmask) == 64'd0);
    cfrac_zero = ((cun_n & a_fracmask) == 64'd0);
    a_nan  = aexp_all  && !afrac_zero;
    b_nan  = bexp_all  && !bfrac_zero;
    c_nan  = cexp_all  && !cfrac_zero;
    a_inf  = aexp_all  && afrac_zero;
    b_inf  = bexp_all  && bfrac_zero;
    c_inf  = cexp_all  && cfrac_zero;
    a_zero = aexp_zero && afrac_zero;
    b_zero = bexp_zero && bfrac_zero;
    c_zero = cexp_zero && cfrac_zero;
    a_snan = a_nan && !(|(aun_n & (a_fracmask & ~(a_fracmask >> 1))));
    b_snan = b_nan && !(|(bun_n & (a_fracmask & ~(a_fracmask >> 1))));
    c_snan = c_nan && !(|(cun_n & (a_fracmask & ~(a_fracmask >> 1))));

    sa_n = |(aun_n & a_signbit);
    sb_n = |(bun_n & a_signbit);
    sc_n = |(cun_n & a_signbit);

    ea_c = 11'd0; eb_c = 11'd0; ec_c = 11'd0;
    siga_c = 53'd0; sigb_c = 53'd0; sigc_c = 53'd0;
    case (req_i.fmt)
      FMT_H: begin
        ea_c = (aun_n[14:10] == 5'd0) ? 11'd1 : {6'd0, aun_n[14:10]};
        eb_c = (bun_n[14:10] == 5'd0) ? 11'd1 : {6'd0, bun_n[14:10]};
        ec_c = (cun_n[14:10] == 5'd0) ? 11'd1 : {6'd0, cun_n[14:10]};
        siga_c = {{42{1'b0}}, (aun_n[14:10] != 5'd0), aun_n[9:0]};
        sigb_c = {{42{1'b0}}, (bun_n[14:10] != 5'd0), bun_n[9:0]};
        sigc_c = {{42{1'b0}}, (cun_n[14:10] != 5'd0), cun_n[9:0]};
      end
      FMT_BF: begin
        ea_c = (aun_n[14:7] == 8'd0) ? 11'd1 : {3'd0, aun_n[14:7]};
        eb_c = (bun_n[14:7] == 8'd0) ? 11'd1 : {3'd0, bun_n[14:7]};
        ec_c = (cun_n[14:7] == 8'd0) ? 11'd1 : {3'd0, cun_n[14:7]};
        siga_c = {{45{1'b0}}, (aun_n[14:7] != 8'd0), aun_n[6:0]};
        sigb_c = {{45{1'b0}}, (bun_n[14:7] != 8'd0), bun_n[6:0]};
        sigc_c = {{45{1'b0}}, (cun_n[14:7] != 8'd0), cun_n[6:0]};
      end
      FMT_S: begin
        ea_c = (aun_n[30:23] == 8'd0) ? 11'd1 : {3'd0, aun_n[30:23]};
        eb_c = (bun_n[30:23] == 8'd0) ? 11'd1 : {3'd0, bun_n[30:23]};
        ec_c = (cun_n[30:23] == 8'd0) ? 11'd1 : {3'd0, cun_n[30:23]};
        siga_c = {{29{1'b0}}, (aun_n[30:23] != 8'd0), aun_n[22:0]};
        sigb_c = {{29{1'b0}}, (bun_n[30:23] != 8'd0), bun_n[22:0]};
        sigc_c = {{29{1'b0}}, (cun_n[30:23] != 8'd0), cun_n[22:0]};
      end
      default: begin
        ea_c = (aun_n[62:52] == 11'd0) ? 11'd1 : aun_n[62:52];
        eb_c = (bun_n[62:52] == 11'd0) ? 11'd1 : bun_n[62:52];
        ec_c = (cun_n[62:52] == 11'd0) ? 11'd1 : cun_n[62:52];
        siga_c = {(aun_n[62:52] != 11'd0), aun_n[51:0]};
        sigb_c = {(bun_n[62:52] != 11'd0), bun_n[51:0]};
        sigc_c = {(cun_n[62:52] != 11'd0), cun_n[51:0]};
      end
    endcase
  end

  // ---- 符号 / 特殊值 / 指数锚点 ----
  logic        p_sign_c, c_sign_c, same_sign_c;
  logic        prod_zero_c, prod_inf_c, inf_minus_c;
  logic        nv_c, nan_res_c;
  logic [1:0]  sp_c;
  logic [63:0] spval_c, zero_sgn_c;
  logic signed [14:0] kb1_c, kc2_c, ku_c, t_c, u_c, ep_c, ec2_c, A_c;
  logic [15:0] shamt_c;
  logic        sel_p_c;

  always_comb begin
    // 伪乘积指数常数：KB = -2·bias - 2·SB；KC2 = -bias - SB - 53
    kb1_c = -$signed({4'd0, a_bias}) - $signed({4'd0, a_bias}) - $signed({4'd0, a_sb}) - $signed({4'd0, a_sb});
    // 伪乘积：加数隐藏位要落到 bit 105（与乘积同锚）⇒ 左移 (105-SB)，
    // 于是 Ec2 = Ec - (105-SB) = ec - bias - 105（SB 消掉）。
    kc2_c = -$signed({4'd0, a_bias}) - 15'sd105;
    // 对阶量 |Ep-Ec2| 的**折叠常数**：Ep-Ec2 = (ea+eb+KB) - (ec+KC2)
    //                              = (ea+eb) - (ec + (KC2-KB))
    // 原实现算 ep(=ea+eb+KB) 再减 ec2(=ec+KC2)，三个 15 位加法器串行；折叠后
    // 只需要 t=ea+eb → u=ec+(KC2-KB)（与 t 并行）→ t-u，两个串行加法器。
    // 0.4 ns hier 口径实测该锥是 `fmt_bf16_i → c1_reg[shamt]` 的限幅项。
    ku_c  = $signed({4'd0, a_bias}) + $signed({4'd0, a_sb}) + $signed({4'd0, a_sb}) - 15'sd105;

    p_sign_c    = sa_n ^ sb_n ^ req_i.neg_prod;
    c_sign_c    = sc_n ^ req_i.neg_add;
    same_sign_c = (p_sign_c == c_sign_c);

    prod_zero_c = a_zero | b_zero;
    prod_inf_c  = a_inf | b_inf;
    nan_res_c   = a_nan | b_nan | c_nan;
    inf_minus_c = prod_inf_c & !prod_zero_c & c_inf & (p_sign_c != c_sign_c);
    nv_c        = a_snan | b_snan | c_snan | (a_zero & b_inf) | (a_inf & b_zero) | inf_minus_c;

    t_c   = $signed({4'd0, ea_c}) + $signed({4'd0, eb_c});
    u_c   = $signed({4'd0, ec_c}) + ku_c;
    ep_c  = t_c + kb1_c;
    ec2_c = $signed({4'd0, ec_c}) + kc2_c;
    sel_p_c = (t_c >= u_c);              // = (d_c >= 0)
    A_c     = sel_p_c ? ep_c : ec2_c;
    shamt_c = sel_p_c ? 16'(t_c - u_c) : 16'(u_c - t_c);

    // 零结果的符号：同号取公共符号；异号（含全抵消）按 RDN 取 -0
    zero_sgn_c = (same_sign_c ? p_sign_c : (req_i.rm_hw == 2'd3)) ? a_signbit : 64'd0;

    sp_c    = 2'd0;
    spval_c = 64'd0;
    if (nan_res_c | ((a_zero & b_inf) | (a_inf & b_zero)) | inf_minus_c) begin
      sp_c    = 2'd1;                       // NaN 结果（装箱用 canon）
      spval_c = 64'd0;
    end else if (prod_inf_c) begin
      sp_c    = 2'd2;                       // 乘积为 Inf（或 Inf×有限）
      spval_c = a_emask | (p_sign_c ? a_signbit : 64'd0);
    end else if (c_inf) begin
      sp_c    = 2'd2;                       // 加数为 Inf
      spval_c = a_emask | (c_sign_c ? a_signbit : 64'd0);
    end else if (prod_zero_c & c_zero) begin
      sp_c    = 2'd3;                       // 两边皆零 ⇒ 符号按 IEEE 规则
      spval_c = zero_sgn_c;
    end
  end

  // radix-4 Booth 编码：(b[2j+1], b[2j], b[2j-1]) → {neg, mag}
  logic [80:0] dg_c;
  integer      bg_j;
  logic [2:0]  bg_b;
  logic [53:0] bg_bits;

  always_comb begin
    bg_bits = {1'b0, sigb_c};
    dg_c    = '0;
    for (bg_j = 0; bg_j < 27; bg_j = bg_j + 1) begin
      bg_b = {bg_bits[2*bg_j+1], bg_bits[2*bg_j],
              (bg_j == 0) ? 1'b0 : bg_bits[2*bg_j-1]};
      case (bg_b)
        3'b001, 3'b010: dg_c[3*bg_j +: 3] = 3'b001;   // +1
        3'b011:         dg_c[3*bg_j +: 3] = 3'b010;   // +2
        3'b100:         dg_c[3*bg_j +: 3] = 3'b110;   // -2
        3'b101, 3'b110: dg_c[3*bg_j +: 3] = 3'b111;   // -1
        default:        dg_c[3*bg_j +: 3] = 3'b000;   // 0
      endcase
    end
  end

  logic [4:0] nneg_c;
  integer     nn_j;

  always_comb begin
    nneg_c = 5'd0;
    for (nn_j = 0; nn_j < 27; nn_j = nn_j + 1) begin
      if (dg_c[3*nn_j+2] && (dg_c[3*nn_j +: 2] != 2'b00)) nneg_c = nneg_c + 5'd1;
    end
  end

  logic        kill_in;
  always_comb begin
    kill_in = flush_i && fp_tag_younger(req_i.rob_tag, flush_tag_i);
  end

  // ---- E1 级寄存器 ----
  logic [52:0] s1_siga;
  logic [80:0] s1_dg;
  logic [4:0]  s1_nneg;
  logic [52:0] s1_sigc;

  // =======================================================================
  // E2：部分积行生成 + CSA L1..L3（28 行 → 19 → 13 → 9 行）
  // =======================================================================
  logic [MW-1:0] rw0 [0:NROW-1];
  logic [MW-1:0] rw1 [0:18];
  logic [MW-1:0] rw2 [0:12];
  logic [MW-1:0] rw3 [0:8];

  generate
    for (genvar gj = 0; gj < ND; gj = gj + 1) begin : g_pp
      logic [MW-1:0] base;
      // 幅值编码：01 = ×1，10 = ×2，11 = ×1（与 01 同幅值，由 neg 位取反）
      assign base = (s1_dg[3*gj +: 2] == 2'b10) ? (MW'(s1_siga) << (2*gj + 1))
                  : (s1_dg[3*gj +: 2] == 2'b00) ? {MW{1'b0}}
                  : (MW'(s1_siga) << (2*gj));
      assign rw0[gj] = (s1_dg[3*gj +: 2] == 2'b00) ? {MW{1'b0}}
                     : (s1_dg[3*gj + 2] ? ~base : base);
    end
  endgenerate

  assign rw0[NROW-1] = {{(MW-5){1'b0}}, s1_nneg};

  always_comb begin
    for (int i = 0; i < 9; i = i + 1) begin
      rw1[2*i]   = rw0[3*i] ^ rw0[3*i+1] ^ rw0[3*i+2];
      rw1[2*i+1] = ((rw0[3*i] & rw0[3*i+1]) | (rw0[3*i] & rw0[3*i+2]) |
                    (rw0[3*i+1] & rw0[3*i+2])) << 1;
    end
    rw1[18] = rw0[27];

    for (int i = 0; i < 6; i = i + 1) begin
      rw2[2*i]   = rw1[3*i] ^ rw1[3*i+1] ^ rw1[3*i+2];
      rw2[2*i+1] = ((rw1[3*i] & rw1[3*i+1]) | (rw1[3*i] & rw1[3*i+2]) |
                    (rw1[3*i+1] & rw1[3*i+2])) << 1;
    end
    rw2[12] = rw1[18];

    for (int i = 0; i < 4; i = i + 1) begin
      rw3[2*i]   = rw2[3*i] ^ rw2[3*i+1] ^ rw2[3*i+2];
      rw3[2*i+1] = ((rw2[3*i] & rw2[3*i+1]) | (rw2[3*i] & rw2[3*i+2]) |
                    (rw2[3*i+1] & rw2[3*i+2])) << 1;
    end
    rw3[8] = rw2[12];
  end

  // ---- E2 级寄存器 ----
  logic [MW-1:0] s2_r [0:8];
  logic [52:0]   s2_sigc;

  // =======================================================================
  // E3：CSA L4..L7（9 → 6 → 4 → 3 → 2 行）
  // =======================================================================
  logic [MW-1:0] rw4 [0:5];
  logic [MW-1:0] rw5 [0:3];
  logic [MW-1:0] rw6 [0:2];
  logic [MW-1:0] l7_sum, l7_car;

  always_comb begin
    for (int i = 0; i < 3; i = i + 1) begin
      rw4[2*i]   = s2_r[3*i] ^ s2_r[3*i+1] ^ s2_r[3*i+2];
      rw4[2*i+1] = ((s2_r[3*i] & s2_r[3*i+1]) | (s2_r[3*i] & s2_r[3*i+2]) |
                    (s2_r[3*i+1] & s2_r[3*i+2])) << 1;
    end

    for (int i = 0; i < 2; i = i + 1) begin
      rw5[2*i]   = rw4[3*i] ^ rw4[3*i+1] ^ rw4[3*i+2];
      rw5[2*i+1] = ((rw4[3*i] & rw4[3*i+1]) | (rw4[3*i] & rw4[3*i+2]) |
                    (rw4[3*i+1] & rw4[3*i+2])) << 1;
    end

    rw6[0] = rw5[0] ^ rw5[1] ^ rw5[2];
    rw6[1] = ((rw5[0] & rw5[1]) | (rw5[0] & rw5[2]) | (rw5[1] & rw5[2])) << 1;
    rw6[2] = rw5[3];

    l7_sum = rw6[0] ^ rw6[1] ^ rw6[2];
    l7_car = ((rw6[0] & rw6[1]) | (rw6[0] & rw6[2]) | (rw6[1] & rw6[2])) << 1;
  end

  // ---- E3 级寄存器 ----
  logic [MW-1:0] s3_psum, s3_pcar;
  logic [52:0]   s3_sigc;

  // =======================================================================
  // E4：末级单 CPA（carry-save (psum,pcar) 合成一次 MW 位加法）
  //   0.4 ns 档实测：手写 7 级 Kogge-Stone（每级 p/g 双数组 + 低位直连）被 DC 映射成
  //   ~30 级复合门（`s3_pcar → s4_prod` 0.35/34 级，全块 setup 违例 16 端点）。
  //   改用 `+` 交给 DC 的算术映射（DW addsub / carry-select），深度由综合器决定；
  //   语义与逐位等价（mod 2^MW，VERILATOR 分支原本就是这个式子）。
  // =======================================================================
  logic [MW-1:0] cp_sum;

  always_comb begin
    cp_sum = s3_psum + s3_pcar;
  end

  // ---- E4 级组合：加数伪乘积（105 - SB 常量左移，按 c3.fmt 选）----
  logic [127:0] c_hi_c;
  always_comb begin
    case (c3.fmt)
      FMT_H:   c_hi_c = 128'(s3_sigc) << 95;
      FMT_BF:  c_hi_c = 128'(s3_sigc) << 98;
      FMT_S:   c_hi_c = 128'(s3_sigc) << 82;
      default: c_hi_c = 128'(s3_sigc) << 53;
    endcase
  end

  // ---- E4 级寄存器 ----
  logic [127:0] s4_prod;
  logic [127:0] s4_c_hi_reg;

  // =======================================================================
  // A-232：th.fma.acc 的晚到加数旁路（E5）
  //   * 写回历史 = 当前 wb + 4 拍历史（5 个入口）。IQ 在生产者被接收后 7 拍唤醒
  //     消费者的 src3 ⇒ 消费者最早在写回拍前 4 拍发射；它的 E5 落在
  //     [生产者写回拍, +4]，5 个入口刚好覆盖。再晚发射时 I2 读 PRF 已含新值。
  //   * 命中条件：本条 `acc_hint` 且 `src3_preg` 与某入口 dst preg 相同。
  //   * 命中后用入口的**最终舍入结果**重算加数相关字段（符号/指数/有效数/
  //     NaN/Inf/零），与 E1 用陈旧 src3 算出的值做替换；产品侧（乘积、p_sign）
  //     不变 ⇒ 语义与 fmadd 逐位相同，只省掉等待写回的拍数。
  // =======================================================================
  fp_wb_t wb_hist_q [0:3];

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int h = 0; h < 4; h++) wb_hist_q[h] <= '0;
    end else begin
      wb_hist_q[0] <= wb_o;
      wb_hist_q[1] <= wb_hist_q[0];
      wb_hist_q[2] <= wb_hist_q[1];
      wb_hist_q[3] <= wb_hist_q[2];
    end
  end

  // 选择结构：5 个入口**并行**比较 → 优先级编码成单热 → 单级 AND-OR 取数。
  // 原写法是 5 层 if/else：DC 把每个分支都映射成一级 64 bit mux，`c4.src3_preg →
  // s5_alig`（0.4 ns 档全块限幅锥，44 级）里这一段的 5 级 mux 是主要贡献之一。
  // 语义不变：优先级仍为 wb_o > hist[0] > hist[1] > hist[2] > hist[3]。
  logic        lt_hit, lt_v;
  logic [4:0]  lt_match, lt_onehot;
  logic [63:0] lt_raw;

  always_comb begin
    lt_hit = c4.acc_hint && (c4.src3_preg != '0);
    lt_match[0] = wb_o.valid && !wb_o.is_int &&
                  (wb_o.dst_preg[FP_PREG_W-1:0] == c4.src3_preg);
    for (int lh = 0; lh < 4; lh = lh + 1) begin
      lt_match[lh+1] = wb_hist_q[lh].valid && !wb_hist_q[lh].is_int &&
                       (wb_hist_q[lh].dst_preg[FP_PREG_W-1:0] == c4.src3_preg);
    end
    lt_onehot[0] = lt_match[0];
    lt_onehot[1] = lt_match[1] & ~lt_match[0];
    lt_onehot[2] = lt_match[2] & ~(|lt_match[1:0]);
    lt_onehot[3] = lt_match[3] & ~(|lt_match[2:0]);
    lt_onehot[4] = lt_match[4] & ~(|lt_match[3:0]);
    lt_v   = lt_hit & (|lt_onehot);
    lt_raw = ({64{lt_onehot[0]}} & wb_o.data)
           | ({64{lt_onehot[1]}} & wb_hist_q[0].data)
           | ({64{lt_onehot[2]}} & wb_hist_q[1].data)
           | ({64{lt_onehot[3]}} & wb_hist_q[2].data)
           | ({64{lt_onehot[4]}} & wb_hist_q[3].data);
  end

  // 晚到加数的解包（与 E1 的加数解包同构；常量按 c4.fmt 选）
  logic [3:0]  lt_eb;
  logic [63:0] lt_vmask, lt_signbit, lt_fracmask, lt_emask;
  always_comb begin
    case (c4.fmt)
      FMT_H:  begin lt_eb = 4'd5;  lt_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_BF: begin lt_eb = 4'd8;  lt_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_S:  begin lt_eb = 4'd8;  lt_vmask = 64'h0000_0000_FFFF_FFFF; end
      default:begin lt_eb = 4'd11; lt_vmask = {64{1'b1}}; end
    endcase
    lt_signbit  = lt_vmask ^ (lt_vmask >> 1);
    lt_fracmask = lt_vmask >> (lt_eb + 4'd1);
    lt_emask    = (lt_vmask >> 1) & ~lt_fracmask;
  end

  logic [63:0] lt_cun;
  logic        lt_exp_all, lt_exp_zero, lt_frac_zero;
  logic        lt_nan, lt_snan, lt_inf, lt_zero, lt_sign;
  logic [10:0] lt_ec;
  logic [52:0] lt_sigc_l;
  always_comb begin
    lt_cun = lt_raw;
    case (c4.fmt)
      FMT_H: begin
        if (lt_raw[63:16] != 48'hFFFF_FFFF_FFFF) lt_cun = {48'h0, 16'h7E00};
      end
      FMT_BF: begin
        if (lt_raw[63:16] != 48'hFFFF_FFFF_FFFF) lt_cun = {48'h0, 16'h7FC0};
      end
      FMT_S: begin
        if (lt_raw[63:32] != 32'hFFFF_FFFF) lt_cun = {32'h0, 32'h7FC0_0000};
        else                                lt_cun = {32'h0, lt_raw[31:0]};
      end
      default: ;
    endcase

    lt_exp_all   = ((lt_cun & lt_emask) == lt_emask);
    lt_exp_zero  = ((lt_cun & lt_emask) == 64'd0);
    lt_frac_zero = ((lt_cun & lt_fracmask) == 64'd0);
    lt_nan  = lt_exp_all  && !lt_frac_zero;
    lt_snan = lt_nan && !(|(lt_cun & (lt_fracmask & ~(lt_fracmask >> 1))));
    lt_inf  = lt_exp_all  && lt_frac_zero;
    lt_zero = lt_exp_zero && lt_frac_zero;
    lt_sign = |(lt_cun & lt_signbit);

    lt_ec = 11'd0;
    lt_sigc_l = 53'd0;
    case (c4.fmt)
      FMT_H: begin
        lt_ec = (lt_cun[14:10] == 5'd0) ? 11'd1 : {6'd0, lt_cun[14:10]};
        lt_sigc_l = {{42{1'b0}}, (lt_cun[14:10] != 5'd0), lt_cun[9:0]};
      end
      FMT_BF: begin
        lt_ec = (lt_cun[14:7] == 8'd0) ? 11'd1 : {3'd0, lt_cun[14:7]};
        lt_sigc_l = {{45{1'b0}}, (lt_cun[14:7] != 8'd0), lt_cun[6:0]};
      end
      FMT_S: begin
        lt_ec = (lt_cun[30:23] == 8'd0) ? 11'd1 : {3'd0, lt_cun[30:23]};
        lt_sigc_l = {{29{1'b0}}, (lt_cun[30:23] != 8'd0), lt_cun[22:0]};
      end
      default: begin
        lt_ec = (lt_cun[62:52] == 11'd0) ? 11'd1 : lt_cun[62:52];
        lt_sigc_l = {(lt_cun[62:52] != 11'd0), lt_cun[51:0]};
      end
    endcase
  end

  // 晚到加数的锚点/特殊值重算（与 E1 同式；t 与产品侧分类来自流水载荷）
  logic signed [14:0] lt_ku, lt_kb1, lt_kc2, lt_td, lt_tp, lt_d, lt_ec2, lt_A;
  logic [15:0]        lt_shamt;
  logic               lt_sel_p, lt_c_sign, lt_same_sign, lt_nan_res, lt_inf_minus, lt_nv;
  logic [1:0]         lt_sp;
  logic [63:0]        lt_spval, lt_zero_sgn;
  logic [127:0]       lt_chi;
  always_comb begin
    case (c4.fmt)
      FMT_H: begin
        lt_kb1 = -(15'sd15) - (15'sd15) - (15'sd10) - (15'sd10);
        lt_ku  = 15'sd15 + 15'sd10 + 15'sd10 - 15'sd105;
        lt_kc2 = -(15'sd15) - 15'sd105;
      end
      FMT_BF: begin
        lt_kb1 = -(15'sd127) - (15'sd127) - (15'sd7) - (15'sd7);
        lt_ku  = 15'sd127 + 15'sd7 + 15'sd7 - 15'sd105;
        lt_kc2 = -(15'sd127) - 15'sd105;
      end
      FMT_S: begin
        lt_kb1 = -(15'sd127) - (15'sd127) - (15'sd23) - (15'sd23);
        lt_ku  = 15'sd127 + 15'sd23 + 15'sd23 - 15'sd105;
        lt_kc2 = -(15'sd127) - 15'sd105;
      end
      default: begin
        lt_kb1 = -(15'sd1023) - (15'sd1023) - (15'sd52) - (15'sd52);
        lt_ku  = 15'sd1023 + 15'sd52 + 15'sd52 - 15'sd105;
        lt_kc2 = -(15'sd1023) - 15'sd105;
      end
    endcase

    // 折叠：|t−u| 与 (t>=u) 由 d=(t−ku)−ec 的符号位直接给出（与 E1 的 ku 折叠同源）。
    // 原式 u=ec+ku → t>=u → t−u 是 3 级串行 15 bit 运算，是 0.4 ns 档 c4.src3_preg →
    // s5_alig/s5_stk 的限幅级；td/tp 只依赖寄存的 c4.t/c4.fmt，不在关键锥上。
    // 取值范围 t−u ∈ [−2847, 4046]（15 bit 有符号不溢出）⇒ 符号位与有符号比较逐位等价。
    lt_td    = c4.t - lt_ku;
    lt_tp    = c4.t + lt_kb1;
    lt_d     = lt_td - $signed({4'd0, lt_ec});
    lt_ec2   = $signed({4'd0, lt_ec}) + lt_kc2;      // 与 lt_d 并行
    lt_sel_p = ~lt_d[14];
    lt_A     = lt_sel_p ? lt_tp : lt_ec2;
    lt_shamt = 16'(lt_sel_p ? lt_d : -lt_d);

    lt_c_sign    = lt_sign ^ c4.neg_add;
    lt_same_sign = (c4.p_sign == lt_c_sign);
    lt_inf_minus = c4.prod_inf & !c4.prod_zero & lt_inf & (c4.p_sign != lt_c_sign);
    lt_nan_res   = c4.nan_ab | lt_nan;
    lt_nv        = c4.ab_nv | lt_snan | lt_inf_minus;
    lt_zero_sgn  = (lt_same_sign ? c4.p_sign : (c4.rnd[1:0] == 2'd3)) ? lt_signbit : 64'd0;

    lt_sp    = 2'd0;
    lt_spval = 64'd0;
    if (lt_nan_res | c4.ab_zinf | lt_inf_minus) begin
      lt_sp    = 2'd1;
      lt_spval = 64'd0;
    end else if (c4.prod_inf) begin
      lt_sp    = 2'd2;
      lt_spval = lt_emask | (c4.p_sign ? lt_signbit : 64'd0);
    end else if (lt_inf) begin
      lt_sp    = 2'd2;
      lt_spval = lt_emask | (lt_c_sign ? lt_signbit : 64'd0);
    end else if (c4.prod_zero & lt_zero) begin
      lt_sp    = 2'd3;
      lt_spval = lt_zero_sgn;
    end

    case (c4.fmt)
      FMT_H:   lt_chi = 128'(lt_sigc_l) << 95;
      FMT_BF:  lt_chi = 128'(lt_sigc_l) << 98;
      FMT_S:   lt_chi = 128'(lt_sigc_l) << 82;
      default: lt_chi = 128'(lt_sigc_l) << 53;
    endcase
  end

  // E5 的有效选择子：命中晚到加数时用重算值，否则用 E1 的陈旧值
  logic               al_sel_e, al_csign_e;
  logic [15:0]        al_shamt_e;
  logic [127:0]       al_chi_e;
  always_comb begin
    al_sel_e   = lt_v ? lt_sel_p   : c4.sel_p;
    al_shamt_e = lt_v ? lt_shamt   : c4.shamt;
    al_chi_e   = lt_v ? lt_chi     : s4_c_hi_reg;
    al_csign_e = lt_v ? lt_c_sign  : c4.c_sign;
  end

  // =======================================================================
  // E5：加数对齐（把较小的一方右移 |Ep-Ec2|，饱和 128，带 sticky）
  //   伪乘积：加数侧 `sigc << 53`（隐藏位落到 bit 105，与乘积同锚）
  // =======================================================================
  // E4 寄存：加数伪乘积（常量左移已在 E4 拍完成）
  logic [127:0] al_base, al_shr, al_out;
  logic         al_stk;
  logic [6:0]   al_sh7;
  logic         al_shz;
  // sticky 分级（按字节）计算用：丢弃区 = al_shr[al_sh7-1:0]
  logic [15:0]  al_bo;
  logic [3:0]   al_bidx;
  logic [15:0]  al_bmsk;
  logic [7:0]   al_bval;
  logic [7:0]   al_bpor;

  always_comb begin
    al_base = al_sel_e ? s4_prod : al_chi_e;
    al_shr  = al_sel_e ? al_chi_e : s4_prod;

    al_sh7 = al_shamt_e[6:0];
    al_shz = (|al_shamt_e[15:7]);

    // sticky **分级（按字节）**：16 个字节 OR 并行 + 边界字节部分掩码
    // ⇒ 与下方 7 级 2:1 桶形并行；原实现把「每级丢掉的那片」串在每级移位
    //   之后累加（≈14 级 OR 链），0.4 ns 档是 E5 的限幅级。
    for (int k = 0; k < 16; k = k + 1) al_bo[k] = |al_shr[8*k +: 8];
    al_bidx = al_sh7[6:3];
    al_bmsk = 16'((16'd1 << al_bidx) - 16'd1);
    al_bval = 8'd0;
    for (int k = 0; k < 16; k = k + 1) if (al_bidx == 4'(k)) al_bval = al_shr[8*k +: 8];
    al_bpor = 8'(8'd1 << al_sh7[2:0]) - 8'd1;

    al_out = al_shr;
    if (al_sh7[0]) al_out = al_out >> 1;
    if (al_sh7[1]) al_out = al_out >> 2;
    if (al_sh7[2]) al_out = al_out >> 4;
    if (al_sh7[3]) al_out = al_out >> 8;
    if (al_sh7[4]) al_out = al_out >> 16;
    if (al_sh7[5]) al_out = al_out >> 32;
    if (al_sh7[6]) al_out = al_out >> 64;
    if (al_shz)    al_out = 128'd0;

    al_stk = (|(al_bo & al_bmsk)) |
             (|(al_bval & al_bpor)) |
             (al_shz ? (|al_shr) : 1'b0);
  end

  // ---- E5 级寄存器 ----
  logic [127:0] s5_base, s5_alig;
  logic         s5_stk;
  logic         s5_base_sign;    // 锚点侧（base）的符号
  logic         s5_alig_sign;    // 被右移侧（aligned）的符号

  // =======================================================================
  // E6：幅值比较（base vs aligned）→ 大者/小者 + 大者符号
  // =======================================================================
  logic         cmp_ge_c;
  logic [127:0] hi_c, lo_c;
  logic         hi_sign_c;

  logic         eq_c, hi0_c;

  always_comb begin
    cmp_ge_c  = (s5_base >= s5_alig);
    eq_c      = (s5_base == s5_alig);
    hi_c      = cmp_ge_c ? s5_base : s5_alig;
    lo_c      = cmp_ge_c ? s5_alig : s5_base;
    hi_sign_c = cmp_ge_c ? s5_base_sign : s5_alig_sign;
    hi0_c     = (hi_c == 128'd0);
  end

  // ---- E6 级寄存器 ----
  logic [127:0] s6_hi, s6_lo;
  logic         s6_hi_sign;
  logic         s6_alig_sign;
  logic         s6_stk;
  logic         s6_eq, s6_hi0;

  // ---- E7 级寄存器（送 nr_pipe 的最终帧）----
  logic [127:0] s7_frame;
  logic         s7_sign, s7_stk;
  logic signed [14:0] s7_erb;


  // =======================================================================
  // E7：同号相加 / 异号相减（单 CPA 128 位；`+` 交由 DC 算术映射）
  //   与 mul/fma-E4 同一处理：手写 7 级 Kogge-Stone 在 0.4 ns 档被映射成 ~34 级
  //   （`c6.same_sign → s7_frame` 0.36），改回 `+`（VERILATOR 分支原本即为该式）。
  // =======================================================================
  logic [127:0] fa_b, fa_sum;
  logic         fa_cin;

  // 异号相减时，被右移一侧的真值 = aligned + frac（0 < frac < 1 个 LSB）⇒
  // 精确值 = hi − lo − frac，用「再减 1 + 保留 sticky」表示（否则舍入方向错 1 ulp，
  // 逐向量对拍实测 c 主导的用例整片差 1 ulp）。
  logic fa_sub;
  always_comb begin
    fa_sub = ~c6.same_sign;
    fa_b   = fa_sub ? ~s6_lo : s6_lo;
    fa_cin = fa_sub & ~s6_stk;      // sub & !stk ⇒ +1（两补）；sub & stk ⇒ 正好少 1
  end

  always_comb begin : c_fadd
    fa_sum = s6_hi + fa_b + 128'(fa_cin);
  end

  // 结果符号：非零 ⇒ 同号取公共符号、异号取大者符号；
  //           零   ⇒ 同号（两边皆零）取公共符号，异号（全抵消）仅 RDN 取 -0
  logic sign_r_c;
  logic signed [14:0] bias127_c;
  logic signed [14:0] erb_c;

  logic fa_neg, fa_frame_z;
  always_comb begin
    // hi == lo 且 sticky ⇒ 真值是「负的亚帧量」（幅值 0 + sticky=1、符号取被右移侧）
    // 这两条都在 E6 拍算好（s6_eq / s6_hi0），E7 不再做 128 位全 1/全 0 与树。
    fa_neg     = fa_sub & s6_stk & s6_eq;
    fa_frame_z = s6_eq & (c7.same_sign ? s6_hi0 : ~s6_stk);
    // 符号：负的亚帧量 / 亚帧量（幅值为 0 但有 sticky）⇒ 取「被右移一侧」的符号；
    //       真零 ⇒ 同号取公共符号、异号仅 RDN 取 -0；其余 ⇒ 同号取公共、异号取大者
    sign_r_c   = (fa_neg | (fa_frame_z & s6_stk)) ? s6_alig_sign
               : fa_frame_z ? (c6.same_sign ? c6.p_sign : (c6.rnd[1:0] == 2'd3))
               : (c6.same_sign ? c6.p_sign : s6_hi_sign);
  end

  logic [127:0] fa_frame;
  always_comb begin
    fa_frame = fa_neg ? 128'd0 : fa_sum;
  end

  // 基指数：`A + bias + 127`（bias 由本级 fmt 译码）
  always_comb begin
    case (c6.fmt)
      FMT_H:   bias127_c = 15'd15  + 15'd127;
      FMT_BF:  bias127_c = 15'd127 + 15'd127;
      FMT_S:   bias127_c = 15'd127 + 15'd127;
      default: bias127_c = 15'd1023 + 15'd127;
    endcase
    erb_c = c6.A + bias127_c;
  end

  // =======================================================================
  // 共用「规格化 → 舍入 → 装箱」流水
  // =======================================================================
  openpif_fp_nr_pipe u_nr (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .valid_i(v7),
      .tag_i(1'b0),
      .fmt_i(c7.fmt),
      .rnd_i(c7.rnd),
      .dst_preg_i(c7.dst_preg),
      .rob_tag_i(c7.rob_tag),
      .sign_i(s7_sign),
      .nv_i(c7.nv),
      .sp_i(c7.sp),
      .spval_i(c7.spval),
      .erb_i(s7_erb),
      .frame_i(s7_frame),
      .sticky_i(s7_stk),
      .wb_o(wb_o),
      /* verilator lint_off PINCONNECTEMPTY */  // 本族不用侧带
      .tag_o());
      /* verilator lint_on PINCONNECTEMPTY */

  // =======================================================================
  // flush：逐级按 tag 清 valid
  // =======================================================================
  assign kill1 = flush_i && fp_tag_younger(c1.rob_tag, flush_tag_i);
  assign kill2 = flush_i && fp_tag_younger(c2.rob_tag, flush_tag_i);
  assign kill3 = flush_i && fp_tag_younger(c3.rob_tag, flush_tag_i);
  assign kill4 = flush_i && fp_tag_younger(c4.rob_tag, flush_tag_i);
  assign kill5 = flush_i && fp_tag_younger(c5.rob_tag, flush_tag_i);
  assign kill6 = flush_i && fp_tag_younger(c6.rob_tag, flush_tag_i);

  // =======================================================================
  // 流水寄存器
  // =======================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0;
      v5 <= 1'b0; v6 <= 1'b0; v7 <= 1'b0;
      c1 <= '0; c2 <= '0; c3 <= '0; c4 <= '0; c5 <= '0; c6 <= '0; c7 <= '0;
      s1_siga <= '0; s1_dg <= '0; s1_nneg <= '0; s1_sigc <= '0;
      for (int r = 0; r < 9; r = r + 1) s2_r[r] <= '0;
      s2_sigc <= '0;
      s3_psum <= '0; s3_pcar <= '0; s3_sigc <= '0;
      s4_prod <= '0; s4_c_hi_reg <= '0;
      s5_base <= '0; s5_alig <= '0; s5_stk <= 1'b0; s5_base_sign <= 1'b0;
      s6_hi <= '0; s6_lo <= '0; s6_hi_sign <= 1'b0; s6_alig_sign <= 1'b0;
      s6_stk <= 1'b0; s6_eq <= 1'b0; s6_hi0 <= 1'b0;
      s7_frame <= '0; s7_sign <= 1'b0; s7_stk <= 1'b0; s7_erb <= '0;
    end else begin
      v1 <= accept && !kill_in;
      v2 <= v1 && !kill1;
      v3 <= v2 && !kill2;
      v4 <= v3 && !kill3;
      v5 <= v4 && !kill4;
      v6 <= v5 && !kill5;
      v7 <= v6 && !kill6;

      // ---- E1 ----
      if (accept) begin
        c1.fmt       <= req_i.fmt;
        c1.rnd       <= {req_i.rm_rmm, req_i.rm_hw};
        c1.dst_preg  <= req_i.dst_preg;
        c1.rob_tag   <= req_i.rob_tag;
        c1.p_sign    <= p_sign_c;
        c1.c_sign    <= c_sign_c;
        c1.same_sign <= same_sign_c;
        c1.nv        <= nv_c;
        c1.sp        <= sp_c;
        c1.spval     <= spval_c;
        c1.A         <= A_c;
        c1.shamt     <= shamt_c;
        c1.sel_p     <= sel_p_c;
        // A-232：晚到加数载荷（E5 重算用；不命中时这些字段不参与结果）
        c1.src3_preg <= src3_preg_i;
        c1.acc_hint  <= acc_hint_i;
        c1.neg_add   <= req_i.neg_add;
        c1.t         <= t_c;
        c1.nan_ab    <= a_nan | b_nan;
        c1.prod_inf  <= prod_inf_c;
        c1.prod_zero <= prod_zero_c;
        c1.ab_nv     <= a_snan | b_snan | (a_zero & b_inf) | (a_inf & b_zero);
        c1.ab_zinf   <= (a_zero & b_inf) | (a_inf & b_zero);
        s1_siga      <= siga_c;
        s1_dg        <= dg_c;
        s1_nneg      <= nneg_c;
        s1_sigc      <= sigc_c;
      end

      // ---- E2 ----
      if (v1) begin
        c2 <= c1;
        s2_r[0] <= rw3[0]; s2_r[1] <= rw3[1]; s2_r[2] <= rw3[2];
        s2_r[3] <= rw3[3]; s2_r[4] <= rw3[4]; s2_r[5] <= rw3[5];
        s2_r[6] <= rw3[6]; s2_r[7] <= rw3[7]; s2_r[8] <= rw3[8];
        s2_sigc <= s1_sigc;
      end

      // ---- E3 ----
      if (v2) begin
        c3 <= c2;
        s3_psum <= l7_sum;
        s3_pcar <= l7_car;
        s3_sigc <= s2_sigc;
      end

      // ---- E4 ----
      if (v3) begin
        c4 <= c3;
        s4_prod <= {{(128-MW){1'b0}}, cp_sum};
        s4_c_hi_reg <= c_hi_c;
      end

      // ---- E5（对齐）----
      if (v4) begin
        c5 <= c4;
        s5_base <= al_base;
        s5_alig <= al_out;
        s5_stk  <= al_stk;
        s5_base_sign <= al_sel_e ? c4.p_sign : al_csign_e;
        s5_alig_sign <= al_sel_e ? al_csign_e : c4.p_sign;
        // A-232：晚到加数命中 ⇒ 覆盖 E1 用陈旧 src3 算出的加数相关字段。
        // 产品侧（s4_prod/c4.p_sign）不变；这些字段在 E6/E7/nr 才被消费。
        if (lt_v) begin
          c5.sel_p     <= lt_sel_p;
          c5.shamt     <= lt_shamt;
          c5.A         <= lt_A;
          c5.c_sign    <= lt_c_sign;
          c5.same_sign <= lt_same_sign;
          c5.nv        <= lt_nv;
          c5.sp        <= lt_sp;
          c5.spval     <= lt_spval;
        end
      end

      // ---- E6（比较 + 选择）----
      if (v5) begin
        c6 <= c5;
        s6_hi <= hi_c;
        s6_lo <= lo_c;
        s6_hi_sign <= hi_sign_c;
        s6_alig_sign <= s5_alig_sign;
        s6_stk <= s5_stk;
        s6_eq  <= eq_c;
        s6_hi0 <= hi0_c;
      end

      // ---- E7（相加/相减；结果与符号进 E8）----
      if (v6) begin
        c7      <= c6;
        s7_frame <= fa_frame;
        s7_sign  <= sign_r_c;
        s7_stk   <= s6_stk;
        s7_erb   <= erb_c;
      end
    end
  end

endmodule
