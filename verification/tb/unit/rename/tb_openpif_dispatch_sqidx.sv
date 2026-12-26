// tb_openpif_dispatch_sqidx.sv — dispatch 的 LSQ 索引分配定向 TB（I-185）
//
// 目标（一条判据）：**凡是 disp_valid 宣布"本 lane 派发"的 store/load，
// 它拿到的 sq_idx/lq_idx 必须落在此刻"空闲 ∧ 未预留"的位图里，且组内不重复。**
// 这条不变量对外可见（索引经 IQ 带到 LSU 落位、退休按同一号释放），也是
// `dispatch: lane N store has no unreserved free SQ index` 想守的东西。
//
// 覆盖（每条都已定向）：
//   G1 密集 store：位图恰好够 → 前缀收口，索引按最低空闲升序、组内不重复
//   G2 余量为 0：一条 store 都不许派发（plan_num=0）
//   G3 **同时间步内两个聚合各自到位的次序**（真实故障场景）：
//      LSU 接管某 SQ 项 ⇒ 位图先缩小、"剩余量"后缩小。若"前缀仲裁"与"索引选择"
//      不是同一份输入快照，就会出现"位图已空但仍宣布派发 + 索引被强制成 0"。
//      本组在同一时间步内用 #0.1 的偏斜复现该次序，并在这段间隔内采样断言。
//   G4 SQ 近满（4 个空闲位、6 条 store）+ 预留位挡掉一部分
//   G5 load 侧完全对称的检查（lq_idx）
//   G6 分配/释放守恒：连续把"已派发的索引"从位图里去掉，96 项应恰好被分配 96 次，
//      每次都是新的索引；用尽后不再派发 store（无泄漏、无重复分配）
//
// 旧 RTL（前缀仲裁与索引选择分处两个 always_comb）在 G3 失败，新 RTL（同一快照）
// 全绿。波形/打印均为确定性，无随机。

`timescale 1ns/1ps
module tb_openpif_dispatch_sqidx;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
  import openpif_issue_pkg::*;

  localparam int SQ_ENT = SQ_ENTRIES;   // 96
  localparam int LQ_ENT = LQ_ENTRIES;   // 128

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  // ---- DUT 端口 ----------------------------------------------------------
  logic [CORE_WIDTH-1:0]           dec_valid;
  uop_t [CORE_WIDTH-1:0]           dec_uop;
  uop_t [CORE_WIDTH-1:0]           ren_uop;
  logic [CORE_WIDTH-1:0][2:0][8:0] ren_old_preg;
  logic [CORE_WIDTH-1:0][2:0]      ren_dst_is_fp;
  logic [CORE_WIDTH-1:0][1:0]      ren_br_id;
  logic [8:0]           rob_free;
  logic [7:0]           rob_tail;
  // DUT 的 `rob_tail_plus_i`：每 lane 分配 tag = tail + lane（原先由 DUT 内部算）
  logic [CORE_WIDTH-1:0][7:0] rob_tail_plus;
  always_comb for (int l = 0; l < CORE_WIDTH; l++) rob_tail_plus[l] = rob_tail + 8'(l);
  logic [3:0][6:0]      iq_free;
  logic [6:0]           iq_mem_free;
  logic [7:0]           lq_free, sq_free;
  logic [SQ_ENT-1:0]    sq_free_vec, sq_rsv_vec;
  logic [LQ_ENT-1:0]    lq_free_vec, lq_rsv_vec;

  logic [CORE_WIDTH-1:0]           disp_valid;
  rob_word_t [CORE_WIDTH-1:0]      rob_entry;
  uop_t [CORE_WIDTH-1:0]           iq_uop;
  logic [CORE_WIDTH-1:0]           iq_valid;
  logic [CORE_WIDTH-1:0]           lsu_load, lsu_store;
  logic [CORE_WIDTH-1:0][6:0]      sq_idx, lq_idx;
  logic [2:0]           plan_num;

  // R6：本 TB 是**纯组合**用例（没有时钟），只测索引分配 ⇒ 关掉寄存信用
  // （parameter 0 = 当拍真实余量，与旧口径逐 bit 相同）。
  openpif_dispatch #(.R6_REG_CREDIT(1'b0)) u_dut (
      .clk_i (1'b0), .rst_n_i (1'b0),
      .dec_valid_i (dec_valid), .dec_uop_i (dec_uop),
      .ren_uop_i (ren_uop), .ren_old_preg_i (ren_old_preg),
      .ren_dst_is_fp_i (ren_dst_is_fp), .ren_br_id_i (ren_br_id),
      .rob_free_i (rob_free), .rob_tail_plus_i (rob_tail_plus),
      .tag_block_i ('0),   // I-643：单测无在途完成
      .iq_free_i (iq_free), .iq_mem_free_i (iq_mem_free),
      .lq_free_i (lq_free), .sq_free_i (sq_free),
      .sq_free_vec_i (sq_free_vec), .lq_free_vec_i (lq_free_vec),
      .sq_rsv_vec_i (sq_rsv_vec), .lq_rsv_vec_i (lq_rsv_vec),
      .disp_valid_o (disp_valid), .rob_entry_o (rob_entry),
      .iq_uop_o (iq_uop), .iq_valid_o (iq_valid),
      .lsu_load_o (lsu_load), .lsu_store_o (lsu_store),
      .sq_idx_o (sq_idx), .lq_idx_o (lq_idx), .plan_num_o (plan_num)
  );

  // ---- 驱动辅助 ----------------------------------------------------------
  task automatic clear_all();
    dec_valid   = '0;
    dec_uop     = '0;
    ren_uop     = '0;
    ren_old_preg = '0;
    ren_dst_is_fp = '0;
    ren_br_id   = '0;
    iq_free     = '{default: 7'd64};
    iq_mem_free = 7'd96;
    rob_free    = 9'd256;
    rob_tail    = 8'd0;
    lq_free     = 8'd128;
    sq_free     = 8'd96;
    sq_free_vec = '1;
    lq_free_vec = '1;
    sq_rsv_vec  = '0;
    lq_rsv_vec  = '0;
  endtask

  task automatic set_store(input int l);
    dec_valid[l]              = 1'b1;
    dec_uop[l].fu             = FU_LSU;
    dec_uop[l].is_store       = 1'b1;
    dec_uop[l].is_load        = 1'b0;
    ren_uop[l]                = dec_uop[l];
  endtask

  task automatic set_load(input int l);
    dec_valid[l]              = 1'b1;
    dec_uop[l].fu             = FU_LSU;
    dec_uop[l].is_store       = 1'b0;
    dec_uop[l].is_load        = 1'b1;
    ren_uop[l]                = dec_uop[l];
  endtask

  task automatic set_alu(input int l);
    dec_valid[l]              = 1'b1;
    dec_uop[l].fu             = FU_ALU;
    ren_uop[l]                = dec_uop[l];
  endtask

  // 组内 store 的索引必须互不相同、且都落在 `sq_free_vec & ~sq_rsv_vec` 里
  function automatic bit stores_ok();
    logic [SQ_ENT-1:0] avail;
    bit ok;
    ok = 1'b1;
    avail = sq_free_vec & ~sq_rsv_vec;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (disp_valid[l] && ren_uop[l].is_store) begin
        if (!avail[sq_idx[l]]) ok = 1'b0;
        for (int k = l + 1; k < CORE_WIDTH; k++)
          if (disp_valid[k] && ren_uop[k].is_store && (sq_idx[k] == sq_idx[l])) ok = 1'b0;
      end
    end
    return ok;
  endfunction

  function automatic bit loads_ok();
    logic [LQ_ENT-1:0] avail;
    bit ok;
    ok = 1'b1;
    avail = lq_free_vec & ~lq_rsv_vec;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (disp_valid[l] && ren_uop[l].is_load) begin
        if (!avail[lq_idx[l]]) ok = 1'b0;
        for (int k = l + 1; k < CORE_WIDTH; k++)
          if (disp_valid[k] && ren_uop[k].is_load && (lq_idx[k] == lq_idx[l])) ok = 1'b0;
      end
    end
    return ok;
  endfunction

  int n_alloc;
  bit [SQ_ENT-1:0] used;
  bit [LQ_ENT-1:0] used_l;   // R-B：LQ 是 128 项，必须用 128 位跟踪
  bit dup;

  initial begin
    clear_all();
    #1;

    // ---------------------------------------------------------------- G1 --
    // 位图恰好够 3 条 store（SQ 3/11/20 空闲，7 被预留），组内 4 条 store ⇒ 前缀截到 3
    sq_free_vec        = '0;
    sq_free_vec[3]     = 1'b1;
    sq_free_vec[7]     = 1'b1;   // 被预留（不能用）
    sq_free_vec[11]    = 1'b1;
    sq_free_vec[20]    = 1'b1;
    sq_free            = 8'd4;   // 信用 = 4，但"可分配"= 3（预留挡 1）
    sq_rsv_vec         = '0;
    sq_rsv_vec[7]      = 1'b1;
    for (int l = 0; l < 4; l++) set_store(l);
    #1;
    chk(plan_num === 3'd3, "G1: prefix stops at 3 (only 3 unreserved free SQ)");
    chk(sq_idx[0] === 7'd3 && sq_idx[1] === 7'd11 && sq_idx[2] === 7'd20,
        "G1: lowest-free ascending, reserved bit 7 skipped");
    chk(stores_ok(), "G1: every dispatched store index is in avail and unique");

    // ---------------------------------------------------------------- G2 --
    // 没有任何空闲 SQ：一条 store 也不许派发
    clear_all();
    sq_free_vec = '0;
    sq_free     = 8'd0;
    set_store(0);
    #1;
    chk(plan_num === 3'd0 && disp_valid === 6'd0, "G2: zero credit ⇒ nothing dispatched");
    chk(stores_ok(), "G2: no bogus store index");

    // ---------------------------------------------------------------- G3 --
    // 真实故障场景：LSU 在同一时间步里接管 SQ[30]（位图先缩、剩余量后缩）
    clear_all();
    sq_free_vec     = '0;
    sq_free_vec[30] = 1'b1;
    sq_free         = 8'd1;
    set_store(0);
    #1;
    chk(plan_num === 3'd1 && disp_valid[0] && sq_idx[0] === 7'd30,
        "G3a: settled — store takes SQ 30");
    // —— 位图先到（LSU 接管 SQ30）：此刻 dispensable = 0，但"剩余量"还没更新
    sq_free_vec[30] = 1'b0;
    #0.1;
    chk(stores_ok(), "G3b: no store lane carries an index outside the current avail bitmap");
    chk(plan_num === 3'd0 && disp_valid === 6'd0,
        "G3b: bitmap shrink alone must re-close the prefix in the same snapshot");
    // —— 剩余量随后到位，状态自洽
    sq_free = 8'd0;
    #0.1;
    chk(plan_num === 3'd0 && disp_valid === 6'd0, "G3c: settled again with empty SQ");
    chk(stores_ok(), "G3c: no bogus store index");

    // G3d：反序（剩余量先缩、位图后缩）也必须自洽
    clear_all();
    sq_free_vec     = '0;
    sq_free_vec[40] = 1'b1;
    sq_free         = 8'd1;
    set_store(0);
    #1;
    chk(disp_valid[0] && sq_idx[0] === 7'd40, "G3d: settled — store takes SQ 40");
    sq_free = 8'd0;
    #0.1;
    chk(plan_num === 3'd0, "G3d: credit drop alone closes the prefix");
    sq_free_vec[40] = 1'b0;
    #0.1;
    chk(plan_num === 3'd0 && stores_ok(), "G3d: still consistent after bitmap drop");
    #1;

    // ---------------------------------------------------------------- G4 --
    // SQ 近满：4 个空闲位（其中 2 个被预留），组内 6 条 store
    clear_all();
    sq_free_vec     = '0;
    for (int i = 0; i < 4; i++) sq_free_vec[60 + i] = 1'b1;   // 60,61,62,63 空闲
    sq_free         = 8'd4;
    sq_rsv_vec      = '0;
    sq_rsv_vec[60]  = 1'b1;   // 预留
    sq_rsv_vec[62]  = 1'b1;   // 预留
    set_store(0); set_alu(1); set_store(2); set_store(3); set_store(4); set_store(5);
    #1;
    chk(plan_num === 3'd3, "G4: prefix closes after the 2 usable stores (lane3 = 3rd store)");
    chk(sq_idx[0] === 7'd61 && sq_idx[2] === 7'd63, "G4: reserved SQ bits are not assigned");
    chk(stores_ok(), "G4: near-full SQ — indices valid & unique");

    // ---------------------------------------------------------------- G5 --
    // load 侧对称：LQ 近满 + 预留
    clear_all();
    lq_free_vec     = '0;
    lq_free_vec[5]  = 1'b1;
    lq_free_vec[9]  = 1'b1;
    lq_free_vec[100]= 1'b1;
    lq_free         = 8'd3;
    lq_rsv_vec      = '0;
    lq_rsv_vec[9]   = 1'b1;
    set_load(0); set_load(1); set_load(2);
    #1;
    chk(plan_num === 3'd2, "G5: LQ avail=2 ⇒ 2 loads dispatched");
    chk(lq_idx[0] === 7'd5 && lq_idx[1] === 7'd100, "G5: reserved LQ 9 skipped");
    chk(loads_ok(), "G5: load indices valid & unique");

    // ---------------------------------------------------------------- G6 --
    // AMO 混入 + SQ 近满（I-170 的单核形态也走这条路径：AMO 的读-改-写在
    // decode/rename 两侧都是 `is_store=1 && is_load=1`，两处口径必须一致）。
    clear_all();
    sq_free_vec     = '0;
    sq_free_vec[3]  = 1'b1;
    sq_free_vec[5]  = 1'b1;
    sq_free            = 8'd2;
    sq_rsv_vec         = '0;
    lq_free_vec        = '1;
    lq_free            = 8'd128;
    // lane0 = 普通 store，lane1 = AMO(load+store)，lane2 = store，lane3 = load
    set_store(0);
    dec_valid[1]        = 1'b1;
    dec_uop[1].fu       = FU_AMO;
    dec_uop[1].is_store = 1'b1;
    dec_uop[1].is_load  = 1'b1;
    ren_uop[1]          = dec_uop[1];
    set_store(2);
    set_load(3);
    #1;
    chk(plan_num === 3'd2, "G6a: AMO 也占一个 SQ ⇒ 第 3 条 store(lane2) 被前缀截掉");
    chk(sq_idx[0] === 7'd3 && sq_idx[1] === 7'd5,
        "G6a: 普通 store 拿 SQ3、AMO 拿 SQ5（同一最低空闲规则）");
    chk(stores_ok(), "G6a: AMO + 多 store 同拍，索引有效且不重复");
    // lq 侧：AMO 的载入半边也要 LQ 项；lq 用尽时 AMO 不得派发
    clear_all();
    lq_free_vec         = '0;      // LQ 一个都不空
    lq_free             = 8'd0;
    sq_free_vec         = '1;
    sq_free             = 8'd96;
    dec_valid[0]        = 1'b1;
    dec_uop[0].fu       = FU_AMO;
    dec_uop[0].is_store = 1'b1;
    dec_uop[0].is_load  = 1'b1;
    ren_uop[0]          = dec_uop[0];
    #1;
    chk(plan_num === 3'd0 && disp_valid === 6'd0,
        "G6b: LQ 空了 ⇒ AMO（load+store）一条也不许派发");
    // 同时间步偏斜（位图先缩、余量后缩）：AMO 组也必须同拍收口
    clear_all();
    sq_free_vec     = '0;
    sq_free_vec[40] = 1'b1;
    sq_free         = 8'd1;
    set_store(0);
    #1;
    chk(plan_num === 3'd1 && sq_idx[0] === 7'd40, "G6c: settled — store takes SQ 40");
    sq_free_vec[40] = 1'b0;
    #0.1;
    chk(plan_num === 3'd0 && disp_valid === 6'd0 && stores_ok(),
        "G6c: 位图缩到空 ⇒ 同拍收口（AMO/多 store 组同样适用）");
    sq_free = 8'd0;
    #0.1;

    // ---------------------------------------------------------------- G7 --
    // 分配/释放守恒：位图全空、连续按"最低空闲"分配 96 次，恰好用尽
    clear_all();
    sq_free_vec = '1;
    sq_free     = 8'd96;
    n_alloc     = 0;
    used        = '0;
    dup         = 1'b0;
    for (int it = 0; it < 100; it++) begin
      clear_all();
      sq_free_vec = '1;
      for (int b = 0; b < SQ_ENT; b++) if (used[b]) sq_free_vec[b] = 1'b0;
      sq_free = 8'($countones(sq_free_vec));
      set_store(0);
      #1;
      if (disp_valid[0]) begin
        n_alloc = n_alloc + 1;
        if (used[sq_idx[0]]) dup = 1'b1;
        used[sq_idx[0]] = 1'b1;
        chk(stores_ok(), $sformatf("G6: iteration %0d index in avail", it));
      end else begin
        chk(n_alloc == SQ_ENT, "G6: store dispatch stops exactly when the bitmap is exhausted");
      end
    end
    chk(n_alloc == SQ_ENT, $sformatf("G6: exactly %0d distinct SQ indices handed out (got %0d)", SQ_ENT, n_alloc));
    chk(!dup, "G6: no SQ index handed out twice");
    chk(used == {SQ_ENT{1'b1}}, "G6: every SQ entry was used exactly once (no leak)");

    // ---------------------------------------------------------------- R-A --
    // 跨拍唯一（预留生命周期）：同一批"已派发但 LSU 未接管"的项（rsv=1、位图仍空）
    // 连发 3 拍，每拍 2 条 store ⇒ 6 个索引两两不同，且没有任何一个被二次分配。
    // 旧实现与"第 k 个置位"实现都必须满足；这是长程序里"错地址"的前提条件。
    clear_all();
    sq_free_vec = '1;
    sq_rsv_vec  = '0;
    sq_free     = 8'd96;
    used        = '0;
    dup         = 1'b0;
    n_alloc     = 0;
    for (int it = 0; it < 3; it++) begin
      clear_all();                                  // 只清 lane，不清位图状态
      sq_free_vec = '1;
      sq_rsv_vec  = '0;
      for (int b = 0; b < SQ_ENT; b++) begin
        if (used[b]) sq_free_vec[b] = 1'b0;         // 已派发 ⇒ 物理仍空、但不可再分
        if (used[b]) sq_rsv_vec[b]  = 1'b1;         // rename 的预留位（LSU 未接管）
      end
      sq_free = 8'($countones(sq_free_vec));
      set_store(0);
      set_store(1);
      #1;
      for (int l = 0; l < 2; l++) begin
        if (disp_valid[l]) begin
          n_alloc = n_alloc + 1;
          if (used[sq_idx[l]]) dup = 1'b1;
          used[sq_idx[l]] = 1'b1;
        end
      end
      chk(stores_ok(), $sformatf("R-A: 第 %0d 拍索引必在 free&~rsv 里且组内唯一", it));
    end
    chk(n_alloc == 6, $sformatf("R-A: 3 拍 × 2 条 = 6 个索引（got %0d）", n_alloc));
    chk(!dup, "R-A: 预留中的索引不得被二次分配（跨拍唯一）");

    // ---------------------------------------------------------------- R-B --
    // LQ 128 深度满 + 回绕：位图 127→0 环回时索引仍必须落在 avail 里，
    // 用尽后一条都不许再发（这正是 6×128 扫洞 vs 前缀秩最容易分歧的边界）。
    clear_all();
    lq_free_vec = '1;
    lq_rsv_vec  = '0;
    lq_free     = 8'd128;
    used_l      = '0;
    dup         = 1'b0;
    n_alloc     = 0;
    for (int it = 0; it < 132; it++) begin
      clear_all();
      lq_free_vec = '1;
      lq_rsv_vec  = '0;
      for (int b = 0; b < LQ_ENT; b++)
        if (used_l[b]) lq_free_vec[b] = 1'b0;
      lq_free = 8'($countones(lq_free_vec));
      set_load(0);
      #1;
      if (disp_valid[0]) begin
        n_alloc = n_alloc + 1;
        if (used_l[lq_idx[0]]) dup = 1'b1;
        used_l[lq_idx[0]] = 1'b1;
        chk(loads_ok(), $sformatf("R-B: iteration %0d 索引在 avail 里", it));
      end else begin
        chk(n_alloc == LQ_ENT, "R-B: LQ 用尽后必须收口");
      end
    end
    chk(n_alloc == LQ_ENT, $sformatf("R-B: 恰好 %0d 个不同 LQ 索引（got %0d）", LQ_ENT, n_alloc));
    chk(!dup, "R-B: 没有 LQ 索引被发两次（含 127→0 回绕）");
    chk(used_l == {LQ_ENT{1'b1}}, "R-B: 128 项全用过且只用一次");

    // ---------------------------------------------------------------- done --
    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  // 兜底超时（组合 DUT，本不该发生）
  initial begin
    #10000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

endmodule
