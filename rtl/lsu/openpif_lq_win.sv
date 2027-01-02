// openpif_lq_win.sv —— LQ 空闲索引**候选窗口**（I-LQ-RSV-400 降面积版）
//
// 目的：rename 块 0.400 ns 档的 LQ 索引锥原本是
//   `lq_rsv_q → avail（free & ~rsv）→ 128 位饱和前缀秩 → 第 k 个置位 onehot →
//    lq_rsv_q 写口`（33 级、−0.06 ns）。本模块把这条锥换成「**寄存的**候选窗口」：
//   · 每拍把 `avail_next`（= `free_vec_i & ~rsv_next`，即**下一拍**的可用集合，
//     与旧位图选路同一份输入）的前 WIN 个置位索引算一次，寄存进 win_q（WIN×AW FF）；
//   · dispatch 只用窗口里的寄存器值（再按当拍 avail 过滤），于是关键路径上只剩
//     `avail[win[b]]` 的 12 次 128:1 位选，没有 128 位前缀秩树；
//   · 出队/入队/flush 账目全部消失：窗口是**每拍重算的纯函数**，
//     `win_q(T) = avail(T)` 的前 WIN 个置位（逐拍精确，不存在漂移/漏项）。
//
// 与旧实现的关系：旧实现每拍把 avail 的第 k 个置位分给第 k 条 load；本结构每拍手里
// 就是同一份 avail 的前 WIN 个置位 ⇒ 「可分配索引集合与条数」逐拍相同
// （只要求 WIN ≥ 单拍最大 load 条数 = CORE_WIDTH）。
//
// 面积：无 128×7 索引阵列、无写口译码、无 6×128:1 队头读 mux；只剩 12 输出的
// rank-select（与旧设计 128 输出树同形，少一个数量级）与 12 个索引 FF。
`ifndef OPENPIF_LQ_WIN_SV
`define OPENPIF_LQ_WIN_SV

module openpif_lq_win #(
    parameter int ENTRIES = 128,
    parameter int AW      = 7,
    parameter int WIN     = 12,   // 候选窗口深度（≥ CORE_WIDTH）
    parameter int CW      = 4     // 窗口当前有效项数（0..WIN）
) (
    input  logic                   clk_i,
    input  logic                   rst_n_i,

    // **次态**可用集合 = free_vec_i & ~rsv_next（与旧位图选路同源）
    input  logic [ENTRIES-1:0]     avail_i,

    output logic [WIN-1:0][AW-1:0] win_o,      // 升序前 WIN 个可用索引（寄存器）
    output logic [CW-1:0]          win_cnt_o   // min(|avail_i|, WIN)（寄存器）
);

  // ---- 16 项分组的置位数 + 组前缀（两级 rank-select 的共享部分）----------
  localparam int NG = (ENTRIES + 15) / 16;
  logic [NG-1:0][4:0] gpc;
  logic [NG:0][7:0]   gpre;
  always_comb begin
    for (int g = 0; g < NG; g++) begin
      automatic logic [4:0] c = 5'd0;
      for (int b = 0; b < 16; b++)
        if ((g * 16 + b) < ENTRIES) c = c + 5'(avail_i[g*16+b]);
      gpc[g] = c;
    end
    gpre[0] = '0;
    for (int g = 0; g < NG; g++) gpre[g+1] = gpre[g] + 8'(gpc[g]);
  end

  // ---- 第 k 个置位（升序）-----------------------------------------------
  function automatic logic [AW-1:0] nth(input int k);
    automatic logic [AW-1:0] r = '0;
    automatic logic found = 1'b0;
    for (int g = 0; g < NG; g++) begin
      if (!found && (k < int'(gpre[g+1]))) begin
        automatic int want = k - int'(gpre[g]);
        automatic int rank = 0;
        for (int b = 0; b < 16; b++) begin
          automatic logic hit = (g * 16 + b < ENTRIES) && avail_i[g*16+b] &&
                                (rank == want);
          if ((g * 16 + b < ENTRIES) && avail_i[g*16+b]) rank++;
          if (hit) begin r = AW'(g * 16 + b); found = 1'b1; end
        end
      end
    end
    return r;
  endfunction

  // ---- 寄存输出 ----------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int k = 0; k < WIN; k++) win_o[k] <= AW'(k);   // 复位态全空闲：0..WIN-1
      win_cnt_o <= CW'(WIN);
    end else begin
      for (int k = 0; k < WIN; k++) win_o[k] <= nth(k);
      win_cnt_o <= (int'(gpre[NG]) > WIN) ? CW'(WIN) : CW'(gpre[NG]);
    end
  end

`ifndef SYNTHESIS
  // 不变量（SIM 门）：寄存的条数 == min(|上一拍的 avail_i|, WIN)，
  //   且窗口每一项都在上一拍的 avail_i 里（"不会把不可用索引发出去"）。
  //   拍号对齐：`avail_d_q` 是 `avail_i` 打一拍，正好对应 `win_o/win_cnt_o` 的采样时刻。
  logic [ENTRIES-1:0] avail_d_q;
  logic [1:0]         warm_q;      // 复位后前两拍不计（复位常量与 TB 初值不同拍）
  int unsigned avail_d_n;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      avail_d_q <= '0;
      warm_q    <= 2'd0;
    end else begin
      avail_d_q <= avail_i;
      if (!warm_q[1]) warm_q <= warm_q + 2'd1;
    end
  end
  always_comb begin
    automatic int unsigned c = 0;
    for (int i = 0; i < ENTRIES; i++) c += int'(avail_d_q[i]);
    avail_d_n = c;
  end
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && warm_q[1]) begin
      automatic int exp = (avail_d_n > WIN) ? WIN : int'(avail_d_n);
      if (int'(win_cnt_o) != exp)
        $error("[lq_win] cnt=%0d != min(|avail_d|=%0d, %0d)", win_cnt_o, avail_d_n, WIN);
      for (int k = 0; k < WIN; k++)
        if (k < int'(win_cnt_o) && !avail_d_q[win_o[k]])
          $error("[lq_win] win[%0d]=%0d not in avail_d", k, win_o[k]);
    end
  end
`endif

endmodule
`endif
