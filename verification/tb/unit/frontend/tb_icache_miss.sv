// tb_icache_miss.sv — openpif_fetch_pipe L1I/ITLB/fault/alias 单元 TB
//
// 覆盖：
//   1) 冷缺失：8 路扫描后发 `l1i_req`，stub 延迟回填（512 bit 单拍写），命中后交付；
//   2) 路预测失败（行在 way 5，预测 way 0）：顺序扫描命中，不 flush、上报 WAY_REPLAY；
//   3) ITLB fault：faulting 组产生**一个** ibuf 条目并把异常带进指令流
//      （exc_valid + cause=12），侧带 `fe_exc_valid` 恰好 1 拍；
//   4) 连续两个 fault 组：两个带异常的条目、两拍侧带，不合并；
//   5) VIPT 别名（VA[12]!=PA[12]）：翻转 set 重扫必须从预测 way 开始，
//      否则假 miss + 同一 PA 两份副本（frontend.md §3）；
//   6) I-51 way predictor：命中后回训，第二次访问从上次命中路起步（单次探测）；
//   7) 预测路已不含该行时扫描回绕，仍命中且不发新行请求（预测错只是花拍数）。
//
// F1 由"按 f1_ready 推进的组队列"驱动，等价 pcgen：presented 组不会重复、不会丢。
`timescale 1ns/1ps

module tb_icache_miss;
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
  logic [6:0] f1_bytes;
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
  logic way_replay, itlb_miss, icache_miss, rvc_stitch, page_cross;
  logic fe_cer_valid;
  logic [1:0] fe_cer_type;
  logic [2:0] fe_cer_way;
  logic [6:0] fe_cer_index;
  logic [3:0] pmu_f2id;

  // ---- F1 组队列（等价 pcgen：只有握手拍才推进）----
  localparam int QMAX = 32;
  logic [VA_W-1:0] q_pc [QMAX];
  logic [6:0]      q_bytes [QMAX];
  int q_n = 0;
  int q_head = 0;

  assign f1_valid = (q_head < q_n);
  assign f1_pc    = q_pc[q_head];
  assign f1_bytes = f1_valid ? q_bytes[q_head] : 7'd64;

  always_ff @(posedge clk) begin
    if (rst_n && f1_valid && f1_ready) q_head <= q_head + 1;
  end

  task automatic issue(input [VA_W-1:0] pc);
    q_pc[q_n]    = pc;
    q_bytes[q_n] = 7'd64;
    q_n          = q_n + 1;
  endtask

  // way predictor 单元定向：即使主树把 `WAY_PRED_EN` 默认关掉（等 hp10 顺序问题
  // 收尾），本 TB 也显式打开它——T6/T7 验证的就是表项本身（起点 + 回训 + 回绕）。
  openpif_fetch_pipe #(.WAY_PRED_EN(1'b1)) dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .f1_valid_i (f1_valid), .f1_pc_i (f1_pc), .f1_ftq_id_i (f1_ftq),
      .f1_way_pred_i (f1_way), .f1_loop_hit_i (1'b0),
      .f1_bytes_valid_i (f1_bytes), .f1_branch_taken_i (1'b0),
      .f1_branch_pc_i (f1_bpc),
      .itlb_req_valid_o (itlb_req_valid), .itlb_req_va_o (itlb_req_va),
      .itlb_req_ready_i (itlb_req_ready), .itlb_resp_valid_i (itlb_resp_valid),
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

  // ---- I-TLB stub（pa = va；fault / 别名 / 走查延迟可注入）----
  // 正常模式：命中当拍恒有响应（frontend.md §4）。
  // 走查模式（T8）：真实 uTLB 语义——请求握手后 `req_ready=0` 等 fill，fill 只给
  // **一拍**响应，之后再请求同 VA 才是同拍命中（openpif_itlb.sv:177）。
  logic [1:0] fault_inject = 2'd0;
  logic       alias_pa     = 1'b0;   // 翻转 PA[12]（PPN bit0），制造 VIPT 别名
  logic       walk_mode    = 1'b0;   // 1: 走查模式
  logic       walk_hit_q   = 1'b0;   // 走查已完成，后续请求同拍命中
  logic       walk_pend_q  = 1'b0;   // 走查进行中（req_ready=0）
  int         walk_left    = 0;
  logic       walk_rsp     = 1'b0;   // fill 响应（单拍）
  localparam int WALK_LAT  = 4;      // 走查拍数（>1 才能让 tag Q 早于响应就绪）

  logic itlb_req_ready;
  assign itlb_req_ready  = walk_mode ? ~walk_pend_q : 1'b1;
  assign itlb_resp_valid = walk_mode
                           ? (walk_rsp || (walk_hit_q && itlb_req_valid && itlb_req_ready))
                           : 1'b1;
  always_ff @(posedge clk) begin
    if (!rst_n || !walk_mode) begin
      walk_pend_q <= 1'b0;
      walk_hit_q  <= 1'b0;
      walk_rsp    <= 1'b0;
      walk_left   <= 0;
    end else begin
      walk_rsp <= 1'b0;
      if (!walk_hit_q && !walk_pend_q && itlb_req_valid && itlb_req_ready) begin
        walk_pend_q <= 1'b1;
        walk_left   <= WALK_LAT;
      end else if (walk_pend_q) begin
        if (walk_left > 0) walk_left <= walk_left - 1;
        else begin
          walk_pend_q <= 1'b0;
          walk_hit_q  <= 1'b1;
          walk_rsp    <= 1'b1;
        end
      end
    end
  end
  assign itlb_ppn   = itlb_req_va[PA_W-1:12] ^ {{(PPN_W-1){1'b0}}, alias_pa};
  assign itlb_perm  = 3'b100;
  assign itlb_fault = fault_inject;
  assign itlb_attr  = 6'd0;

  // ---- 交付观察 ----
  localparam int MAXREC = 512;
  logic [VA_W-1:0] rec_pc [MAXREC];
  logic            rec_exc [MAXREC];
  logic [4:0]      rec_cause [MAXREC];
  int rec_n = 0;
  int rec_exc_n = 0;
  always_ff @(posedge clk) begin
    if (rst_n && ibuf_wr_valid && ibuf_wr_ready) begin
      for (int i = 0; i < FETCH_INST; i++) begin
        if (i < int'(ibuf_wr_cnt)) begin
          rec_pc[rec_n + i]    <= ibuf_wr_pc[i];
          rec_exc[rec_n + i]   <= ibuf_wr_exc[i];
          rec_cause[rec_n + i] <= ibuf_wr_cause[i];
        end
      end
      rec_n <= rec_n + int'(ibuf_wr_cnt);
      if (ibuf_wr_exc[0]) rec_exc_n <= rec_exc_n + 1;
    end
  end

  // ---- 侧带脉冲观察：每拍 fe_exc_valid=1 记一次（含 pc）----
  int exc_cycles = 0;
  logic [VA_W-1:0] exc_pc_at [16];
  always_ff @(posedge clk) begin
    if (rst_n && fe_exc_valid) begin
      if (exc_cycles < 16) exc_pc_at[exc_cycles] <= fe_exc_pc;
      exc_cycles <= exc_cycles + 1;
    end
  end

  // ---- 缺失/重放监控 ----
  int          req_cnt = 0;
  int          replay_cnt = 0;
  logic [PA_W-1:0] req_pa = '0;
  logic [3:0]  stall_seen = '0;
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (l1i_req_valid && l1i_req_ready) begin
        req_cnt <= req_cnt + 1;
        req_pa  <= l1i_req_pa;
      end
      if (stall) stall_seen <= stall_seen | stall_code;
      if (way_replay) replay_cnt <= replay_cnt + 1;
    end
  end

  task automatic fill_line(input [VA_W-1:0] va, input [2:0] way, input [511:0] data);
    logic [6:0] set;
    logic [L1I_TAG_W-1:0] tag;
    set = va[12:6];
    tag = va[PA_W-1:BLK_W+L1I_IDX_W];
    fill_tag_we   = 1'b1;
    fill_tag_addr = {way, set};
    fill_tag_data = {tag, 1'b1};
    fill_data_we   = 1'b1;
    fill_data_addr = {way, set};
    fill_data      = data;
    fill_strb      = '1;
    @(negedge clk);
    fill_tag_we  = 1'b0;
    fill_data_we = 1'b0;
  endtask

  // 别名 VA：PA[12] 与 VA[12] 不同，行落在兄弟 set（PA 高位不变）
  task automatic fill_line_alias(input [VA_W-1:0] va, input [2:0] way, input [511:0] data);
    logic [6:0] set;
    logic [L1I_TAG_W-1:0] tag;
    // 别名重扫的 set 翻转位必须与 RTL 一致（`SET_ALIAS_MASK = 1<<(SET_W-1)`，
    // 即翻 VA[12]；早前 TB 用翻 VA[6]，7a0221f4b 把 RTL 改成翻 VA[12] 后这里就对不上）
    set = va[12:6] ^ 7'(1 << (7 - 1));
    tag = va[PA_W-1:BLK_W+L1I_IDX_W];
    fill_tag_we   = 1'b1;
    fill_tag_addr = {way, set};
    fill_tag_data = {tag, 1'b1};
    fill_data_we   = 1'b1;
    fill_data_addr = {way, set};
    fill_data      = data;
    fill_strb      = '1;
    @(negedge clk);
    fill_tag_we  = 1'b0;
    fill_data_we = 1'b0;
  endtask

  task automatic drain();
    repeat (30) @(negedge clk);
  endtask

  initial begin
    logic [511:0] line;
    wait (rst_n === 1'b0);
    repeat (2) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    line = '0;
    for (int i = 0; i < 16; i++) line[i*32 +: 32] = 32'h0000_0013;

    // ---- T1: 冷缺失 → l1i_req → 延迟回填 → 命中交付 ----
    issue(39'h8000_1000);
    drain();
    check(req_cnt == 1, "cold miss issues exactly one l1i_req");
    check(req_pa == 40'h8000_1000, "row request pa = line base");
    check(rec_n == 0, "no ibuf write while the line is missing");
    check((stall_seen & 4'd2) != 4'd0, "stall classified as ICACHE_MISS");

    fill_line(39'h8000_1000, 3'd2, line);
    drain();
    check(rec_n == 16, "after refill the whole 64B line is delivered (16 x 32b)");
    check(rec_pc[0] == 39'h8000_1000, "first delivered pc");

    // ---- T2: 路预测错（行在 way 5，预测 way 0）→ 扫描命中，不 flush ----
    replay_cnt = 0; stall_seen = '0; rec_n = 0; req_cnt = 0;
    fill_line(39'h8000_2000, 3'd5, line);
    issue(39'h8000_2000);
    drain();
    check(rec_n == 16, "way mispredict still delivers the whole group");
    check(replay_cnt >= 1, "way replay reported");
    check(req_cnt == 0, "way hit does not issue a new row request");
    check((stall_seen & 4'd4) != 4'd0, "stall classified as WAY_REPLAY");

    // ---- T3: 单个 ITLB fault → 1 条目带异常 + 侧带 1 拍 ----
    rec_n = 0; rec_exc_n = 0; exc_cycles = 0;
    fault_inject = 2'd2;                 // page fault
    issue(39'h8000_3000);
    drain();
    fault_inject = 2'd0;
    check(rec_n == 1, "faulting group produces exactly one ibuf entry");
    check(rec_exc_n == 1 && rec_exc[0] === 1'b1, "the entry carries exc_valid");
    check(rec_cause[0] == 5'd12, "in-band exc cause = instruction page fault");
    check(rec_pc[0] == 39'h8000_3000, "exception entry pc = faulting group start");
    check(exc_cycles == 1, "fe_exc_valid high for exactly one cycle (one group)");
    check(exc_pc_at[0] == 39'h8000_3000, "side-band exc pc = group start");

    // ---- T4: 连续两个 fault 组 → 两条目、两拍侧带、不合并 ----
    rec_n = 0; rec_exc_n = 0; exc_cycles = 0;
    fault_inject = 2'd2;
    issue(39'h8000_4000);
    issue(39'h8000_4040);
    drain();
    fault_inject = 2'd0;
    check(rec_n == 2, "two faulting groups -> two ibuf entries");
    check(rec_exc_n == 2, "both entries carry exc_valid (no collapse)");
    check(rec_cause[0] == 5'd12 && rec_cause[1] == 5'd12, "both causes = 12");
    check(rec_pc[0] == 39'h8000_4000 && rec_pc[1] == 39'h8000_4040,
          "each fault entry keeps its own pc");
    check(exc_cycles == 2, "side-band high exactly 2 cycles (1 per group)");
    check(exc_pc_at[0] == 39'h8000_4000 && exc_pc_at[1] == 39'h8000_4040,
          "side-band pc per group");
    $display("  [B2] faults: entries=%0d exc_entries=%0d sideband_cycles=%0d (2 groups, 1 cycle each)",
             rec_n, rec_exc_n, exc_cycles);

    // ---- T5: VIPT 别名 → 兄弟 set 重扫必须从预测 way 开始 ----
    rec_n = 0; req_cnt = 0; replay_cnt = 0;
    alias_pa = 1'b1;
    fill_line_alias(39'h8000_5000, 3'd0, line);
    issue(39'h8000_5000);
    drain();
    alias_pa = 1'b0;
    check(rec_n == 16, "alias rescan finds the sibling-set line");
    check(req_cnt == 0, "alias rescan compares the predicted way (no false miss)");
    check(rec_pc[0] == 39'h8000_5000, "alias group pc correct");

    // ---- T6: way predictor 回训（I-51）→ 第二次访问从上次命中路起步 ----
    //   set0 现被 T2 训练成 way5，而新行在 way2 ⇒ 第一次访问从 way5 起扫
    //   （5→6→7→0→1→2，重放计数递增）；命中后表更新为 way2，第二次访问应当
    //   **单次探测**命中（端口 f1_way 恒 0，能命中只能来自表）。
    rec_n = 0; req_cnt = 0; replay_cnt = 0;
    fill_line(39'h8000_8000, 3'd2, line);
    issue(39'h8000_8000);
    drain();
    check(rec_n == 16, "predictor cold access delivers the whole group");
    check(replay_cnt >= 1, "stale prediction replays before reaching way 2");
    rec_n = 0; replay_cnt = 0;
    issue(39'h8000_8000);
    drain();
    check(rec_n == 16, "retrained prediction still delivers the whole group");
    check(replay_cnt == 0, "scan starts at the trained way (single probe)");

    // ---- T7: 预测路已不含该行 → 扫描回绕仍命中（预测错只花拍数）----
    //   表项此时是 way2，新行填到 way0 ⇒ 起点 2，扫描 2,3..7,0 回绕命中。
    rec_n = 0; req_cnt = 0; replay_cnt = 0;
    fill_line(39'h8000_C000, 3'd0, line);
    issue(39'h8000_C000);
    drain();
    check(rec_n == 16, "wrap-around scan delivers the group");
    check(req_cnt == 0, "no false miss when wrapping past the predicted way");
    check(replay_cnt >= 1, "scan advanced past the trained way");
    rec_n = 0; replay_cnt = 0;
    issue(39'h8000_C000);
    drain();
    check(rec_n == 16, "predictor retrains to the new hit way");
    check(replay_cnt == 0, "retrained scan is single-probe");

    // ---- T8: 单拍走查响应 + way 预测失配 → 必须自恢复（smoke_bus 0xbe）----
    //   ITLB 走查的 fill 响应只给一拍；若它恰好落在「tag 命中 way ≠ 在途 data Q
    //   所属 way」的拍上，本拍只能重放 data 读（Q 下一拍才对齐），响应被用掉。
    //   旧实现 done 停在 1 ⇒ 不再请求、也不会再有响应 ⇒ 永久 ST_ITLB_MISS。
    rec_n = 0; req_cnt = 0; replay_cnt = 0; stall_seen = '0;
    walk_mode = 1'b1;
    fill_line(39'h8000_04C0, 3'd3, line);   // set 19：行在 way 3
    f1_way = 3'd5;                          // 预测 way 5（表项未训练）
    issue(39'h8000_04C0);
    drain();                                 // 远超走查延迟
    f1_way = 3'd0;
    walk_mode = 1'b0;
    check(rec_n == 16, "walk response + way mispredict still delivers the group");
    check(req_cnt == 0, "no false row request after the walk response");
    check(replay_cnt >= 1, "data-way replay happened on the walk-response cycle");
    check((stall_seen & 4'd4) != 4'd0, "stall classified as WAY_REPLAY");
    drain();

    $display("TB icache_miss: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_icache_miss failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_icache_miss timeout");
  end
endmodule
