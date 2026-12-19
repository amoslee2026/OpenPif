// openpif_rob_wb.svh — ROB 分段：完成状态触发器副本（completed/exception/ser_done/
//   fflags/wb_pend）、状态窗 12 位位置寄存器、CSR 写数据全相联侧表（声明 + 分配器 +
//   读侧）、异常明细侧表、DUP-DISP 契约断言、写回入表 always_ff。
//   被 openpif_rob.sv `include`。

  // ---- 完成状态（触发器权威副本）----------------------------------------
  logic [255:0]      completed_q, exception_q, ser_done_q;
  logic [255:0][4:0] fflags_q;
  // I-110：一条 uop 可能有两个目的（`th.ldd` 的 rd1/rd2），它们由 LSU 在**两拍**
  // 分别完成（LSU→w5 的完成 FIFO 天然串行化，同一 tag 每拍至多一个完成项）。
  // `wb_pend_q[tag] = 1` ⇔ 本条还欠一次完成：首个完成项只清该位、不置 `completed`。
  // 判据（何时置位）在 dispatch：`dst_arch[1] != 0 && dst_preg2 != 0`。
  // 异常完成（任一笔 fault）**立即**置 completed 并清 pend：另一笔作废（该指令不会
  // 提交，rd1 的投机写随 flush 消失，preg 由全截断重建回收）。
  logic [255:0]      wb_pend_q;
  // ---------------------------------------------------------------------
  // 状态窗（12 位**位置**索引，2026-12-11）
  //   取代原「6 位头窗镜像 `hw_*_q` + 256 bit 绝对 tag 影子 `r_*_q`」两份重叠结构：
  //   两者存的都是「tag = head_q + j 的 completed/exception/ser_done/fflags/欠账」，
  //   只差索引方式。而 256 bit 影子的写口是**变址 12 槽写**（`r_*_q[head_next + i]`，
  //   `head_next = head_q + commit_n` 是组形成锥的产物）⇒ 每个 bit 要一次 12 路地址
  //   译码 + 数据 mux（实测本块 178,780 cells 里约 40k 出在这套译码上），并且把组
  //   形成锥直接串到写址（`pw_q → r_c_q` 36 级 / −64.8 ps）。
  //   改为 12 个**位置**寄存器（每拍整体重锚到下一个 head）：
  //     · 写址是常量 j（无译码、无 `head_next + i` 加法）；
  //     · 值来源按 `idx = commit_n + j` 选取：窗内取 `r_pos[idx]`（12:1 mux），
  //       窗外取固定地址 `head_q + 12 + r` 的权威表读出（地址只含寄存器 head_q）；
  //     · 退休侧读取恒为常量下标 i，与旧 `hw_*_q[i]` 逐位同值。
  //   等价性（归纳）：记 A(t) = 权威表在 tag t 处**本拍沿后**的值。旧 `r_*_q` 在
  //   [head_next, head_next+12) 上被写成 A(t)（基值 = 上一拍 A(t)，再套本拍 WB/
  //   dispatch 覆盖，与权威表更新块同源同序）；新 `r_pos[j]` 写入值 =
  //   base(head_q+commit_n+j) + 本拍覆盖 = A(head_next + j)。归纳假设
  //   `r_pos[j] ≡ 上一拍 A(head_q+j)` ⇒ 两侧逐位一致；读侧 tag = head_q+i（i <
  //   CORE_WIDTH）时旧 `hw_cmp_q[i]` 与新 `r_pos[i]` 同为 A_prev(head_q+i)。
  //   窗外位置（idx ≥ 12）的覆盖不加 `win_hit` 门控（与旧 `r_*_d` 同口径）：
  //   读出侧由 `in_win` 屏蔽，且陈旧 tag 只在被重新 dispatch 时进窗 —— 那一步的
  //   dispatch 覆盖会在同一拍清掉它。
  logic [11:0]       r_pos_c, r_pos_x, r_pos_s, r_pos_pn;
  logic [11:0][4:0]  r_pos_f;
  logic [11:0]       r_pos_c_d, r_pos_x_d, r_pos_s_d, r_pos_pn_d;
  logic [11:0][4:0]  r_pos_f_d;
  // 窗外基值的补项读：tag = head_q + 12 + r（commit_n ≤ CORE_WIDTH = 6 ⇒
  // `idx = commit_n + j ≤ 17`，超出 12 的至多 6 个 ⇒ r = 0..5）。
  logic [7:0]        rf_c, rf_x, rf_s, rf_pn;
  logic [7:0][4:0]   rf_f;
  // 指针前值 / flush 目标：`head_next` 在下方指针块使用；这里前置声明（DC 先声明
  // 后使用；原声明在指针更新段落）。
  logic [EW-1:0] flush_tail, tail_next, head_next;

  // ---- CSR 写数据侧表：8 项全相联（全 tag 比较）--------------------------
  logic [CSR_N-1:0]  csr_v_q;
  logic [CSR_N-1:0][7:0]  csr_tag_q;
  logic [CSR_N-1:0][63:0] csr_wdata_q;

  // WB 侧分配/释放（组合）
  logic [WB_N-1:0]        csr_alloc_v;
  logic [WB_N-1:0][2:0]   csr_alloc_idx;
  logic                   csr_alloc_ok;
  logic [CSR_N-1:0]       csr_rel_v;      // 本拍释放的表项（退休/全截断/出窗）

  // 退休 CSR（lane0）：本拍真正提交的那条
  logic csr_commit_fire;

  // 分配器：**无串行链**。旧实现是「逐 lane kn += 1」+「每 lane 8 项 rank==kn 比较」
  // 的 8 级串行锥（r6i 实测 `head_q → csr_wdata_q` 58 级的最深段）。本实现把两条
  // 前缀和都写成并行 Kogge-Stone 树，两边在 `rank==wrank` 处合流：
  //   ① 槽秩表 `frank[e]` = 槽 e 之前的空闲槽数（只依赖寄存的 csr_v_q，与本拍
  //      分配无关，可整拍提前算）；`fcnt` = 空闲总数。
  //   ② lane 秩 `wrank[w]` = 本 lane 之前有几个 lane 也要落表（并行前缀和）。
  //   ③ 取号 = 第一个 `frank==wrank` 的空闲槽（OR 平面，不是串行找首位）。
  // 语义与"第 k 个空闲槽"逐位等价；只是把 8 级串行折成 log 深度。
  always_comb begin
    automatic logic [CSR_N-1:0]      fmask;
    automatic logic [CSR_N-1:0][2:0] frank;
    automatic logic [3:0]            fcnt;
    automatic logic [WB_N-1:0]       want;
    automatic logic [WB_N-1:0][2:0]  wrank;
    automatic logic [WB_N-1:0]       have;
    csr_alloc_v   = '0;
    csr_alloc_idx = '0;
    csr_alloc_ok  = 1'b1;
    // **只读寄存的占用位**（csr_v_q），不减本拍释放：释放判据要等退休组形成
    // （`head_q` → 组扫描）才能算，并进"分配哪个槽"会把整条退休判据压到写使能上。
    // 代价：本拍释放的槽下一拍才复用，多占 1 项；表 8 项、在飞 ≤2 条，不会撞满。
    fmask = ~csr_v_q;
    begin : csr_slot_rank
      automatic logic [CSR_N-1:0][2:0] t1;
      for (int e = 0; e < CSR_N; e++) t1[e] = (e == 0) ? 3'd0 : 3'(fmask[e-1]);
      for (int e = 0; e < CSR_N; e++) frank[e] = t1[e];
      for (int st = 1; st < CSR_N; st <<= 1) begin
        automatic logic [CSR_N-1:0][2:0] prev;
        for (int e = 0; e < CSR_N; e++) prev[e] = frank[e];
        for (int e = 0; e < CSR_N; e++) if (e >= st) frank[e] = prev[e] + prev[e-st];
      end
      // 空闲总数 = 最后一个槽的秩 + 它自己是否空闲（e 恒为最高位槽时成立）
      fcnt = 4'(frank[CSR_N-1]) + 4'(fmask[CSR_N-1]);
    end
    // 本拍要落表的 lane：**不看窗**（窗只决定"有效位"，见 always_ff 2b）。
    // 陈旧 tag（出窗）只占一个秩、不置 v ⇒ 读侧不可能命中，语义不变。
    for (int w = 0; w < WB_N; w++) want[w] = wb_valid_i[w] && wb_csr_en_i[w];
    begin : csr_lane_rank
      automatic logic [WB_N-1:0][2:0] t1;
      for (int w = 0; w < WB_N; w++) t1[w] = (w == 0) ? 3'd0 : 3'(want[w-1]);
      for (int w = 0; w < WB_N; w++) wrank[w] = t1[w];
      for (int st = 1; st < WB_N; st <<= 1) begin
        automatic logic [WB_N-1:0][2:0] prev;
        for (int w = 0; w < WB_N; w++) prev[w] = wrank[w];
        for (int w = 0; w < WB_N; w++) if (w >= st) wrank[w] = prev[w] + prev[w-st];
      end
    end
    for (int w = 0; w < WB_N; w++) begin
      automatic logic [2:0] idx = 3'd0;
      for (int e = 0; e < CSR_N; e++)
        idx = idx | (3'(e) & {3{fmask[e] && (frank[e] == wrank[w])}});
      csr_alloc_idx[w] = idx;
      have[w]          = (4'(wrank[w]) < fcnt);
    end
    for (int w = 0; w < WB_N; w++) csr_alloc_v[w] = want[w] && have[w];
    csr_alloc_ok = &(have | ~want);
  end

  // 退休读侧：按 tag 匹配
  logic        csr_hit;
  logic [63:0] csr_data;
  logic [7:0]  csr_rd_tag;   // = rdw[0].rob_tag（在组形成之后可用）
  always_comb begin
    csr_hit  = 1'b0;
    csr_data = 64'd0;
    for (int e = 0; e < CSR_N; e++) begin
      if (!csr_hit && csr_v_q[e] && (csr_tag_q[e] == csr_rd_tag) && win_hit(csr_tag_q[e])) begin
        csr_hit  = 1'b1;
        csr_data = csr_wdata_q[e];
      end
    end
  end

  // ---- 异常明细侧表：只保留「最老的那条」（W1Rob 时序重构）----------------
  // 组形成遇异常即截断 + 全截断 ⇒ 任一时刻只有最老异常的 cause/tval 会被消费，
  // 因此单槽即可无损保存（按 ROB 环年龄择优，年轻的不覆盖更老的）。
  //
  // 旧实现在 400 ps 档是 `head_q[1] → exc_det_tval_q[12]`、43 级 / gap 81.5 ps：
  // 8 条 lane 各自「减 head 得距离 + 判窗」串成归并树（3 级），再串
  // 「已存项距离 ≤ 候选距离」进 39 bit 数据口的使能 ⇒ head 落在数据通路上。
  // 三条等价改法：
  //   1) 最老判据用**环年龄**取代距离：`tag_older(a,b) = $signed(a−b) < 0`。
  //      窗内 ≤ ROB_INFLIGHT_MAX = 128 ⇒ 8 位差单值（与 `tag_younger` 同一假设）。
  //   2) 归并改成**两两年龄矩阵**：每个 b<w 只做一次 8 bit 减，同时给出
  //      「b 更老（d<0）」「w 更老（d>0）」「同 tag（d=0）」；每条 lane 的
  //      「存在更老候选」是 8 输入 OR ⇒ 深 3 级减 + 3 级 OR，与 head 无关。
  //      同 tag 时**低索引胜**（旧归并树在等距时的规则）。
  //   3) 「已存项仍在窗内」保留在 keep 判据里（只有 1 bit 参与），39 bit 数据口
  //      的 D 只依赖 `exc_det_*_q` 与 WB 寄存器 ⇒ `head_q → exc_det_tval_q` 锥消失。
  logic        exc_det_v_q;
  logic [7:0]  exc_det_tag_q;
  logic [4:0]  exc_det_cause_q;
  logic [38:0] exc_det_tval_q;
  // I-206 P3：tval 高位（25 b）与 39 位 tval 一起存放/择优，只走侧表
  // （分支异常的 WB 通道），阵列字不变（阵列里的 exc_tval 只有前端/译码异常）。
  logic [63-VA_W:0] exc_det_tval_hi_q;
  // I-206 P3：epc 取 tval 的标志（同样只走侧表；阵列字不变）。
  logic             exc_det_epc_v_q;

  logic        exc_cand_v;
  logic [7:0]  exc_cand_tag;
  logic [4:0]  exc_cand_cause;
  logic [38:0] exc_cand_tval;
  logic [63-VA_W:0] exc_cand_tval_hi;
  logic             exc_cand_epc_v;
  logic        exc_det_we;

  always_comb begin
    automatic logic [WB_N-1:0]        cv;
    automatic logic [WB_N-1:0]        older [WB_N];  // older[b][w] = tag b 比 tag w 老
    automatic logic [WB_N-1:0]        same  [WB_N];  // same[b][w]  = 两条完成项同 tag
    automatic logic [WB_N-1:0]        win;           // 最老候选的 one-hot
    for (int b = 0; b < WB_N; b++) begin
      older[b] = '0;
      same[b]  = '0;
    end
    for (int w = 0; w < WB_N; w++)
      cv[w] = wb_valid_i[w] && wb_exc_valid_i[w] && win_hit(wb_tag_i[w]);
    // 两两年龄：一次 8 bit 减给出三种关系（b<w 遍历，两个方向共用同一份减法）
    for (int b = 0; b < WB_N; b++) begin
      for (int w = b + 1; w < WB_N; w++) begin
        automatic logic [7:0] dd = wb_tag_i[b] - wb_tag_i[w];
        automatic logic       b_older = ($signed(dd) < 0);
        automatic logic       w_older = ($signed(dd) > 0);
        automatic logic       eq      = (dd == 8'd0);
        older[b][w] = b_older;
        older[w][b] = w_older;
        same[b][w]  = eq;
        same[w][b]  = eq;
      end
    end
    // 「被更老（或同 tag 但更小 lane 号）的候选压过」= 8 输入 OR
    for (int w = 0; w < WB_N; w++) begin
      automatic logic [WB_N-1:0] beat;
      for (int b = 0; b < WB_N; b++)
        beat[b] = cv[b] && (older[b][w] || (same[b][w] && (b < w)));
      win[w] = cv[w] && !(|beat);
    end
    // one-hot 选择（逐位 OR，深度 2 级）。win 恒 one-hot：最老候选唯一。
    exc_cand_tag   = '0;
    exc_cand_cause = '0;
    exc_cand_tval  = '0;
    exc_cand_tval_hi = '0;
    exc_cand_epc_v = 1'b0;
    for (int w = 0; w < WB_N; w++) begin
      exc_cand_tag   = exc_cand_tag   | (wb_tag_i[w]       & {8{win[w]}});
      exc_cand_cause = exc_cand_cause | (wb_exc_cause_i[w] & {5{win[w]}});
      exc_cand_tval  = exc_cand_tval  | (wb_exc_tval_i[w]  & {39{win[w]}});
      exc_cand_tval_hi = exc_cand_tval_hi |
                         (wb_exc_tval_hi_i[w] & {(64-VA_W){win[w]}});
      exc_cand_epc_v = exc_cand_epc_v | (wb_exc_epc_v_i[w] & win[w]);
    end
    exc_cand_v = |cv;
    // 覆盖判据：已存项仍在窗内、且候选不比它老 ⇒ 保留。三项全部与 head 同源但
    // 互相并行（win_hit ~6 级、tag_older ~6 级），且只有 1 bit 进 39 bit 口的选择。
    // 注意用 `tag_older` 而不是 `!tag_younger`：两者只差"同 tag"（等距时旧归并
    // 规则是**保留已存项**，`tag_older(cand,q)` 在相等时也为 0 ⇒ keep 成立）。
    exc_det_we = exc_cand_v &&
                 !(exc_det_v_q && win_hit(exc_det_tag_q) &&
                   !openpif_rename_pkg::tag_older(exc_cand_tag, exc_det_tag_q));
  end

  // dispatch 复用 tag 时逐项清 CSR 侧表（函数化便于在 always_ff 里读）
  function automatic logic disp_valid_reset_csr(input int e);
    logic r;
    r = 1'b0;
    for (int l = 0; l < CORE_WIDTH; l++)
      if (disp_valid_i[l] && (disp_tag[l] == csr_tag_q[e])) r = 1'b1;
    return r;
  endfunction

`ifndef SYNTHESIS
  // ---- 契约断言：一条 ROB tag 只被分配一次 --------------------------------
  // 若某 tag 仍在窗口内时又被 dispatch，说明 rename→IQ 通道重复派发（会把
  // `completed_q` 清掉，等价于丢掉一条已完成项的完成位）。SIM 断言，不改行为。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_valid_i[l] && win_hit(disp_entry_i[l].rob_tag) &&
            completed_q[disp_entry_i[l].rob_tag])
          $error("OPENPIF_ROB: DUP-DISP tag=%0d head=%0d count=%0d pc=%016x inst=%08x (comp cleared)",
                 disp_entry_i[l].rob_tag, head_q[7:0], count,
                 disp_entry_i[l].pc, disp_entry_i[l].inst);
        if (disp_valid_i[l] && win_hit(disp_entry_i[l].rob_tag))
          $error("OPENPIF_ROB: DUP-DISP-LIVE tag=%0d head=%0d count=%0d pc=%016x inst=%08x",
                 disp_entry_i[l].rob_tag, head_q[7:0], count,
                 disp_entry_i[l].pc, disp_entry_i[l].inst);
      end
    end
  end
`endif

  // ---- 写回：置完成位 / 合并 fflags / 侧表入表 ---------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      completed_q   <= '0;
      exception_q   <= '0;
      ser_done_q    <= '0;
      fflags_q      <= '0;
      wb_pend_q     <= '0;
      exc_det_v_q   <= 1'b0;
      exc_det_tag_q <= '0;
      exc_det_cause_q <= '0;
      exc_det_tval_q  <= '0;
      exc_det_tval_hi_q <= '0;
      exc_det_epc_v_q <= 1'b0;
      csr_v_q       <= '0;
      csr_tag_q     <= '0;
      csr_wdata_q   <= '0;
    end else begin
      // 1) 释放：退休提交的 CSR 项、全截断、以及 dispatch 复用同 tag 的陈旧项
      for (int e = 0; e < CSR_N; e++) begin
        if (csr_rel_v[e]) csr_v_q[e] <= 1'b0;
        if (disp_valid_reset_csr(e)) csr_v_q[e] <= 1'b0;
        // 同一 tag 的重复写回：新槽写入时清掉旧槽（旧实现是"复用旧槽"，那要一条
        // 8 项串行比较链放在写使能上）。清旧槽后表内同 tag 恒唯一，读侧取唯一
        // 匹配即可，语义与"复用"等价。
        for (int w = 0; w < WB_N; w++)
          if (csr_alloc_v[w] && csr_v_q[e] && (csr_tag_q[e] == wb_tag_i[w]) &&
              (csr_alloc_idx[w] != 3'(e)))
            csr_v_q[e] <= 1'b0;
      end
      // 2) WB 更新（8 lane）
      for (int w = 0; w < WB_N; w++) begin
        if (wb_valid_i[w] && win_hit(wb_tag_i[w])) begin
          ser_done_q[wb_tag_i[w]]  <= ser_done_q[wb_tag_i[w]] | wb_ser_done_i[w];
          fflags_q[wb_tag_i[w]]    <= fflags_q[wb_tag_i[w]] | wb_fflags_i[w];
          // I-110：双目的条的完成分两拍到达。规则：
          //   * 带异常的完成 ⇒ 立即完成（异常项不提交，另一笔作废）；
          //   * 否则若本条还欠一笔（wb_pend）⇒ 只清欠账、不置 completed；
          //   * 否则（单目的条，或双目的条的第二笔）⇒ 置 completed。
          if (wb_exc_valid_i[w]) begin
            exception_q[wb_tag_i[w]] <= 1'b1;
            completed_q[wb_tag_i[w]] <= 1'b1;
            wb_pend_q[wb_tag_i[w]]   <= 1'b0;
          end else if (wb_pend_q[wb_tag_i[w]]) begin
            wb_pend_q[wb_tag_i[w]]   <= 1'b0;
          end else begin
            completed_q[wb_tag_i[w]] <= 1'b1;
          end
        end
      end
      // 2b) CSR 侧表落表：**标签/数据不看窗**，只有有效位看窗。
      //   `win_hit` = 8 bit 减 + 9 bit 比较（~10 级）；把它串进 64 b 数据口的
      //   使能就是 r6i 的 58 级最差径（`csr_wdata_q`）。现在数据口的使能只有
      //   `wb_valid & 分配成功 & 3 bit 译码`，`win_hit` 只落在 1 bit 有效位上。
      //   陈旧 tag（出窗）只写标签/数据、不置 v ⇒ 读侧不可能命中，语义等价。
      for (int w = 0; w < WB_N; w++) begin
        if (wb_valid_i[w] && csr_alloc_v[w]) begin
          csr_tag_q[csr_alloc_idx[w]]   <= wb_tag_i[w];
          csr_wdata_q[csr_alloc_idx[w]] <= wb_csr_wdata_i[w];
          csr_v_q[csr_alloc_idx[w]]     <= win_hit(wb_tag_i[w]);
        end
      end
      // 3) 异常明细（`exc_det_we` 已含 cand_v；39 bit 数据口与使能全部与 head 无关）
      if (exc_det_we) begin
        exc_det_v_q     <= 1'b1;
        exc_det_tag_q   <= exc_cand_tag;
        exc_det_cause_q <= exc_cand_cause;
        exc_det_tval_q  <= exc_cand_tval;
        exc_det_tval_hi_q <= exc_cand_tval_hi;
        exc_det_epc_v_q <= exc_cand_epc_v;
      end
      // 3b) 出窗清位（**必须**：见下）。只写 1 bit 有效位 ⇒ 39 bit 数据口的 D 仍
      //     不含 head（`we ? cand : q`）。payload 留着无害：读侧（消费/keep）都先看 v。
      //     为什么不能只靠读侧的 `win_hit` 屏蔽：flush（kind=10 陷阱）把 tail 退回到
      //     head，**同一个 tag 立刻被重新派发**（tag 环只 256，窗口 ≤128）⇒ 陈旧项的
      //     tag 会重新"进窗"并被 3) 的第 4 步 dispatch 复用清位吃掉新一代的真实异常
      //     （实测：PMP_S/U_csr_access 的 EXC_NONE 提交）。出窗即清位使侧表状态与
      //     旧实现逐位一致。
      else if (exc_det_v_q && !win_hit(exc_det_tag_q)) begin
        exc_det_v_q     <= 1'b0;
      end
      // 4) dispatch 复用同 tag：清掉上一代的完成/异常/fflags 与侧表项（最后写，以新项为准）
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_valid_i[l]) begin
          completed_q[disp_tag[l]] <= 1'b0;
          exception_q[disp_tag[l]] <= 1'b0;
          ser_done_q[disp_tag[l]]  <= 1'b0;
          fflags_q[disp_tag[l]]    <= '0;
          // I-110：本条要等几个完成。双目的（`th.ldd` 的 rd2 且真分配了 preg2）
          // ⇒ 欠一笔；单目的 ⇒ 0（第一笔到达即完成）。
          wb_pend_q[disp_tag[l]]   <= (disp_entry_i[l].dst_arch[1] != 5'd0) &&
                                      (disp_entry_i[l].dst_preg2 != 9'd0);
          if (exc_det_v_q && (exc_det_tag_q == disp_tag[l])) exc_det_v_q <= 1'b0;
          // 派发期异常（非法指令 / 取指异常，fu=FU_NOP）：没有任何执行单元会产生
          // 完成项，若不在此直接置完成，该 ROB 项永不完成 ⇒ head 卡死、ROB 填满、
          // 整核停摆（I-15）。cause/tval 已在阵列字里（dispatch 写 `exc_cause`/
          // `exc_tval`），退休侧 `exc_cause_sel` 的默认档就是读阵列字，无需侧表。
          if (disp_entry_i[l].exc_cause != EXC_NONE) begin
            completed_q[disp_tag[l]] <= 1'b1;
            exception_q[disp_tag[l]] <= 1'b1;
            // I-110：派发期异常直接完成，不留欠账（执行单元不会发完成项）。
            wb_pend_q[disp_tag[l]]   <= 1'b0;
          end
        end
      end
    end
  end
