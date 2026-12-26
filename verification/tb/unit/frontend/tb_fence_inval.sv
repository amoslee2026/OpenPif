// tb_fence_inval.sv — fence.i 的 L1I tag 失效清扫（openpif_l1i_inval）单元 TB
//
// 覆盖：
//   A) 自修改代码：行先按旧内容填入/取到，改后端存储（backing store）后发
//      fence.i → 清扫 → 重取必须 miss 并拿到**新**内容（关掉清扫时该用例失败）。
//   C) 清扫时长/覆盖：`l1i_inval_busy_o` 恰好 1024 拍；tag 写口 1024 个脉冲，
//      地址从 0 单调递增到 1023（128 set × 8 way 全覆盖）；清扫期间 F1 停取指
//      （f1_ready=0）且无 ibuf 写；PMU 停因为 L1I 失效（stall_code=6）。
//   D) set 127 的行（清扫末尾的 set）同样失效。
//   B1) epoch：请求在 fence.i 之前发出、数据在请求握手拍被 MSHR 锁存（旧内容），
//      fill 落在清扫期间 → 必须被丢弃，重取要重新发请求并拿到新内容。
//   B2) epoch：fill 在 busy 撤销**之后**、新的行请求被接收**之前**到达 → 仍须丢弃。
//   E) busy 期间再来一条 fence.i 不重启清扫、不丢行。
//
// 建模约定：
//   * F1 由"按 f1_ready 推进的组队列"驱动（同 tb_icache_miss），fence 拍
//     `f1_valid=0`（等价 pc_gen 的纯 fence.i 行为），组不丢不重。
//   * MSHR stub 是**单在飞**：`l1i_req_ready = (st==IDLE)`，与 core_top 的
//     `l1i_req_ready = l2_l1i_req_ready && !l1i_out_v_q` 同构；fill 数据在请求
//     握手拍锁存（`fill_data_q`），因此测试可以在请求发出后再改 backing store，
//     fill 仍携带旧内容 —— 这就是"清扫前的在飞 fill"。
//   * tag/data 写口按 DUT 端口语义驱动；清扫期间的丢弃由 DUT 内部的 epoch
//     闸门完成，TB 不做任何配合。
//   * 每个 64 B 组 = 16 条 4 B 指令，ibuf 每拍最多 12 条 ⇒ 交付固定 **2 次写**
//     （12 + 4）。`expect_group()` 用这个 2 次写作为"一个组交付完"的判据。
`timescale 1ns/1ps

module tb_fence_inval;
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
  logic [VA_W-1:0] f1_pc;
  logic [2:0] f1_ftq = '0;
  logic [2:0] f1_way = '0;
  logic [6:0] f1_bytes = 7'd64;
  logic [VA_W-1:0] f1_bpc = '0;
  logic f1_valid;
  logic f1_ready;

  logic itlb_req_valid;
  logic [VA_W-1:0] itlb_req_va;
  logic itlb_resp_valid;
  logic [PPN_W-1:0] itlb_ppn;
  logic [2:0] itlb_perm;
  logic [1:0] itlb_fault;
  logic [5:0] itlb_attr;

  logic l1i_req_valid;
  logic [PA_W-1:0] l1i_req_pa;
  logic l1i_req_ready;

  logic fill_tag_we, fill_data_we;
  logic [9:0] fill_tag_addr, fill_data_addr;
  logic [27:0] fill_tag_data;
  logic [511:0] fill_data;
  logic [63:0] fill_strb;

  logic fence_pulse = 1'b0;   // fence.i：flush 与 l1i_inval_req 同源（fetch_top 的接法）
  logic redir_pulse = 1'b0;   // 非 fence 的 flush（trap/E1 改道），不启动清扫
  logic flush_i;
  assign flush_i = fence_pulse | redir_pulse;
  logic inv_busy;

  // I-593：icache CMO cacheop（ex_sys 序列化点的引擎级驱动口）
  logic       cmo_req  = 1'b0;
  logic [1:0] cmo_op   = 2'b00;
  logic [63:0] cmo_va  = 64'd0;
  logic       cmo_done;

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
  logic way_replay, itlb_miss, icache_miss, rvc_stitch, page_cross;
  logic fe_cer_valid;
  logic [1:0] fe_cer_type;
  logic [2:0] fe_cer_way;
  logic [6:0] fe_cer_index;
  logic [3:0] pmu_f2id;
  logic f2_valid_o, f2_hold_o, f2_ftq_id_o, f3_valid_o, f3_ftq_id_o;
  logic f3_meta_valid_o, f3_redirect_valid_o, inflight_o;
  logic [VA_W-1:0] f2_pc_o, f3_redirect_pc_o;
  logic [2:0] f3_redirect_ftq_id_o;
  logic f3_redirect_ftq_valid_o;

  // ---- F1 组队列（等价 pcgen：只有握手拍才推进）----
  localparam int QMAX = 8;
  logic [VA_W-1:0] q_pc [QMAX];
  int q_n = 0;
  int q_head = 0;

  assign f1_valid = (q_head < q_n) && !fence_pulse;   // 纯 fence.i 拍 f1_valid=0
  assign f1_pc    = q_pc[q_head];

  always_ff @(posedge clk) begin
    // 等价 pc_gen：握手拍推进；重定向 flush 拍 pipe 会**无条件**把 F1 组采进 F2
    // （不看 f1_ready），所以那一拍也必须推进，否则同一组会被再取一次（重复交付）。
    if (rst_n && f1_valid && (f1_ready || redir_pulse)) q_head <= q_head + 1;
  end

  task automatic issue(input [VA_W-1:0] pc);
    q_pc[q_n] = pc;
    q_n       = q_n + 1;
  endtask

  openpif_fetch_pipe dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .f1_valid_i (f1_valid), .f1_pc_i (f1_pc), .f1_ftq_id_i (f1_ftq),
      .f1_way_pred_i (f1_way), .f1_loop_hit_i (1'b0),
      .f1_bytes_valid_i (f1_bytes), .f1_branch_taken_i (1'b0),
      .f1_branch_pc_i (f1_bpc), .f1_branch_target_i ('0),
      .f3_pred_valid_i (1'b0), .f3_pred_pc_i ('0), .f3_dir_i ('0),
      .f3_target_i ('0), .f3_br_mask_i ('0), .f3_br_slots_i ('0),
      .f3_busy_i (1'b0),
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
      .l1i_inval_req_i (fence_pulse), .l1i_inval_busy_o (inv_busy),
      // I-593：icache CMO cacheop
      .l1i_cmo_req_i   (cmo_req), .l1i_cmo_op_i (cmo_op),
      .l1i_cmo_va_i    (cmo_va),  .l1i_cmo_done_o (cmo_done),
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
      .flush_i (flush_i), .f1_ready_o (f1_ready), .stall_o (stall),
      .stall_code_o (stall_code), .way_replay_o (way_replay),
      .itlb_miss_o (itlb_miss), .icache_miss_o (icache_miss),
      .rvc_stitch_o (rvc_stitch), .page_cross_o (page_cross),
      .fe_cer_valid_o (fe_cer_valid), .fe_cer_type_o (fe_cer_type),
      .fe_cer_way_o (fe_cer_way), .fe_cer_index_o (fe_cer_index),
      .pmu_f2id_o (pmu_f2id),
      // 观测口（本 TB 不判定，接出来避免 PINMISSING）
      .f2_valid_o (f2_valid_o), .f2_pc_o (f2_pc_o), .f2_hold_o (f2_hold_o),
      .f2_ftq_id_o (f2_ftq_id_o),
      .f3_valid_o (f3_valid_o), .f3_ftq_id_o (f3_ftq_id_o),
      .f3_meta_valid_o (f3_meta_valid_o),
      .f3_redirect_valid_o (f3_redirect_valid_o),
      .f3_redirect_pc_o (f3_redirect_pc_o),
      .f3_redirect_ftq_id_o (f3_redirect_ftq_id_o),
      .f3_redirect_ftq_valid_o (f3_redirect_ftq_valid_o),
      .inflight_o (inflight_o)
  );

  // ---- ITLB stub（pa = va）----
  assign itlb_resp_valid = 1'b1;
  // VA_W=39，PPN_W=28：PA[39] 在恒等映射下取 0（本 TB 地址 < 2^39）
  assign itlb_ppn   = {1'b0, itlb_req_va[VA_W-1:12]};
  assign itlb_perm  = 3'b100;
  assign itlb_fault = 2'd0;
  assign itlb_attr  = 6'd0;

  // =========================================================================
  // backing store + 单在飞 MSHR stub
  //   mem[set] = 64 B 行（测试地址都在 0x8000_0000 起的同一 4 KB 页内）
  // =========================================================================
  logic [511:0] mem [0:127];
  localparam int LAT = 6;          // 默认 fill 延迟（拍）

  logic [511:0] fill_data_q;       // 请求握手拍锁存的行内容（MSHR 的数据副本）
  logic [PA_W-1:0] mshr_pa_q;
  logic [15:0] mshr_cnt_q;
  logic        mshr_pend_q;
  int          req_cnt = 0;
  int          lat_sel = LAT;      // 下一个请求的 fill 延迟（测试可改）

  assign l1i_req_ready = !mshr_pend_q;

  always_ff @(posedge clk) begin
    fill_tag_we  <= 1'b0;
    fill_data_we <= 1'b0;
    if (!rst_n) begin
      mshr_pend_q <= 1'b0;
      mshr_cnt_q  <= '0;
      mshr_pa_q   <= '0;
      fill_data_q <= '0;
      req_cnt     <= 0;
    end else begin
      if (l1i_req_valid && l1i_req_ready) begin
        mshr_pend_q <= 1'b1;
        mshr_pa_q   <= l1i_req_pa;
        mshr_cnt_q  <= lat_sel[15:0];
        req_cnt     <= req_cnt + 1;
        // MSHR 在请求拍拿到的数据副本：之后改 mem 不会影响这次 fill。
        fill_data_q <= mem[l1i_req_pa[12:6]];
        $display("  [req %0t] pa=%h lat=%0d", $time, l1i_req_pa, lat_sel);
      end else if (mshr_pend_q) begin
        if (mshr_cnt_q == 16'd0) begin
          $display("  [fill %0t] pa=%h drop=%b", $time, mshr_pa_q, dut.fill_tag_drop);
          mshr_pend_q  <= 1'b0;
          fill_tag_we  <= 1'b1;
          // way 由 pa[13] 决定（确定性 ⇒ 同一 pa 的重取落同一 way）；va1/va2 这类
          // 「同 set 不同 tag」的行因此落不同 way（way0/way1）。
          fill_tag_addr<= {2'd0, mshr_pa_q[13], mshr_pa_q[12:6]};
          fill_tag_data<= {mshr_pa_q[PA_W-1:13], 1'b1};
          fill_data_we <= 1'b1;
          fill_data_addr <= {2'd0, mshr_pa_q[13], mshr_pa_q[12:6]};
          fill_data    <= fill_data_q;
          fill_strb    <= '1;
        end else begin
          mshr_cnt_q <= mshr_cnt_q - 16'd1;
        end
      end
    end
  end

  task automatic set_line(input [6:0] set, input [31:0] w);
    for (int i = 0; i < 16; i++) mem[set][i*32 +: 32] = w;
  endtask

  // ---- 交付观察：每次 ibuf 写记 (pc, inst0)，`dlv_cnt` 单调递增 ----
  localparam int MAXH = 256;
  logic [VA_W-1:0] h_pc [MAXH];
  logic [31:0]     h_i0 [MAXH];
  int dlv_cnt = 0;
  always_ff @(posedge clk) begin
    if (rst_n && ibuf_wr_valid && ibuf_wr_ready) begin
      if (dlv_cnt < MAXH) begin
        h_pc[dlv_cnt] <= ibuf_wr_pc[0];
        h_i0[dlv_cnt] <= ibuf_wr_inst[0];
      end
      dlv_cnt <= dlv_cnt + 1;
      $display("  [rec %0t] pc=%h inst0=%h cnt=%0d", $time, ibuf_wr_pc[0],
               ibuf_wr_inst[0], ibuf_wr_cnt);
    end
  end

  // ---- 清扫观测：busy 拍数、写脉冲数、地址序列、清扫期违例 ----
  int   busy_cycles = 0;
  int   sweep_writes = 0;
  logic [9:0] first_waddr = '1, last_waddr = '0;
  bit   mono_ok = 1'b1;
  bit   [1023:0] seen = '0;
  int   inval_ibuf_writes = 0;
  int   inval_f1_accepts = 0;
  bit   saw_inval_stall = 1'b0;

  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (inv_busy) begin
        busy_cycles <= busy_cycles + 1;
        if (ibuf_wr_valid && ibuf_wr_ready) inval_ibuf_writes <= inval_ibuf_writes + 1;
        if (f1_valid && f1_ready) inval_f1_accepts <= inval_f1_accepts + 1;
        if (stall && stall_code == 4'd6) saw_inval_stall <= 1'b1;
      end
      if (dut.tag_wr_en) begin
        sweep_writes <= sweep_writes + 1;
        if (sweep_writes == 0) first_waddr <= dut.tag_wr_addr;
        else if (dut.tag_wr_addr != (last_waddr + 10'd1)) mono_ok <= 1'b0;
        last_waddr <= dut.tag_wr_addr;
        seen[dut.tag_wr_addr] <= 1'b1;
      end
    end
  end

  task automatic clear_obs();
    busy_cycles = 0; sweep_writes = 0; first_waddr = '1; last_waddr = '0;
    mono_ok = 1'b1; seen = '0; inval_ibuf_writes = 0; inval_f1_accepts = 0;
    saw_inval_stall = 1'b0;
  endtask

  task automatic run(input int n);
    repeat (n) @(negedge clk);
  endtask

  // 发一个 fence.i 单拍脉冲（flush_i 与 inval_req 同源，与 fetch_top 一致）
  task automatic do_fence();
    @(negedge clk);
    fence_pulse = 1'b1;
    @(negedge clk);
    fence_pulse = 1'b0;
  endtask

  // 发一个非 fence 的 flush（trap / E1 改道）：只有 flush_i，不启动清扫
  task automatic do_redirect();
    @(negedge clk);
    redir_pulse = 1'b1;
    @(negedge clk);
    redir_pulse = 1'b0;
  endtask

  // I-593：发一次 icache CMO cacheop（电平握手：req 保持到 done，再撤 1 拍）。
  // op=2'b10 单行（ipa/iva Bare 口径同路径）；op=2'b01 整表（iall/ialls 等价）。
  task automatic do_cmo(input [1:0] op, input [63:0] va);
    int g;
    @(negedge clk);
    cmo_req = 1'b1; cmo_op = op; cmo_va = va;
    g = 0;
    while (!cmo_done && g < 4000) begin
      @(negedge clk);
      g++;
    end
    check(cmo_done, $sformatf("cmo op=%0b done asserted while req held", op));
    check(g > 0 && g < 4000, $sformatf("cmo op=%0b completed in finite time (%0d cycles)", op, g));
    @(negedge clk);
    cmo_req = 1'b0;
    run(2);
  endtask

  task automatic wait_sweep();
    int guard = 0;
    while (inv_busy && guard < 4000) begin
      @(negedge clk);
      guard++;
    end
    check(guard < 4000, "sweep terminated within 4000 cycles");
    run(20);
  endtask

  // 等一组（pc 起始）交付完（16 条 = 12+4 两次 ibuf 写），并核对首条指令。
  task automatic expect_group(input [VA_W-1:0] pc, input [31:0] inst,
                              input string tag);
    int mark = dlv_cnt;
    int guard = 0;
    bit found, inst_ok;
    while (guard < 600 && dlv_cnt < mark + 2) begin
      @(negedge clk);
      guard++;
    end
    check(dlv_cnt == mark + 2,
          $sformatf("%s: group %h delivered as 12+4 (writes=%0d)", tag, pc, dlv_cnt - mark));
    found = 1'b0; inst_ok = 1'b0;
    for (int i = mark; i < dlv_cnt && i < MAXH; i++) begin
      if (h_pc[i] == pc) begin
        found   = 1'b1;
        inst_ok = (h_i0[i] == inst);
      end
    end
    check(found, $sformatf("%s: delivered group pc = %h", tag, pc));
    check(inst_ok, $sformatf("%s: group %h carries %h", tag, pc, inst));
  endtask

  int seen_n;
  int req_mark;
  int dlv_mark;
  initial begin
    wait (rst_n === 1'b0);
    repeat (2) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // =====================================================================
    // A) 自修改代码：fence.i 之后重取拿到新内容
    // =====================================================================
    set_line(7'd64, 32'h0AA00093);          // 0x8000_1000: addi x1,x0,0xAA（旧）
    req_mark = req_cnt;
    issue(39'h8000_1000);
    expect_group(39'h8000_1000, 32'h0AA00093, "A-old");
    check(req_cnt - req_mark == 1, "A: exactly one row request before fence.i");

    // 后端存储改成新指令（L1I 里的旧行还在）
    set_line(7'd64, 32'h0BB00093);          // addi x1,x0,0xBB（新）
    clear_obs();
    dlv_mark = dlv_cnt;
    do_fence();
    wait_sweep();
    check(dlv_cnt == dlv_mark, "A: fence.i sweep delivers nothing (pipe flushed)");
    check(inval_ibuf_writes == 0, "A: no ibuf write while the sweep runs");
    check(inval_f1_accepts == 0, "A: F1 is not accepted while the sweep runs");
    check(saw_inval_stall, "A: PMU stall classified as L1I invalidation (code 6)");

    req_mark = req_cnt;
    issue(39'h8000_1000);
    expect_group(39'h8000_1000, 32'h0BB00093, "A-new");
    check(req_cnt - req_mark == 1, "A: refetch after fence.i misses (a new row request is issued)");
    $display("  [A] refetch req=%0d inst0=%h", req_cnt - req_mark, h_i0[dlv_cnt - 2]);

    // =====================================================================
    // C) 清扫时长 / 写覆盖 / 停取指（干净清扫：没有在飞 fill、无取指组）
    // =====================================================================
    clear_obs();
    dlv_mark = dlv_cnt;
    do_fence();
    wait_sweep();
    check(busy_cycles == 1024, "C: l1i_inval_busy is high for exactly 1024 cycles");
    check(sweep_writes == 1024, "C: exactly 1024 tag write pulses");
    check(first_waddr == 10'd0, "C: sweep starts at {way=0,set=0}");
    check(last_waddr == 10'd1023, "C: sweep ends at {way=7,set=127}");
    check(mono_ok, "C: sweep address increments by one each cycle");
    seen_n = 0;
    for (int i = 0; i < 1024; i++) if (seen[i]) seen_n++;
    check(seen_n == 1024, "C: all 1024 {way,set} lanes written exactly once");
    check(inval_f1_accepts == 0 && inval_ibuf_writes == 0,
          "C: frontend is halted for the whole sweep");
    check(dlv_cnt == dlv_mark, "C: nothing delivered during the sweep");
    $display("  [C] busy=%0d writes=%0d lanes=%0d", busy_cycles, sweep_writes, seen_n);

    // =====================================================================
    // D) 清扫覆盖最后一个 set（127）：0x8000_1FC0 -> set 127
    // =====================================================================
    set_line(7'd127, 32'h0CC00093);         // 旧
    req_mark = req_cnt;
    issue(39'h8000_1FC0);
    expect_group(39'h8000_1FC0, 32'h0CC00093, "D-old");
    check(req_cnt - req_mark == 1, "D: set-127 line filled (old)");
    set_line(7'd127, 32'h0DD00093);         // 新
    clear_obs();
    do_fence();
    wait_sweep();
    req_mark = req_cnt;
    issue(39'h8000_1FC0);
    expect_group(39'h8000_1FC0, 32'h0DD00093, "D-new");
    check(req_cnt - req_mark == 1, "D: set-127 line misses after the sweep");

    // =====================================================================
    // B1) epoch：请求在 fence.i 之前发出，fill 落在**清扫期间**
    // =====================================================================
    set_line(7'd65, 32'h0E100093);          // 0x8000_1040 旧
    lat_sel = 200;                          // fill 落在 1024 拍清扫窗口内
    req_mark = req_cnt;
    issue(39'h8000_1040);
    for (int i = 0; i < 400 && req_cnt == req_mark; i++) @(negedge clk);
    check(req_cnt - req_mark == 1, "B1: row request issued before fence.i");
    set_line(7'd65, 32'h0F100093);          // 新（MSHR 里仍是旧数据）
    dlv_mark = dlv_cnt;
    do_fence();
    run(220);                               // 旧 fill 在此期间到达并被丢弃
    check(inv_busy, "B1: stale fill arrives while the sweep is still running");
    check(!mshr_pend_q, "B1: stale fill was delivered to the L1I write port");
    wait_sweep();
    check(dlv_cnt == dlv_mark, "B1: the stale fill did not resurrect the old line (no delivery)");
    req_mark = req_cnt;
    issue(39'h8000_1040);
    expect_group(39'h8000_1040, 32'h0F100093, "B1-new");
    check(req_cnt - req_mark == 1, "B1: refetch after the sweep issues a NEW row request");
    $display("  [B1] refetch req=%0d inst0=%h", req_cnt - req_mark, h_i0[dlv_cnt - 2]);

    // =====================================================================
    // B2) epoch：旧 fill 在 busy 撤销**之后**、新请求被接收**之前**到达
    // =====================================================================
    set_line(7'd66, 32'h0E200093);          // 0x8000_1080 旧
    lat_sel = 1400;                         // > 1024：fill 落在清扫结束之后
    req_mark = req_cnt;
    issue(39'h8000_1080);
    for (int i = 0; i < 400 && req_cnt == req_mark; i++) @(negedge clk);
    check(req_cnt - req_mark == 1, "B2: row request issued before fence.i");
    set_line(7'd66, 32'h0F200093);          // 新（MSHR 里仍是旧数据）
    dlv_mark = dlv_cnt;
    do_fence();
    wait_sweep();
    req_mark = req_cnt;
    issue(39'h8000_1080);                   // 清扫后立刻重取：F2 停在 miss，等 fill
    // 等旧 fill 送达（单在飞：此时新请求还不能被接收）
    for (int i = 0; i < 1600 && mshr_pend_q; i++) @(negedge clk);
    check(!mshr_pend_q, "B2: stale fill delivered after the sweep");
    check(req_cnt == req_mark, "B2: no new request accepted while the stale fill was in flight");
    check(dlv_cnt == dlv_mark, "B2: the stale fill did not resurrect the old line");
    lat_sel = LAT;                          // 新请求的 fill 用短延迟
    expect_group(39'h8000_1080, 32'h0F200093, "B2-new");
    check(req_cnt - req_mark == 1, "B2: a new row request is issued after the stale fill");
    $display("  [B2] refetch req=%0d inst0=%h", req_cnt - req_mark, h_i0[dlv_cnt - 2]);

    // =====================================================================
    // F) 清扫期间来一个非 fence 的 flush（trap/E1 改道）：F1 上的目标组必须
    //    被采进 F2、冻结过清扫、清扫后重读 tag/data 再判定 —— 不丢组、不拿
    //    清扫中途的旧 tag 判命中。
    // =====================================================================
    set_line(7'd67, 32'h0E300093);          // 0x8000_10C0 旧
    lat_sel = LAT;
    req_mark = req_cnt;
    issue(39'h8000_10C0);
    expect_group(39'h8000_10C0, 32'h0E300093, "F-old");
    check(req_cnt - req_mark == 1, "F: target line filled (old)");
    set_line(7'd67, 32'h0F300093);          // 新：清扫后必须读到它
    clear_obs();
    dlv_mark = dlv_cnt;
    do_fence();                             // 起清扫（F1 此时没有组）
    run(60);
    check(inv_busy, "F: sweep is running when the redirect arrives");
    req_mark = req_cnt;
    issue(39'h8000_10C0);                   // 重定向目标组（F1 上）
    do_redirect();                          // 清扫期间的 flush：pipe 采 F1 组进 F2
    wait_sweep();
    check(dlv_cnt == dlv_mark + 2, "F: exactly one group delivered (no duplicate / no loss)");
    begin
      bit found, iok;
      found = 1'b0; iok = 1'b0;
      for (int i = dlv_mark; i < dlv_cnt && i < MAXH; i++)
        if (h_pc[i] == 39'h8000_10C0) begin found = 1'b1; iok = (h_i0[i] == 32'h0F300093); end
      check(found, "F: the frozen redirect target is delivered after the sweep");
      check(iok, "F: the frozen group is re-read after the sweep (new content, not the stale tag)");
    end
    check(req_cnt - req_mark == 1, "F: the frozen group misses exactly once after the sweep");
    $display("  [F] req=%0d writes=%0d inst0=%h", req_cnt - req_mark, dlv_cnt - dlv_mark,
             h_i0[dlv_cnt - 2]);

    // =====================================================================
    // E) busy 期间再来一条 fence.i：不重启清扫、不丢行
    // =====================================================================
    clear_obs();
    lat_sel = LAT;
    do_fence();
    run(10);
    check(inv_busy, "E: sweep is running");
    do_fence();                             // 第二拍脉冲（busy 期间）
    wait_sweep();
    check(busy_cycles <= 1024 + 8,
          "E: a mid-sweep fence.i does not restart the 1024-cycle sweep");
    req_mark = req_cnt;
    issue(39'h8000_1000);
    expect_group(39'h8000_1000, 32'h0BB00093, "E");
    check(req_cnt - req_mark == 1, "E: fetch after back-to-back fence.i misses once");

    // =====================================================================
    // G) I-593 单行 cacheop（icache.ipa / iva Bare 口径，引擎 op=2'b10）：
    //    只清命中行 —— 目标行重取 miss 且拿到新指令（SMC 判据），同 set 其他
    //    way 与非目标行保持 hit，epoch 窗口内的旧 fill 被丢弃。
    //    （iva 与 ipa 在引擎级同一 op/路径：iva 的「有效地址==物理地址」口径
    //    由 ex_sys 直用 rs1 保证，本 TB 的 ITLB pa=va 恒等桩正是该口径。）
    // =====================================================================
    // 注：backing 模型按 set 存一行（mem[set]），同 set 的两个 way 内容相同；
    // way 身份由 pa[13]（⇒ tag bit0）区分 —— 失效判定只看 tag，不受内容影响。
    set_line(7'd16, 32'h0CC00093);          // va1 = 0x8000_0400（set 16, way0）旧
                                            // va2 = 0x8000_2400（同 set 16, bit13 ⇒ way1）
    set_line(7'd80, 32'h0DD00093);          // va3 = 0x8000_1400（set 80，非目标行）
    req_mark = req_cnt;
    issue(39'h8000_0400);
    expect_group(39'h8000_0400, 32'h0CC00093, "G-va1");
    issue(39'h8000_2400);
    expect_group(39'h8000_2400, 32'h0CC00093, "G-va2");
    issue(39'h8000_1400);
    expect_group(39'h8000_1400, 32'h0DD00093, "G-va3");
    check(req_cnt - req_mark == 3, "G: three distinct lines filled before the line cacheop");
    // epoch 注入：va4 = 0x8000_0480（set 18）的请求先发、fill 落在 cacheop 窗口内
    set_line(7'd18, 32'h0EE00093);          // va4 旧
    lat_sel = 300;
    req_mark = req_cnt;
    issue(39'h8000_0480);
    for (int i = 0; i < 400 && req_cnt == req_mark; i++) @(negedge clk);
    check(req_cnt - req_mark == 1, "G: va4 row request issued before the line cacheop");
    set_line(7'd18, 32'h0FF00093);          // va4 新（MSHR 里仍是旧数据）
    // 目标行 backing store 改新指令
    set_line(7'd16, 32'h0BB00093);          // va1 新
    clear_obs();
    dlv_mark = dlv_cnt;
    do_cmo(2'b10, 64'h0000_8000_0400);      // icache.ipa/iva：目标 = va1 所在行
    check(inv_busy || busy_cycles > 0, "G: line cacheop froze the frontend (busy)");
    check(busy_cycles < 32, "G: line cacheop is short (no 1024-lane sweep)");
    check(sweep_writes == 1, "G: exactly one tag lane written (only the hit way)");
    check(first_waddr[6:0] == 7'd16 && last_waddr[6:0] == 7'd16,
          "G: the written lane is in the target set 16");
    check(inval_f1_accepts == 0 && inval_ibuf_writes == 0,
          "G: frontend is halted during the line cacheop");
    check(saw_inval_stall, "G: PMU stall classified as L1I invalidation (code 6)");
    run(400);                               // 旧 fill（va4）在窗口内到达并被丢弃
    check(!mshr_pend_q, "G: the stale va4 fill was delivered to the L1I write port");
    check(dlv_cnt == dlv_mark, "G: the stale va4 fill did not resurrect the old line");
    // 真核里 retire 的 FE flush（fencei 子类脉冲、无 sweep）在此刻截断年轻取指；
    // TB 用 do_redirect 等价清除 op 前卡在 F2 miss 的 va4 组。
    do_redirect();
    // (a) 目标行：重取 miss 且拿到新指令（SMC 判据）
    req_mark = req_cnt;
    issue(39'h8000_0400);
    expect_group(39'h8000_0400, 32'h0BB00093, "G-new");
    check(req_cnt - req_mark == 1, "G(a): target line misses after the line cacheop");
    // (b) 同 set 其他 way：仍 hit、内容不变
    req_mark = req_cnt;
    issue(39'h8000_2400);
    expect_group(39'h8000_2400, 32'h0CC00093, "G-va2-keep");
    check(req_cnt - req_mark == 0, "G(b): sibling way in the same set still hits");
    // (c) 非目标行：仍 hit
    req_mark = req_cnt;
    issue(39'h8000_1400);
    expect_group(39'h8000_1400, 32'h0DD00093, "G-va3-keep");
    check(req_cnt - req_mark == 0, "G(c): non-target line still hits");
    // (d) epoch 窗口的 va4：旧 fill 已丢，重取发新请求并拿到新指令
    req_mark = req_cnt;
    issue(39'h8000_0480);
    expect_group(39'h8000_0480, 32'h0FF00093, "G-va4-new");
    check(req_cnt - req_mark == 1, "G(d): va4 refetch issues a NEW row request");
    lat_sel = LAT;

    // =====================================================================
    // H) I-593 整表 cacheop（icache.iall / ialls，引擎 op=2'b01）：与 fence.i
    //    的 sweep 等价 —— 1024 拍、1024 个 lane 写全覆盖；iall 与 ialls 在本核
    //    单核等价（两次 op=01 走同一序列，第二次操作数无关）。
    // =====================================================================
    set_line(7'd96, 32'h0A100093);          // va5 = 0x8000_1800（set 96）旧
    req_mark = req_cnt;
    issue(39'h8000_1800);
    expect_group(39'h8000_1800, 32'h0A100093, "H-old");
    set_line(7'd96, 32'h0B100093);          // va5 新
    clear_obs();
    dlv_mark = dlv_cnt;
    do_cmo(2'b01, 64'd0);                   // icache.iall
    check(busy_cycles >= 1024 && busy_cycles <= 1024 + 8,
          "H: iall busy is the 1024-cycle sweep (+done hold)");
    check(sweep_writes == 1024, "H: iall writes exactly 1024 lanes");
    seen_n = 0;
    for (int i = 0; i < 1024; i++) if (seen[i]) seen_n++;
    check(seen_n == 1024, "H: iall covers all 1024 {way,set} lanes");
    check(inval_f1_accepts == 0 && inval_ibuf_writes == 0,
          "H: frontend is halted for the whole iall");
    check(dlv_cnt == dlv_mark, "H: nothing delivered during the iall");
    req_mark = req_cnt;
    issue(39'h8000_1800);
    expect_group(39'h8000_1800, 32'h0B100093, "H-new");
    check(req_cnt - req_mark == 1, "H: iall makes the line miss and refetch gets the new instruction");
    // ialls：与 iall 等价（同一 op=01 序列，操作数被忽略）
    clear_obs();
    do_cmo(2'b01, 64'hDEAD_BEEF_FFFF_0000); // icache.ialls（单核等价 iall）
    check(busy_cycles >= 1024 && busy_cycles <= 1024 + 8,
          "H: ialls busy matches the iall sweep length");
    check(sweep_writes == 1024, "H: ialls writes exactly 1024 lanes (equivalent to iall)");
    req_mark = req_cnt;
    issue(39'h8000_1800);
    expect_group(39'h8000_1800, 32'h0B100093, "H-ialls");
    check(req_cnt - req_mark == 1, "H: ialls also invalidates the line (refetch misses)");
    lat_sel = LAT;

    $display("TB fence_inval: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_fence_inval failed");
    $finish;
  end

  initial begin
    #2000000;
    $fatal(1, "tb_fence_inval timeout");
  end
endmodule
