// openpif_fp_sqrt_seq.sv — 多拍 restoring 开方（时序核）
//
// 职责
//   把 `rtl/gen/Pif_fp_sqrt_dr_<SIG>_<EXP>_1` 的**整条组合锥**换成逐拍迭代：
//   原核在单个 always @* 里跑 `NR = SIG+2` 次「移位 + 减/选」，实测 fpu 块
//   0.400 ns 下单拍 491 级 / 4.6 ns（见 reports/experiment/block-recheck-20261208.md §3），
//   任何工艺都收不住。本模块保持**同一算法、同一位置、同一舍入分支**，只把
//   每次迭代做成一个时钟周期，因此结果与原组合核逐位相同（等价性由
//   `verification/tb/unit/fpu` 的 400+ sqrt 向量 + 边界向量对拍保证）。
//
// 流水（accept 拍记 0）
//   拍 0        ：预归约（前导零计数 → kreg、指数重定标 → eunb/zs0、rad = kreg<<sh）
//   拍 1..NIT   ：迭代，每拍 2 个根位（NIT = ceil(NR/2) ⇒ D 27 拍、S 13、H 6、BF 5）
//   拍 NIT+1    ：舍入 / 归一化 / 装箱（原本在组合核末尾的一段）
//   拍 NIT+2    ：`ready` 高、`z`/`status` 有效
//   即 accept → 结果 = NIT + 2 拍（D 29、S 15、H 8、BF 7）。调用侧
//   `openpif_fdsu` 的完成游标必须与 `NIT + 2` 同步（见那里的 SQRT_CYC_*）。
//
// 与组合核的等价要点（别「优化」掉）
//   - 迭代前先做 `{rem[NR:0], rad[top-:2]}` 的**截断**再做比较（原核 reg 宽 NR+2）。
//   - `trial = {root, 2'b01}`，命中时 `root = {root[NR-2:0], 1'b1}`。
//   - `zs0 <= 0`（次正规）时 `xv = root>>1` 且 sticky 含 `root[0]`。
//   - `zex` 为负数（下溢）时清零，但 `tiny` 用清零**之前**的低位判。
//   - NaN/±inf/±0/负输入四类特殊路径不进入迭代，直接给原核的那组常量。
//
// 单条在飞：`start` 单拍；`busy` 由调用侧游标管，本核不反压。
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（FDIV/FSQRT 多拍）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（NV/NX 与次正规口径）

module openpif_fp_sqrt_seq #(
    parameter int SIG_WIDTH     = 52,
    parameter int EXP_WIDTH     = 11,
    parameter bit USE_DENORMALS = 1'b1
) (
    input  logic                         clk,
    input  logic                         rst_n,
    input  logic                         enable,
    input  logic                         start,
    input  logic [EXP_WIDTH+SIG_WIDTH:0] a,
    input  logic [2:0]                   rnd_mode,
    output logic [EXP_WIDTH+SIG_WIDTH:0] z,
    output logic [7:0]                   status,
    output logic                         ready
);

  localparam int SB    = SIG_WIDTH;
  localparam int EB    = EXP_WIDTH;
  localparam int FPW   = SB + EB + 1;
  localparam int NR    = SB + 2;                  // 根寄存器位数 = 迭代步数
  localparam int NIT   = (NR + 1) / 2;            // 迭代拍数（每拍 2 步）
  localparam int RADC  = 2 * NR;                  // 被开方数移位寄存器位数
  localparam int BIASI = (1 << (EB - 1)) - 1;

  localparam logic [EB-1:0] ALLEXP = {EB{1'b1}};

  localparam logic [1:0] S_IDLE = 2'd0;
  localparam logic [1:0] S_ITER = 2'd1;
  localparam logic [1:0] S_FIN  = 2'd2;
  localparam logic [1:0] S_OUT  = 2'd3;

  // =======================================================================
  // 状态与迭代寄存器
  // =======================================================================
  logic [1:0]         st_q;
  logic signed [7:0]  i_q;          // 当前步下标（NR-1 .. 0），每拍减 2
  logic [RADC-1:0]    rad_q;
  logic [NR-1:0]      root_q;
  logic [NR+1:0]      rem_q;
  logic signed [31:0] zs0_q;
  logic [2:0]         rnd_q;
  logic               sq_q;         // 结果符号位（= 输入的 sa）
  logic               sp_v_q;
  logic [FPW-1:0]     sp_z_q;
  logic [7:0]         sp_st_q;
  logic [FPW-1:0]     z_q;
  logic [7:0]         st8_q;

  // 迭代的组合中间量（每拍 2 步，显式展开；不用循环/数组，避免工具对
  // 「变量下标数组」推断成存储体）
  logic [NR+1:0]      w1, t1, rem1, rem_n;
  logic [NR-1:0]      root1, root_n;
  logic [RADC-1:0]    rad1, rad_n;
  logic [NR+1:0]      w2, t2;
  integer             lz, eunb, sh;

  // =======================================================================
  // 输入分类（与原核逐字对应）
  // =======================================================================
  logic          sa;
  logic [EB-1:0] ea;
  logic [SB-1:0] fa;
  logic          a_nan, a_inf, a_den, a_zero, a_zeff, a_neg;

  assign sa    = a[FPW-1];
  assign ea    = a[FPW-2 -: EB];
  assign fa    = a[SB-1:0];
  assign a_nan = (ea == ALLEXP) && (fa != '0);
  assign a_inf = (ea == ALLEXP) && (fa == '0);
  assign a_den = (ea == '0) && (fa != '0);
  assign a_zero = (ea == '0) && (fa == '0);
  assign a_zeff = a_zero || (a_den && (USE_DENORMALS == 1'b0));
  assign a_neg = sa && (a_inf || !a_zeff);

  // =======================================================================
  // 特殊路径（NaN / ±inf / ±0 / 负输入）：不迭代，原核常量
  // =======================================================================
  logic [FPW-1:0] sp_z;
  logic [7:0]     sp_st;
  logic           sp_v;

  always_comb begin
    sp_z  = '0;
    sp_st = 8'h00;
    sp_v  = 1'b1;
    if (a_nan || a_neg) begin
      sp_st = 8'h04;
      if (a_nan) sp_z = {sa, ALLEXP, 1'b1, fa[SB-2:0]};
      else       sp_z = {1'b1, ALLEXP, 1'b1, {(SB-1){1'b0}}};
    end else if (a_inf) begin
      sp_st = 8'h02;
      sp_z  = {sa, ALLEXP, {SB{1'b0}}};
    end else if (a_zeff) begin
      sp_st = 8'h01;
      sp_z  = {sa, {EB{1'b0}}, {SB{1'b0}}};
    end else begin
      sp_v = 1'b0;
    end
  end

  // =======================================================================
  // 预归约（accept 拍组合，寄存器落下）
  //   mreg 规格化：kreg = mreg << lz；rad = kreg << sh；zs0 = eunb' + BIASI
  // =======================================================================
  logic [SB:0]        mreg;
  logic [SB:0]        kreg;
  logic [RADC-1:0]    rad_pre;
  logic signed [31:0] zs0_pre;

  always_comb begin
    mreg    = (ea == '0) ? {1'b0, fa} : {1'b1, fa};
    eunb    = {{(32-EB){1'b0}}, ea};               // 显式 0 扩展进 integer（= ea-BIASI-SB）
    eunb    = (ea == '0) ? (1 - BIASI - SB) : (eunb - BIASI - SB);
    lz      = SB + 1;
    for (int i = 0; i <= SB; i = i + 1)
      if (mreg[i]) lz = SB - i;                    // 最高置位 → kreg 的 MSB 落在 SB
    kreg    = mreg << lz;
    eunb    = eunb - lz;
    sh      = SB + 2;
    if (eunb[0] ^ ((SB & 1) != 0)) sh = sh + 1;
    eunb    = (SB + 1) + ((eunb - sh) >>> 1);
    rad_pre = {{(RADC - SB - 1){1'b0}}, kreg} << sh;
    zs0_pre = eunb + BIASI;
  end

  // =======================================================================
  // 迭代：每拍 2 步（步与步之间是同一根 rem/root/rad）
  // =======================================================================
  always_comb begin
    // ---- 第 1 步（步下标 = i_q）----
    w1  = {rem_q[NR-1:0], rad_q[RADC-1 -: 2]};     // 丢掉 rem[NR] 即原核的 NR+2 位截断
    t1  = {root_q, 2'b01};
    if (w1 >= t1) begin
      rem1  = w1 - t1;
      root1 = {root_q[NR-2:0], 1'b1};
    end else begin
      rem1  = w1;
      root1 = {root_q[NR-2:0], 1'b0};
    end
    rad1 = rad_q << 2;

    // ---- 第 2 步（步下标 = i_q - 1；奇数 NR 的最后一拍没有这一步）----
    w2 = {rem1[NR-1:0], rad1[RADC-1 -: 2]};
    t2 = {root1, 2'b01};
    if (i_q >= 8'sd1) begin
      if (w2 >= t2) begin
        rem_n  = w2 - t2;
        root_n = {root1[NR-2:0], 1'b1};
      end else begin
        rem_n  = w2;
        root_n = {root1[NR-2:0], 1'b0};
      end
      rad_n = rad1 << 2;
    end else begin
      rem_n  = rem1;                               // 最后一拍只剩 1 步
      root_n = root1;
      rad_n  = rad1;
    end
  end

  // =======================================================================
  // 舍入 / 归一化 / 装箱（原核末尾，独立一拍）
  // =======================================================================
  logic [NR-1:0]   xv;
  logic [SB:0]     keepv;
  logic [SB-1:0]   frac;
  logic [SB+1:0]   bv;
  logic            gbit, lb, sk_b, inex, tiny, up;
  /* verilator lint_off UNUSEDSIGNAL */  // 只用 [EB-1:0] 与符号位 [31]
  logic [31:0]     zex;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [FPW-1:0]  fin_z;
  logic [7:0]      fin_st;
  logic [11:0]     shd;

  always_comb begin
    shd    = 12'd0;                  // 仅次正规分支用；给默认值避免推断锁存
    fin_z  = '0;
    fin_st = 8'h00;
    if (zs0_q > 0) begin
      xv   = root_q;
      sk_b = (rem_q != '0);
    end else begin
      xv   = root_q >> 1;
      sk_b = (rem_q != '0) | root_q[0];
    end
    keepv = xv[NR-1:1];
    gbit  = xv[0];
    lb    = xv[1];
    inex  = gbit | sk_b;
    case (rnd_q)
      3'd0:    up = gbit & (sk_b | lb);       // RNE
      3'd2:    up = (!sq_q) && inex;          // RUP（朝 +inf）
      3'd3:    up = sq_q && inex;             // RDN（朝 -inf）
      3'd4:    up = gbit;                     // RMM（A-227：G=1 即进）
      default: up = 1'b0;                     // RTZ
    endcase
    bv   = {1'b0, keepv} + {{(SB+1){1'b0}}, up};
    zex  = zs0_q + {{31{1'b0}}, bv[SB+1]};
    tiny = (zex[EB-1:0] == '0);
    if (zex[31]) zex = 32'd0;
    if (zs0_q > 0) begin
      frac = bv[SB-1:0];
    end else begin
      shd  = 12'(-zs0_q);
      frac = bv[SB-1:0] >> shd;
    end
    fin_z  = {sq_q, zex[EB-1:0], frac};
    fin_st = (inex ? 8'h20 : 8'h00) | (tiny ? 8'h08 : 8'h00);
  end

  // =======================================================================
  // 状态机
  // =======================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q    <= S_IDLE;
      i_q     <= 8'sd0;
      rad_q   <= '0;
      root_q  <= '0;
      rem_q   <= '0;
      zs0_q   <= 32'sd0;
      rnd_q   <= 3'd0;
      sq_q    <= 1'b0;
      sp_v_q  <= 1'b0;
      sp_z_q  <= '0;
      sp_st_q <= 8'h00;
      z_q     <= '0;
      st8_q   <= 8'h00;
    end else if (enable) begin
      case (st_q)
        S_IDLE: begin
          if (start) begin
            rad_q   <= rad_pre;
            root_q  <= '0;
            rem_q   <= '0;
            i_q     <= 8'(NR - 1);
            zs0_q   <= zs0_pre;
            rnd_q   <= rnd_mode;
            sq_q    <= sa;
            sp_v_q  <= sp_v;
            sp_z_q  <= sp_z;
            sp_st_q <= sp_st;
            st_q    <= S_ITER;
          end
        end
        S_ITER: begin
          rad_q  <= rad_n;
          root_q <= root_n;
          rem_q  <= rem_n;
          i_q    <= i_q - 8'sd2;
          if (i_q < 8'sd2) st_q <= S_FIN;      // 本拍是最后一批步
        end
        S_FIN: begin
          z_q   <= sp_v_q ? sp_z_q : fin_z;
          st8_q <= sp_v_q ? sp_st_q : fin_st;
          st_q  <= S_OUT;
        end
        S_OUT: st_q <= S_IDLE;
        default: st_q <= S_IDLE;
      endcase
    end
  end

  assign z      = z_q;
  assign status = st8_q;
  assign ready  = (st_q == S_OUT);

endmodule
