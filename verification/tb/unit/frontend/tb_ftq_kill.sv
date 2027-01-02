// tb_ftq_kill.sv — openpif_ftq 重定向作废**边界**的定向单元 TB（I-58 / FTQ I-3）
//
// 断言（mod 8 环形窗口）：
//   1) 窗口 6 组、`redir_id` 指向中间组 ⇒ 只作废 `[X, tail)`：
//      count 缩到 prefix 长度、oldest（head）不变、prefix 各组的 pc/size/meta
//      逐组不变、被作废的 id 查询无效；
//   2) 环形回绕（head != 0、窗口跨过 id 7→0）下同一性质成立；
//   3) 重定向同拍分配拿到的正是 X（目标组复用被作废的第一个 id）；
//   4) `redir_id` 在窗口外（stale）⇒ 保守作废整窗（documented fallback）。
// 若把作废边界改成"整窗"（I-58 描述的粗策略），检查 1/2 会失败。
`timescale 1ns/1ps

`ifndef FTQ_FLOW_REG
`define FTQ_FLOW_REG 1
`endif

module tb_ftq_kill;
  import openpif_params_pkg::*;

  // I-151：重定向当拍是否顺延归还（断环交付态 = 1）
  localparam bit FLOW_REG_TB = (`FTQ_FLOW_REG != 0);

  localparam int META_W = 16;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;
  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 端口 ----
  logic                   alloc_valid = 1'b0;
  logic [VA_W-1:0]        alloc_pc = '0;
  logic [6:0]             alloc_size = '0;
  logic [META_W-1:0]      alloc_meta = '0;
  logic                   alloc_ready;
  logic [2:0]             alloc_id;
  logic                   alloc_fire;

  logic                   rel_valid = 1'b0;
  logic [2:0]             rel_id = '0;
  logic                   rel_hit;

  logic [2:0]             ibuf_id = '0;
  logic                   ibuf_valid;
  logic [VA_W-1:0]        ibuf_pc;
  logic [6:0]             ibuf_size;
  logic [META_W-1:0]      ibuf_meta;

  logic [2:0]             ren_id = '0;
  logic                   ren_valid;
  logic [VA_W-1:0]        ren_pc;
  logic [6:0]             ren_size;
  logic [META_W-1:0]      ren_meta;

  logic                   meta_upd_valid = 1'b0;
  logic [2:0]             meta_upd_id = '0;
  logic [META_W-1:0]      meta_upd_data = '0;
  logic [2:0]             e1_id = '0;
  logic                   e1_valid;
  logic [META_W-1:0]      e1_meta;

  logic                   redir_valid = 1'b0;
  logic [2:0]             redir_id = '0;
  logic                   redir_stale;
  logic [3:0]             redir_kill_cnt;
  logic [7:0]             redir_kill_mask;   // I-151：作废集合（单一真源）
  logic                   flush_all = 1'b0;

  logic [3:0]             count;
  logic                   empty;
  logic                   full;
  logic [2:0]             oldest_id;
  logic                   oldest_valid;

  openpif_ftq #(.META_W(META_W)) dut (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .alloc_valid_i    (alloc_valid),
      .alloc_ready_o    (alloc_ready),
      .alloc_pc_i       (alloc_pc),
      .alloc_size_i     (alloc_size),
      .alloc_meta_i     (alloc_meta),
      .alloc_id_o       (alloc_id),
      .alloc_fire_o     (alloc_fire),
      .rel_valid_i      (rel_valid),
      .rel_id_i         (rel_id),
      .rel_hit_o        (rel_hit),
      .ibuf_id_i        (ibuf_id),
      .ibuf_valid_o     (ibuf_valid),
      .ibuf_pc_o        (ibuf_pc),
      .ibuf_size_o      (ibuf_size),
      .ibuf_meta_o      (ibuf_meta),
      .ren_id_i         (ren_id),
      .ren_valid_o      (ren_valid),
      .ren_pc_o         (ren_pc),
      .ren_size_o       (ren_size),
      .ren_meta_o       (ren_meta),
      .meta_upd_valid_i (meta_upd_valid),
      .meta_upd_id_i    (meta_upd_id),
      .meta_upd_i       (meta_upd_data),
      .e1_id_i          (e1_id),
      .e1_valid_o       (e1_valid),
      .e1_meta_o        (e1_meta),
      .redir_valid_i    (redir_valid),
      .redir_id_i       (redir_id),
      .redir_stale_o    (redir_stale),
      .redir_kill_cnt_o (redir_kill_cnt),
      .redir_kill_mask_o(redir_kill_mask),
      .flush_all_i      (flush_all),
      .count_o          (count),
      .empty_o          (empty),
      .full_o           (full),
      .oldest_id_o      (oldest_id),
      .oldest_valid_o   (oldest_valid)
  );

  // 每组的"身份"：pc = BASE + seq*64，meta = seq（seq 单调递增，跨复位/复用不变）
  localparam logic [VA_W-1:0] BASE = 39'h8000_0000;
  int seq = 0;

  // ---- 单拍分配：返回 fire/id（非阻塞采样不到，组合读口即可）----
  task automatic do_alloc(input int my_seq, output logic [2:0] id_o,
                          output logic fired);
    @(negedge clk);
    alloc_valid = 1'b1;
    alloc_pc    = BASE + 39'((my_seq % 64) * 64);
    alloc_size  = 7'd64;
    alloc_meta  = META_W'(my_seq);
    #0.1;
    id_o  = alloc_id;
    fired = alloc_fire;
    @(negedge clk);
    alloc_valid = 1'b0;
    #0.1;
  endtask

  // 单拍重定向（组合读口在 #0.1 处已反映本拍状态）
  task automatic do_redir(input logic [2:0] id);
    @(negedge clk);
    redir_valid = 1'b1;
    redir_id    = id;
    @(negedge clk);
    redir_valid = 1'b0;
    #0.1;
  endtask

  // 查询某 id 的组身份（组合口）
  task automatic probe(input logic [2:0] id, output logic vld,
                       output logic [VA_W-1:0] pc, output logic [META_W-1:0] meta);
    ibuf_id = id;
    #0.1;
    vld  = ibuf_valid;
    pc   = ibuf_pc;
    meta = ibuf_meta;
  endtask

  task automatic do_release(input logic [2:0] id);
    @(negedge clk);
    rel_valid = 1'b1;
    rel_id    = id;
    #0.1;
    check(rel_hit === 1'b1, "release hits head");
    @(negedge clk);
    rel_valid = 1'b0;
    #0.1;
  endtask

  // 窗口内 prefix 查询表的快照
  logic                 v0 [8];
  logic [VA_W-1:0]      p0 [8];
  logic [META_W-1:0]    m0 [8];

  initial begin
    logic [2:0] id;
    logic       fired;
    logic       vld;
    logic [VA_W-1:0]   pc;
    logic [META_W-1:0] mt;
    logic [META_W-1:0] m_id6, m_id7;

    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
    #0.1;
    check(count === 4'd0 && empty === 1'b1 && oldest_valid === 1'b0, "reset: empty window");

    // =================================================================
    // 1) 窗口 6 组（id 0..5），redir_id = 3 ⇒ 只作废 [3, 6)
    // =================================================================
    for (int i = 0; i < 6; i++) begin
      do_alloc(i, id, fired);
      check(fired === 1'b1 && id === 3'(i), $sformatf("alloc %0d gets id %0d", i, i));
    end
    #0.1;
    check(count === 4'd6 && oldest_id === 3'd0, "6 groups in window, head = 0");
    // 快照 prefix（0..4）的 pc/meta，供作废后逐组比对
    for (int i = 0; i < 6; i++) begin
      probe(3'(i), vld, pc, mt);
      v0[i] = vld; p0[i] = pc; m0[i] = mt;
      check(vld === 1'b1, $sformatf("group %0d visible before redirect", i));
    end

    @(negedge clk);
    redir_valid = 1'b1;
    redir_id    = 3'd3;
    #0.1;
    // 同拍：作废数 = count - delta = 3；分配槽 = X
    check(redir_kill_cnt === 4'd3, "redirect 3 in a 6-group window kills 3 groups");
    check(alloc_id === 3'd3, "redirect cycle offers X as the next alloc id");
    check(redir_stale === 1'b0, "in-window redirect is not stale");
    @(negedge clk);
    redir_valid = 1'b0;
    #0.1;

    check(count === 4'd3, "only [3,6) killed: count = 3");
    check(oldest_id === 3'd0 && oldest_valid === 1'b1, "oldest (head) unchanged = 0");
    // prefix 0..2：逐组身份不变
    for (int i = 0; i < 3; i++) begin
      probe(3'(i), vld, pc, mt);
      check(vld === v0[i] && pc === p0[i] && mt === m0[i],
            $sformatf("prefix group %0d unchanged (pc/meta)", i));
    end
    // 被作废的 3..5：查询无效
    for (int i = 3; i < 6; i++) begin
      probe(3'(i), vld, pc, mt);
      check(vld === 1'b0, $sformatf("killed group %0d invisible", i));
    end

    // 3) 同拍/随后分配复用 X = 3
    do_alloc(6, id, fired);
    check(fired === 1'b1 && id === 3'd3, "next alloc reuses the killed boundary id 3");
    check(count === 4'd4, "window = prefix 3 + new group");
    probe(3'd3, vld, pc, mt);
    check(vld === 1'b1 && mt === META_W'(6), "new group 3 carries its own meta");
    probe(3'd1, vld, pc, mt);
    check(vld === 1'b1 && mt === m0[1], "prefix group 1 still intact after refill");

    // =================================================================
    // 2) 环形回绕：把 head 推到 3（释放 0/1/2），再填到 id 0，redir_id = 0
    // =================================================================
    // 当前窗口：id 0,1,2（prefix）+ 3（新组）⇒ 共 4 组
    do_release(3'd0);
    do_release(3'd1);
    do_release(3'd2);
    #0.1;
    check(count === 4'd1 && oldest_id === 3'd3, "after releasing 0/1/2: head = 3");
    // 填到 id 0：4 → 5 → 6 → 7 → 0（5 次分配，窗口 6 组，跨 7→0）
    for (int i = 0; i < 5; i++) begin
      do_alloc(10 + i, id, fired);
      check(fired === 1'b1, "wrap fill alloc fires");
    end
    #0.1;
    check(count === 4'd6 && oldest_id === 3'd3, "wrap window [3..7,0], head = 3");
    probe(3'd0, vld, pc, mt);
    check(vld === 1'b1, "id 0 is in the wrapped window");
    probe(3'd6, vld, pc, mt); m_id6 = mt;
    probe(3'd7, vld, pc, mt); m_id7 = mt;

    // redir 到 7 ⇒ 只作废 {7, 0}
    do_redir(3'd7);
    #0.1;
    check(count === 4'd4, "wrap: redirect 7 kills 2 groups (7,0)");
    check(oldest_id === 3'd3, "wrap: head unchanged (3)");
    probe(3'd6, vld, pc, mt);
    check(vld === 1'b1 && mt === m_id6, "wrap: older group 6 survives with same meta");
    probe(3'd7, vld, pc, mt);
    check(vld === 1'b0, "wrap: killed group 7 invisible");
    probe(3'd0, vld, pc, mt);
    check(vld === 1'b0, "wrap: killed group 0 (after the wrap) invisible");
    probe(3'd3, vld, pc, mt);
    check(vld === 1'b1, "wrap: prefix group 3 still visible");

    // =================================================================
    // 4) stale id（窗口 [3..6]，redir_id = 1 不在窗口）⇒ 保守作废整窗
    // =================================================================
    @(negedge clk);
    redir_valid = 1'b1;
    redir_id    = 3'd1;
    #0.1;
    check(redir_stale === 1'b1, "out-of-window redirect reports stale");
    check(redir_kill_cnt === 4'd4, "stale redirect kills the whole window (4)");
    @(negedge clk);
    redir_valid = 1'b0;
    #0.1;
    check(count === 4'd0 && empty === 1'b1, "stale redirect conservatively kills the window");
    check(oldest_id === 3'd3, "stale kill restarts the window at the old head (3)");

    // =================================================================
    // 5) flush_all：整窗清空（trap/fence.i 路径不受 I-58 影响）
    // =================================================================
    for (int i = 0; i < 3; i++) do_alloc(40 + i, id, fired);
    #0.1;
    check(count === 4'd3, "3 groups for the flush_all case");
    @(negedge clk);
    flush_all = 1'b1;
    #0.1;
    check(redir_kill_cnt === 4'd3, "flush_all reports the whole window as killed");
    @(negedge clk);
    flush_all = 1'b0;
    #0.1;
    check(count === 4'd0 && oldest_id === 3'd0, "flush_all empties the window (head=0)");

    // =================================================================
    // 6) I-151：作废集合（`redir_kill_mask_o`）与同拍归还的一致性
    //  ① mask == 本拍真正拿掉的组集合（`[kill_from, kill_from+kill_cnt)`）；
    //  ② 同拍归还的 head **绝不**落在 mask 里（kill_mask ∩ post_return == ∅）；
    //  ③ 连续 kill：下一拍按**新**窗口算掩码；
    //  ④ kill 时 head 刚好归还（`redir_id == head`）：整窗作废 + 归还不生效。
    //  反证：把 `redir_kill_mask_o` 的起点改取 post-release 的 head（`head_eff`），
    //  ① 的掩码逐位判据立即失败（实测 mask 0000_0110 vs 期望 0000_1100 形状）。
    // =================================================================
    // 重建 5 组窗口（head=0，组 0..4）
    @(negedge clk);
    flush_all = 1'b1;
    @(negedge clk);
    flush_all = 1'b0;
    @(negedge clk);
    for (int i = 0; i < 5; i++) do_alloc(100 + i, id, fired);
    #0.1;
    check(count === 4'd5 && oldest_id === 3'd0, "I-151: window of 5 groups from head 0");
    // (a) 同拍 return + kill：归还 head 0 的同时作废 [3,5)
    rel_valid   = 1'b1; rel_id    = 3'd0;
    redir_valid = 1'b1; redir_id  = 3'd3;
    #0.1;
    check(redir_kill_mask === 8'b0001_1000, "I-151a: mask = [3,5)");
    check(!redir_kill_mask[0], "I-151a: returned group 0 is outside the kill mask");
    check(redir_kill_cnt === 4'd2, "I-151a: kill_cnt = 2 (in-window mask popcount)");
    check(alloc_id === 3'd3, "I-151a: alloc slot = kill boundary");
    check(rel_hit === 1'b1, "I-151a: same-cycle return honored");
    @(negedge clk);
    rel_valid = 1'b0; redir_valid = 1'b0;
    #0.1;
    check(count === 4'd2 && oldest_id === 3'd1, "I-151a: window = [1,3) after return+kill");
    // (b) 连续 kill：紧接着按新窗口 [1,3) 再作废一次
    redir_valid = 1'b1; redir_id = 3'd1;
    #0.1;
    check(redir_kill_mask === 8'b0000_0110, "I-151b: next-cycle mask = groups {1,2} of the new window");
    check(alloc_id === 3'd1, "I-151b: alloc slot = new kill boundary");
    @(negedge clk);
    redir_valid = 1'b0;
    #0.1;
    check(count === 4'd0, "I-151b: consecutive kill empties the window");
    // (c) kill 时 head 刚好归还：`redir_id == head` ⇒ 整窗作废 + 归还不生效
    @(negedge clk);
    flush_all = 1'b1;
    @(negedge clk);
    flush_all = 1'b0;
    @(negedge clk);
    for (int i = 0; i < 3; i++) do_alloc(200 + i, id, fired);
    #0.1;
    check(count === 4'd3, "I-151c: 3-group window for the head-return kill");
    rel_valid   = 1'b1; rel_id   = 3'd0;
    redir_valid = 1'b1; redir_id = 3'd0;
    #0.1;
    check(redir_kill_mask === 8'b0000_0111, "I-151c: mask covers the whole window (incl. head)");
    check(rel_hit === (FLOW_REG_TB ? 1'b0 : 1'b1),
          "I-151c: release deferred while the head is killed (FLOW_REG=1)");
    @(negedge clk);
    rel_valid = 1'b0; redir_valid = 1'b0;
    #0.1;
    check(count === 4'd0, "I-151c: head-return kill empties the window");

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_ftq_kill failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_ftq_kill timeout");
  end

endmodule
