// openpif_sq_fifo.sv —— SQ 空闲索引程序序表（F1 / I-631）
//
// 目的：把 SQ 物理索引的**复用序**从「最低空闲位优先」改成**程序序**（释放入队、
//   分配出队），使 `st_fwd` 的环序优先编码成立（环序 == 程序序）。
//
// 结构（移动式 FIFO：slot 0 = 队头，读侧 0 级 mux）：
//   · slots_q[0..95] 每项 AW=7 bit；cnt_q = 当前空闲（未预留）索引数；
//   · 出队：本拍 pop n 条（n = 派发的 store 条数，≤6）⇒ slot i <= slot[i+n]；
//     读侧直接给 slot 0..5（消费侧按 lane 秩选，≤3 级 mux）。
//   · 入队：drain 释放 1 条（更老）+ 本拍被 flush 丢弃的预留（按 lane 0..5 序），
//     写在移位后的尾部（cnt-n 起）。
//   · 重建（flush 拍，单拍）：slots[i] = rebuild_free_i 的第 i 个置位索引（升序），
//     cnt = popcount(rebuild_free_i)。flush 拍同时发生"被杀 store 的释放"，rename
//     看不到它们的序 ⇒ 用 LSU 的 free 集合重建（R1）。
//
// 不变量（SIM 断言）：cnt_q == popcount(free_mask)（调用方给的 free 视图）；
//   slot 内容两两不同；cnt ≤ ENTRIES。
`ifndef OPENPIF_SQ_FIFO_SV
`define OPENPIF_SQ_FIFO_SV

module openpif_sq_fifo #(
    parameter int ENTRIES = 96,
    parameter int AW      = 7,
    parameter int POPW    = 6,
    parameter int PUSHW   = 7      // 1 drain + 6 flush-drop
) (
    input  logic                     clk_i,
    input  logic                     rst_n_i,

    // 入队：drain 释放（程序序最老，1 条/拍）
    input  logic                     rel_vld_i,
    input  logic [AW-1:0]            rel_idx_i,
    // 入队：flush 丢弃的"已预留未落位"项（lane 0..5 = 程序序，最多 6 条）
    input  logic [POPW-1:0]          fdrop_vld_i,
    input  logic [POPW-1:0][AW-1:0]  fdrop_idx_i,

    // 出队：本拍 pop 条数（0..6）；消费侧取 head_idx_o[rank]
    input  logic [2:0]               pop_n_i,
    output logic [POPW-1:0][AW-1:0]  head_idx_o,   // slot 0..5

    // 重建（flush 拍）：free 集合（下一拍可用），单拍升序重排
    input  logic                     rebuild_i,
    input  logic [ENTRIES-1:0]       rebuild_free_i,

    output logic [7:0]               cnt_o
);

  localparam int CW = 8;   // 0..96 需 7 bit，留 1 bit 余量

  logic [ENTRIES-1:0][AW-1:0] slots_q;
  logic [CW-1:0]              cnt_q;

  // ---- 读侧：队头 6 项 ------------------------------------------------
  always_comb begin
    for (int l = 0; l < POPW; l++) head_idx_o[l] = slots_q[l];
  end

  // ---- 入队项打包（drain 先，flush 丢弃后）------------------------------
  logic [PUSHW-1:0]          push_vld;
  logic [PUSHW-1:0][AW-1:0]  push_idx;
  always_comb begin
    push_vld[0] = rel_vld_i;
    push_idx[0] = rel_idx_i;
    for (int l = 0; l < POPW; l++) begin
      push_vld[1 + l] = fdrop_vld_i[l];
      push_idx[1 + l] = fdrop_idx_i[l];
    end
  end

  // 实际入队条数 = 前 N 项 vld 数（计数），并保持顺序
  logic [3:0]  push_n;
  logic [CW-1:0] pop_n_ext;
  always_comb begin
    automatic logic [3:0] n = 4'd0;
    for (int k = 0; k < PUSHW; k++) n = n + 4'(push_vld[k]);
    push_n = n;
    pop_n_ext = {{(CW-3){1'b0}}, pop_n_i};
  end

  // 出队钳到当前占用（防御：消费侧本不应多取）；入队只计"装得下"的条数
  logic [2:0]   pop_eff;
  logic [3:0]   push_fit;
  always_comb begin
    pop_eff  = (pop_n_ext > cnt_q) ? 3'(cnt_q) : pop_n_i;
    push_fit = (push_n > (CW'(ENTRIES) - (cnt_q - CW'(pop_eff)))) ?
               (CW'(ENTRIES) - (cnt_q - CW'(pop_eff))) : push_n;
  end

  // ---- 单拍重建：rank -> index（16 项分组两级）-------------------------
  //   prefix_g[g] = 组 g 之前的置位数；组内组合出"第 k 个置位"。
  localparam int NG = (ENTRIES + 15) / 16;
  logic [NG-1:0][4:0] gpc;      // 每组 popcount（0..16）
  logic [NG:0][7:0]   gpre;     // 前缀（0..96，8 bit 防 64 回绕）
  always_comb begin
    for (int g = 0; g < NG; g++) begin
      automatic logic [4:0] c = 5'd0;
      for (int b = 0; b < 16; b++)
        if ((g * 16 + b) < ENTRIES) c = c + 5'(rebuild_free_i[g*16+b]);
      gpc[g] = c;
    end
    gpre[0] = '0;
    for (int g = 0; g < NG; g++) gpre[g+1] = gpre[g] + 8'(gpc[g]);
  end

  //   rb_idx[k] = 第 k 个置位的索引（k < popcount 有效）
  function automatic logic [AW-1:0] rb_idx(input int k);
    automatic logic [AW-1:0] r = '0;
    automatic logic found = 1'b0;
    for (int g = 0; g < NG; g++) begin
      if (!found && (k < int'(gpre[g+1]))) begin
        // 组目标秩 = k - gpre[g]；组内 16 项按秩选
        automatic int want = k - int'(gpre[g]);
        automatic int rank = 0;
        for (int b = 0; b < 16; b++) begin
          automatic logic hit = (g * 16 + b < ENTRIES) && rebuild_free_i[g*16+b] &&
                                (rank == want);
          if ((g * 16 + b < ENTRIES) && rebuild_free_i[g*16+b]) rank++;
          if (hit) begin r = AW'(g * 16 + b); found = 1'b1; end
        end
      end
    end
    return r;
  endfunction

  // ---- 状态 -------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      // 复位态：**全部索引都是空闲**（slots 恒等顺序 + cnt = ENTRIES）。
      //   旧写法 `cnt_q <= '0` 与"slots=0..95"自相矛盾：消费侧若只看队头（F1 的
      //   dispatch 路径）就会把 slot0 的 0 当成唯一空闲索引反复发给每条 store
      //   ⇒ `sq_rsv_set[0]` 与真实释放 idx 0 的 `clr` 同拍（rename_top:1147 断言）。
      cnt_q <= CW'(ENTRIES);
      for (int i = 0; i < ENTRIES; i++) slots_q[i] <= AW'(i);
    end else if (rebuild_i) begin
      cnt_q <= CW'(gpre[NG]);
      for (int i = 0; i < ENTRIES; i++)
        slots_q[i] <= (i < int'(gpre[NG])) ? rb_idx(i) : AW'(i);
    end else begin
      // 出队 + 入队（先移后填）
      for (int i = 0; i < ENTRIES; i++) begin
        automatic int src = i + int'(pop_eff);
        if (src < ENTRIES) slots_q[i] <= slots_q[src];
        else               slots_q[i] <= AW'(i);          // 尾部占位（随后被入队覆盖）
      end
      begin : push_rank
        automatic int base = int'(cnt_q) - int'(pop_eff);
        automatic int pk = 0;
        for (int k = 0; k < PUSHW; k++) begin
          if (push_vld[k]) begin
            automatic int dst = base + pk;
            if (dst >= 0 && dst < ENTRIES) slots_q[dst] <= push_idx[k];
            pk++;
          end
        end
      end
      cnt_q <= cnt_q - CW'(pop_eff) + CW'(push_fit);
    end
  end

  assign cnt_o = 8'(cnt_q);

`ifndef SYNTHESIS
  // 不变量：cnt ≤ ENTRIES；队头 6 项两两不同（非满时）
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i) begin
      if (int'(cnt_q) > ENTRIES)
        $error("sq_fifo: cnt %0d > %0d", cnt_q, ENTRIES);
      for (int a = 0; a < POPW; a++)
        for (int b = a + 1; b < POPW; b++)
          if ((a < int'(cnt_q)) && (b < int'(cnt_q)) && (slots_q[a] == slots_q[b]))
            $error("sq_fifo: head slots %0d/%0d duplicate idx %0d (cnt=%0d head=%0d,%0d,%0d,%0d,%0d,%0d)", a, b, slots_q[a], cnt_q, slots_q[0], slots_q[1], slots_q[2], slots_q[3], slots_q[4], slots_q[5]);
    end
  end
`endif

endmodule
`endif
