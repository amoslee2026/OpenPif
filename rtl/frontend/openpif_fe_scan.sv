// openpif_fe_scan.sv — 行内指令起点位图扫描（T-05 对齐级两级拆分的第一级）
//
// 职责
//   给定一个 64 B 取指行的数据与组起始行内偏移，一次算出**整行**最多 32 条指令
//   的起点：输出可达性位图 `r_bm` 与含端点秩 `rank`。下游 `openpif_fe_emit` 用
//   rank/select 取任意一批 12 条 lane 的偏移 —— 因此"组后半"（>12 条）不需要
//   重新扫描，只要把 lane 基址 +12 从同一份位图再选一批。
//
// 算法（与 `openpif_fe_align` legacy 的串行偏移链逐位等价，见 tb_align_equiv）
//   1) t4[h]：第 h 个半字位置起是否 4 字节指令（只读 2 bit/位置，全并行）
//   2) 可达性 r[h]：r[h] = eq(h,h0) | !t4[h-1]·r[h-1] | t4[h-2]·r[h-2]
//      这是**仿射 2×2 布尔映射**的线性递推，用 Hillis-Steele 前缀积（5 轮）求
//      全部 r[h]：深度 O(log 32)，替代 legacy 的 12 级串行（mux + 加）链。
//   3) rank[h] = popcount(r[0..h])（Kogge-Stone 前缀和）
//
// 时钟/复位
//   纯组合（无时钟）。调用方负责寄存 —— fetch_pipe 在 **F2 拍**调用它（组在 F2、
//   `data_rd_data` 已是本组行数据的那一拍），把结果随组寄存进 F3 级。
//
// @spec-ref spec/design/microarch/frontend.md §5
// @spec-invariant 起点恒 2 B 对齐（`start_off[0]==0`，模块内断言）；本模块**不**
//   知道拼接是否被消费（那是下一拍 F3 才定案的事），因此同时给出从行首与从
//   offset 2 起算的两条链，由 openpif_fe_emit 在自己的 F3 拍选。
// ===========================================================================

// 仿射 2×2 布尔映射（含常数项）：out1 = a·x | b·y | e，out0 = c·x | d·y | f。
// 可达性递推 r[h] = !t4[h-1]·r[h-1] | t4[h-2]·r[h-2] | eq(h,h0) 正好是这个形状，
// 且系数全为正 ⇒ 用 OR/AND 组合矩阵即可（无需取反状态位）。
module openpif_fe_scan
#(
    parameter int SCAN_POS = 32      // 64 B 行 / 2 B = 32 个半字位置
) (
    input  logic [5:0]          start_off,       // 组起始行内偏移（2 B 对齐）
    input  logic [511:0]        line,
    // ---- 结果：**两条链**的位图与含端点秩（供 emit 做 rank/select）---------
    output logic [SCAN_POS-1:0]      r_bm,
    output logic [SCAN_POS-1:0][5:0] rank,
    output logic [SCAN_POS-1:0]      r_bm_s,
    output logic [SCAN_POS-1:0][5:0] rank_s
);
  // 0.667 档（`FE_ALIGN_STAGES=2`）用：位图与前缀和串在同一拍里。
  // 2 GHz 档（`=3`）把它们拆成两拍，分别例化 openpif_fe_bmap / openpif_fe_rank。
  logic [1:0][SCAN_POS-1:0] rb;
  openpif_fe_bmap #(.SCAN_POS(SCAN_POS)) u_bmap (
      .start_off (start_off),
      .line      (line),
      .r_bm      (r_bm),
      .r_bm_s    (r_bm_s)
  );
  assign rb[0] = r_bm;
  assign rb[1] = r_bm_s;
  openpif_fe_rank #(.SCAN_POS(SCAN_POS)) u_rank (
      .rb     (rb),
      .rank   (rank),
      .rank_s (rank_s)
  );
endmodule
