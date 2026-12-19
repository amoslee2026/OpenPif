// tb_f1_pred.sv — F1 预测仲裁 + pc_gen + fetch_pipe 定向单元 TB（I-17 回归）
//
// 三条契约（全部来自 I-17 的幻影预测循环）：
//   A. 分支 PC 由 `openpif_f1_pred_sel` 从「行基址 + 16*块号 + 2*off」还原
//      （off 是块内半字号 ⇒ RVC 2 B 粒度），并被 fetch_pipe 用作组内截断点：
//      分支指令是本组最后一条，之前的指令一条都不能跳过。
//   B. 陈旧预测（分支 PC 早于 F1 PC）一律按"无预测"处理：改道目标落在 64 B 行
//      中部时，uBTB 仍会命中行首块（一行共享 pc[11:6] 索引、pc[38:12] 标签），
//      旧实现把行基址当分支 PC ⇒ 改道回同一目标 + 在组首截断，形成
//      "1 条指令/数拍"的幻影循环。
//   C. 同一行里陈旧块与前方块并存时取编号最小的**合格**块（陈旧块既不遮蔽
//      前方块也不抢先）。
//
// uBTB 用 TB 内的组合模型代替：按**对齐的 64 B 行基址**索引（与 core_top 修复
// 后的接线一致），每行给出块内 taken 位的 {off, target}。
//
// L1I/I-TLB stub 与 tb_fetch_align 同款：tag/data 宏由 `l1i_fill_*` 预装，
// ITLB 恒命中（pa = va）。`advance` 直接接 fetch_pipe 的 `f1_ready`（与
// fetch_top 的 `f1_can_accept` 一致），组被接收前 PC 保持、预测保持不变。
//
// 运行：见 verification/tb/unit/frontend/run.sh（Verilator --binary --timing，确定性）
`timescale 1ns/1ps

module tb_f1_pred;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;
  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  localparam logic [VA_W-1:0] RV = RESET_VEC[VA_W-1:0];
  localparam logic [VA_W-1:0] L0 = RV;            // 复位取指行
  localparam logic [VA_W-1:0] L1 = RV + 39'h40;   // 顺序后继行
  localparam logic [VA_W-1:0] L2 = RV + 39'h80;   // 陈旧块 + 前方块并存的行
  localparam logic [VA_W-1:0] LT = 39'h8000_1000; // 最终改道目标行

  // =========================================================================
  // DUT 1：F1 预测仲裁（输入来自下面的 uBTB 模型）
  // =========================================================================
  logic                f1_valid;
  logic [VA_W-1:0]     f1_pc;
  logic [2:0]          f1_ftq_id;
  logic [2:0]          f1_way_pred;
  logic                f1_loop_hit;
  logic [6:0]          f1_bytes_valid;
  logic                f1_branch_taken;
  logic [VA_W-1:0]     f1_branch_pc;
  logic                f1_hold;
  logic                f1_redirect;
  logic                f1_ready;

  logic [3:0]           bpu_taken;
  logic [3:0][2:0]      bpu_off;
  logic [3:0][VA_W-1:0] bpu_target;
  logic [3:0]           bpu_rvc;      // 块 0 = RVC，其余 = 4 B（I-201 长度透传）

  logic                pred_valid;
  logic                pred_taken;
  logic [VA_W-1:0]     pred_pc;
  logic [VA_W-1:0]     pred_target;
  logic [1:0]          pred_blk;
  logic                pred_rvc;

  // uBTB 模型：按对齐行基址索引（core_top 的 `bpu_f1_line_pc`）
  //   L0 块0：分支 L0+0x0e → L0+0x1c   （合法改道到行中部）
  //   L1 块2：分支 L1+0x2e → L2+0x1c   （12 条上限之后仍要截断）
  //   L2 块0：分支 L2+0x0e → L2+0x1c   （陈旧项：到 L2+0x1c 时已走过）
  //   L2 块2：分支 L2+0x2e → LT        （前方项：必须胜出）
  always_comb begin
    bpu_taken  = '0;
    bpu_off    = '0;
    bpu_target = '0;
    bpu_rvc    = 4'b0001;      // 只让块 0 的分支是 RVC（透传检查用）
    case ({f1_pc[VA_W-1:6], 6'b0})
      L0: begin
        bpu_taken[0]  = 1'b1;
        bpu_off[0]    = 3'd7;
        bpu_target[0] = L0 + 39'h1c;
      end
      L1: begin
        bpu_taken[2]  = 1'b1;
        bpu_off[2]    = 3'd7;
        bpu_target[2] = L2 + 39'h1c;
      end
      L2: begin
        bpu_taken[0]  = 1'b1;
        bpu_off[0]    = 3'd7;
        bpu_target[0] = L2 + 39'h1c;
        bpu_taken[2]  = 1'b1;
        bpu_off[2]    = 3'd7;
        bpu_target[2] = LT;
      end
      default: ;
    endcase
  end

  openpif_f1_pred_sel u_sel (
      .clk_i        (clk),
      .f1_valid_i   (f1_valid & ~f1_hold),
      .f1_pc_i      (f1_pc),
      .taken_i      (bpu_taken),
      .off_i        (bpu_off),
      .target_i     (bpu_target),
      .rvc_i        (bpu_rvc),
      .pred_valid_o (pred_valid),
      .pred_taken_o (pred_taken),
      .pred_pc_o    (pred_pc),
      .pred_target_o(pred_target),
      .pred_blk_o   (pred_blk),
      .pred_rvc_o   (pred_rvc)
  );

  // =========================================================================
  // DUT 2：pc_gen
  // =========================================================================
  logic                fe_redirect_valid = 1'b0;
  logic [VA_W-1:0]     fe_redirect_pc = '0;
  logic [2:0]          fe_redirect_way = '0;
  logic                trap_redirect_valid = 1'b0;
  logic [VA_W-1:0]     trap_redirect_pc = '0;
  logic                fe_fence_i_flush = 1'b0;
  logic                loop_hit = 1'b0;
  logic [VA_W-1:0]     loop_next_pc = '0;
  logic [2:0]          ftq_alloc_id;
  logic                ftq_alloc_ready = 1'b1;
  logic                ftq_alloc_valid;
  logic [2:0]          ftq_tail = 3'd0;

  assign ftq_alloc_id = ftq_tail;
  always_ff @(posedge clk) begin
    if (!rst_n) ftq_tail <= 3'd0;
    else if (ftq_alloc_valid && ftq_alloc_ready) ftq_tail <= ftq_tail + 3'd1;
  end

  openpif_pc_gen u_pc_gen (
      .clk_i                (clk),
      .rst_n_i              (rst_n),
      .boot_pc_i            (RESET_VEC[VA_W-1:0]),
      .fe_redirect_valid_i  (fe_redirect_valid),
      .fe_redirect_pc_i     (fe_redirect_pc),
      .fe_redirect_way_i    (fe_redirect_way),
      .trap_redirect_valid_i(trap_redirect_valid),
      .trap_redirect_pc_i   (trap_redirect_pc),
      .fe_fence_i_flush_i   (fe_fence_i_flush),
      .loop_hit_i           (loop_hit),
      .loop_next_pc_i       (loop_next_pc),
      .bpu_pred_valid_i     (pred_valid),
      .bpu_pred_taken_i     (pred_taken),
      .bpu_pred_pc_i        (pred_pc),
      .bpu_pred_target_i    (pred_target),
      .bpu_pred_rvc_i       (pred_rvc),
      .bpu_pred_way_i       (3'd0),
      .advance_i            (f1_ready),      // = fetch_top 的 f1_can_accept
      .ftq_alloc_id_i       (ftq_alloc_id),
      .ftq_alloc_ready_i    (ftq_alloc_ready),
      .ftq_alloc_valid_o    (ftq_alloc_valid),
      .f1_valid_o           (f1_valid),
      .f1_pc_o              (f1_pc),
      .f1_ftq_id_o          (f1_ftq_id),
      .f1_way_pred_o        (f1_way_pred),
      .f1_loop_hit_o        (f1_loop_hit),
      .f1_bytes_valid_o     (f1_bytes_valid),
      .f1_branch_taken_o    (f1_branch_taken),
      .f1_branch_pc_o       (f1_branch_pc),
      .f1_hold_o            (f1_hold),
      .f1_redirect_o        (f1_redirect)
  );

  // =========================================================================
  // DUT 3：fetch_pipe（L1I / ITLB stub）
  // =========================================================================
  logic itlb_req_valid;
  logic [VA_W-1:0] itlb_req_va;
  logic itlb_resp_valid;
  logic [PPN_W-1:0] itlb_ppn;
  logic [2:0] itlb_perm;
  logic [1:0] itlb_fault;
  logic [5:0] itlb_attr;

  logic l1i_req_valid;
  logic [PA_W-1:0] l1i_req_pa;
  logic l1i_req_ready = 1'b1;

  logic fill_tag_we = 1'b0;
  logic [9:0] fill_tag_addr = '0;
  logic [27:0] fill_tag_data = '0;
  logic fill_data_we = 1'b0;
  logic [9:0] fill_data_addr = '0;
  logic [511:0] fill_data = '0;
  logic [63:0] fill_strb = '0;

  logic ibuf_wr_valid;
  logic [3:0] ibuf_wr_cnt;
  logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_pc;
  logic [FETCH_INST-1:0][31:0]     ibuf_wr_inst;
  logic [FETCH_INST-1:0][1:0]      ibuf_wr_len;
  logic [FETCH_INST-1:0][1:0]      ibuf_wr_uop;
  logic [FETCH_INST-1:0][2:0]      ibuf_wr_ftq;
  logic [FETCH_INST-1:0][5:0]      ibuf_wr_pred;
  logic [FETCH_INST-1:0]           ibuf_wr_exc;
  logic [FETCH_INST-1:0][4:0]      ibuf_wr_cause;
  logic ibuf_wr_ready = 1'b1;

  fetch_pkt_t fetch_pkt;
  logic fe_exc_valid;
  logic [4:0] fe_exc_cause;
  logic [VA_W-1:0] fe_exc_tval, fe_exc_pc;
  logic stall;
  logic [3:0] stall_code;
  logic way_replay, itlb_miss, icache_miss, rvc_stitch, page_cross;
  logic fe_cer_valid;
  logic [1:0] fe_cer_type;
  logic [2:0] fe_cer_way;
  logic [6:0] fe_cer_index;
  logic [3:0] pmu_f2id;

  openpif_fetch_pipe u_pipe (
      .clk_i (clk), .rst_n_i (rst_n),
      .f1_valid_i (f1_valid & ~f1_hold & ~f1_loop_hit),
      .f1_pc_i (f1_pc), .f1_ftq_id_i (f1_ftq_id),
      .f1_way_pred_i (f1_way_pred), .f1_loop_hit_i (f1_loop_hit),
      .f1_bytes_valid_i (f1_bytes_valid), .f1_branch_taken_i (f1_branch_taken),
      .f1_branch_pc_i (f1_branch_pc),
      .itlb_req_valid_o (itlb_req_valid), .itlb_req_va_o (itlb_req_va),
      .itlb_req_ready_i (1'b1), .itlb_resp_valid_i (itlb_resp_valid),
      .itlb_resp_ppn_i (itlb_ppn), .itlb_resp_perm_i (itlb_perm),
      .itlb_resp_fault_i (itlb_fault), .itlb_resp_attr_i (itlb_attr),
      .pmp_if_deny_i (1'b0),
      .l1i_req_valid_o (l1i_req_valid), .l1i_req_pa_o (l1i_req_pa),
      .l1i_req_ready_i (l1i_req_ready),
      .l1i_fill_tag_we_i (fill_tag_we), .l1i_fill_tag_addr_i (fill_tag_addr),
      .l1i_fill_tag_data_i (fill_tag_data),
      .l1i_fill_data_we_i (fill_data_we), .l1i_fill_data_addr_i (fill_data_addr),
      .l1i_fill_data_i (fill_data), .l1i_fill_data_strb_i (fill_strb),
      .ibuf_wr_valid_o (ibuf_wr_valid), .ibuf_wr_cnt_o (ibuf_wr_cnt),
      .ibuf_wr_pc_o (ibuf_wr_pc), .ibuf_wr_inst_o (ibuf_wr_inst),
      .ibuf_wr_len_o (ibuf_wr_len), .ibuf_wr_uop_cnt_o (ibuf_wr_uop),
      .ibuf_wr_ftq_id_o (ibuf_wr_ftq), .ibuf_wr_pred_o (ibuf_wr_pred),
      .ibuf_wr_exc_valid_o (ibuf_wr_exc), .ibuf_wr_exc_cause_o (ibuf_wr_cause),
      .ibuf_wr_ready_i (ibuf_wr_ready),
      .ibuf_room_any_i     (1'b0),   // 单测：等价原端口默认值（不开直写，逐拍时序不变）
      .loop_armed_i        (1'b0),   // 单测：不例化 loopbuf
      .fetch_pkt_o (fetch_pkt),
      .fe_exc_valid_o (fe_exc_valid), .fe_exc_cause_o (fe_exc_cause),
      .fe_exc_tval_o (fe_exc_tval), .fe_exc_pc_o (fe_exc_pc),
      .flush_i (fe_redirect_valid | trap_redirect_valid | fe_fence_i_flush),
      .f1_ready_o (f1_ready), .stall_o (stall),
      .stall_code_o (stall_code), .way_replay_o (way_replay),
      .itlb_miss_o (itlb_miss), .icache_miss_o (icache_miss),
      .rvc_stitch_o (rvc_stitch), .page_cross_o (page_cross),
      .fe_cer_valid_o (fe_cer_valid), .fe_cer_type_o (fe_cer_type),
      .fe_cer_way_o (fe_cer_way), .fe_cer_index_o (fe_cer_index),
      .pmu_f2id_o (pmu_f2id)
  );

  // ---- I-TLB stub：恒命中、pa = va ----
  assign itlb_resp_valid = itlb_req_valid;
  assign itlb_ppn   = PA_W'(itlb_req_va[PA_W-1:12]);
  assign itlb_perm  = 3'b100;
  assign itlb_fault = 2'd0;
  assign itlb_attr  = 6'd0;

  // ---- ibuf 写集合观察 ----
  localparam int MAXREC = 256;
  logic [VA_W-1:0] rec_pc [MAXREC];
  int rec_n = 0;

  always_ff @(posedge clk) begin
    if (rst_n && ibuf_wr_valid && ibuf_wr_ready) begin
      for (int i = 0; i < FETCH_INST; i++) begin
        if (i < int'(ibuf_wr_cnt)) rec_pc[rec_n + i] <= ibuf_wr_pc[i];
      end
      rec_n <= rec_n + int'(ibuf_wr_cnt);
    end
  end

  // ---- 预装一行（64 B）到 set = pc[12:6], way 0 ----
  task automatic preload_line(input [VA_W-1:0] pc, input [511:0] data);
    logic [6:0] set;
    logic [L1I_TAG_W-1:0] tag;
    set = pc[12:6];
    tag = pc[PA_W-1:BLK_W+L1I_IDX_W];
    fill_tag_we   = 1'b1;
    fill_tag_addr = {3'd0, set};
    fill_tag_data = {tag, 1'b1};
    fill_data_we   = 1'b1;
    fill_data_addr = {3'd0, set};
    fill_data      = data;
    fill_strb      = '1;
    @(negedge clk);
    fill_tag_we = 1'b0;
    fill_data_we = 1'b0;
    @(negedge clk);
  endtask

  // 复位到「第一个 F1 周期」：返回时 rst_n 刚释放、PC 还是复位向量，本拍就是
  // 第一组取指（下一次 posedge 才推进），因此调用方可以立刻检查这一组的预测。
  task automatic do_reset();
    rst_n = 1'b0;
    fe_redirect_valid = 1'b0; trap_redirect_valid = 1'b0;
    fe_fence_i_flush = 1'b0;  loop_hit = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    // PC 复位改为「异步清常量 + 释放后首个时钟沿同步装载复位向量」（FDCPE 修复），
    // 多等一拍到 PC 已装载、f1_valid 拉起的第一个 F1 周期再返回。
    @(negedge clk);
  endtask

  // 等 F1 PC 变成 want（背压期间 PC 保持不变，最多等 400 拍）
  task automatic wait_pc(input logic [VA_W-1:0] want);
    int n;
    n = 0;
    while ((f1_pc !== want) && (n < 400)) begin
      @(negedge clk);
      n++;
    end
  endtask

  initial begin
    logic [511:0] rvc_line;

    // 全 RVC（C.NOP ×32）行：每个偶数字节都是指令起点，便于逐条核对 PC。
    rvc_line = '0;
    for (int i = 0; i < 32; i++) rvc_line[i*16 +: 16] = 16'h0001;
    preload_line(L0, rvc_line);
    preload_line(L1, rvc_line);
    preload_line(L2, rvc_line);
    preload_line(LT, rvc_line);

    do_reset();

    // ---- A：组首块的前方分支 ⇒ 分支 PC 还原 + 组内截断 -------------------
    #0.1;
    check(f1_pc == L0, "A: first fetch group at the reset vector");
    check(pred_valid === 1'b1, "A: taken block produces a prediction");
    check(pred_pc == L0 + 39'h0e,
          "A: branch PC = line + 16*blk + 2*off (halfword granularity)");
    check(pred_target == L0 + 39'h1c, "A: target forwarded");
    check(pred_blk == 2'd0, "A: block index reported");
    check(pred_rvc === 1'b1, "A: RVC bit of the selected block forwarded");
    check(f1_branch_taken === 1'b1, "A: taken prediction redirects F1");

    // ---- B：改道目标落在行中部 ⇒ 同一条 uBTB 项变成陈旧预测 -------------
    wait_pc(L0 + 39'h1c);
    #0.1;
    check(f1_pc == L0 + 39'h1c, "B: predicted target lands mid-line");
    check(pred_valid === 1'b0,
          "B: prediction whose branch is behind the F1 PC is suppressed");
    check(f1_branch_taken === 1'b0, "B: no taken redirect for the stale prediction");

    // 顺序前进到下一 64 B 行（不是回到改道目标）
    wait_pc(L1);
    #0.1;
    check(f1_pc == L1, "B: PC advances to the next 64 B line (no self-loop)");
    check(pred_pc == L1 + 39'h2e, "B: prediction re-based on the new line");
    check(f1_branch_taken === 1'b1, "B: the ahead branch of the new line redirects");

    wait_pc(L2 + 39'h1c);
    #0.1;
    check(f1_pc == L2 + 39'h1c, "C: mid-line target of the ahead branch");
    check(pred_blk == 2'd2, "C: stale block 0 does not shadow block 2");
    check(pred_pc == L2 + 39'h2e, "C: branch PC of the non-stale block");
    check(pred_target == LT, "C: target of the non-stale block");
    check(pred_rvc === 1'b0, "C: RVC bit follows the selected block (blk 2 = 4 B)");
    check(f1_branch_taken === 1'b1, "C: the ahead block redirects F1");

    wait_pc(LT);
    #0.1;
    check(f1_pc == LT, "C: redirect to the ahead block's target");
    check(pred_valid === 1'b0, "C: no prediction for an untrained line");

    repeat (40) @(negedge clk);

    // ---- D：交付序列 —— 截断点精确、无跳条、无自环 ----------------------
    // G0 @L0      : 8 条（L0+0x00..0x0e，截断在分支）
    // G1 @L0+0x1c : 18 条（0x1c..0x3e，陈旧预测被抑制 ⇒ 整组交付）
    // G2 @L1      : 24 条（0x40..0x6e，越过 12 条上限后由组后半截断）
    // G3 @L2+0x1c : 10 条（0x9c..0xae，陈旧块 0 + 前方块 2）
    // G4 @LT      : 32 条（无预测）
    check(rec_n == 8 + 18 + 24 + 10 + 32,
          $sformatf("D: exactly 92 instructions delivered (got %0d)", rec_n));
    for (int i = 0; i < 8; i++)
      check(rec_pc[i] == L0 + 2*i,
            $sformatf("D: G0 instruction %0d delivered in order", i));
    check(rec_pc[8] == L0 + 39'h1c, "D: G0 truncated at the branch, next group = target");
    for (int i = 0; i < 18; i++)
      check(rec_pc[8 + i] == L0 + 39'h1c + 2*i,
            $sformatf("D: G1 (mid-line, stale prediction) delivered %0d", i));
    check(rec_pc[26] == L1, "D: G1 ends at the line end, not at the stale target");
    for (int i = 0; i < 24; i++)
      check(rec_pc[26 + i] == L1 + 2*i,
            $sformatf("D: G2 delivered in order up to the branch (%0d)", i));
    check(rec_pc[26 + 23] == L1 + 39'h2e, "D: the branch at L1+0x2e is the last of G2");
    check(rec_pc[50] == L2 + 39'h1c, "D: G2 truncated at the branch, next = target");
    for (int i = 0; i < 10; i++)
      check(rec_pc[50 + i] == L2 + 39'h1c + 2*i,
            $sformatf("D: G3 (stale+ahead) delivered %0d", i));
    check(rec_pc[59] == L2 + 39'h2e, "D: the branch at L2+0x2e is the last of G3");
    check(rec_pc[60] == LT, "D: G3 truncated at the branch, next = ahead target");

    // ---- E：无 taken 块 ⇒ 无预测（重定向拍只查 sel 端口）----------------
    fe_redirect_valid = 1'b1;
    fe_redirect_pc    = LT;
    #0.1;
    check(pred_valid === 1'b0 && pred_taken === 1'b0, "E: no block -> no prediction");
    @(negedge clk);
    fe_redirect_valid = 1'b0;

    $display("TB f1_pred: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_f1_pred failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_f1_pred timeout");
  end
endmodule
