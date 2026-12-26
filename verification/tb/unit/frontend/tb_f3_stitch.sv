// tb_f3_stitch.sv — F3 截断 / 行尾拼接 / 组内截断点定向 TB（I-54）
//
// 覆盖三个"F3 精预测 × 对齐扫描"的交叉用例（都是整核回归过的错法）：
//
//   T1  组内预测 taken 的截断点**不能被 F3 的"无意见"快照覆盖**
//       F1 组从行首起，随组携带 taken@0x300c → 0x3020（目标在**本行中部**）。
//       F3 快照与本组对齐，但 br_mask=0（TAGE 判 not-taken / 无 FTB 槽）⇒ sel=0。
//       此时 F3 对截断点没有意见，组必须仍按 F1 预测在 0x300c 收尾：
//         * 该行只交付 0x3000/0x3004/0x3008/0x300c 四条（0x3010 起是错误路径）；
//         * 0x300c 条目带 ptaken=1 / ptarget=0x3020；
//         * 随后从 0x3020（行中部）起的新组只交付 0x3020..0x303f 一次。
//       旧实现（`f3_lat_q` 无条件锁存 `f3_sel_pc=0`）会把截断点覆盖成 0 → 整行
//       交付 + 目标组再交付一遍（0x3010..0x303f 重复）。
//       为复现"对齐拍 F4 忙"的锁存条件，先让上一组占住 F4（ibuf 不 ready）。
//
//   T2  行尾跨 64 B 的 32 bit 指令：前半留 stitch、由下一行组拼回来
//       组起点 0x203a（行中部），0x203e 处的 4 B 指令跨 0x2040 边界：
//         * 本组只交付 0x203a/0x203c，**不**交付半条 0x203e，`rvc_stitch_o` 拉高；
//         * 下一组（0x2040）第一条就是 0x203e（inst = 高低半拼出的 0x0BADF013，
//           len=4），且 0x203e 全程只出现一次。
//
//   T3  F3 截断点落在**非指令边界**：组必须在越过截断点的第一条 lane 前收尾
//       F3 说 taken@0x3036，但本组在该处的 lane 边界是 0x3038（0x3034 是 4 B）
//       ⇒ 组交付到 0x3034 为止，绝不整行交付。
//
// L1I / ITLB stub 与 tb_f3_pred.sv 相同（宏预装 + ITLB 恒命中，pa = va）。
`timescale 1ns/1ps

module tb_f3_stitch;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  localparam logic [VA_W-1:0] L0 = 39'h8000_2000;   // T2 行 A
  localparam logic [VA_W-1:0] L1 = 39'h8000_2040;   // T2 行 B
  localparam logic [VA_W-1:0] M0 = 39'h8000_3000;   // T1/T3 行
  localparam logic [VA_W-1:0] M1 = 39'h8000_3040;   // 后继行
  localparam logic [VA_W-1:0] X0 = 39'h8000_0020;   // F4 占位组（行）
  localparam logic [VA_W-1:0] X1 = 39'h8000_0060;
  localparam logic [VA_W-1:0] P0 = 39'h8000_5000;   // T4 前驱行（16 条 → 12+4）
  localparam logic [VA_W-1:0] P1 = 39'h8000_5040;   // T4 后继行（F3 改道组）
  localparam logic [VA_W-1:0] P2 = 39'h8000_5100;   // T4 改道目标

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
  // F3 快照影子（与 core_top 同构：F2 级打一拍）+ 判决表
  // =========================================================================
  logic              sh_valid_q;
  logic [VA_W-1:0]   sh_pc_q;
  always_ff @(posedge clk) begin
    if (!rst_n)                       begin sh_valid_q <= 1'b0; sh_pc_q <= '0; end
    else if (pipe_flush)              begin sh_valid_q <= 1'b0; end
    else begin
      sh_valid_q <= f2_valid;
      sh_pc_q    <= {f2_pc[VA_W-1:6], 6'b0};
    end
  end
  assign f3_pred_valid = sh_valid_q;
  assign f3_pred_pc    = sh_pc_q;

  localparam int NF3 = 6;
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
        f3_mask   = t_mask[k];
        f3_slots  = t_slot[k];
        for (int b = 0; b < 4; b++)
          if (t_dir[k][b]) f3_target[b] = t_tgt[k];
      end
    end
  end

  // ---- 写集合观察 ----
  localparam int MAXREC = 512;
  logic [VA_W-1:0] rec_pc   [MAXREC];
  logic [31:0]     rec_inst [MAXREC];
  logic [1:0]      rec_len  [MAXREC];
  logic            rec_ptk  [MAXREC];
  logic [VA_W-1:0] rec_ptg  [MAXREC];
  int rec_n = 0;
  int stitch_cnt = 0;
  bit rvc_stitch_q = 1'b0;
  int redir_n = 0;

  always_ff @(posedge clk) begin
    if (rst_n && ibuf_wr_valid && ibuf_wr_ready) begin
      for (int i = 0; i < FETCH_INST; i++) begin
        if (i < int'(ibuf_wr_cnt)) begin
          rec_pc  [rec_n + i] <= ibuf_wr_pc[i];
          rec_inst[rec_n + i] <= ibuf_wr_inst[i];
          rec_len [rec_n + i] <= ibuf_wr_len[i];
          rec_ptk [rec_n + i] <= ibuf_wr_ptaken[i];
          rec_ptg [rec_n + i] <= ibuf_wr_ptarget[i];
        end
      end
      rec_n <= rec_n + int'(ibuf_wr_cnt);
    end
    if (rst_n && rvc_stitch && !rvc_stitch_q) stitch_cnt <= stitch_cnt + 1;
    rvc_stitch_q <= rvc_stitch;
    if (rst_n && f3_redir_valid) redir_n <= redir_n + 1;
  end

  function automatic int count_pc(input [VA_W-1:0] pc);
    int n;
    n = 0;
    for (int i = 0; i < rec_n && i < MAXREC; i++)
      if (rec_pc[i] == pc) n++;
    return n;
  endfunction

  function automatic int count_range(input [VA_W-1:0] lo, input [VA_W-1:0] hi);
    int n;
    n = 0;
    for (int i = 0; i < rec_n && i < MAXREC; i++)
      if (rec_pc[i] >= lo && rec_pc[i] <= hi) n++;
    return n;
  endfunction

  function automatic bit find_rec(input [VA_W-1:0] pc, output logic [31:0] inst,
                                  output logic [1:0] len, output bit ptk,
                                  output logic [VA_W-1:0] ptg);
    inst = '0; len = 2'd0; ptk = 1'b0; ptg = '0;
    for (int i = 0; i < rec_n && i < MAXREC; i++)
      if (rec_pc[i] == pc) begin
        inst = rec_inst[i]; len = rec_len[i]; ptk = rec_ptk[i]; ptg = rec_ptg[i];
        return 1'b1;
      end
    return 1'b0;
  endfunction

  // ---- 预装一行（512 bit 原样）到 way 0 ----
  task automatic preload_line_raw(input [VA_W-1:0] pc, input logic [511:0] line);
    logic [6:0] set;
    logic [L1I_TAG_W-1:0] tag;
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
    fill_tag_we  = 1'b0;
    fill_data_we = 1'b0;
    @(negedge clk);
  endtask

  // 整行 NOP（4 B NOP = 0x0000_0013）
  function automatic logic [511:0] nop_line();
    logic [511:0] l;
    l = '0;
    // `jal x0,0`：F3 决策校验要求被预测 PC 是真控制转移指令（见 f3_insn_is_ctrl）
    for (int i = 0; i < 16; i++) l[i*32 +: 32] = 32'h0000_006f;
    return l;
  endfunction

  // ---- F1 流（模拟 pc_gen：预测 taken 优先，否则行内顺序推进）----
  logic              fetch_en = 1'b0;
  logic [VA_W-1:0]   next_pc_q = '0;
  logic [VA_W-1:0]   bt_pc = '0;      // 本用例的预测 taken 分支 PC（0 = 无）
  logic [VA_W-1:0]   bt_grp = '0;     // 该预测随哪个组起点下传
  logic [VA_W-1:0]   bt_tgt = '0;

  always_comb begin
    f1_valid = fetch_en;
    f1_pc    = f3_redir_valid ? f3_redir_pc : next_pc_q;
    f1_bytes = (f1_pc[5:0] == 6'd0) ? 7'd64 : (7'd64 - {1'b0, f1_pc[5:0]});
    f1_bt    = fetch_en && (bt_grp != '0) && (next_pc_q == bt_grp);
    f1_bpc   = bt_pc;
    f1_btgt  = bt_tgt;
  end

  function automatic logic [VA_W-1:0] line_next(input [VA_W-1:0] pc);
    line_next = {(pc[VA_W-1:6] + 1'b1), 6'b0};
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n)                       next_pc_q <= '0;
    else if (f3_redir_valid)          next_pc_q <= line_next(f3_redir_pc);
    else if (fetch_en && f1_ready)
      // f1_bt 只在 bt_grp 那一组有效：预测 taken 时下一组起点 = 预测目标（可能是行中部）
      next_pc_q <= f1_bt ? bt_tgt : line_next(f1_pc);
  end

  task automatic do_reset();
    rst_n = 1'b0;
    fetch_en = 1'b0;
    pipe_flush = 1'b0;
    ibuf_wr_ready = 1'b1;
    bt_grp = '0; bt_pc = '0; bt_tgt = '0; f3_busy = 1'b0;
    for (int k = 0; k < NF3; k++) begin
      t_line[k] = '0; t_dir[k] = '0; t_tgt[k] = '0;
      t_mask[k] = '0; t_slot[k] = '0;
    end
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  task automatic run_from(input [VA_W-1:0] pc, input int n);
    next_pc_q = pc;
    fetch_en  = 1'b1;
    repeat (n) @(negedge clk);
    fetch_en  = 1'b0;
    repeat (6) @(negedge clk);
  endtask

  task automatic clear_pipe();
    pipe_flush = 1'b1;
    @(negedge clk);
    pipe_flush = 1'b0;
    @(negedge clk);
  endtask

  // F3 表项：单块 taken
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

  // =========================================================================
  // 用例
  // =========================================================================
  initial begin
    logic [31:0]     inst;
    logic [1:0]      len;
    bit              ptk;
    logic [VA_W-1:0] ptg;
    logic [511:0]    l;
    int              n0;
    int              r0;

    do_reset();

    // -------------------- T2: 行尾跨 64 B 拼接 --------------------
    // 行 A = L0：普通 4 B 指令，但在 0x3e 放一个 32 bit 指令的低半
    //   （0x0BADF013 的 bit[1:0]=11 → 32 bit；低半 = 0xF013）
    // 行 A 的内容：所有半字 0x0013（4 B NOP），0x3e 处 0xF013
    //   ⇒ 0x203a/0x203c 是 2 B？0x00000013 在 0x203a 处按 4 B 解码（[1:0]=11），
    //   会把 0x203e 吞掉。所以行 A 的 0x3a 起必须是 2 B 指令：放 0x0001（RVC NOP）。
    l = '0;
    // `jal x0,0`：F3 决策校验要求被预测 PC 是真控制转移指令（见 f3_insn_is_ctrl）
    for (int i = 0; i < 16; i++) l[i*32 +: 32] = 32'h0000_006f;
    // 半字下标 29,30 (0x3a,0x3c) = 0x0001（2 B NOP），31 (0x3e) = 0xF013
    l[29*16 +: 16] = 16'h0001;
    l[30*16 +: 16] = 16'h0001;
    l[31*16 +: 16] = 16'hF013;
    preload_line_raw(L0, l);
    // 行 B = L1：半字 0 = 0x0BAD（拼接高半），其余 2 B NOP
    l = '0;
    for (int i = 0; i < 32; i++) l[i*16 +: 16] = 16'h0001;
    l[0 +: 16] = 16'h0BAD;
    preload_line_raw(L1, l);

    rec_n = 0; stitch_cnt = 0;
    run_from(39'h8000_203a, 12);
    check(stitch_cnt == 1, "T2: exactly one rvc-stitch pulse");
    check(count_pc(39'h8000_203a) == 1, "T2: 0x203a delivered once");
    check(count_pc(39'h8000_203c) == 1, "T2: 0x203c delivered once");
    // 半条指令绝不能单独交付；拼接后的整条只交付一次（由下一行组交付）
    check(count_pc(39'h8000_203e) == 1, "T2: crossing inst 0x203e delivered exactly once");
    check(find_rec(39'h8000_203e, inst, len, ptk, ptg), "T2: 0x203e record exists");
    check(inst == 32'h0BAD_F013, "T2: stitched inst = {lineB[0], lineA[0x3e]}");
    check(len == 2'd0, "T2: stitched inst len = 4 B");
    check(count_pc(39'h8000_2042) == 1, "T2: 0x2042 (after the stitched inst) delivered once");
    $display("  [T2] stitch@0x203e inst=%08x len=%0d entries=%0d", inst, len, rec_n);
    clear_pipe();

    // -------------------- T2b: 行中部 taken 分支 + 其后指令跨 64 B 边界 --------
    // 同一对行：组起点 0x203a（行中部），预测 taken 分支就在组起点 0x203a，
    // 而顺序后继 0x203c/0x203e 里 0x203e 是跨行指令。截断必须在分支自身之后
    // 收尾：不许交付 0x203c、也不许为 0x203e 造 stitch（否则半条指令进 ibuf，
    // 且"跨行指令永不退休"）。
    rec_n = 0; stitch_cnt = 0;
    bt_grp = 39'h8000_203a;
    bt_pc  = 39'h8000_203a;
    bt_tgt = 39'h8000_2080;
    run_from(39'h8000_203a, 12);
    check(stitch_cnt == 0, "T2b: no stitch created behind a taken branch");
    check(count_pc(39'h8000_203a) == 1, "T2b: branch 0x203a delivered once");
    check(find_rec(39'h8000_203a, inst, len, ptk, ptg), "T2b: 0x203a record exists");
    check(ptk == 1'b1, "T2b: branch carries ptaken=1");
    check(ptg == 39'h8000_2080, "T2b: branch carries ptarget");
    check(count_range(39'h8000_203c, 39'h8000_203f) == 0,
          "T2b: nothing delivered after the branch (0x203c..0x203f)");
    $display("  [T2b] stitches=%0d after-branch entries=%0d", stitch_cnt,
             count_range(39'h8000_203c, 39'h8000_203f));
    bt_grp = '0; bt_pc = '0; bt_tgt = '0;
    clear_pipe();

    // -------------------- T1: F3 "无意见" 快照不得覆盖 F1 截断点 --------------------
    // 行 M0 全 NOP；F1 组从 M0 起，预测 taken@M0+0x0c → M0+0x20（行中部）。
    // F3 快照对齐但 mask=0（表外组）⇒ sel=0：F3 对截断点没有意见。
    // 关键条件是"对齐拍 F4 里还有上一组"（`f3_lat_q` 的锁存条件），所以先让
    // 0x2fc0 的前一组连续流入，M0 的对齐拍自然与它的 F4 装载重叠。
    preload_line_raw(39'h8000_2fc0, nop_line());
    preload_line_raw(M0, nop_line());
    preload_line_raw(M1, nop_line());
    preload_line_raw(X0, nop_line());
    preload_line_raw(X1, nop_line());

    rec_n = 0; r0 = redir_n;
    ibuf_wr_ready = 1'b1;
    bt_grp = M0;
    bt_pc  = M0 + 39'h0c;
    bt_tgt = M0 + 39'h20;
    run_from(39'h8000_2fc0, 30);

    check(redir_n == r0, "T1: no F3 redirect (F3 has no trusted branch)");
    check(count_range(M0, M0 + 39'h0f) == 4,
          "T1: line M0 truncated at the F1 branch (4 insts 0x00..0x0c)");
    check(count_range(M0 + 39'h10, M0 + 39'h1f) == 0,
          "T1: wrong-path 0x3010..0x301f never delivered");
    check(find_rec(M0 + 39'h0c, inst, len, ptk, ptg), "T1: branch 0x300c delivered");
    check(ptk == 1'b1, "T1: branch carries ptaken=1");
    check(ptg == M0 + 39'h20, "T1: branch carries ptarget = 0x3020");
    check(count_range(M0 + 39'h20, M0 + 39'h3f) == 8,
          "T1: mid-line target group 0x3020..0x303f delivered exactly once");
    check(count_pc(M0 + 39'h20) == 1, "T1: 0x3020 not duplicated");
    $display("  [T1] redirs=%0d 0x00-0x0f=%0d 0x20-0x3f=%0d",
             redir_n - r0, count_range(M0, M0 + 39'h0f),
             count_range(M0 + 39'h20, M0 + 39'h3f));
    bt_grp = '0; bt_pc = '0; bt_tgt = '0;
    clear_pipe();

    // -------------------- T3: F3 预测落在非指令边界 ⇒ 决策校验过滤 ------------
    // 行 M0 是 4 B 指令序列；F3 说 taken@0x3036（0x3034 这条 4 B 指令的半字处）。
    // fetch_pipe 的 `f3_insn_is_ctrl` 要求被预测 PC 上确实是控制转移指令，
    // 该非法预测被过滤 ⇒ 组顺序交付到行尾、不截断、不改道。
    rec_n = 0; r0 = redir_n;
    set_f3(0, M0, 3, 3, M1 + 39'h08);    // 块 D, halfword off=3 → 0x3036（半条指令处）
    bt_grp = '0; bt_pc = '0;
    run_from(M0, 12);
    check(count_range(M0, M0 + 39'h3f) == 16,
          "T3: non-boundary F3 prediction filtered (whole line delivered)");
    check(redir_n == r0, "T3: no redirect for a non-boundary prediction");
    check(count_pc(M0 + 39'h36) == 0, "T3: 0x3036 (mid-instruction) never delivered");
    $display("  [T3] 0x00-0x3f=%0d redirs=%0d",
             count_range(M0, M0 + 39'h3f), redir_n - r0);
    clear_pipe();

    // -------------------- T4: F3 改道只作废更年轻的组（I-55）------------------
    // 形状与 CoreMark 0x1b00 洞完全一致：
    //   * 行 P0（0x5000）16 条 4 B NOP：一组装不下，分 12 + 4 两拍交付；
    //   * 行 P1（0x5040）的 F3 快照判定 taken@0x5048 → P2（0x5100），F1 对 P1 的
    //     预测是 not-taken ⇒ need_redir=1，改道挂起；
    //   * 挂起期间 P0 的**组后半**还在交付。旧实现在 "有组完成" 的下一拍就发作废
    //     （不区分是哪一组），而此刻 F3 里还是 P1 自己、它的第一块还没进 F4：
    //     `f3_kill_id` 指向 P1 → 整组 0x5040..0x5048 被作废、pc 直接跳到 0x5100。
    preload_line_raw(P0, nop_line());
    preload_line_raw(P1, nop_line());
    preload_line_raw(39'h8000_5080, nop_line());
    preload_line_raw(P2, nop_line());
    preload_line_raw(39'h8000_5140, nop_line());

    rec_n = 0; r0 = redir_n;
    set_f3(0, P1, 0, 4, P2);            // 半字偏移 4 → P1+0x08；块 0 taken
    run_from(P0, 30);

    check(count_range(P0, P0 + 39'h3f) == 16,
          "T4: predecessor line delivered in full (12 + 4)");
    check(count_pc(P1 + 39'h00) == 1, "T4: successor 0x5040 delivered once");
    check(count_pc(P1 + 39'h04) == 1, "T4: successor 0x5044 delivered once");
    check(count_pc(P1 + 39'h08) == 1, "T4: F3 branch inst 0x5048 delivered once");
    check(find_rec(P1 + 39'h08, inst, len, ptk, ptg), "T4: 0x5048 record exists");
    check(ptk == 1'b1, "T4: F3 branch carries ptaken=1");
    check(ptg == P2, "T4: F3 branch carries ptarget = 0x5100");
    check(count_range(P1 + 39'h0c, P1 + 39'h3f) == 0,
          "T4: nothing past the F3 truncation delivered");
    check(redir_n == r0 + 1, "T4: exactly one F3 redirect");
    check(count_pc(P2) == 1, "T4: redirect target 0x5100 delivered once");
    $display("  [T4] P0=%0d P1(0x00..0x08)=%0d tail=%0d redirs=%0d",
             count_range(P0, P0 + 39'h3f), count_range(P1, P1 + 39'h0b),
             count_range(P1 + 39'h0c, P1 + 39'h3f), redir_n - r0);
    clear_pipe();

    $display("TB f3_stitch: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_f3_stitch failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_f3_stitch timeout");
  end
endmodule
