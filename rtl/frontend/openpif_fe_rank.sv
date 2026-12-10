// openpif_fe_rank.sv — 可达性位图 → 含端点秩（对齐级第 2 拍，T-05 v2 三级拆分）
//
// 职责
//   把 `openpif_fe_bmap` 的位图（两条链）变成**含端点秩** rank[h] = popcount(r[0..h])：
//   下游 `openpif_fe_sel` 用 rank 做 rank/select。
//
// 为什么不是一条 5 轮 Kogge-Stone（2026-12-06，I-FETCH-400）
//   块级 400 ps 拆完 scan|sel 后，F2 的平顶变成 `f2_pc_q → fe_bmap(0.16) →
//   fe_rank(0.26) → s2_rank_q[31][4]`（arrival 0.43 / slack −0.09）：5 轮 **6 bit**
//   前缀加全部串在一拍里。把前缀和改成**分层**的：
//     rank[h] = GB[h/8] + lp[h%8]
//     GB[b]   = Σ_{k<b} popcount(r[8k..8k+7])   （字节基址，2 级 6 bit 加）
//     lp[l]   = popcount(r[8b..8b+l])           （字节内前缀，3 轮 4 bit 加）
//   加法级数从 5（6 bit）降到 4（字节内 3 轮 4 bit + 末级 1 个 6 bit 加），且
//   **分层点正好可以当流水切点**：`*_lo`（字节计数 + 基址 + 字节内前缀）在 F2 算、
//   随组寄存；`*_hi`（末级 6 bit 加）在 s2 算，与 `fe_sel` 同拍。这样
//     F2 = bmap + lo ≈ 0.26，s2 = hi + sel ≈ 0.22，
//   两拍都进 0.34 预算，且**不再把整份 384 bit rank 寄存一遍**（只寄 gb/lp 约 300 bit）。
//   三个子模块逐位等价于 popcount（tb_align_equiv 1e6 向量对拍 legacy 串行实现）。
//
// 时钟/复位：纯组合。
//
// @spec-ref spec/design/microarch/frontend.md §5
// @spec-ref plan/ongoing/exploration_timing.md T-05
// ===========================================================================
// verilator lint_off DECLFILENAME  // 本文件放 lo/hi 两个子模块，文件名随主模块
// openpif_fe_rank — 整份秩（lo + hi 组合）：PERF 档 / `openpif_fe_scan` 用。
module openpif_fe_rank
#(
    parameter int SCAN_POS = 32
) (
    input  logic [1:0][SCAN_POS-1:0] rb,      // [0]=链 A, [1]=链 B 的可达性位图
    output logic [SCAN_POS-1:0][5:0] rank,
    output logic [SCAN_POS-1:0][5:0] rank_s
);
  logic [1:0][(SCAN_POS/8)-1:0][5:0] gb;
  logic [1:0][SCAN_POS-1:0][3:0]     lp;
  openpif_fe_rank_lo #(.SCAN_POS(SCAN_POS)) u_lo (
      .rb (rb),
      .gb (gb),
      .lp (lp)
  );
  openpif_fe_rank_hi #(.SCAN_POS(SCAN_POS)) u_hi (
      .gb     (gb),
      .lp     (lp),
      .rank   (rank),
      .rank_s (rank_s)
  );
endmodule

// openpif_fe_rank_lo — 分层前缀和的"低半"：字节 popcount + 字节基址 + 字节内前缀。
//   输出每条链：
//     gb[b]  = 前 b 个字节的可达位置总数（6 bit，≤32）
//     lp[l]  = 字节 b 内前 l+1 位的可达位置数（4 bit，≤8）
//   rank[h] = gb[h/8] + lp[h%8]（由 `openpif_fe_rank_hi` 完成）。
module openpif_fe_rank_lo
#(
    parameter int SCAN_POS = 32
) (
    input  logic [1:0][SCAN_POS-1:0]          rb,   // [0]=链 A, [1]=链 B 的可达性位图
    output logic [1:0][(SCAN_POS/8)-1:0][5:0] gb,
    output logic [1:0][SCAN_POS-1:0][3:0]     lp
);
  localparam int NB = SCAN_POS / 8;
  // 字节 popcount：8 bit → 4 个 2 bit 对和 → 2 个 3 bit 半字节和 → 1 个 4 bit。
  logic [1:0][NB-1:0][1:0] bps0, bps1, bps2, bps3;
  logic [1:0][NB-1:0][2:0] bq0, bq1;
  logic [1:0][NB-1:0][3:0] bp;
  // 字节内前缀（Kogge-Stone 3 轮、4 bit 加）：cur/nxt 必须**平面声明**。
  logic [1:0][NB-1:0][7:0][3:0] lcur, lnxt;
  always_comb begin
    for (int n = 0; n < 2; n++) begin
      for (int b = 0; b < NB; b++) begin
        bps0[n][b] = 2'(rb[n][8*b+0] + rb[n][8*b+1]);
        bps1[n][b] = 2'(rb[n][8*b+2] + rb[n][8*b+3]);
        bps2[n][b] = 2'(rb[n][8*b+4] + rb[n][8*b+5]);
        bps3[n][b] = 2'(rb[n][8*b+6] + rb[n][8*b+7]);
        bq0[n][b]  = 3'(bps0[n][b] + bps1[n][b]);
        bq1[n][b]  = 3'(bps2[n][b] + bps3[n][b]);
        bp[n][b]   = 4'(bq0[n][b] + bq1[n][b]);
        for (int l = 0; l < 8; l++) lcur[n][b][l] = {3'b0, rb[n][8*b+l]};
      end
      for (int b = 0; b < NB; b++)
        for (int s = 0; s < 3; s++) begin
          for (int l = 0; l < 8; l++)
            lnxt[n][b][l] = (l >= (1 << s)) ? 4'(lcur[n][b][l] + lcur[n][b][l-(1<<s)])
                                            : lcur[n][b][l];
          for (int l = 0; l < 8; l++) lcur[n][b][l] = lnxt[n][b][l];
        end
      for (int b = 0; b < NB; b++) gb[n][b] = 6'd0;
      for (int b = 1; b < NB; b++)
        gb[n][b] = 6'(gb[n][b-1] + {2'b0, bp[n][b-1]});
      for (int b = 0; b < NB; b++)
        for (int l = 0; l < 8; l++) lp[n][8*b+l] = lcur[n][b][l];
    end
  end
endmodule

// openpif_fe_rank_hi — 分层前缀和的"高半"：rank[h] = gb[h/8] + lp[h%8]。
module openpif_fe_rank_hi
#(
    parameter int SCAN_POS = 32
) (
    input  logic [1:0][(SCAN_POS/8)-1:0][5:0] gb,
    input  logic [1:0][SCAN_POS-1:0][3:0]     lp,
    output logic [SCAN_POS-1:0][5:0]          rank,
    output logic [SCAN_POS-1:0][5:0]          rank_s
);
  always_comb begin
    for (int h = 0; h < SCAN_POS; h++) begin
      rank[h]   = 6'(gb[0][h/8] + {2'b0, lp[0][h]});
      rank_s[h] = 6'(gb[1][h/8] + {2'b0, lp[1][h]});
    end
  end
endmodule
