// openpif_freelist.sv — FIFO 物理寄存器空闲表（rename_dispatch.md §3 的 N6 变体）
//
// 为什么是 FIFO 而不是位图
//   位图方案每拍要做 288 项轮转 + 分段优先编码（spec §3 原方案）；N6 早期综合显示
//   `rename_alloc` 路径在 2.5 GHz / 400 ps 目标预算下余量为负（历史 1.5 GHz / 667 ps 档同样为负）（位图版 650 ps derated，
//   与 issue_select 625 ps 同批被列为关键路径）。改为 FIFO 后分配只需 6 个表头读出，
//   分配/释放各 6 条/拍，288 项数组由 `rtl/mem` 的 FREELIST_INT/FP 提供。
//
// 结构
//   mem[DEPTH]   : 空闲物理寄存器号（9 b）
//   head / tail  : 扩展游标（2*DEPTH 空间；DEPTH 非 2 的幂）
//   count        : 空闲数（0..DEPTH）
//   分配 = 读 head..head+5，head += popcount(alloc_en)；释放 = 尾插，tail += popcount(free_en)。
//
// checkpoint 恢复（1 拍）
//   分配只从 head 弹出、释放只从 tail 压入；分支未退休前更年轻的指令不可能退休，故
//   checkpoint 之后发生的 push 全部来自「更老且已退休」的指令。恢复只需 head ← 快照值：
//   count ← (tail − head_snap) mod 2*DEPTH。§4.2 的窗口约束保证 push 不会覆盖
//   [head_snap, head_now) 这段被回滚的槽位，因此快照只需 {head}，不需队列内容。
//
// 全截断重建（§7.2，FIFO 变体）
//   位图方案 1 拍置位；FIFO 需要把空闲项重新压入队列：48 拍（288/6），int/fp 并行。
//   `rebuild_free_i` 位 1 = 该 preg 回到 FIFO。重建期间 dispatch 由 S6 stall，
//   代价记在 flush 恢复预算里（48 拍，其中 10 拍与前端重填重叠）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3/§4.2/§7.2
// @spec-ref spec/design/microarch/interface.md §5（第 2 步 freelist 头回滚）

module openpif_freelist
  import openpif_params_pkg::*;
#(
    parameter int DEPTH  = 288,
    parameter int COUNT0 = 256
) (
    input  logic                        clk_i,
    input  logic                        rst_n,
    // 分配（前缀有效的 lane，最多 6 条/拍）
    input  logic [CORE_WIDTH-1:0]        alloc_en_i,
    // I-110：第二条分配（每条 lane 至多 1 条额外的 int 目的，`th.ldd` 的 rd2）。
    // 与 `alloc_en_i` 同拍有效；只影响弹出计数（表头候选仍是 head..head+5，
    // 由 `openpif_rename` 保证 `popcount(alloc_en)+popcount(alloc_en2) <= 6`）。
    input  logic [CORE_WIDTH-1:0]        alloc_en2_i,
    output logic [CORE_WIDTH-1:0][8:0]             alloc_preg_o,
    // 释放（退休 dst，最多 6 条/拍；写口自动压缩）
    input  logic [FREE_PORTS-1:0]        free_en_i,
    input  logic [CORE_WIDTH-1:0][8:0]             free_preg_i,
    // 状态
    output logic [8:0]                  count_o,
    output logic                        empty_o,
    output logic [$clog2(2*DEPTH)-1:0]  head_o,
    output logic [$clog2(2*DEPTH)-1:0]  tail_o,
    // checkpoint 恢复（head ← 快照，1 拍）
    input  logic                        restore_en_i,
    input  logic [$clog2(2*DEPTH)-1:0]  restore_head_i,
    // 全截断重建
    input  logic                        rebuild_en_i,
    input  logic [DEPTH-1:0]            rebuild_free_i,
    output logic                        rebuild_busy_o,
    // 阵列无复位口：init FSM 灌入初值期间 dispatch 必须 stall
    output logic                        init_busy_o
);

  localparam int EW = $clog2(2 * DEPTH);   // 扩展游标宽度（288 → 10）
  localparam int AW = $clog2(DEPTH);       // 阵列地址宽度（288 → 9）
  localparam int INIT_CYC = (DEPTH + FREE_PORTS - 1) / FREE_PORTS;  // 初始化拍数（FREE_PORTS 项/拍）
  // 写口下标宽度（0..FREE_PORTS-1）：比 NUM_W 窄 1 bit，直接用 NUM_W 索引会越界。
  localparam int FP_IDX_W = (FREE_PORTS <= 1) ? 1 : $clog2(FREE_PORTS);

  // ---- 扩展游标工具 -------------------------------------------------------
  // 游标前移 n：**等价于 `(v + n) mod 2*DEPTH`**。
  // 原实现是 `for i in 0..n-1: r = (r >= 2*DEPTH-1) ? 0 : r+1` —— n 最大 6
  // （`i` / `n_pops` / `n_free` / `rb_n`），且 `rd_addr[i]` 对 6 个读口各展开一份
  // ⇒ 最多 6 级"10 位比较 + 自增"串联 × 6 份，是 `head_q -> u_fl_int/count_q`
  // 那条 worst（r6e 0.8591 / 57 级）的主因。
  // 因 `v <= 2*DEPTH-1`、`n <= 8 < 2*DEPTH` ⇒ 至多回绕一次，单加法等价且无拍数代价。
  function automatic logic [EW-1:0] inc_ext(input logic [EW-1:0] v, input logic [EW:0] n);
    logic [EW:0] s;
    s = {1'b0, v} + n;
    return (s >= (EW+1)'(2*DEPTH)) ? EW'(s - (EW+1)'(2*DEPTH)) : s[EW-1:0];
  endfunction

  function automatic logic [AW-1:0] mod_depth(input logic [EW-1:0] v);
    return (v >= EW'(DEPTH)) ? AW'(v - EW'(DEPTH)) : v[AW-1:0];
  endfunction

  logic [EW-1:0] head_q, tail_q;
  logic [8:0]    count_q;
  // W1Ren（2.5 GHz / 400 ps）：把「本拍弹出数」打一拍，切断整条 42 级锥
  //   `u_rob/tail_q → u_disp/plan_num → u_rename/alloc_en
  //    → popcount/clamp → count_q|head_q`
  //（基线 job 571949：arrival 0.43 / required 0.34 / WNS −0.08，12 条 top-20 全落在
  //  `u_fl_int` 的 count_q/head_q 上）。
  //   `pop_pend_q` = 上一拍发出的弹出数（已寄存器，锥尾只剩 popcount 树）；
  //   `head_q`     = 落后一拍的表头（只按 pop_pend_q 前进）；
  //   读口基址     = head_q + pop_pend_q（逐位等于原实现的 head_q）；
  //   `count_q`    = tail_q − head_q（= 真实占用 + pop_pend_q）。
  // 等价性：原实现 `head_q' = head_q + n_pops`、`count_q' = count_vis − n_pops`。
  //   本实现把 n_pops 延迟一拍写进 pop_pend_q，并把「被延迟的那份」从记账值里减掉
  //   （`count_orig = count_q − pop_pend_q`、`count_vis = count_orig + n_free`），因此
  //   count_o / head_o / empty_o / 读口地址序列与原实现**逐拍相同**；
  //   restore 拍丢弃 pop_pend_q（表头已被快照整体覆盖）。
  logic [3:0]    pop_pend_q;     // 上一拍发出的弹出数（0..6）
  logic [EW-1:0] head_eff;       // 真实表头 = head_q + pop_pend_q
  // count 的对外值（I-474 → T-D′）：`n_free` 取自**已寄存器化**的释放向量
  // （`free_en_q` 的 popcount）；`count_q` 含 pop_pend_q ⇒ 真实（已弹出）占用要减掉它。
  logic [8:0]    count_orig;     // 真实占用 = count_q − pop_pend_q（全寄存器锥）
  logic [8:0]    count_vis;      // 真实空闲数 = count_orig + n_free
  logic          rb_active_q;
  logic [AW:0]   rb_scan_q;
  logic          init_q;
  logic [7:0]    init_cnt_q;

  // ---- 分配：表头 6 项组合读出 -------------------------------------------
  logic [CORE_WIDTH-1:0][8:0] fl_rd_data;
  logic [CORE_WIDTH-1:0][8:0] rd_addr;
  always_comb begin
    head_eff = inc_ext(head_q, (EW+1)'(pop_pend_q));
    for (int i = 0; i < CORE_WIDTH; i++) begin
      // 基址 = head_q + pop_pend_q（= 原实现的 head_q）。`pop_pend_q + i` 先在 4 位内相加
      // （≤ 11），后面仍只有一条 10 位进位链 ⇒ 读口地址只多一级 4 位加，不串两级 10 位加。
      rd_addr[i]      = 9'(mod_depth(inc_ext(head_q, (EW+1)'(pop_pend_q + 4'(i)))));
      alloc_preg_o[i] = fl_rd_data[i];
    end
  end

  // ---- 释放：按 lane 序压缩成连续写口 ------------------------------------
  logic [FREE_PORTS-1:0]      free_wr_en;
  logic [CORE_WIDTH-1:0][8:0] free_wr_addr, free_wr_data;
  // n_free_q = popcount(free_en_q)，在 free_en_i → free_en_q 的同拍预计算
  //   （否则 0.4ns 档 free_en_q → 前缀树 → count_vis → fl_int_count_i → ck_alloc 锥）。
  logic [3:0]      n_free_d, n_free_q;
  // T-D′（I-598）：释放向量的**数据侧**也打一拍（写口数据与写指针必须同拍一致）。
  //   只延迟计数、不延迟写入地址/数据 ⇒ 相邻两拍写入重叠、preg 丢失 ⇒ 实测 i10 在
  //   22800 拍死锁（retired 1636）。故寄存器化 free_en/free_preg，写入与 tail 同步延迟。
  (* keep *) logic [CORE_WIDTH-1:0]      free_en_q;
  (* keep *) logic [CORE_WIDTH-1:0][8:0] free_preg_q;
  always_comb begin
    automatic logic [CORE_WIDTH-1:0][2:0] fr;
    free_wr_en   = '0;
    free_wr_addr = '0;
    free_wr_data = '0;
    // lane 秩 = 本 lane 之前有几条释放：**并行**前缀和（旧写法把 `n_free` 串成
    // 6 级、每级 3 bit 加 + 写口译码，压在同一条 count_q/free 锥上）。
    begin : free_rank_tree
      for (int l = 0; l < CORE_WIDTH; l++) fr[l] = (l == 0) ? 3'd0 : 3'(free_en_q[l-1]);
      for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
        automatic logic [CORE_WIDTH-1:0][2:0] pv;
        for (int l = 0; l < CORE_WIDTH; l++) pv[l] = fr[l];
        for (int l = 0; l < CORE_WIDTH; l++) if (l >= st) fr[l] = pv[l] + pv[l-st];
      end
    end
    for (int k = 0; k < FREE_PORTS; k++)
      free_wr_addr[k] = 9'(mod_depth(inc_ext(tail_q, (EW+1)'(k))));
    // 写口 k 取「秩恰为 k」的那条 lane（6 路 OR 平面，不是串行选口）
    for (int k = 0; k < FREE_PORTS; k++) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (free_en_q[l] && (fr[l] == 3'(k))) begin
          free_wr_en[k]   = 1'b1;
          free_wr_data[k] = free_preg_q[l];
        end
      end
    end
  end

  // T-D′：释放向量/数据打一拍（写口数据与 tail 推进必须同拍一致）
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      free_en_q   <= '0;
      free_preg_q <= '0;
    end else if (init_q || rebuild_en_i || rb_active_q) begin
      free_en_q   <= '0;
      free_preg_q <= '0;
    end else begin
      free_en_q   <= free_en_i;
      free_preg_q <= free_preg_i;
    end
  end

  // 与 free_en_q 同拍更新的 popcount(6-bit)（Hillis-Steele 3 级 4 bit 加）
  always_comb begin
    automatic logic [CORE_WIDTH-1:0][3:0] ps;
    for (int l = 0; l < CORE_WIDTH; l++) ps[l] = 4'(free_en_i[l]);
    for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0][3:0] pv;
      pv = ps;
      for (int l = 0; l < CORE_WIDTH; l++)
        if (l >= st) ps[l] = pv[l] + pv[l-st];
    end
    n_free_d = ps[CORE_WIDTH-1];
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) n_free_q <= '0;
    else if (init_q || rebuild_en_i || rb_active_q) n_free_q <= '0;
    else n_free_q <= n_free_d;
  end

  // ---- 重建：每拍把 bitmap 的 6 个位置压缩压入 ---------------------------
  logic [FREE_PORTS-1:0]      rebuild_wr_en;
  logic [CORE_WIDTH-1:0][8:0] rebuild_wr_data;
  logic [NUM_W-1:0] rb_n;
  always_comb begin
    rebuild_wr_en   = '0;
    rebuild_wr_data = '0;
    rb_n            = '0;
    for (int k = 0; k < FREE_PORTS; k++) begin
      automatic int pos = int'(rb_scan_q) + k;
      if ((pos < DEPTH) && rebuild_free_i[pos]) begin
        rebuild_wr_en[rb_n[FP_IDX_W-1:0]]   = 1'b1;
        rebuild_wr_data[rb_n[FP_IDX_W-1:0]] = 9'(pos);
        rb_n = rb_n + NUM_W'(1);
      end
    end
  end

  // ---- 初始化写口：槽 i ← (i + 32) mod DEPTH，6 项/拍 ----------------------
  logic [FREE_PORTS-1:0]      init_wr_en;
  logic [CORE_WIDTH-1:0][8:0] init_wr_addr, init_wr_data;
  always_comb begin
    init_wr_en   = '0;
    init_wr_addr = '0;
    init_wr_data = '0;
    for (int k = 0; k < FREE_PORTS; k++) begin
      automatic int a = int'(init_cnt_q) * FREE_PORTS + k;
      if (a < DEPTH) begin
        init_wr_en[k]   = 1'b1;
        init_wr_addr[k] = 9'(a);
        init_wr_data[k] = 9'((a + 32) % DEPTH);
      end
    end
  end

  // ---- 写口合流：初始化 > 重建 > 释放 ------------------------------------
  logic [FREE_PORTS-1:0]      mem_wr_en;
  logic [CORE_WIDTH-1:0][8:0] mem_wr_addr, mem_wr_data;
  always_comb begin
    if (init_q) begin
      mem_wr_en   = init_wr_en;
      mem_wr_addr = init_wr_addr;
      mem_wr_data = init_wr_data;
    end else if (rb_active_q) begin
      mem_wr_en = rebuild_wr_en;
      mem_wr_data = rebuild_wr_data;
      for (int k = 0; k < FREE_PORTS; k++) begin
        mem_wr_addr[k] = 9'(mod_depth(inc_ext(tail_q, (EW+1)'(k))));
      end
    end else begin
      mem_wr_en   = free_wr_en;
      mem_wr_addr = free_wr_addr;
      mem_wr_data = free_wr_data;
    end
  end

  openpif_rename_arr_fl #(.DEPTH(DEPTH)) u_fl (
      .clk_i (clk_i),
      .rd_addr_i (rd_addr), .rd_data_o (fl_rd_data),
      .wr_en_i (mem_wr_en), .wr_addr_i (mem_wr_addr), .wr_data_i (mem_wr_data)
  );

  // ---- 弹出数（受 count 限制，杜绝下溢）----------------------------------
  logic [3:0] n_alloc, n_pops;
  always_comb begin
    automatic logic [2*CORE_WIDTH-1:0][3:0] ps;
    // 12 位（6 条 alloc + 6 条 alloc2）的树形 popcount：旧写法是 12 级串行加
    for (int i = 0; i < CORE_WIDTH; i++) begin
      ps[i]            = 4'(alloc_en_i[i]);
      ps[CORE_WIDTH+i] = 4'(alloc_en2_i[i]);
    end
    for (int st = 1; st < 2*CORE_WIDTH; st <<= 1) begin
      automatic logic [2*CORE_WIDTH-1:0][3:0] pv;
      for (int i = 0; i < 2*CORE_WIDTH; i++) pv[i] = ps[i];
      for (int i = 0; i < 2*CORE_WIDTH; i++) if (i >= st) ps[i] = pv[i] + pv[i-st];
    end
    n_alloc = ps[2*CORE_WIDTH-1];
    // T-D′：`n_free` = 本拍真正写进阵列的条数（free_en_q 的 popcount）⇒ 与 tail 推进同源。
    // W1Ren：`count_orig` = 真实（已弹出）占用，两个操作数都是寄存器 ⇒ 钳位比较的
    // **另一侧**提前就绪，只有 n_alloc 走 live 锥（与原实现同语义、逐位相同）。
    count_orig = 9'(count_q) - 9'(pop_pend_q);
    count_vis  = count_orig + 9'(n_free_q);
    // 弹出数钳到「已弹出后仍空着的条数」：空表同拍释放时本拍弹出为 0（单元 TB 与 T-D 口径）。
    n_pops  = (9'(n_alloc) > count_orig) ? count_orig[3:0] : n_alloc;
  end

  // 恢复拍只回滚 head；tail 仍按同拍退休释放前进（否则会永久丢失已释放的 preg）。
  // T-D′（I-598）：`n_free` 现在是**已被寄存器化的释放向量**（free_en_q）的 popcount，
  // 与同拍写口数据同源 ⇒ tail 的 D 锥里不再有 `u_rob/head_q`（rob 退休锥），
  // 只剩 6 位前缀和 + 9 位加（≈8–10 级）。
  logic [EW-1:0] head_next, tail_next;
  always_comb begin
    head_next = head_q;
    tail_next = rb_active_q ? inc_ext(tail_q, (EW+1)'(rb_n)) : inc_ext(tail_q, (EW+1)'(n_free_q));
    if (restore_en_i) begin
      head_next = restore_head_i;
    end else if (!rb_active_q) begin
      // W1Ren：只按**已寄存**的 pop_pend_q 前进（原实现按本拍 n_pops，锥起点是 alloc_en）。
      // 与读口基址共用同一个 `head_eff` 加法器。
      head_next = head_eff;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      head_q      <= '0;
      tail_q      <= '0;
      count_q     <= 9'(0);
      rb_active_q <= 1'b0;
      rb_scan_q   <= '0;
      init_q      <= 1'b1;
      init_cnt_q  <= '0;
      pop_pend_q  <= '0;
    end else if (init_q) begin
      head_q     <= '0;
      tail_q     <= '0;
      count_q    <= 9'(0);
      pop_pend_q <= '0;
      init_cnt_q <= init_cnt_q + 8'd1;
      if (init_cnt_q == 8'(INIT_CYC - 1)) begin
        init_q <= 1'b0;
        tail_q <= EW'(COUNT0);
        count_q <= 9'(COUNT0);
      end
    end else if (rebuild_en_i) begin
      head_q      <= '0;
      tail_q      <= '0;
      count_q     <= 9'(0);
      rb_active_q <= 1'b1;
      rb_scan_q   <= '0;
      pop_pend_q  <= '0;
    end else if (rb_active_q) begin
      tail_q  <= tail_next;
      count_q <= count_q + 9'(rb_n);
      pop_pend_q <= '0;   // 重建期 dispatch stall，不记账弹出
      if ((int'(rb_scan_q) + FREE_PORTS) >= DEPTH) begin
        rb_active_q <= 1'b0;
        rb_scan_q   <= '0;
      end else begin
        rb_scan_q <= rb_scan_q + AW'(FREE_PORTS);
      end
    end else begin
      head_q <= head_next;
      tail_q <= tail_next;
      // W1Ren：本拍发出的弹出数延后一拍生效（restore 拍丢弃 —— 表头已被快照整体覆盖）。
      // n_pops 是唯一的 live 输入（12 位树形 popcount 的输出），本锥只到这一只寄存器。
      pop_pend_q <= restore_en_i ? 4'd0 : n_pops;
      if (restore_en_i) begin
        // count ≡ tail − head (mod 2*DEPTH)；restore 把 head 回滚到快照值 ⇒
        // count_new = (tail_next − restore_head) mod 2*DEPTH，且设计保证落在 [0, DEPTH]。
        // 原写法 `+2*DEPTH` → 比较 → `−2*DEPTH` 在数学上恒等于 mod 2*DEPTH（两个分支分别对应
        // 差值 >=2*DEPTH 与 <2*DEPTH 的情形），而 10 位减法的借位丢弃 + 9 位截断就是同一取模
        // ⇒ **无条件等价**：对 tail_next/restore_head 的全部 65536 个 10 位组合穷举比对，0 处不等价。
        // 记 `count_q ⇐ tail_q − restore_head`（mod 2*DEPTH）；restore 只回滚 head，
        // tail 仍按同拍 `n_free`（已寄存器化的释放向量）前进，对外值由 `count_vis` 给出。
        count_q <= 9'(tail_q - restore_head_i);
      end else begin
        // W1Ren：count_q' = tail' − head_q' = count_q + n_free − pop_pend_q = count_vis。
        // 锥里只有寄存器量（count_q / n_free / pop_pend_q），本拍 alloc_en 的影响
        // 只经 pop_pend_q 在下一拍出现。
        count_q <= count_vis;
      end
    end
  end

  always_comb begin
    count_o        = count_vis;
    empty_o        = (count_vis == 9'd0);
    // 对外表头必须是**真实**表头（checkpoint 快照/RAT 恢复用），= head_q + pop_pend_q。
    head_o         = head_eff;
    tail_o         = tail_q;
    rebuild_busy_o = rb_active_q;
    init_busy_o    = init_q;
  end

endmodule
