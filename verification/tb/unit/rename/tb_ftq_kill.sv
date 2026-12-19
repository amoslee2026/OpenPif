// tb_ftq_kill.sv — FTQ 作废集合（kill mask）与同拍归还的一致性（I-151）
//
// 被测契约（`openpif_ftq` 的对外语义，rename 侧 `ftq_kill_mask_i` 的真源）：
//   ① `redir_kill_mask_o` == 本拍 FTQ 真正从窗口拿掉的组集合；
//   ② 它与窗口更新同源：`alloc_id_o == kill_from`（作废区间起点 = 新分配槽），
//      `redir_kill_cnt_o` == 掩码里**窗口内**的组数（全清例外，见下）；
//   ③ 同一拍归还（`rel_hit_o`）的组**绝不**落在掩码里：`kill_mask ∩ post_return == ∅`；
//   ④ 一拍结束后窗口 = 旧窗口 − 掩码 − 归还组 + 新分配组（逐位守恒）。
//
// 场景（对应 I-151 的"作废集合可能差一组"）：
//   K1 同拍 return + kill：head 归还的同时重定向作废年轻后缀；
//   K2 连续 kill：紧接着的下一拍再作废一次（窗口已缩、head 已前移）；
//   K3 kill 时 head 刚好归还：`redir_id == head`（整窗作废 + 归还同拍）；
//   K4 stale redirect（id 在窗口外）+ 同拍归还：保守整窗；
//   K5 全清（trap/fence.i）+ 同拍归还；
//   K6 穷举：count×head×off×{rel,redir,flush,alloc} 的确定性子集。
//
// 每个测量拍都在时钟沿前采样组合值（掩码/命中/分配），沿后读寄存窗口并逐 id
// 用查询口（`ibuf_valid_o`）复核成员集合 —— 这样"窗口"不靠 TB 影子状态推断。
`timescale 1ns/1ps

`ifndef FTQ_FLOW_REG
`define FTQ_FLOW_REG 1
`endif

module tb_ftq_kill;
  import openpif_params_pkg::*;

  localparam bit FLOW_REG = (`FTQ_FLOW_REG != 0);
  localparam int META_W = 16;
  localparam int N = FTQ_ENTRIES;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 端口 ------------------------------------------------------------
  logic            alloc_valid = 1'b0;
  logic [VA_W-1:0] alloc_pc    = '0;
  logic [6:0]      alloc_size  = 7'd64;
  logic [META_W-1:0] alloc_meta = '0;
  logic            alloc_ready;
  logic [FTQ_ID_W-1:0] alloc_id;
  logic            alloc_fire;

  logic            rel_valid = 1'b0;
  logic [FTQ_ID_W-1:0] rel_id = '0;
  logic            rel_hit;

  logic [FTQ_ID_W-1:0] ibuf_id = '0;
  logic            ibuf_valid;
  logic [VA_W-1:0] ibuf_pc;
  logic [6:0]      ibuf_size;
  logic [META_W-1:0] ibuf_meta;

  logic [FTQ_ID_W-1:0] ren_id = '0;
  logic            ren_valid;
  logic [VA_W-1:0] ren_pc;
  logic [6:0]      ren_size;
  logic [META_W-1:0] ren_meta;

  logic            meta_upd_valid = 1'b0;
  logic [FTQ_ID_W-1:0] meta_upd_id = '0;
  logic [META_W-1:0] meta_upd_data = '0;
  logic [FTQ_ID_W-1:0] e1_id = '0;
  logic            e1_valid;
  logic [META_W-1:0] e1_meta;

  logic            redir_valid = 1'b0;
  logic [FTQ_ID_W-1:0] redir_id = '0;
  logic            redir_stale;
  logic [3:0]      redir_kill_cnt;
  logic [N-1:0]    redir_kill_mask;
  logic            flush_all = 1'b0;

  logic [3:0]      count;
  logic            empty;
  logic            full;
  logic [FTQ_ID_W-1:0] oldest_id;
  logic            oldest_valid;

  openpif_ftq #(.META_W(META_W)) dut (
      .clk_i             (clk),
      .rst_n_i           (rst_n),
      .alloc_valid_i     (alloc_valid),
      .alloc_ready_o     (alloc_ready),
      .alloc_pc_i        (alloc_pc),
      .alloc_size_i      (alloc_size),
      .alloc_meta_i      (alloc_meta),
      .alloc_id_o        (alloc_id),
      .alloc_fire_o      (alloc_fire),
      .rel_valid_i       (rel_valid),
      .rel_id_i          (rel_id),
      .rel_hit_o         (rel_hit),
      .ibuf_id_i         (ibuf_id),
      .ibuf_valid_o      (ibuf_valid),
      .ibuf_pc_o         (ibuf_pc),
      .ibuf_size_o       (ibuf_size),
      .ibuf_meta_o       (ibuf_meta),
      .ren_id_i          (ren_id),
      .ren_valid_o       (ren_valid),
      .ren_pc_o          (ren_pc),
      .ren_size_o        (ren_size),
      .ren_meta_o        (ren_meta),
      .meta_upd_valid_i  (meta_upd_valid),
      .meta_upd_id_i     (meta_upd_id),
      .meta_upd_i        (meta_upd_data),
      .e1_id_i           (e1_id),
      .e1_valid_o        (e1_valid),
      .e1_meta_o         (e1_meta),
      .redir_valid_i     (redir_valid),
      .redir_id_i        (redir_id),
      .redir_stale_o     (redir_stale),
      .redir_kill_cnt_o  (redir_kill_cnt),
      .redir_kill_mask_o (redir_kill_mask),
      .flush_all_i       (flush_all),
      .count_o           (count),
      .empty_o           (empty),
      .full_o            (full),
      .oldest_id_o       (oldest_id),
      .oldest_valid_o    (oldest_valid)
  );

  // ---- 纯函数模型 ----------------------------------------------------------
  function automatic logic [N-1:0] win_of(input logic [FTQ_ID_W-1:0] hd,
                                          input logic [3:0] c);
    logic [N-1:0] w;
    w = '0;
    for (int i = 0; i < N; i++)
      if (c != 4'd0 && (((i - int'(hd)) & (N-1)) < int'(c))) w[i] = 1'b1;
    return w;
  endfunction

  function automatic int popcnt(input logic [N-1:0] v);
    int s;
    s = 0;
    for (int i = 0; i < N; i++) s += int'(v[i]);
    return s;
  endfunction

  // 期望掩码（寄存器帧契约，与 openpif_ftq.redir_kill_mask_o 同一条式子）
  function automatic logic [N-1:0] exp_mask(input logic redir, input logic [FTQ_ID_W-1:0] rid,
                                             input logic fl, input logic [FTQ_ID_W-1:0] hd,
                                             input logic [3:0] c);
    logic [N-1:0] m;
    int off;
    m   = '0;
    off = (int'(rid) - int'(hd)) & (N-1);
    if (fl) m = '1;
    else if (redir && c != 4'd0) begin
      if (off < int'(c)) begin
        for (int i = 0; i < N; i++)
          if (((i - int'(rid)) & (N-1)) < int'(c) - off) m[i] = 1'b1;
      end else m = win_of(hd, c);
    end
    return m;
  endfunction

  // ---- 驱动任务 ------------------------------------------------------------
  task automatic idle_inputs();
    alloc_valid = 1'b0; rel_valid = 1'b0; redir_valid = 1'b0; flush_all = 1'b0;
  endtask

  task automatic do_reset();
    rst_n = 1'b0;
    idle_inputs();
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
    idle_inputs();
  endtask

  // 一拍：在 negedge 驱动，posedge 提交。
  task automatic pulse_flush();
    flush_all = 1'b1;
    @(negedge clk);
    flush_all = 1'b0;
    @(negedge clk);
  endtask

  // 分配 n 组（假定窗口不满 / 无重定向）
  task automatic fill(input int n);
    for (int k = 0; k < n; k++) begin
      alloc_valid = 1'b1;
      alloc_pc    = VA_W'(k * 64);
      @(negedge clk);           // 驱动在 negedge，沿上提交
      alloc_valid = 1'b0;
    end
    @(negedge clk);
  endtask

  // 归还当前 head 一次（真实归还）
  task automatic release_head();
    rel_valid = 1'b1;
    rel_id    = oldest_id;
    @(negedge clk);
    rel_valid = 1'b0;
    @(negedge clk);
  endtask

  // 后沿读窗口成员集合（逐 id 查 `ibuf_valid_o`）
  task automatic read_window(output logic [N-1:0] w);
    for (int i = 0; i < N; i++) begin
      ibuf_id = FTQ_ID_W'(i);
      #0.1;
      w[i] = ibuf_valid;
    end
    ibuf_id = '0;
  endtask

  // 单个测量拍：检查掩码/命中/分配 + 沿后窗口守恒
  task automatic measure(input bit rel_on, input logic [FTQ_ID_W-1:0] rel_v,
                         input bit redir_on, input logic [FTQ_ID_W-1:0] rid_v,
                         input bit fl_on, input bit alloc_on,
                         input string tag);
    logic [FTQ_ID_W-1:0] hd;
    logic [3:0]          c;
    logic [N-1:0]        pre_w, em, post_w_qry, post_w_exp;
    logic [N-1:0]        rel_onehot;
    bit                  exp_hit, exp_stale, exp_fire;
    int                  off, killed, exp_post_cnt;
    logic [FTQ_ID_W-1:0] exp_post_head, exp_alloc_id;

    // 驱动与采样同源：激励只从这里出（避免 caller 漏驱动某个口）
    rel_valid   = rel_on;
    rel_id      = rel_v;
    redir_valid = redir_on;
    redir_id    = rid_v;
    flush_all   = fl_on;
    alloc_valid = alloc_on;

    #0.1;
    hd = oldest_id;
    c  = count;
    pre_w = win_of(hd, c);
    off   = (int'(rid_v) - int'(hd)) & (N-1);
    em    = exp_mask(redir_on, rid_v, fl_on, hd, c);

    // 期望的归还命中（FLOW_REG=1：重定向当拍且 head 被作废区间带走 ⇒ 顺延）
    exp_hit = rel_on && !fl_on && (c != 4'd0) && (rel_v == hd);
    if (exp_hit && redir_on && !fl_on && FLOW_REG &&
        ((off == 0) || (off >= int'(c))))
      exp_hit = 1'b0;

    // 契约 ①：作废集合（掩码）逐位等于模型
    check(redir_kill_mask === em,
          $sformatf("%s: kill mask %b != expected %b (head=%0d count=%0d rid=%0d rel=%b flush=%b)",
                    tag, redir_kill_mask, em, hd, c, rid_v, rel_on, fl_on));
    // flush 时掩码必须全 1（窗口外的陈旧账目也要清）
    if (fl_on) check(&redir_kill_mask, {tag, ": flush mask is all-ones"});

    // 契约 ②：作废数 = 掩码里窗口内的组数；分配槽 = 区间起点
    killed = popcnt(em & pre_w);
    check(redir_kill_cnt === 4'(killed),
          $sformatf("%s: redir_kill_cnt %0d != in-window mask popcount %0d", tag, redir_kill_cnt, killed));
    check(redir_stale === (redir_on && !fl_on && !((c != 4'd0) && (off < int'(c)))),
          $sformatf("%s: redir_stale %b unexpected (head=%0d count=%0d off=%0d)", tag, redir_stale, hd, c, off));
    if (redir_on && !fl_on) begin
      // 区间起点 = 新分配槽（C1）
      exp_alloc_id = (c != 4'd0 && off < int'(c)) ? rid_v : hd;
      check(alloc_id === exp_alloc_id,
            $sformatf("%s: alloc_id %0d != kill boundary %0d", tag, alloc_id, exp_alloc_id));
    end

    // 契约 ③：**实际归还**的组不在掩码里（kill_mask ∩ post_return == ∅）
    rel_onehot = '0;
    if (exp_hit) rel_onehot[hd] = 1'b1;
    check(((redir_kill_mask & rel_onehot) == '0),
          $sformatf("%s: kill mask %b overlaps the returned group %0d", tag, redir_kill_mask, hd));
    // 归还脉冲被顺延（head 反正被 kill）时，head 必须在掩码里
    if (rel_on && !exp_hit && !fl_on && (c != 4'd0) && (rel_v == hd))
      check(redir_kill_mask[hd], $sformatf("%s: deferred return must have head %0d in the kill mask", tag, hd));

    check(rel_hit === exp_hit,
          $sformatf("%s: rel_hit %b expected %b (head=%0d count=%0d rid=%0d off=%0d)",
                    tag, rel_hit, exp_hit, hd, c, rid_v, off));

    // 契约 ④：沿后窗口 = 旧窗口 − 掩码 − 归还 + 新分配
    exp_fire      = alloc_on && alloc_ready;
    exp_post_head = fl_on ? '0 : hd + FTQ_ID_W'(exp_hit);
    exp_post_cnt  = fl_on ? 0 : (int'(c) - killed - int'(exp_hit) + int'(exp_fire));
    check(alloc_fire === exp_fire, $sformatf("%s: alloc_fire %b expected %b", tag, alloc_fire, exp_fire));

    @(posedge clk);
    #0.1;
    check(count === 4'(exp_post_cnt),
          $sformatf("%s: post count %0d expected %0d", tag, count, exp_post_cnt));
    check(oldest_id === exp_post_head,
          $sformatf("%s: post head %0d expected %0d", tag, oldest_id, exp_post_head));
    read_window(post_w_qry);
    post_w_exp = win_of(exp_post_head, 4'(exp_post_cnt));
    check(post_w_qry === post_w_exp,
          $sformatf("%s: post window %b expected %b (head=%0d count=%0d)", tag,
                    post_w_qry, post_w_exp, exp_post_head, exp_post_cnt));
    // 掩码里每一组都必须真的离开窗口（除全清/复用同 id 的新组）
    for (int i = 0; i < N; i++)
      if (em[i] && pre_w[i] && !exp_fire && post_w_qry[i])
        check(1'b0, $sformatf("%s: killed group %0d is still in the window", tag, i));
  endtask

  task automatic clear_stim();
    alloc_valid = 1'b0; rel_valid = 1'b0; redir_valid = 1'b0; flush_all = 1'b0;
    @(negedge clk);
  endtask

  int cnt_i, prerel_i, off_i;

  initial begin
    do_reset();

    // =====================================================================
    // K1 同拍 return + kill：head 归还的同时作废年轻后缀
    // =====================================================================
    pulse_flush();
    fill(5);                        // head=0, count=5 (组 0..4)
    check(count === 4'd5 && oldest_id === 3'd0, "K1: setup 5 groups from head 0");
    redir_valid = 1'b1; redir_id = 3'd3;
    rel_valid   = 1'b1; rel_id   = 3'd0;
    measure(1'b1, 3'd0, 1'b1, 3'd3, 1'b0, 1'b0, "K1 same-cycle return+kill");
    clear_stim();
    check(count === 4'd2 && oldest_id === 3'd1, "K1: window = [1,3) after return+kill");

    // =====================================================================
    // K2 连续 kill：下一拍再作废一次（窗口/head 已更新）
    // =====================================================================
    pulse_flush();
    fill(6);                        // head=0, count=6 (组 0..5)
    redir_valid = 1'b1; redir_id = 3'd4;
    measure(1'b0, 3'd0, 1'b1, 3'd4, 1'b0, 1'b0, "K2 kill #1");
    clear_stim();
    check(count === 4'd4 && oldest_id === 3'd0, "K2: window = [0,4) after kill #1");
    redir_valid = 1'b1; redir_id = 3'd1;
    measure(1'b0, 3'd0, 1'b1, 3'd1, 1'b0, 1'b1, "K2 kill #2 + alloc");
    clear_stim();
    check(count === 4'd2 && oldest_id === 3'd0, "K2: window = [0,2) after kill #2");

    // =====================================================================
    // K3 kill 时 head 刚好归还：redir_id == head（整窗作废 + 归还同拍）
    // =====================================================================
    pulse_flush();
    fill(4);                        // head=0, count=4
    rel_valid = 1'b1; rel_id = 3'd0;
    redir_valid = 1'b1; redir_id = 3'd0;
    measure(1'b1, 3'd0, 1'b1, 3'd0, 1'b0, 1'b0, "K3 kill at returning head");
    clear_stim();
    check(count === 4'd0, "K3: whole window killed, no release consumed");
    check(rel_hit === 1'b0, "K3: release deferred (head is killed this cycle)");

    // =====================================================================
    // K4 stale redirect（id 在窗口外）+ 同拍归还
    // =====================================================================
    pulse_flush();
    fill(3);                        // head=0, count=3
    rel_valid = 1'b1; rel_id = 3'd0;
    redir_valid = 1'b1; redir_id = 3'd6;   // 6 > [0,3) ⇒ stale
    measure(1'b1, 3'd0, 1'b1, 3'd6, 1'b0, 1'b0, "K4 stale redirect + return");
    clear_stim();
    check(count === 4'd0, "K4: stale redirect kills the whole window");

    // =====================================================================
    // K5 全清 + 同拍归还
    // =====================================================================
    pulse_flush();
    fill(6);
    rel_valid = 1'b1; rel_id = 3'd0;
    flush_all = 1'b1;
    measure(1'b1, 3'd0, 1'b0, 3'd0, 1'b1, 1'b0, "K5 flush_all + return");
    clear_stim();
    check(count === 4'd0 && oldest_id === 3'd0, "K5: flushed window is empty");

    // =====================================================================
    // K6 穷举：count × head 位置 × redir 距离 × {rel, redir, flush, alloc}
    // =====================================================================
    for (cnt_i = 0; cnt_i <= N; cnt_i++) begin
      // 归还要留至少一组（`prerel` 只用来把 head 推到非 0 位置）
      for (prerel_i = 0; prerel_i <= ((cnt_i < 3) ? ((cnt_i > 0) ? cnt_i - 1 : 0) : 2); prerel_i++) begin
        for (off_i = 0; off_i < N; off_i++) begin
          for (int rb = 0; rb < 2; rb++)
          for (int db = 0; db < 2; db++)
          for (int fb = 0; fb < 2; fb++)
          for (int ab = 0; ab < 2; ab++) begin
            pulse_flush();
            fill(cnt_i);
            for (int k = 0; k < prerel_i; k++) release_head();
            if (count !== 4'(cnt_i - prerel_i)) begin
              check(1'b0, $sformatf("K6 setup: count %0d != %0d (cnt %0d prerel %0d)",
                                    count, cnt_i - prerel_i, cnt_i, prerel_i));
            end else begin
              rel_valid   = (rb != 0);
              redir_valid = (db != 0);
              redir_id    = FTQ_ID_W'((int'(oldest_id) + off_i) & (N-1));
              flush_all   = (fb != 0);
              alloc_valid = (ab != 0);
              measure((rb != 0), oldest_id, (db != 0), redir_id, (fb != 0), (ab != 0),
                      $sformatf("K6 c=%0d pre=%0d off=%0d rel=%b redir=%b flush=%b alloc=%b",
                                cnt_i, prerel_i, off_i, rb, db, fb, ab));
              clear_stim();
            end
          end
        end
      end
    end

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  initial begin
    #2000000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt + 1);
    $finish;
  end

endmodule
