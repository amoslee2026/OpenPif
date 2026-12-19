// tb_l1i_tagw.sv — 8-way 并行 tag 字（候选 B）定向单元 TB
//
// 覆盖（l1i_parallel_tag.md §2/§4/§12）：
//   A. 存储体（openpif_sram_l1i_tagw）
//      A1 8 个 way 各写一次：整字一次读出，只有目标 lane 变化、其余 lane 保持；
//      A2 invalidate：对单 lane 写 {tag, 1'b0}，只有该 lane 的 valid 清掉；
//      A3 bank 同拍冲突：对同一 set 同拍读 + 写（way5，属于第二个宏），读回旧值
//         （WR_BYPASS=0），下一拍读回新值；
//      A4 set 独立：两个 set 的同一 way 互不影响；
//      A5 parity 注入：翻转匹配 lane 与非匹配 lane 的载荷各一次，`rd_par_err_o`
//         只在对应 lane 置 1（存储 parity 不受影响，下拍恢复正常）；
//      A6 背靠背换 set 读：连续两拍读不同 set，Q 各自正确。
//   B. 取指消费（openpif_fetch_pipe，WAY_PRED_EN=0）
//      B1 8 个 set × 8 个不同 way 的组背靠背取指：tag 整字比较 + 命中 way 选择 +
//         data way 重放全部正确（way 预测恒 0，7 个组需要一次 replay）；
//      B2 冷缺失：无命中 → 一次 l1i_req → fill 后交付，期间无 ibuf 写；
//      B3 fill 后一拍（tag Q 仍是旧值）不得误判 miss、不得重复发 l1i_req；
//      B4 改道后旧页的走查响应不得污染本组 PA：已缓存行不得被重复请求/填充
//         （core 级 multitag 的根因时序，ITLB 响应归属 + 锁存 miss PA）；
//      B5 改道后旧页的走查**缺页**响应不得挂到新组 PC：不得凭空造出取指异常
//         条目（ACT4 Sv/Svade 28 例的根因时序，I-215）；
//      B6 B5 的正对照：本组自己的缺页响应必须照常交付一条带异常条目。
//
// F1 由按 `f1_ready` 推进的组队列驱动，等价 pc_gen：组不重复、不丢失。
//
// ITLB 响应归属 / 锁存 miss PA 的语义不变量（B4 与写侧检查器按这 5 条判定）：
//   1. 只丢「非本组」响应：`itlb_req_ready_i=0`（走查在途）且走查页 VPN ≠ F2 组页
//      VPN ⇒ 该 resp 是旧页结论，丢弃：不置 hit/fault/miss，不清 `f2_itlb_req_done_q`。
//   2. `ready=1` 的响应必属本拍请求（`resp_valid=req_valid && ready && hit_ok`）⇒
//      必须采信，不得丢弃；`f2_hit`/`f2_faulted`/`alias_now` 都以 own 为前提。
//   3. 在途走查必须等：done=1 时 F2 不再发新请求；本页 fill/fault（own）到达才继续，
//      跨页响应丢弃后由「响应未被消费 ⇒ 下一拍重发 ITLB 请求」兜底，不得静默卡死。
//   4. `f2_miss_pa_q` 只在**本组 own 响应**判 miss 的那一拍锁存 PA[39:6]；miss 期间
//      不随组合 `f2_pa` 更新，`l1i_req_pa_o` 只用锁存值（等待期 ITLB 可能换页）。
//   5. miss 只能由 `{fill.tag, fill.set} == f2_miss_pa_q` 的 fill 唤醒；唤醒后的重读
//      必须覆盖 PA[12:6]（别名即兄弟 set）；否则会二次请求已在 cache 的行 ⇒ 双份 tag。
`timescale 1ns/1ps

module tb_l1i_tagw;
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

  localparam int LANE_W = L1I_TAG_W + 2;   // {parity, valid, tag}
  localparam int WORD_W = L1I_WAYS * LANE_W;

  // =========================================================================
  // A. tag 字存储体
  // =========================================================================
  logic         tagw_rd_en = 1'b0;
  logic [6:0]   tagw_rd_addr = '0;
  logic [WORD_W-1:0] tagw_rd_data;
  logic [7:0]   tagw_rd_chk;
  logic [7:0]   tagw_rd_perr;
  logic [223:0] tagw_flip = '0;
  logic         tagw_wr_en = 1'b0;
  logic [6:0]   tagw_wr_addr = '0;
  logic [2:0]   tagw_wr_way = '0;
  logic [27:0]  tagw_wr_data = '0;
  logic         tagw_wr_strb = 1'b0;

  openpif_sram_l1i_tagw u_tagw (
      .clk_i        (clk),
      .rd_en_i      (tagw_rd_en),
      .rd_addr_i    (tagw_rd_addr),
      .rd_data_o    (tagw_rd_data),
      .rd_chk_o     (tagw_rd_chk),
      .rd_par_err_o (tagw_rd_perr),
      .bit_flip_i   (tagw_flip),
      .wr_en_i      (tagw_wr_en),
      .wr_addr_i    (tagw_wr_addr),
      .wr_way_i     (tagw_wr_way),
      .wr_data_i    (tagw_wr_data),
      .wr_strb_i    (tagw_wr_strb)
  );

  task automatic tagw_write(input [2:0] way, input [6:0] set, input [27:0] d);
    @(negedge clk);
    tagw_wr_en   = 1'b1;
    tagw_wr_way  = way;
    tagw_wr_addr = set;
    tagw_wr_data = d;
    tagw_wr_strb = 1'b1;
    @(negedge clk);
    tagw_wr_en   = 1'b0;
    tagw_wr_strb = 1'b0;
  endtask

  // 发一次读，下一拍取 Q（RDLAT=1）；可选同拍注入 flip。
  task automatic tagw_read(input [6:0] set, input [223:0] flip,
                           output [WORD_W-1:0] d, output [7:0] perr);
    @(negedge clk);
    tagw_rd_en   = 1'b1;
    tagw_rd_addr = set;
    tagw_flip    = flip;
    @(negedge clk);
    d    = tagw_rd_data;
    perr = tagw_rd_perr;
    tagw_rd_en   = 1'b0;
    tagw_flip    = '0;
  endtask

  function automatic logic [28:0] lane_exp(input [26:0] tag, input bit valid);
    lane_exp = {(^{valid, tag}), valid, tag};
  endfunction

  // =========================================================================
  // B. fetch_pipe（WAY_PRED_EN=0）
  // =========================================================================
  logic [VA_W-1:0] f1_pc;
  logic [2:0]      f1_ftq = '0;
  logic [2:0]      f1_way = '0;
  logic [6:0]      f1_bytes;
  logic [VA_W-1:0] f1_bpc = '0;
  logic            f1_valid;
  logic            f1_ready;

  logic            itlb_req_valid;
  logic [VA_W-1:0] itlb_req_va;
  logic            itlb_resp_valid;
  logic [PPN_W-1:0] itlb_ppn;
  logic [2:0]      itlb_perm;
  logic [1:0]      itlb_fault;
  logic [5:0]      itlb_attr;

  logic            l1i_req_valid;
  logic [PA_W-1:0] l1i_req_pa;
  logic            l1i_req_ready = 1'b1;

  logic            fill_tag_we = 1'b0;
  logic [9:0]      fill_tag_addr = '0;
  logic [27:0]     fill_tag_data = '0;
  logic            fill_data_we = 1'b0;
  logic [9:0]      fill_data_addr = '0;
  logic [511:0]    fill_data = '0;
  logic [63:0]     fill_strb = '0;

  logic            ibuf_wr_valid;
  logic [3:0]      ibuf_wr_cnt;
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
  logic            ibuf_wr_ready = 1'b1;
  fetch_pkt_t      fetch_pkt;
  logic            fe_exc_valid;
  logic [4:0]      fe_exc_cause;
  logic [VA_W-1:0] fe_exc_tval;
  logic [VA_W-1:0] fe_exc_pc;
  logic            stall;
  logic [3:0]      stall_code;
  logic            way_replay, itlb_miss, icache_miss, rvc_stitch, page_cross;
  logic            fe_cer_valid;
  logic [1:0]      fe_cer_type;
  logic [2:0]      fe_cer_way;
  logic [6:0]      fe_cer_index;
  logic [3:0]      pmu_f2id;

  localparam int QMAX = 32;
  logic [VA_W-1:0] q_pc [QMAX];
  int q_n = 0;
  int q_head = 0;
  assign f1_valid = (q_head < q_n);
  assign f1_pc    = q_pc[q_head];
  assign f1_bytes = 7'd64;

  always_ff @(posedge clk) begin
    if (rst_n && f1_valid && f1_ready) q_head <= q_head + 1;
  end

  task automatic issue(input [VA_W-1:0] pc);
    q_pc[q_n] = pc;
    q_n       = q_n + 1;
  endtask

  openpif_fetch_pipe #(.WAY_PRED_EN(1'b0)) dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .f1_valid_i (f1_valid), .f1_pc_i (f1_pc), .f1_ftq_id_i (f1_ftq),
      .f1_way_pred_i (f1_way), .f1_loop_hit_i (1'b0),
      .f1_bytes_valid_i (f1_bytes), .f1_branch_taken_i (1'b0),
      .f1_branch_pc_i (f1_bpc), .f1_branch_target_i ('0),
      .f3_pred_valid_i (1'b0), .f3_pred_pc_i ('0), .f3_dir_i ('0),
      .f3_target_i ('0), .f3_br_mask_i ('0), .f3_br_slots_i ('0),
      .f3_busy_i (1'b0),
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
      .ibuf_wr_ptaken_o (ibuf_wr_ptaken), .ibuf_wr_ptarget_o (ibuf_wr_ptarget),
      .ibuf_wr_exc_valid_o (ibuf_wr_exc), .ibuf_wr_exc_cause_o (ibuf_wr_cause),
      .ibuf_wr_ready_i (ibuf_wr_ready),
      .ibuf_room_any_i     (1'b0),   // 单测：等价原端口默认值（不开直写，逐拍时序不变）
      .loop_armed_i        (1'b0),   // 单测：不例化 loopbuf
      .f2_valid_o (), .f2_pc_o (), .f2_hold_o (), .f2_ftq_id_o (),
      .f3_valid_o (), .f3_ftq_id_o (), .f3_meta_valid_o (),
      .f3_redirect_valid_o (), .f3_redirect_pc_o (), .f3_redirect_ftq_id_o (),
      .f3_redirect_ftq_valid_o (),
      .fetch_pkt_o (fetch_pkt),
      .fe_exc_valid_o (fe_exc_valid), .fe_exc_cause_o (fe_exc_cause),
      .fe_exc_tval_o (fe_exc_tval), .fe_exc_pc_o (fe_exc_pc),
      .flush_i (flush_i), .f1_ready_o (f1_ready), .stall_o (stall),
      .stall_code_o (stall_code), .way_replay_o (way_replay),
      .itlb_miss_o (itlb_miss), .icache_miss_o (icache_miss),
      .rvc_stitch_o (rvc_stitch), .page_cross_o (page_cross),
      .fe_cer_valid_o (fe_cer_valid), .fe_cer_type_o (fe_cer_type),
      .fe_cer_way_o (fe_cer_way), .fe_cer_index_o (fe_cer_index),
      .pmu_f2id_o (pmu_f2id)
  );

  // ITLB stub：默认 PA = VA，命中当拍恒有响应（与 tb_icache_miss 同口径）。
  // B4 需要复现「走查在途（ready=0）时改道，旧页的走查响应打到新组」这一
  // 时序，因此加一个强制模式：`itlb_force` 时可手动给 `resp_valid/ppn/fault`。
  logic            itlb_force = 1'b0;
  logic            itlb_rv    = 1'b0;
  logic [PPN_W-1:0] itlb_ppn_f = '0;
  logic [1:0]      itlb_fault_f = 2'd0;
  logic            itlb_req_ready = 1'b1;
  logic            flush_i = 1'b0;
  assign itlb_resp_valid = itlb_force ? itlb_rv      : 1'b1;
  assign itlb_ppn        = itlb_force ? itlb_ppn_f   : itlb_req_va[PA_W-1:12];
  assign itlb_fault      = itlb_force ? itlb_fault_f : 2'd0;
  assign itlb_perm       = 3'b100;
  assign itlb_attr       = 6'd0;

  localparam int MAXREC = 512;
  logic [VA_W-1:0] rec_pc [MAXREC];
  int rec_n = 0;
  always_ff @(posedge clk) begin
    if (rst_n && ibuf_wr_valid && ibuf_wr_ready) begin
      for (int i = 0; i < FETCH_INST; i++)
        if (i < int'(ibuf_wr_cnt)) rec_pc[rec_n + i] <= ibuf_wr_pc[i];
      rec_n <= rec_n + int'(ibuf_wr_cnt);
    end
  end

  int req_cnt = 0;
  int replay_cnt = 0;
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (l1i_req_valid && l1i_req_ready) req_cnt <= req_cnt + 1;
      if (way_replay) replay_cnt <= replay_cnt + 1;
    end
  end

  // B5/B6：本组是否真的交付过**取指异常**条目（sticky，窗口内任一拍置位）。
  // 交付面取两处：随条目入 ibuf 的 `ibuf_wr_exc_*`（D1 拼进 uop）与侧带脉冲
  // `fe_exc_valid`（每组一拍）。ITLB 缺页响应若被归属到错误的组，这两处必有
  // 一拍冒出异常条目 —— 这就是 ACT4 Sv/Svade 28 例里"向量存根处凭空缺页"的
  // 单元级指纹。
  bit exc_seen = 1'b0;
  always_ff @(posedge clk) begin
    if (rst_n && (fe_exc_valid || (|ibuf_wr_exc))) exc_seen <= 1'b1;
  end

  // =========================================================================
  // L1I 单副本 / fill 覆盖不变量（SVA 口径，写侧 + demand 查找侧）
  //   ⑦ 同一 set 不允许两个 way 的 valid tag 完全相同：
  //      `tag_wr_en && tag_wr.valid |-> !exists w'!=w: vld[w'] && tag[w']==tag`
  //   ⑧ fill 后同一行必须被随后的 demand 查找覆盖：
  //      `fill_line_is_miss |=> (组仍在 ⇒ tag_rd_en && rd_set == fill_set)`
  //      且 `fill_line_is_miss |-> ##[1:4] !(l1i_req_valid && req_pa == fill_pa)`
  //   口径：查找 = `tag_rd_en && f2_valid`（valid 读口事件）；请求 =
  //   `l1i_req_valid`（与 fire 同口径，被反压时也算，因为它终将发出）。
  //   写侧用影子阵列跟踪（写口 = fill 与 inval 共用的 tag_wr_*）。
  // =========================================================================
  logic [L1I_SETS-1:0][L1I_WAYS-1:0][L1I_TAG_W-1:0] l1i_tag_shadow_q;
  logic [L1I_SETS-1:0][L1I_WAYS-1:0]                l1i_vld_shadow_q;
  logic [2:0]                                       pf_win_q;
  logic [PA_W-1-6:0]                                pf_pa_q;
  logic                                             pf_chk_q;
  logic [6:0]                                       pf_set_q;
  logic [VA_W-1:0]                                  pf_pc_q;
  wire                                              dut_tag_wr    = dut.tag_wr_en;
  wire [9:0]                                        dut_tag_addr  = dut.tag_wr_addr;
  wire [L1I_TAG_W:0]                                dut_tag_data  = dut.tag_wr_data;
  wire                                              dut_fill_own  = dut.fill_line_is_miss;
  wire [6:0]                                        dut_fill_set  = dut.l1i_fill_tag_addr_i[6:0];
  wire [L1I_TAG_W:0]                                dut_fill_data = dut.l1i_fill_tag_data_i;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int s = 0; s < L1I_SETS; s++) begin
        l1i_tag_shadow_q[s] <= '0;
        l1i_vld_shadow_q[s] <= '0;
      end
      pf_win_q <= '0; pf_pa_q <= '0; pf_chk_q <= 1'b0; pf_set_q <= '0; pf_pc_q <= '0;
    end else begin
      // ⑦ 写拍单副本检查（写口载荷 {tag[26:0], valid}：valid = bit0）
      if (dut_tag_wr) begin
        for (int w = 0; w < L1I_WAYS; w++) begin
          if (dut_tag_data[0] && (w != int'(dut_tag_addr[9:7])) &&
              l1i_vld_shadow_q[dut_tag_addr[6:0]][w] &&
              (l1i_tag_shadow_q[dut_tag_addr[6:0]][w] == dut_tag_data[L1I_TAG_W:1]))
            $error("tb_l1i_tagw: L1I 单副本被破坏 set=%0d way=%0d 与 way=%0d 同 tag=%h",
                   dut_tag_addr[6:0], dut_tag_addr[9:7], w, dut_tag_data[L1I_TAG_W:1]);
        end
        l1i_tag_shadow_q[dut_tag_addr[6:0]][dut_tag_addr[9:7]] <= dut_tag_data[L1I_TAG_W:1];
        l1i_vld_shadow_q[dut_tag_addr[6:0]][dut_tag_addr[9:7]] <= dut_tag_data[0];
      end

      // ⑧ 本行 fill：随后 1..4 拍不得再为该行发请求；下一拍必须读到该 set
      if (dut_fill_own) begin
        pf_win_q <= 3'd4;
        pf_pa_q  <= {dut_fill_data[L1I_TAG_W:1], dut_fill_set};
        pf_chk_q <= 1'b1;
        pf_set_q <= dut_fill_set;
        pf_pc_q  <= dut.f2_pc_q;
      end else begin
        pf_chk_q <= 1'b0;
        if (pf_win_q != 3'd0) pf_win_q <= pf_win_q - 3'd1;
      end
      if ((pf_win_q != 3'd0) && l1i_req_valid &&
          (l1i_req_pa[PA_W-1:6] == pf_pa_q))
        $error("tb_l1i_tagw: fill 后仍为同一行重复发请求 pa=%h（单副本前兆）",
               l1i_req_pa);
      if (pf_chk_q && (dut.f2_pc_q == pf_pc_q) &&
          dut.f2_valid_q && !dut.f2_capture &&
          !dut.l1i_inval_busy &&
          !(dut.tag_rd_en && dut.f2_valid_q && (dut.tag_rd_addr == pf_set_q)))
        $error("tb_l1i_tagw: fill 后的 demand 查找未覆盖该行 set=%0d rd_set=%0d pc=%h",
               pf_set_q, dut.tag_rd_addr, dut.f2_pc_q);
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

  task automatic drain();
    repeat (120) @(negedge clk);
  endtask

  // =========================================================================
  // 主流程
  // =========================================================================
  initial begin
    logic [WORD_W-1:0] wd;
    logic [7:0] perr;
    logic [27:0] lane_d;
    logic [511:0] line;
    bit ok;

    wait (rst_n === 1'b0);
    repeat (2) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ---------------- A1/A2: 8 way 填充 / 读回 / invalidate ----------------
    for (int w = 0; w < L1I_WAYS; w++) begin
      tagw_write(3'(w), 7'd5, {L1I_TAG_W'(100 + w), 1'b1});
    end
    tagw_read(7'd5, '0, wd, perr);
    ok = 1'b1;
    for (int w = 0; w < L1I_WAYS; w++) begin
      if (wd[w*LANE_W +: LANE_W] !== lane_exp(L1I_TAG_W'(100 + w), 1'b1)) ok = 1'b0;
    end
    check(ok, "A1: 8 ways read back with per-lane tag/valid/parity");
    check(perr == 8'd0, "A1: no parity error after clean fill");

    // 只 invalidate way3，其余 lane 不变。
    tagw_write(3'd3, 7'd5, {L1I_TAG_W'(103), 1'b0});
    tagw_read(7'd5, '0, wd, perr);
    ok = 1'b1;
    for (int w = 0; w < L1I_WAYS; w++) begin
      if (w == 3) begin
        if (wd[w*LANE_W +: LANE_W] !== lane_exp(L1I_TAG_W'(103), 1'b0)) ok = 1'b0;
      end else if (wd[w*LANE_W +: LANE_W] !== lane_exp(L1I_TAG_W'(100 + w), 1'b1)) ok = 1'b0;
    end
    check(ok, "A2: invalidate only clears the target way lane");
    check(perr == 8'd0, "A2: invalidated lane parity still consistent");

    // ---------------- A4: set 独立 ----------------
    tagw_write(3'd3, 7'd6, {L1I_TAG_W'(200), 1'b1});
    tagw_read(7'd5, '0, wd, perr);
    check(wd[3*LANE_W +: LANE_W] === lane_exp(L1I_TAG_W'(103), 1'b0),
          "A4: sibling set write does not disturb set5");
    tagw_read(7'd6, '0, wd, perr);
    check(wd[3*LANE_W +: LANE_W] === lane_exp(L1I_TAG_W'(200), 1'b1),
          "A4: sibling set keeps its own way3");

    // ---------------- A3: 同拍读写（bank 冲突）----------------
    // 同拍写 set5/way5 新 tag，同时读 set5：Q 必须是旧值（WR_BYPASS=0）。
    @(negedge clk);
    tagw_rd_en   = 1'b1;
    tagw_rd_addr = 7'd5;
    tagw_wr_en   = 1'b1;
    tagw_wr_strb = 1'b1;
    tagw_wr_way  = 3'd5;
    tagw_wr_addr = 7'd5;
    tagw_wr_data = {L1I_TAG_W'(305), 1'b1};
    @(negedge clk);
    tagw_rd_en   = 1'b0;
    tagw_wr_en   = 1'b0;
    tagw_wr_strb = 1'b0;
    wd = tagw_rd_data;
    check(wd[5*LANE_W +: LANE_W] === lane_exp(L1I_TAG_W'(105), 1'b1),
          "A3: same-cycle read returns the pre-write value (WR_BYPASS=0)");
    tagw_read(7'd5, '0, wd, perr);
    check(wd[5*LANE_W +: LANE_W] === lane_exp(L1I_TAG_W'(305), 1'b1),
          "A3: next-cycle read returns the filled way5 lane");
    // 恢复 way5，供后续 set 独立检查不受影响
    tagw_write(3'd5, 7'd5, {L1I_TAG_W'(105), 1'b1});

    // ---------------- A5: parity 注入（匹配/非匹配 lane）----------------
    // 翻转 way2（非匹配）载荷 bit0：只有 lane2 报错。
    lane_d = {L1I_TAG_W'(102), 1'b1};
    tagw_read(7'd5, 224'(1) << (2*28), wd, perr);
    check(perr[2] && (perr & 8'b1111_1011) == 8'd0,
          "A5: non-matching lane flip flags only that lane");
    check(wd[2*LANE_W +: LANE_W] !== lane_exp(L1I_TAG_W'(102), 1'b1),
          "A5: injected flip changes the read lane datum");
    // 存储内容未被注入改写：下一拍恢复正常。
    tagw_read(7'd5, '0, wd, perr);
    check(perr == 8'd0 && wd[2*LANE_W +: LANE_W] === lane_exp(L1I_TAG_W'(102), 1'b1),
          "A5: injection is read-only (array unchanged)");
    // 翻转 way0（匹配 lane）载荷：lane0 报错，消费方应据此判 miss（B 由 pipe 用）。
    tagw_read(7'd5, 224'(1) << 0, wd, perr);
    check(perr[0] && (perr & 8'b1111_1110) == 8'd0,
          "A5: matching lane flip flags only the matching lane");

    // ---------------- A6: 背靠背换 set ----------------
    @(negedge clk);
    tagw_rd_en = 1'b1;
    tagw_rd_addr = 7'd5;
    @(negedge clk);
    tagw_rd_addr = 7'd6;
    @(negedge clk);
    tagw_rd_en = 1'b0;
    // 上一拍地址是 6（在第二个 negedge 前已切到 6，posedge 采样 6）
    wd = tagw_rd_data;
    check(wd[3*LANE_W +: LANE_W] === lane_exp(L1I_TAG_W'(200), 1'b1),
          "A6: back-to-back set switch returns the new set word");

    // =========================================================================
    // B. fetch_pipe
    // =========================================================================
    line = '0;
    for (int i = 0; i < 16; i++) line[i*32 +: 32] = 32'h0000_0013;

    // ---------------- B1: 8 set × 8 way 背靠背取指 ----------------
    for (int w = 0; w < L1I_WAYS; w++) begin
      fill_line(39'h8000_0000 + (VA_W'(w) << 6), 3'(w), line);
    end
    rec_n = 0; req_cnt = 0; replay_cnt = 0;
    for (int w = 0; w < L1I_WAYS; w++) issue(39'h8000_0000 + (VA_W'(w) << 6));
    drain();
    check(rec_n == 16 * L1I_WAYS,
          $sformatf("B1: all 8 way-selected groups delivered (got %0d insts)", rec_n));
    ok = 1'b1;
    for (int w = 0; w < L1I_WAYS; w++)
      for (int i = 0; i < 16; i++)
        if (rec_pc[w*16 + i] !== (39'h8000_0000 + (VA_W'(w) << 6) + VA_W'(i)*4)) ok = 1'b0;
    check(ok, "B1: delivered PCs match the 8 requested lines in order");
    check(req_cnt == 0, "B1: way selection needs no refill");
    check(replay_cnt >= L1I_WAYS - 1,
          $sformatf("B1: data way replay for non-zero ways (got %0d)", replay_cnt));

    // ---------------- B2: 冷缺失 → l1i_req → fill → 交付 ----------------
    rec_n = 0; req_cnt = 0; replay_cnt = 0;
    issue(39'h8000_2000);
    drain();
    check(req_cnt == 1, "B2: cold miss issues exactly one l1i_req");
    check(l1i_req_pa === 40'h8000_2000, "B2: row request pa = line base");
    check(rec_n == 0, "B2: nothing delivered before refill");
    check(icache_miss === 1'b1, "B2: miss state held until refill");

    fill_line(39'h8000_2000, 3'd6, line);
    drain();
    check(rec_n == 16, "B2: whole line delivered after fill");
    check(rec_pc[0] === 39'h8000_2000, "B2: first delivered pc after refill");

    // ---------------- B3: fill 后旧 Q 拍不误判 miss / 不重复请求 ----------
    rec_n = 0; req_cnt = 0; replay_cnt = 0;
    issue(39'h8000_3000);
    drain();
    check(req_cnt == 1, "B3: miss requested once");
    // 回填后 tag Q 有一拍仍是旧值；重判不得再发一次行请求。
    fill_line(39'h8000_3000, 3'd1, line);
    drain();
    check(req_cnt == 1, "B3: fill-triggered re-check does not re-issue the row request");
    check(rec_n == 16, "B3: delivered after fill (no stuck miss)");

    // ---------------- B4: 改道后旧页的走查响应不得污染本组 PA -------------
    // 复现 core 级 multitag 的根因时序（VA_all_ones t≈12871）：ITLB 走查在途
    // （ready=0）时改道到另一页，旧页的 fill 响应（ppn=0）打到新组上。旧实现
    // 把它当作新组的翻译：别名重扫被消耗在错误 set，随后对**已在 cache 的
    // 行**误判 miss 再发一次请求 → 同一 set 两份相同 tag。
    rec_n = 0; req_cnt = 0; replay_cnt = 0;
    fill_line(39'h8000_5000, 3'd2, line);   // 目标行（set64/way2）已在 cache
    // 1) 旧页 P_A：请求被接收但没有同拍响应 ⇒ 走查在途（vpn=A）
    @(negedge clk);
    itlb_force = 1'b1; itlb_rv = 1'b0; itlb_ppn_f = '0; itlb_req_ready = 1'b1;
    issue(39'h8000_6000);
    repeat (2) @(negedge clk);              // F2<=A 后一拍采样到"无响应"的握手
    // 2) 走查完成（pending ⇒ ready=0），同拍改道到 P_B（已缓存行所在页）
    itlb_rv = 1'b1; itlb_req_ready = 1'b0;
    issue(39'h8000_5000);
    flush_i = 1'b1;
    @(negedge clk);
    flush_i = 1'b0;
    q_n = q_head;                           // 队列清空：改道组已在 F2，不重复交付
    // 3) 旧页响应打在 B 组上：ready=0 ⇒ 无本拍握手 ⇒ 归属判据必须丢弃它
    @(negedge clk);
    // 4) 恢复常规模拟，B 组应直接命中已缓存行（不产生任何 l1i_req）
    itlb_force = 1'b0; itlb_req_ready = 1'b1;
    drain();
    check(req_cnt == 0, "B4: stale other-page ITLB fill must not re-request a cached row");
    check(rec_n == 16, "B4: redirected group delivered without refill");

    // ---------------- B5: 改道后旧页的 ITLB **缺页**响应不得挂到新组 PC -----
    // ACT4 Sv/Svade 28 例（I-215）的根因时序：走查在途（ready=0）时 trap 改道，
    // 旧页的走查以**缺页**结束；旧实现把该响应无条件与当拍 `f2_pc_q` 合流，
    // 于是在改道目标 PC 上凭空造出一个「取指页故障」条目（假 trap 挤掉真正的
    // store page fault：ACT 现场 mcause=0xc / mepc=trap 向量存根）。
    rec_n = 0; req_cnt = 0; replay_cnt = 0; exc_seen = 1'b0;
    fill_line(39'h8000_7000, 3'd2, line);   // 改道目标行已在 cache
    // 1) 旧页 P_A：握手被接收但没有同拍响应 ⇒ 走查在途（vpn=P_A）
    @(negedge clk);
    itlb_force = 1'b1; itlb_rv = 1'b0; itlb_fault_f = 2'd0; itlb_req_ready = 1'b1;
    issue(39'h8000_8000);
    repeat (2) @(negedge clk);
    // 2) 走查以缺页结束（ready=0），同拍改道到 P_B
    itlb_rv = 1'b1; itlb_fault_f = 2'd2; itlb_req_ready = 1'b0;
    issue(39'h8000_7000);
    flush_i = 1'b1;
    @(negedge clk);
    flush_i = 1'b0;
    q_n = q_head;
    // 3) 旧页的 fault 响应打在 B 组上：归属判据必须丢弃它（不得产生异常条目）
    @(negedge clk);
    itlb_force = 1'b0; itlb_req_ready = 1'b1; itlb_fault_f = 2'd0;
    drain();
    check(!exc_seen,
          "B5: stale other-page ITLB fault must not fabricate a fetch-exception entry");
    check(rec_n == 16 && rec_pc[0] === 39'h8000_7000,
          "B5: redirected group delivered cleanly (no spurious page fault)");

    // ---------------- B6: 正对照——本组自己的缺页响应必须照常报异常 --------
    // 防止 B5 被"异常通路整个哑掉"这种修法蒙混过关：同拍请求 + 同拍缺页响应
    // （ready=1 口径）必须产生恰好一条带异常的交付。
    rec_n = 0; req_cnt = 0; exc_seen = 1'b0;
    @(negedge clk);
    itlb_force = 1'b1; itlb_rv = 1'b1; itlb_fault_f = 2'd2; itlb_req_ready = 1'b1;
    issue(39'h8000_9000);
    repeat (6) @(negedge clk);
    itlb_force = 1'b0; itlb_rv = 1'b0; itlb_fault_f = 2'd0; itlb_req_ready = 1'b1;
    drain();
    check(exc_seen, "B6: a group's own ITLB page fault still produces an exc entry");
    check(rec_n == 1 && rec_pc[0] === 39'h8000_9000,
          $sformatf("B6: faulting group delivers exactly one entry (got %0d)", rec_n));

    $display("TB l1i_tagw: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_l1i_tagw failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_l1i_tagw timeout");
  end
endmodule
