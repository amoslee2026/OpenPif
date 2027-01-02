// tb_trap_split.sv — loop 命中中 trap 后的 12+4 分组 exactly-once TB（O-03）
//
// 目的：复现/否证 O-03 观测："prologue 重定向 + loop 命中 + W1 trap"之后，
//       trap 目标 64 B 组（16 条 4 B 指令 → 12 + 4 两条写 bundle）被重复交付
//       一次、且相邻组被跳过一次。
//
// 场景（全部经真实 fetch_top：pc_gen + F1..F4 + ibuf + loopbuf + FTQ）：
//   每个变体都是：prologue 重定向进入循环 → D1 影子填充 arm → 连续命中若干拍
//   → 在第 `phase` 个命中拍发 W1 trap 到 TRAPREG（该行 16×NOP，正好 12+4 分组）
//   → 之后严格按"线性 pc+4 流"检查交付：首条必须是 TRAPREG，逐条 +4，
//     窗口内每个 PC 恰好出现一次（无重复、无跳过）。
//
// 属性检查器直接观察 ibuf 读侧（dec_*，即 D1 真正拿到的 uop 流），而不是
// 写侧/内部信号：只有"交付"才算数。trap 当拍可能还在吐 trap 前的旧条目
// （flush 在拍边界生效，spec §8/§12.4 只保证后一拍占用为 0），因此评分窗口
// 从 trap 拍之后开始，但**首条**必须恰为 trap 目标。
`timescale 1ns/1ps

module tb_trap_split;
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
  // 程序映像
  //   - 默认行 = 16 × 4 B NOP（整行 16 条 → 任何 64 B 组都走 12+4 分组）
  //   - 循环体 @LOOP_TOP：9×NOP + BEQ 回 LOOP_TOP（10 uop 体）
  //   - TRAPREG：默认 NOP 行（trap 目标组 = 12+4 分组）
  // ---------------------------------------------------------------------------
  localparam logic [VA_W-1:0] BASE     = RESET_VEC[VA_W-1:0];
  localparam logic [VA_W-1:0] LOOP_TOP = BASE + 39'h40;
  localparam logic [VA_W-1:0] BR_PC    = BASE + 39'h64;
  localparam logic [VA_W-1:0] PROLOGUE = BASE + 39'h20;
  localparam logic [VA_W-1:0] TRAPREG  = BASE + 39'h1080;   // set 66，与体不撞 set
  localparam int              BODY_LEN = 10;
  localparam int              CHK_SLOTS = 4096;             // 评分窗口（uop）

  function automatic logic [31:0] enc_beq(input logic [4:0] rs1, input logic [4:0] rs2,
                                          input logic [12:0] imm);
    enc_beq = {imm[12], imm[10:5], rs2, rs1, 3'b000, imm[4:1], imm[11], 7'h63};
  endfunction

  // ---- DUT 端口 -------------------------------------------------------------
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

  // ---- FTQ（真实模块）----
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

  // ---- BPU 快预测模型（F1 组合）：体所在组预测 taken 回体首 ----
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

  // ---- L1I/MSHR stub：行请求命中后下一拍回填整行 ----
  logic [511:0] prog_line [0:127];
  logic [511:0] line_nop;
  logic [511:0] line_body;

  initial begin
    line_nop = '0;
    for (int i = 0; i < 16; i++) line_nop[i*32 +: 32] = 32'h0000_0013;
    for (int i = 0; i < 128; i++) prog_line[i] = line_nop;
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
      fill_tag_addr  <= {3'd0, l1i_req_pa[12:6]};
      fill_tag_data  <= {l1i_req_pa[PA_W-1:BLK_W+L1I_IDX_W], 1'b1};
      fill_data_we   <= 1'b1;
      fill_data_addr <= {3'd0, l1i_req_pa[12:6]};
      fill_data      <= prog_line[l1i_req_pa[12:6]];
      fill_strb      <= '1;
    end else begin
      fill_tag_we  <= 1'b0;
      fill_data_we <= 1'b0;
    end
  end

  // ===========================================================================
  // 交付侧 exactly-once 评分器（O-03 属性）
  // ===========================================================================
  // trap 拍之后启用；期望流 = 从 TRAPREG 起的严格 pc+4 线性流。
  //   bad  : 交付 PC != 期望（重复/跳过都会命中这条）
  //   dup  : 该 PC 在窗口内第二次被交付
  //   first: 窗口内第一条交付（必须 == TRAPREG）
  logic            chk_on = 1'b0;
  logic [VA_W-1:0] chk_base = TRAPREG;   // 本变体评分窗口的起点（trap 目标）
  logic [VA_W-1:0] chk_exp;
  int              chk_uops;
  int              chk_bad;
  int              chk_dup;
  int              chk_oor;
  int              seen [CHK_SLOTS];
  logic [VA_W-1:0] chk_first_pc;
  logic            chk_first_v;
  int              chk_cycle;          // 变体内自增，仅用于日志
  int              dump_cyc = 0;       // >0 时打印逐拍流水/交付快照（调试用）
  int              dump_once = 1;
  int              body_leak;          // trap 后交付的体内 PC 数

  // 写侧观察（仅日志）：pipe 写 bundle 的 pc/cnt
  int              wr_pipe_12 = 0;
  int              wr_pipe_4  = 0;
  int              wr_loop     = 0;

  // 用 always（而非 always_ff）+ 阻塞赋值：同一拍多条 lane 的计数必须累加。
  always @(posedge clk) begin
    if (rst_n && chk_on && dec_ready) begin
      `ifdef O03_DUMP
      if (dump_cyc > 0) begin
        dump_cyc = dump_cyc - 1;
        $write("  [dump] cyc %0d exp=0x%h f1=0x%h v=%0d st=%0d lh=%0d wr=%0d :",
               chk_cycle, chk_exp, fe_fetch_pc, fe_fetch_valid, fe_fetch_stall,
               loop_hit, pmu_f2id);
        for (int j = 0; j < CORE_WIDTH; j++)
          if (dec_valid[j]) $write(" %0d:0x%h", j, dec_pc[j]);
`ifdef O03_PROBE
        $write(" | ibuf cnt=%0d head=%0d tail=%0d cred=%0d valid=%0h | f2v=%0d f2pc=0x%h f3v=%0d grp=%0d f4v=%0d f4cnt=%0d",
               dut.u_ibuf.count_q, dut.u_ibuf.head_q, dut.u_ibuf.tail_q,
               dut.u_ibuf.credit_used_q, dut.u_ibuf.valid_q,
               dut.u_fetch_pipe.f2_valid_q, dut.u_fetch_pipe.f2_pc_q,
               dut.u_fetch_pipe.f3_valid_q, dut.u_fetch_pipe.grp_valid_q,
               dut.u_fetch_pipe.f4_valid_q, dut.u_fetch_pipe.f4_cnt_q);
`endif
        $write("\n");
      end
      `endif
      for (int i = 0; i < CORE_WIDTH; i++) begin
        if (dec_valid[i]) begin
          int off;
          off = int'((dec_pc[i] - chk_base) >> 2);
          if (!chk_first_v) begin
            chk_first_v  = 1'b1;
            chk_first_pc = dec_pc[i];
          end
          if (dec_pc[i] !== chk_exp) begin
            chk_bad = chk_bad + 1;
            if (chk_bad < 12)
              $display("  [chk] cycle %0d: got 0x%h expect 0x%h (lane %0d)",
                       chk_cycle, dec_pc[i], chk_exp, i);
          end
          if (off >= 0 && off < CHK_SLOTS) begin
            if (seen[off] != 0) begin
              chk_dup = chk_dup + 1;
              if (chk_dup < 12)
                $display("  [chk] cycle %0d: duplicate PC 0x%h (seen %0d)",
                         chk_cycle, dec_pc[i], seen[off] + 1);
            end
            seen[off] = seen[off] + 1;
          end else begin
            chk_oor = chk_oor + 1;
          end
          if (dec_pc[i] >= LOOP_TOP && dec_pc[i] <= BR_PC) body_leak = body_leak + 1;
          chk_exp  = dec_pc[i] + 39'd4;
          chk_uops = chk_uops + 1;
        end
      end
    end
    if (rst_n) chk_cycle = chk_cycle + 1;
  end

  // 写侧日志（定位 12+4 分组的实际入队形状）
  always @(posedge clk) begin
    if (rst_n && chk_on) begin
      if (dut.pipe_wr_valid && dut.ibuf_wr_ready) begin
        if (dut.pipe_wr_cnt == 4'd12) wr_pipe_12 = wr_pipe_12 + 1;
        if (dut.pipe_wr_cnt == 4'd4)  wr_pipe_4  = wr_pipe_4 + 1;
      end
      if (dut.loop_wr_fire) wr_loop = wr_loop + 1;
    end
  end

  task automatic chk_reset();
    chk_on       = 1'b0;
    chk_first_v  = 1'b0;
    chk_first_pc = '0;
    chk_exp      = chk_base;
    chk_uops     = 0;
    chk_bad      = 0;
    chk_dup      = 0;
    chk_oor      = 0;
    body_leak    = 0;
    chk_cycle    = 0;
    wr_pipe_12   = 0;
    wr_pipe_4    = 0;
    wr_loop      = 0;
    for (int i = 0; i < CHK_SLOTS; i++) seen[i] = 0;
  endtask

  // 窗口结束：检查无重复/无越界 + 覆盖恰好 [0, chk_uops)
  task automatic chk_finish(input string tag, input int min_uops);
    int gaps;
    int dups;
    gaps = 0;
    dups = 0;
    for (int i = 0; i < CHK_SLOTS; i++) begin
      if (i < chk_uops) begin
        if (seen[i] == 0) gaps++;
        if (seen[i] > 1)  dups++;
      end else if (seen[i] != 0) begin
        gaps++;
      end
    end
    check(chk_first_v && (chk_first_pc == chk_base),
          $sformatf("%s: first post-trap uop is the redirect target (got 0x%h)",
                    tag, chk_first_pc));
    check(chk_bad == 0, $sformatf("%s: delivered stream is the expected linear flow (%0d bad)",
                                  tag, chk_bad));
    check(chk_dup == 0, $sformatf("%s: no uop delivered twice (%0d dup)", tag, chk_dup));
    check(gaps == 0 && dups == 0,
          $sformatf("%s: exactly-once coverage of the %0d-uop window (%0d gaps, %0d dups)",
                    tag, chk_uops, gaps, dups));
    check(chk_oor == 0, $sformatf("%s: no out-of-window uop (%0d)", tag, chk_oor));
    check(chk_uops >= min_uops,
          $sformatf("%s: fetch resumed (%0d uops in window)", tag, chk_uops));
    $display("  [%s] uops=%0d pipe12=%0d pipe4=%0d loopwr=%0d bad=%0d dup=%0d",
             tag, chk_uops, wr_pipe_12, wr_pipe_4, wr_loop, chk_bad, chk_dup);
    for (int i = 0; i < CHK_SLOTS; i++) seen[i] = 0;
  endtask

  // ---- 辅助任务 -------------------------------------------------------------
  task automatic wait_loop_hit(input int max_cycles, output bit seen_hit);
    int g;
    seen_hit = 1'b0;
    g = 0;
    while (!seen_hit && g < max_cycles) begin
      @(negedge clk);
      if (loop_hit) seen_hit = 1'b1;
      g++;
    end
    if (!seen_hit) $display("  (no loop hit within %0d cycles)", max_cycles);
  endtask

  task automatic e1_redirect(input logic [VA_W-1:0] pc);
    @(negedge clk);
    fe_redirect_valid = 1'b1;
    fe_redirect_pc    = pc;
    @(negedge clk);
    fe_redirect_valid = 1'b0;
  endtask

  task automatic w1_trap(input logic [VA_W-1:0] pc);
    @(negedge clk);
    trap_redirect_valid = 1'b1;
    trap_redirect_pc    = pc;
    @(negedge clk);
    trap_redirect_valid = 1'b0;
  endtask

  // 单个变体：prologue 重定向 → arm → 命中 `phase` 拍 → trap/redirect → 评分窗口
  task automatic run_case(input int phase, input logic [VA_W-1:0] target,
                          input int win_cycles, input string tag,
                          input bit use_trap);
    bit seen_hit;
    int hits;
    pred_enable = 1'b1;                 // 重新填充/命中
    chk_base    = target;
    chk_reset();
    e1_redirect(PROLOGUE);              // 清 ibuf 并经前导顺序进入循环
    wait_loop_hit(400, seen_hit);
    check(seen_hit, $sformatf("%s: loop buffer arms before the redirect", tag));
    if (!seen_hit) return;
    hits = 0;
    while (hits < phase) begin
      @(negedge clk);
      if (loop_hit) hits++;
    end
    @(negedge clk);
    if (use_trap) begin
      trap_redirect_valid = 1'b1;
      trap_redirect_pc    = target;
    end else begin
      fe_redirect_valid   = 1'b1;
      fe_redirect_pc      = target;
    end
    @(negedge clk);
    trap_redirect_valid = 1'b0;
    fe_redirect_valid   = 1'b0;
    pred_enable         = 1'b0;         // 不让 post-redirect 流重新触发循环预测
    chk_on              = 1'b1;         // 从 redirect 拍之后开始评分
    if (dump_once && use_trap && (target == TRAPREG) && (phase == 0)) begin
      dump_once = 0;
      dump_cyc  = 120;
    end
    repeat (win_cycles) @(negedge clk);
    chk_on = 1'b0;
    check(loop_hit === 1'b0, $sformatf("%s: loop hit stays off after the flush", tag));
    check(body_leak == 0, $sformatf("%s: no pre-trap body uop delivered after the flush (%0d)",
                                    tag, body_leak));
    chk_finish(tag, 200);
  endtask

  // 预热后的纯线性重放：没有 loop、没有 trap，只是"连续 12+4 分组快路径"。
  // 这是 O-03 的最小复现形状（F3 年轻组被 grp 后半的消化误清）。
  task automatic run_warm_linear(input logic [VA_W-1:0] target, input int win_cycles,
                                 input string tag);
    pred_enable = 1'b0;
    chk_base    = target;
    chk_reset();
    e1_redirect(target);
    chk_on = 1'b1;
    repeat (win_cycles) @(negedge clk);
    chk_on = 1'b0;
    chk_finish(tag, 200);
  endtask

  // loop-arm 排空门（`loop_clean_q`）与 trap 的交叉：D1 冻结 → ibuf 排不空 →
  // loop 已 arm 但命中尚未启用（`loop_wait`）时来 W1 trap。trap 目标仍须
  // exactly-once 交付，且不得丢目标/吐陈旧体。
  task automatic run_case_drain(input int extra, input string tag);
    bit seen_arm;
    int g;
    pred_enable = 1'b1;
    chk_base    = TRAPREG;
    chk_reset();
    e1_redirect(PROLOGUE);
    seen_arm = 1'b0;
    g        = 0;
    // D1 占空比 1/4：填充仍按 D1 读出的 lane 前进，但 ibuf 被写满、pipe 有在飞组，
    // 于是体 arm 的那一刻 `ibuf 空 && !pipe_inflight` 不成立 → drain gate 保持。
    while (!seen_arm && g < 300) begin
      dec_ready = 1'b1;
      @(negedge clk);
      dec_ready = 1'b0;
      repeat (3) @(negedge clk);
      if (|loop_valid) seen_arm = 1'b1;
      g++;
    end
    check(seen_arm, $sformatf("%s: body arms while the pipe is not drained", tag));
    if (!seen_arm) begin
      dec_ready = 1'b1;
      return;
    end
    repeat (extra) @(negedge clk);
    check(loop_hit === 1'b0, $sformatf("%s: hit is still gated by the drain gate", tag));
    // trap 拍 D1 仍冻结（trace 里的 drain gate 场景）；下一拍放行
    @(negedge clk);
    trap_redirect_valid = 1'b1;
    trap_redirect_pc    = TRAPREG;
    @(negedge clk);
    trap_redirect_valid = 1'b0;
    pred_enable         = 1'b0;
    dec_ready           = 1'b1;         // 放行 D1：交付 trap 后的流
    chk_on              = 1'b1;
    repeat (200) @(negedge clk);
    chk_on = 1'b0;
    check(loop_hit === 1'b0, $sformatf("%s: loop hit stays off after the trap", tag));
    check(body_leak == 0, $sformatf("%s: no body uop delivered after the trap (%0d)",
                                    tag, body_leak));
    chk_finish(tag, 200);
  endtask

  // ---- 主流程 ---------------------------------------------------------------
  initial begin
    repeat (2) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    repeat (4) @(negedge clk);

    // V0：基线（同一 trap 目标、不经过 loop 命中），确认 12+4 分组本身正确。
    // 复位后 L1I 全冷，行缺失约 18 拍/组，窗口给足 300 拍。
    chk_reset();
    w1_trap(chk_base);
    chk_on = 1'b1;
    repeat (300) @(negedge clk);
    chk_on = 1'b0;
    chk_finish("V0 baseline trap (no loop)", 200);

    // V0b：紧接着重放同一区域（行已在 L1I）→ 连续 12+4 分组快路径。
    // O-03 的最小复现：F3 里站着更年轻的组时消化 grp 后半会把它整组丢掉。
    run_warm_linear(TRAPREG, 200, "V0b warm linear replay of 12+4 groups");
    run_warm_linear(TRAPREG + 39'h180, 200, "V0b warm replay (other set window)");

    // V1：O-03 主线 —— loop 命中中 W1 trap，覆盖 8-uop 窗口的所有相位
    for (int p = 0; p < 8; p++)
      run_case(p, TRAPREG, 200, $sformatf("V1 phase=%0d loop-hit trap", p), 1'b1);

    // V2：trap 目标落在 64 B 组中部（组内首拍只有 14 条，仍须 exactly-once）
    for (int p = 0; p < 8; p += 3)
      run_case(p, TRAPREG + 39'h8, 200, $sformatf("V2 mid-line trap ph=%0d", p), 1'b1);

    // V3：同一 context 下改用 E1 重定向（同一条 flush 通路，不走 trap 失效）
    for (int p = 0; p < 8; p += 3)
      run_case(p, TRAPREG, 200, $sformatf("V3 E1 redirect ph=%0d", p), 1'b0);

    // V4：loop-arm 排空门（loop_clean_q=0 / loop_wait）期间的 W1 trap
    run_case_drain(0, "V4 trap during loop-arm drain gate");
    run_case_drain(5, "V4 trap during drain gate +5cyc");

    $display("TB trap_split: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_trap_split failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_trap_split timeout");
  end
endmodule
