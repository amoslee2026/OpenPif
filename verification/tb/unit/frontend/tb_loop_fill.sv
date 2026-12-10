// tb_loop_fill.sv — loop buffer 影子填充 / 命中旁路 / 解毒 端到端 TB
//
// 目的：证明 frontend.md §6 的 loop buffer 在 fetch_top 里真正工作，而不只是
//       单模块 loopbuf 的接口正确性（那部分见 tb_loopbuf.sv）。
//
// 场景（全部经真实 fetch_top：pc_gen + F1..F4 + ibuf + loopbuf + FTQ）：
//   T1 10 uop 的后向条件分支循环被 BPU 预测 taken → D1 影子填充 arm；随后多轮
//      完全由 loop buffer 供数（8 uop/拍窗口 + 回边闭环），交付序列 == 体循环。
//   T2 命中期间无 L1I 行请求、无 ITLB 请求，且不再向 BPU 送取指流（§6 旁路）。
//   T3 回边 not-taken：E1 解析为不跳 → 重定向到落空路径，命中立即停止，
//      首个交付 uop 就是落空目标，之后不再出现体内 PC（无陈旧 uop）。
//   T4 填充中误预测：D1 只消费了体内 6 条（窗口未闭合）时重定向到远处 →
//      半填体被丢弃、绝不 arm；之后重新预测仍能填充并命中**正确**的体。
//   T5 trap 解毒：命中中 W1 trap → 1 拍内停止命中，从 trap 目标重新取指。
//
// BPU 模型：与 fe_fetch_pc 同拍的组合快预测（F1 快预测契约），分支 PC = 0x64，
// 目标 = 体首 0x40；`pred_enable=0` 表示 E1 已纠正方向（BPU 不再预测 taken）。
`timescale 1ns/1ps

module tb_loop_fill;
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

  // ---------------------------------------------------------------------------
  // 程序映像：10 uop 循环 @0x40..0x64，条件后向分支回 0x40
  // ---------------------------------------------------------------------------
  localparam logic [VA_W-1:0] BASE     = RESET_VEC[VA_W-1:0];
  localparam logic [VA_W-1:0] LOOP_TOP = BASE + 39'h40;
  localparam logic [VA_W-1:0] BR_PC    = BASE + 39'h64;   // 体尾分支
  localparam logic [VA_W-1:0] PROLOGUE = BASE + 39'h20;   // 体前的顺序入口
  localparam logic [VA_W-1:0] EXIT_PC  = BASE + 39'h68;   // 落空路径
  // 注意：L1I 的 set = VA[12:6]（128 组），trap 向量必须与体所在行不撞 set
  // （0x2000 与 0x8000_0000 的 set 都是 0，会把体行挤掉）。
  localparam logic [VA_W-1:0] NOPREG   = BASE + 39'h1000;  // 误预测重定向区（set 64）
  localparam logic [VA_W-1:0] TRAPREG  = BASE + 39'h1080;  // trap 向量（set 66）
  localparam int              BODY_LEN = 10;              // 填充深度（uop）

  // BEQ rs1,rs2,imm（imm 为 13 bit 补码）
  function automatic logic [31:0] enc_beq(input logic [4:0] rs1, input logic [4:0] rs2,
                                          input logic [12:0] imm);
    enc_beq = {imm[12], imm[10:5], rs2, rs1, 3'b000, imm[4:1], imm[11], 7'h63};
  endfunction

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

  logic        bpu_pred_valid;
  logic        bpu_pred_taken;
  logic [VA_W-1:0] bpu_pred_pc;
  logic [VA_W-1:0] bpu_pred_target;
  logic        pred_enable = 1'b1;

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
      .fe_bpu_redirect_o (fe_bpu_redirect),
      .fe_bpu_redirect_br_id_o (fe_bpu_redirect_br_id),
      .ftq_alloc_id_i (ftq_alloc_id), .ftq_alloc_ready_i (ftq_alloc_ready),
      .ftq_alloc_valid_o (ftq_alloc_valid),
      .bpu_pred_valid_i (bpu_pred_valid), .bpu_pred_taken_i (bpu_pred_taken),
      .bpu_pred_pc_i (bpu_pred_pc), .bpu_pred_target_i (bpu_pred_target),
      .bpu_pred_rvc_i (1'b0),   // I-201：本 TB 的分支按 4 B 口径（不投 RVC）
      .bpu_pred_way_i (3'd0), .bpu_pred_br_id_i ('0),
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
      .pmu_fe_evt_valid_o (pmu_evt_valid), .pmu_fe_evt_id_o (pmu_evt_id)
  );

  // ---- ITLB stub：恒命中，pa = va ----
  assign itlb_resp_valid = 1'b1;
  assign itlb_ppn   = {1'b0, itlb_req_va[VA_W-1:12]};
  assign itlb_perm  = 3'b100;
  assign itlb_fault = 2'd0;
  assign itlb_attr  = 6'd0;

  // ---- FTQ（真实模块）：按序回收最老组，保持窗口有空间 ----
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

  // ---- BPU 快预测模型（F1 组合）：体所在组的后向分支预测 taken ----
  always_comb begin
    bpu_pred_valid  = 1'b0;
    bpu_pred_taken  = 1'b0;
    bpu_pred_pc     = '0;
    bpu_pred_target = '0;
    if (pred_enable && fe_fetch_valid &&
        (fe_fetch_pc[VA_W-1:6] == LOOP_TOP[VA_W-1:6])) begin
      bpu_pred_valid  = 1'b1;
      bpu_pred_taken  = 1'b1;
      bpu_pred_pc     = BR_PC;
      bpu_pred_target = LOOP_TOP;
    end
  end

  // ---- 交付 / 命中观察 ------------------------------------------------------
  // 1) 期望序列检查器：使能后交付的 uop 必须逐条等于"体的顺序流"（回边环绕）
  //    或"线性流"（pc+4）；任何错位/陈旧 uop 都记 seq_bad。
  // 2) 首条捕获：跨重定向/陷阱取"之后第一条交付 uop"的 PC。
  // 3) 命中统计：命中拍数、交付 uop 数、8-uop 窗口/体尾拍数、命中期外设访问数。
  logic            seq_on = 1'b0;
  logic            seq_wrap = 1'b1;     // 1 = 循环体（回边环绕）；0 = 线性
  logic            seq_on_d = 1'b0;
  logic            seq_started = 1'b0;
  logic [VA_W-1:0] seq_exp;
  int              seq_uops = 0;
  int              seq_bad = 0;
  int              seq_wraps = 0;

  int              stale_cnt = 0;                  // 使能后交付的"体内 pc"条数
  logic            stale_on  = 1'b0;               // 泄漏计数窗口
  logic            stale_on_d = 1'b0;
  logic            stale_arm = 1'b0;               // 重定向/陷阱之后再开始计
  int              deliv_seq = 0;                  // 累计交付 uop 数
  logic [VA_W-1:0] deliv_first_pc;                 // 最近交付拍的首 lane PC

  logic sample_hits = 1'b0;
  int   hit_cycles = 0;
  int   hit_uops = 0;
  int   samp_cycles = 0;
  int   win8_cycles = 0;      // 命中的 8-uop 窗口拍数
  int   win_tail_cycles = 0;  // 命中窗口不足 8（体尾）拍数
  int   l1i_req_during_hit = 0;
  int   itlb_req_during_hit = 0;
  int   bpu_feed_during_hit = 0;

  always_ff @(posedge clk) begin
    logic            started;
    logic [VA_W-1:0] exp;
    if (!rst_n) begin
      seq_started <= 1'b0;
      seq_uops    <= 0;
      seq_bad     <= 0;
      seq_wraps   <= 0;
      deliv_seq   <= 0;
      stale_cnt   <= 0;
      seq_on_d    <= 1'b0;
    end else begin
      seq_on_d <= seq_on;

      // 交付记录
      if (dec_ready && (|dec_valid)) begin
        deliv_seq     <= deliv_seq + $countones(dec_valid);
        deliv_first_pc <= dec_pc[0];
      end

      // 期望序列
      started = seq_started;
      exp     = seq_exp;
      // 重定向/陷阱之后流从新目标重新开始：检查器在下一拍重新锚定首条 uop
      if (fe_redirect_valid || trap_redirect_valid) seq_started <= 1'b0;
      if (seq_on && !seq_on_d) begin           // 使能沿：重置检查器
        seq_started <= 1'b0;
        seq_uops    <= 0;
        seq_bad     <= 0;
        seq_wraps   <= 0;
      end else if (dec_ready && seq_on) begin
        for (int i = 0; i < CORE_WIDTH; i++) begin
          if (dec_valid[i]) begin
            if (!started) begin
              started = 1'b1;
              exp     = (seq_wrap && (dec_pc[i] == BR_PC)) ? LOOP_TOP : dec_pc[i] + 39'd4;
              seq_started <= 1'b1;
            end else if (dec_pc[i] === exp) begin
              if (exp == BR_PC) seq_wraps <= seq_wraps + 1;
              exp = (seq_wrap && (exp == BR_PC)) ? LOOP_TOP : exp + 39'd4;
              seq_uops <= seq_uops + 1;
            end else begin
              seq_bad <= seq_bad + 1;
              if (seq_bad < 8) $display("  seq mismatch: got 0x%h expect 0x%h", dec_pc[i], exp);
              exp = (seq_wrap && (dec_pc[i] == BR_PC)) ? LOOP_TOP : dec_pc[i] + 39'd4;
            end
          end
        end
        seq_exp <= exp;
      end

      // 陈旧体内 uop 计数（与序列检查器独立）：退出/陷阱之后任何体内 pc 都算泄漏。
      // stale_arm 在捕获到重定向后第一条交付之后才置位（重定向当拍 ibuf 里的残余
      // 条目属于重定向前的已取指令，按 ftq_id 由 rename 清，不计泄漏）。
      stale_on_d <= stale_on;
      if (stale_on && !stale_on_d) begin
        stale_cnt <= 0;
      end else if (stale_on && stale_arm && dec_ready) begin
        for (int i = 0; i < CORE_WIDTH; i++)
          if (dec_valid[i] && dec_pc[i] >= LOOP_TOP && dec_pc[i] <= BR_PC)
            stale_cnt <= stale_cnt + 1;
      end

      // 命中统计
      if (sample_hits) begin
        samp_cycles <= samp_cycles + 1;
        if (loop_hit) begin
          hit_cycles <= hit_cycles + 1;
          hit_uops   <= hit_uops + $countones(dec_valid);
          if ($countones(loop_valid) == 8) win8_cycles <= win8_cycles + 1;
          else                             win_tail_cycles <= win_tail_cycles + 1;
        end
        if (l1i_req_valid)  l1i_req_during_hit  <= l1i_req_during_hit + 1;
        if (itlb_req_valid) itlb_req_during_hit <= itlb_req_during_hit + 1;
        if (fe_fetch_valid) bpu_feed_during_hit <= bpu_feed_during_hit + 1;
      end
    end
  end

  // ---- L1I/MSHR stub：行请求命中后**下一拍**回填整行 --------------------
  // 程序映像放在 prog_line[set]（set = PA[12:6]）：未登记的行一律 NOP，
  // 循环体所在行放真实指令。这样 TB 只需描述"内存里有什么"，不必手工维护
  // tag/valid（旧写法用 fill_line 预装 tag，tag 一旦被别的行按 set 挤掉，
  // 命中就静默失效）。
  logic [511:0] prog_line [0:127];
  logic [511:0] line_nop;
  logic [511:0] line_body;

  initial begin
    line_nop = '0;
    for (int i = 0; i < 16; i++) line_nop[i*32 +: 32] = 32'h0000_0013;
    for (int i = 0; i < 128; i++) prog_line[i] = line_nop;
    // 循环体：9×NOP + BEQ x5,x0,-36（0x64 处回 0x40），偏移 9 条 = 0x24
    line_body = line_nop;
    line_body[9*32 +: 32] = enc_beq(5'd5, 5'd0, 13'h1FDC);
    prog_line[LOOP_TOP[12:6]] = line_body;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fill_tag_we  <= 1'b0;
      fill_data_we <= 1'b0;
    end else if (l1i_req_valid && l1i_req_ready) begin
      fill_tag_we    <= 1'b1;
      fill_tag_addr  <= {3'd0, l1i_req_pa[12:6]};                 // {way=0, set}
      fill_tag_data  <= {l1i_req_pa[PA_W-1:BLK_W+L1I_IDX_W], 1'b1}; // {tag, valid}
      fill_data_we   <= 1'b1;
      fill_data_addr <= {3'd0, l1i_req_pa[12:6]};
      fill_data      <= prog_line[l1i_req_pa[12:6]];
      fill_strb      <= '1;
    end else begin
      fill_tag_we  <= 1'b0;
      fill_data_we <= 1'b0;
    end
  end

  // ---- 辅助 ----
  task automatic wait_loop_hit(input int max_cycles, output bit seen);
    int g;
    seen = 1'b0;
    g = 0;
    while (!seen && g < max_cycles) begin
      @(negedge clk);
      if (loop_hit) seen = 1'b1;
      g++;
    end
    if (!seen) $display("  (no loop hit within %0d cycles)", max_cycles);
  endtask

  // 期望序列检查：wrap=1 检查"体的顺序流 + 回边环绕"（同时验证填充深度），
  // wrap=0 检查"线性 pc+4 流"（落空/重定向之后不得出现陈旧体内 uop）。
  task automatic seq_enable(input bit wrap);
    seq_wrap  = wrap;
    stale_arm = 1'b0;
    seq_on    = 1'b1;
  endtask

  task automatic seq_disable();
    seq_on = 1'b0;
  endtask

  task automatic check_no_stale(input string msg, input int n0);
    check(stale_cnt == 0, $sformatf("%s (%0d stale body uops)", msg, stale_cnt));
    check(deliv_seq > n0 + 8,
          $sformatf("%s (fetch resumed: %0d uops)", msg, deliv_seq - n0));
  endtask

  task automatic check_seq(input string msg);
    check(seq_bad == 0, $sformatf("%s (%0d mismatches)", msg, seq_bad));
    check(seq_uops >= 40, $sformatf("%s (%0d uops checked)", msg, seq_uops));
  endtask

  // 等到 D1 本拍读到 pc（填充窗口的起点 lane）后立即冻结 dec_ready：
  // 这样窗口只拿到这一拍的 ≤6 条，永远不会闭合。
  task automatic wait_pc_then_freeze(input logic [VA_W-1:0] pc);
    bit seen;
    int g;
    seen = 1'b0;
    g    = 0;
    while (!seen && g < 400) begin
      @(negedge clk);
      for (int i = 0; i < CORE_WIDTH; i++)
        if (dec_ready && dec_valid[i] && (dec_pc[i] == pc)) seen = 1'b1;
      g++;
    end
    check(seen, "T4: D1 reached the body head (fill window opened)");
    dec_ready = 1'b0;
  endtask

  // 在 D1 冻结（dec_ready=0）时打断填充，随后放行并捕获第一条交付
  task automatic redirect_from_frozen(input logic [VA_W-1:0] pc,
                                      output logic [VA_W-1:0] first_pc);
    int s0;
    @(negedge clk);
    fe_redirect_valid = 1'b1;
    fe_redirect_pc    = pc;
    @(negedge clk);
    fe_redirect_valid = 1'b0;
    dec_ready         = 1'b1;
    s0 = deliv_seq;
    while (deliv_seq == s0) @(negedge clk);
    first_pc = deliv_first_pc;
  endtask

  task automatic clear_ibuf_with_redirect(input logic [VA_W-1:0] pc);
    @(negedge clk);
    fe_redirect_valid = 1'b1;
    fe_redirect_pc    = pc;
    @(negedge clk);
    fe_redirect_valid = 1'b0;
  endtask

  // 重定向/陷阱 + 捕获之后第一条交付 uop 的 PC
  // 注：重定向当拍 ibuf 可能还在吐旧条目（flush 在拍边界生效，spec §8/§12.4
  // 只保证"后一拍占用为 0"），因此 s0 在重定向拍之后再取。
  task automatic redirect_and_capture(input logic [VA_W-1:0] pc, input bit use_trap,
                                      output logic [VA_W-1:0] first_pc);
    int s0;
    @(negedge clk);
    if (use_trap) begin
      trap_redirect_valid = 1'b1;
      trap_redirect_pc    = pc;
    end else begin
      fe_redirect_valid = 1'b1;
      fe_redirect_pc    = pc;
    end
    @(negedge clk);
    fe_redirect_valid   = 1'b0;
    trap_redirect_valid = 1'b0;
    s0 = deliv_seq;                       // 从这个边界之后算第一条交付
    while (deliv_seq == s0) @(negedge clk);
    first_pc = deliv_first_pc;
  endtask

  initial begin
    logic [VA_W-1:0] first_pc;
    bit  seen;
    int  n0;

    repeat (2) @(posedge clk);   // 让 prog_line 的程序映像先建好
    @(negedge clk);
    rst_n = 1'b1;

    // =====================================================================
    // T1: 填充 + 多轮命中
    // =====================================================================
    check(loop_hit === 1'b0, "T1: no loop hit before the body is filled");
    wait_loop_hit(400, seen);
    check(seen, "T1: loop buffer hits after D1 shadow fill");
    // 命中真正开始时流水已按 loop_clean_q 排空；这里再等 6 拍让 D1 把体首几个
    // 窗口读走，之后要求整个命中窗口内完全没有 L1I/ITLB/BPU 访问（§6 旁路）。
    repeat (6) @(negedge clk);
    seq_enable(1'b1);                    // 体循环流检查（含回边环绕/填充深度）
    sample_hits = 1'b1;
    repeat (80) @(negedge clk);
    sample_hits = 1'b0;
    seq_disable();

    check(hit_cycles >= samp_cycles - 4,
          $sformatf("T1: hits are continuous (%0d hit / %0d sampled cycles)",
                    hit_cycles, samp_cycles));
    check(hit_uops > 200, $sformatf("T1: many uops from hits (%0d)", hit_uops));
    check(win8_cycles > 0 && win_tail_cycles > 0,
          $sformatf("T1: 8-uop window + body tail (%0d full / %0d tail cycles)",
                    win8_cycles, win_tail_cycles));
    check_seq("T1: hit stream is the 10-uop body repeated in order");
    check(seq_wraps >= 3, $sformatf("T1: backedge closed %0d times", seq_wraps));

    // =====================================================================
    // T2: 命中期间关闭 L1I/ITLB/BPU（§6 旁路）
    // =====================================================================
    check(l1i_req_during_hit == 0,
          $sformatf("T2: no L1I line request in the loop-hit window (%0d)", l1i_req_during_hit));
    check(itlb_req_during_hit == 0,
          $sformatf("T2: no ITLB request in the loop-hit window (%0d)", itlb_req_during_hit));
    check(bpu_feed_during_hit == 0,
          $sformatf("T2: no BPU fetch-index stream in the loop-hit window (%0d)", bpu_feed_during_hit));

    // =====================================================================
    // T3: 回边 not-taken → 落空路径，无陈旧 uop
    // =====================================================================
    pred_enable = 1'b0;                    // E1 解析：分支不跳
    stale_on    = 1'b1;                    // 泄漏计数窗口
    n0          = deliv_seq;
    redirect_and_capture(EXIT_PC, 1'b0, first_pc);
    stale_arm = 1'b1;
    repeat (20) @(negedge clk);
    check(loop_hit === 1'b0, "T3: loop hit stops after the not-taken redirect");
    check(first_pc == EXIT_PC,
          $sformatf("T3: first post-redirect uop is the fall-through 0x%h", first_pc));
    check_no_stale("T3: no stale loop-body uop after the not-taken exit", n0);
    stale_on = 1'b0;

    // =====================================================================
    // T4: 填充中误预测 → 半填体丢弃；之后重新填充仍正确
    // =====================================================================
    // 4a) 只让 D1 看到体内前 ≤6 条（窗口未闭合），然后打断
    pred_enable = 1'b1;
    clear_ibuf_with_redirect(PROLOGUE);    // 经前导顺序进入循环（重定向当拍不采预测）
    wait_pc_then_freeze(LOOP_TOP);         // 窗口刚打开就冻结 D1
    check(loop_hit === 1'b0, "T4: 6 of 10 body uops is not enough to arm");
    stale_on = 1'b1;
    n0       = deliv_seq;
    redirect_from_frozen(NOPREG, first_pc);  // 填充中途的误预测
    stale_arm = 1'b1;
    repeat (40) @(negedge clk);
    check(loop_hit === 1'b0, "T4: a fill interrupted by a mispredict never arms");
    check(first_pc == NOPREG,
          $sformatf("T4: fetch continues at the mispredict target 0x%h", first_pc));
    check_no_stale("T4: no loop-body uop leaks after the interrupted fill", n0);
    stale_on = 1'b0;

    // 4b) 重新填充：必须命中**正确**的体（残留错位会让序列/深度不对）
    clear_ibuf_with_redirect(PROLOGUE);      // 经前导顺序重新进入循环
    wait_loop_hit(400, seen);
    check(seen, "T4: refill after an aborted fill arms again");
    repeat (6) @(negedge clk);
    seq_enable(1'b1);
    repeat (50) @(negedge clk);
    check_seq("T4: refilled body serves the correct 10-uop sequence");
    seq_disable();

    // =====================================================================
    // T5: trap 解毒（W1 trap → 1 拍内停止命中）
    // =====================================================================
    pred_enable = 1'b0;
    stale_on    = 1'b1;
    n0          = deliv_seq;
    redirect_and_capture(TRAPREG, 1'b1, first_pc);
    stale_arm = 1'b1;
    repeat (20) @(negedge clk);
    check(loop_hit === 1'b0, "T5: trap disarms the loop immediately");
    check(first_pc == TRAPREG,
          $sformatf("T5: first post-trap uop is the trap vector 0x%h", first_pc));
    check_no_stale("T5: no stale loop-body uop after the trap", n0);
    stale_on = 1'b0;

    $display("  [loop-fill] fill depth=%0d uop, hit cycles=%0d, hit uops=%0d, delivered %0.2f uop/cyc (ibuf read-limited), loop read window=%0d uop/cyc",
             BODY_LEN, hit_cycles, hit_uops,
             (hit_cycles == 0) ? 0.0 : real'(hit_uops) / real'(hit_cycles),
             LOOP_RD_PORTS);
    $display("TB loop_fill: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_loop_fill failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_loop_fill timeout");
  end
endmodule
