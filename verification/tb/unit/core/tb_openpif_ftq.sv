// tb_openpif_ftq.sv — openpif_ftq 定向单元 TB
//
// 覆盖：复位、8 组分配（id 单调、元数据正确）、满/反压、head 回收、回收+分配同拍、
//       redirect 同组/多组作废、窗口外 id（stale）全清、flush_all、
//       两个查询口同组多请求、释放与重定向同拍。
`timescale 1ns/1ps

module tb_openpif_ftq;
  import openpif_params_pkg::*;

  // 帧语义分档开关（与 rtl/core/openpif_ftq.sv 同一个宏）：=1 时重定向当拍抑制归还，
  // 作废区间与 `alloc_id` 用 pre-release 帧（断环所需的语义，见 ftq.sv 文件头与
  // spec/design/microarch/frontend.md §2「FTQ_FLOW_REG 的帧定义」）。
`ifndef FTQ_FLOW_REG
`define FTQ_FLOW_REG 0
`endif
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

  // I-25：F3 快照回填口 / E1 查询口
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
  logic                   flush_all = 1'b0;

  logic [3:0]             count;
  logic                   empty;
  logic                   full;
  logic [2:0]             oldest_id;
  logic                   oldest_valid;

  // 分配任务回读
  logic [2:0]             got_id;
  logic                   got_ready;
  logic                   got_fire;
  logic                   got_rel_hit;

  openpif_ftq #(.META_W(META_W)) dut (
      .clk_i          (clk),
      .rst_n_i        (rst_n),
      .alloc_valid_i  (alloc_valid),
      .alloc_ready_o  (alloc_ready),
      .alloc_pc_i     (alloc_pc),
      .alloc_size_i   (alloc_size),
      .alloc_meta_i   (alloc_meta),
      .alloc_id_o     (alloc_id),
      .alloc_fire_o   (alloc_fire),
      .rel_valid_i    (rel_valid),
      .rel_id_i       (rel_id),
      .rel_hit_o      (rel_hit),
      .ibuf_id_i      (ibuf_id),
      .ibuf_valid_o   (ibuf_valid),
      .ibuf_pc_o      (ibuf_pc),
      .ibuf_size_o    (ibuf_size),
      .ibuf_meta_o    (ibuf_meta),
      .ren_id_i       (ren_id),
      .ren_valid_o    (ren_valid),
      .ren_pc_o       (ren_pc),
      .ren_size_o     (ren_size),
      .ren_meta_o     (ren_meta),
      .meta_upd_valid_i (meta_upd_valid),
      .meta_upd_id_i  (meta_upd_id),
      .meta_upd_i     (meta_upd_data),
      .e1_id_i        (e1_id),
      .e1_valid_o     (e1_valid),
      .e1_meta_o      (e1_meta),
      .redir_valid_i  (redir_valid),
      .redir_id_i     (redir_id),
      .redir_stale_o  (redir_stale),
      .redir_kill_cnt_o (redir_kill_cnt),
      .flush_all_i    (flush_all),
      .count_o        (count),
      .empty_o        (empty),
      .full_o         (full),
      .oldest_id_o    (oldest_id),
      .oldest_valid_o (oldest_valid)
  );

  task automatic do_reset();
    rst_n       = 1'b0;
    alloc_valid = 1'b0;
    rel_valid   = 1'b0;
    redir_valid = 1'b0;
    flush_all   = 1'b0;
    ibuf_id     = '0;
    ren_id      = '0;
    meta_upd_valid = 1'b0;
    meta_upd_id    = '0;
    meta_upd_data  = '0;
    e1_id          = '0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  // 一个取指组：在当前 negedge 驱动，下一 posedge 提交。
  task automatic alloc_one(input logic [VA_W-1:0] pc,
                           input logic [6:0] sz,
                           input logic [META_W-1:0] meta);
    alloc_valid = 1'b1;
    alloc_pc    = pc;
    alloc_size  = sz;
    alloc_meta  = meta;
    #0.1;
    got_id    = alloc_id;
    got_ready = alloc_ready;
    got_fire  = alloc_fire;
    @(posedge clk);
    @(negedge clk);
    alloc_valid = 1'b0;
  endtask

  task automatic release_one(input logic [2:0] id);
    rel_valid = 1'b1;
    rel_id    = id;
    #0.1;
    got_rel_hit = rel_hit;
    @(posedge clk);
    @(negedge clk);
    rel_valid = 1'b0;
  endtask

  task automatic qry(input logic [2:0] iid, input logic [2:0] rid);
    ibuf_id = iid;
    ren_id  = rid;
    #0.1;
  endtask

  initial begin
    do_reset();

    // ---- T1 复位状态 ----------------------------------------------------
    check(count === 4'd0, "reset: count 0");
    check(empty === 1'b1, "reset: empty");
    check(full === 1'b0, "reset: not full");
    check(alloc_ready === 1'b1, "reset: alloc_ready");
    check(oldest_valid === 1'b0, "reset: no oldest");
    qry(3'd0, 3'd0);
    check(!ibuf_valid && !ren_valid, "reset: both lookup ports miss");

    // ---- T2 分配 4 组：id 0..3、元数据可查 -------------------------------
    alloc_one(39'h1000, 7'd32, 16'hA001);
    check(got_fire && got_ready, "g0: alloc handshake");
    check(got_id === 3'd0, "g0: id 0");
    alloc_one(39'h1040, 7'd16, 16'hA002);
    check(got_id === 3'd1, "g1: id 1");
    alloc_one(39'h1080, 7'd64, 16'hA003);
    check(got_id === 3'd2, "g2: id 2");
    alloc_one(39'h10C0, 7'd8,  16'hA004);
    check(got_id === 3'd3, "g3: id 3");
    check(count === 4'd4, "4 groups in flight");
    check(oldest_id === 3'd0 && oldest_valid, "oldest is id 0");

    qry(3'd1, 3'd1);
    check(ibuf_valid && ren_valid, "same-group multi-request: both ports hit id 1");
    check(ibuf_pc === 39'h1040 && ibuf_size === 7'd16 && ibuf_meta === 16'hA002,
          "same-group multi-request: ibuf metadata of id 1");
    check(ren_pc === 39'h1040 && ren_size === 7'd16 && ren_meta === 16'hA002,
          "same-group multi-request: rename metadata of id 1");

    qry(3'd2, 3'd0);
    check(ibuf_valid && ibuf_pc === 39'h1080, "dual-port differ: ibuf sees id 2");
    check(ren_valid && ren_pc === 39'h1000, "dual-port differ: rename sees id 0");

    // ---- T3 灌满 8 组 + 反压 --------------------------------------------
    alloc_one(39'h1100, 7'd4, 16'hA005);
    alloc_one(39'h1140, 7'd4, 16'hA006);
    alloc_one(39'h1180, 7'd4, 16'hA007);
    alloc_one(39'h11C0, 7'd4, 16'hA008);
    check(got_id === 3'd7, "8th group gets id 7");
    check(count === 4'd8 && full === 1'b1, "FTQ full at 8 groups");
    check(alloc_ready === 1'b0, "full: alloc_ready low");

    alloc_valid = 1'b1;
    alloc_pc    = 39'h2000;
    alloc_size  = 7'd4;
    alloc_meta  = 16'hFFFF;
    #0.1;
    check(alloc_fire === 1'b0, "full: alloc does not fire");
    alloc_valid = 1'b0;

    // 满时查询 id 7 仍可读
    qry(3'd7, 3'd5);
    check(ibuf_valid && ibuf_meta === 16'hA008, "full: id 7 still readable");
    check(ren_valid && ren_meta === 16'hA006, "full: id 5 still readable");

    // ---- T4 回收 head，下一拍复用 tail id --------------------------------
    release_one(3'd0);
    check(got_rel_hit === 1'b1, "release head accepted");
    check(count === 4'd7, "release head: count 7");
    check(oldest_id === 3'd1 && oldest_valid, "release head: oldest moves to id 1");
    qry(3'd0, 3'd0);
    check(!ibuf_valid && !ren_valid, "released id 0 no longer valid");

    // 回收 + 分配同拍：新组拿 tail=0
    rel_valid    = 1'b1;
    rel_id       = 3'd1;
    alloc_valid  = 1'b1;
    alloc_pc     = 39'h3000;
    alloc_size   = 7'd12;
    alloc_meta   = 16'hB001;
    #0.1;
    check(rel_hit === 1'b1, "release+alloc: release hits head id 1");
    check(alloc_ready === 1'b1 && alloc_fire === 1'b1, "release+alloc: space from release");
    check(alloc_id === 3'd0, "release+alloc: new id is tail 0");
    @(posedge clk);
    @(negedge clk);
    rel_valid   = 1'b0;
    alloc_valid = 1'b0;
    check(count === 4'd7, "release+alloc: count 7 (8-1-1+1)");
    check(oldest_id === 3'd2, "release+alloc: oldest id 2");
    qry(3'd0, 3'd1);
    check(ibuf_valid && ibuf_pc === 39'h3000 && ibuf_meta === 16'hB001,
          "release+alloc: id 0 holds new group");
    check(!ren_valid, "release+alloc: id 1 released");

    alloc_one(39'h3040, 7'd20, 16'hB002);
    check(got_id === 3'd1, "fill back: id 1");
    check(count === 4'd8 && full === 1'b1, "fill back: full again");

    // ---- T5 redirect 同组 + 同拍分配 ------------------------------------
    do_reset();
    alloc_one(39'h4000, 7'd8, 16'hC000);
    alloc_one(39'h4040, 7'd8, 16'hC001);
    alloc_one(39'h4080, 7'd8, 16'hC002);
    alloc_one(39'h40C0, 7'd8, 16'hC003);

    redir_valid = 1'b1;
    redir_id    = 3'd2;
    alloc_valid = 1'b1;
    alloc_pc    = 39'h9000;
    alloc_size  = 7'd16;
    alloc_meta  = 16'hD002;
    #0.1;
    check(redir_stale === 1'b0, "redirect id 2 in window");
    check(redir_kill_cnt === 4'd2, "redirect id 2 kills ids 2..3");
    check(alloc_ready === 1'b1 && alloc_fire === 1'b1, "redirect frees space same cycle");
    check(alloc_id === 3'd2, "redirect refetch reuses id 2");
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
    alloc_valid = 1'b0;
    check(count === 4'd3, "redirect: 2 survivors + 1 new group");
    check(oldest_id === 3'd0, "redirect: oldest still id 0");
    qry(3'd2, 3'd3);
    check(ibuf_valid && ibuf_pc === 39'h9000 && ibuf_meta === 16'hD002,
          "redirect: id 2 now redirect target group");
    check(!ren_valid, "redirect: id 3 invalidated");

    qry(3'd0, 3'd1);
    check(ibuf_valid && ibuf_pc === 39'h4000, "redirect: older group 0 survives");
    check(ren_valid && ren_pc === 39'h4040, "redirect: older group 1 survives");

    // ---- T6 多组作废（redirect id 1 of 0..4）-----------------------------
    do_reset();
    alloc_one(39'h5000, 7'd8, 16'hE000);
    alloc_one(39'h5040, 7'd8, 16'hE001);
    alloc_one(39'h5080, 7'd8, 16'hE002);
    alloc_one(39'h50C0, 7'd8, 16'hE003);
    alloc_one(39'h5100, 7'd8, 16'hE004);
    check(count === 4'd5, "multi: 5 groups in flight");

    redir_valid = 1'b1;
    redir_id    = 3'd1;
    #0.1;
    check(redir_stale === 1'b0, "multi redirect id 1 in window");
    check(redir_kill_cnt === 4'd4, "multi redirect kills ids 1..4");
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
    check(count === 4'd1, "multi redirect leaves 1 group");
    check(oldest_id === 3'd0 && oldest_valid, "multi redirect keeps id 0");
    for (int i = 1; i < 5; i++) begin
      qry(3'(i), 3'(i));
      check(!ibuf_valid && !ren_valid, "multi redirect: killed id invalid");
    end
    qry(3'd0, 3'd0);
    check(ibuf_valid && ibuf_meta === 16'hE000, "multi redirect: id 0 intact");

    // ---- T7 窗口外 id：conservative 全清 --------------------------------
    redir_valid = 1'b1;
    redir_id    = 3'd7;
    #0.1;
    check(redir_stale === 1'b1, "stale id flagged");
    check(redir_kill_cnt === 4'd1, "stale id kills all in-flight groups");
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
    check(count === 4'd0 && empty === 1'b1, "stale redirect empties FTQ");

    // ---- T8 flush_all ----------------------------------------------------
    alloc_one(39'h6000, 7'd8, 16'hF000);
    alloc_one(39'h6040, 7'd8, 16'hF001);
    alloc_one(39'h6080, 7'd8, 16'hF002);
    check(count === 4'd3, "flush: 3 groups before");
    flush_all = 1'b1;
    alloc_valid = 1'b1;
    alloc_pc = 39'h7000;
    alloc_size = 7'd8;
    alloc_meta = 16'hF0FF;
    #0.1;
    check(alloc_ready === 1'b0, "flush: allocation blocked on flush cycle");
    @(posedge clk);
    @(negedge clk);
    flush_all = 1'b0;
    alloc_valid = 1'b0;
    #0.1;
    check(count === 4'd0 && empty === 1'b1, "flush_all empties FTQ");
    check(alloc_ready === 1'b1, "flush_all restores alloc_ready");
    qry(3'd0, 3'd0);
    check(!ibuf_valid && !ren_valid, "flush_all: lookups miss");

    // ---- T9 释放与重定向同拍：被释放 head 作为重定向 id -------------------
    // 帧语义分档（`FTQ_FLOW_REG`）——见 rtl/core/openpif_ftq.sv 文件头与
    // spec/design/microarch/frontend.md §2「FTQ_FLOW_REG 的帧定义」：
    //   =0  `rel_fire` 当拍生效：重定向 id 在 **post-release** 帧里已出窗 ⇒
    //        stale=1 / kill_cnt=2 / 清空后锚在 id 1（下面 3 条期望逐字保留）。
    //   =1  断环模式**抑制**重定向当拍的归还 ⇒ 作废区间按 **pre-release** 帧 ⇒
    //        该 id 仍在窗内 ⇒ stale=0 / kill_cnt=3 / 锚在 id 0；窗口同样在一拍内清空，
    //        且**顺延的那次归还必须真的落地**（T9b 验证，不是被吞）。
    // **硬件不可达**：`redir_id` 来自"仍有 uop 在 ROB"的分支组，而 `rel_fire` 的前提
    //   是该 head 组 uop **全部退休** ⇒ 两者互斥。本用例保留的目的是钉住**帧定义**
    //   （alloc 侧判据用哪一帧），不代表可达行为。
    do_reset();
    alloc_one(39'h8000, 7'd8, 16'h1230);
    alloc_one(39'h8040, 7'd8, 16'h1231);
    alloc_one(39'h8080, 7'd8, 16'h1232);
    rel_valid   = 1'b1;
    rel_id      = 3'd0;
    redir_valid = 1'b1;
    redir_id    = 3'd0;
    #0.1;
    if (!FLOW_REG_TB) begin
      check(rel_hit === 1'b1, "rel+redir: release hits head");
      check(redir_stale === 1'b1, "rel+redir: released id is outside window");
      check(redir_kill_cnt === 4'd2, "rel+redir: kills the 2 remaining groups");
    end else begin
      // 断环帧：当拍归还被顺延，重定向 id 仍在窗内 ⇒ 整窗作废（3 组）
      check(rel_hit === 1'b0 && rel_valid === 1'b1,
            "rel+redir[FLOW_REG]: release deferred in the redirect cycle");
      check(redir_stale === 1'b0,
            "rel+redir[FLOW_REG]: pre-release frame -> id still in window (no stale)");
      check(redir_kill_cnt === 4'd3,
            "rel+redir[FLOW_REG]: pre-release frame -> whole window (3) killed");
    end
    @(posedge clk);
    @(negedge clk);
    rel_valid   = 1'b0;
    redir_valid = 1'b0;
    #0.1;
    check(count === 4'd0, "rel+redir: FTQ empty");
    check(empty === 1'b1 && !oldest_valid, "rel+redir: empty state");
    if (FLOW_REG_TB) begin
      // 帧定义的可观测后果：清空发生在同一拍（≤4 拍要求的最强形式），
      // 且 `alloc_ready` 只看寄存占用 ⇒ 清空后立刻可就绪。
      check(alloc_ready === 1'b1 && full === 1'b0,
            "rel+redir[FLOW_REG]: ready right after the window is emptied");
      check(redir_kill_cnt === 4'd0 && !redir_stale,
            "rel+redir[FLOW_REG]: kill report deasserts next cycle");
    end

    // ---- T10 重新分配从（本帧的）head 开始 ------------------------------
    alloc_one(39'hA000, 7'd4, 16'hAA00);
    if (!FLOW_REG_TB) begin
      check(got_id === 3'd1, "post-flush allocation resumes at head/tail id 1");
      check(count === 4'd1 && oldest_id === 3'd1, "post-flush: single group at id 1");
    end else begin
      check(got_id === 3'd0,
            "post-flush[FLOW_REG]: allocation resumes at the pre-release head id 0");
      check(count === 4'd1 && oldest_id === 3'd0,
            "post-flush[FLOW_REG]: single group at id 0");
    end

    // ---- T9b 重定向目标比被释放的 head 年轻：归还**照常当拍生效**（两帧一致）----
    // 3 组（head=0），归还 id 0 + 重定向 id 1 同拍 ⇒ head 前移一格、作废 [1,3)，
    // 保留组数 = delta - rel_fire = 0 ⇒ 窗口清空、锚在 redir_id(1)。
    // `FLOW_REG=1` 的顺延**只**发生在"作废区间连 head 一起带走"（T9）时，这里不触发。
    do_reset();
    alloc_one(39'h9000, 7'd8, 16'h2200);
    alloc_one(39'h9040, 7'd8, 16'h2201);
    alloc_one(39'h9080, 7'd8, 16'h2202);
    check(count === 4'd3, "rel/kill: 3 groups in flight");
    rel_valid   = 1'b1;
    rel_id      = 3'd0;
    redir_valid = 1'b1;
    redir_id    = 3'd1;
    #0.1;
    check(rel_hit === 1'b1, "rel/kill: release still applies in the redirect cycle");
    check(redir_stale === 1'b0 && redir_kill_cnt === 4'd2,
          "rel/kill: in-window redirect kills [1,3) (2 groups)");
    @(posedge clk);
    @(negedge clk);
    rel_valid   = 1'b0;
    redir_valid = 1'b0;
    #0.1;
    check(count === 4'd0 && empty === 1'b1,
          "rel/kill: head advanced + kill => window empty in one cycle");
    check(alloc_ready === 1'b1, "rel/kill: ready right after the kill");
    alloc_one(39'hA100, 7'd4, 16'hAA01);
    check(got_id === 3'd1, "rel/kill: next allocation resumes at the redirect id 1");

    if (FLOW_REG_TB) begin
      // ---- T9c 顺延的**唯一**触发条件：作废区间连 head 一起带走 --------------
      // 归还 id 0 + 重定向 id 0 同拍（stale-in-post-release 的那个角，T9 已覆盖）：
      // 顺延当拍必须把整个窗口作废（keep=0、kill=count），即"没有对象可回收"。
      do_reset();
      alloc_one(39'hB800, 7'd8, 16'h3300);
      alloc_one(39'hB840, 7'd8, 16'h3301);
      rel_valid   = 1'b1;
      rel_id      = 3'd0;
      redir_valid = 1'b1;
      redir_id    = 3'd0;
      #0.1;
      check(rel_hit === 1'b0, "defer: release suppressed");
      check(redir_kill_cnt === 4'd2 && count === 4'd2,
            "defer: the whole window (incl. the head) is killed in the deferral cycle");
      @(posedge clk);
      @(negedge clk);
      rel_valid   = 1'b0;
      redir_valid = 1'b0;
      #0.1;
      check(count === 4'd0 && empty === 1'b1, "defer: nothing left after the kill");
      check(alloc_ready === 1'b1, "defer: ready (no stranded group)");
    end

    // ---- T11 同拍 trap(flush_all) + mispredict(redir)：flush_all 支配（N-08）----
    do_reset();
    alloc_one(39'hB000, 7'd8, 16'hB100);
    alloc_one(39'hB040, 7'd8, 16'hB101);
    alloc_one(39'hB080, 7'd8, 16'hB102);
    alloc_one(39'hB0C0, 7'd8, 16'hB103);
    check(count === 4'd4, "co-use: 4 groups in flight");

    // 11a 窗口内 redir + flush_all 同拍：不报 stale、整窗作废、同拍禁分配
    redir_valid = 1'b1;
    redir_id    = 3'd2;
    flush_all   = 1'b1;
    alloc_valid = 1'b1;
    alloc_pc    = 39'hC000;
    alloc_size  = 7'd16;
    alloc_meta  = 16'hC0FF;
    #0.1;
    check(redir_stale === 1'b0, "co-use: stale suppressed while flush_all");
    check(redir_kill_cnt === 4'd4, "co-use: kill_cnt = whole window");
    check(alloc_ready === 1'b0 && alloc_fire === 1'b0,
          "co-use: allocation blocked on flush cycle");
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
    flush_all   = 1'b0;
    alloc_valid = 1'b0;
    #0.1;
    check(count === 4'd0 && empty === 1'b1, "co-use: flush wins, window emptied");
    check(oldest_valid === 1'b0, "co-use: no oldest after flush");
    qry(3'd0, 3'd2);
    check(!ibuf_valid && !ren_valid, "co-use: all ids invalidated");

    // 11b 窗口外 redir + flush_all 同拍：同样不报 stale（策略：flush 支配）
    alloc_one(39'hC100, 7'd8, 16'hC200);
    alloc_one(39'hC140, 7'd8, 16'hC201);
    redir_valid = 1'b1;
    redir_id    = 3'd6;          // 不在窗口内
    flush_all   = 1'b1;
    #0.1;
    check(redir_stale === 1'b0, "co-use: out-of-window id not stale under flush_all");
    check(redir_kill_cnt === 4'd2, "co-use: kill_cnt = 2 under flush_all");
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
    flush_all   = 1'b0;
    check(count === 4'd0 && empty === 1'b1, "co-use: flush empties without stale report");

    // 11c 无 flush 的窗口外 redir 仍按 stale 全清（回归 T7 语义）
    alloc_one(39'hC200, 7'd8, 16'hC300);
    alloc_one(39'hC240, 7'd8, 16'hC301);
    alloc_one(39'hC280, 7'd8, 16'hC302);
    redir_valid = 1'b1;
    redir_id    = 3'd7;
    #0.1;
    check(redir_stale === 1'b1, "co-use: stale without flush still reported");
    check(redir_kill_cnt === 4'd3, "co-use: stale kills whole window");
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
    check(count === 4'd0 && empty === 1'b1, "co-use: stale empties window");

    // 11d 全清后重新分配从 id 0 开始
    alloc_one(39'hD000, 7'd4, 16'hD000);
    check(got_id === 3'd0, "co-use: post-flush allocation resumes at id 0");
    check(count === 4'd1 && oldest_id === 3'd0, "co-use: single group at id 0");

    // ---- T12 F3 快照回填 / E1 查询（I-25）--------------------------------
    // 12a 分配占位值先可见；回填后 E1 查到新值，pc/size 不受影响
    e1_id = 3'd0;
    #0.1;
    check(e1_valid && e1_meta === 16'hD000, "T12a allocated placeholder visible at E1");
    meta_upd_valid = 1'b1;
    meta_upd_id    = 3'd0;
    meta_upd_data  = 16'hBEEF;
    @(posedge clk);
    @(negedge clk);
    meta_upd_valid = 1'b0;
    #0.1;
    check(e1_meta === 16'hBEEF, "T12a update port overwrites meta of its group");
    qry(3'd0, 3'd0);
    check(ren_pc === 39'hD000 && ren_size === 7'd4,
          "T12a update leaves pc/size untouched");

    // 12b 按 id 独立：另一个组的 meta 不被改
    alloc_one(39'hD040, 7'd8, 16'hD001);
    check(got_id === 3'd1, "T12b second group id 1");
    e1_id = 3'd1;
    #0.1;
    check(e1_valid && e1_meta === 16'hD001, "T12b id 1 keeps its own placeholder");
    e1_id = 3'd0;
    #0.1;
    check(e1_meta === 16'hBEEF, "T12b id 0 still holds the update");

    // 12c 窗口外 id：E1 端口不报 valid（不回读到已回收组的陈旧 meta）
    e1_id = 3'd5;
    #0.1;
    check(!e1_valid, "T12c out-of-window e1 id reports invalid");

    // 12d 回收 id 0 后重新分配同 id：新组的占位值覆盖旧快照
    release_one(3'd0);
    check(got_rel_hit, "T12d release id 0");
    alloc_one(39'hE000, 7'd16, 16'hE000);
    check(got_id === 3'd2, "T12d new group takes id 2 (ring order)");
    e1_id = 3'd0;
    #0.1;
    check(!e1_valid, "T12d released id 0 out of window");
    e1_id = 3'd2;
    #0.1;
    check(e1_valid && e1_meta === 16'hE000, "T12d new group id 2 has fresh placeholder");

    // =====================================================================
    // T-I184（I-184）：满窗 + 部分截断 + **同拍**分配/快照回填
    // =====================================================================
    // ---- I184-A：满窗 8/8 时一次部分截断必须当拍腾出 id，目标组同拍拿到 ----
    flush_all = 1'b1;
    @(posedge clk); @(negedge clk);
    flush_all = 1'b0;
    check(count === 4'd0, "I184A: window empty after flush");
    for (int i = 0; i < 8; i++) alloc_one(39'h2000 + 39'(i * 16), 7'd16, 16'(16'hB000 + i));
    check(count === 4'd8, "I184A: window full 8/8");
    check(full === 1'b1 && alloc_ready === 1'b0, "I184A: full window back-pressures alloc");
    // 重定向到 id 3（作废 3..7 共 5 组）+ 目标组同拍申请 id
    redir_valid = 1'b1; redir_id = 3'd3;
    alloc_valid = 1'b1; alloc_pc = 39'h9000; alloc_size = 7'd16; alloc_meta = 16'hC003;
    #0.1;
    check(redir_kill_cnt === 4'd5, "I184A: kill [3,8) = 5 groups");
    check(alloc_ready === 1'b1, "I184A: partial kill frees an id in the SAME cycle (no f1_hold)");
    check(alloc_id === 3'd3, "I184A: target group reuses kill_from id 3");
    check(alloc_fire === 1'b1, "I184A: same-cycle free+alloc handshake");
    @(posedge clk); @(negedge clk);
    redir_valid = 1'b0; alloc_valid = 1'b0;
    check(count === 4'd4, "I184A: kept 3 + new 1 = 4 groups");
    check(oldest_id === 3'd0, "I184A: head unchanged (kept groups 0..2)");
    qry(3'd3, 3'd3);
    check(ibuf_valid && ibuf_pc === 39'h9000 && ibuf_meta === 16'hC003,
          "I184A: re-allocated id 3 holds the redirect target's metadata");

    // ---- I184-B：复用 id 时，**死组的迟到快照必须丢弃**（否则新组继承错预测） ----
    //   id 3 现在是重定向目标组（meta=0xC003）。旧一代组 3 的 F3 快照按 I-25 的
    //   两拍延迟正好这一拍回填 —— 它与"重定向 + 同 id 再分配"同拍：必须被丢弃。
    redir_valid = 1'b1; redir_id = 3'd3;              // 再一次部分截断到 id 3
    alloc_valid = 1'b1; alloc_pc = 39'hA000; alloc_size = 7'd16; alloc_meta = 16'hDEAD;
    meta_upd_valid = 1'b1; meta_upd_id = 3'd3; meta_upd_data = 16'h55AA;
    #0.1;
    check(alloc_id === 3'd3, "I184B: re-alloc slot is the killed id");
    @(posedge clk); @(negedge clk);
    redir_valid = 1'b0; alloc_valid = 1'b0; meta_upd_valid = 1'b0;
    qry(3'd3, 3'd3);
    check(ibuf_meta === 16'hDEAD,
          "I184B: killed group's late snapshot is dropped (new group keeps its own meta)");
    check(ibuf_pc === 39'hA000, "I184B: new group pc intact");

    // ---- I184-C：不在作废区间内的快照照常回填 ----
    meta_upd_valid = 1'b1; meta_upd_id = 3'd1; meta_upd_data = 16'h7E57;
    @(posedge clk); @(negedge clk);
    meta_upd_valid = 1'b0;
    qry(3'd1, 3'd1);
    check(ibuf_meta === 16'h7E57, "I184C: snapshot for a live group still lands");

    // =====================================================================
    // T-I186：**空窗 release 脉冲 = 文档化空操作**（不断言）
    //   真实来源：官方 ISA_IMAC 末尾（cycle 6,775 / 6,869）—— rename 在 FTQ 窗口
    //   已清空后仍发出一个 release 脉冲（陈旧 `seen` + ROB-idle 判据）。旧 RTL 的
    //   断言只要求"rel_valid && !flush_all ⇒ 必命中"，于是误报
    //   `release id N is not the oldest (head N)`（实测 count=0、head==tail==id、
    //   `$strobe`/时钟沿同拍同值、`$isunknown=0`）。修好后断言收紧到"id 在窗口内"。
    // =====================================================================
    flush_all = 1'b1;
    @(posedge clk); @(negedge clk);
    flush_all = 1'b0;
    check(count === 4'd0 && oldest_valid === 1'b0, "I186: window empty before no-op release");
    rel_valid = 1'b1; rel_id = 3'd0;          // 空窗（head 恰好也是 0，旧断言的误报形状）
    #0.1;
    check(rel_hit === 1'b0, "I186: release with an empty window is a no-op (no assertion)");
    check(count === 4'd0, "I186: empty-window release does not change count");
    @(posedge clk); @(negedge clk);
    // 另一个 idx（与 head 不同）也必须同样是空操作
    rel_id = 3'd5;
    #0.1;
    check(rel_hit === 1'b0, "I186: empty-window release of a non-head id is a no-op too");
    @(posedge clk); @(negedge clk);
    rel_valid = 1'b0;
    // 空操作之后状态机仍正常：分配 → 归还应命中
    alloc_one(39'hF000, 7'd16, 16'h1860);
    check(got_id === 3'd0 && got_fire, "I186: allocation still works after the no-op");
    release_one(3'd0);
    check(got_rel_hit, "I186: head release accepted after the no-op");
    check(count === 4'd0, "I186: window empty after head release");

    @(negedge clk);
    $display("TB openpif_ftq: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_openpif_ftq failed");
    $finish;
  end

  initial begin
    #20000;
    $fatal(1, "tb_openpif_ftq timeout");
  end
endmodule
