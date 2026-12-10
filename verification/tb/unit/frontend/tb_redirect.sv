// tb_redirect.sv — openpif_fetch_top 重定向目标不丢失（B1）
//
// 场景：顺序取指跑到 0x8000_0080 附近（0x180 行**从未取过**），E1 重定向到
//       0x8000_0184（行中部、且该行尚未回填），要求：
//   1) 重定向后的**第一个**交付 uop 就是 0x184（不是 0x180 行首，更不是 0x1C0）；
//   2) 0x180 行从未在重定向前被取过（保证不是"旧记录"碰巧相等）；
//   3) 取指从 0x184 连续推进到 0x1BF，然后 0x1C0 —— 目标组完整进入流水；
//   4) 重定向后唯一的行请求是目标行 0x180（证明请求的 PC 就是目标，而非 target+64）。
`timescale 1ns/1ps

module tb_redirect;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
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

  localparam logic [VA_W-1:0] BASE    = 39'h8000_0000;
  localparam logic [VA_W-1:0] TARGET  = 39'h8000_0184;   // 行中部 + 未取过的行
  localparam logic [VA_W-1:0] TGT_LINE= 39'h8000_0180;

  // ---- DUT 端口 ----
  logic fe_redirect_valid = 1'b0;
  logic [VA_W-1:0] fe_redirect_pc = '0;
  logic [BR_ID_W-1:0] fe_redirect_br_id = '0;
  logic [2:0] fe_redirect_way = '0;
  logic trap_redirect_valid = 1'b0;
  logic [VA_W-1:0] trap_redirect_pc = '0;
  logic fe_fence_i_flush = 1'b0;

  logic [2:0] ftq_alloc_id;
  logic       ftq_alloc_ready;
  logic       ftq_alloc_valid;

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

  logic dec_ready = 1'b1;
  logic [CORE_WIDTH-1:0] dec_valid;
  logic [CORE_WIDTH-1:0][VA_W-1:0] dec_pc;
  logic [CORE_WIDTH-1:0][31:0] dec_inst;
  logic [CORE_WIDTH-1:0][1:0] dec_len;
  logic [CORE_WIDTH-1:0][1:0] dec_uop;
  logic [CORE_WIDTH-1:0][2:0] dec_ftq;
  logic [CORE_WIDTH-1:0][5:0] dec_pred;
  logic [CORE_WIDTH-1:0] dec_exc_valid;
  logic [CORE_WIDTH-1:0][4:0] dec_exc_cause;

  logic loop_hit;
  logic [LOOP_RD_PORTS-1:0] loop_valid;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] loop_pc;
  logic [LOOP_RD_PORTS-1:0][31:0] loop_inst;
  logic [LOOP_RD_PORTS-1:0][1:0] loop_len;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] loop_next_pc;

  fetch_pkt_t fetch_pkt;
  logic fe_fetch_valid;
  logic [VA_W-1:0] fe_fetch_pc;
  logic fe_fetch_stall;
  logic fe_exc_valid;
  logic [4:0] fe_exc_cause;
  logic [VA_W-1:0] fe_exc_tval;
  logic [VA_W-1:0] fe_exc_pc;
  logic fe_cer_valid;
  logic [1:0] fe_cer_type;
  logic [2:0] fe_cer_way;
  logic [6:0] fe_cer_index;
  logic [3:0] pmu_f2id;
  logic [3:0] pmu_stall;
  logic fe_bpu_redirect;
  logic [BR_ID_W-1:0] fe_bpu_redirect_br_id;
  logic pmu_evt_valid;
  logic [3:0] pmu_evt_id;

  openpif_fetch_top dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .boot_pc_i (RESET_VEC[VA_W-1:0]),
      .fe_redirect_valid_i (fe_redirect_valid), .fe_redirect_pc_i (fe_redirect_pc),
      .fe_redirect_br_id_i (fe_redirect_br_id), .fe_redirect_way_i (fe_redirect_way),
      .trap_redirect_valid_i (trap_redirect_valid), .trap_redirect_pc_i (trap_redirect_pc),
      .fe_fence_i_flush_i (fe_fence_i_flush),
      // I-593：未使用 cacheop/行类脉冲的单测：显式接 0（端口无默认值）
      .fe_icmo_line_flush_i (1'b0),
      .l1i_cmo_req_i (1'b0), .l1i_cmo_op_i (2'b00), .l1i_cmo_va_i ('0), .l1i_cmo_done_o (),
      .fe_sfence_flush_i  (1'b0),   // 映射变更：本 TB 不覆盖 sfence（见 frontend.md §6）
      .fe_mhint_lpe_i (1'b1), .fe_mhint_iwpe_i (1'b1), .fe_mhint_ipld_i (1'b1),
      .ftq_alloc_id_i (ftq_alloc_id), .ftq_alloc_ready_i (ftq_alloc_ready),
      .ftq_alloc_valid_o (ftq_alloc_valid),
      .bpu_pred_valid_i (1'b0), .bpu_pred_taken_i (1'b0),
      .bpu_pred_pc_i ('0), .bpu_pred_target_i ('0),
      .bpu_pred_rvc_i (1'b0),   // I-201：本 TB 不驱动 BPU 预测
      .bpu_pred_way_i ('0), .bpu_pred_br_id_i ('0),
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
      .dec_ready_i (dec_ready),
      .dec_acc_num_i (dec_ready ? 3'd6 : 3'd0),
      .dec_valid_o (dec_valid), .dec_pc_o (dec_pc), .dec_inst_o (dec_inst),
      .dec_len_o (dec_len), .dec_uop_cnt_o (dec_uop), .dec_ftq_id_o (dec_ftq),
      .dec_pred_o (dec_pred),
      .dec_exc_valid_o (dec_exc_valid), .dec_exc_cause_o (dec_exc_cause),
      .loop_hit_o (loop_hit), .loop_valid_o (loop_valid), .loop_pc_o (loop_pc),
      .loop_inst_o (loop_inst), .loop_len_o (loop_len), .loop_next_pc_o (loop_next_pc),
      .fe_fetch_pkt_o (fetch_pkt),
      .fe_fetch_valid_o (fe_fetch_valid), .fe_fetch_pc_o (fe_fetch_pc),
      .fe_fetch_stall_o (fe_fetch_stall),
      .fe_fetch_exc_valid_o (fe_exc_valid), .fe_fetch_exc_cause_o (fe_exc_cause),
      .fe_fetch_exc_tval_o (fe_exc_tval), .fe_fetch_exc_pc_o (fe_exc_pc),
      .fe_cer_valid_o (fe_cer_valid), .fe_cer_type_o (fe_cer_type),
      .fe_cer_way_o (fe_cer_way), .fe_cer_index_o (fe_cer_index),
      .pmu_fe_f2id_o (pmu_f2id), .pmu_fe_stall_o (pmu_stall),
      .fe_bpu_redirect_o (fe_bpu_redirect),
      .fe_bpu_redirect_br_id_o (fe_bpu_redirect_br_id),
      .pmu_fe_evt_valid_o (pmu_evt_valid), .pmu_fe_evt_id_o (pmu_evt_id)
  );

  // ---- FTQ（真实模块：id 的唯一来源）----
  logic [2:0] ftq_oldest_id;
  logic       ftq_oldest_valid;
  openpif_ftq u_ftq (
      .clk_i (clk), .rst_n_i (rst_n),
      .alloc_valid_i (ftq_alloc_valid), .alloc_ready_o (ftq_alloc_ready),
      .alloc_pc_i (fe_fetch_pc), .alloc_size_i (7'd64), .alloc_meta_i (16'd0),
      .alloc_id_o (ftq_alloc_id), .alloc_fire_o (),
      .rel_valid_i (ftq_oldest_valid), .rel_id_i (ftq_oldest_id), .rel_hit_o (),
      .ibuf_id_i (3'd0), .ibuf_valid_o (), .ibuf_pc_o (), .ibuf_size_o (), .ibuf_meta_o (),
      .ren_id_i (3'd0), .ren_valid_o (), .ren_pc_o (), .ren_size_o (), .ren_meta_o (),
      // I-25 新增口（本 TB 不测 BPU 快照）：回填恒无效、E1 查询恒 id0
      .meta_upd_valid_i (1'b0), .meta_upd_id_i (3'd0), .meta_upd_i ('0),
      .e1_id_i (3'd0), .e1_valid_o (), .e1_meta_o (),
      .redir_valid_i (fe_redirect_valid), .redir_id_i (3'd0),
      .redir_stale_o (), .redir_kill_cnt_o (),
      .flush_all_i (trap_redirect_valid | fe_fence_i_flush),
      .count_o (), .empty_o (), .full_o (),
      .oldest_id_o (ftq_oldest_id), .oldest_valid_o (ftq_oldest_valid)
  );

  // ---- ITLB stub：恒命中，pa = va ----
  assign itlb_resp_valid = 1'b1;
  assign itlb_ppn   = itlb_req_va[PA_W-1:12];
  assign itlb_perm  = 3'b100;
  assign itlb_fault = 2'd0;
  assign itlb_attr  = 6'd0;

  task automatic fill_line(input [VA_W-1:0] va, input [511:0] data);
    fill_tag_we   = 1'b1;
    fill_tag_addr = {3'd0, va[12:6]};
    fill_tag_data = {va[PA_W-1:BLK_W+L1I_IDX_W], 1'b1};
    fill_data_we   = 1'b1;
    fill_data_addr = {3'd0, va[12:6]};
    fill_data      = data;
    fill_strb      = '1;
    @(negedge clk);
    fill_tag_we  = 1'b0;
    fill_data_we = 1'b0;
  endtask

  // ---- L1I/MSHR stub：每次行请求后 2 拍回填整行 NOP ----
  logic [511:0] line_nop;
  initial begin
    line_nop = '0;
    for (int i = 0; i < 16; i++) line_nop[i*32 +: 32] = 32'h0000_0013;
    wait (rst_n === 1'b1);
    forever begin
      @(posedge clk);
      if (l1i_req_valid && l1i_req_ready) begin
        logic [VA_W-1:0] pa;
        pa = 39'(l1i_req_pa);
        repeat (2) @(negedge clk);
        fill_line(pa, line_nop);
      end
    end
  end

  // ---- 交付观察：重定向之后的第一条/全部 uop PC ----
  logic           post_q = 1'b0;       // 已发生重定向
  logic           first_seen = 1'b0;
  logic [VA_W-1:0] first_pc;
  localparam int MAXR = 256;
  logic [VA_W-1:0] post_pc [MAXR];
  int post_n = 0;
  logic           pre_line_seen = 1'b0;   // 重定向前是否取过目标行
  logic [PA_W-1:0] req_pa_q = '0;
  int             req_n_post = 0;
  time            t_redir = 0;
  time            t_first = 0;

  always_ff @(posedge clk) begin
    if (rst_n) begin
      // 交付记录
      if (dec_ready) begin
        for (int i = 0; i < CORE_WIDTH; i++) begin
          if (dec_valid[i]) begin
            if (post_q && !first_seen && i == 0) begin
              first_pc   <= dec_pc[0];
              first_seen <= 1'b1;
              t_first    <= $time;
            end
            if (post_q && (post_n + i) < MAXR) post_pc[post_n + i] <= dec_pc[i];
          end
        end
        if (post_q) post_n <= post_n + $countones(dec_valid);
      end
      // 目标行在重定向前是否被取过（按 F1 PC 观察）
      if (!post_q && fe_fetch_valid && fe_fetch_pc[VA_W-1:6] == TGT_LINE[VA_W-1:6])
        pre_line_seen <= 1'b1;
      // 重定向后的行请求
      if (post_q && l1i_req_valid && l1i_req_ready && req_n_post == 0)
        req_pa_q <= l1i_req_pa;
      if (post_q && l1i_req_valid && l1i_req_ready) req_n_post <= req_n_post + 1;
    end
  end

  initial begin
    logic [511:0] line;
    line = '0;
    for (int i = 0; i < 16; i++) line[i*32 +: 32] = 32'h0000_0013;

    repeat (2) @(posedge clk);
    @(negedge clk);
    // 预装 reset 向量起的 4 个 64 B 行（0x000/0x040/0x080/0x0C0）；
    // 目标行 0x180 **故意不装**，让 miss 路径证明请求的是目标行。
    for (int i = 0; i < 4; i++) fill_line(BASE + 39'(i * 64), line);
    @(negedge clk);
    rst_n = 1'b1;

    // ---- 跑到 0x080 附近（目标行尚未取过）----
    begin
      int guard = 0;
      while (!(fe_fetch_valid && fe_fetch_pc[VA_W-1:6] == (BASE + 39'h80) >> 6) && guard < 400) begin
        @(negedge clk);
        guard++;
      end
      check(guard < 400, "fetch stream reached 0x80 before redirect");
    end
    check(pre_line_seen === 1'b0, "target line 0x180 was never fetched before redirect");

    // ---- 重定向到 0x184（单拍脉冲）----
    @(negedge clk);
    fe_redirect_valid = 1'b1;
    fe_redirect_pc    = TARGET;
    fe_redirect_br_id = 2'd2;
    post_q            = 1'b1;
    t_redir           = $time;
    #0.1;
    // N-03: 重定向的 checkpoint 标签必须与 PC 同拍送到 BPU 恢复口（frontend.md §8），
    // 并作为 FE_REDIRECT（id 9）事件出现在 PMU 流上（§11）。
    check(fe_bpu_redirect === 1'b1, "BPU checkpoint-restore strobe in the redirect cycle");
    check(fe_bpu_redirect_br_id == 2'd2, "redirect br_id forwarded to the BPU");
    check(pmu_evt_valid === 1'b1 && pmu_evt_id == 4'd9, "PMU FE_REDIRECT event on the redirect");
    @(negedge clk);
    fe_redirect_valid = 1'b0;
    #0.1;
    check(fe_bpu_redirect === 1'b0, "BPU checkpoint-restore strobe is a single-cycle pulse");

    // ---- 等待目标行回填并交付 ----
    repeat (40) @(negedge clk);

    check(first_seen === 1'b1, "a group is delivered after the redirect");
    check(first_pc == TARGET, "first post-redirect uop pc == redirect target (0x184)");
    check(post_pc[0] == TARGET, "first delivered uop is the mid-line target");
    // 目标组内 0x184..0x1BC 连续（每条 4 B，共 15 条），下一组从 0x1C0 起
    begin
      bit contig;
      contig = 1'b1;
      for (int i = 0; i < 15; i++)
        if (post_pc[i] != TARGET + 39'(i * 4)) contig = 1'b0;
      check(contig, "target group delivers 0x184..0x1BC contiguously");
      check(post_pc[15] == TGT_LINE + 39'h40, "next group starts at 0x1C0");
    end
    check(req_pa_q == {TGT_LINE[PA_W-1:6], 6'b0},
          "post-redirect row request targets the target line (0x180)");

    $display("  [B1] redirect t=%0t, first post-redirect pc=0x%h (t=%0t), first row req pa=0x%h, groups=%0d",
             t_redir, first_pc, t_first, req_pa_q, post_n);
    $display("TB redirect: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_redirect failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_redirect timeout");
  end
endmodule
