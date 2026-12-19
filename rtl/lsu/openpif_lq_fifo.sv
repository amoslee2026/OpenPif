// openpif_lq_fifo.sv —— LQ 空闲索引程序序表（F1 平移 / I-LQ-RSV-400）
//
// 目的：把 rename 块 0.4 ns 档的 LQ 索引锥从「128 位 avail 位图 → 饱和前缀秩 →
//   第 k 个置位 onehot → `lq_rsv_q` 写口」换成「读一个**寄存的**队头窗口」：
//     · 队头（slot 0..5）是寄存器，dispatch 只做 `avail[head[b]]` 的 6 次查表
//       （128:1 位选），不再有 7 级饱和加法树；
//     · 桶形指针队列（circular）：head/cnt 两个窄寄存器，出队只动指针，
//       不做 128×7 的整列移位（面积/功耗显著小于移位式 FIFO）；
//     · 入队 = 本拍**新变空闲**的索引（`lq_free_vec_i & ~prev`，按索引升序打包）；
//       释放事件由 LSU 内部产生（完成 ∧ 提交 ∧ 非重放），rename 侧只需位图边沿；
//     · 重建（flush 拍、或入队溢出拍）= 从 `avail` 单拍升序重排（8 组 × 16 的两级
//       rank-select）。
//
// 与旧实现的关系（功能等价的口径）：
//   旧实现每拍把 `avail = free_vec & ~rsv` 的**第 k 个置位**分给第 k 条 load。
//   本结构维护的集合恒等于同一个 `avail` 集合（逐拍精确相等，不是近似）：
//     · 出队只出「本拍被派发消费的队头前缀」，被消费的索引随即进 rsv ⇒ 两边都消失；
//     · 入队只入「新变空闲」的索引 ⇒ 两边同时出现；
//     · flush 拍整表重建 ⇒ 任何账目漂移都被位图重同步。
//   于是「可分配给 load 的索引集合、每拍可分配条数」与旧实现逐拍相同；改变的只是
//   **同一条程序序里先分给哪个索引**（索引对体系结构不可见：LQ 项按 rob_tag/seq
//   识别属主，不按物理号排序），这正是 SQ 侧 F1（I-631）已经采用的同一取舍。
//
// 不变量（SIM 断言）：
//   ① cnt_q <= ENTRIES；
//   ② 队头窗口内非空槽两两不同；
//   ③ 队头窗口内的索引 ∈ `rebuild_free` 口给出的可用集合（调用方在集成 TB 里校验
//      与 `free & ~rsv` 的集合相等）。
`ifndef OPENPIF_LQ_FIFO_SV
`define OPENPIF_LQ_FIFO_SV

module openpif_lq_fifo #(
    parameter int ENTRIES = 128,
    parameter int AW      = 7,
    parameter int POPW    = 6,     // 队头窗口宽度（= dispatch 的 load lane 数上限）
    parameter int PUSHW   = 8      // 每拍入队口数（新变空闲的索引，优先级打包）
) (
    input  logic                      clk_i,
    input  logic                      rst_n_i,

    // 入队：本拍新变空闲的索引（按索引升序，最多 PUSHW 条）
    input  logic [PUSHW-1:0]          push_vld_i,
    input  logic [PUSHW-1:0][AW-1:0]  push_idx_i,

    // 出队：本拍被消费的前缀条数（0..POPW）
    input  logic [2:0]                pop_n_i,
    output logic [POPW-1:0][AW-1:0]   head_idx_o,   // slot 0..POPW-1

    // 重建：`rebuild_free_i` 的升序第 k 个置位 ⇒ slot k
    input  logic                      rebuild_i,
    input  logic [ENTRIES-1:0]        rebuild_free_i,

    output logic [7:0]                cnt_o
);

  localparam int CW = 8;   // 0..ENTRIES

  // 指针用 AW 位（ENTRIES = 2**AW ⇒ 自然回绕）
  logic [ENTRIES-1:0][AW-1:0] slots_q;
  logic [AW-1:0]              head_q;
  logic [CW-1:0]              cnt_q;

  // ---- 读侧：队头窗口 ----------------------------------------------------
  //  head_idx_o[b] = slots[(head + b) mod ENTRIES]
  always_comb begin
    for (int b = 0; b < POPW; b++)
      head_idx_o[b] = slots_q[(head_q + AW'(b))];
  end

  // ---- 入队打包 ----------------------------------------------------------
  logic [3:0]  push_n;
  always_comb begin
    automatic logic [3:0] n = 4'd0;
    for (int k = 0; k < PUSHW; k++) n = n + 4'(push_vld_i[k]);
    push_n = n;
  end

  // 出队钳到当前占用（调用方不应多取）；入队只计「装得下」的条数
  logic [2:0]   pop_eff;
  logic [3:0]   push_fit;
  logic [CW-1:0] used_after_pop;
  always_comb begin
    pop_eff       = (8'(pop_n_i) > cnt_q) ? 3'(cnt_q[2:0]) : pop_n_i;
    used_after_pop = cnt_q - CW'(pop_eff);
    push_fit      = (push_n > (CW'(ENTRIES) - used_after_pop)) ?
                    (CW'(ENTRIES) - used_after_pop) : push_n;
  end

  // ---- 单拍重建：rank -> index（16 项分组两级）--------------------------
  localparam int NG = (ENTRIES + 15) / 16;
  logic [NG-1:0][4:0] gpc;      // 每组 popcount（0..16）
  logic [NG:0][7:0]   gpre;     // 前缀（0..ENTRIES）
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

  function automatic logic [AW-1:0] rb_idx(input int k);
    automatic logic [AW-1:0] r = '0;
    automatic logic found = 1'b0;
    for (int g = 0; g < NG; g++) begin
      if (!found && (k < int'(gpre[g+1]))) begin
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

  // ---- 状态 --------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      // 复位态：全部索引空闲，槽位是恒等序列（与 sq_fifo 的契约相同）
      head_q <= '0;
      cnt_q  <= CW'(ENTRIES);
      for (int i = 0; i < ENTRIES; i++) slots_q[i] <= AW'(i);
    end else if (rebuild_i) begin
      head_q <= '0;
      cnt_q  <= CW'(gpre[NG]);
      for (int i = 0; i < ENTRIES; i++)
        slots_q[i] <= (i < int'(gpre[NG])) ? rb_idx(i) : AW'(i);
    end else begin
      for (int i = 0; i < ENTRIES; i++) slots_q[i] <= slots_q[i];
      // 写入位置 = head + cnt + pk（pk = 第几个真正入队的项）；
      //   `cnt` 取**出队前**的占用：出队后队列尾正好落在 (head + cnt) mod ENTRIES。
      begin : push_rank
        automatic int pk = 0;
        for (int k = 0; k < PUSHW; k++) begin
          if (push_vld_i[k]) begin
            if (pk < int'(push_fit))
              slots_q[AW'(head_q + cnt_q[AW-1:0] + AW'(pk))] <= push_idx_i[k];
            pk++;
          end
        end
      end
      head_q <= AW'(head_q + AW'(pop_eff));
      cnt_q  <= cnt_q - CW'(pop_eff) + CW'(push_fit);
    end
  end

  assign cnt_o = cnt_q;

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i) begin
      if (int'(cnt_q) > ENTRIES)
        $error("lq_fifo: cnt %0d > %0d", cnt_q, ENTRIES);
      for (int a = 0; a < POPW; a++) begin
        if (a < int'(cnt_q)) begin
          for (int b = a + 1; b < POPW; b++)
            if ((b < int'(cnt_q)) &&
                (slots_q[AW'(head_q + AW'(a))] == slots_q[AW'(head_q + AW'(b))]))
              $error("lq_fifo: head slots %0d/%0d duplicate idx %0d (cnt=%0d)",
                     a, b, slots_q[AW'(head_q + AW'(a))], cnt_q);
        end
      end
    end
  end
`endif

endmodule
`endif
