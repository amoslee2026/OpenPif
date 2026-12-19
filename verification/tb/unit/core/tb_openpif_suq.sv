// tb_openpif_suq.sv — openpif_suq 定向单元 TB
//
// 覆盖：复位、E1 入队下一拍才可见（E1+1）、入队序=程序序出队（含 4 bit 回卷）、
//       两路/拍出队、train_ready 反压保持、重定向丢弃年轻项（含同拍入队）、
//       保留重定向分支自身、flush_all、满/空与指针回绕、重定向后空洞回收、
//       seq 重复项（胶合层两 lane/拍只 +1）。
`timescale 1ns/1ps

module tb_openpif_suq;
  import openpif_params_pkg::*;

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
  logic [1:0]              enq_valid = '0;
  logic [1:0][3:0]         enq_seq = '0;
  logic [1:0][BR_ID_W-1:0] enq_br_id = '0;
  logic [1:0][VA_W-1:0]    enq_pc = '0;
  logic [1:0]              enq_taken = '0;
  logic [1:0][VA_W-1:0]    enq_target = '0;
  logic [1:0][2:0]         enq_btype = '0;
  // 训练元数据载荷（不透明；本 TB 只用低 7 位模拟 provider/alt）
  localparam int PAYLOAD_W = 106;
  logic [1:0][PAYLOAD_W-1:0] enq_payload = '0;
  logic [1:0]              enq_ready;

  logic [1:0]              train_valid;
  logic                    train_ready = 1'b0;
  logic [1:0][3:0]         train_seq;
  logic [1:0][BR_ID_W-1:0] train_br_id;
  logic [1:0][VA_W-1:0]    train_pc;
  logic [1:0]              train_taken;
  logic [1:0][VA_W-1:0]    train_target;
  logic [1:0][2:0]         train_btype;
  logic [1:0][PAYLOAD_W-1:0] train_payload;

  logic                    redir_valid = 1'b0;
  logic [3:0]              redir_seq = '0;
  logic [BR_ID_W-1:0]      redir_br_id = '0;
  logic                    flush_all = 1'b0;

  logic [4:0]              count;
  logic                    empty;
  logic                    full;

  openpif_suq dut (
      .clk_i           (clk),
      .rst_n_i         (rst_n),
      .enq_valid_i     (enq_valid),
      .enq_seq_i       (enq_seq),
      .enq_br_id_i     (enq_br_id),
      .enq_pc_i        (enq_pc),
      .enq_taken_i     (enq_taken),
      .enq_target_i    (enq_target),
      .enq_btype_i     (enq_btype),
      .enq_payload_i   (enq_payload),
      .enq_ready_o     (enq_ready),
      .train_valid_o   (train_valid),
      .train_ready_i   (train_ready),
      .train_seq_o     (train_seq),
      .train_br_id_o   (train_br_id),
      .train_pc_o      (train_pc),
      .train_taken_o   (train_taken),
      .train_target_o  (train_target),
      .train_btype_o   (train_btype),
      .train_payload_o (train_payload),
      .redir_valid_i   (redir_valid),
      .redir_seq_i     (redir_seq),
      .redir_br_id_i   (redir_br_id),
      .flush_all_i     (flush_all),
      .count_o         (count),
      .empty_o         (empty),
      .full_o          (full)
  );

  // 采样结果
  logic [1:0]      s_valid;
  logic [1:0][3:0] s_seq;
  logic [1:0][6:0] s_payload;
  logic [1:0][VA_W-1:0] s_pc, s_target;
  logic            same_cycle_train;
  logic [1:0]      s_ready;

  task automatic sample();
    #0.1;
    s_valid = train_valid;
    s_seq   = train_seq;
    s_payload = {train_payload[1][6:0], train_payload[0][6:0]};
    s_pc    = train_pc;
    s_target = train_target;
    s_ready = enq_ready;
  endtask

  task automatic do_reset();
    rst_n       = 1'b0;
    enq_valid   = '0;
    train_ready = 1'b0;
    redir_valid = 1'b0;
    flush_all   = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  // 单条入队：lane0。
  task automatic enq_one(input logic [3:0] seq,
                         input logic [VA_W-1:0] pc,
                         input logic taken,
                         input logic [VA_W-1:0] tgt,
                         input logic [2:0] bt,
                         input logic [2:0] prov,
                         input logic [3:0] alt,
                         input logic [BR_ID_W-1:0] brid);
    enq_valid      = 2'b01;
    enq_seq[0]     = seq;
    enq_br_id[0]   = brid;
    enq_pc[0]      = pc;
    enq_taken[0]   = taken;
    enq_target[0]  = tgt;
    enq_btype[0]   = bt;
    enq_payload[0] = {PAYLOAD_W{1'b0}};
    enq_payload[0][6:0] = {prov, alt};
    enq_seq[1]     = '0;
    enq_br_id[1]   = '0;
    enq_pc[1]      = '0;
    enq_taken[1]   = 1'b0;
    enq_target[1]  = '0;
    enq_btype[1]   = '0;
    enq_payload[1] = '0;
    #0.1;
    same_cycle_train = train_valid[0] || train_valid[1];
    @(posedge clk);
    @(negedge clk);
    enq_valid = '0;
  endtask

  // 两路同拍入队。
  task automatic enq_two(input logic [3:0] seq0, input logic [3:0] seq1);
    enq_valid      = 2'b11;
    enq_seq[0]     = seq0;
    enq_br_id[0]   = 2'd1;
    enq_pc[0]      = 39'h2000 + VA_W'(seq0) * 4;
    enq_taken[0]   = 1'b1;
    enq_target[0]  = 39'h3000 + VA_W'(seq0) * 4;
    enq_btype[0]   = 3'd1;
    enq_payload[0][6:0] = {3'd2, 4'h5};
    enq_seq[1]     = seq1;
    enq_br_id[1]   = 2'd2;
    enq_pc[1]      = 39'h2000 + VA_W'(seq1) * 4;
    enq_taken[1]   = 1'b0;
    enq_target[1]  = 39'h3000 + VA_W'(seq1) * 4;
    enq_btype[1]   = 3'd2;
    enq_payload[1][6:0] = {3'd1, 4'h9};
    #0.1;
    s_ready = enq_ready;
    @(posedge clk);
    @(negedge clk);
    enq_valid = '0;
  endtask

  // 一个训练拍：采样当前两路输出并在沿上弹出。
  task automatic train_pop();
    train_ready = 1'b1;
    sample();
    @(posedge clk);
    @(negedge clk);
    train_ready = 1'b0;
  endtask

  task automatic redir_pulse(input logic [3:0] seq);
    redir_valid = 1'b1;
    redir_seq   = seq;
    redir_br_id = 2'd1;
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
  endtask

  task automatic flush_pulse();
    flush_all = 1'b1;
    @(posedge clk);
    @(negedge clk);
    flush_all = 1'b0;
  endtask

  initial begin
    do_reset();

    // ---- T1 复位 ---------------------------------------------------------
    check(count === 5'd0 && empty === 1'b1, "reset: empty");
    check(full === 1'b0, "reset: not full");
    check(enq_ready === 2'b11, "reset: 2 enqueue slots");
    sample();
    check(s_valid === 2'b00, "reset: no training");

    // ---- T2 单条入队：E1+1 才可见 ---------------------------------------
    enq_one(4'd5, 39'h1000, 1'b1, 39'h8000, 3'd1, 3'd2, 4'hA, 2'd1);
    check(same_cycle_train === 1'b0, "E1 enqueue is not visible in the same cycle");
    sample();
    check(count === 5'd1, "one entry queued");
    check(s_valid === 2'b01 && s_seq[0] === 4'd5, "E1+1: entry visible next cycle");
    check(s_pc[0] === 39'h1000 && s_target[0] === 39'h8000, "entry pc/target preserved");
    check(s_payload[0][6:0] === {3'd2, 4'hA}, "entry payload metadata preserved");
    check(train_taken[0] === 1'b1 && train_btype[0] === 3'd1, "entry taken/btype preserved");
    check(train_br_id[0] === 2'd1, "entry br_id preserved");

    // ---- T3 两条在队：A 为更老 ------------------------------------------
    enq_one(4'd9, 39'h1040, 1'b0, 39'h9000, 3'd2, 3'd1, 4'h3, 2'd2);
    sample();
    check(count === 5'd2, "two entries queued");
    check(s_valid === 2'b11 && s_seq[0] === 4'd5 && s_seq[1] === 4'd9,
          "dequeue order follows program seq (5 then 9)");

    // ---- T4 队列顺序 = 入队序（= 程序序），不做 seq 重排 -----------------
    // 旧实现用"取 seq 最小两项"兜住"乱序到达"；指针制 FIFO 把这条假设显式化
    // （见 RTL 头 I-1'）：E1 按程序序入队，错误路径项由重定向 seq 过滤丢弃。
    enq_one(4'd2, 39'h1080, 1'b1, 39'hA000, 3'd1, 3'd3, 4'h1, 2'd3);
    sample();
    check(count === 5'd3, "three entries queued");
    check(s_valid === 2'b11 && s_seq[0] === 4'd5 && s_seq[1] === 4'd9,
          "dequeue order = enqueue (program) order: 5 then 9");

    // ---- T5 两路/拍出队，反压保持 ---------------------------------------
    train_ready = 1'b0;
    sample();
    check(s_seq[0] === 4'd5 && s_seq[1] === 4'd9, "train_ready=0 holds selection");
    train_pop();
    check(count === 5'd1, "pop 2 entries");
    sample();
    check(s_valid === 2'b01 && s_seq[0] === 4'd2, "remaining entry is seq 2");
    train_pop();
    check(count === 5'd0 && empty === 1'b1, "drained");
    sample();
    check(s_valid === 2'b00, "empty: no train valid");

    // ---- T6 两路同拍入队 -------------------------------------------------
    enq_two(4'd4, 4'd6);
    check(s_ready === 2'b11, "two-lane enqueue: both ready");
    sample();
    check(count === 5'd2, "two-lane enqueue: 2 entries");
    check(s_valid === 2'b11 && s_seq[0] === 4'd4 && s_seq[1] === 4'd6,
          "two-lane enqueue: seq order");
    check(s_pc[0] === 39'h2010 && train_br_id[0] === 2'd1, "two-lane lane0 payload");
    check(s_pc[1] === 39'h2018 && train_br_id[1] === 2'd2, "two-lane lane1 payload");
    train_pop();
    check(count === 5'd0, "two-lane entries trained in one cycle");

    // ---- T7 4 bit seq 回卷：14,15,0,1 的程序序 ---------------------------
    enq_one(4'd14, 39'h3000, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd15, 39'h3004, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd0,  39'h3008, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd1,  39'h300C, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    sample();
    check(s_seq[0] === 4'd14 && s_seq[1] === 4'd15,
          "wrap: oldest pair is 14,15 (not numeric minimum)");
    train_pop();
    check(count === 5'd2, "wrap: 2 trained, 2 left");
    sample();
    check(s_seq[0] === 4'd0 && s_seq[1] === 4'd1, "wrap: next pair is 0,1");
    train_pop();
    check(count === 5'd0, "wrap: queue drained");

    // ---- T8 重定向丢弃年轻项（含同拍入队）--------------------------------
    do_reset();
    enq_one(4'd10, 39'h4000, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd11, 39'h4004, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd12, 39'h4008, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    check(count === 5'd3, "redirect test: 3 entries");

    // 重定向 seq=11：12 是年轻项；同拍入队 seq=13 也必须被丢弃。
    redir_valid = 1'b1;
    redir_seq   = 4'd11;
    redir_br_id = 2'd2;
    enq_valid   = 2'b01;
    enq_seq[0]  = 4'd13;
    enq_pc[0]   = 39'h4010;
    enq_br_id[0]= 2'd2;
    enq_taken[0]= 1'b1;
    enq_target[0] = 39'h5000;
    enq_btype[0]  = 3'd1;
    enq_payload[0] = '0;
    sample();
    check(s_valid === 2'b11 && s_seq[0] === 4'd10 && s_seq[1] === 4'd11,
          "redirect: young entry 12 excluded from training immediately");
    @(posedge clk);
    @(negedge clk);
    redir_valid = 1'b0;
    enq_valid   = 2'b00;
    // I-4'：作废的**存储维护**在判决后一拍生效（`kill_q`），再等一拍看占用数。
    @(posedge clk); @(negedge clk);
    check(count === 5'd2, "redirect: younger entry 12 discarded 1 cycle later (I-4'), enq 13 dropped");
    enq_valid = 2'b00;
    sample();
    check(s_seq[0] === 4'd10 && s_seq[1] === 4'd11, "redirect: survivors are 10,11");

    // ---- T9 重定向分支自身（delta=0）保留 --------------------------------
    redir_pulse(4'd10);
    @(posedge clk); @(negedge clk);
    check(count === 5'd1, "redirect self: only branch itself survives (1 cycle later, I-4')");
    sample();
    check(s_valid === 2'b01 && s_seq[0] === 4'd10, "redirect self: entry 10 kept");

    // ---- T10 flush_all ---------------------------------------------------
    enq_one(4'd20, 39'h4100, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    check(count === 5'd2, "flush: 2 entries");
    flush_all = 1'b1;
    @(posedge clk);
    @(negedge clk);
    flush_all = 1'b0;
    check(count === 5'd0 && empty === 1'b1, "flush_all drains queue");
    sample();
    check(s_valid === 2'b00, "flush_all: no training");

    // ---- T11 满/反压/同拍 pop+push 复用槽 --------------------------------
    do_reset();
    for (int i = 0; i < 15; i++)
      enq_one(4'(i), 39'h6000 + VA_W'(i) * 4, 1'b0, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    check(count === 5'd15, "15 entries queued");
    sample();
    check(s_ready === 2'b01, "15 entries: only one enqueue slot");
    enq_one(4'd15, 39'h7000, 1'b0, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    check(count === 5'd16 && full === 1'b1, "queue full at 16");
    check(enq_ready === 2'b00, "full: both enqueue slots blocked");

    // 满队列当拍：**不**同拍复用训练腾出的槽（I-6'，2 GHz 时序刀的代价：
    // enq_ready 不再依赖本拍 trained），空出的槽下一拍可用。
    enq_valid   = 2'b11;
    enq_seq[0]  = 4'd1;
    enq_seq[1]  = 4'd2;
    enq_pc[0]   = 39'h8000;
    enq_pc[1]   = 39'h8004;
    enq_br_id[0]= 2'd0;
    enq_br_id[1]= 2'd0;
    enq_taken[0]= 1'b1;
    enq_taken[1]= 1'b1;
    enq_target[0]= 39'h0;
    enq_target[1]= 39'h0;
    enq_btype[0]= 3'd1;
    enq_btype[1]= 3'd1;
    enq_payload[0]= '0;
    enq_payload[1]= '0;
    train_ready = 1'b1;
    #0.1;
    check(enq_ready === 2'b00, "full: no same-cycle slot reuse (I-6')");
    @(posedge clk);
    @(negedge clk);
    train_ready = 1'b0;
    check(count === 5'd14, "pop2 with enqueue dropped: occupancy 14");

    // 下一拍：刚空出的槽可复用。
    #0.1;
    check(enq_ready === 2'b11, "freed slots are reusable next cycle");
    @(posedge clk);
    @(negedge clk);
    enq_valid   = 2'b00;
    check(count === 5'd16, "re-enqueue refills to 16");

    flush_pulse();
    check(count === 5'd0, "final flush empties queue");
    sample();
    check(s_valid === 2'b00, "final flush: no training");

    // ---- T12 重定向后中间空洞回收 + 后续入队 -----------------------------
    do_reset();
    enq_one(4'd4, 39'h9000, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd5, 39'h9004, 1'b0, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd6, 39'h9008, 1'b0, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd7, 39'h900C, 1'b0, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    check(count === 5'd4, "hole test: 4 entries");
    redir_pulse(4'd5);   // 丢弃 6/7（delta 1,2），保留 4/5
    @(posedge clk); @(negedge clk);
    check(count === 5'd2, "hole test: middle entries discarded (1 cycle later, I-4')");
    sample();
    check(s_valid === 2'b11 && s_seq[0] === 4'd4 && s_seq[1] === 4'd5,
          "hole test: survivors 4,5 still train in order");
    train_pop();
    check(count === 5'd0 && empty === 1'b1, "hole test: drained after pops");
    enq_one(4'd8, 39'h9100, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd9, 39'h9104, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    sample();
    check(s_valid === 2'b11 && s_seq[0] === 4'd8 && s_seq[1] === 4'd9,
          "hole test: post-redirect entries train in enqueue order");
    flush_pulse();
    check(count === 5'd0, "hole test: flush");

    // ---- T13 seq 重复（胶合层两 lane/拍只 +1，合法输入里可能出现）--------
    // FIFO 不去重：两条同 seq 项各占一槽，按入队序训练；断言允许 delta=0。
    do_reset();
    enq_one(4'd6, 39'h9200, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    enq_one(4'd6, 39'h9204, 1'b0, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    check(count === 5'd2, "duplicate seq: both entries queued");
    sample();
    check(s_valid === 2'b11 && s_seq[0] === 4'd6 && s_seq[1] === 4'd6,
          "duplicate seq: both trained, payload independent");
    check(s_pc[0] === 39'h9200 && s_pc[1] === 39'h9204,
          "duplicate seq: per-slot payload preserved");
    train_pop();
    check(count === 5'd0, "duplicate seq: drained");

    // ---- T14 head 指针 16 槽整轮回绕 + 空边界（I-625 S-1/S-2 定向）--------
    // S-1 把空队判据换成已寄存的 `live_fast5`（等价性由 SIM 断言 A7 逐拍
    // 证明）。本用例刻意走「满 16 → 全排空（head 越过 15→0 回绕）→ 空 →
    // 单条 → 再排空」，让回绕/空/满三类边界上的判据都被 A7 与计数检查覆盖。
    do_reset();
    for (int i = 0; i < 16; i++)
      enq_one(4'(i), 39'hA000 + VA_W'(i) * 4, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    check(count === 5'd16 && full === 1'b1, "head-wrap: full at 16");
    for (int k = 0; k < 8; k++)
      train_pop();                                   // 8 拍 × 2 = 16 项
    check(count === 5'd0 && empty === 1'b1,
          "head-wrap: drained to empty, head wrapped 16->0");
    sample();
    check(s_valid === 2'b00, "head-wrap: empty, no training");
    // 空 → 首项：head 已绕回 0，新项必须在本拍可见且不能读到旧项
    enq_one(4'd3, 39'hB000, 1'b1, 39'h0, 3'd1, 3'd0, 4'h0, 2'd0);
    sample();
    check(s_valid === 2'b01 && s_seq[0] === 4'd3 && s_pc[0] === 39'hB000,
          "head-wrap: first entry after wrap trains, no stale entry");
    train_pop();
    check(count === 5'd0 && empty === 1'b1, "head-wrap: drained again");

    @(negedge clk);
    $display("TB openpif_suq: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_openpif_suq failed");
    $finish;
  end

  initial begin
    #20000;
    $fatal(1, "tb_openpif_suq timeout");
  end
endmodule
