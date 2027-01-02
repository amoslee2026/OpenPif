// openpif_fp_mul_pipe.sv — 乘法族：radix-4 Booth + 3:2 CSA 压缩树 + 末级单 CPA
//
// 职责
//   FMUL.{h,bf,s,d} 的**全流水**执行单元（每拍可接收一条）。本文件只做
//   「Booth 编码 → 部分积压缩 → 精确乘积」，之后的**前导零/规格化/次正规/舍入/
//   装箱**交给与 FMA 共用的 `openpif_fp_nr_pipe`（5 级），保证两条通路只有一份
//   舍入实现。
//
//   级序（每级只有一次宽操作）：
//     E1  accept：解包/分类/指数和/Booth 编码（27×3 bit）+ 负行常数 + 部分积行生成
//     E2  CSA L1..L3（28 行 → 19 → 13 → 9 行）
//     E3  CSA L4..L7（9 → 6 → 4 → 3 → 2 行）
//     E4  末级单 CPA（106 位 Kogge-Stone）→ 精确乘积 + 基指数
//     （`openpif_fp_nr_pipe`：前导零×2 → 桶形 → 次正规右移 → 舍入 → 装箱）
//
// 关键不变量
//   - **精确乘积口径与迭代版逐位相同**：E1..E4 计算的是
//     `Σ_j (±pp_j) mod 2^106`（负 Booth 位 = 全宽取反、再由常数补偿行补回
//     每个负行的 -1），因为 `siga·sigb < 2^106`，低 106 位即精确值；高位补 0 与
//     旧实现 `acc_q[127:0]` 逐位一致 ⇒ 下游逐位等价。
//   - **全流水、无在飞限制**：`busy_o` 恒 0，写口预约（`fp_occ`，下标 = 延迟-2）
//     保证同一拍不会有两条写回抢同一端口。
//   - `flush_i` 逐级按 tag 清 valid（本文件两级 + `nr_pipe` 内五级）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FMUL 拍数）/§3.3（fflags、NaN）
// @spec-ref spec/design/microarch/fpu_vector.md §3.5（flush 取消）
// @spec-ref spec/design/fpu_structure_ref.md（R-01：CSA 树 / 末级单 CPA）
// @agent-caution E2/E3 的压缩层级不能合并（7 级 CSA + CPA 会让单级超 0.5 ns 预算）。
// @agent-caution 声明必须写在首个使用点之前：DC 的 SV parser 不接受模块级前向
//   引用（VER-956，I-235）。
// @agent-caution H/BF/S 的未装箱输入（填充区不是全 1）按规范 qNaN 处理，与
//   `openpif_fp_unpack` 的 `data_o` 口径一致（NaN 传播不置 NV）。

/* verilator lint_off UNUSEDSIGNAL */  // `fp_stage_t` 是各族共用载体：乘法族不消费
  // cmp_sel / int_signed / int_w / dst_fmt / neg_* / src3
module openpif_fp_mul_pipe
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
  // 几何常量
  // =======================================================================
  localparam int MW   = 106;   // 乘积工作域：53×53 < 2^106
  localparam int ND   = 27;    // radix-4 Booth 位数（D 宽通吃四格式）
  localparam int NROW = 28;    // 部分积行数 = ND + 1（负行常数补偿行）

  // =======================================================================
  // 流水控制载荷（E1..E4）
  // =======================================================================
  typedef struct packed {
    logic [1:0]        fmt;
    logic [2:0]        rnd;       // {rm_rmm, rm_hw}
    logic [PREG_W-1:0] dst_preg;
    logic [ROB_W-1:0]  rob_tag;
    logic              sign;
    logic              nv;
    logic [1:0]        sp;        // 0 无 / 1 NaN 结果 / 2 Inf 结果 / 3 零结果
    logic signed [14:0] erb;      // 基指数 ea+eb+KB（accept 拍算好，随载荷走；
                                  //   原在 E4 现算——15 bit 加法被 DC 映成行波，
                                  //   c4[fmt]→u_nr/s1_erb 实测 0.3291）
    logic [63:0]       spval;
  } mk_ctl_t;

  mk_ctl_t c1, c2, c3, c4;
  logic    v1, v2, v3, v4;

  // =======================================================================
  // E1：accept —— 解包 / 分类 / 指数和 / Booth 编码（全部用 req_i.fmt 的常量）
  // =======================================================================
  logic accept;
  assign accept = req_valid_i;

  logic [3:0]  a_eb;
  logic [63:0] a_vmask, a_signbit, a_fracmask, a_emask;

  always_comb begin
    case (req_i.fmt)
      FMT_H:  begin a_eb = 4'd5;  a_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_BF: begin a_eb = 4'd8;  a_vmask = 64'h0000_0000_0000_FFFF; end
      FMT_S:  begin a_eb = 4'd8;  a_vmask = 64'h0000_0000_FFFF_FFFF; end
      default: begin a_eb = 4'd11; a_vmask = {64{1'b1}}; end
    endcase
    a_signbit  = a_vmask ^ (a_vmask >> 1);
    a_fracmask = a_vmask >> (a_eb + 4'd1);
    a_emask    = (a_vmask >> 1) & ~a_fracmask;
  end

  logic [63:0] aun_n, bun_n;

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

  logic        aexp_all, bexp_all, aexp_zero, bexp_zero, afrac_zero, bfrac_zero;
  logic        a_nan, b_nan, a_snan, b_snan, a_inf, b_inf, a_zero, b_zero;
  logic        nv_c;
  logic [1:0]  sp_c;
  logic [63:0] spval_c;
  logic [10:0] ea_c, eb_c;
  logic [52:0] siga_c, sigb_c;
  logic [63:0] infv_c, zerov_c, othsig_c;

  always_comb begin
    aexp_all   = ((aun_n & a_emask) == a_emask);
    bexp_all   = ((bun_n & a_emask) == a_emask);
    aexp_zero  = ((aun_n & a_emask) == 64'd0);
    bexp_zero  = ((bun_n & a_emask) == 64'd0);
    afrac_zero = ((aun_n & a_fracmask) == 64'd0);
    bfrac_zero = ((bun_n & a_fracmask) == 64'd0);
    a_nan  = aexp_all  && !afrac_zero;
    b_nan  = bexp_all  && !bfrac_zero;
    a_inf  = aexp_all  && afrac_zero;
    b_inf  = bexp_all  && bfrac_zero;
    a_zero = aexp_zero && afrac_zero;
    b_zero = bexp_zero && bfrac_zero;
    // sNaN：尾数的最高位（quiet 位）为 0
    a_snan = a_nan && !(|(aun_n & (a_fracmask & ~(a_fracmask >> 1))));
    b_snan = b_nan && !(|(bun_n & (a_fracmask & ~(a_fracmask >> 1))));

    nv_c = a_snan | b_snan | (a_inf & b_zero) | (a_zero & b_inf);

    ea_c = 11'd0; eb_c = 11'd0; siga_c = 53'd0; sigb_c = 53'd0;
    case (req_i.fmt)
      FMT_H: begin
        ea_c = (aun_n[14:10] == 5'd0) ? 11'd1 : {6'd0, aun_n[14:10]};
        eb_c = (bun_n[14:10] == 5'd0) ? 11'd1 : {6'd0, bun_n[14:10]};
        siga_c = {{42{1'b0}}, (aun_n[14:10] != 5'd0), aun_n[9:0]};
        sigb_c = {{42{1'b0}}, (bun_n[14:10] != 5'd0), bun_n[9:0]};
      end
      FMT_BF: begin
        ea_c = (aun_n[14:7] == 8'd0) ? 11'd1 : {3'd0, aun_n[14:7]};
        eb_c = (bun_n[14:7] == 8'd0) ? 11'd1 : {3'd0, bun_n[14:7]};
        siga_c = {{45{1'b0}}, (aun_n[14:7] != 8'd0), aun_n[6:0]};
        sigb_c = {{45{1'b0}}, (bun_n[14:7] != 8'd0), bun_n[6:0]};
      end
      FMT_S: begin
        ea_c = (aun_n[30:23] == 8'd0) ? 11'd1 : {3'd0, aun_n[30:23]};
        eb_c = (bun_n[30:23] == 8'd0) ? 11'd1 : {3'd0, bun_n[30:23]};
        siga_c = {{29{1'b0}}, (aun_n[30:23] != 8'd0), aun_n[22:0]};
        sigb_c = {{29{1'b0}}, (bun_n[30:23] != 8'd0), bun_n[22:0]};
      end
      default: begin
        ea_c = (aun_n[62:52] == 11'd0) ? 11'd1 : aun_n[62:52];
        eb_c = (bun_n[62:52] == 11'd0) ? 11'd1 : bun_n[62:52];
        siga_c = {(aun_n[62:52] != 11'd0), aun_n[51:0]};
        sigb_c = {(bun_n[62:52] != 11'd0), bun_n[51:0]};
      end
    endcase

    // ---- 特殊值：Inf / 零结果直接由操作数位型给出（含符号）----
    infv_c   = (a_inf ? aun_n : bun_n) & (a_emask | a_signbit);
    othsig_c = (a_inf ? bun_n : aun_n) & a_signbit;
    zerov_c  = ((a_zero ? aun_n : bun_n) & a_signbit) ^
               ((a_zero ? bun_n : aun_n) & a_signbit);

    sp_c    = 2'd0;
    spval_c = 64'd0;
    if (a_nan | b_nan)      begin sp_c = 2'd1; spval_c = 64'd0;      end  // 占位，装箱用 canon
    else if (a_inf & b_zero || a_zero & b_inf) begin sp_c = 2'd1; spval_c = 64'd0; end
    else if (a_inf | b_inf) begin sp_c = 2'd2; spval_c = infv_c ^ othsig_c; end
    else if (a_zero | b_zero) begin sp_c = 2'd3; spval_c = zerov_c;  end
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

  // 负行常数补偿：Σ_j [neg_j & nz_j]（见文件头「精确乘积口径」）
  //   写成**显式平衡树**（每级操作数减半）：原 `for (…) nneg_c = nneg_c + 1` 被 DC 串成
  //   纹波——0.4 ns 档 `req_i[fmt] → s1_r_reg[27]`（第 27 行就是这 5 位计数）上实测
  //   4 个 FA 串联（0.0516+0.0272+0.0313+0.0363 = 0.146 ns），是 mul 在该口径的限幅级。
  //   语义完全相同（各 neg 标志之和，0..27）。
  logic [4:0] nneg_c;
  logic [ND-1:0] neg_v;
  logic [1:0]    nn_a [0:13];
  logic [2:0]    nn_b [0:6];
  logic [3:0]    nn_c [0:3];
  logic [4:0]    nn_d [0:1];

  always_comb begin
    for (int j = 0; j < ND; j = j + 1)
      neg_v[j] = dg_c[3*j+2] & (dg_c[3*j +: 2] != 2'b00);

    for (int i = 0; i < 13; i = i + 1)        // 27 → 14
      nn_a[i] = {1'b0, neg_v[2*i]} + {1'b0, neg_v[2*i+1]};
    nn_a[13] = {1'b0, neg_v[26]};

    for (int i = 0; i < 7; i = i + 1)         // 14 → 7
      nn_b[i] = {1'b0, nn_a[2*i]} + {1'b0, nn_a[2*i+1]};

    for (int i = 0; i < 3; i = i + 1)         // 7 → 4
      nn_c[i] = {1'b0, nn_b[2*i]} + {1'b0, nn_b[2*i+1]};
    nn_c[3] = {1'b0, nn_b[6]};

    for (int i = 0; i < 2; i = i + 1)         // 4 → 2
      nn_d[i] = {1'b0, nn_c[2*i]} + {1'b0, nn_c[2*i+1]};

    nneg_c = 5'(nn_d[0] + nn_d[1]);           // 2 → 1（≤27，5 位足够）
  end

  // 基指数 `ea+eb+KB`（KB = 127 − bias − 2·SB），accept 拍算好随载荷走
  //（H/BF/S/D 的 KB = 92 / −14 / −46 / −1000，与旧 E4 口径逐位一致）
  logic signed [14:0] kb1_c;
  logic signed [14:0] erb_c;

  always_comb begin
    case (req_i.fmt)
      FMT_H:   kb1_c = 15'sd92;
      FMT_BF:  kb1_c = -15'sd14;
      FMT_S:   kb1_c = -15'sd46;
      default: kb1_c = -15'sd1000;
    endcase
    erb_c = $signed({3'd0, 12'(ea_c) + 12'(eb_c)}) + kb1_c;
  end

  // ---- E1 级寄存器：只打 Booth 码 / 被乘数有效数 / 负行计数 ----
  //   行生成（28 行 × 106 bit 的移位 + 取反）挪回 E2，与 CSA L1..L3 同拍：
  //   0.4 ns 档实测 E1 的限幅锥是 `req_i[fmt] → s1_r_reg[*]`（unpack → Booth → 负行
  //   平衡树 → 行生成，127 个 setup 违例端点），而 E2（3 级 CSA）余量很大。
  //   代价：s1_r 的 28×106 触发器换成 53+81+5 bit ⇒ 面积大幅下降。
  logic [52:0] s1_siga;
  logic [80:0] s1_dg;
  logic [4:0]  s1_nneg;
  logic        kill_in;

  always_comb begin
    kill_in = flush_i && fp_tag_younger(req_i.rob_tag, flush_tag_i);
  end

  // ---- E2 拍组合：部分积行生成（28 行，从 s1_* 寄存器算）----
  logic [MW-1:0] rw0 [0:NROW-1];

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

  // =======================================================================
  // E2：CSA L1..L3（28 行 → 19 → 13 → 9 行）
  // =======================================================================
  logic [MW-1:0] rw1 [0:18];
  logic [MW-1:0] rw2 [0:12];
  logic [MW-1:0] rw3 [0:8];

  // 3:2 压缩：s = a^b^c，co = maj(a,b,c) << 1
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

  // =======================================================================
  // E4：末级单 CPA（carry-save (psum,pcar) 合成一次 MW 位加法）
  //   0.4 ns 档实测：手写 7 级 Kogge-Stone 被 DC 映射成 ~35 级复合门
  //   （`s3_pcar → s4_prod` 0.35，setup 违例 15 端点）；改用 `+` 交给 DC 的算术映射，
  //   语义逐位等价（mod 2^MW；(a^b)+2(a&b) = a+b，VERILATOR 分支原本即此式）。
  // =======================================================================
  logic [MW-1:0] cp_sum;

  always_comb begin
    cp_sum = s3_psum + s3_pcar;
  end

  // ---- E4 级寄存器 ----
  logic [127:0] s4_prod;

  // 基指数已在 accept 拍算好、随 c1..c4 载荷走（E4 不再现算 15 bit 加法）

  // =======================================================================
  // 共用「规格化 → 舍入 → 装箱」流水
  // =======================================================================
  openpif_fp_nr_pipe u_nr (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .valid_i(v4),
      .tag_i(1'b0),
      .fmt_i(c4.fmt),
      .rnd_i(c4.rnd),
      .dst_preg_i(c4.dst_preg),
      .rob_tag_i(c4.rob_tag),
      .sign_i(c4.sign),
      .nv_i(c4.nv),
      .sp_i(c4.sp),
      .spval_i(c4.spval),
      .erb_i(c4.erb),
      .frame_i(s4_prod),
      .sticky_i(1'b0),
      .wb_o(wb_o),
      /* verilator lint_off PINCONNECTEMPTY */  // 本族不用侧带
      .tag_o());
      /* verilator lint_on PINCONNECTEMPTY */

  // 全流水：每拍可接收一条（写口冲突由 fpu_top 的 `fp_occ` 排除）
  assign busy_o = 1'b0;

  // =======================================================================
  // flush（本文件两级）
  // =======================================================================
  logic kill1, kill2, kill3;

  assign kill1 = flush_i && fp_tag_younger(c1.rob_tag, flush_tag_i);
  assign kill2 = flush_i && fp_tag_younger(c2.rob_tag, flush_tag_i);
  assign kill3 = flush_i && fp_tag_younger(c3.rob_tag, flush_tag_i);

  // =======================================================================
  // 流水寄存器
  // =======================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0;
      c1 <= '0; c2 <= '0; c3 <= '0; c4 <= '0;
      s1_siga <= '0; s1_dg <= '0; s1_nneg <= '0;
      for (int r = 0; r < 9; r = r + 1) s2_r[r] <= '0;
      s3_psum <= '0; s3_pcar <= '0; s4_prod <= '0;
    end else begin
      v1 <= accept && !kill_in;
      v2 <= v1 && !kill1;
      v3 <= v2 && !kill2;
      v4 <= v3 && !kill3;

      if (accept) begin
        c1.fmt      <= req_i.fmt;
        c1.rnd      <= {req_i.rm_rmm, req_i.rm_hw};
        c1.dst_preg <= req_i.dst_preg;
        c1.rob_tag  <= req_i.rob_tag;
        c1.sign     <= ((aun_n & a_signbit) != 64'd0) ^ ((bun_n & a_signbit) != 64'd0);
        c1.nv       <= nv_c;
        c1.sp       <= sp_c;
        c1.erb      <= erb_c;
        c1.spval    <= spval_c;
        s1_siga <= siga_c;
        s1_dg   <= dg_c;
        s1_nneg <= nneg_c;
      end

      // ---- E2 载荷（行生成 + CSA L1..L3）----
      if (v1) begin
        c2 <= c1;
        s2_r[0] <= rw3[0]; s2_r[1] <= rw3[1]; s2_r[2] <= rw3[2];
        s2_r[3] <= rw3[3]; s2_r[4] <= rw3[4]; s2_r[5] <= rw3[5];
        s2_r[6] <= rw3[6]; s2_r[7] <= rw3[7]; s2_r[8] <= rw3[8];
      end

      // ---- E3 载荷（CSA L4..L7）----
      if (v2) begin
        c3 <= c2;
        s3_psum <= l7_sum;
        s3_pcar <= l7_car;
      end

      // ---- E4 载荷（末级 CPA）----
      if (v3) begin
        c4 <= c3;
        s4_prod <= {{(128-MW){1'b0}}, cp_sum};
      end
    end
  end

endmodule
