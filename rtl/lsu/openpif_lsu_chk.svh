// =============================================================================
// openpif_lsu_chk.svh — I-15 时钟沿断言
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：store→load 顺序在 L1D 命中 2 拍快口下的时钟沿断言（`translate_off` 段）
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §7
// @agent-caution 仅仿真可见；不得改动判据，否则快口安全前提失去守卫
// =============================================================================
  // synopsys translate_off
  // =====================================================================
  // I-15（store→load 顺序）在"L1D 命中 2 拍"下的断言：**时钟沿求值**
  //   FAST 模式把 lane0 的数据读提前到 A 级（I1 的时钟沿），读到的是该沿之前的
  //   阵列内容 ⇒ 任何在此之后才写入阵列的同址 store 都不在数据里。最紧的窗口
  //   就是"store 的 RMW 整字写恰好落在 load 的 E1 那一拍的沿上"：
  //   数据读在 T 沿（load 的 I1），store 写在 T+1 沿（load 的 E1 拍）——
  //   两者相差一拍，而阵列的 WR_BYPASS=0。
  //   安全性的依据：能 drain 的 store 必须已提交 ⇒ 它一定比 E1 里的 load **更老**
  //   （提交要求所有更老指令已退休，包括这条还没完成的 load）；而 SQ 项要等
  //   `wb_ack`（在阵列写之后 ≥1 拍）才释放 ⇒ 该 store 在 load 的 E1 拍必然仍在
  //   SQ 里 ⇒ 转发 CAM 本拍必须命中（`fwd_hit_e1`）或要求重放（`fwd_rpl_e1`）。
  //   本条失败 = 快口会把"写前"数据当最终值广播给消费者（I-15 被破坏）。
  // =====================================================================
  function automatic logic [15:0] i15_be_mask(input logic [3:0] off, input logic [3:0] nb);
    logic [15:0] m;
    m = '0;
    for (int b = 0; b < 16; b++)
      m[b] = (b >= int'(off)) && (b < int'(off) + int'(nb));
    return m;
  endfunction

  logic [1:0] i15_hz;      // 本拍 store 的整字写与 E1 load 在字节级相交（同一 cache 行）
  // I-172 护栏期内**不成立**（第三条安全路径，2026-12-11）：护栏把该 load 的 E1 快口
  //   （`e1_fast_v` 含 `!i172_guard`）与 M1 完成（`m1_rset` 强制重发）整体屏蔽，且
  //   `wb_ack` 恒在阵列写之后 ≥1 拍 ⇒ 写拍下一拍该 store 仍在 SQ 里、护栏仍有效 ⇒
  //   这条 load 的数据**不会**被采信；它由"重发等最老 store drain"兜住。此处的
  //   `!i172_guard` 只把断言收窄到它声称的域（无护栏时才要求 CAM 命中/重放），
  //   不是放宽快口安全前提。
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      i15_hz[l] = !i172_guard && l1d_st_wr_pulse && e1_vld[l] && op_e1[l].is_load &&
                  !op_e1[l].fault && !op_e1[l].nc && !op_e1[l].amo_rd &&
                  ({l1d_st_wr_tag, l1d_st_wr_sw[8:2]} == op_e1[l].pa[PA_W-1:6]) &&
                  (l1d_st_wr_sw[1:0] == op_e1[l].pa[5:4]) &&
                  (|(l1d_st_wr_be & i15_be_mask(op_e1[l].off, op_e1[l].nbytes)));
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin
    if (rst_n_i && L1D_FASTHIT) begin
      for (int l = 0; l < LANES; l++) begin
        if (i15_hz[l] && !(fwd_hit_e1[l] || fwd_rpl_e1[l]))
          $error("[I-15] L1D 快口：更老 store 同拍写入同一 cache 行的同字同字节，却没有转发/重放（lane%0d pa=%h）",
                 l, op_e1[l].pa);
      end
    end
  end
`endif
  // synopsys translate_on

  // 完成口必须按**槽当前有效**门控：flush 拍清槽（`fl_vec`）-> 下一拍 op 才到 M1
  //   时 `fl_vec` 已清零、`vld_vec` 已为 0，任何"按 tag/按拍"的 kill 都可能漏掉；
  //   而"槽无效 ⇒ 完成无意义"永远成立（该 load 已被 flush，ROB 项已不存在）。
  // I-110：成对 load 的低半（nc 通路）**不完成 LQ**（高半还没读）
  assign lq_comp_v[0] = (m1_comp[0] | (ncwb_use0 && !pair_nc_lo)) &&
                        lq_vld_vec[lq_comp_i[0]];
  assign lq_comp_v[1] = (m1_comp[1] | (ncwb_use1 && !pair_nc_lo)) &&
                        lq_vld_vec[lq_comp_i[1]];
  assign lq_comp_i[0] = m1_comp[0] ? op_m1[0].lq_idx : ncwb_idx_q;
  assign lq_comp_i[1] = m1_comp[1] ? op_m1[1].lq_idx : ncwb_idx_q;

