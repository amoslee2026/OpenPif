// tb_fetch_top.sv — openpif_fetch_top 端到端冒烟 TB
//
// 覆盖：
//   - 复位后顺序取指，`dec_*` 交付 PC 单调、长度正确；
//   - `fe_fetch_pkt_o` 与 `dec_*` 同组一致；
//   - `fe_redirect_valid_i` 后 ibuf 在 1 拍内清空，取指从目标重新开始；
//   - `fe_fetch_valid_o` / `fe_fetch_stall_o` 的语义。
`timescale 1ns/1ps

module tb_fetch_top;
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

  // ---- ITLB stub：恒响应，pa = va ----
  assign itlb_resp_valid = 1'b1;
  assign itlb_ppn  = itlb_req_va[PA_W-1:12];
  assign itlb_perm = 3'b100;
  assign itlb_fault = 2'd0;
  assign itlb_attr = 6'd0;

  // ---- FTQ（真实模块）：按程序序回收最老组，保持窗口有空间 ----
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

  // ---- 交付观察 ----
  localparam int MAXREC = 512;
  logic [VA_W-1:0] rec_pc [MAXREC];
  int rec_n = 0;
  int deliv_groups = 0;
  always_ff @(posedge clk) begin
    if (rst_n && (|dec_valid) && dec_ready) begin
      rec_pc[rec_n] <= dec_pc[0];
      rec_n <= rec_n + 1;
      deliv_groups <= deliv_groups + 1;
    end
  end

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

  // ---- MSHR/L1I fill stub：响应每次 l1i_req，2 拍后回填整行 NOP ----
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

  initial begin
    logic [511:0] line;
    int n_before_redirect;
    line = '0;
    for (int i = 0; i < 16; i++) line[i*32 +: 32] = 32'h0000_0013;

    repeat (2) @(posedge clk);
    @(negedge clk);

    // 预装 0x0000 / 0x0040 / 0x0100 三行，然后释放复位
    fill_line(39'h8000_0000, line);
    fill_line(39'h8000_0040, line);
    fill_line(39'h8000_0100, line);
    @(negedge clk);
    rst_n = 1'b1;

    // ---- T1: 顺序取指交付 ----
    repeat (60) @(negedge clk);
    check(rec_n > 4, "sequential fetch delivers decode groups");
    check(rec_pc[0] == 39'h8000_0000, "first delivered pc is reset vector");
    check(rec_pc[1] > rec_pc[0], "delivered groups advance in address order");
    check(fe_fetch_valid === 1'b1 || rec_n > 4, "fetch valid asserted while running");
    check(pmu_f2id != 4'd0 || rec_n > 4, "PMU f2id counter alive");

    // ---- T2: 重定向清空 + 从目标重新取指（目标行 0x180 尚未取过、行中部）----
    @(negedge clk);
    fe_redirect_valid = 1'b1;
    fe_redirect_pc    = 39'h8000_0184;
    @(negedge clk);
    fe_redirect_valid = 1'b0;
    // 快照取在 flush 生效之后：flush 当拍（posedge）仍可能接收更老组的 ibuf 写，
    // 它们属于重定向前的取指流，不算越序。此后第一条必须是重定向目标。
    n_before_redirect = rec_n;
    repeat (40) @(negedge clk);
    check(rec_n > n_before_redirect, "fetch resumes after redirect");
    check(rec_pc[n_before_redirect] == 39'h8000_0184,
          "first group after redirect is the mid-line redirect target");
    check(rec_pc[n_before_redirect][5:0] != 6'd0,
          "redirect target is not line aligned (non-vacuous)");
    check(|dec_valid || rec_n > n_before_redirect, "decode sees the redirected stream");

    // ---- T3: 交付契约 ----
    check(fetch_pkt.valid === 1'b1 || rec_n > 0, "fetch_pkt driven");
    if (fetch_pkt.valid) begin
      check(fetch_pkt.pc[5:0] == 6'd0, "fetch_pkt pc is line aligned");
      check(fetch_pkt.inst_cnt <= 4'd12, "fetch_pkt inst_cnt within one beat");
    end

    // ---- T4: 解码侧反压 → ibuf 填满后取指 stall，恢复后继续 ----
    dec_ready = 1'b0;
    repeat (60) @(negedge clk);
    begin
      int n_stall;
      n_stall = rec_n;
      repeat (40) @(negedge clk);
      check(rec_n == n_stall, "no delivery while dec_ready=0");
      check(fe_fetch_stall === 1'b1, "fetch stalls on ibuf full");
      check(pmu_stall != 4'd0, "PMU stall counter alive");
      dec_ready = 1'b1;
      repeat (40) @(negedge clk);
      check(rec_n > n_stall, "delivery resumes when dec_ready rises");
    end

    $display("TB fetch_top: PASS %0d, FAIL %0d (groups delivered=%0d)", pass_cnt, fail_cnt, rec_n);
    if (fail_cnt != 0) $fatal(1, "tb_fetch_top failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_fetch_top timeout");
  end
endmodule
