// tb_lq.sv — LQ replay-wait 登记与 fill_done 事件窗口（I-26b）
//
// 背景：L1D 的 `fill_done` 是"等待者可能晚一拍登记"的事件。L1D 在 B 级判
// alloc/mshr_full、C 级才回 miss 响应，LSU 在响应拍（M1）才把 waiting 写进 LQ。
// 若 fill 恰在 B 级完成，脉冲比登记早一拍 → 等待标志永远等不到事件（实测两个
// load 卡死在 LQ，MSHR 已空且再无 fill）。openpif_l1d 因此把事件拉成 2 拍窗口
// （脉冲 + 寄存延展）。
//
// 本 TB 在 LQ 端口上验证该契约：
//   T1 与脉冲同拍登记的等待者被同一事件清掉；
//   T2 晚一拍（延展拍）登记的等待者也必须被同一事件清掉（修复前会永久悬挂）；
//   T3 窗口结束之后登记的等待者必须保持等待，直到下一次 fill_done；
//   T4 两个等待者各自只被唤醒一次：重发请求按 seq 逐个弹出，完成后 DUT 不再
//      重复请求，LQ 计数归零。
`timescale 1ns/1ps
module tb_lq;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0, fail_cnt = 0;
  task automatic check(input bit cond, input string nm);
    pass_cnt++;
    if (!cond) begin fail_cnt++; $display("FAIL %s", nm); end
  endtask

  logic [1:0]                  alloc_valid, alloc_ready;
  logic [1:0][ROB_W-1:0]       alloc_rob_tag;
  logic [1:0][SEQ_W-1:0]       alloc_seq;
  logic [1:0][VA_W-1:0]        alloc_pc, alloc_va;
  logic [1:0][PA_W-1:0]        alloc_pa;
  logic [1:0][1:0]             alloc_size;
  logic [1:0]                  alloc_uns, alloc_nc, alloc_mmio, alloc_lr, alloc_fp;
  logic [1:0][PREG_W-1:0]      alloc_dst_preg;
  logic [1:0][LQ_W-1:0]        alloc_idx;
  logic [1:0]                  comp_valid;
  logic [1:0][LQ_W-1:0]        comp_idx;
  logic                        cmt_valid;
  logic [ROB_W-1:0]            cmt_rob_tag;
  logic [1:0]                  rpl_set_valid;
  logic [1:0][LQ_W-1:0]        rpl_set_idx;
  logic [1:0]                  rpl_set_wait_mshr;
  logic [1:0][3:0]             rpl_set_wait_id;
  logic [1:0][SQ_W-1:0]        rpl_set_wait_sq;
  logic [1:0]                  rpl_set_nowait = '0;
  logic                        st_ack_valid;
  logic [SQ_W-1:0]             st_ack_idx;
  logic                        fill_done_valid;
  logic [3:0]                  fill_done_id;
  logic                        rpl_disp_valid;
  logic [LQ_W-1:0]             rpl_disp_idx;
  logic                        rpl_req_valid;
  logic [LQ_W-1:0]             rpl_req_idx;
  logic                        blk_o;
  lsu_lq_entry_t               rd_entry;
  logic                        rd_is_lr, rd_is_fp;
  logic [PREG_W-1:0]           rd_dst_preg;
  logic                        flush_valid;
  logic [ROB_W-1:0]            flush_tag;
  logic                        all_done;
  logic [LQ_W:0]               count, free_count;
  logic [LQ_ENTRIES-1:0]       free_vec;

  openpif_lq dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .alloc_valid_i (alloc_valid), .alloc_ready_o (alloc_ready),
      .alloc_rob_tag_i (alloc_rob_tag), .alloc_seq_i (alloc_seq),
      .alloc_pc_i (alloc_pc), .alloc_va_i (alloc_va), .alloc_pa_i (alloc_pa),
      .alloc_size_i (alloc_size), .alloc_uns_i (alloc_uns),
      .alloc_nc_i (alloc_nc), .alloc_mmio_i (alloc_mmio),
      .alloc_lr_i (alloc_lr), .alloc_fp_i (alloc_fp),
      .alloc_dst_preg_i (alloc_dst_preg), .alloc_idx_i (alloc_idx),
      .comp_valid_i (comp_valid), .comp_idx_i (comp_idx),
      .cmt_valid_i (cmt_valid), .cmt_rob_tag_i (cmt_rob_tag),
      .rpl_set_valid_i (rpl_set_valid), .rpl_set_idx_i (rpl_set_idx),
      .rpl_set_wait_mshr_i (rpl_set_wait_mshr),
      .rpl_set_wait_id_i (rpl_set_wait_id),
      .rpl_set_wait_sq_i (rpl_set_wait_sq),
      .rpl_set_nowait_i  (rpl_set_nowait),
      .st_ack_valid_i (st_ack_valid), .st_ack_idx_i (st_ack_idx),
      .fill_done_valid_i (fill_done_valid), .fill_done_id_i (fill_done_id),
      .rpl_disp_valid_i (rpl_disp_valid), .rpl_disp_idx_i (rpl_disp_idx),
      .rpl_req_valid_o (rpl_req_valid), .rpl_req_idx_o (rpl_req_idx),
      .blk_o (blk_o),
      .rd_entry_o (rd_entry),
      .rd_is_lr_o (rd_is_lr), .rd_is_fp_o (rd_is_fp),
      .rd_dst_preg_o (rd_dst_preg),
      .flush_valid_i (flush_valid), .flush_tag_i (flush_tag),
      .all_done_o (all_done), .count_o (count),
      .free_count_o (free_count), .free_vec_o (free_vec),
      .own_chk_valid_i (3'b000), .own_chk_idx_i ('0), .own_chk_tag_i ('0)
  );

  task automatic idle();
    alloc_valid = '0; alloc_rob_tag = '0; alloc_seq = '0; alloc_pc = '0;
    alloc_va = '0; alloc_pa = '0; alloc_size = '0; alloc_uns = '0;
    alloc_nc = '0; alloc_mmio = '0; alloc_lr = '0; alloc_fp = '0;
    alloc_dst_preg = '0; alloc_idx = '0;
    comp_valid = '0; comp_idx = '0; cmt_valid = '0; cmt_rob_tag = '0;
    rpl_set_valid = '0; rpl_set_idx = '0; rpl_set_wait_mshr = '0;
    rpl_set_wait_id = '0; rpl_set_wait_sq = '0; rpl_set_nowait = '0;
    st_ack_valid = '0; st_ack_idx = '0;
    fill_done_valid = '0; fill_done_id = '0;
    rpl_disp_valid = '0; rpl_disp_idx = '0;
    flush_valid = '0; flush_tag = '0;
    @(negedge clk);
  endtask

  // 单拍分配：两个 lane（idx/tag/seq 由调用者给全）
  task automatic alloc2(input logic [LQ_W-1:0] i0, input logic [LQ_W-1:0] i1,
                        input logic [ROB_W-1:0] t0, input logic [ROB_W-1:0] t1,
                        input logic [SEQ_W-1:0] s0, input logic [SEQ_W-1:0] s1);
    @(negedge clk);
    alloc_valid   = 2'b11;
    alloc_idx     = {i1, i0};
    alloc_rob_tag = {t1, t0};
    alloc_seq     = {s1, s0};
    alloc_pa      = {PA_W'(40'h0000_1000) + PA_W'(i1), PA_W'(40'h0000_1000) + PA_W'(i0)};
    alloc_size    = 2'b00;
    alloc_uns     = 2'b00; alloc_nc = 2'b00; alloc_mmio = 2'b00;
    alloc_lr      = 2'b00; alloc_fp = 2'b00;
    alloc_dst_preg = {PREG_W'(9'(i1 + 40)), PREG_W'(9'(i0 + 40))};
    @(negedge clk);
    alloc_valid = '0;
    #0.1;
  endtask

  task automatic complete1(input logic [LQ_W-1:0] i);
    @(negedge clk);
    comp_valid = 2'b01; comp_idx = {LQ_W'(0), i};
    @(negedge clk);
    comp_valid = '0;
    #0.1;
  endtask

  task automatic commit1(input logic [ROB_W-1:0] tag);
    @(negedge clk);
    cmt_valid = 1'b1; cmt_rob_tag = tag;
    @(negedge clk);
    cmt_valid = 1'b0;
    #0.1;
  endtask

  initial begin
    idle();
    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk); #0.1;
    check(count == '0 && free_count == (LQ_W+1)'(LQ_ENTRIES), "LQ empty at reset");

    // ---- T1/T2：同拍登记 + 晚一拍登记都必须被同一事件（2 拍窗口）唤醒 ----
    alloc2(LQ_W'(0), LQ_W'(1), 8'd10, 8'd11, 16'd100, 16'd101);
    check(count == (LQ_W+1)'(2), "two entries allocated");
    check(dut.rpp_q[0] == 1'b0 && dut.rpw_q[0] == 1'b0, "entry0 idle after alloc");

    // 事件窗口第 1 拍：脉冲；同时登记 entry0 等 fill
    @(negedge clk);
    fill_done_valid   = 1'b1;
    rpl_set_valid     = 2'b01;
    rpl_set_idx       = {LQ_W'(0), LQ_W'(0)};
    rpl_set_wait_mshr = 2'b01;
    rpl_set_wait_id   = 2'b00;
    rpl_set_wait_sq   = '0;
    @(negedge clk);
    // 事件窗口第 2 拍（延展）：登记 entry1 等同一个 fill
    fill_done_valid   = 1'b1;
    rpl_set_valid     = 2'b10;
    rpl_set_idx       = {LQ_W'(1), LQ_W'(0)};
    rpl_set_wait_mshr = 2'b10;
    rpl_set_wait_id   = '0;
    @(negedge clk);
    fill_done_valid = 1'b0;
    rpl_set_valid   = '0;
    #0.1;   // A+2：窗口结束

    check(dut.rpp_q[0] == 1'b1 && dut.rpw_q[0] == 1'b0,
          "T1 waiter registered on the pulse cycle is released");
    check(dut.rpp_q[1] == 1'b1 && dut.rpw_q[1] == 1'b0,
          "T2 waiter registered on the stretch cycle is released (pre-fix hangs)");
    check(rpl_req_valid == 1'b1 && rpl_req_idx == LQ_W'(0),
          "oldest waiting entry requests replay first");
    // RDLAT=1 读流水：请求拍上的 `rd_entry_o` 必须是**该索引**的正式 payload
    // （分配写 → 次拍读；若流水错位会读到上一拍选择的项）。
    check(rd_entry.valid == 1'b1 && rd_entry.rob_tag == 8'd10 &&
          rd_entry.pa == PA_W'(40'h1000) && rd_entry.seq == 16'd100 &&
          rd_entry.replay_pend == 1'b1 && rd_entry.waiting == 1'b0,
          "replay detail read returns the payload of the requested index (idx 0)");

    // ---- T4：逐个重发，每个项只被请求一次；完成后不再重复请求 ----------
    @(negedge clk);
    rpl_disp_valid = 1'b1; rpl_disp_idx = LQ_W'(0);
    @(negedge clk);
    rpl_disp_valid = 1'b0;
    #0.1;
    check(rpl_req_valid == 1'b1 && rpl_req_idx == LQ_W'(1),
          "second entry becomes the replay request after the first dispatch");
    check(rd_entry.valid == 1'b1 && rd_entry.rob_tag == 8'd11 &&
          rd_entry.pa == PA_W'(40'h1001) && rd_entry.seq == 16'd101,
          "replay detail read follows the registered request index (idx 1)");
    @(negedge clk);
    rpl_disp_valid = 1'b1; rpl_disp_idx = LQ_W'(1);
    @(negedge clk);
    rpl_disp_valid = 1'b0;
    #0.1;
    check(rpl_req_valid == 1'b0, "no replay requested once both are dispatched");
    check(dut.rpp_q[0] == 1'b0 && dut.rpp_q[1] == 1'b0,
          "replay_pend cleared after dispatch (single wake per event)");

    // ---- T-nowait（I-15）：等待目标已消失 ⇒ 只置 replay_pend、不置 waiting，
    //   下一拍立刻可重发（否则会永远等一个不会再来的 wb_ack 事件）。
    alloc2(LQ_W'(4), LQ_W'(5), 8'd14, 8'd15, 16'd204, 16'd205);
    @(negedge clk);
    rpl_set_valid     = 2'b01;
    rpl_set_idx       = {LQ_W'(0), LQ_W'(4)};
    rpl_set_wait_mshr = 2'b00;          // 等 store
    rpl_set_wait_sq   = {SQ_W'(0), SQ_W'(7)};
    rpl_set_nowait    = 2'b01;          // 目标 SQ 项已被 wb_ack 释放
    @(negedge clk);
    rpl_set_valid  = '0;
    rpl_set_nowait = '0;
    #0.1;
    check(dut.rpp_q[4] == 1'b1 && dut.rpw_q[4] == 1'b0,
          "vanished wait target registers replay_pend without waiting");
    // RDLAT=1：选择在 R 拍、请求/细节在 R+1 拍（读流水），故比旧时序晚 1 拍可见。
    @(negedge clk);
    #0.1;
    check(rpl_req_valid == 1'b1 && rpl_req_idx == LQ_W'(4),
          "such an entry is re-selected for replay one read-pipe cycle later");
    check(rd_entry.rob_tag == 8'd14 && rd_entry.pa == PA_W'(40'h1004) &&
          rd_entry.seq == 16'd204 && rd_entry.waiting == 1'b0,
          "detail read of the no-wait entry matches its allocation payload");
    @(negedge clk);
    rpl_disp_valid = 1'b1; rpl_disp_idx = LQ_W'(4);
    @(negedge clk);
    rpl_disp_valid = 1'b0;
    #0.1;
    check(dut.rpp_q[4] == 1'b0, "re-dispatched once");
    complete1(LQ_W'(4));
    complete1(LQ_W'(5));
    commit1(8'd14);
    commit1(8'd15);
    repeat (2) @(negedge clk);

    complete1(LQ_W'(0));
    complete1(LQ_W'(1));
    commit1(8'd10);
    commit1(8'd11);
    repeat (2) @(negedge clk);
    check(count == '0 && free_count == (LQ_W+1)'(LQ_ENTRIES),
          "both entries complete and release exactly once");

    // ---- T3：窗口结束之后登记的等待者必须保持等待，直到下一次事件 -------
    alloc2(LQ_W'(2), LQ_W'(3), 8'd12, 8'd13, 16'd200, 16'd201);
    @(negedge clk);
    rpl_set_valid     = 2'b01;
    rpl_set_idx       = {LQ_W'(0), LQ_W'(2)};
    rpl_set_wait_mshr = 2'b01;
    rpl_set_wait_id   = '0;
    rpl_set_wait_sq   = '0;
    @(negedge clk);
    rpl_set_valid = '0;
    #0.1;
    check(dut.rpp_q[2] == 1'b1 && dut.rpw_q[2] == 1'b1,
          "T3 waiter registered after the window stays waiting");
    repeat (2) @(negedge clk);
    #0.1;
    check(rpl_req_valid == 1'b0, "T3 stale window does not release the late waiter");

    // 下一次 fill 事件把它唤醒（新事件 = 新的 2 拍窗口）
    @(negedge clk);
    fill_done_valid = 1'b1;
    @(negedge clk);
    fill_done_valid = 1'b1;
    @(negedge clk);
    fill_done_valid = 1'b0;
    #0.1;
    check(dut.rpw_q[2] == 1'b0, "T3 next fill event releases the late waiter");
    // RDLAT=1：唤醒发生在上一拍，重发请求再经 1 拍读流水才出现在端口上。
    @(negedge clk);
    #0.1;
    check(rpl_req_valid == 1'b1 && rpl_req_idx == LQ_W'(2),
          "T3 released waiter is requested after the read-pipe cycle");
    check(rd_entry.rob_tag == 8'd12 && rd_entry.pa == PA_W'(40'h1002) &&
          rd_entry.seq == 16'd200 && rd_entry.waiting == 1'b0,
          "detail read of the late waiter matches its allocation payload");

    // ---- T5：方案 2 flush 拍保守信用（忽略 fl_n；下一拍 count_q 精确恢复）--
    // 当前 entries 2/3（tag12/13）有效；flush tag10 清两项。
    check(count == (LQ_W+1)'(2), "T5 precondition two valid entries");
    @(negedge clk);
    flush_valid = 1'b1; flush_tag = 8'd10;
    #0.1;
    check(free_vec == {LQ_ENTRIES{1'b1}}, "T5 flush-cycle free_vec_o is exact");
    check(count == (LQ_W+1)'(2), "T5 flush-cycle count_o conservative (ignores fl_n)");
    check(free_count == (LQ_W+1)'(LQ_ENTRIES - 2),
          "T5 flush-cycle free_count_o conservative (ignores fl_n)");
    @(posedge clk); #0.1;
    check(count == '0 && free_count == (LQ_W+1)'(LQ_ENTRIES),
          "T5 next-cycle count_q recovers exact after flush");
    @(negedge clk);
    flush_valid = 1'b0; flush_tag = '0;
    #0.1;

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  initial begin
    #20000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt + 1);
    $finish;
  end

endmodule
