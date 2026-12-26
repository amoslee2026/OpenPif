// tb_ibuf.sv — openpif_ibuf 定向单元 TB
//
// 覆盖：48 entry / 72 uop 信用双约束、整批写握手、6 读口顺序与弹性弹出、
//       读写同拍、flush_all、按 ftq_id 的年轻组清除、入水-出水 = 占用、
//       取指异常位随条目保存/读出与 flush 清除。
//       T14：IBUF_BYPASS=1 时"写→派发同拍直通"（全消费/部分消费/不消费/flush 同拍）。
`timescale 1ns/1ps

`ifndef IBUF_BYPASS
`define IBUF_BYPASS 0
`endif

module tb_ibuf;
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;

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
  logic                       wr_valid = 1'b0;
  logic [IBUF_WR_PORTS-1:0][VA_W-1:0] wr_pc = '0;
  logic [IBUF_WR_PORTS-1:0][31:0]     wr_inst = '0;
  logic [IBUF_WR_PORTS-1:0][1:0]      wr_len = '0;
  logic [IBUF_WR_PORTS-1:0][1:0]      wr_uop = '0;
  logic [IBUF_WR_PORTS-1:0][FTQ_ID_W-1:0] wr_ftq = '0;
  logic [IBUF_WR_PORTS-1:0][5:0]      wr_pred = '0;
  logic [IBUF_WR_PORTS-1:0]           wr_ptaken = '0;
  logic [IBUF_WR_PORTS-1:0][VA_W-1:0] wr_ptarget = '0;
  logic [IBUF_WR_PORTS-1:0]           wr_exc_valid = '0;
  logic [IBUF_WR_PORTS-1:0][4:0]      wr_exc_cause = '0;
  logic [3:0]                 wr_cnt = 4'd0;
  logic                       wr_ready;

  logic                       rd_ready = 1'b0;
  // I-19：每拍允许弹出的条目数（默认整批 6，T12 里改成部分弹出）
  logic [3:0]                 rd_cnt_i = 4'd6;
  logic [IBUF_RD_PORTS-1:0]   rd_valid;
  logic [IBUF_RD_PORTS-1:0][VA_W-1:0] rd_pc;
  logic [IBUF_RD_PORTS-1:0][31:0]     rd_inst;
  logic [IBUF_RD_PORTS-1:0][1:0]      rd_len;
  logic [IBUF_RD_PORTS-1:0][1:0]      rd_uop;
  logic [IBUF_RD_PORTS-1:0][FTQ_ID_W-1:0] rd_ftq;
  logic [IBUF_RD_PORTS-1:0][5:0]      rd_pred;
  logic [IBUF_RD_PORTS-1:0]           rd_ptaken;
  logic [IBUF_RD_PORTS-1:0][VA_W-1:0] rd_ptarget;
  logic [IBUF_RD_PORTS-1:0]           rd_exc_valid;
  logic [IBUF_RD_PORTS-1:0][4:0]      rd_exc_cause;
  logic [3:0]                 rd_cnt;

  logic                       flush_all = 1'b0;
  logic                       flush_ftq_valid = 1'b0;
  logic [FTQ_ID_W-1:0]        flush_ftq_id = '0;

  logic [6:0]                 entries;
  logic [IBUF_CREDIT_W-1:0]   credit;
  logic                       empty;

  openpif_ibuf dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .wr_valid_i (wr_valid), .wr_pc_i (wr_pc), .wr_inst_i (wr_inst),
      .wr_len_i (wr_len), .wr_uop_cnt_i (wr_uop), .wr_ftq_id_i (wr_ftq),
      .wr_pred_i (wr_pred), .wr_cnt_i (wr_cnt), .wr_ready_o (wr_ready),
      .wr_ptaken_i (wr_ptaken), .wr_ptarget_i (wr_ptarget),
      .wr_exc_valid_i (wr_exc_valid), .wr_exc_cause_i (wr_exc_cause),
      .wr_exc_p2_i    ('0),
      .rd_ready_i (rd_ready), .rd_cnt_i (rd_cnt_i), .rd_valid_o (rd_valid), .rd_pc_o (rd_pc),
      .rd_inst_o (rd_inst), .rd_len_o (rd_len), .rd_uop_cnt_o (rd_uop),
      .rd_ftq_id_o (rd_ftq), .rd_pred_o (rd_pred),
      .rd_ptaken_o (rd_ptaken), .rd_ptarget_o (rd_ptarget),
      .rd_exc_valid_o (rd_exc_valid), .rd_exc_cause_o (rd_exc_cause),
      .rd_exc_p2_o    (),
      .rd_cnt_o (rd_cnt),
      .flush_all_i (flush_all), .flush_ftq_valid_i (flush_ftq_valid),
      .flush_ftq_id_i (flush_ftq_id),
      .entries_o (entries), .uop_credit_o (credit), .empty_o (empty)
  );

  int wr_fires = 0;
  always_ff @(posedge clk) if (wr_valid && wr_ready) wr_fires <= wr_fires + 1;

  // 写一批：pc 连续、uop_cnt 可配。
  // 上游契约（ibuf 写求和掩码 TIMING 档跳过的前提，见 openpif_ibuf.sv A2）：
  // `i >= wr_cnt` 的 lane 的 `wr_uop_cnt_i` 必须为 0（两条 producer 腿均如此：
  // fetch_pipe 腿 `lv ? … : '0`；loop 腿默认 `'0` 仅 `i < LOOP_RD_PORTS` 赋值）。
  // 旧版给全部 12 lane 灌非零 uop，靠 ibuf 内部掩码清零——那是**非法激励**；
  // TIMING 档去掉掩码后脏 lane 会漏进 credit ⇒ 本激励按契约清零高 lane。
  task automatic push(input int n, input int uopc, input int ftq, input [VA_W-1:0] base);
    wr_valid = 1'b1;
    wr_cnt   = n[3:0];
    for (int i = 0; i < IBUF_WR_PORTS; i++) begin
      wr_pc[i]   = base + VA_W'(i * 4);
      wr_inst[i] = 32'h0000_0013;             // NOP
      wr_len[i]  = 2'd0;                      // 4 字节编码
      wr_uop[i]  = (i < n) ? uopc[1:0] : 2'd0; // 仅有效 lane 占信用（上游契约）
      wr_ftq[i]  = ftq[FTQ_ID_W-1:0];
      wr_pred[i] = 6'd0;
    end
    begin
      int target;
      target = wr_fires + 1;
      while (wr_fires < target) @(negedge clk);
    end
    wr_valid = 1'b0;
    wr_cnt   = 4'd0;
    @(negedge clk);
  endtask

  task automatic do_reset();
    rst_n = 1'b0;
    wr_valid = 1'b0; rd_ready = 1'b0; flush_all = 1'b0; flush_ftq_valid = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  initial begin
    do_reset();

    // T1: 复位状态
    check(entries == 7'd0, "reset: empty");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT), "reset: full uop credit");
    check(empty === 1'b1, "reset: empty flag");
    check(wr_ready === 1'b1, "reset: wr_ready");

    // T2: 写 12 条 → 占用 12，信用 60
    push(12, 1, 1, 39'h1000);
    check(entries == 7'd12, "after 12 writes: 12 entries");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 12), "after 12 writes: credit 60");

    // T3: 读 6 条，顺序正确
    rd_ready = 1'b1;
    #0.1;
    check(rd_cnt == 4'd6, "read 6 entries/cycle");
    check(rd_pc[0] == 39'h1000 && rd_pc[5] == 39'h1014, "read order is program order");
    check(rd_valid == 6'b11_1111, "all 6 read ports valid");
    @(negedge clk);
    rd_ready = 1'b0;
    check(entries == 7'd6, "6 entries left after pop");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 6), "credit returned by pop");

    // T4: 灌满 48 entry
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
    check(entries == 7'd0, "flush_all empties ibuf");
    push(12, 1, 1, 39'h2000);
    push(12, 1, 2, 39'h3000);
    push(12, 1, 3, 39'h4000);
    push(12, 1, 4, 39'h5000);
    check(entries == 7'd48, "ibuf holds 48 entries");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 48), "credit 24 at 48 entries");
    wr_valid = 1'b0; wr_cnt = 4'd12;
    #0.1;
    check(wr_ready === 1'b0, "full ibuf backpressures writes");
    wr_cnt = 4'd0;

    // T5: 读出 6 条后仍不可写（T-05 契约：接受判据只保留最坏情况上界 space ≥ 12；
    // 生产者 fetch_pipe 的 f4_ld/f4_bypass 也要求同一个上界，故不是新增停顿）。
    rd_ready = 1'b1; @(negedge clk); rd_ready = 1'b0;
    check(entries == 7'd42, "6 popped from full ibuf");
    check(wr_ready === 1'b0, "space 6 < 12: still backpressured (worst-case bound)");
    // 再腾出 6 条（共 12 空位）⇒ 立即可写
    rd_ready = 1'b1; @(negedge clk); rd_ready = 1'b0;
    check(entries == 7'd36, "space 12 after second pop");
    check(wr_ready === 1'b1, "space 12 available again");

    // T6: 信用双约束 —— 36 条 × 2 uop = 72 信用，entry 未满但拒绝
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
    push(12, 2, 5, 39'h6000);
    push(12, 2, 5, 39'h7000);
    push(12, 2, 5, 39'h8000);
    check(entries == 7'd36, "36 entries hold 72 uops");
    check(credit == '0, "uop credit exhausted");
    wr_cnt = 4'd1;
    #0.1;
    check(wr_ready === 1'b0, "credit (not entries) backpressures");
    wr_cnt = 4'd0;

    // T7: 按 ftq_id 清年轻组
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
    push(6, 1, 1, 39'h9000);
    push(6, 1, 2, 39'hA000);
    push(6, 1, 3, 39'hB000);
    flush_ftq_valid = 1'b1; flush_ftq_id = 3'd2;
    @(negedge clk);
    flush_ftq_valid = 1'b0;
    repeat (10) @(negedge clk);
    check(entries == 7'd6, "flush_ftq removes id 2 and younger (12 of 18)");
    check(rd_pc[0] == 39'h9000, "oldest group survives flush_ftq");

    // T8: flush_all 优先级高于同拍写/读
    flush_all = 1'b1;
    wr_valid = 1'b1; wr_cnt = 4'd6;
    @(negedge clk);
    check(entries == 7'd0, "flush_all wins over write");
    flush_all = 1'b0; wr_valid = 1'b0;
    @(negedge clk);

    // T9: 读写同拍记账
    push(12, 1, 7, 39'hC000);
    wr_valid = 1'b1; wr_cnt = 4'd6;
    for (int i = 0; i < 6; i++) begin
      wr_pc[i] = 39'hD000 + VA_W'(i * 4); wr_inst[i] = 32'h13; wr_len[i] = 2'd0;
      wr_uop[i] = 2'd1; wr_ftq[i] = 3'd7; wr_pred[i] = 6'd0;
    end
    for (int i = 6; i < IBUF_WR_PORTS; i++) wr_uop[i] = 2'd0;  // 高 lane 无效 ⇒ 契约清零
    rd_ready = 1'b1;
    @(negedge clk);
    wr_valid = 1'b0; rd_ready = 1'b0;
    check(entries == 7'd12, "simultaneous write6/read6 keeps occupancy");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 12), "credit consistent on dual access");

    // T10: 取指异常随条目保存并按序读出（D1 与 uop 同束）
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
    wr_valid = 1'b1;
    wr_cnt   = 4'd2;
    for (int i = 0; i < 2; i++) begin
      wr_pc[i] = 39'hE000 + VA_W'(i * 4);
      wr_inst[i] = 32'h13; wr_len[i] = 2'd0; wr_uop[i] = 2'd1;
      wr_ftq[i]  = 3'd1;   wr_pred[i] = 6'd0;
    end
    for (int i = 2; i < IBUF_WR_PORTS; i++) wr_uop[i] = 2'd0;  // 高 lane 无效 ⇒ 契约清零
    wr_exc_valid[0] = 1'b1;              // 第 0 条是 fault 组的占位条目
    wr_exc_cause[0] = 5'd12;
    @(negedge clk);
    wr_valid = 1'b0; wr_cnt = 4'd0;
    wr_exc_valid = '0; wr_exc_cause = '0;
    @(negedge clk);
    check(entries == 7'd2, "fault group enqueues one entry");
    rd_ready = 1'b1;
    #0.1;
    check(rd_exc_valid[0] === 1'b1 && rd_exc_cause[0] == 5'd12,
          "exception travels with its uop to D1 (cause=12)");
    check(rd_exc_valid[1] === 1'b0, "following entry carries no exception");
    @(negedge clk);
    rd_ready = 1'b0;
    check(entries == 7'd0, "fault entry popped in program order");

    // T11: flush_all 清掉异常位（不会把旧 fault 带给后面的组）
    push(2, 1, 2, 39'hF000);
    wr_valid = 1'b1; wr_cnt = 4'd1;
    wr_pc[0] = 39'hF100; wr_inst[0] = 32'h13; wr_len[0] = 2'd0;
    wr_uop[0] = 2'd1; wr_ftq[0] = 3'd3; wr_pred[0] = 6'd0;
    for (int i = 1; i < IBUF_WR_PORTS; i++) wr_uop[i] = 2'd0;  // 高 lane 无效 ⇒ 契约清零
    wr_exc_valid[0] = 1'b1; wr_exc_cause[0] = 5'd1;
    @(negedge clk);
    wr_valid = 1'b0; wr_cnt = 4'd0;
    wr_exc_valid = '0; wr_exc_cause = '0;
    @(negedge clk);
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0;
    push(2, 1, 4, 39'hF200);
    rd_ready = 1'b1;
    #0.1;
    check(rd_exc_valid[0] === 1'b0 && rd_exc_valid[1] === 1'b0,
          "flush_all clears exception bits (no stale fault)");
    @(negedge clk);
    rd_ready = 1'b0;

    // T12 (I-19)：部分弹出 —— 下游只接收前缀时，未接收的条目必须留在队首，
    //      下拍从 lane 0 重新呈现；信用只按真正弹出的条目释放。
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
    push(6, 1, 6, 39'h2000);
    rd_ready = 1'b1; rd_cnt_i = 4'd3;
    #0.1;
    check(rd_cnt == 4'd6, "T12: presents 6 lanes");
    check(rd_pc[0] == 39'h2000 && rd_pc[5] == 39'h2014, "T12: presents head 6 in order");
    check(rd_valid == 6'b11_1111, "T12: all 6 lanes valid");
    @(negedge clk);
    check(entries == 7'd3, "T12: pops exactly 3 of 6");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 3), "T12: only popped entries free credit");
    #0.1;
    check(rd_pc[0] == 39'h200C, "T12: 4th instruction re-presented at lane 0");
    check(rd_valid[0] === 1'b1 && rd_valid[2] === 1'b1 && rd_valid[3] === 1'b0,
          "T12: remaining 3 lanes visible, tail invalid");
    rd_cnt_i = 4'd1;
    @(negedge clk);
    check(entries == 7'd2, "T12: pops 1 more");
    #0.1;
    check(rd_pc[0] == 39'h2010, "T12: head advanced by exactly one");
    rd_cnt_i = 4'd6;
    @(negedge clk);
    check(entries == 7'd0, "T12: remaining 2 popped");
    check(empty === 1'b1, "T12: empty after tail drained");
    rd_ready = 1'b0; rd_cnt_i = 4'd6;

    // T13 (I-18)：预测 side-band 随条目保存、按程序序读出、flush 清除
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
    wr_valid = 1'b1; wr_cnt = 4'd3;
    for (int i = 0; i < 3; i++) begin
      wr_pc[i] = 39'h3000 + VA_W'(i * 4);
      wr_inst[i] = 32'h13; wr_len[i] = 2'd0; wr_uop[i] = 2'd1;
      wr_ftq[i] = 3'd1; wr_pred[i] = 6'd0;
      wr_ptaken[i] = 1'b0; wr_ptarget[i] = '0;
    end
    for (int i = 3; i < IBUF_WR_PORTS; i++) wr_uop[i] = 2'd0;  // 高 lane 无效 ⇒ 契约清零
    wr_ptaken[2]  = 1'b1;                 // 第 3 条是预测 taken 的分支
    wr_ptarget[2] = 39'h3000;             // 目标 = 组首
    @(negedge clk);
    wr_valid = 1'b0; wr_cnt = 4'd0;
    wr_ptaken = '0; wr_ptarget = '0;
    @(negedge clk);
    rd_ready = 1'b1; rd_cnt_i = 4'd3;
    #0.1;
    check(rd_ptaken[2] === 1'b1 && rd_ptarget[2] == 39'h3000,
          "T13: predicted-taken branch carries its target");
    check(rd_ptaken[0] === 1'b0 && rd_ptaken[1] === 1'b0,
          "T13: other lanes carry pred_taken=0");
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; rd_ready = 1'b0;
    check(rd_ptaken === 6'd0, "T13: flush clears the pred side-band");
    rd_cnt_i = 4'd6;

    // ---- T14 (IBUF_BYPASS)：冲刷新组"写→派发"同拍直通 ----------------------
    if (`IBUF_BYPASS != 0) begin
      // T14a：空 ibuf + 写 6 + 同拍收 6 ⇒ 写拍即呈现，不落 valid、不占信用
      wr_valid = 1'b1; wr_cnt = 4'd6;
      for (int i = 0; i < IBUF_WR_PORTS; i++) begin
        wr_pc[i]   = 39'h5000 + VA_W'(i * 4);
        wr_inst[i] = 32'h0000_0013 + 32'(i);
        wr_len[i]  = 2'd0; wr_uop[i] = (i < 6) ? 2'd1 : 2'd0; // 仅 6 条有效（契约）
        wr_ftq[i]  = 3'd1; wr_pred[i] = 6'd0;
      end
      rd_ready = 1'b1; rd_cnt_i = 4'd6;
      #0.1;                                  // 写拍组合稳定（negedge 之后、posedge 之前）
      check(rd_cnt == 4'd6, "T14a: bypass presents the 6 written lanes in the write cycle");
      check(rd_valid == 6'b11_1111, "T14a: all 6 lanes valid in the write cycle");
      check(rd_pc[0] == 39'h5000 && rd_pc[5] == 39'h5014, "T14a: bypass keeps program order");
      check(rd_inst[3] == 32'h0000_0013 + 32'd3, "T14a: bypass data == write-port data");
      @(negedge clk);
      wr_valid = 1'b0; wr_cnt = 4'd0;
      check(entries == 7'd0, "T14a: fully bypassed group leaves nothing in the queue");
      check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT), "T14a: bypassed uops take no credit");
      #0.1;
      check(rd_valid == 6'd0, "T14a: empty again next cycle (no duplicate)");

      // T14b：写 12、本拍只收 4 ⇒ 未消费的 8 条原样留在队首（不重复/不丢失）
      flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
      wr_valid = 1'b1; wr_cnt = 4'd12;
      for (int i = 0; i < IBUF_WR_PORTS; i++) begin
        wr_pc[i]   = 39'h6000 + VA_W'(i * 4);
        wr_inst[i] = 32'h0000_0013 + 32'(i);
        wr_len[i]  = 2'd0; wr_uop[i] = 2'd1; wr_ftq[i] = 3'd1; wr_pred[i] = 6'd0;
      end
      rd_ready = 1'b1; rd_cnt_i = 4'd4;
      #0.1;
      check(rd_cnt == 4'd6, "T14b: 12-wide write presents 6 lanes");
      check(rd_valid == 6'b11_1111 && rd_pc[0] == 39'h6000 && rd_pc[5] == 39'h6014,
            "T14b: bypass order for a 12-wide group");
      @(negedge clk);
      wr_valid = 1'b0; wr_cnt = 4'd0;
      check(entries == 7'd8, "T14b: 4 consumed + 8 enqueued");
      check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 8), "T14b: credit = un-consumed uops");
      #0.1;
      check(rd_pc[0] == 39'h6010, "T14b: leftover re-presented from lane 0 (no dup/loss)");
      check(rd_valid[0] === 1'b1 && rd_valid[5] === 1'b1, "T14b: 6 of 8 leftovers visible");
      check(rd_inst[0] == 32'h0000_0013 + 32'd4, "T14b: leftover data is the 5th instruction");
      rd_ready = 1'b0; rd_cnt_i = 4'd6;

      // T14c：写拍下游不收（rd_ready=0）⇒ 不下发也不重复，下一拍从阵列正常读
      flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
      wr_valid = 1'b1; wr_cnt = 4'd6;
      for (int i = 0; i < IBUF_WR_PORTS; i++) begin
        wr_pc[i]   = 39'h7000 + VA_W'(i * 4);
        wr_inst[i] = 32'h0000_0013 + 32'(i);
        wr_len[i]  = 2'd0; wr_uop[i] = (i < 6) ? 2'd1 : 2'd0; // 仅 6 条有效（契约）
        wr_ftq[i]  = 3'd1; wr_pred[i] = 6'd0;
      end
      rd_ready = 1'b0; rd_cnt_i = 4'd6;
      #0.1;
      check(rd_valid == 6'b11_1111, "T14c: group is presented in the write cycle");
      @(negedge clk);
      wr_valid = 1'b0; wr_cnt = 4'd0;
      check(entries == 7'd6, "T14c: nothing consumed => 6 enqueued");
      check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 6), "T14c: all 6 hold credit");
      rd_ready = 1'b1;
      #0.1;
      check(rd_pc[0] == 39'h7000 && rd_pc[5] == 39'h7014,
            "T14c: normal read shows the same group");
      @(negedge clk);
      rd_ready = 1'b0;
      check(entries == 7'd0, "T14c: group still popped exactly once");

      // T14d：flush 与写同拍 ⇒ 无直通、无残留
      flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
      wr_valid = 1'b1; wr_cnt = 4'd4; rd_ready = 1'b1; rd_cnt_i = 4'd4;
      flush_all = 1'b1;
      #0.1;
      check(rd_valid == 6'd0, "T14d: flush in the write cycle disables bypass");
      @(negedge clk);
      flush_all = 1'b0; wr_valid = 1'b0; wr_cnt = 4'd0; rd_ready = 1'b0; rd_cnt_i = 4'd6;
      check(entries == 7'd0 && credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT),
            "T14d: flush wins, no entry, no credit leak");
    end else begin
      $display("T14 skipped (IBUF_BYPASS=0)");
    end

    // T15（写口暂存级 / 方向 B）：跨"未落阵列窗口"边界的弹出 + 待落期间再写
    //   写口在 t 拍被接受后先落暂存级，阵列/侧带下一拍才更新；读口对"尚未落阵列"
    //   的那一段直接从暂存级呈现。本用例专测两件事：
    //     ① 待落组还在暂存级时又接受新写束（两束不互相踩、地址不重叠）；
    //     ② 一次弹出跨过"阵列段 / 暂存段"边界（lane 序必须严格按程序序、无重复）。
    //   t0: 写 A(6)、不收          ⇒ 6 条入队（A 在暂存级）
    //   t1: 再写 B(6) + 收 4       ⇒ 弹掉 A 的前 4（暂存呈现），B 进暂存
    //   t2: avail=2（A 余 2 已落阵列），lane0-1 来自阵列、lane2-5 来自暂存 B
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);
    wr_valid = 1'b1; wr_cnt = 4'd6;
    for (int i = 0; i < IBUF_WR_PORTS; i++) begin
      wr_pc[i]   = 39'h8000 + VA_W'(i * 4);
      wr_inst[i] = 32'h0000_0013 + 32'(i);
      wr_len[i]  = 2'd0; wr_uop[i] = (i < 6) ? 2'd1 : 2'd0;  // 高 lane 契约清零
      wr_ftq[i]  = 3'd1; wr_pred[i] = 6'd0;
    end
    rd_ready = 1'b0; rd_cnt_i = 4'd6;
    @(negedge clk);
    wr_valid = 1'b0; wr_cnt = 4'd0;
    check(entries == 7'd6, "T15: group A enqueued (pending in staging)");

    // t1: 待落组未落阵列时接受新写束 B，并只收 4 条
    wr_valid = 1'b1; wr_cnt = 4'd6;
    for (int i = 0; i < IBUF_WR_PORTS; i++) begin
      wr_pc[i]   = 39'h9000 + VA_W'(i * 4);
      wr_inst[i] = 32'h0000_0013 + 32'd100 + 32'(i);
      wr_len[i]  = 2'd0; wr_uop[i] = (i < 6) ? 2'd1 : 2'd0;
      wr_ftq[i]  = 3'd1; wr_pred[i] = 6'd0;
    end
    rd_ready = 1'b1; rd_cnt_i = 4'd4;
    #0.1;
    check(rd_valid[0] === 1'b1 && rd_pc[0] == 39'h8000 && rd_pc[3] == 39'h800C,
          "T15: t1 presents staged A in program order");
    @(negedge clk);
    wr_valid = 1'b0; wr_cnt = 4'd0;
    check(entries == 7'd8, "T15: 2 A-leftover + 6 B = 8 entries");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 8), "T15: credit = 8 uops");

    // t2: 边界弹出（avail = 2）
    #0.1;
    check(rd_valid == 6'b11_1111, "T15: 6 lanes presented across the staging boundary");
    check(rd_pc[0] == 39'h8010 && rd_pc[1] == 39'h8014,
          "T15: lanes 0-1 = landed A leftovers (array leg)");
    check(rd_pc[2] == 39'h9000 && rd_pc[3] == 39'h9004 &&
          rd_pc[4] == 39'h9008 && rd_pc[5] == 39'h900C,
          "T15: lanes 2-5 = staged B lanes 0-3 (no reorder / no dup)");
    check(rd_inst[2] == 32'h0000_0013 + 32'd100, "T15: staged B lane 0 data intact");
    rd_cnt_i = 4'd6;
    @(negedge clk);
    check(entries == 7'd2, "T15: one pop of 6 crosses the boundary");
    check(credit == IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 2), "T15: credit 2 left");
    rd_ready = 1'b0; rd_cnt_i = 4'd6;
    #0.1;
    check(rd_pc[0] == 39'h9010 && rd_valid[0] === 1'b1 && rd_valid[1] === 1'b1 &&
          rd_valid[2] === 1'b0,
          "T15: B tail (2) landed in the array and reads from there");
    @(negedge clk);
    flush_all = 1'b1; @(negedge clk); flush_all = 1'b0; @(negedge clk);

    @(negedge clk);
    $display("TB ibuf: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_ibuf failed");
    $finish;
  end

  initial begin
    #20000;
    $fatal(1, "tb_ibuf timeout");
  end
endmodule
