// openpif_fe_sel.sv — 可达性位图/秩 → 本批 lane 的行内偏移（rank/select）
//
// 职责
//   对**一批 12 条 lane**（由 `lane_base` 指定批次起点 0/12/24）做 rank/select：
//   第 i 条 lane 取"秩 == lane_base+i+1 且 r_bm=1"的那个位置，得到行内偏移与
//   "是否 4 字节指令"标志。**两条链各出一份**：
//     A = 从组起点起算的正常链；
//     B = 组首条为跨行拼接后半时用的链（其编号里不含那条合并指令）。
//
// 放在哪一拍
//   * 0.667 档（`FE_ALIGN_STAGES=2`）：由 `openpif_fe_emit` 内部例化（emit 自己做 select）；
//   * 2 GHz 档（`FE_ALIGN_STAGES=3`）：在 F2b 拍独立例化 3 次（lane_base=0/12/24），
//     把结果寄存，emit 那一拍只做掩码/取指/预译码。
//
// 时钟/复位：纯组合。
//
// @spec-invariant `o*[i]` 无命中时取 **64**（7 bit）哨兵，使下游 `o < end_off` 自然为假；
//   链 B 的秩目标 = `lane_base + i`（比链 A 少 1：合并指令占掉了组内 lane 0）。
// @spec-ref spec/design/microarch/frontend.md §5
// @spec-ref plan/ongoing/exploration_timing.md T-05
module openpif_fe_sel
#(
    parameter int NL = 12
) (
    input  logic [31:0]      r_bm,
    input  logic [31:0][5:0] rank,
    input  logic [31:0]      r_bm_s,
    input  logic [31:0][5:0] rank_s,
    input  logic [31:0]      t4,          // 每个半字位置起是否 4 字节指令
    input  logic [5:0]       lane_base,   // 本批起点（0/12/24）
    output logic [6:0]       oA  [NL+1],
    output logic             l4A [NL+1],
    output logic [6:0]       oB  [NL+1],
    output logic             l4B [NL+1]
);
  // rank 前缀和严格递增 ⇒ 每个 tgt 至多命中一个 h；用常量 mask 的并行 OR
  // 编码 h<<1（无命中 → 64），去掉 32 级 priority mux 链。
  always_comb begin
    for (int i = 0; i < NL+1; i++) begin
      logic [5:0]  tgt;
      logic [31:0] hit;
      tgt = lane_base + 6'(i) + 6'd1;
      for (int h = 0; h < 32; h++) hit[h] = r_bm[h] && (rank[h] == tgt);
      oA[i] = {~(|hit), |(hit & 32'hFFFF0000), |(hit & 32'hFF00FF00),
               |(hit & 32'hF0F0F0F0), |(hit & 32'hCCCCCCCC), |(hit & 32'hAAAAAAAA), 1'b0};
      l4A[i] = |(hit & t4);
      // 链 B：秩目标 = lane_base+i（链 B 不含"合并指令"这一条）
      tgt = lane_base + 6'(i);
      for (int h = 0; h < 32; h++) hit[h] = r_bm_s[h] && (rank_s[h] == tgt);
      oB[i] = {~(|hit), |(hit & 32'hFFFF0000), |(hit & 32'hFF00FF00),
               |(hit & 32'hF0F0F0F0), |(hit & 32'hCCCCCCCC), |(hit & 32'hAAAAAAAA), 1'b0};
      l4B[i] = |(hit & t4);
    end
  end
endmodule
