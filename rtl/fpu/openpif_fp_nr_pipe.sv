// openpif_fp_nr_pipe.sv — 乘法/FMA 共用的「规格化 → 舍入 → 装箱」流水（5 级）
//
// 职责
//   把「定帧乘积/和」+ 基指数 变成 fp 写回：前导零（2 级）、左对齐定帧（1 级）、
//   次正规右移（1 级）、5 种舍入 + 上溢（1 级）、装箱/fflags（组合）。
//
//   级序：
//     S1  前导零上半（128 位窗口的 64/32/16/8 四级）
//     S2  前导零下半（4/2/1）+ 结果指数 + tiny
//     S3  左对齐到定帧（128 位桶形，7 级 mux）
//     S4  次正规右移（1..128，含 sticky）
//     S5  5 种舍入模式 → 定帧加 1（128 位 Kogge-Stone）+ 上溢判定
//     （组合）字段装配/装箱/fflags → wb_o
//
// 入口契约（调用方负责）
//   - `frame_i[127:0]`：**定帧序号**——隐藏位在 bit 127 的归一化由本单元做
//     （左对齐），调用方只需保证低 106 位放着精确值、高位为 0。
//   - `erb_i`：**减前导零之前**的结果指数（15 bit signed）。本单元算
//     `er = erb_i - lz`；乘法族传 `ea+eb+k_kb`，FMA 传 `E_max + bias + 127`。
//   - `sticky_i`：调用方在更低位丢掉的 sticky（FMA 的加数对齐用；乘法族恒 0）。
//     它与本单元 S4 自己产生的 sticky 相或，**不**注入到 frame 的最低位，
//     避免「+1 进位链」把舍入位改掉。
//   - `sp_i`：0 正常 / 1 NaN 结果（规范 qNaN）/ 2 Inf 结果（`spval_i`）/ 3 零结果。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（fflags、NaN、上溢）
// @agent-caution 舍入位号 `k_lpos/k_gpos` 由「隐藏位固定在 bit 127」导出；S3 的
//   左移量与 S4 的右移量都必须保持这个约定，否则舍入位置整体错位。
// @agent-caution `er <= 0`（tiny）要在 **S3 之前**判定（用未右移的指数），
//   S4 的右移量 `1-er` 也用同一个 er；两者不一致会产生次正规错 1 ulp。

module openpif_fp_nr_pipe
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
(
    input  logic                clk_i,
    input  logic                rst_n_i,
    input  logic                flush_i,
    input  logic [ROB_W-1:0]    flush_tag_i,

    input  logic                valid_i,
    input  logic                tag_i,       // 侧带 1 bit：随 5 级一起走（CVT 用来分早期/晚期口）
    input  logic [1:0]          fmt_i,
    input  logic [2:0]          rnd_i,       // {rm_rmm, rm_hw}
    input  logic [PREG_W-1:0]   dst_preg_i,
    input  logic [ROB_W-1:0]    rob_tag_i,
    input  logic                sign_i,
    input  logic                nv_i,
    input  logic [1:0]          sp_i,
    input  logic [63:0]         spval_i,
    input  logic signed [14:0]  erb_i,
    input  logic [127:0]        frame_i,
    input  logic                sticky_i,

    output fp_wb_t              wb_o,
    output logic                tag_o
);

  typedef struct packed {
    logic [1:0]        fmt;
    logic [2:0]        rnd;
    logic [PREG_W-1:0] dst_preg;
    logic [ROB_W-0:0]  unused_pad;   // 占位：保持结构宽度可读（恒 0）
    logic [ROB_W-1:0]  rob_tag;
    logic              sign;
    logic              nv;
    logic [1:0]        sp;
    logic [63:0]       spval;
  } nr_ctl_t;

  /* verilator lint_off UNUSEDSIGNAL */  // 载荷逐级前送，中途级的字段按需消费
  nr_ctl_t c1, c2, c3, c4, c5;
  /* verilator lint_on UNUSEDSIGNAL */
  logic    t1, t2, t3, t4, t5;
  logic    v1, v2, v3, v4, v5;

  // =======================================================================
  // 定帧常量
  //   S5（舍入）的组合逻辑在 **c4** 有效的拍运行，装箱（S5 之后的组合）在
  //   **c5** 有效的拍运行 ⇒ 两拍各自译码一次，不能共用一份（差一拍会让舍入
  //   用成上一条指令的舍入模式/格式，逐向量对拍实测 80330/808320 错）。
  // =======================================================================
  logic [6:0]  k4_gpos, k4_lpos;
  logic [10:0] k4_maxexp;

  always_comb begin
    case (c4.fmt)
      FMT_H:  k4_maxexp = 11'd31;
      FMT_BF: k4_maxexp = 11'd255;
      FMT_S:  k4_maxexp = 11'd255;
      default:k4_maxexp = 11'd2047;
    endcase
    case (c4.fmt)
      FMT_H:   k4_gpos = 7'd116;
      FMT_BF:  k4_gpos = 7'd119;
      FMT_S:   k4_gpos = 7'd103;
      default: k4_gpos = 7'd74;
    endcase
    k4_lpos = k4_gpos + 7'd1;
  end

  logic [5:0]  k5_sb;
  logic [10:0] k5_maxexp, k5_maxfin;
  logic [63:0] k5_canon;
  logic [6:0]  k5_lpos;

  always_comb begin
    case (c5.fmt)
      FMT_H:  begin k5_sb = 6'd10; k5_maxexp = 11'd31;  end
      FMT_BF: begin k5_sb = 6'd7;  k5_maxexp = 11'd255; end
      FMT_S:  begin k5_sb = 6'd23; k5_maxexp = 11'd255; end
      default:begin k5_sb = 6'd52; k5_maxexp = 11'd2047; end
    endcase
    k5_maxfin = k5_maxexp - 11'd1;
    k5_canon  = fp_canon_nan(fp_fmt_e'(c5.fmt));
    k5_lpos   = 7'd127 - {1'b0, k5_sb};
  end

  // =======================================================================
  // S1 组合：前导零上半（128 位窗口）
  //   原实现把 64/32/16/8 四级**串**起来：每级先做宽 OR（64 位 OR ≈ 3 级）再
  //   mux 窗口，累计 ≈14 级。改为：16 个字节非零标志**并行**（每字节 8 位 OR）+
  //   标志树给出最高非零字节号，数据窗口 mux 与标志树**并行**推进 ⇒ ≈7 级。
  //   语义逐位不变：lzp = 8×(高位连续零字节数)，lzw = 最高非零字节。
  // =======================================================================
  logic [6:0]   lzp_c;
  logic [7:0]   lzw_c;
  logic [15:0]  bz;        // 每字节非零标志
  logic         z_hi8;     // 高 8 字节内有非零
  logic         z_hi4;
  logic         z_hi2;
  logic         z_hi1;
  /* verilator lint_off UNUSEDSIGNAL */  // g8[0]（最低字节标志）不参与：末级无条件取低字节，
  // 与原实现 `if (!|lz_w3[15:8]) lzw = lz_w3[7:0]` 逐位一致（零帧时取到的就是 0）。
  logic [7:0]   g8;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]  w64;       // 与标志树并行推进的数据窗口
  logic [31:0]  w32;
  logic [15:0]  w16;
  logic [3:0]   ibyte;     // 最高非零字节号（15 = MSB 字节）

  always_comb begin
    for (int k = 0; k < 16; k = k + 1) bz[k] = |frame_i[8*k +: 8];

    z_hi8 = |bz[15:8];
    g8    = z_hi8 ? bz[15:8] : bz[7:0];
    w64   = z_hi8 ? frame_i[127:64] : frame_i[63:0];

    z_hi4 = |g8[7:4];
    w32   = z_hi4 ? w64[63:32] : w64[31:0];

    z_hi2 = z_hi4 ? (|g8[7:6]) : (|g8[3:2]);
    w16   = z_hi2 ? w32[31:16] : w32[15:0];
    z_hi1 = z_hi4 ? (z_hi2 ? g8[7] : g8[5])
                  : (z_hi2 ? g8[3] : g8[1]);
    lzw_c = z_hi1 ? w16[15:8] : w16[7:0];

    ibyte = {z_hi8, z_hi4, z_hi2, z_hi1};
    lzp_c = {3'd0, (4'hF - ibyte)} << 3;   // 8×(15 − ibyte) = 高位连续零比特数
  end

  // ---- S1 级寄存器 ----
  logic [6:0]         s1_lzp;
  logic [7:0]         s1_lzw;
  logic [127:0]       s1_frame;
  logic signed [14:0] s1_erb;
  logic               s1_sticky;

  // =======================================================================
  // S2 组合：前导零下半（4/2/1）+ 结果指数 + tiny
  // =======================================================================
  logic [7:0]         lz_c;
  logic [3:0]         lz_u4;
  logic [1:0]         lz_u2;
  logic               lz_z4, lz_z2, lz_z1;
  logic [7:0]         lz_w4, lz_w2, lz_w1;
  logic signed [14:0] er_c;
  logic               tiny_c;

  // 三级「取非零半窗」的权重 +1/2/4 原写成 3 次串行 `lz_c = lz_c + k`（各占一级 8 bit
  // 加法，是 0.4 ns 档 `s1_lzw → s2_er` 的限幅锥）。权重由半窗零标志给出，
  // 与窗口 mux 并行 ⇒ 改成一次多操作数加（DC 建 4:2 压缩树）。语义逐位不变。
  always_comb begin
    lz_z4  = !(|s1_lzw[7:4]);
    lz_u4  = lz_z4 ? s1_lzw[3:0] : s1_lzw[7:4];
    lz_z2  = !(|lz_u4[3:2]);
    lz_u2  = lz_z2 ? lz_u4[1:0] : lz_u4[3:2];
    lz_z1  = !lz_u2[1];

    lz_w4  = lz_z4 ? 8'd4 : 8'd0;
    lz_w2  = lz_z2 ? 8'd2 : 8'd0;
    lz_w1  = lz_z1 ? (lz_u2[0] ? 8'd1 : 8'd2) : 8'd0;
    lz_c   = {1'b0, s1_lzp} + lz_w4 + lz_w2 + lz_w1;

    er_c   = s1_erb - $signed({7'd0, lz_c});
    tiny_c = (er_c <= 15'sd0);
  end

  // ---- S2 级寄存器 ----
  // s2_lz 复制 4 份（每份只喂一个 32 位输出切片的桶形 select）：移位量每 bit
  // 扇出 ~128，单份寄存器会被综合成长 buffer 链（实测 S2→S3 0.3327）。四份值
  // 相同，compile_ultra 的寄存器合并会把它们并回一份 ⇒ (* keep *) 阻止合并。
  (* keep *) logic [6:0] s2_lz_q [0:3];
  logic [127:0]       s2_frame;
  logic signed [14:0] s2_er;
  logic               s2_tiny;
  logic               s2_sticky;

  // =======================================================================
  // S3 组合：左对齐到定帧（128 位桶形；按 32 位切片 × 各一份 s2_lz_q，
  //   每片 4 级 4:1/2:1 mux——原 7 级串行 2:1，数据路径 7 lv → 4 lv）
  // =======================================================================
  logic [127:0] nrm_c;

  generate
    for (genvar gs = 0; gs < 4; gs = gs + 1) begin : g_lbarrel
      /* verilator lint_off UNUSEDSIGNAL */  // 每片只取自己的 32 位输出，其余位裁剪
      logic [127:0] ba0, ba1, ba2, ba3;
      /* verilator lint_on UNUSEDSIGNAL */
      always_comb begin
        ba0 = (s2_lz_q[gs][1:0] == 2'd3) ? (s2_frame << 3)
            : (s2_lz_q[gs][1:0] == 2'd2) ? (s2_frame << 2)
            : (s2_lz_q[gs][1:0] == 2'd1) ? (s2_frame << 1)
            : s2_frame;
        ba1 = (s2_lz_q[gs][3:2] == 2'd3) ? (ba0 << 12)
            : (s2_lz_q[gs][3:2] == 2'd2) ? (ba0 << 8)
            : (s2_lz_q[gs][3:2] == 2'd1) ? (ba0 << 4)
            : ba0;
        ba2 = (s2_lz_q[gs][5:4] == 2'd3) ? (ba1 << 48)
            : (s2_lz_q[gs][5:4] == 2'd2) ? (ba1 << 32)
            : (s2_lz_q[gs][5:4] == 2'd1) ? (ba1 << 16)
            : ba1;
        ba3 = s2_lz_q[gs][6] ? (ba2 << 64) : ba2;
        nrm_c[32*gs +: 32] = ba3[32*gs +: 32];
      end
    end
  endgenerate

  // ---- S3 拍组合：次正规右移量的译码（原在 S4 拍从 s3_er 现算）----
  //   前移到 S3 拍（用 s2_er）：S4 只剩纯右移桶形 + sticky，砍掉
  //   「比较 + 选择」这 ~4 级；shv 与帧同拍寄存，行为逐位不变。
  logic [7:0] shv3_c;

  always_comb begin
    if (s2_er >= 15'sd1)          shv3_c = 8'd0;
    else if (s2_er <= -15'sd127)  shv3_c = 8'd128;
    else                          shv3_c = 8'(15'sd1 - s2_er);
  end

  // ---- S3 级寄存器 ----
  logic [127:0]       s3_frm;
  logic signed [14:0] s3_er;
  logic               s3_tiny;
  logic               s3_sticky;
  logic [7:0]         s3_shv;

  // =======================================================================
  // S4 组合：次正规右移（1..128，含 sticky）
  //   sticky 与 7 级桶形**并行**：丢弃区 = s3_frm[shv-1:0] ⇒ 16 个字节 OR
  //   （每字节 8 位，并行）+ 边界字节部分掩码 + shz 时的全字 OR。
  //   原实现把「每级丢掉的那片」串在每级移位之后累加（7×2 级 AND-OR ≈14 级），
  //   0.4 ns 平铺口径下是 fpu_top 的限幅级（`s3_shv_reg → s4_fsb_reg` 0.3395）。
  // =======================================================================
  logic [7:0]   shv_c;
  logic [127:0] sh2_c;
  logic         shz_c, stk_all_c;
  logic [15:0]  s4bo_c;     // 每字节 OR
  logic [3:0]   s4bx_c;     // 边界字节号
  logic [15:0]  s4bm_c;     // 边界以下的完整字节掩码
  logic [7:0]   s4bv_c;     // 边界字节内容
  logic [7:0]   s4bp_c;     // 边界字节内被丢弃的低位掩码

  always_comb begin
    // 右移量在 S3 拍已译码寄存（s3_shv）
    shv_c = s3_shv;

    sh2_c = s3_frm;
    if (shv_c[0]) sh2_c = sh2_c >> 1;
    if (shv_c[1]) sh2_c = sh2_c >> 2;
    if (shv_c[2]) sh2_c = sh2_c >> 4;
    if (shv_c[3]) sh2_c = sh2_c >> 8;
    if (shv_c[4]) sh2_c = sh2_c >> 16;
    if (shv_c[5]) sh2_c = sh2_c >> 32;
    if (shv_c[6]) sh2_c = sh2_c >> 64;
    shz_c = shv_c[7];
    sh2_c = shz_c ? 128'd0 : sh2_c;

    for (int k = 0; k < 16; k = k + 1) s4bo_c[k] = |(s3_frm[8*k +: 8]);
    s4bx_c = shv_c[6:3];
    s4bm_c = 16'((16'd1 << s4bx_c) - 16'd1);
    s4bv_c = 8'd0;
    for (int k = 0; k < 16; k = k + 1) if (s4bx_c == 4'(k)) s4bv_c = s3_frm[8*k +: 8];
    s4bp_c = 8'(8'd1 << shv_c[2:0]) - 8'd1;

    stk_all_c = (|(s4bo_c & s4bm_c)) |
                (|(s4bv_c & s4bp_c)) |
                (shz_c ? (|s3_frm) : 1'b0);
    // 本级右移丢掉的位：按生成核口径**注入 frame 最低位**（与旧实现逐位一致）；
    // 调用方在更低位丢掉的 sticky（FMA 的加数对齐）不注入，留在 s4_sticky 里与
    // 舍入级的低位 sticky 相或 —— 否则「+1」进位链会改掉 guard/round 位。
    sh2_c[0] = sh2_c[0] | stk_all_c;
  end

  // ---- S4 级寄存器 ----
  logic [127:0]       s4_fsb;
  logic signed [14:0] s4_er;
  logic               s4_tiny;
  logic               s4_sticky;

  // =======================================================================
  // S5 组合：5 种舍入模式 → 定帧加 1 + 上溢判定
  //   进位网与 `inc_c` **解耦**：加法器恒加 1 ulp（B 口常量由 `fmt` 提前译码），
  //   舍入与否在加法器之后二选一 ⇒ guard/sticky 的长 OR 树与进位网并行，
  //   不再串在它前面（0.4 ns 档 `s4_fsb → s5_erf` 0.3452 的成因）。
  // =======================================================================
  logic         guard_c, lsb_c, stk_r_c, inc_c, nx_c;
  logic [127:0] inc_val, ra_a, ra_b, ra_p0, ra_g0, ra_sum;
  logic         ra_cout;
  logic [127:0] ra_p [0:7];
  logic [127:0] ra_g [0:7];
  integer       ra_k, ra_i;

  always_comb begin
    guard_c = s4_fsb[k4_gpos];
    lsb_c   = s4_fsb[k4_lpos];
    stk_r_c = (|(s4_fsb & ((128'd1 << k4_gpos) - 128'd1))) | s4_sticky;
    nx_c    = guard_c | stk_r_c;
    case (c4.rnd[1:0])
      2'd0:    inc_c = guard_c & (stk_r_c | lsb_c);        // RNE
      2'd1:    inc_c = 1'b0;                               // RTZ
      2'd2:    inc_c = !c4.sign & nx_c;                    // RUP
      default: inc_c = c4.sign & nx_c;                     // RDN
    endcase
    if (c4.rnd[2]) inc_c = guard_c;                        // RMM（A-227）
    inc_val = (128'd1 << k4_lpos);   // 1 ulp = 尾数 LSB（guard 在 lpos-1）

    ra_a = s4_fsb;
    // 无条件加 1 ulp，inc_c 在**加法器之后**二选一（见下方 frn_r_c）：
    //   inc_c 依赖 guard/lsb/stk_r 的长 OR 树，若先选 B 口再进 128 位加法器，
    //   这条 OR 树就串在进位网前面（0.4 ns 档实测 `s4_fsb → s5_erf` 0.3452）。
    //   加法器与 inc_c 无关 ⇒ 与 sticky 树并行，末端多一级二选一，净省 ~6 级。
    ra_b = inc_val;
  end

  always_comb begin : c_radd
`ifdef VERILATOR
    // 仿真专用等价模型：一次 129 bit 加法得 sum/cout。
    begin
      automatic logic [128:0] r = {1'b0, ra_a} + {1'b0, ra_b};
      ra_sum  = r[127:0];
      ra_cout = r[128];
    end
`else
    ra_p0 = ra_a ^ ra_b;
    ra_g0 = ra_a & ra_b;
    ra_p[0] = ra_p0;
    ra_g[0] = ra_g0;
    for (ra_k = 1; ra_k <= 7; ra_k = ra_k + 1) begin
      for (ra_i = 0; ra_i < 128; ra_i = ra_i + 1) begin
        if (ra_i >= (1 << (ra_k - 1))) begin
          ra_g[ra_k][ra_i] = ra_g[ra_k-1][ra_i] |
                             (ra_p[ra_k-1][ra_i] & ra_g[ra_k-1][ra_i - (1 << (ra_k - 1))]);
          ra_p[ra_k][ra_i] = ra_p[ra_k-1][ra_i] & ra_p[ra_k-1][ra_i - (1 << (ra_k - 1))];
        end else begin
          ra_g[ra_k][ra_i] = ra_g[ra_k-1][ra_i];
          ra_p[ra_k][ra_i] = ra_p[ra_k-1][ra_i];
        end
      end
    end
    ra_sum  = ra_p0 ^ {ra_g[7][126:0], 1'b0};
    ra_cout = ra_g[7][127];
`endif
  end

  logic [128:0]       frn_r_c;
  logic signed [14:0] er_f_c;
  logic               of_c;
  logic [1:0]         spf_c;

  always_comb begin
    // inc_c=0 ⇒ 原帧（cout 必为 0）；inc_c=1 ⇒ 加法器结果（含进位到 bit128）
    frn_r_c = inc_c ? {ra_cout, ra_sum} : {1'b0, s4_fsb};
    er_f_c  = s4_er + (frn_r_c[128] ? 15'sd1 : 15'sd0);
    if (frn_r_c[128]) frn_r_c = frn_r_c >> 1;
    // 上溢与精确性无关；溢出同时置 NX。
    of_c   = (er_f_c >= $signed({4'd0, k4_maxexp}));
    spf_c  = 2'd0;
    // 溢出取 Inf 还是最大有限由「舍入方向是否远离零」决定。
    if (of_c) begin
      case (c4.rnd[1:0])
        2'd0:    spf_c = 2'd1;
        2'd1:    spf_c = 2'd2;
        2'd2:    spf_c = c4.sign ? 2'd2 : 2'd1;
        default: spf_c = c4.sign ? 2'd1 : 2'd2;
      endcase
      if (c4.rnd[2]) spf_c = 2'd1;   // RMM 视为 RNE
    end
  end

  // ---- S5 级寄存器 ----
  logic [127:0]       s5_frn;
  logic signed [14:0] s5_erf;
  logic               s5_nx, s5_uf, s5_of;
  logic [1:0]         s5_spf;

  // =======================================================================
  // 组合：字段装配 / 装箱 / fflags（完成拍）
  // =======================================================================
  logic [63:0] pk_c;
  logic [51:0] frac_c;
  logic [4:0]  fl_c;
  logic [10:0] efld_c;

  always_comb begin
    frac_c = 52'((s5_frn[127:0] >> k5_lpos) & ((128'd1 << k5_sb) - 128'd1));
    efld_c = 11'd0;
    if (s5_of && s5_spf == 2'd1) begin
      efld_c = k5_maxexp;                           // Inf
      frac_c = 52'd0;
    end else if (s5_of && s5_spf == 2'd2) begin
      efld_c = k5_maxfin;                           // 最大有限
      frac_c = (52'd1 << k5_sb) - 52'd1;
    end else if (s5_erf <= 15'sd0) begin
      efld_c = s5_frn[127] ? 11'd1 : 11'd0;         // 进位到隐藏位 ⇒ 最小正规
      if (s5_frn[127]) frac_c = 52'd0;
    end else begin
      efld_c = s5_erf[10:0];
    end

    pk_c = '0;
    case (c5.fmt)
      FMT_H:   pk_c[15:0] = {c5.sign, efld_c[4:0],  frac_c[9:0]};
      FMT_BF:  pk_c[15:0] = {c5.sign, efld_c[7:0],  frac_c[6:0]};
      FMT_S:   pk_c[31:0] = {c5.sign, efld_c[7:0],  frac_c[22:0]};
      default: pk_c[63:0] = {c5.sign, efld_c[10:0], frac_c[51:0]};
    endcase

    fl_c = '0;
    fl_c[FF_NV] = c5.nv;
    fl_c[FF_NX] = s5_nx | s5_of;
    fl_c[FF_OF] = s5_of;
    fl_c[FF_UF] = s5_uf;
  end

  logic [63:0] out_val;

  always_comb begin
    case (c5.sp)
      2'd0:    out_val = pk_c;
      2'd1:    out_val = k5_canon;
      2'd2:    out_val = c5.spval;
      default: out_val = c5.spval;
    endcase
  end

  always_comb begin
    wb_o          = '0;
    wb_o.valid    = v5;
    wb_o.is_int   = 1'b0;
    wb_o.dst_preg = c5.dst_preg;
    wb_o.rob_tag  = c5.rob_tag;
    wb_o.data     = fp_box(fp_fmt_e'(c5.fmt), out_val);
    wb_o.fflags   = 5'd0;
    if (c5.sp == 2'd0)      wb_o.fflags = fl_c;
    else if (c5.sp == 2'd1) wb_o.fflags[FF_NV] = c5.nv;
  end

  // =======================================================================
  // flush：逐级按 tag 清 valid
  // =======================================================================
  logic kill1, kill2, kill3, kill4;

  assign kill1 = flush_i && fp_tag_younger(c1.rob_tag, flush_tag_i);
  assign kill2 = flush_i && fp_tag_younger(c2.rob_tag, flush_tag_i);
  assign kill3 = flush_i && fp_tag_younger(c3.rob_tag, flush_tag_i);
  assign kill4 = flush_i && fp_tag_younger(c4.rob_tag, flush_tag_i);

  // =======================================================================
  // 流水寄存器
  // =======================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0; v5 <= 1'b0;
      t1 <= 1'b0; t2 <= 1'b0; t3 <= 1'b0; t4 <= 1'b0; t5 <= 1'b0;
      c1 <= '0; c2 <= '0; c3 <= '0; c4 <= '0; c5 <= '0;
      s1_lzp <= '0; s1_lzw <= '0; s1_frame <= '0; s1_erb <= '0; s1_sticky <= 1'b0;
      s2_lz_q[0] <= '0; s2_lz_q[1] <= '0; s2_lz_q[2] <= '0; s2_lz_q[3] <= '0;
      s2_frame <= '0; s2_er <= '0; s2_tiny <= 1'b0; s2_sticky <= 1'b0;
      s3_frm <= '0; s3_er <= '0; s3_tiny <= 1'b0; s3_sticky <= 1'b0;
      s3_shv <= '0;
      s4_fsb <= '0; s4_er <= '0; s4_tiny <= 1'b0; s4_sticky <= 1'b0;
      s5_frn <= '0; s5_erf <= '0; s5_nx <= 1'b0; s5_uf <= 1'b0;
      s5_of <= 1'b0; s5_spf <= '0;
    end else begin
      v1 <= valid_i && !(flush_i && fp_tag_younger(rob_tag_i, flush_tag_i));
      v2 <= v1 && !kill1;
      v3 <= v2 && !kill2;
      v4 <= v3 && !kill3;
      v5 <= v4 && !kill4;

      t1 <= tag_i;
      t2 <= t1;
      t3 <= t2;
      t4 <= t3;
      t5 <= t4;

      // ---- S1 ----
      if (valid_i) begin
        c1.fmt      <= fmt_i;
        c1.rnd      <= rnd_i;
        c1.dst_preg <= dst_preg_i;
        c1.rob_tag  <= rob_tag_i;
        c1.sign     <= sign_i;
        c1.nv       <= nv_i;
        c1.sp       <= sp_i;
        c1.spval    <= spval_i;
        s1_lzp      <= lzp_c;
        s1_lzw      <= lzw_c;
        s1_frame    <= frame_i;
        s1_erb      <= erb_i;
        s1_sticky   <= sticky_i;
      end

      // ---- S2 ----
      if (v1) begin
        c2        <= c1;
        s2_lz_q[0] <= lz_c[6:0];
        s2_lz_q[1] <= lz_c[6:0];
        s2_lz_q[2] <= lz_c[6:0];
        s2_lz_q[3] <= lz_c[6:0];
        s2_frame  <= s1_frame;
        s2_er     <= er_c;
        s2_tiny   <= tiny_c;
        s2_sticky <= s1_sticky;
      end

      // ---- S3 ----
      if (v2) begin
        c3        <= c2;
        s3_frm    <= nrm_c;
        s3_er     <= s2_er;
        s3_tiny   <= s2_tiny;
        s3_sticky <= s2_sticky;
        s3_shv    <= shv3_c;
      end

      // ---- S4 ----
      if (v3) begin
        c4        <= c3;
        s4_fsb    <= sh2_c;
        s4_er     <= s3_er;
        s4_tiny   <= s3_tiny;
        s4_sticky <= s3_sticky;
      end

      // ---- S5 ----
      if (v4) begin
        c5      <= c4;
        s5_frn  <= frn_r_c[127:0];
        s5_erf  <= er_f_c;
        s5_nx   <= nx_c;
        s5_uf   <= s4_tiny & nx_c;
        s5_of   <= of_c;
        s5_spf  <= spf_c;
      end
    end
  end

  assign tag_o = t5;

endmodule
