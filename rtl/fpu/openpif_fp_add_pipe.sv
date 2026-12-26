// openpif_fp_add_pipe.sv — 加法类「共享迭代数据通路」（1-05 / TS-13d）
//
// 职责
//   FADD/FSUB/FMIN/FMAX/FSGNJ*/FCMP/FCLASS/FMV.X/FMV.FX 的**单条在飞**执行单元：
//   一条 uop 用同一组寄存器、同一片组合逻辑迭代 10 步完成（accept 后第 10 拍出
//   结果），取代现网「4 格式 lane 并行 + 生成核整条组合链」。
//
//   步序（每步只有一次宽操作）：
//     S_CMP  : 64 位幅值比较（共享加法器做减法）+ NaN/Inf/零/次正规分类 + fclass
//     S_HEAD : 排序（大者进 l 侧）+ 对阶量 + 有效位装配 + 特殊值 + 非算术结果
//     S_ALO  : 对阶移位低 3 位 + sticky 低位
//     S_AHI  : 对阶移位高位（8 的倍数）+ sticky 汇总 + sticky 注入
//     S_ADD  : 57 位加/减（共享前缀加法器）
//     S_FIX  : 位宽溢出修正（右移 1）+ 前导零计数上半（32/16/8）
//     S_LZC  : 前导零计数下半（4/2/1）+ 规格化移位量（clamp 到 expo-1）
//     S_NRM  : 规格化左移（桶形）
//     S_RND  : 5 种舍入模式 + `+8` 步进（共享前缀加法器）
//     S_PACK : 次正规/溢出/字段装配/装箱/fflags + 写回（**完成拍**）
//
// 关键不变量
//   - **单条在飞 + `ready` 反压**：与 `openpif_fdsu` 完全同形（`busy_o` 由 fpu_top
//     折进 `req_ready_o`）。不设队列：写口预约与 flush 语义因此与现网同构。
//   - **固定完成拍**：`S_PACK` 是唯一完成拍，`FP_LAT_ADD = FP_ADD_STEPS + 1`
//     （写口预约口径：写回拍 = accept + lat - 1）。异常（NV）只在 S_HEAD 判定、
//     随完成拍报出 ⇒ 比全流水方案少十几份 valid/tag/flush kill。
//   - **逐位等价**：数据通路是 `Pif_fp_add_dr_*`（TS-13 版：barrel + LZD）的逐步
//     改写；位位置/舍入/status 判定与生成核逐字对应，由新旧对拍守护。
//   - **格式串行**：工作域固定 57 bit（= D 的 SB+5），H/BF/S/D 由格式常量（`k_*`，
//     由 `fmt_q` 译码的常量 mux）参数化 —— 没有 4 条并行 lane、没有 4:1 结果 mux，
//     在飞状态只有**一份**。
//   - `flush_i` 只取消**在飞项**的写回（`kill_q`），不打断迭代：状态机走完自然拍数
//     才释放 busy（与 FDSU 一致），对外可见延迟恒定。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FADD 拍数）/§3.3（NaN 与 fflags）
// @spec-ref spec/design/microarch/fpu_vector.md §3.5（flush 取消）
// @agent-caution 迭代单元的任何两步都不能"顺手合并"：每步 levels 是 0.5 ns 档的
//   唯一预算来源（逐段实测表见 `openpif_fpu_pkg` 的 `FP_ADD_STEPS` 注释）。合并前
//   先跑块级 DC，别用平均 levels 猜。
// @agent-caution 工作域是**右对齐**的（隐藏位在 SB+3、尾数在 SB+2:3、guard/round/
//   sticky 在 2:0）。改成左对齐会同时破坏 `lzc-(60-SB)` 与舍入位位置。
// @agent-caution 57 位加/减/比较必须走本文件的 Kogge-Stone 前缀网：DC 对 `+` 的
//   默认实现是行波进位（实测 57 位加约占 100 levels），直接用 `+` 会让 S_ADD 超预算。

/* verilator lint_off UNUSEDSIGNAL */  // `fp_stage_t` 是各族共用载体：加法类不消费
  // src3 / neg_prod / neg_add / int_signed / int_w / dst_fmt / 舍入字段（族内自行解释）
module openpif_fp_add_pipe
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
    output logic      busy_o
);
/* verilator lint_on UNUSEDSIGNAL */

  // =======================================================================
  // 步序
  // =======================================================================
  localparam logic [3:0] S_CMP  = 4'd1;
  localparam logic [3:0] S_HEAD = 4'd2;
  localparam logic [3:0] S_ALO  = 4'd3;
  localparam logic [3:0] S_AHI  = 4'd4;
  localparam logic [3:0] S_ADD  = 4'd5;
  localparam logic [3:0] S_FIX  = 4'd6;
  localparam logic [3:0] S_LZC  = 4'd7;
  localparam logic [3:0] S_NRM  = 4'd8;
  localparam logic [3:0] S_RND  = 4'd9;
  localparam logic [3:0] S_PACK = 4'd10;
  // 非算术族（min/max/sgnj/cmp/fclass/fmv）的结果在 S_HEAD 就已完备：直接在这一拍
  // 出写回（S_ALO 的槽），不必走对阶/加/规格化/舍入。per-op 常量延迟 ⇒ 写口预约
  // 用 `FP_LAT_ADD_FAST`（见 pkg），单元照样单条在飞。
  localparam logic [3:0] S_FAST = S_ALO;

  // =======================================================================
  // 在飞状态（单副本）
  // =======================================================================
  logic        busy_q, kill_q;
  logic [3:0]  step_q;

  logic [4:0]  op_q;
  logic [1:0]  fmt_q;
  logic [1:0]  cmp_sel_q;
  logic [2:0]  rnd_q;            // {rm_rmm, rm_hw}：0..3 生成核编码，4 = RMM（A-227）
  logic [PREG_W-1:0] dst_preg_q;
  logic [ROB_W-1:0]  rob_tag_q;

  logic [63:0] aun_q, bun_q, araw_q;   // 未装箱、低 W 位有效 / 原始 src1（fmv.x）

  // S_CMP 锁存（只留后续步骤真正用到的位）
  logic [10:0] ea_q, eb_q;
  logic [56:0] fa_q, fb_q;
  logic        anan_q, asnan_q, azero_q;
  logic        bnan_q, bsnan_q, bzero_q;
  logic [9:0]  fclass_q;
  logic        ltmag_q, gtmag_q, eqmag_q;

  // S_HEAD 锁存
  logic        arith_q, special_q, sl_q, sub_q, nv_q;
  logic [63:0] zsp_q;
  logic [7:0]  stsp_q;
  logic [10:0] el_q;
  logic [56:0] sigl_q, sigs_q;
  logic [5:0]  shn_q;
  logic [63:0] na_val_q;
  logic        na_isint_q, na_nv_q, na_nan_q;

  // 对齐 / 加 / 修正 / 前导零
  logic [56:0] salg_q;
  logic        sticky_q, asticky_q;
  logic [56:0] sum_q;
  logic        zero_q;
  logic [10:0] expo_q;
  logic [56:0] sumf_q;
  logic [10:0] expof_q;
  logic [2:0]  lzc_p_q;   // 前导零上半 3 级决策（32/16/8）；原 7 bit 仅高位 3 bit 有信息
  logic [7:0]  lzy_q;

  // 规格化 / 舍入
  logic [56:0] sumn_q;
  logic [10:0] expon_q;
  logic [5:0]  norm_q;
  logic        hb_q;
  logic [56:0] sumr_q;
  logic [10:0] expor_q;
  logic        inex_q;

  // =======================================================================
  // 格式常量：由 `fmt_q` 译码（常量 mux，2 级；不进寄存器）
  //   H  SB=10 EB=5  | BF SB=7  EB=8 | S SB=23 EB=8 | D SB=52 EB=11
  // =======================================================================
  logic [3:0]  k_eb;
  logic [5:0]  k_sb, k_ab, k_lzbase;
  logic [10:0] k_allexp;
  logic [63:0] k_signbit, k_vmask, k_magmask, k_fracmask, k_emask, k_fmsb, k_canon;
  logic [56:0] k_hbit, k_hbmask, k_ovfbit, k_fmask;

  always_comb begin
    case (fmt_q)
      FMT_H:  begin k_eb = 4'd5;  k_sb = 6'd10; k_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_BF: begin k_eb = 4'd8;  k_sb = 6'd7;  k_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_S:  begin k_eb = 4'd8;  k_sb = 6'd23; k_vmask = 64'h0000_0000_FFFF_FFFF; end
      default:begin k_eb = 4'd11; k_sb = 6'd52; k_vmask = {64{1'b1}};               end
    endcase
    k_magmask  = k_vmask >> 1;
    k_signbit  = k_vmask ^ k_magmask;
    k_fmask    = (57'd1 << k_sb) - 57'd1;
    k_fracmask = {7'd0, k_fmask};
    k_emask    = k_magmask & ~k_fracmask;
    k_fmsb     = k_vmask & (64'd1 << (k_sb - 6'd1));
    k_hbit     = 57'd1 << k_sb;
    k_hbmask   = 57'd1 << (k_sb + 6'd3);
    k_ovfbit   = 57'd1 << (k_sb + 6'd4);
    k_ab       = k_sb + 6'd5;
    k_lzbase   = 6'd60 - k_sb;
    k_allexp   = 11'((12'd1 << k_eb) - 12'd1);
    k_canon    = fp_canon_nan(fp_fmt_e'(fmt_q));
  end

  // =======================================================================
  // accept：锁存请求 + 解包（H/BF/S 未装箱 ⇒ 规范 qNaN，与 `fp_unpack` 一致）
  // =======================================================================
  logic        accept;
  logic [63:0] aun_n, bun_n;

  assign accept = req_valid_i && !busy_q;

  always_comb begin
    aun_n = req_i.src1;
    bun_n = req_i.src2;
    case (req_i.fmt)
      FMT_H: begin
        if (req_i.src1[63:16] != 48'hFFFF_FFFF_FFFF) aun_n = {48'h0, 16'h7E00};
        if (req_i.src2[63:16] != 48'hFFFF_FFFF_FFFF) bun_n = {48'h0, 16'h7E00};
      end
      FMT_BF: begin
        if (req_i.src1[63:16] != 48'hFFFF_FFFF_FFFF) aun_n = {48'h0, 16'h7FC0};
        if (req_i.src2[63:16] != 48'hFFFF_FFFF_FFFF) bun_n = {48'h0, 16'h7FC0};
      end
      FMT_S: begin
        if (req_i.src1[63:32] != 32'hFFFF_FFFF) aun_n = {32'h0, 32'h7FC0_0000};
        else                                    aun_n = {32'h0, req_i.src1[31:0]};
        if (req_i.src2[63:32] != 32'hFFFF_FFFF) bun_n = {32'h0, 32'h7FC0_0000};
        else                                    bun_n = {32'h0, req_i.src2[31:0]};
      end
      default: ;
    endcase
  end

  // =======================================================================
  // 三份独立 64 位前缀加法器（Kogge-Stone 6 级）——去掉 step 译码改选
  //   旧实现三用途（S_CMP 比幅 / S_ADD 加减 / S_RND +8）时间复用一张网，
  //   操作数 mux 的 step_q 译码挂在网的最前端（实测该路径 0.3409，其中
  //   ~0.09 是译码+mux）。三个用途的操作数本来就各来自固定寄存器，各配
  //   一张网后行为逐位相同、每张网的最前端直接从寄存器出发。
  // =======================================================================
  /* verilator lint_off UNUSEDSIGNAL */  // 工作域 57 bit：sum[63:57] 恒为进位冗余位
  // DC 的 SV parser 不接受模块级标识符前向引用（VER-956）：声明必须在首个使用点之前。
  logic [63:0] amag, bmag;

  // ---- S_CMP：幅值比较 amag − bmag（cin=1 折进 bx）→ 借位/全等 ----
  logic [63:0] cb_a, cb_bx, cb_p0;
  logic        cb_cout, cb_peq;
  logic [63:0] cb_p [0:6];
  logic [63:0] cb_g [0:6];
  integer      cb_k, cb_i;

  assign cb_a  = amag;   // = aun_q & k_magmask
  assign cb_bx = ~bmag;  // bmag ^ {64{cin=1}}
  assign cb_p0 = cb_a ^ cb_bx;

  // 前缀网的 7 级 (P,G)：模块级变量（always_comb 里全路径赋值），
  // 不用 automatic 数组 —— DC/VCS 都能直接映射成网。
  always_comb begin : c_prefix_cmp
`ifdef VERILATOR
    // 仿真专用等价模型：一次 65 bit 加法求进位（a + ~b + 1 的 bit64 = a>=b），
    // cb_peq = 全 1 的 p0（a==b）。值与 Kogge-Stone 前缀网逐 bit 相同。
    begin
      automatic logic [64:0] d = {1'b0, cb_a} + {1'b0, cb_bx} + 65'd1;
      cb_cout = d[64];
      cb_peq  = &cb_p0;
    end
`else
    cb_p[0] = cb_p0;
    cb_g[0] = (cb_a & cb_bx) | {63'h0, cb_p0[0]};
    for (cb_k = 1; cb_k <= 6; cb_k = cb_k + 1) begin
      for (cb_i = 0; cb_i < 64; cb_i = cb_i + 1) begin
        if (cb_i >= (1 << (cb_k - 1))) begin
          cb_g[cb_k][cb_i] = cb_g[cb_k-1][cb_i] |
                             (cb_p[cb_k-1][cb_i] & cb_g[cb_k-1][cb_i - (1 << (cb_k - 1))]);
          cb_p[cb_k][cb_i] = cb_p[cb_k-1][cb_i] & cb_p[cb_k-1][cb_i - (1 << (cb_k - 1))];
        end else begin
          cb_g[cb_k][cb_i] = cb_g[cb_k-1][cb_i];
          cb_p[cb_k][cb_i] = cb_p[cb_k-1][cb_i];
        end
      end
    end
    cb_cout = cb_g[6][63];
    cb_peq  = cb_p[6][63];                      // 全等（与进位无关）
`endif
  end

  // ---- S_ADD：sigl ± sigs（cin = sub_q）----
  logic [63:0] aa_bx, aa_sum;

  assign aa_bx = {7'h0, salg_q} ^ {64{sub_q}};

  // `+` 交由 DC 的算术映射：0.4 ns 档实测手写 6 级 Kogge-Stone 被映射成 ~38 级复合门
  // （`sl_q_reg → sumr_q_reg[56]` 0.36 / 38 级 setup 违例）；语义逐位等价（mod 2^64），
  // VERILATOR 分支原本即此式。
  always_comb begin : c_prefix_add
    automatic logic [64:0] s;
    s = {1'b0, 7'h0, sigl_q} + {1'b0, aa_bx} + 65'(sub_q);
    aa_sum = s[63:0];
  end

  // ---- S_RND：sumn + 8（b 恒为 64'd8、cin=0）----
  logic [63:0] rr_sum;

  // 同上：`sumn + 8` 用 `+`（进位链由 DC 做 carry-select），语义逐位相同。
  always_comb begin : c_prefix_rnd
    rr_sum = {7'h0, sumn_q} + 64'd8;
  end

  /* verilator lint_on UNUSEDSIGNAL */

  // =======================================================================
  // S_CMP 组合：解包字段 / 分类 / fclass / 幅值比较
  // =======================================================================
  logic        sa_n, sb_n;
  logic        aexp_all, bexp_all, aexp_zero, bexp_zero, afrac_zero, bfrac_zero;
  logic        a_nan, b_nan, a_snan, b_snan, a_inf, b_inf, a_den, a_zero, b_zero;
  logic [9:0]  fclass_c;
  logic        ltmag_c, gtmag_c, eqmag_c;
  logic [10:0] ea_n, eb_n;
  logic [56:0] fa_n, fb_n;

  assign sa_n = |(aun_q & k_signbit);
  assign sb_n = |(bun_q & k_signbit);
  assign amag = aun_q & k_magmask;
  assign bmag = bun_q & k_magmask;

  assign ltmag_c = !cb_cout;                 // amag < bmag（借位）
  assign eqmag_c = cb_peq;
  assign gtmag_c = cb_cout && !cb_peq;

  always_comb begin
    aexp_all   = ((aun_q & k_emask) == k_emask);
    bexp_all   = ((bun_q & k_emask) == k_emask);
    aexp_zero  = ((aun_q & k_emask) == 64'd0);
    bexp_zero  = ((bun_q & k_emask) == 64'd0);
    afrac_zero = ((aun_q & k_fracmask) == 64'd0);
    bfrac_zero = ((bun_q & k_fracmask) == 64'd0);
    a_nan  = aexp_all  && !afrac_zero;
    b_nan  = bexp_all  && !bfrac_zero;
    a_snan = a_nan && !(|(aun_q & k_fmsb));
    b_snan = b_nan && !(|(bun_q & k_fmsb));
    a_inf  = aexp_all  && afrac_zero;
    b_inf  = bexp_all  && bfrac_zero;
    a_zero = aexp_zero && afrac_zero;
    b_zero = bexp_zero && bfrac_zero;
    a_den  = aexp_zero && !afrac_zero;

    ea_n = '0; fa_n = '0; eb_n = '0; fb_n = '0;
    case (fmt_q)
      FMT_H: begin
        ea_n = 11'(aun_q[14:10]); fa_n = 57'(aun_q[9:0]);
        eb_n = 11'(bun_q[14:10]); fb_n = 57'(bun_q[9:0]);
      end
      FMT_BF: begin
        ea_n = 11'(aun_q[14:7]);  fa_n = 57'(aun_q[6:0]);
        eb_n = 11'(bun_q[14:7]);  fb_n = 57'(bun_q[6:0]);
      end
      FMT_S: begin
        ea_n = 11'(aun_q[30:23]); fa_n = 57'(aun_q[22:0]);
        eb_n = 11'(bun_q[30:23]); fb_n = 57'(bun_q[22:0]);
      end
      default: begin
        ea_n = aun_q[62:52];      fa_n = 57'(aun_q[51:0]);
        eb_n = bun_q[62:52];      fb_n = 57'(bun_q[51:0]);
      end
    endcase

    // RISC-V fclass（只用 a 侧，位序与 `fp_unpack` 一致）
    fclass_c = '0;
    if (a_nan)       fclass_c[a_snan ? 8 : 9] = 1'b1;
    else if (a_inf)  fclass_c[sa_n ? 0 : 7]    = 1'b1;
    else if (a_zero) fclass_c[sa_n ? 3 : 4]    = 1'b1;
    else if (a_den)  fclass_c[sa_n ? 2 : 5]    = 1'b1;
    else             fclass_c[sa_n ? 1 : 6]    = 1'b1;
  end

  // =======================================================================
  // S_HEAD 组合：排序 / 对阶量 / 有效位 / 特殊值 / 非算术结果
  // =======================================================================
  logic        swap, sb_e, sl_c, sub_c, arith_c, nv_c, special_c;
  logic        denl_c, dens_c;
  logic [10:0] el_c, es_c;
  logic [56:0] fl_c, fs_c, sigl_c, sigs_c;
  logic [12:0] sh_c;
  logic [5:0]  shn_c;
  logic [63:0] bun_e, zsp_c, na_val_c;
  logic [7:0]  stsp_c;
  logic        na_isint_c, na_nv_c, na_nan_c;
  logic        cmp_unord_c, cmp_bothz_c, cmp_eq_c, cmp_lt_c, cmp_le_c, cmp_res_c;

  always_comb begin
    // 有效 b：FP_SUB 通过翻转 b 的符号位实现（与生成核 b_op_w 完全一致）
    bun_e = bun_q ^ ((op_q == FP_SUB) ? k_signbit : 64'd0);
    sb_e  = sb_n ^ (op_q == FP_SUB);

    swap  = ltmag_q;
    sl_c  = swap ? sb_e : sa_n;
    sub_c = sa_n ^ sb_e;                       // 生成核内部的 sub = sa ^ b'.sign
    el_c  = swap ? eb_q : ea_q;
    es_c  = swap ? ea_q : eb_q;
    fl_c  = swap ? fb_q : fa_q;
    fs_c  = swap ? fa_q : fb_q;

    denl_c = (el_c == 11'd0) && (fl_c != 57'd0);
    dens_c = (es_c == 11'd0) && (fs_c != 57'd0);

    // {隐藏位, 尾数} << 3：隐藏位在 SB，结果占 [SB+3:3]
    sigl_c = (fl_c | (denl_c ? 57'd0 : k_hbit)) << 3;
    sigs_c = (fs_c | (dens_c ? 57'd0 : k_hbit)) << 3;

    // 对阶量 sh = el - es - (denl ^ dens)，下界 0、上界 AB
    sh_c = {2'd0, el_c} - {2'd0, es_c} - 13'(denl_c ^ dens_c);
    if (sh_c[12])                 shn_c = 6'd0;
    else if (sh_c > {7'd0, k_ab}) shn_c = k_ab;
    else                          shn_c = sh_c[5:0];

    arith_c = (op_q == FP_ADD) || (op_q == FP_SUB);
    nv_c    = a_snan | b_snan | (a_inf & b_inf & sub_c);

    // ---- 特殊值（NaN / Inf / 零操作数）：结果已是最终位型 ----
    special_c = 1'b0;
    zsp_c     = 64'd0;
    stsp_c    = 8'h00;
    if (a_nan | b_nan) begin
      special_c = 1'b1;
      zsp_c     = k_canon;
      stsp_c    = 8'h04;
    end else if (a_inf | b_inf) begin
      special_c = 1'b1;
      if (a_inf & b_inf & sub_c) begin
        stsp_c = 8'h04;
        zsp_c  = k_canon;
      end else begin
        stsp_c = 8'h02;
        zsp_c  = (ltmag_q ? bun_e : aun_q) & ~k_fracmask;
      end
    end else if ((es_c == 11'd0) && (fs_c == 57'd0)) begin
      // 较小操作数为零 ⇒ 结果 = 较大操作数（两者皆零则 ±0，RDN 取 -0）
      special_c = 1'b1;
      if ((el_c == 11'd0) && (fl_c == 57'd0)) begin
        stsp_c = 8'h01;
        zsp_c  = (sub_c ? (rnd_q == 3'd3) : sa_n) ? k_signbit : 64'd0;
      end else begin
        stsp_c = 8'h00;
        zsp_c  = swap ? bun_e : aun_q;
      end
    end

    // ---- 非算术结果（min/max/cmp/sgnj/fclass/fmv）----
    cmp_unord_c = anan_q | bnan_q;
    cmp_bothz_c = azero_q & bzero_q;
    cmp_eq_c    = !cmp_unord_c && (cmp_bothz_c || (eqmag_q && (sa_n == sb_n)));
    cmp_lt_c    = !cmp_unord_c && !cmp_bothz_c &&
                  ((sa_n != sb_n) ? sa_n : (sa_n ? gtmag_q : ltmag_q));
    cmp_le_c    = cmp_lt_c | cmp_eq_c;
    cmp_res_c   = (cmp_sel_q == 2'd0) ? cmp_eq_c :
                  (cmp_sel_q == 2'd1) ? cmp_lt_c : cmp_le_c;

    na_val_c   = 64'd0;
    na_isint_c = 1'b0;
    na_nv_c    = 1'b0;
    na_nan_c   = 1'b0;
    case (op_q)
      FP_MIN, FP_MAX: begin
        // max2 的 sel（b > a，key 序，-0 < +0）：符号不同时 a 为负即 b>a；
        // 同为正比幅值（b>a ⇔ |b|>|a| ⇔ ltmag），同为负则相反（⇔ gtmag）。
        na_val_c = ((sa_n ^ sb_n) ? sa_n : (sa_n ? gtmag_q : ltmag_q))
                     ? ((op_q == FP_MAX) ? bun_q : aun_q)
                     : ((op_q == FP_MAX) ? aun_q : bun_q);
        if (anan_q & bnan_q) begin na_val_c = k_canon; na_nan_c = 1'b1; end
        else if (anan_q)     begin na_val_c = bun_q;  end
        else if (bnan_q)     begin na_val_c = aun_q;  end
        na_nv_c = asnan_q | bsnan_q;
      end
      FP_SGNJ, FP_SGNJN, FP_SGNJX: begin
        na_val_c = (aun_q & ~k_signbit) |
                   (((op_q == FP_SGNJ)  ? sb_n :
                     (op_q == FP_SGNJN) ? ~sb_n : (sa_n ^ sb_n)) ? k_signbit : 64'd0);
      end
      FP_CMP: begin
        na_isint_c  = 1'b1;
        na_val_c[0] = cmp_res_c;
        // F §11.6：FEQ 只有 sNaN 置 NV；FLT/FLE 任一 NaN 置 NV
        na_nv_c = (cmp_sel_q == 2'd0) ? (asnan_q | bsnan_q) : (anan_q | bnan_q);
      end
      FP_CLASS: begin
        na_isint_c = 1'b1;
        na_val_c   = {54'h0, fclass_q};
      end
      FP_MV_XF: begin
        na_isint_c = 1'b1;
        case (fmt_q)
          FMT_S:   na_val_c = {{32{araw_q[31]}}, araw_q[31:0]};
          FMT_D:   na_val_c = araw_q;
          default: na_val_c = {{48{araw_q[15]}}, araw_q[15:0]};
        endcase
      end
      FP_MV_FX: begin
        na_val_c = araw_q & k_vmask;
      end
      default: ;
    endcase
  end

  // =======================================================================
  // S_ALO / S_AHI 组合：对阶移位（拆低 3 bit + 8 的倍数）
  // =======================================================================
  logic [2:0]  alo_n;
  logic [5:0]  ahi_n;
  logic [56:0] alo_mask, ahi_mask, alo_sig, ahi_sig, salg_c;
  logic        sticky_lo, sticky_hi, sticky_c, asticky_c;

  always_comb begin
    alo_n     = shn_q[2:0];
    alo_mask  = (57'd1 << alo_n) - 57'd1;
    sticky_lo = |(sigs_q & alo_mask);
    alo_sig   = sigs_q >> alo_n;

    ahi_n     = {shn_q[5:3], 3'b000};
    ahi_mask  = (57'd1 << ahi_n) - 57'd1;
    sticky_hi = |(alo_sig & ahi_mask);
    ahi_sig   = alo_sig >> ahi_n;

    sticky_c  = sticky_lo | sticky_hi;
    asticky_c = sticky_c;
    salg_c    = ahi_sig | (sticky_c ? 57'd1 : 57'd0);
  end

  // =======================================================================
  // S_FIX 组合：位宽溢出修正 + 前导零上半
  // =======================================================================
  logic        ovf_c, sticky_f_c;
  logic [56:0] sumf_c;
  /* verilator lint_off UNUSEDSIGNAL */  // 每级窗口缩小一半：lznN 的高位是本级已判定的零
  logic [63:0] lzn0, lzn1, lzn2, lzn3;   // 前导零在 64 位窗口上数（sum 高位补 0）

  logic [10:0] expof_c;
  logic [6:0]  lzc_p_c;
  logic [7:0]  lzy_c;

  always_comb begin
    ovf_c      = |(sum_q & k_ovfbit);
    sticky_f_c = ovf_c ? (sticky_q | sum_q[0]) : sticky_q;
    sumf_c     = ovf_c ? {1'b0, sum_q[56:1]} : sum_q;
    sumf_c[0]  = sumf_c[0] | (ovf_c ? sticky_f_c : 1'b0);
    expof_c    = expo_q + 11'(ovf_c);

    // 前导零上半：64 位窗口、6 级二分的前 3 级
    lzn0 = {7'h0, sumf_c};
    lzc_p_c = 7'd0;
    if (!(|lzn0[63:32])) begin lzn1 = {32'h0, lzn0[31:0]}; lzc_p_c = 7'd32; end
    else                     lzn1 = {32'h0, lzn0[63:32]};
    if (!(|lzn1[31:16])) begin lzn2 = {48'h0, lzn1[15:0]}; lzc_p_c = lzc_p_c + 7'd16; end
    else                     lzn2 = {48'h0, lzn1[31:16]};
    if (!(|lzn2[15:8]))  begin lzn3 = {56'h0, lzn2[7:0]};  lzc_p_c = lzc_p_c + 7'd8;  end
    else                    lzn3 = {56'h0, lzn2[15:8]};
    lzy_c = lzn3[7:0];
  end
  /* verilator lint_on UNUSEDSIGNAL */

  // =======================================================================
  // S_LZC 组合：前导零下半 + 规格化量（clamp 到 expo-1）
  // =======================================================================
  logic [6:0]  lz_c;
  logic [7:0]  lzy4_c;
  logic [1:0]  lzy5_c;
  logic [12:0] nrmd_c, em1_c;
  logic [5:0]  norm_c;

  always_comb begin
    lz_c   = {1'b0, lzc_p_q, 3'b000};
    lzy4_c = lzy_q;
    // 每级「取非零的那一半并右对齐到低位」；取低位那一半时才累加移位数
    if (|lzy4_c[7:4]) lzy4_c = {4'h0, lzy4_c[7:4]};
    else begin lzy4_c = {4'h0, lzy4_c[3:0]}; lz_c = lz_c + 7'd4; end
    if (|lzy4_c[3:2]) lzy5_c = lzy4_c[3:2];
    else begin lzy5_c = lzy4_c[1:0]; lz_c = lz_c + 7'd2; end
    if (!lzy5_c[1]) lz_c = lz_c + (lzy5_c[0] ? 7'd1 : 7'd2);

    nrmd_c = {6'd0, lz_c} - {7'd0, k_lzbase};
    em1_c  = {2'd0, expof_q} - 13'd1;
    if (nrmd_c[12] || em1_c[12]) norm_c = 6'd0;
    else if (nrmd_c > em1_c)     norm_c = em1_c[5:0];
    else                         norm_c = nrmd_c[5:0];
  end

  // =======================================================================
  // S_NRM / S_RND 组合
  // =======================================================================
  logic [56:0] sumn_c, sumr_c;
  logic        hb_c, inex_c, inc_c;
  // 结果指数改在本拍（S_NRM）从已寄存的 expof_q/norm_q 相减：原在 S_LZC 拍
  // 与「lz 计数 → clamp」串成一条 11 lv 链（实测 0.3310），拆开后两拍各 ~5 lv。
  // S_RND 采样 expon_q 的时点不变 ⇒ 值逐位相同。
  logic [10:0] expon_n;

  always_comb begin
    sumn_c  = sumf_q << norm_q;
    expon_n = expof_q - 11'(norm_q);
    hb_c    = |(sumn_q & k_hbmask);

    inex_c = sumn_q[2] | (sumn_q[1:0] != 2'b00) | asticky_q;
    case (rnd_q)
      3'd0:    inc_c = sumn_q[2] && ((sumn_q[1:0] != 2'b00) || sticky_q || sumn_q[3]);
      3'd1:    inc_c = 1'b0;
      3'd2:    inc_c = !sl_q && (sumn_q[2] || (sumn_q[1:0] != 2'b00) || asticky_q);
      3'd4:    inc_c = sumn_q[2];                       // A-227 RMM：tie 也进
      default: inc_c = sl_q && (sumn_q[2] || (sumn_q[1:0] != 2'b00) || asticky_q);
    endcase
    sumr_c = inc_c ? rr_sum[56:0] : sumn_q;
  end

  // =======================================================================
  // S_PACK 组合：字段装配 / 装箱 / fflags（完成拍，组合出写回）
  // =======================================================================
  /* verilator lint_off UNUSEDSIGNAL */  // 按格式只取 m 的低 SB 位（D 才用满 52）
  function automatic logic [63:0] fp_pack(input logic s, input logic [10:0] e,
                                          input logic [56:0] m);
    case (fmt_q)
      FMT_H:   return {48'h0, s, e[4:0], m[9:0]};
      FMT_BF:  return {48'h0, s, e[7:0], m[6:0]};
      FMT_S:   return {32'h0, s, e[7:0], m[22:0]};
      default: return {s, e[10:0], m[51:0]};
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic        ovf2_c;
  logic [56:0] sump_c, mant_p_c, mant_s_c;
  logic [10:0] expop_c, ep_c, expf_c;
  logic [63:0] z_p_c, zf_c;
  /* verilator lint_off UNUSEDSIGNAL */  // stf_c 只把 NX/OF/UF/DZ 四位映射进 fflags
  logic [7:0]  st_p_c, stf_c;
  logic        fracnz_c;
  logic [4:0]  fl_c2;

  always_comb begin
    ovf2_c   = |(sumr_q & k_ovfbit);
    sump_c   = ovf2_c ? {1'b0, sumr_q[56:1]} : sumr_q;
    expop_c  = expor_q + 11'(ovf2_c);
    mant_p_c = (sump_c >> 3) & k_fmask;
    mant_s_c = (sumn_q >> 3) & k_fmask;

    z_p_c    = 64'd0;
    st_p_c   = 8'h00;
    expf_c   = 11'd0;
    fracnz_c = 1'b0;

    ep_c     = expop_c;
    stf_c    = st_p_c;
    fl_c2    = 5'd0;
    zf_c     = 64'd0;

    if (zero_q) begin
      z_p_c    = (sub_q ? (rnd_q == 3'd3) : sa_n) ? k_signbit : 64'd0;
      st_p_c   = 8'h01;
      fracnz_c = 1'b0;
    end else if (!hb_q) begin
      // 次正规结果（与生成核一致：此分支不做舍入）
      z_p_c    = fp_pack(sl_q, 11'd0, mant_s_c);
      st_p_c   = ((sticky_q || (sumn_q[2:0] != 3'b000)) ? 8'h20 : 8'h00);
      if (mant_s_c == 57'd0) st_p_c = st_p_c | 8'h01;
      fracnz_c = (mant_s_c != 57'd0);
    end else begin
      st_p_c = inex_q ? 8'h20 : 8'h00;
      if (expop_c >= k_allexp) begin
        st_p_c = 8'h30;
        if ((rnd_q == 3'd0) || (rnd_q == 3'd4) ||
            ((rnd_q == 3'd2) && !sl_q) || ((rnd_q == 3'd3) && sl_q)) begin
          z_p_c    = fp_pack(sl_q, k_allexp, 57'd0);
          st_p_c   = 8'h32;
          expf_c   = k_allexp;
          fracnz_c = 1'b0;
        end else begin
          z_p_c    = fp_pack(sl_q, k_allexp - 11'd1, k_fmask);
          expf_c   = k_allexp - 11'd1;
          fracnz_c = 1'b1;
        end
      end else begin
        ep_c     = (expop_c == 11'd0) ? 11'd1 : expop_c;
        z_p_c    = fp_pack(sl_q, ep_c, mant_p_c);
        expf_c   = ep_c;
        fracnz_c = (mant_p_c != 57'd0);
      end
    end

    // 特殊值优先（NaN / Inf / 零操作数）
    if (special_q) begin
      z_p_c    = zsp_q;
      st_p_c   = stsp_q;
      expf_c   = (|(zsp_q & k_emask)) ? 11'd1 : 11'd0;
      fracnz_c = ((zsp_q & k_fracmask) != 64'd0);
    end

    // 次正规标志收尾（与生成核逐字一致）
    if ((expf_c == 11'd0) && fracnz_c) stf_c = st_p_c | 8'h08;
    else if (expf_c != 11'd0)          stf_c = st_p_c & 8'hf7;
    else                               stf_c = st_p_c;

    fl_c2        = 5'd0;
    fl_c2[FF_NV] = nv_q;
    fl_c2[FF_NX] = stf_c[5];
    fl_c2[FF_OF] = stf_c[4];
    fl_c2[FF_UF] = stf_c[3] & stf_c[5];
    fl_c2[FF_DZ] = stf_c[7];

    zf_c = arith_q ? (stf_c[2] ? fp_box(fp_fmt_e'(fmt_q), k_canon)
                              : fp_box(fp_fmt_e'(fmt_q), z_p_c))
                   : (na_isint_q ? na_val_q
                                 : fp_box(fp_fmt_e'(fmt_q),
                                          na_nan_q ? k_canon : na_val_q));
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // =======================================================================
  // 写回（组合；唯一完成拍 = S_PACK）
  // =======================================================================
  // 完成拍：算术族 = S_PACK（第 10 步）；非算术族 = S_FAST（第 3 步，结果在 S_HEAD 已成）
  logic done_c;
  assign done_c = arith_q ? (step_q == S_PACK) : (step_q == S_FAST);

  always_comb begin
    wb_o          = '0;
    wb_o.valid    = busy_q && done_c && !kill_q;
    wb_o.is_int   = arith_q ? 1'b0 : na_isint_q;
    wb_o.data     = zf_c;
    wb_o.dst_preg = dst_preg_q;
    wb_o.rob_tag  = rob_tag_q;
    wb_o.fflags   = '0;
    if (arith_q) wb_o.fflags = fl_c2;
    else         wb_o.fflags[FF_NV] = na_nv_q;
  end

  assign busy_o = busy_q;

  // =======================================================================
  // 时序：单条在飞状态机（accept → S_CMP … → S_PACK）
  // =======================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      busy_q <= 1'b0;
      kill_q <= 1'b0;
      step_q <= 4'd0;
      op_q <= '0; fmt_q <= FMT_S; cmp_sel_q <= '0; rnd_q <= '0;
      dst_preg_q <= '0; rob_tag_q <= '0;
      aun_q <= '0; bun_q <= '0; araw_q <= '0;
      ea_q <= '0; eb_q <= '0; fa_q <= '0; fb_q <= '0;
      anan_q <= 1'b0; asnan_q <= 1'b0; azero_q <= 1'b0;
      bnan_q <= 1'b0; bsnan_q <= 1'b0; bzero_q <= 1'b0;
      fclass_q <= '0; ltmag_q <= 1'b0; gtmag_q <= 1'b0; eqmag_q <= 1'b0;
      arith_q <= 1'b0; special_q <= 1'b0; sl_q <= 1'b0; sub_q <= 1'b0; nv_q <= 1'b0;
      zsp_q <= '0; stsp_q <= '0; el_q <= '0; sigl_q <= '0; sigs_q <= '0; shn_q <= '0;
      na_val_q <= '0; na_isint_q <= 1'b0; na_nv_q <= 1'b0; na_nan_q <= 1'b0;
      salg_q <= '0; sticky_q <= 1'b0; asticky_q <= 1'b0; sum_q <= '0; zero_q <= 1'b0;
      expo_q <= '0; sumf_q <= '0; expof_q <= '0; lzc_p_q <= '0; lzy_q <= '0;
      sumn_q <= '0; expon_q <= '0; norm_q <= '0; hb_q <= 1'b0;
      sumr_q <= '0; expor_q <= '0; inex_q <= 1'b0;
    end else if (accept) begin
      busy_q     <= 1'b1;
      kill_q     <= 1'b0;
      step_q     <= S_CMP;
      op_q       <= req_i.op;
      fmt_q      <= req_i.fmt;
      cmp_sel_q  <= req_i.cmp_sel;
      rnd_q      <= {req_i.rm_rmm, req_i.rm_hw};
      dst_preg_q <= req_i.dst_preg;
      rob_tag_q  <= req_i.rob_tag;
      aun_q      <= aun_n;
      bun_q      <= bun_n;
      araw_q     <= req_i.src1;
    end else if (busy_q) begin
      // I-68：flush 只取消在飞项的写回，迭代照走（与 FDSU 同）
      if (flush_i && fp_tag_younger(rob_tag_q, flush_tag_i))
        kill_q <= 1'b1;

      if (done_c) busy_q <= 1'b0;
      else        step_q <= step_q + 4'd1;

      case (step_q)
        // ---- 分类 + 幅值比较 ----
        S_CMP: begin
          ea_q     <= ea_n;
          eb_q     <= eb_n;
          fa_q     <= fa_n;
          fb_q     <= fb_n;
          anan_q   <= a_nan;
          asnan_q  <= a_snan;
          azero_q  <= a_zero;
          bnan_q   <= b_nan;
          bsnan_q  <= b_snan;
          bzero_q  <= b_zero;
          fclass_q <= fclass_c;
          ltmag_q  <= ltmag_c;
          gtmag_q  <= gtmag_c;
          eqmag_q  <= eqmag_c;
        end
        // ---- 排序 / 对阶量 / 特殊值 / 非算术结果 ----
        S_HEAD: begin
          el_q       <= el_c;
          sl_q       <= sl_c;
          sub_q      <= sub_c;
          arith_q    <= arith_c;
          nv_q       <= nv_c;
          special_q  <= special_c;
          zsp_q      <= zsp_c;
          stsp_q     <= stsp_c;
          sigl_q     <= sigl_c;
          sigs_q     <= sigs_c;
          shn_q      <= shn_c;
          na_val_q   <= na_val_c;
          na_isint_q <= na_isint_c;
          na_nv_q    <= na_nv_c;
          na_nan_q   <= na_nan_c;
        end
        // ---- 对阶移位低 3 位 ----
        // 非算术族在这一拍**已经完成**（done_c=1）：下面两条赋值写进的是马上要被
        // 下一笔 accept 覆盖的寄存器，不影响写回结果；保留是为了不给状态机加分支。
        S_ALO: begin
          salg_q   <= alo_sig;
          sticky_q <= sticky_lo;
        end
        // ---- 对阶移位高位 + sticky 汇总 ----
        S_AHI: begin
          salg_q    <= salg_c;
          sticky_q  <= sticky_c;
          asticky_q <= asticky_c;
        end
        // ---- 57 位加/减 ----
        S_ADD: begin
          sum_q  <= aa_sum[56:0];
          expo_q <= el_q;
        end
        // ---- 位宽溢出修正 + 前导零上半 ----
        S_FIX: begin
          sumf_q   <= sumf_c;
          expof_q  <= expof_c;
          sticky_q <= sticky_f_c;
          zero_q   <= (sum_q == 57'd0);
          lzc_p_q  <= lzc_p_c[5:3];
          lzy_q    <= lzy_c;
        end
        // ---- 前导零下半 + 规格化量 ----
        S_LZC: begin
          norm_q  <= norm_c;
        end
        // ---- 规格化左移（+ 结果指数相减）----
        S_NRM: begin
          sumn_q  <= sumn_c;
          expon_q <= expon_n;
        end
        // ---- 舍入 ----
        S_RND: begin
          sumr_q  <= sumr_c;
          expor_q <= expon_q;
          inex_q  <= inex_c;
          hb_q    <= hb_c;
        end
        default: ;
      endcase
    end
  end

endmodule
