// tb_f3_pred.sv — openpif_fetch_pipe 的 BPU F3 精预测消费定向 TB（I-52）
//
// 覆盖（对齐 bpu_top 头部"core_top 接线契约 2"）：
//   1) F3 定案 taken 分支：组在**真实分支 PC** 处截断，同拍发一次改道到 F3 目标；
//      F2 里更年轻的组被丢弃（`f3_redirect_ftq_valid_o` 带作废起点）；
//      分支指令条目带 ptaken/ptarget（→ uop.pred_taken/pred_target，E1 不再误判）。
//   2) F3 判 not-taken（dir=0/br_mask=0）：不改道、不截断。
//   3) F1 与 F3 结论相同（同 PC 同目标）：不重复改道。
//   4) 背靠背两次 F3 改道（第二组的 F3 快照在第一组改道后的第 2 拍成立）。
//   5) 同拍 flush：trap/E1 重定向优先，F3 不发作废、该组不写 ibuf。
//
// F3 快照的对齐方式与 core_top 完全一致：把 F2 级有效/组基址打一拍（影子），
// 用影子查"每组 F3 判决"表驱动 `f3_pred_valid_i/f3_pred_pc_i/o_f3_*`。
// L1I/I-TLB stub：tag/data 宏用 `l1i_fill_*` 预装；ITLB 恒命中（pa = va）。
`timescale 1ns/1ps

module tb_f3_pred;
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

  // ---- DUT 端口 ----
  logic f1_valid;
  logic [VA_W-1:0] f1_pc;
  logic [2:0] f1_ftq = '0;
  logic [2:0] f1_way = '0;
  logic f1_loop_hit = 1'b0;
  logic [6:0] f1_bytes;
  logic f1_bt = 1'b0;
  logic [VA_W-1:0] f1_bpc = '0;
  logic [VA_W-1:0] f1_btgt = '0;

  logic f3_pred_valid;
  logic [VA_W-1:0] f3_pred_pc;
  logic [3:0] f3_dir;
  logic [3:0][VA_W-1:0] f3_target;
  logic [1:0][15:0] f3_mask;
  logic [3:0][1:0] f3_slots;
  logic f3_busy = 1'b0;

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
  logic [FETCH_INST-1:0]           ibuf_wr_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_ptarget;
  logic [FETCH_INST-1:0]           ibuf_wr_exc;
  logic [FETCH_INST-1:0][4:0]      ibuf_wr_cause;
  logic ibuf_wr_ready = 1'b1;

  fetch_pkt_t fetch_pkt;
  logic fe_exc_valid;
  logic [4:0] fe_exc_cause;
  logic [VA_W-1:0] fe_exc_tval;
  logic [VA_W-1:0] fe_exc_pc;

  logic stall;
  logic [3:0] stall_code;
  logic f1_ready;
  logic way_replay, itlb_miss, icache_miss, rvc_stitch, page_cross;
  logic fe_cer_valid;
  logic [1:0] fe_cer_type;
  logic [2:0] fe_cer_way;
  logic [6:0] fe_cer_index;
  logic [3:0] pmu_f2id;

  logic f2_valid, f2_hold;
  logic [VA_W-1:0] f2_pc;
  logic [2:0] f2_ftq;
  logic f3_valid, f3_meta_valid;
  logic [2:0] f3_ftq;
  logic f3_redir_valid, f3_redir_ftq_valid;
  logic [VA_W-1:0] f3_redir_pc;
  logic pipe_flush = 1'b0;

  openpif_fetch_pipe #(.F3_OVERRIDE_EN(1'b1)) dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .f1_valid_i (f1_valid), .f1_pc_i (f1_pc), .f1_ftq_id_i (f1_ftq),
      .f1_way_pred_i (f1_way), .f1_loop_hit_i (f1_loop_hit),
      .f1_bytes_valid_i (f1_bytes), .f1_branch_taken_i (f1_bt),
      .f1_branch_pc_i (f1_bpc), .f1_branch_target_i (f1_btgt),
      .f3_pred_valid_i (f3_pred_valid), .f3_pred_pc_i (f3_pred_pc),
      .f3_dir_i (f3_dir), .f3_target_i (f3_target),
      .f3_br_mask_i (f3_mask), .f3_br_slots_i (f3_slots),
      .f3_busy_i (f3_busy),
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
      .ibuf_wr_ptaken_o (ibuf_wr_ptaken), .ibuf_wr_ptarget_o (ibuf_wr_ptarget),
      .ibuf_wr_exc_valid_o (ibuf_wr_exc), .ibuf_wr_exc_cause_o (ibuf_wr_cause),
      .ibuf_wr_ready_i (ibuf_wr_ready),
      .ibuf_room_any_i     (1'b0),   // 单测：等价原端口默认值（不开直写，逐拍时序不变）
      .loop_armed_i        (1'b0),   // 单测：不例化 loopbuf
      .fetch_pkt_o (fetch_pkt),
      .fe_exc_valid_o (fe_exc_valid), .fe_exc_cause_o (fe_exc_cause),
      .fe_exc_tval_o (fe_exc_tval), .fe_exc_pc_o (fe_exc_pc),
      .flush_i (pipe_flush), .f1_ready_o (f1_ready), .stall_o (stall),
      .stall_code_o (stall_code), .way_replay_o (way_replay),
      .itlb_miss_o (itlb_miss), .icache_miss_o (icache_miss),
      .rvc_stitch_o (rvc_stitch), .page_cross_o (page_cross),
      .fe_cer_valid_o (fe_cer_valid), .fe_cer_type_o (fe_cer_type),
      .fe_cer_way_o (fe_cer_way), .fe_cer_index_o (fe_cer_index),
      .pmu_f2id_o (pmu_f2id),
      .f2_valid_o (f2_valid), .f2_pc_o (f2_pc), .f2_hold_o (f2_hold),
      .f2_ftq_id_o (f2_ftq), .f3_valid_o (f3_valid), .f3_ftq_id_o (f3_ftq),
      .f3_meta_valid_o (f3_meta_valid),
      .f3_redirect_valid_o (f3_redir_valid), .f3_redirect_pc_o (f3_redir_pc),
      .f3_redirect_ftq_valid_o (f3_redir_ftq_valid)
  );

  // ---- I-TLB stub：恒命中、pa = va ----
  assign itlb_resp_valid = itlb_req_valid;
  assign itlb_ppn   = itlb_req_va[PA_W-1:12];
  assign itlb_perm  = 3'b100;
  assign itlb_fault = 2'd0;
  assign itlb_attr  = 6'd0;

  // =========================================================================
  // F3 快照影子（与 core_top 同构：F2 级打一拍）+ 每组 F3 判决表
  // =========================================================================
  logic              sh_valid_q;
  logic [VA_W-1:0]   sh_pc_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sh_valid_q <= 1'b0;
      sh_pc_q    <= '0;
    end else if (pipe_flush) begin
      sh_valid_q <= 1'b0;
    end else begin
      sh_valid_q <= f2_valid;
      sh_pc_q    <= {f2_pc[VA_W-1:6], 6'b0};
    end
  end
  assign f3_pred_valid = sh_valid_q;
  assign f3_pred_pc    = sh_pc_q;

  // 判决表：line → {dir, target, br_mask, br_slots}。表外组 = 无预测（dir=0/mask=0）。
  localparam int NF3 = 8;
  logic [VA_W-1:0]      t_line [NF3];
  logic [3:0]           t_dir  [NF3];
  logic [VA_W-1:0]      t_tgt  [NF3];
  logic [1:0][15:0]     t_mask [NF3];
  logic [3:0][1:0]      t_slot [NF3];

  always_comb begin
    f3_dir    = '0;
    f3_target = '0;
    f3_mask   = '0;
    f3_slots  = '0;
    for (int k = 0; k < NF3; k++) begin
      if (t_line[k][VA_W-1:6] == f3_pred_pc[VA_W-1:6] && t_dir[k] != '0) begin
        f3_dir    = t_dir[k];
        f3_target = '0;
        f3_mask   = t_mask[k];
        f3_slots  = t_slot[k];
        for (int b = 0; b < 4; b++) begin
          if (t_dir[k][b]) f3_target[b] = t_tgt[k];
        end
      end
    end
  end

  // ---- 写集合观察（pc / ptaken / ptarget）----
  localparam int MAXREC = 512;
  logic [VA_W-1:0] rec_pc   [MAXREC];
  logic            rec_ptk  [MAXREC];
  logic [VA_W-1:0] rec_ptg  [MAXREC];
  int rec_n = 0;

  always_ff @(posedge clk) begin
    if (rst_n && ibuf_wr_valid && ibuf_wr_ready) begin
      for (int i = 0; i < FETCH_INST; i++) begin
        if (i < int'(ibuf_wr_cnt)) begin
          rec_pc[rec_n + i]  <= ibuf_wr_pc[i];
          rec_ptk[rec_n + i] <= ibuf_wr_ptaken[i];
          rec_ptg[rec_n + i] <= ibuf_wr_ptarget[i];
        end
      end
      rec_n <= rec_n + int'(ibuf_wr_cnt);
    end
  end

  // ---- 改道观察 ----
  int redir_n = 0;
  logic [VA_W-1:0] redir_pc_log [16];
  always_ff @(posedge clk) begin
    if (rst_n && f3_redir_valid) begin
      if (redir_n < 16) redir_pc_log[redir_n] <= f3_redir_pc;
      redir_n <= redir_n + 1;
    end
  end

  function automatic int count_in_line(input [VA_W-1:0] base);
    int n;
    n = 0;
    for (int i = 0; i < rec_n && i < MAXREC; i++)
      if (rec_pc[i][VA_W-1:6] == base[VA_W-1:6]) n++;
    return n;
  endfunction

  function automatic bit find_rec(input [VA_W-1:0] pc, output bit ptk, output [VA_W-1:0] ptg);
    ptk = 1'b0;
    ptg = '0;
    for (int i = 0; i < rec_n && i < MAXREC; i++)
      if (rec_pc[i] == pc) begin
        ptk = rec_ptk[i];
        ptg = rec_ptg[i];
        return 1'b1;
      end
    return 1'b0;
  endfunction

  // ---- 预装一行（64 B）到 way 0（32 bit NOP = 0x0000_0013）----------------
  task automatic preload_line(input [VA_W-1:0] pc);
    logic [511:0] line;
    logic [6:0] set;
    logic [L1I_TAG_W-1:0] tag;
    line = '0;
    // 4 B 指令槽填 `jal x0,0`（0x0000_006f）：F3 决策校验要求被预测的 PC
    // 真的是控制转移指令（nop 会被 fetch_pipe 的 f3_insn_is_ctrl 过滤）。
    for (int i = 0; i < 16; i++) line[i*32 +: 32] = 32'h0000_006f;
    set = pc[12:6];
    tag = pc[PA_W-1:BLK_W+L1I_IDX_W];
    fill_tag_we   = 1'b1;
    fill_tag_addr = {3'd0, set};
    fill_tag_data = {tag, 1'b1};
    fill_data_we   = 1'b1;
    fill_data_addr = {3'd0, set};
    fill_data      = line;
    fill_strb      = '1;
    @(negedge clk);
    fill_tag_we = 1'b0;
    fill_data_we = 1'b0;
    @(negedge clk);
  endtask

  // ---- 表格项：单块 taken（块内 halfword off），FTB 1 槽 ----
  task automatic set_f3(input int k, input [VA_W-1:0] line,
                        input int blk, input int off, input [VA_W-1:0] tgt);
    t_line[k]        = line;
    t_dir[k]         = 4'(1 << blk);
    t_tgt[k]         = tgt;
    t_mask[k]        = '0;
    t_mask[k][blk/2] = 16'h1 << ((blk % 2) * 8 + off);
    t_slot[k]        = '0;
    t_slot[k][blk]   = 2'd1;
  endtask

  // ---- F1 流：模拟 pc_gen（F3 改道优先；否则按 64 B 顺序推进）----
  logic              fetch_en = 1'b0;
  logic [VA_W-1:0]   next_pc_q = '0;
  always_comb begin
    f1_valid = fetch_en;
    f1_pc    = f3_redir_valid ? f3_redir_pc : next_pc_q;
    f1_bytes = (f1_pc[5:0] == 6'd0) ? 7'd64 : (7'd64 - {1'b0, f1_pc[5:0]});
  end
  always_ff @(posedge clk) begin
    if (!rst_n)                 next_pc_q <= '0;
    else if (f3_redir_valid)    next_pc_q <= {f3_redir_pc[VA_W-1:6] + 1'b1, 6'b0};
    else if (fetch_en && f1_ready) next_pc_q <= {f1_pc[VA_W-1:6] + 1'b1, 6'b0};
  end

  task automatic do_reset();
    rst_n = 1'b0;
    fetch_en = 1'b0;
    pipe_flush = 1'b0;
    f1_bt = 1'b0; f1_btgt = '0; f1_bpc = '0; f1_loop_hit = 1'b0;
    f3_busy = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  // 起取指流：从 `pc` 开始，跑 `n` 拍后停（F1 停、流空）
  task automatic run_from(input [VA_W-1:0] pc, input int n);
    next_pc_q = pc;
    fetch_en  = 1'b1;
    repeat (n) @(negedge clk);
    fetch_en  = 1'b0;
    repeat (3) @(negedge clk);
  endtask

  task automatic clear_pipe();
    pipe_flush = 1'b1;
    @(negedge clk);
    pipe_flush = 1'b0;
    @(negedge clk);
  endtask

  initial begin
    bit ptk;
    logic [VA_W-1:0] ptg;
    int n0, r0;

    do_reset();
    for (int k = 0; k < NF3; k++) begin
      t_line[k] = '0; t_dir[k] = '0; t_tgt[k] = '0; t_mask[k] = '0; t_slot[k] = '0;
    end

    // 需要预装的行（全部 way 0）
    preload_line(39'h8000_0000);
    preload_line(39'h8000_0040);
    preload_line(39'h8000_0080);
    preload_line(39'h8000_00c0);
    preload_line(39'h8000_1000);
    preload_line(39'h8000_1040);
    preload_line(39'h8000_1100);
    preload_line(39'h8000_1140);
    preload_line(39'h8000_1180);
    preload_line(39'h8000_1200);
    preload_line(39'h8000_1240);

    // ---- S1: F3 定案 taken（块 B，off=2 → 行内 0x14）→ 截断 + 改道 ----
    //   F1 无预测；分支 PC = 0x8000_0014，目标 0x8000_1000。
    set_f3(0, 39'h8000_0000, 1, 2, 39'h8000_1000);
    rec_n = 0;
    r0 = redir_n;
    run_from(39'h8000_0000, 10);
    check(redir_n == r0 + 1, "S1: exactly one F3 redirect");
    check(redir_pc_log[r0] == 39'h8000_1000, "S1: redirect target = F3 target");
    check(count_in_line(39'h8000_0000) == 6,
          "S1: group truncated at the F3 branch (6 insts: 0x00..0x14)");
    check(find_rec(39'h8000_0014, ptk, ptg), "S1: branch inst at 0x14 delivered");
    check(ptk == 1'b1, "S1: branch inst carries ptaken=1 (F3 prediction)");
    check(ptg == 39'h8000_1000, "S1: branch inst carries ptarget = F3 target");
    check(count_in_line(39'h8000_1000) >= 1, "S1: target group fetched after redirect");
    $display("  [S1] redir_pc=%h, entries in group=%0d", redir_pc_log[r0],
             count_in_line(39'h8000_0000));
    clear_pipe();

    // ---- S1b: F1 与 F3 结论相同 → 不重复改道，截断点不变 ----
    t_dir[0] = '0; t_mask[0] = '0; t_slot[0] = '0;   // 清掉 S1 的表项
    set_f3(1, 39'h8000_0040, 0, 2, 39'h8000_1040);
    f1_bt   = 1'b1;
    f1_bpc  = 39'h8000_0044;
    f1_btgt = 39'h8000_1040;
    rec_n = 0;
    r0 = redir_n;
    run_from(39'h8000_0040, 10);
    check(redir_n == r0, "S1b: no redirect when F1 already predicted the same branch");
    check(count_in_line(39'h8000_0040) == 2, "S1b: group still truncated at the branch");
    check(find_rec(39'h8000_0044, ptk, ptg) && ptk == 1'b1 &&
          ptg == 39'h8000_1040, "S1b: branch entry keeps the (identical) prediction");
    f1_bt = 1'b0; f1_btgt = '0; f1_bpc = '0;
    clear_pipe();

    // ---- S2: F3 判 not-taken（dir=0 / br_mask=0）→ 不改道、不截断 ----
    //   （同一组里有一条条件分支，TAGE 判 not-taken；BPU 的掩码为空。）
    rec_n = 0;
    r0 = redir_n;
    run_from(39'h8000_0080, 10);
    check(redir_n == r0, "S2: no redirect on F3 not-taken");
    check(count_in_line(39'h8000_0080) == 16, "S2: full 64 B line delivered");
    clear_pipe();

    // ---- S3: 背靠背 F3 改道 ----
    //   组 0x8000_00c0：块 A off=6（行内 0xcc）→ 0x8000_1100；
    //   组 0x8000_1100：块 A off=4（行内 0x108）→ 0x8000_1180。
    set_f3(2, 39'h8000_00c0, 0, 6, 39'h8000_1100);
    set_f3(3, 39'h8000_1100, 0, 4, 39'h8000_1180);
    rec_n = 0;
    r0 = redir_n;
    run_from(39'h8000_00c0, 14);
    check(redir_n == r0 + 2, "S3: two back-to-back F3 redirects");
    check(redir_pc_log[r0] == 39'h8000_1100 &&
          redir_pc_log[r0 + 1] == 39'h8000_1180,
          "S3: redirect targets in program order");
    check(find_rec(39'h8000_00cc, ptk, ptg) && ptg == 39'h8000_1100,
          "S3: first group truncated at 0xcc with target 0x1100");
    check(find_rec(39'h8000_1108, ptk, ptg) && ptg == 39'h8000_1180,
          "S3: second group truncated at 0x108 with target 0x1180");
    check(count_in_line(39'h8000_1140) == 0,
          "S3: sequential successor 0x1140 dropped (would have been wrong path)");
    clear_pipe();

    // ---- S4: 同拍 flush → trap/E1 优先，F3 不发作废、该组不入 ibuf ----
    set_f3(4, 39'h8000_1200, 0, 4, 39'h8000_1240);
    rec_n = 0;
    r0 = redir_n;
    // 跑 2 拍让组进入 F3，第 3 拍（F3 对齐拍）打 flush
    next_pc_q = 39'h8000_1200;
    fetch_en  = 1'b1;
    @(negedge clk);          // F1 采入 F2
    @(negedge clk);          // F2 采入 F3
    pipe_flush = 1'b1;       // 与 F3 对齐拍同拍
    @(negedge clk);
    pipe_flush = 1'b0;
    fetch_en   = 1'b0;
    repeat (3) @(negedge clk);
    check(redir_n == r0, "S4: F3 redirect suppressed in the flush cycle");
    check(count_in_line(39'h8000_1200) == 0, "S4: flushed group writes no ibuf entry");

    $display("TB f3_pred: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_f3_pred failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_f3_pred timeout");
  end
endmodule
