// tb_f3_snap.sv — openpif_fetch_pipe 的 F3 快照"随组穿越 F2 停顿"定向 TB（I-57）
//
// 背景（I-57）：BPU 的 `o_f3_*` 恒描述**两拍前 F1 上**的取指组（`snap_vld_f3_q`
// 与 `f3_blk_pc_q` 是 `i_f1_valid`/`i_f1_pc` 的两级延迟）。F2 停顿时（本 TB 用
// F4/ibuf 反压制造）组要在 F2 里多停好几拍才进 F3，于是它的 F3 定案拍上影子 PC
// 已经指向后继组：修前 `f3_align` 恒 0，TAGE/FTB 的定案被整组丢弃（taken 分支只能
// 等 E1 解，误预测 + 取指流多走出整行）。
//
// 本 TB 的 BPU 模型与 bpu_top 逐拍同构：
//   F1 拍按 `f1_pc` 查表 → 打两拍 → `o_f3_*`/`f3_pred_pc_i`（不是"F2 打一拍"，
//   否则测不出本缺陷）。因此：
//   * S1：F2 反压若干拍后放行 ⇒ 该组仍按 F3 定案截断 + 改道（修前 0 次改道）；
//   * S2：反压后放行的组在快照里没有分支 ⇒ 整行交付、不改道（不会错挂后继组）；
//   * S3：两组连续各自被反压 ⇒ 两次改道、目标按程序序。
`timescale 1ns/1ps

module tb_f3_snap;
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
  // BPU 模型：F1 查表 → 打两拍（= bpu_top 的 i_f1 索引 + snap_vld_f2/f3_q 时序）
  // =========================================================================
  localparam int NF3 = 8;
  logic [VA_W-1:0]      t_line [NF3];
  logic [3:0]           t_dir  [NF3];
  logic [VA_W-1:0]      t_tgt  [NF3];
  logic [1:0][15:0]     t_mask [NF3];
  logic [3:0][1:0]      t_slot [NF3];

  logic            s1_v, s2_v;
  logic [VA_W-1:0] s1_pc, s2_pc;
  logic [3:0]           s1_dir, s2_dir;
  logic [3:0][VA_W-1:0] s1_tgt, s2_tgt;
  logic [1:0][15:0]     s1_mask, s2_mask;
  logic [3:0][1:0]      s1_slot, s2_slot;

  // F1 拍组合查表（line 命中）
  logic [3:0]           c_dir;
  logic [3:0][VA_W-1:0] c_tgt;
  logic [1:0][15:0]     c_mask;
  logic [3:0][1:0]      c_slot;
  always_comb begin
    c_dir  = '0;
    c_tgt  = '0;
    c_mask = '0;
    c_slot = '0;
    for (int k = 0; k < NF3; k++) begin
      if (t_dir[k] != '0 && t_line[k][VA_W-1:6] == f1_pc[VA_W-1:6]) begin
        c_dir  = t_dir[k];
        c_mask = t_mask[k];
        c_slot = t_slot[k];
        for (int b = 0; b < 4; b++) if (t_dir[k][b]) c_tgt[b] = t_tgt[k];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_v <= 1'b0; s1_pc <= '0; s1_dir <= '0; s1_tgt <= '0; s1_mask <= '0; s1_slot <= '0;
      s2_v <= 1'b0; s2_pc <= '0; s2_dir <= '0; s2_tgt <= '0; s2_mask <= '0; s2_slot <= '0;
    end else if (pipe_flush) begin
      s1_v <= 1'b0; s2_v <= 1'b0;
    end else begin
      s1_v    <= f1_valid;
      s1_pc   <= {f1_pc[VA_W-1:6], 6'b0};
      s1_dir  <= c_dir;
      s1_tgt  <= c_tgt;
      s1_mask <= c_mask;
      s1_slot <= c_slot;
      s2_v    <= s1_v;
      s2_pc   <= s1_pc;
      s2_dir  <= s1_dir;
      s2_tgt  <= s1_tgt;
      s2_mask <= s1_mask;
      s2_slot <= s1_slot;
    end
  end

  assign f3_pred_valid = s2_v;
  assign f3_pred_pc    = s2_pc;
  assign f3_dir        = s2_dir;
  assign f3_target     = s2_tgt;
  assign f3_mask       = s2_mask;
  assign f3_slots      = s2_slot;

  // ---- 写集合观察（pc / ptaken / ptarget）----
  localparam int MAXREC = 512;
  logic [VA_W-1:0] rec_pc  [MAXREC];
  logic            rec_ptk [MAXREC];
  logic [VA_W-1:0] rec_ptg [MAXREC];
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

  // ---- F2 停顿观察（证明"该组确实在 F2 停住过"，即 I-57 的前提）----
  // 2c（F2_SPLIT）：反压时该组停在 **s2**（而非 F2），故 F2 hold 或 s2 占位都算
  // "≥2 拍"，两处都计；PERF 档 s2_valid_q 恒 0，计数不变。
  localparam logic [VA_W-1:6] LINE80 = 39'h8000_0080 >> 6;
  int hold80_n = 0;
  always_ff @(posedge clk) begin
    if (rst_n && ((f2_valid && f2_hold) || dut.s2_valid_q)) begin
      if ((f2_valid && f2_hold && (f2_pc[VA_W-1:6] == LINE80)) ||
          (dut.s2_valid_q && (dut.s2_pc_q[VA_W-1:6] == LINE80)))
        hold80_n <= hold80_n + 1;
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

  function automatic bit find_rec(input [VA_W-1:0] pc, output bit ptk,
                                  output [VA_W-1:0] ptg);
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

  // ---- 预装一行（64 B）到 way 0（32 bit NOP）----
  task automatic preload_line(input [VA_W-1:0] pc);
    logic [511:0] line;
    logic [6:0] set;
    logic [L1I_TAG_W-1:0] tag;
    line = '0;
    // 4 B 指令槽填 `jal x0,0`（F3 决策校验要求被预测 PC 是真控制转移指令）。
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

  // ---- 表格项：单块 taken（块内半字号 off），FTB 1 槽 ----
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
    if (!rst_n)                     next_pc_q <= '0;
    else if (f3_redir_valid)        next_pc_q <= {f3_redir_pc[VA_W-1:6] + 1'b1, 6'b0};
    else if (fetch_en && f1_ready)  next_pc_q <= {f1_pc[VA_W-1:6] + 1'b1, 6'b0};
  end

  task automatic do_reset();
    rst_n = 1'b0;
    fetch_en = 1'b0;
    pipe_flush = 1'b0;
    f1_bt = 1'b0; f1_btgt = '0; f1_bpc = '0; f1_loop_hit = 1'b0;
    f3_busy = 1'b0;
    ibuf_wr_ready = 1'b1;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  // 起取指流：先反压 `stall_cyc` 拍（F4 满 ⇒ F3 不收 ⇒ F2 组原地停留），再放行。
  task automatic run_stalled(input [VA_W-1:0] pc, input int stall_cyc, input int n);
    next_pc_q     = pc;
    fetch_en      = 1'b1;
    ibuf_wr_ready = 1'b0;
    repeat (stall_cyc) @(negedge clk);
    ibuf_wr_ready = 1'b1;
    repeat (n) @(negedge clk);
    fetch_en = 1'b0;
    repeat (3) @(negedge clk);
  endtask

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
    int r0;

    do_reset();
    for (int k = 0; k < NF3; k++) begin
      t_line[k] = '0; t_dir[k] = '0; t_tgt[k] = '0; t_mask[k] = '0; t_slot[k] = '0;
    end

    preload_line(39'h8000_0000);
    preload_line(39'h8000_0040);
    preload_line(39'h8000_0080);
    preload_line(39'h8000_00c0);
    preload_line(39'h8000_1000);
    preload_line(39'h8000_1040);
    preload_line(39'h8000_1080);
    preload_line(39'h8000_10c0);

    // ---- S1: I-57 主场景 ----
    //   反压让 0x8000_0080（块 B，off=2 → 行内 0x94）在 F2 里停住 ≥2 拍；
    //   它的快照只在"进 F2 后第 2 拍"成立，停住期间就过期了。
    //   修前：进 F3 定案拍时影子已指向后继组 → 不改道、不截断（taken 只能等 E1）。
    //   修后：F2 期锁存的定案分支随组进 F3 → 截断 + 改道到 0x8000_1000。
    set_f3(0, 39'h8000_0080, 1, 2, 39'h8000_1000);
    rec_n = 0;
    r0 = redir_n;
    hold80_n = 0;
    run_stalled(39'h8000_0000, 6, 12);
    check(hold80_n >= 2, "S1: precondition - group 0x80 really stalled in F2");
    check(redir_n == r0 + 1, "S1: exactly one F3 redirect despite the F2 stall");
    check(redir_pc_log[r0] == 39'h8000_1000, "S1: redirect target = latched F3 target");
    check(count_in_line(39'h8000_0080) == 6,
          "S1: stalled group truncated at the F3 branch (6 insts: 0x80..0x94)");
    check(find_rec(39'h8000_0094, ptk, ptg) && (ptk == 1'b1) &&
          (ptg == 39'h8000_1000),
          "S1: branch inst carries ptaken/ptarget from the latched snapshot");
    check(count_in_line(39'h8000_00c0) == 0,
          "S1: wrong-path successor group 0xc0 dropped by the F3 redirect");
    clear_pipe();

    // ---- S2: 反压放行但快照里没有分支 ⇒ 不误锁、整行交付 ----
    //   （旧缺陷的另一种表现：把后继组的 taken 分支错挂到本组）
    t_dir[0] = '0; t_mask[0] = '0; t_slot[0] = '0;   // 清掉 S1 的项
    rec_n = 0;
    r0 = redir_n;
    hold80_n = 0;
    run_stalled(39'h8000_0000, 6, 12);
    check(hold80_n >= 2, "S2: precondition - group 0x80 really stalled in F2");
    check(redir_n == r0, "S2: no redirect when the snapshot has no taken branch");
    check(count_in_line(39'h8000_0080) == 16,
          "S2: stalled group delivered in full (no mis-attributed truncation)");
    clear_pipe();

    // ---- S3: 背靠背两次改道 ⇒ 目标按程序序（第一条来自 F2 期锁存，第二条来自
    //   当拍直采：改道触发后 F4 已放行，目标组只停 0 拍）。两条来源在同一序列里
    //   都要给出正确结果，且不得互相干扰。
    set_f3(1, 39'h8000_0080, 1, 2, 39'h8000_1000);
    set_f3(2, 39'h8000_1000, 0, 2, 39'h8000_1080);
    rec_n = 0;
    r0 = redir_n;
    hold80_n = 0;
    run_stalled(39'h8000_0000, 10, 18);
    check(hold80_n >= 2, "S3: precondition - first group stalled in F2");
    check(redir_n == r0 + 2, "S3: two back-to-back F3 redirects");
    check(redir_pc_log[r0] == 39'h8000_1000 &&
          redir_pc_log[r0 + 1] == 39'h8000_1080,
          "S3: redirect targets in program order");
    check(find_rec(39'h8000_0094, ptk, ptg) && ptg == 39'h8000_1000,
          "S3: first group truncated at 0x94 with target 0x1000");
    check(find_rec(39'h8000_1004, ptk, ptg) && ptg == 39'h8000_1080,
          "S3: second group truncated at 0x1004 with target 0x1080");
    clear_pipe();

    $display("---- tb_f3_snap: PASS %0d, FAIL %0d ----", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_f3_snap FAILED");
    $finish;
  end

  // 看门狗
  initial begin
    #200000;
    $display("FAIL: watchdog timeout");
    $fatal(1, "tb_f3_snap timeout");
  end
endmodule
