// tb_fetch_a3.sv — openpif_fetch_pipe 的 FE_ALIGN_STAGES=3（TS-21 三级拆分）窄验证 TB
//
// 与 tb_fetch_align 同一 harness（L1I stub + 同样的 A-F 判据），差别只有两点：
//   1. DUT 用参数覆盖 `.FE_ALIGN_STAGES(2'd3)`：F2 = bmap+rank_lo（s2a 寄存）→
//      s2b 拍 rank_hi+fe_sel → F3 拍 emit。判据不变 ⇒ 3 档的组对齐/拼接/截断/
//      带宽必须与 2 档逐拍一致（同一组数据、同一条交付流）。
//   2. 超时/报错文本里的名字不同。
// 参数覆盖走模块 parameter（generate 臂在模块作用域比较 FE_ALIGN_STAGES），无需
// `OPENPIF_CFG_FE_ALIGN_STAGES` 注入宏；run.sh 用与 tb_fetch_align 相同的源列表。
//
// 覆盖：RVC 占满 64 B 组的分 2 拍交付（12 条上限）、32 bit 指令跨 64 B 组边界的
//       拼接（stitch）、组内预测 taken 分支截断、未对齐起点对齐、FETCH_INST 计数。
//
// L1I/I-TLB stub：tag/data 宏用 `l1i_fill_*` 预装；ITLB 恒命中（pa = va）。
`timescale 1ns/1ps

module tb_fetch_a3;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  localparam int WORDS = 1024;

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
  logic f1_valid = 1'b0;
  logic [VA_W-1:0] f1_pc = '0;
  logic [2:0] f1_ftq = '0;
  logic [2:0] f1_way = '0;
  logic f1_loop_hit = 1'b0;
  logic [6:0] f1_bytes = 7'd64;
  logic f1_bt = 1'b0;
  logic [VA_W-1:0] f1_bpc = '0;
  logic [VA_W-1:0] f1_btpc = '0;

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

  openpif_fetch_pipe #(
      .FE_ALIGN_STAGES(2'd3)   // TS-21：三级拆分（F2a bmap+rank_lo / F2b rank_hi+sel / F3 emit）
  ) dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .f1_valid_i (f1_valid), .f1_pc_i (f1_pc), .f1_ftq_id_i (f1_ftq),
      .f1_way_pred_i (f1_way), .f1_loop_hit_i (f1_loop_hit),
      .f1_bytes_valid_i (f1_bytes), .f1_branch_taken_i (f1_bt),
      .f1_branch_pc_i (f1_bpc),
      .f1_branch_target_i (f1_btpc),
      .f3_pred_valid_i (bpu_vld_d2),
      .f3_pred_pc_i  (bpu_idx_d2),
      .f3_dir_i      (bpu_dir_d2),
      .f3_target_i   (bpu_tgt_d2),
      .f3_br_mask_i  (bpu_brmask_d2),
      .f3_br_slots_i (bpu_slots_d2),
      .f3_busy_i     (1'b0),
      .f3_pred2_valid_i  (1'b0),
      .f3_pred2_pc_i     ('0),
      .f3_pred2_target_i ('0),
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
      .flush_i (1'b0), .f1_ready_o (f1_ready), .stall_o (stall),
      .stall_code_o (stall_code), .way_replay_o (way_replay),
      .itlb_miss_o (itlb_miss), .icache_miss_o (icache_miss),
      .rvc_stitch_o (rvc_stitch), .page_cross_o (page_cross),
      .fe_cer_valid_o (fe_cer_valid), .fe_cer_type_o (fe_cer_type),
      .fe_cer_way_o (fe_cer_way), .fe_cer_index_o (fe_cer_index),
      .pmu_f2id_o (pmu_f2id)
  );

  // ---- I-TLB stub：恒命中、pa = va ----
  assign itlb_resp_valid = itlb_req_valid;
  assign itlb_ppn   = itlb_req_va[PA_W-1:12];
  assign itlb_perm  = 3'b100;
  assign itlb_fault = 2'd0;
  assign itlb_attr  = 6'd0;


  // ---- BPU 模型（2 拍延迟影子 + I-57b 索引跟随）---------------------------
  // 每个被索引的组产生一条 taken 预测：块 1（offset 16-31）里的分支，
  // 目标 = 组基址 + 32。用于验证 F3 快照消费相位（taken_pred / mispredict）。
  // 简化：每个组独立预测，2 拍后作为 f3_pred_* 输出。
  logic [VA_W-1:0] bpu_idx;          // 当前 F1 馈入的组行基址（I-57b 跟随）
  logic [VA_W-1:0] bpu_idx_d1, bpu_idx_d2;
  logic             bpu_vld_d1, bpu_vld_d2;

  // I-57b：索引跟随 F2 hold
  logic             bpu_f2_hold;
  logic [VA_W-1:0] bpu_f2_pc;
  bit bpu_pred_on = 1'b0;  // 预测开关（test A-F 关闭，test G 打开）
  logic [VA_W-1:0] bpu_pred_tgt = 39'd32; // 目标偏移（相对组基址）

  // 组合预测：对当前索引的组，在 offset 16 处放一条 taken（块 1 第一条指令）
  // 目标 = idx + 32（跳到块 2 = 下一组）
  logic [1:0][15:0] bpu_brmask_c;
  logic [3:0]       bpu_dir_c;
  logic [3:0][VA_W-1:0] bpu_tgt_c;
  logic [3:0][1:0]  bpu_slots_c;

  // 当前索引的组合
  logic [VA_W-1:0] bpu_idx_comb;
  always_comb begin
    if (bpu_f2_hold && (bpu_f2_pc[5:0] != 6'd0))
      bpu_idx_comb = {bpu_f2_pc[VA_W-1:6], 6'b0};
    else if (f1_valid)
      bpu_idx_comb = {f1_pc[VA_W-1:6], 6'b0};
    else
      bpu_idx_comb = bpu_idx_d1; // 无新组时保持
  end
  assign bpu_idx = bpu_idx_comb;

  // 块 1 分支掩码：offset 16 = block 1, bit 0 of the 8-bit sub-block
  // f3_pick: bm[b[1]][(b[0]*8) +: 8] for block b. Block 1 => bank 0, bits 8..15.
  // Branch at offset 16 => block 1, first RVC => bit 0 of block 1's sub-block
  // => bank 0, bit 8+0 = bit 8.
  always_comb begin
    bpu_brmask_c = '{default: '0};
    bpu_dir_c    = '0;
    bpu_tgt_c    = '{default: '0};
    bpu_slots_c  = '{default: '0};
    if (bpu_pred_on) begin
      bpu_brmask_c[0][8] = 1'b1;  // block 1, offset 16
      bpu_dir_c[1]   = 1'b1;      // block 1 taken
      bpu_tgt_c[1]   = bpu_idx_comb + bpu_pred_tgt;
      bpu_slots_c[1] = 2'd1;
    end
  end

  // 2 拍延迟链
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      bpu_idx_d1  <= '0;  bpu_idx_d2  <= '0;
      bpu_vld_d1  <= 1'b0; bpu_vld_d2 <= 1'b0;
    end else begin
      bpu_idx_d1  <= bpu_idx;
      bpu_idx_d2  <= bpu_idx_d1;
      bpu_vld_d1  <= f1_valid | bpu_f2_hold;
      bpu_vld_d2  <= bpu_vld_d1;
    end
  end

  // BPU 输出 = 2 拍前的影子（与 o_f3_* 同拍）
  // 块掩码/方向/目标也在 2 拍前计算（用 bpu_idx_d1 而不是 bpu_idx_comb）
  logic [1:0][15:0] bpu_brmask_d2;
  logic [3:0]       bpu_dir_d2;
  logic [3:0][VA_W-1:0] bpu_tgt_d2;
  logic [3:0][1:0]  bpu_slots_d2;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      bpu_brmask_d2 <= '{default: '0}; bpu_dir_d2 <= '0;
      bpu_tgt_d2 <= '{default: '0};    bpu_slots_d2 <= '{default: '0};
    end else begin
      bpu_brmask_d2 <= bpu_brmask_c;
      bpu_dir_d2    <= bpu_dir_c;
      bpu_tgt_d2    <= bpu_tgt_c;
      bpu_slots_d2  <= bpu_slots_c;
    end
  end

    // ---- 写集合观察 ----
  localparam int MAXREC = 256;
  logic [VA_W-1:0] rec_pc   [MAXREC];
  logic [31:0]     rec_inst [MAXREC];
  logic [1:0]      rec_len  [MAXREC];
  int rec_n = 0;

  always_ff @(posedge clk) begin
    if (rst_n && ibuf_wr_valid && ibuf_wr_ready) begin
      for (int i = 0; i < FETCH_INST; i++) begin
        if (i < int'(ibuf_wr_cnt)) begin
          rec_pc[rec_n + i]   <= ibuf_wr_pc[i];
          rec_inst[rec_n + i] <= ibuf_wr_inst[i];
          rec_len[rec_n + i]  <= ibuf_wr_len[i];
        end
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

  task automatic set_hw(input int off, input logic [15:0] v);
    // 由调用方在局部 data 变量上操作
  endtask

  task automatic do_reset();
    rst_n = 1'b0;
    f1_valid = 1'b0; f1_bt = 1'b0; f1_loop_hit = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  // 发一个取指组并等排空
  task automatic fetch_group(input [VA_W-1:0] pc, input bit bt, input [VA_W-1:0] bpc,
                              input [VA_W-1:0] btpc = '0);
    f1_valid = 1'b1;
    f1_pc    = pc;
    f1_bt    = bt;
    f1_bpc   = bpc;
    f1_btpc  = btpc;
    f1_bytes = (pc[5:0] == 6'd0) ? 7'd64 : (7'd64 - {1'b0, pc[5:0]});
    @(negedge clk);
    f1_valid = 1'b0;
    f1_bt    = 1'b0;
    repeat (12) @(negedge clk);
  endtask

  initial begin
    logic [511:0] line;
    do_reset();

    // ---- A: 32 条 RVC 占满 64 B 组 → 12/12/8 三拍交付 ----
    line = '0;
    for (int i = 0; i < 32; i++) line[i*16 +: 16] = 16'h0001;   // C.NOP
    preload_line(39'h8000_0000, line);
    rec_n = 0;
    fetch_group(39'h8000_0000, 1'b0, '0);
    check(rec_n == 32, "RVC group delivers 32 instructions");
    check(rec_pc[0] == 39'h8000_0000 && rec_pc[31] == 39'h8000_003e,
          "RVC pcs increment by 2");
    check(rec_len[0] == 2'd2 && rec_len[31] == 2'd2, "RVC len encoded as 2");
    check(rec_inst[5] == 32'h0000_0001, "RVC inst payload");

    // ---- B: 32 bit 指令跨 64 B 边界 → stitch ----
    line = '0;
    for (int i = 0; i < 31; i++) line[i*16 +: 16] = 16'h0001;   // 前 62 B 全 RVC
    line[62*8 +: 16] = 16'hEF13;                                // 跨行指令低半（[1:0]=11）
    preload_line(39'h8000_0040, line);
    begin
      logic [511:0] line2;
      line2 = '0;
      line2[0 +: 16] = 16'h1234;                                // 高半
      for (int i = 1; i < 32; i++) line2[i*16 +: 16] = 16'h0001;
      preload_line(39'h8000_0080, line2);
    end
    rec_n = 0;
    fetch_group(39'h8000_0040, 1'b0, '0);
    check(rec_n == 31, "first beat stops before the straddling instruction");
    check(rec_pc[30] == 39'h8000_0040 + 39'h3c, "last full RVC at offset 0x3c");
    fetch_group(39'h8000_0080, 1'b0, '0);
    // 交叉指令只占新行的前 2 B（偏移 0/1），其后偏移 2 处的 RVC 必须照常交付。
    check(rec_n == 63, "stitched instruction + remaining 31 insts of the line");
    check(rec_pc[32] == 39'h8000_0082, "first inst after the stitched one is at new line +2");
    check(rec_pc[31] == 39'h8000_0040 + 39'h3e, "stitched pc = first-half address");
    check(rec_inst[31] == 32'h1234_EF13, "stitched instruction payload");
    check(rec_len[31] == 2'd0, "stitched instruction len = 4 (encoded 0)");

    // ---- C: 组内预测 taken 分支截断 ----
    line = '0;
    for (int i = 0; i < 16; i++) line[i*32 +: 32] = 32'h0000_0013;
    preload_line(39'h8000_00c0, line);
    rec_n = 0;
    fetch_group(39'h8000_00c0, 1'b1, 39'h8000_00c8);
    check(rec_n == 3, "group truncated after the predicted-taken branch");
    check(rec_pc[2] == 39'h8000_00c8, "branch is the last delivered instruction");

    // ---- D: 未对齐起点 ----
    rec_n = 0;
    fetch_group(39'h8000_00d4, 1'b0, '0);
    check(rec_n == 11, "unaligned start delivers 64-0x14 bytes of insts");
    check(rec_pc[0] == 39'h8000_00d4, "unaligned start pc preserved");

    // ---- E: fetch_pkt 契约 ----
    check(fetch_pkt.pc[VA_W-1:6] == 39'h8000_00c0 >> 6, "fetch_pkt pc is the line base");

    // ---- F: F1/F2 带宽 —— F2 交出的同拍 F1 必须可进（无 bubble）----
    // 修复前 `f1_ready_o = !f2_valid_q`：F2 忙时即使本拍交出组也拒绝 F1，
    // 每组白丢一拍（32 B/拍）。这里直接检查那个交接拍，并验证两组都能交付。
    begin
      logic [511:0] l32;
      l32 = '0;
      for (int i = 0; i < 16; i++) l32[i*32 +: 32] = 32'h0000_0013;
      preload_line(39'h8000_1000, l32);
      preload_line(39'h8000_1040, l32);
      rec_n = 0;
      f1_valid = 1'b1;
      f1_pc    = 39'h8000_1000;
      f1_bytes = 7'd16;
      f1_bt    = 1'b0;
      @(negedge clk);                 // 本拍 posedge 把 G0 采入 F2
      check(f1_ready === 1'b1,
            "F1 ready in the cycle F2 hands off (no bandwidth bubble)");
      f1_pc = 39'h8000_1040;          // 同拍再进一组（G1）
      @(negedge clk);
      f1_valid = 1'b0;
      repeat (20) @(negedge clk);
      check(rec_n == 8, "both groups delivered (F1 accepted back-to-back)");
      $display("  [M1] f1_ready=1 in the F2 handoff cycle; groups delivered=%0d/2", rec_n / 4);
    end

    // ---- G: BPU 快照消费验证（3 档相位）-------------------------------
    // 每组 BPU 预测 taken @ offset 16（块 1 第一条 32 bit 指令），
    // target = idx + 32。期望：组在 offset 16 处截断，只交付 8 条。
    bpu_pred_on = 1'b1;
    begin
      logic [511:0] lg;
      lg = '0;
      for (int i = 0; i < 16; i++) lg[i*32 +: 32] = 32'h0000_0013;
      preload_line(39'h8000_2000, lg);
      preload_line(39'h8000_2040, lg);
      rec_n = 0;
      fetch_group(39'h8000_2000, 1'b1, 39'h8000_2010, 39'h8000_2020);
      check(rec_n == 5, "BPU: group truncated at predicted taken branch (5 insts)");
      if (rec_n > 0)
        check(rec_pc[rec_n-1] == 39'h8000_2010,
              "BPU: last delivered inst at offset 0x10 (the branch)");
    end

    $display("TB fetch_a3: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_fetch_a3 failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_fetch_a3 timeout");
  end
endmodule
